import OSLog
import SwiftUI
import WatchConnectivity

@main
struct ControlWatchApp: App {
    init() { WatchRelay.shared.activate() }

    var body: some Scene {
        WindowGroup { WatchRemoteView() }
    }
}

private struct WatchRemoteView: View {
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var crownFocused: Bool
    @StateObject private var scrolling = ScrollDelivery()
    @StateObject private var voice = LiveDictation {
        WatchRelay.shared.progress.waitingFor == .mac
            ? ControlFailure.unreachable.message : "Open SayAll Control on iPhone."
    }
    @ObservedObject private var relay = WatchRelay.shared
    @State private var crownOffset = 0.0
    @State private var busy = false
    @State private var confirmingCancel = false
    @State private var message: LocalizedStringKey?
    @State private var appChoices: [RemoteAppSelection] = []

    var body: some View {
        Group {
            if voice.phase == .finishing {
                WatchFinishView(capturedFrames: voice.recordedFrames, progress: relay.progress,
                                canCancel: relay.canCancel) { confirmingCancel = true }
            } else {
                controls
            }
        }
        .onChange(of: voice.phase) { _, phase in
            if phase != .finishing { confirmingCancel = false }
        }
        .confirmationDialog("Cancel dictation", isPresented: $confirmingCancel) {
            Button("Cancel dictation", role: .destructive) {
                guard voice.phase == .finishing else { return }
                voice.cancelTransfer()
                relay.cancelPending()
            }
        }
        .sheet(isPresented: Binding(
            get: { !appChoices.isEmpty },
            set: { if !$0 { appChoices = [] } }
        ), onDismiss: { crownFocused = true }) {
            RemoteAppPicker(choices: appChoices) { send(.switchApp($0.token)) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { scrolling.clear() }
            if phase == .active { crownFocused = true }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            // A wrist raise can precede WCSession activation. Never queue
            // a control action or block the controls to check presence.
            while !Task.isCancelled {
                let activated = WCSession.default.activationState == .activated
                if activated && !voice.isActive && !busy && !scrolling.inFlight {
                    _ = await relay.send(.ping)
                }
                do { try await Task.sleep(for: activated ? CompanionPresence.interval : .seconds(1)) }
                catch { return }
            }
        }
    }

    private var controls: some View {
        GeometryReader { display in
            VStack(spacing: 5) {
                remotePad(width: display.size.width - 12, rowHeight: rowHeight(for: display.size.height))
                if busy || voice.phase == .starting { ProgressView().controlSize(.mini) }
                if let message = status {
                    HStack(spacing: 3) {
                        Text(message).lineLimit(2)
                        if voice.listening {
                            TimelineView(.periodic(from: .now, by: 1)) { _ in
                                Text(verbatim: "\(voice.recordedSeconds)s").monospacedDigit()
                            }
                        }
                    }
                    .font(.caption2).foregroundStyle(.secondary).minimumScaleFactor(0.75)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.container, edges: .horizontal)
    }

    private var status: LocalizedStringKey? {
        if voice.listening { return "Recording on Watch" }
        return voice.message ?? message
    }

    private func rowHeight(for displayHeight: CGFloat) -> CGFloat {
        let statusHeight: CGFloat = status == nil ? 0 : 32
        let progressHeight: CGFloat = busy || voice.phase == .starting ? 19 : 0
        return max(35, (displayHeight - 18 - statusHeight - progressHeight) / 3)
    }

    private func remotePad(width: CGFloat, rowHeight: CGFloat) -> some View {
        let stripWidth = max(34, width * 0.2)
        return VStack(spacing: 5) {
            HStack(spacing: 5) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 3), spacing: 5) {
                    key(.up, height: rowHeight)
                    key(.down, height: rowHeight)
                    RemoteKey(title: "Switch app", symbol: MacAction.lastApp.icon, height: rowHeight) {
                        send(.listApps)
                    }
                    key(.previousPage, height: rowHeight)
                    key(.nextPage, height: rowHeight)
                    key(.newLine, height: rowHeight)
                    RemoteKey(
                        title: voice.listening ? "Stop dictation" : "Start Mac dictation",
                        symbol: voice.listening ? "stop.fill" : "mic.fill",
                        height: rowHeight, prominent: voice.listening
                    ) {
                        message = nil
                        voice.toggle(using: WatchRelay.shared.send)
                    }
                    .disabled(voice.isActive && !voice.listening)
                    RemoteKey(title: "Enter", symbol: "checkmark", height: rowHeight, prominent: true) {
                        send(.action(.enter))
                    }
                    key(.backspace, height: rowHeight)
                }
                .frame(width: max(0, width - stripWidth - 5))
                .disabled(scrolling.inFlight || busy)
                ScrollStrip(compact: true, width: stripWidth, send: sendScroll) { send(.action($0)) }
                    .disabled(busy)
            }
            .frame(width: max(0, width), height: rowHeight * 3 + 10)
        }
        .focusable()
        .focused($crownFocused)
        .digitalCrownRotation(
            $crownOffset, from: -100_000, through: 100_000, by: 1,
            sensitivity: .high, isContinuous: false, isHapticFeedbackEnabled: true
        )
        .onChange(of: crownOffset) { previous, current in
            let lines = ScrollSteps.crownLines(from: previous, to: current)
            if lines != 0 { sendScroll(lines) }
        }
        .onAppear { crownFocused = true }
        .onDisappear { scrolling.clear() }
    }

    private func key(_ action: MacAction, height: CGFloat) -> some View {
        RemoteKey(title: action.label, symbol: action.icon, height: height) { send(.action(action)) }
    }

    private func sendScroll(_ lines: Int) {
        guard !busy, !voice.isActive, appChoices.isEmpty else { return }
        let limit = ScrollSteps.maximumBatch
        scrolling.send(max(-limit, min(limit, lines)), using: WatchRelay.shared.send) { reply in
            if case .failure(let failure) = reply {
                message = failure.message
            } else {
                message = "Open SayAll Control on your paired iPhone and try again."
            }
        }
    }

    private func send(_ command: ControlCommand) {
        guard !busy && !scrolling.inFlight && !voice.isActive else { return }
        busy = true
        message = nil
        Task {
            let reply = await WatchRelay.shared.send(command)
            busy = false
            switch reply {
            case .appList(let choices):
                appChoices = choices
            case .appSelection, .dictationTarget, .macVoiceStarted, .bufferedWatchStarted, .sequencedWatchStarted:
                message = ControlFailure.invalidRequest.message
            case .accepted:
                break
            case .failure(let failure):
                message = failure.message
            case nil:
                message = "Open SayAll Control on your paired iPhone and try again."
            }
        }
    }
}

// Navigation and scrolling are already inactive while finishing. Use that
// space for legible counters and keep cancellation available on small Watches.
private struct WatchFinishView: View {
    @Environment(\.locale) private var locale
    let capturedFrames: Int
    @ObservedObject var progress: WatchVoiceProgress
    let canCancel: Bool
    let cancel: () -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            content(compact: false).fixedSize(horizontal: false, vertical: true)
            content(compact: true).fixedSize(horizontal: false, vertical: true)
            ScrollView { content(compact: true) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func content(compact: Bool) -> some View {
        VStack(spacing: compact ? 3 : 6) {
            VStack(spacing: compact ? 1 : 3) {
                duration("Captured", frames: capturedFrames)
                duration("Mac received", frames: progress.acknowledgedFrames)
                if !compact, let frames = progress.acknowledgedFrames, capturedFrames > 0 {
                    ProgressView(value: Double(frames), total: Double(capturedFrames))
                        .progressViewStyle(.linear)
                        .accessibilityHidden(true)
                }
            }
            Text(status)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if canCancel {
                Button(role: .destructive, action: cancel) {
                    Label("Cancel", systemImage: "xmark")
                }
                .controlSize(.small)
                .accessibilityLabel("Cancel dictation")
            }
        }
        .padding(.horizontal, 4)
    }

    private func duration(_ label: LocalizedStringKey, frames: Int?) -> some View {
        HStack(spacing: 4) {
            Text(label)
            Spacer(minLength: 0)
            if let frames {
                let seconds = (Double(frames) / MacVoiceAudio.sampleRate)
                    .formatted(.number.precision(.fractionLength(1)).locale(locale))
                Text("\(seconds) s")
                    .monospacedDigit()
                    .fontWeight(.medium)
                    .fixedSize()
            } else {
                Text(verbatim: "—").accessibilityLabel("Unavailable")
            }
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }

    private var status: LocalizedStringKey {
        switch progress.stage(capturedFrames: capturedFrames) {
        case .sending: return "Sending audio…"
        case .finishing: return progress.acknowledgedFrames == nil ? "Finishing…" : "Finishing on Mac…"
        case .reopenPhone: return "Open SayAll Control on iPhone."
        case .checkMac: return "Check the Mac connection."
        }
    }
}

private final class WatchRelay: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = WatchRelay()
    private let log = Logger(subsystem: "com.sayall.companion-control", category: "watch")
    @MainActor private(set) var progress = WatchVoiceProgress()
    @MainActor private var numberedSession: UUID?
    @MainActor private var nextIndex = 0
    @MainActor private var recoveryDeadline: ContinuousClock.Instant?
    @MainActor @Published private var pendingSession: UUID?
    @MainActor var canCancel: Bool { pendingSession != nil }

    @MainActor
    func cancelPending() {
        guard let id = pendingSession else { return }
        Task { await release(id) }
    }

    @MainActor
    private func release(_ id: UUID) async {
        let request = ControlRequest(.cancelMacVoice(id), voiceSource: .watch, sequencedWatch: true)
        guard let data = try? JSONEncoder().encode(request) else { return }
        let result = await withCheckedContinuation { continuation in
            transmit(data) { continuation.resume(returning: $0) }
        }
        if let result, (try? JSONDecoder().decode(ControlReply.self, from: result)) == .accepted,
           pendingSession == id { pendingSession = nil }
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private func transmit(_ data: Data, reply: @escaping (Data?) -> Void) {
        let session = WCSession.default
        guard session.activationState == .activated else { reply(nil); return }
        session.sendMessageData(data) { reply($0) } errorHandler: { [log] error in
            log.error("watch relay delivery_error code=\((error as NSError).code)")
            reply(nil)
        }
    }

    @MainActor
    private func deliver(_ payload: WatchVoiceDelivery.Payload) async -> ControlReply? {
        var delivery = WatchVoiceDelivery(index: nextIndex, payload: payload)
        if pendingSession == delivery.session { delivery.sequenced = true }
        nextIndex += 1
        var deadline = recoveryDeadline
        if case .end = payload, deadline != nil {
            deadline = .now.advanced(by: .seconds(WatchVoiceTiming.drainSeconds))
        }
        let progress = self.progress
        let reply = await delivery.transmit(retryUntil: deadline, onWaiting: { reason in
            progress.waitingFor = reason
        }, send: transmit)
        if !Task.isCancelled { progress.received(reply, for: delivery) }
        if case .end(_, let report) = payload {
            let frames = progress.acknowledgedFrames ?? -1
            log.notice("watch stop packet=\(delivery.index) captured_frames=\(report.pcmFrames ?? -1) acknowledged_frames=\(frames) accepted=\(reply == .accepted) text_insertion=unknown")
        }
        if !Task.isCancelled && pendingSession == delivery.session {
            if reply != .accepted { cancelPending() }
            else if case .end = payload { pendingSession = nil }
        }
        return reply
    }

    @MainActor
    func send(_ command: ControlCommand) async -> ControlReply? {
        let data: Data
        switch command {
        case let .macVoiceAudio(id, pcm):
            guard let batch = WatchVoiceBatch(session: id, pcm: pcm) else { return .failure(.invalidRequest) }
            if numberedSession == id { return await deliver(.audio(batch)) }
            guard let bytes = try? batch.encoded(), bytes.count <= WatchVoiceBatch.maximumWire else {
                return .failure(.invalidRequest)
            }
            data = bytes
        case let .endMacVoice(id, report) where numberedSession == id:
            numberedSession = nil
            return await deliver(.end(id, report))
        default:
            let start = command == .startMacVoice
            if start {
                progress = WatchVoiceProgress()
                if let old = pendingSession { await release(old) }
            }
            let request = ControlRequest(command, voiceSource: start ? .watch : nil, bufferedWatch: start,
                                         sequencedWatch: start)
            guard let bytes = try? JSONEncoder().encode(request),
                  bytes.count <= ControlFrame.maximumLength else { return .failure(.invalidRequest) }
            data = bytes
        }
        let reply = await withCheckedContinuation { continuation in
            transmit(data) { continuation.resume(returning: $0) }
        }
        guard let reply else { return nil }
        if command == .startMacVoice {
            numberedSession = nil
            recoveryDeadline = nil
            if let ready = try? JSONDecoder().decode(WatchVoiceReady.self, from: reply) {
                nextIndex = 0
                progress = WatchVoiceProgress(ready)
                numberedSession = ready.session
                pendingSession = ready.sequenced == true ? ready.session : nil
                if ready.buffered == true {
                    recoveryDeadline = .now.advanced(by: .seconds(WatchVoiceTiming.deliverySeconds))
                }
                return .macVoiceStarted(ready.session)
            }
        }
        return (try? JSONDecoder().decode(ControlReply.self, from: reply)) ?? .failure(.invalidRequest)
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
}
