import AppKit
import Combine
import SayAllCompanionHost
import SayAllMacRemoteCore

enum VoiceSessionWarningLevel: String, Equatable {
    case none
    case warning
    case critical

    static func resolve(elapsed: TimeInterval, model: XiaomiRemoteModel) -> Self {
        guard model == .rc001 || model == .rc003 else { return .none }
        if elapsed >= 57 { return .critical }
        if elapsed >= 53 { return .warning }
        return .none
    }
}

/// Presentation only: a connection is not proof that audio or input permissions are ready.
enum StatusItemPresentation: String, CaseIterable {
    case disconnected
    case connected
    case mobileConnected = "mobile_connected"
    case remoteOff = "remote_off"
    case waiting
    case unavailable
    case needsAccessibility = "needs_accessibility"
    case needsInput = "needs_input"
    case needsApp = "needs_app"
    case busy
    case ready
    case streaming
    case streamingWarning = "streaming_warning"
    case streamingCritical = "streaming_critical"

    var descriptionKey: String {
        switch self {
        case .streamingWarning, .streamingCritical:
            return "status_item.state.streaming"
        default:
            return "status_item.state.\(rawValue)"
        }
    }

    static func resolve(
        physicalConnected: Bool,
        phoneConnected: Bool,
        watchConnected: Bool,
        webState: WebRemoteSessionState,
        isStreaming: Bool,
        voiceWarningLevel: VoiceSessionWarningLevel = .none,
        companion: CompanionStatus = .idle
    ) -> Self {
        if isStreaming {
            switch voiceWarningLevel {
            case .none: return .streaming
            case .warning: return .streamingWarning
            case .critical: return .streamingCritical
            }
        }
        switch companion {
        case .dictating: return .streaming
        case .ready: return .ready
        case .needsAccessibility: return .needsAccessibility
        case .needsInput: return .needsInput
        case .needsApp: return .needsApp
        case .busy: return .busy
        // An explicit Stop wins even if the Xiaomi remote stays on Bluetooth.
        case .off: return .remoteOff
        case .unavailable: return .unavailable
        case .idle, .waiting: break
        }
        if phoneConnected || watchConnected { return .mobileConnected }
        if physicalConnected { return .connected }
        if case .connected = webState { return .connected }
        return companion == .waiting ? .waiting : .disconnected
    }

    static func publisher(
        physicalConnected: AnyPublisher<Bool, Never>,
        phoneConnected: AnyPublisher<Bool, Never>,
        watchConnected: AnyPublisher<Bool, Never>,
        webState: AnyPublisher<WebRemoteSessionState, Never>,
        isStreaming: AnyPublisher<Bool, Never>,
        voiceWarningLevel: AnyPublisher<VoiceSessionWarningLevel, Never>? = nil,
        companion: AnyPublisher<CompanionStatus, Never> = Just(.idle).eraseToAnyPublisher()
    ) -> AnyPublisher<Self, Never> {
        let warning = voiceWarningLevel ?? Just(VoiceSessionWarningLevel.none).eraseToAnyPublisher()
        return Publishers.CombineLatest4(
            physicalConnected, phoneConnected, watchConnected, webState
        )
        .combineLatest(isStreaming, warning, companion)
        .map { connections, streaming, warningLevel, companionStatus in
            resolve(
                physicalConnected: connections.0,
                phoneConnected: connections.1,
                watchConnected: connections.2,
                webState: connections.3,
                isStreaming: streaming,
                voiceWarningLevel: warningLevel,
                companion: companionStatus
            )
        }
        .removeDuplicates()
        .eraseToAnyPublisher()
    }

    enum Badge { case check, dash, cross }

    var badge: Badge? {
        switch self {
        case .ready, .streaming, .mobileConnected: return .check
        case .connected, .needsAccessibility, .needsInput, .needsApp, .busy: return .dash
        case .disconnected, .remoteOff, .waiting, .unavailable: return .cross
        case .streamingWarning, .streamingCritical: return nil
        }
    }

    @MainActor
    func apply(to button: NSStatusBarButton, description: String) {
        let isStreaming = self == .streaming || self == .streamingWarning || self == .streamingCritical
        let resourceName = isStreaming ? "StatusIconActiveTemplate" : "StatusIconTemplate"
        let fallbackSymbol = isStreaming ? "mic.fill" : "dot.radiowaves.left.and.right"
        // Named images are shared. Keep localized descriptions local to this status item.
        let templateImage = (NSImage(named: NSImage.Name(resourceName))?.copy() as? NSImage)
            ?? NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: description)
        let image: NSImage?
        switch self {
        case .streamingWarning:
            image = Self.coloredImage(templateImage, color: .systemYellow)
        case .streamingCritical:
            image = Self.coloredImage(templateImage, color: .systemRed)
        default:
            image = templateImage
            image?.isTemplate = true
        }
        image?.size = NSSize(width: 18, height: 18)
        image?.accessibilityDescription = description
        button.image = image
        button.title = image == nil ? description : ""
        button.contentTintColor = nil
        button.appearsDisabled = self == .disconnected
        button.toolTip = description
        button.setAccessibilityLabel(description)
        StatusBadgeView.update(badge, on: button)
    }

    private static func coloredImage(_ source: NSImage?, color: NSColor) -> NSImage? {
        guard let source else { return nil }
        let image = NSImage(size: source.size)
        image.lockFocus()
        defer { image.unlockFocus() }
        let rect = NSRect(origin: .zero, size: source.size)
        source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        color.set()
        rect.fill(using: .sourceIn)
        image.isTemplate = false
        return image
    }
}

/// Leave the microphone as a native template so macOS can adapt it to the
/// menu bar background. Only the small, non-interactive badge is in color.
@MainActor
private final class StatusBadgeView: NSView {
    private var badge: StatusItemPresentation.Badge = .cross

    static func update(_ badge: StatusItemPresentation.Badge?, on button: NSStatusBarButton) {
        let existing = button.subviews.compactMap { $0 as? StatusBadgeView }.first
        guard let badge else { existing?.removeFromSuperview(); return }
        let view = existing ?? StatusBadgeView()
        if existing == nil {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setAccessibilityElement(false)
            button.addSubview(view)
            NSLayoutConstraint.activate([
                view.widthAnchor.constraint(equalToConstant: 10),
                view.heightAnchor.constraint(equalToConstant: 10),
                view.centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: 6),
                view.centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: 5),
            ])
        }
        view.badge = badge
        view.needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor
        let mark = NSBezierPath()
        switch badge {
        case .check:
            color = .systemGreen
            mark.move(to: NSPoint(x: 2.5, y: 5))
            mark.line(to: NSPoint(x: 4.3, y: 3.2))
            mark.line(to: NSPoint(x: 7.6, y: 7))
        case .dash:
            color = .systemYellow
            mark.move(to: NSPoint(x: 2.7, y: 5))
            mark.line(to: NSPoint(x: 7.3, y: 5))
        case .cross:
            color = .systemRed
            mark.move(to: NSPoint(x: 3.2, y: 3.2))
            mark.line(to: NSPoint(x: 6.8, y: 6.8))
            mark.move(to: NSPoint(x: 3.2, y: 6.8))
            mark.line(to: NSPoint(x: 6.8, y: 3.2))
        }
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.4, dy: 0.4))
        color.setFill()
        circle.fill()
        NSColor.black.withAlphaComponent(0.6).setStroke()
        circle.lineWidth = 0.8
        circle.stroke()
        mark.lineWidth = 1.5
        mark.lineCapStyle = .round
        mark.lineJoinStyle = .round
        NSColor.black.setStroke()
        mark.stroke()
    }
}

@MainActor
enum StatusMenuBatterySection {
    static let itemIdentifier = NSUserInterfaceItemIdentifier("remoteBattery")

    static func update(
        in menu: NSMenu, before anchor: NSMenuItem,
        profiles: [RemoteDeviceProfile], connectedIDs: Set<UUID>,
        levels: [UUID: Int], powerStates: [UUID: RemotePowerState],
        localization: LocalizationStore
    ) {
        guard anchor.menu === menu else { return }
        let connected = profiles.filter { connectedIDs.contains($0.id) }
        let titles = connected.compactMap { profile -> String? in
            let level = levels[profile.id]
            let power = powerStates[profile.id]
            guard RemoteBatteryPresentationPolicy.shouldShowBattery(
                model: profile.model, level: level, powerState: power
            ) else { return nil }

            let value: String
            if let level {
                value = "\(level)%"
            } else if power == .charging {
                value = localization.text("remote.device.power.charging")
            } else if power == .externalPower {
                value = localization.text("remote.device.power.external")
            } else {
                value = localization.text("common.value.unknown")
            }
            if connected.count == 1 {
                return LocalizedMessage("menu.remote_battery", arguments: [value]).text(using: localization)
            }
            let name = RemoteDeviceNamePolicy.displayName(
                for: profile, among: profiles, defaultName: localization.text(profile.model.localizationKey)
            )
            return LocalizedMessage("menu.named_remote_battery", arguments: [name, value]).text(using: localization)
        }

        let items = menu.items.filter { $0.identifier == itemIdentifier }
        guard items.map(\.title) != titles else { return }
        items.forEach(menu.removeItem)
        let index = menu.index(of: anchor)
        for (offset, title) in titles.enumerated() {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.identifier = itemIdentifier
            item.isEnabled = false
            menu.insertItem(item, at: index + offset)
        }
    }
}
