import ImageIO
import SwiftUI

extension MacAction {
    var label: LocalizedStringKey {
        switch self {
        case .scrollUp: return "Scroll up"
        case .scrollDown: return "Scroll down"
        case .pageUp: return "Page up"
        case .pageDown: return "Page down"
        case .previousPage: return "Left"
        case .nextPage: return "Right"
        case .lastApp: return "Last app"
        case .missionControl: return "Mission Control"
        case .enter: return "Enter"
        case .backspace: return "Delete"
        case .up: return "Up"
        case .down: return "Down"
        case .newLine: return "New line"
        }
    }

    var icon: String {
        switch self {
        case .scrollUp: return "chevron.up"
        case .scrollDown: return "chevron.down"
        case .pageUp: return "arrow.up.to.line"
        case .pageDown: return "arrow.down.to.line"
        case .previousPage: return "arrow.left"
        case .nextPage: return "arrow.right"
        case .lastApp: return "macwindow.on.rectangle"
        case .missionControl: return "rectangle.3.group"
        case .enter: return "checkmark"
        case .backspace: return "delete.left"
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        case .newLine: return "return"
        }
    }
}

extension ControlFailure {
    var message: LocalizedStringKey {
        switch self {
        case .unpaired: return "Pair with the Mac from your iPhone."
        case .unreachable: return "Mac unavailable. Check that it is awake and the remote is running."
        case .permissionRequired: return "The Mac host needs Accessibility access. Check the SayAll Control menu on the Mac."
        case .noEditableField: return "Select a text field on the Mac first."
        case .targetChanged: return "The focused field changed. Start dictation again."
        case .expired: return "Dictation expired. Start it again."
        case .invalidText: return "Use a short, single-line transcription."
        case .insertionUnavailable: return "This Mac field did not accept the text."
        case .eventUnavailable: return "The Mac could not send that action."
        case .invalidRequest: return "Update the Mac and mobile apps to the same build."
        case .noSwitchableApps: return "No other apps are open on the Mac."
        case .appSelectionExpired: return "Choose a Mac app again."
        case .macVoiceUnavailable: return "Open the selected dictation app on the Mac first."
        case .microphoneMuted: return "The microphone is muted. Unmute it and try again."
        case .microphoneNoAudio: return "No microphone signal. Check the microphone and try again."
        case .virtualInputRequired: return "Select SayAll as the input in Mac Sound settings."
        case .macVoiceBusy: return "Mac dictation is already in progress."
        case .microphoneUnavailable: return "Microphone unavailable. Check microphone permission."
        case .macVoiceInterrupted: return "Mac dictation was interrupted. Try again with the same Mac app focused."
        }
    }
}

struct RemoteKey: View {
    let title: LocalizedStringKey
    let symbol: String
    let height: CGFloat
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: min(30, max(16, height * 0.32)), weight: .semibold))
                #if os(iOS)
                Text(title).font(.footnote.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
                #endif
            }
                .frame(maxWidth: .infinity, minHeight: height)
                .background(prominent ? Color.accentColor : Color.primary.opacity(0.09), in: .rect(cornerRadius: 12))
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(.isButton)
        #if os(iOS)
        .hoverEffect()
        #endif
    }
}

struct ScrollStrip: View {
    let compact: Bool
    let width: CGFloat
    let send: (Int) -> Void
    let turnPage: (MacAction) -> Void
    @State private var previous: Double = 0
    @State private var steps = ScrollSteps()

    var body: some View {
        VStack(spacing: 0) {
            pageButton(.pageUp, symbol: "chevron.up")
            VStack(spacing: 6) {
                Spacer(minLength: 0)
                VStack(spacing: 3) {
                    ForEach(0..<3) { _ in Capsule().frame(width: 12, height: 2) }
                }
                if !compact { Text("Scroll").font(.caption2) }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
            .highPriorityGesture(
                DragGesture(minimumDistance: 5)
                    .onChanged { drag in
                        let current = Double(drag.translation.height)
                        let lines = steps.consume(points: previous - current, pointsPerLine: compact ? 6 : 9)
                        previous = current
                        if lines != 0 { send(lines) }
                    }
                    .onEnded { _ in
                        previous = 0
                        steps = ScrollSteps()
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Scroll Mac"))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: send(3)
                case .decrement: send(-3)
                @unknown default: break
                }
            }
            pageButton(.pageDown, symbol: "chevron.down")
        }
        .font(.caption.bold())
        .foregroundStyle(.secondary)
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background(.primary.opacity(0.07), in: .capsule)
    }

    private func pageButton(_ action: MacAction, symbol: String) -> some View {
        Button {
            turnPage(action)
        } label: {
            Image(systemName: symbol)
                .frame(maxWidth: .infinity, minHeight: compact ? 38 : 54)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(action.label))
    }
}

struct RemoteAppPicker: View {
    let choices: [RemoteAppSelection]
    let choose: (RemoteAppSelection) -> Void
    @Environment(\.dismiss) private var dismiss

    #if os(watchOS)
    private let tileSide: CGFloat = 56
    private let iconSide: CGFloat = 32
    private let spacing: CGFloat = 5
    #else
    private let tileSide: CGFloat = 78
    private let iconSide: CGFloat = 48
    private let spacing: CGFloat = 10
    #endif

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: tileSide), spacing: spacing)], spacing: spacing) {
                    ForEach(choices) { app in
                        Button {
                            choose(app)
                            dismiss()
                        } label: {
                            VStack(spacing: 4) {
                                appIcon(app)
                                    .frame(width: iconSide, height: iconSide)
                                Text(app.name)
                                    .font(.caption2)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, minHeight: tileSide)
                            .background(.primary.opacity(0.08), in: .rect(cornerRadius: 12))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(app.name)
                    }
                }
                .padding(.horizontal, spacing)
                .padding(.vertical, spacing)
            }
            .navigationTitle("Switch app")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func appIcon(_ app: RemoteAppSelection) -> some View {
        Group {
            if let bytes = app.iconPNG,
               let source = CGImageSourceCreateWithData(bytes as CFData, nil),
               let icon = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                Image(decorative: icon, scale: 1)
                    .interpolation(.high)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "macwindow")
                    .font(.system(size: iconSide * 0.65))
                    .foregroundStyle(.secondary)
            }
        }
    }
}


@MainActor
final class ScrollDelivery: ObservableObject {
    @Published private(set) var inFlight = false
    private var pending = 0

    func send(
        _ lines: Int, using transmit: @escaping (ControlCommand) async -> ControlReply?,
        onFailure: @escaping (ControlReply?) -> Void
    ) {
        let limit = ScrollSteps.maximumBatch
        pending = max(-limit, min(limit, pending + lines))
        guard !inFlight && pending != 0 else { return }
        inFlight = true
        Task {
            while pending != 0 {
                let count = pending
                pending = 0
                let reply = await transmit(.scroll(count))
                guard reply == .accepted else {
                    pending = 0
                    onFailure(reply)
                    break
                }
            }
            inFlight = false
        }
    }

    func clear() { pending = 0 }
}
