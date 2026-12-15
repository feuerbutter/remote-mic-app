import AppKit
import ApplicationServices

/// Starts and stops the focused app's composer dictation without sending a message.
public final class ForegroundAppDictation {
    static let claudeStart = [
        "dictate",
        "press and hold to record", "click to record", "start recording", "start dictation",
    ]
    private static let claudeStop = ["stop dictation", "stop recording"]

    private typealias ClaudeControl = (window: AXUIElement, button: AXUIElement, frame: CGRect)

    private enum Trigger {
        case antigravity
        case claude(ClaudeControl?)
    }

    private let app: NSRunningApplication
    private let trigger: Trigger
    private let syntheticEventMarker: Int64?
    private var started = false

    public var logName: String {
        switch trigger {
        case .antigravity: return "antigravity_in_app"
        case .claude: return "claude_in_app"
        }
    }

    private init(app: NSRunningApplication, trigger: Trigger, syntheticEventMarker: Int64?) {
        self.app = app
        self.trigger = trigger
        self.syntheticEventMarker = syntheticEventMarker
    }

    /// A missing or ambiguous Claude control fails this hold locally. Returning
    /// nil would let automatic routing send the audio to a global recognizer.
    public static func preferred(
        in app: NSRunningApplication, syntheticEventMarker: Int64?
    ) -> ForegroundAppDictation? {
        let trigger: Trigger
        switch app.bundleIdentifier {
        case "com.google.antigravity":
            trigger = .antigravity
        case "com.anthropic.claudefordesktop":
            trigger = .claude(claudeControl(in: app))
        default:
            return nil
        }
        return ForegroundAppDictation(app: app, trigger: trigger, syntheticEventMarker: syntheticEventMarker)
    }

    public func toggle() -> Bool {
        started ? stop() : start()
    }

    public func start() -> Bool {
        guard !started, NSWorkspace.shared.frontmostApplication == app else { return false }
        switch trigger {
        case .antigravity:
            started = postAntigravityShortcut()
        case .claude(let control):
            guard let button = control?.button, Self.matches(button, labels: Self.claudeStart) else { return false }
            started = Self.press(button)
        }
        return started
    }

    public func stop() -> Bool {
        guard started, !app.isTerminated else { return false }
        started = false
        switch trigger {
        case .antigravity:
            return postAntigravityShortcut()
        case .claude(let control):
            guard let (window, button, originalFrame) = control else { return false }
            if Self.matches(button, labels: Self.claudeStop) { return Self.press(button) }
            // The renderer may replace the start button when recording begins.
            let nearby = Self.controls(in: window, labels: Self.claudeStop).filter {
                abs($0.frame.midX - originalFrame.midX) < 80 && abs($0.frame.midY - originalFrame.midY) < 80
            }
            guard nearby.count == 1, let stop = nearby.first else { return false }
            return Self.press(stop.button)
        }
    }

    private func postAntigravityShortcut() -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 46, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 46, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = .maskControl
            if let syntheticEventMarker {
                event.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            }
            event.postToPid(app.processIdentifier)
        }
        return true
    }

    private static func claudeControl(
        in app: NSRunningApplication
    ) -> ClaudeControl? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        guard let window = element(root, kAXFocusedWindowAttribute) else { return nil }
        let candidates = controls(in: window, labels: claudeStart)
        let focus = element(root, kAXFocusedUIElementAttribute)
        let field = focus.flatMap { item -> CGRect? in
            guard let role = attribute(item, kAXRoleAttribute) as? String,
                  role == kAXTextAreaRole || role == kAXTextFieldRole else { return nil }
            return frame(item)
        }
        guard let index = claudeButtonIndex(frames: candidates.map { $0.frame }, field: field) else { return nil }
        return (window, candidates[index].button, candidates[index].frame)
    }

    static func claudeButtonIndex(frames: [CGRect], field: CGRect?) -> Int? {
        // Even a single idle button can belong to the other pane while the
        // focused composer is finishing its previous dictation.
        guard let field else { return frames.count == 1 ? 0 : nil }
        let matches = frames.indices.filter { index in
            let button = frames[index]
            return (field.minX...field.maxX).contains(button.midX) &&
                button.midY >= field.minY && button.midY < field.maxY + 100
        }
        return matches.count == 1 ? matches.first : nil
    }

    private static func controls(
        in window: AXUIElement, labels: [String]
    ) -> [(button: AXUIElement, frame: CGRect)] {
        var pending = [window]
        var result: [(AXUIElement, CGRect)] = []
        for _ in 0..<2_000 {
            guard let element = pending.popLast() else { break }
            let role = attribute(element, kAXRoleAttribute) as? String
            if (role == kAXButtonRole || role == kAXCheckBoxRole),
               (attribute(element, kAXEnabledAttribute) as? Bool) == true,
               matches(element, labels: labels),
               let frame = frame(element), !frame.isEmpty {
                result.append((element, frame))
            }
            pending.append(contentsOf: attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        }
        return result
    }

    private static func matches(_ element: AXUIElement, labels: [String]) -> Bool {
        [kAXTitleAttribute, kAXDescriptionAttribute].contains { key in
            guard let name = attribute(element, key) as? String else { return false }
            return labels.contains(name.lowercased())
        }
    }

    private static func press(_ button: AXUIElement) -> Bool {
        guard (attribute(button, kAXEnabledAttribute) as? Bool) == true else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, kAXPositionAttribute),
              let size = attribute(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }

    private static func element(_ owner: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(owner, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }
}
