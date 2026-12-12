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
    @StateObject private var voice = LiveDictation()
    @ObservedObject private var relay = WatchRelay.shared
    @State private var crownOffset = 0.0
    @State private var busy = false
    @State private var message: LocalizedStringKey?
    @State private var appChoices: [RemoteAppSelection] = []

    var body: some View {
        GeometryReader { display in
            VStack(spacing: 5) {
                remotePad(width: display.size.width - 12, rowHeight: rowHeight(for: display.size.height))
                if busy || (voice.isActive && !voice.listening) { ProgressView().controlSize(.mini) }
                if let message = status {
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

    private var status: LocalizedStringKey? {
        if voice.isActive && relay.waiting {
            return voice.listening ? "Recording on Watch" : "Finishing on Mac…"
        }
        return voice.message ?? message
    }

    private func rowHeight(for displayHeight: CGFloat) -> CGFloat {
        let statusHeight: CGFloat = status == nil ? 0 : 32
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
            case .appSelection, .dictationTarget, .macVoiceStarted, .bufferedWatchStarted:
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

private final class WatchRelay: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = WatchRelay()
    private let log = Logger(subsystem: "com.sayall.companion-control", category: "watch")
    @MainActor private var numberedSession: UUID?
    @MainActor private var nextIndex = 0
    @MainActor private var recoveryDeadline: ContinuousClock.Instant?
    @MainActor @Published private(set) var waiting = false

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
        let delivery = WatchVoiceDelivery(index: nextIndex, payload: payload)
        nextIndex += 1
        var deadline = recoveryDeadline
        if case .end = payload, deadline != nil {
            deadline = .now.advanced(by: .seconds(WatchVoiceTiming.drainSeconds))
        }
        defer { waiting = false }
        return await delivery.transmit(retryUntil: deadline, onWaiting: { [weak self] in
            Task { @MainActor in
                guard let self, self.nextIndex == delivery.index + 1 else { return }
                self.waiting = true
            }
        }, send: transmit)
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
            let request = ControlRequest(command, voiceSource: start ? .watch : nil, bufferedWatch: start)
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
                numberedSession = ready.session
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
