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
    @StateObject private var voice = LiveDictation()
    @State private var crownOffset = 0.0
    @State private var busy = false
    @State private var message: LocalizedStringKey?
    @State private var appChoices: [RemoteAppSelection] = []

    var body: some View {
        GeometryReader { display in
            VStack(spacing: 5) {
                remotePad(width: display.size.width - 12, rowHeight: rowHeight(for: display.size.height))
                if busy || (voice.isActive && !voice.listening) { ProgressView().controlSize(.mini) }
                if let message = voice.message ?? message {
                    Text(message).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.container, edges: .horizontal)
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
    }

    private func rowHeight(for displayHeight: CGFloat) -> CGFloat {
        let statusHeight: CGFloat = (voice.message ?? message) == nil ? 0 : 32
        let progressHeight: CGFloat = busy || (voice.isActive && !voice.listening) ? 19 : 0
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
            case .appSelection, .dictationTarget, .macVoiceStarted:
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

private final class WatchRelay: NSObject, WCSessionDelegate {
    static let shared = WatchRelay()

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func send(_ command: ControlCommand) async -> ControlReply? {
        let session = WCSession.default
        guard session.activationState == .activated else { return nil }
        let data: Data
        if case let .macVoiceAudio(id, pcm) = command {
            guard let batch = WatchVoiceBatch(session: id, pcm: pcm),
                  let bytes = try? batch.encoded(), bytes.count <= WatchVoiceBatch.maximumWire else { return nil }
            data = bytes
        } else {
            guard let bytes = try? JSONEncoder().encode(ControlRequest(command)),
                  bytes.count <= ControlFrame.maximumLength else { return nil }
            data = bytes
        }
        return await withCheckedContinuation { continuation in
            session.sendMessageData(data) { reply in
                continuation.resume(returning: try? JSONDecoder().decode(ControlReply.self, from: reply))
            } errorHandler: { _ in
                continuation.resume(returning: nil)
            }
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
}
