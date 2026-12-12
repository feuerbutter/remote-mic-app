import AppKit
import ApplicationServices

/// Pin the original window. The generic Stop button belongs to the task,
/// and Cancel dictation would discard the user's draft.
final class CodexDictationControl {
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
    }

    private let app: NSRunningApplication
    private let root: AXUIElement
    private let window: AXUIElement?
    private var usedShortcutWithoutControl = false
    private var stopButton: AXUIElement?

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

    private func control() -> (State, AXUIElement?) {
        guard !app.isTerminated, let window else { return (.unknown, nil) }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.10
        var pending = [window]
        // Visit the composer end of the accessibility tree first. Never read
        // text values or walk the contents of the editor or conversation.
        for _ in 0..<650 {
            guard ProcessInfo.processInfo.systemUptime < deadline, let item = pending.popLast() else { break }
            let role = Self.attribute(item, kAXRoleAttribute) as? String
            if role == kAXButtonRole {
                let state = Self.state(item)
                if state != .unknown { return (state, item) }
                continue
            }
            if role == kAXTextAreaRole || role == kAXTextFieldRole || role == kAXStaticTextRole ||
                role == kAXImageRole || role == "AXLink" { continue }
            pending.append(contentsOf: Self.attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        }
        return (.unknown, nil)
    }

    func start(shortcut: () -> Bool) -> Bool {
        let state = control().0
        // A previous missed stop can leave the composer recording. Do not
        // invert its state by issuing a new start toggle.
        if state == .recording { return true }
        guard sameForegroundWindow, state != .finishing else { return false }
        usedShortcutWithoutControl = state == .unknown
        return shortcut()
    }

    /// A tap has no shortcut fallback. Never issue a blind toggle to a
    /// different window or to an idle or finishing composer.
    @discardableResult
    func stop(shortcut: (() -> Bool)? = nil) -> Bool {
        let (state, button) = control()
        switch state {
        case .recording:
            guard let button, Self.state(button) == .recording,
                  Self.attribute(button, kAXEnabledAttribute) as? Bool == true else { return false }
            stopButton = button
            let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
            if result == .actionUnsupported, sameForegroundWindow, Self.state(button) == .recording {
                return shortcut?() ?? false
            }
            AppLogger.shared.write("VOICE CODEX stop action=press result=\(result == .success ? "submitted" : "failed")")
            return result == .success
        case .unknown:
            if usedShortcutWithoutControl && sameForegroundWindow { return shortcut?() ?? false }
            return false
        case .idle, .finishing:
            AppLogger.shared.write("VOICE CODEX stop action=skipped reason=\(state == .idle ? "idle" : "finishing")")
            return false
        }
    }

    func retryIfStillRecording() {
        // The old element is invalidated when the composer finishes or restarts.
        // A new recording's Stop control must never be used as the retry target.
        guard let button = stopButton, !app.isTerminated,
              Self.state(button) == .recording,
              Self.attribute(button, kAXEnabledAttribute) as? Bool == true else { return }
        stopButton = nil
        let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
        AppLogger.shared.write("VOICE CODEX stop action=retry result=\(result == .success ? "submitted" : "failed")")
    }
}
