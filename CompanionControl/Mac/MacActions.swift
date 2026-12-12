import AppKit
import ApplicationServices
import Combine

@MainActor
final class MacActions {
    private struct DictationTarget {
        let token: UUID
        let application: pid_t
        let element: AXUIElement
        let expiration: ContinuousClock.Instant
    }

    private struct AppSelection {
        let origin: pid_t
        let candidates: [pid_t]
        let index: Int
        let token: UUID
        let expires: ContinuousClock.Instant
    }

    private let workspace = NSWorkspace.shared
    private let nativeDictation: NativeDictation
    private var target: DictationTarget?
    private var appSelection: AppSelection?
    private var appTargets: [UUID: NSRunningApplication] = [:]
    private var recentApps: [pid_t] = []
    private var activationObserver: AnyCancellable?

    init(syntheticEventMarker: Int64?, onDictationActivityChanged: @escaping (Bool) -> Void) {
        nativeDictation = NativeDictation(
            syntheticEventMarker: syntheticEventMarker,
            onDictationActivityChanged: onDictationActivityChanged
        )
        remember(workspace.frontmostApplication)
        activationObserver = workspace.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self?.remember(app)
            }
    }

    func reset() {
        target = nil
        appSelection = nil
        appTargets.removeAll()
        nativeDictation.cancel()
    }

    private func remember(_ app: NSRunningApplication?) {
        guard let app, app.activationPolicy == .regular else { return }
        let pid = app.processIdentifier
        recentApps.removeAll { $0 == pid }
        recentApps.insert(pid, at: 0)
        if recentApps.count > 40 { recentApps.removeLast() }
    }

    func cancelVoice(_ session: UUID, reason: String) {
        nativeDictation.cancel(id: session, reason: reason)
    }

    func run(_ command: ControlCommand, source: VoiceSource?, mode: DictationMode,
             bufferedWatch: Bool = false) async -> ControlReply {
        switch command {
        case .ping:
            return .accepted
        case let .cancelDictation(token):
            if target?.token == token { target = nil }
            return .accepted
        case let .endMacVoice(id, report) where report.reason != .finished:
            return await nativeDictation.end(id: id, report: report)
        case let .cancelMacVoice(id):
            nativeDictation.cancel(id: id)
            return .accepted
        case let .cancelApp(token):
            if appSelection?.token == token { appSelection = nil }
            return .accepted
        default:
            break
        }

        guard AXIsProcessTrusted() else { return .failure(.permissionRequired) }
        guard workspace.frontmostApplication?.bundleIdentifier != "com.apple.loginwindow" else {
            return .failure(.eventUnavailable)
        }
        switch command {
        case let .endMacVoice(id, report):
            return await nativeDictation.end(id: id, report: report)
        case .startMacVoice:
            return await nativeDictation.start(source: source, mode: mode, bufferedWatch: bufferedWatch)
        case .watchPacket:
            return .failure(.invalidRequest) // Handled by the authenticated stream inbox.
        case let .macVoiceAudio(id, data):
            return await nativeDictation.append(data, id: id)
        case let .finishMacVoice(id):
            return await nativeDictation.finish(id: id)
        case .scroll(let lines):
            let limit = ScrollSteps.maximumBatch
            guard (-limit...limit).contains(lines), lines != 0 else { return .failure(.invalidRequest) }
            return wheel(lines) ? .accepted : .failure(.eventUnavailable)
        case .listApps:
            return listApps()
        case .switchApp(let token):
            guard let app = appTargets[token], !app.isTerminated else {
                return .failure(.appSelectionExpired)
            }
            return app.isActive || app.activate() ? .accepted : .failure(.eventUnavailable)
        case .cycleApps(let token):
            return cycleApps(after: token)
        case .confirmApp(let token):
            return confirmApp(token)
        case .action(let action):
            return dispatch(action) ? .accepted : .failure(.eventUnavailable)
        case .beginDictation:
            guard let (application, element) = editableFocus() else { return .failure(.noEditableField) }
            let token = UUID()
            target = DictationTarget(
                token: token, application: application, element: element,
                expiration: ContinuousClock.now.advanced(by: .seconds(180))
            )
            return .dictationTarget(token)
        case let .insertDictation(token, text):
            return insert(text, token: token)
        case .ping, .cancelDictation, .cancelApp, .cancelMacVoice:
            return .accepted
        }
    }

    private func listApps() -> ControlReply {
        let origin = workspace.frontmostApplication?.processIdentifier
        let apps = workspace.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
                && $0.bundleIdentifier != Bundle.main.bundleIdentifier && $0.processIdentifier != origin
        }
        let recentOrder = Dictionary(uniqueKeysWithValues: recentApps.enumerated().map { ($0.element, $0.offset) })
        let ordered = apps.sorted { first, second in
            let a = recentOrder[first.processIdentifier, default: Int.max]
            let b = recentOrder[second.processIdentifier, default: Int.max]
            if a != b { return a < b }
            return (first.localizedName ?? "").localizedStandardCompare(second.localizedName ?? "") == .orderedAscending
        }
        appTargets = appTargets.filter { !$0.value.isTerminated }
        let tokens = Dictionary(uniqueKeysWithValues: appTargets.map { ($0.value.processIdentifier, $0.key) })
        let choices = ordered.compactMap { app -> RemoteAppSelection? in
            guard let name = app.localizedName else { return nil }
            let token = tokens[app.processIdentifier] ?? UUID()
            appTargets[token] = app
            return RemoteAppSelection(token: token, name: name, iconPNG: thumbnail(for: app))
        }
        return choices.isEmpty ? .failure(.noSwitchableApps) : ControlFrame.appList(choices)
    }

    private func thumbnail(for app: NSRunningApplication) -> Data? {
        let size = 36
        guard let icon = app.icon?.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let bitmap = CGContext(
                  data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        bitmap.interpolationQuality = .high
        bitmap.draw(icon, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let thumbnail = bitmap.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: thumbnail).representation(using: .png, properties: [:])
    }

    private func cycleApps(after token: UUID?) -> ControlReply {
        guard let origin = workspace.frontmostApplication?.processIdentifier else {
            return .failure(.noSwitchableApps)
        }
        let apps = workspace.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
                && $0.processIdentifier != origin && $0.bundleIdentifier != Bundle.main.bundleIdentifier
        }
        let available = Dictionary(uniqueKeysWithValues: apps.map { ($0.processIdentifier, $0) })
        let choices: [pid_t]
        let start: Int
        if let selection = appSelection, selection.token == token,
           selection.origin == origin, ContinuousClock.now < selection.expires {
            choices = selection.candidates
            start = selection.index + 1
        } else {
            let recent = recentApps.filter { available[$0] != nil }
            choices = recent + apps.map(\.processIdentifier).filter { !recent.contains($0) }
            start = 0
        }
        for offset in choices.indices {
            let index = (start + offset) % choices.count
            guard let name = available[choices[index]]?.localizedName else { continue }
            let next = UUID()
            appSelection = AppSelection(
                origin: origin, candidates: choices, index: index, token: next,
                expires: ContinuousClock.now.advanced(by: .seconds(30))
            )
            return .appSelection(RemoteAppSelection(token: next, name: name))
        }
        appSelection = nil
        return .failure(.noSwitchableApps)
    }

    private func confirmApp(_ token: UUID) -> ControlReply {
        guard let selection = appSelection, selection.token == token else {
            return .failure(.appSelectionExpired)
        }
        appSelection = nil
        guard ContinuousClock.now < selection.expires,
              workspace.frontmostApplication?.processIdentifier == selection.origin,
              let app = NSRunningApplication(processIdentifier: selection.candidates[selection.index]),
              !app.isTerminated else { return .failure(.appSelectionExpired) }
        return app.activate() ? .accepted : .failure(.eventUnavailable)
    }

    private func editableFocus() -> (pid_t, AXUIElement)? {
        guard let application = NSWorkspace.shared.frontmostApplication,
              application.bundleIdentifier != "com.apple.loginwindow",
              application.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }

        let app = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)

        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        guard subrole as? String != kAXSecureTextFieldSubrole else { return nil }

        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        var selectionWritable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &selectionWritable)
        guard selectionWritable.boolValue || role as? String == kAXTextAreaRole
                || role as? String == kAXTextFieldRole else { return nil }
        return (application.processIdentifier, element)
    }

    private func insert(_ text: String, token: UUID) -> ControlReply {
        guard let target, target.token == token else { return .failure(.expired) }
        self.target = nil
        guard ContinuousClock.now < target.expiration else { return .failure(.expired) }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= ControlFrame.maximumTextBytes,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return .failure(.invalidText)
        }
        guard let (application, element) = editableFocus(),
              application == target.application, CFEqual(element, target.element) else {
            return .failure(.targetChanged)
        }
        let outcome = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
        switch outcome {
        case .success:
            return .accepted
        case .attributeUnsupported, .notImplemented:
            return postText(text, to: application) ? .accepted : .failure(.insertionUnavailable)
        default:
            return .failure(.insertionUnavailable)
        }
    }

    private func postText(_ text: String, to application: pid_t) -> Bool {
        guard CGPreflightPostEventAccess(), let source = CGEventSource(stateID: .privateState) else { return false }
        // Keep each composed character intact and prepare all events before sending any.
        var events: [(CGEvent, CGEvent)] = []
        for character in text {
            let units = Array(character.utf16)
            guard units.count <= 20,
                  let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return false }
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            events.append((down, up))
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application else { return false }
        for (down, up) in events {
            down.postToPid(application)
            up.postToPid(application)
        }
        return true
    }

    private func dispatch(_ action: MacAction) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.loginwindow" else { return false }
        switch action {
        case .scrollUp: return wheel(-3)
        case .scrollDown: return wheel(3)
        case .enter: return key(36)
        case .backspace: return key(51)
        case .up: return key(126)
        case .down: return key(125)
        case .newLine: return key(36, flags: .maskShift)
        case .pageUp: return key(116)
        case .pageDown: return key(121)
        case .previousPage: return key(123)
        case .nextPage: return key(124)
        case .lastApp: return key(48, flags: .maskCommand)
        case .missionControl: return key(126, flags: .maskControl)
        }
    }

    private func wheel(_ lines: Int) -> Bool {
        guard let application = workspace.frontmostApplication,
              let location = scrollLocation(for: application.processIdentifier),
              let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(
                  scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                  wheel1: Int32(-lines * 16), wheel2: 0, wheel3: 0
              ),
              workspace.frontmostApplication?.processIdentifier == application.processIdentifier else { return false }
        event.location = location
        event.post(tap: .cghidEventTap)
        return true
    }

    private func scrollLocation(for pid: pid_t) -> CGPoint? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var focusedWindow: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focusedWindow) == .success,
           let focusedWindow, CFGetTypeID(focusedWindow) == AXUIElementGetTypeID(),
           let rect = windowFrame(focusedWindow as! AXUIElement) {
            return CGPoint(x: rect.midX, y: rect.midY)
        }
        // Some apps don't expose a focused window over Accessibility.
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]
        for window in windows ?? [] where window[kCGWindowOwnerPID as String] as? pid_t == pid
            && window[kCGWindowLayer as String] as? Int == 0 {
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.width > 80, frame.height > 80 else { continue }
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        return nil
    }

    private func windowFrame(_ window: AXUIElement) -> CGRect? {
        var rawPosition: CFTypeRef?
        var rawSize: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &rawPosition) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &rawSize) == .success,
              let rawPosition, CFGetTypeID(rawPosition) == AXValueGetTypeID(),
              let rawSize, CFGetTypeID(rawSize) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position),
              AXValueGetValue(rawSize as! AXValue, .cgSize, &size),
              size.width > 80, size.height > 80 else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func key(_ code: CGKeyCode, flags: CGEventFlags = []) -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}
