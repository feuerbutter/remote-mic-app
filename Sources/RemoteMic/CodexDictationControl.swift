import AppKit
import ApplicationServices

/// Pin the original window. The generic Stop button belongs to the task,
/// and Cancel dictation would discard the user's draft.
final class CodexDictationControl {
    enum StopAction { case skip, shortcut, click, press }

    enum State: Equatable {
        case idle, recording, finishing, unknown

        init(label: String) {
            switch label.lowercased() {
            case "dictate", "start dictation", "听写", "开始听写": self = .idle
            case "stop dictation", "停止听写": self = .recording
            case "finishing dictation", "正在完成听写": self = .finishing
            default: self = .unknown
            }
        }

        func stopAction(enabled: Bool, sameForegroundWindow: Bool, multipleEditors: Bool = false) -> StopAction {
            guard self == .recording, enabled else { return .skip }
            // Never send a keystroke to the app or window the user switched to.
            guard sameForegroundWindow else { return .press }
            return multipleEditors ? .click : .shortcut
        }
    }

    /// The main editor's idle Dictate button can precede the recording
    /// question prompt in the same window. A shortcut can toggle the other editor.
    struct Controls<Button> {
        private(set) var state: State = .unknown
        private(set) var button: Button?
        private(set) var count = 0

        mutating func observe(_ candidate: State, button: Button) {
            guard candidate != .unknown else { return }
            count += 1
            guard state != .recording, state == .unknown || candidate != .idle else { return }
            state = candidate
            self.button = button
        }
    }

    private let app: NSRunningApplication
    private let root: AXUIElement
    private let window: AXUIElement?
    private var stopButton: AXUIElement?
    private var multipleEditors = false
    private(set) var canBeginDoubleTap = false

    init(app: NSRunningApplication) {
        self.app = app
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.06)
        self.root = root
        window = Self.focusedWindow(root)
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

    private static func focusedWindow(_ root: AXUIElement) -> AXUIElement? {
        guard let value = attribute(root, kAXFocusedWindowAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private var sameForegroundWindow: Bool {
        guard app.isActive, !app.isTerminated else { return false }
        guard let window else { return true }
        guard let current = Self.focusedWindow(root) else { return false }
        return CFEqual(current, window)
    }

    private static func state(_ button: AXUIElement) -> State {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
            guard let label = attribute(button, key) as? String else { continue }
            let state = State(label: label)
            if state != .unknown { return state }
        }
        return .unknown
    }

    private func controls() -> Controls<AXUIElement> {
        var result = Controls<AXUIElement>()
        guard !app.isTerminated, let window else { return result }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.10
        var pending = [window]
        // Visit the composer end of the accessibility tree first. Never read
        // text values or walk the contents of the editor or conversation.
        var remaining = 650
        while remaining > 0 {
            remaining -= 1
            guard ProcessInfo.processInfo.systemUptime < deadline, let item = pending.popLast() else { break }
            let role = Self.attribute(item, kAXRoleAttribute) as? String
            if role == kAXButtonRole {
                result.observe(Self.state(item), button: item)
                if result.count > 1 && result.state == .recording { break }
                // Inspect the adjacent prompt too. Bound extra work on every
                // single-editor press independently of conversation length.
                if result.count > 0 { remaining = min(remaining, 96) }
                continue
            }
            if role == kAXTextAreaRole || role == kAXTextFieldRole || role == kAXStaticTextRole ||
                role == kAXImageRole || role == "AXLink" { continue }
            pending.append(contentsOf: Self.attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        }
        return result
    }

    func start(shortcut: () -> Bool) -> Bool {
        let found = controls()
        multipleEditors = found.count > 1
        let state = found.state
        // A previous missed stop can leave the composer recording. Do not
        // invert its state by issuing a new start toggle.
        if state == .recording { return true }
        guard sameForegroundWindow, state != .finishing else { return false }
        return shortcut()
    }

    /// AXPress can return success while the composer keeps recording. Use the
    /// actual shortcut only with a fresh, enabled Stop in the original window.
    @discardableResult
    func stop(shortcut: () -> Bool) -> Bool {
        let found = controls()
        multipleEditors = multipleEditors || found.count > 1
        canBeginDoubleTap = found.state == .idle
        guard found.state == .recording, let button = found.button else {
            AppLogger.shared.write("VOICE CODEX stop action=skipped reason=\(found.state)")
            return false
        }
        stopButton = button
        return stop(button, shortcut: shortcut)
    }

    private func stop(_ button: AXUIElement, shortcut: () -> Bool) -> Bool {
        let enabled = Self.attribute(button, kAXEnabledAttribute) as? Bool == true
        let action = Self.state(button).stopAction(
            enabled: enabled, sameForegroundWindow: sameForegroundWindow, multipleEditors: multipleEditors
        )
        let sent: Bool
        switch action {
        case .shortcut: sent = shortcut()
        case .click:
            sent = KeyboardInjector.clickVisibleButton(button) {
                sameForegroundWindow && Self.state(button) == .recording
            }
        case .press: sent = AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
        case .skip: return false
        }
        AppLogger.shared.write("VOICE CODEX stop action=\(action) result=\(sent ? "submitted" : "failed")")
        return sent
    }

    func retryIfStillRecording(shortcut: () -> Bool) {
        guard let previous = stopButton else { return }
        stopButton = nil
        let found = controls()
        AppLogger.shared.write("VOICE CODEX stop check=\(found.state)")
        guard found.state == .recording, let current = found.button, CFEqual(previous, current) else { return }
        multipleEditors = multipleEditors || found.count > 1
        _ = stop(current, shortcut: shortcut)
    }
}
