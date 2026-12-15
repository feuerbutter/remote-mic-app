import AppKit
import AudioToolbox
import AVFoundation
import OSLog
import SwiftUI

enum DictationMode: String, CaseIterable, Identifiable {
    case automatic, gemini, codexGlobal, system

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .automatic: return "Automatic"
        case .gemini: return "Gemini Speak to Window"
        case .codexGlobal: return "Codex global"
        case .system: return "macOS Dictation"
        }
    }
}

@MainActor
final class NativeDictation {
    private enum Route {
        case codex, codexGlobal, gemini, system
        case builtIn(ForegroundAppDictation)

        var logName: String {
            switch self {
            case .codex: return "codex"
            case .codexGlobal: return "codexGlobal"
            case .gemini: return "gemini"
            case .system: return "system"
            case .builtIn(let app): return app.logName
            }
        }
    }

    private final class Session {
        let id = UUID()
        let route: Route
        let origin: NSRunningApplication
        let output: VoicePlayback
        var lastAudio = ContinuousClock.now
        var scheduled = 0
        var played = 0
        var finishing = false
        let source: String
        let buffered: Bool
        let started = ContinuousClock.now
        var peak = 0

        init(route: Route, origin: NSRunningApplication, output: VoicePlayback, source: VoiceSource?, buffered: Bool) {
            self.route = route
            self.origin = origin
            self.output = output
            self.source = source?.rawValue ?? "legacy"
            self.buffered = buffered && source == .watch
        }
    }

    private let workspace = NSWorkspace.shared
    private let syntheticEventMarker: Int64?
    private let logger = Logger(subsystem: "com.sayall.companion-control", category: "voice")
    var onDictationActivityChanged: (Bool) -> Void = { _ in }
    var isActive: Bool { session != nil }
    private var session: Session? {
        didSet {
            if (oldValue != nil) != (session != nil) {
                onDictationActivityChanged(session != nil)
            }
        }
    }
    private var watchdog: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?

    init(syntheticEventMarker: Int64?) {
        self.syntheticEventMarker = syntheticEventMarker
    }

    /// Observe local prerequisites only. Don't open the microphone, scan
    /// another app's controls or send a shortcut to test a destination.
    func readiness(mode: DictationMode, canStart: () -> Bool) -> CompanionStatus {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        guard VoicePlayback.defaultVirtualInput() != nil else { return .needsInput }
        guard let front = workspace.frontmostApplication, front.bundleIdentifier != "com.apple.loginwindow",
              mode == .automatic || route(for: mode, front: front) != nil else { return .needsApp }
        return canStart() ? .ready : .busy
    }

    func start(source: VoiceSource?, mode: DictationMode, bufferedWatch: Bool = false) async -> ControlReply {
        guard session == nil else { return .failure(.macVoiceBusy) }
        guard let front = workspace.frontmostApplication, let route = route(for: mode, front: front) else {
            return .failure(.macVoiceUnavailable)
        }
        guard let device = VoicePlayback.defaultVirtualInput(),
              let output = try? VoicePlayback(device: device) else {
            return .failure(.virtualInputRequired)
        }

        dismissTask?.cancel()
        let active = Session(route: route, origin: front, output: output, source: source, buffered: bufferedWatch)
        session = active
        if case .gemini = route, dismissGeminiCard(minimumHeight: 115) {
            try? await Task.sleep(for: .milliseconds(190))
        }
        guard session === active, workspace.frontmostApplication == front,
              await trigger(route, starting: true) else {
            if session === active { clear() }
            return .failure(.eventUnavailable)
        }
        guard session === active else { return .failure(.macVoiceInterrupted) }
        logger.notice("mac voice started source=\(active.source, privacy: .public) route=\(route.logName, privacy: .public) buffered=\(active.buffered)")
        watchdog = Task { [weak self, weak active] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, let active, self.session === active else { return }
                if active.buffered && (self.workspace.frontmostApplication != active.origin ||
                    VoicePlayback.defaultVirtualInput() != active.output.device) {
                    self.abort(active, reason: "focus_or_input_changed")
                    return
                }
                let idle = active.lastAudio.duration(to: .now)
                if WatchVoiceTiming.expired(buffered: active.buffered, elapsed: active.started.duration(to: .now),
                                            idle: idle, finishing: active.finishing) {
                    self.abort(active, reason: idle > .seconds(8) ? "audio_timeout" : "session_timeout")
                    return
                }
            }
        }
        return .macVoiceStarted(active.id)
    }

    func append(_ data: Data, id: UUID) async -> ControlReply {
        guard let active = session, active.id == id, !active.finishing else {
            return .failure(.macVoiceInterrupted)
        }
        let frames = data.count / 2
        // A Watch batch can catch up faster than real-time playback. Pace the sender
        // while keeping focus, session identity and the real playback deadline enforced.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !active.buffered, active.scheduled - active.played > Int(MacVoiceAudio.sampleRate),
              ContinuousClock.now < deadline, session === active {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard session === active, !active.finishing else { return .failure(.macVoiceInterrupted) }
        let reason: String?
        if !MacVoiceAudio.valid(data) {
            reason = "invalid_pcm"
        } else if workspace.frontmostApplication != active.origin {
            reason = "focus_changed"
        } else if VoicePlayback.defaultVirtualInput() != active.output.device {
            reason = "input_changed"
        } else if active.buffered ? active.scheduled + frames > WatchVoiceTiming.frameLimit :
                    active.scheduled - active.played + frames > Int(MacVoiceAudio.sampleRate * 3) {
            reason = "playback_backlog"
        } else {
            reason = nil
        }
        if let reason {
            abort(active, reason: reason)
            return .failure(.macVoiceInterrupted)
        }
        let packetPeak = data.withUnsafeBytes { buffer in
            stride(from: 0, to: data.count, by: 2).reduce(0) { peak, offset in
                let sample = buffer.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                return max(peak, abs(Int(Int16(littleEndian: sample))))
            }
        }
        if active.scheduled == 0 {
            logger.notice("mac voice first PCM source=\(active.source, privacy: .public) peak=\(packetPeak, privacy: .public)")
        }
        if active.buffered && active.lastAudio.duration(to: .now) > .seconds(3) {
            let gap = active.lastAudio.duration(to: .now).components.seconds
            logger.notice("watch audio resumed gap_seconds=\(gap) scheduled_frames=\(active.scheduled)")
        }
        active.peak = max(active.peak, packetPeak)
        active.scheduled += frames
        active.lastAudio = .now
        guard active.output.enqueue(data, completion: { [weak active] in
            Task { @MainActor in active?.played += frames }
        }) else {
            abort(active, reason: "playback_enqueue_failed")
            return .failure(.macVoiceInterrupted)
        }
        return .accepted
    }

    func end(id: UUID, report: VoiceCaptureReport) async -> ControlReply {
        guard let active = session, active.id == id else { return .failure(.macVoiceInterrupted) }
        logger.notice("capture source=\(active.source, privacy: .public) build=\(report.build, privacy: .public) port=\(report.port.rawValue, privacy: .public) rate=\(report.rate, privacy: .public) frames=\(report.inputFrames, privacy: .public) input_peak=\(report.inputPeak, privacy: .public) pcm_peak=\(report.pcmPeak, privacy: .public) reason=\(report.reason.rawValue, privacy: .public)")
        if report.reason == .finished {
            if active.buffered, let expected = report.pcmFrames {
                logger.notice("watch frames captured=\(expected) scheduled=\(active.scheduled)")
                guard expected == active.scheduled else {
                    abort(active, reason: "missing_watch_frames")
                    return .failure(.macVoiceInterrupted)
                }
            }
            return await finish(id: id)
        }
        abort(active, reason: report.reason.rawValue)
        return report.reason.failure.map(ControlReply.failure) ?? .accepted
    }

    func finish(id: UUID) async -> ControlReply {
        guard let active = session, active.id == id, !active.finishing else {
            return .failure(.macVoiceInterrupted)
        }
        guard active.peak > 0 else {
            abort(active, reason: "silent_input")
            return .failure(.microphoneNoAudio)
        }
        active.finishing = true
        let pending = active.scheduled - active.played
        let playbackSeconds = active.buffered ? Double(pending) / MacVoiceAudio.sampleRate : 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(4 + playbackSeconds))
        while active.played < active.scheduled, ContinuousClock.now < deadline, session === active {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard session === active else { return .failure(.macVoiceInterrupted) }
        guard active.scheduled > 0, active.played == active.scheduled,
              workspace.frontmostApplication == active.origin,
              VoicePlayback.defaultVirtualInput() == active.output.device else {
            abort(active, reason: "empty_or_incomplete_drain")
            return .failure(.macVoiceInterrupted)
        }
        // Leave the loopback input alive briefly after playback before submitting.
        try? await Task.sleep(for: .milliseconds(140))
        guard session === active, workspace.frontmostApplication == active.origin,
              VoicePlayback.defaultVirtualInput() == active.output.device else {
            if session === active { abort(active, reason: "focus_or_input_changed_at_stop") }
            return .failure(.macVoiceInterrupted)
        }
        let sent = await trigger(active.route, starting: false)
        guard session === active else { return .failure(.macVoiceInterrupted) }
        logger.notice("mac voice drained source=\(active.source, privacy: .public) frames=\(active.played, privacy: .public) peak=\(active.peak, privacy: .public) submitted=\(sent, privacy: .public)")
        clear()
        if sent, case .gemini = active.route { closeGeminiResult() }
        return sent ? .accepted : .failure(.eventUnavailable)
    }

    func cancel(id: UUID? = nil, reason: String = "cancel_requested") {
        guard let active = session, id == nil || active.id == id else { return }
        abort(active, reason: reason)
    }

    private func abort(_ active: Session, reason: String) {
        let pending = active.scheduled - active.played
        logger.notice("mac voice forced termination source=\(active.source, privacy: .public) reason=\(reason, privacy: .public) accepted_frames=\(active.scheduled, privacy: .public) pending_frames=\(pending, privacy: .public) peak=\(active.peak, privacy: .public)")
        clear()
        switch active.route {
        case .builtIn(let app):
            _ = app.stop()
        case .gemini:
            _ = dismissGeminiCard(minimumHeight: 30)
        case .codex where !active.origin.isTerminated:
            _ = postKeyTap(53, to: active.origin.processIdentifier)
        case .codexGlobal:
            if let codex = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first {
                _ = postKeyTap(53, to: codex.processIdentifier)
            }
        case .system where workspace.frontmostApplication == active.origin:
            _ = postKeyTap(53, to: active.origin.processIdentifier)
        default:
            break
        }
    }

    private func clear() {
        watchdog?.cancel()
        watchdog = nil
        session?.output.stop()
        session = nil
    }

    private func route(for mode: DictationMode, front: NSRunningApplication) -> Route? {
        let geminiRunning = gemini != nil || !NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.google.GeminiMacOS.launcher"
        ).isEmpty
        switch mode {
        case .automatic:
            if front.bundleIdentifier == "com.openai.codex" { return .codex }
            if let app = ForegroundAppDictation.preferred(in: front, syntheticEventMarker: syntheticEventMarker) {
                return .builtIn(app)
            }
            return geminiRunning ? .gemini : .system
        case .gemini:
            return geminiRunning ? .gemini : nil
        case .codexGlobal:
            return NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").isEmpty
                ? nil : .codexGlobal
        case .system:
            return .system
        }
    }

    private func trigger(_ route: Route, starting: Bool) async -> Bool {
        switch route {
        case .codex: return postKeyTap(2, flags: [.maskCommand, .maskShift])
        case .codexGlobal: return postKeyTap(2, flags: [.maskControl, .maskShift])
        case .system: return await tapFn()
        case .builtIn(let app): return starting ? app.start() : app.stop()
        case .gemini:
            guard await tapFn() else { return false }
            if !starting { return true }
            try? await Task.sleep(for: .milliseconds(55))
            return await tapFn()
        }
    }

    private func tapFn() async -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 63, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 63, keyDown: false) else { return false }
        down.flags = .maskSecondaryFn
        up.flags = []
        markSynthetic(down)
        markSynthetic(up)
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(35))
        up.post(tap: .cghidEventTap)
        return true
    }

    private func postKeyTap(_ code: CGKeyCode, flags: CGEventFlags = [], to pid: pid_t? = nil) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = flags
            markSynthetic(event)
            if let pid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
        }
        return true
    }

    private func markSynthetic(_ event: CGEvent) {
        if let syntheticEventMarker {
            event.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
        }
    }

    private var gemini: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.GeminiMacOS").first
    }

    private func closeGeminiResult() {
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_000))
            for _ in 0..<12 {
                guard !Task.isCancelled, let self, self.session == nil else { return }
                if self.dismissGeminiCard(minimumHeight: 115) { return }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func dismissGeminiCard(minimumHeight: CGFloat) -> Bool {
        guard let pid = gemini?.processIdentifier,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                  as? [[String: Any]] else { return false }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == pid
            && window[kCGWindowLayer as String] as? Int == 3 {
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width > 80, rect.height >= minimumHeight else { continue }
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(rect.midX), Float(rect.midY), &hit) == .success,
                  let hit, let root = attribute(hit, kAXWindowAttribute),
                  CFGetTypeID(root) == AXUIElementGetTypeID() else { continue }
            var nodes = [root as! AXUIElement]
            for _ in 0..<80 {
                guard let node = nodes.popLast() else { break }
                var owner: pid_t = 0
                guard AXUIElementGetPid(node, &owner) == .success, owner == pid else { continue }
                if attribute(node, kAXRoleAttribute) as? String == kAXButtonRole,
                   [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute].contains(where: {
                       let value = (attribute(node, $0) as? String)?.lowercased() ?? ""
                       return ["cancel", "close", "取消", "关闭", "stream_to_cursor_cancel"].contains(value)
                   }) {
                    return AXUIElementPerformAction(node, kAXPressAction as CFString) == .success
                }
                nodes.append(contentsOf: attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? [])
            }
        }
        return false
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}

private final class VoicePlayback {
    let device: AudioDeviceID
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: MacVoiceAudio.sampleRate, channels: 1, interleaved: false
    )!

    static func defaultVirtualInput() -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var property = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        property.mSelector = kAudioDevicePropertyDeviceUID
        var uid: CFString?
        size = UInt32(MemoryLayout<CFString?>.size)
        let result = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(device, &property, 0, nil, &size, UnsafeMutableRawPointer($0))
        }
        guard result == noErr, let uid,
              ["MiRemoteV2ch_UID", "BlackHole2ch_UID"].contains(uid as String) else { return nil }
        return device
    }

    init(device: AudioDeviceID) throws {
        self.device = device
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        var target = device
        guard let unit = engine.outputNode.audioUnit,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &target, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else {
            throw ControlFailure.virtualInputRequired
        }
        try engine.start()
        var actualDevice = AudioDeviceID(kAudioObjectUnknown)
        var bytes = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &actualDevice, &bytes) == noErr, actualDevice == device else {
            engine.stop()
            throw ControlFailure.virtualInputRequired
        }
        player.play()
    }

    func enqueue(_ data: Data, completion: @escaping () -> Void) -> Bool {
        let frames = AVAudioFrameCount(data.count / 2)
        guard engine.isRunning, player.isPlaying,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let output = buffer.floatChannelData?[0] else { return false }
        buffer.frameLength = frames
        data.withUnsafeBytes { bytes in
            for index in 0..<Int(frames) {
                let sample = bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                output[index] = Float(Int16(littleEndian: sample)) / 32768
            }
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in completion() }
        return true
    }

    func stop() {
        player.stop()
        engine.stop()
    }
}
