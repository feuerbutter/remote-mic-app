import SwiftUI

@MainActor
final class PhoneRemoteModel: ObservableObject {
    private let relay = PhoneRelay.shared
    private let discovery = PairedMacDiscovery()
    private var active = false
    private let speech = PhoneSpeech()
    private var target: UUID?
    private var voiceGeneration: UUID?
    @Published private(set) var paired = PhoneRelay.shared.pairing != nil
    @Published private(set) var macResponded = false
    @Published private(set) var busy = false
    @Published private(set) var recording = false
    @Published private(set) var message: LocalizedStringKey?
    @Published private(set) var unsentText: String?
    @Published private(set) var appChoices: [RemoteAppSelection] = []

    func setActive(_ active: Bool) {
        self.active = active
        discovery.stop()
        macResponded = false
        guard active, let invitation = relay.pairing else { return }
        paired = true
        discovery.start(invitation) { [weak self] responded in
            self?.macResponded = responded
        }
    }

    func pair(_ code: String) {
        guard let invitation = ControlInvitation(code: code) else {
            message = "This pairing code is invalid."
            return
        }
        perform(.ping, using: invitation) {
            guard self.relay.save(invitation) else {
                self.message = "The iPhone could not save this pairing."
                return
            }
            self.paired = true
            self.setActive(self.active)
            self.macResponded = self.active
        }
    }

    func forget() {
        guard relay.forget() else {
            message = "The iPhone could not remove this pairing."
            return
        }
        paired = false
        discovery.stop()
        macResponded = false
        message = nil
        unsentText = nil
        appChoices = []
    }

    func checkConnection() {
        macResponded = false
        perform(.ping) { self.macResponded = true }
    }

    func send(_ action: MacAction) { perform(.action(action)) {} }

    func listApps() { perform(.listApps) {} }

    func switchTo(_ app: RemoteAppSelection) { perform(.switchApp(app.token)) {} }

    func closeAppPicker() { appChoices = [] }

    func sendScroll(_ command: ControlCommand) async -> ControlReply? { await relay.send(command) }

    func scrollFailed(_ reply: ControlReply?) {
        showFailure(reply ?? .failure(.unreachable))
    }

    private func perform(
        _ command: ControlCommand, using invitation: ControlInvitation? = nil,
        onAccept: @escaping () -> Void
    ) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            let reply = await relay.send(command, using: invitation)
            busy = false
            if invitation == nil {
                macResponded = active && reply != .failure(.unreachable) && reply != .failure(.unpaired)
            }
            switch reply {
            case .accepted: onAccept()
            case .appList(let choices): appChoices = choices
            case .failure(.noSwitchableApps):
                appChoices = []
                showFailure(reply)
            default: showFailure(reply)
            }
        }
    }

    func toggleDictation() {
        guard !busy else { return }
        if recording {
            finishDictation()
        } else {
            beginDictation()
        }
    }

    func cancelSpeech() {
        guard voiceGeneration != nil else { return }
        resetSpeech()
        message = "Dictation canceled."
    }

    private func beginDictation() {
        let startedAt = ContinuousClock.now
        let generation = UUID()
        voiceGeneration = generation
        busy = true
        unsentText = nil
        message = nil
        Task {
            do {
                let recognizer = try await speech.prepare()
                guard voiceGeneration == generation else { return }
                let reply = await relay.send(.beginDictation)
                guard voiceGeneration == generation else {
                    if case .dictationTarget(let token) = reply { _ = await relay.send(.cancelDictation(token)) }
                    return
                }
                guard case .dictationTarget(let token) = reply else {
                    resetSpeech()
                    showFailure(reply)
                    return
                }
                target = token
                try speech.start(using: recognizer, startedAt: startedAt)
                busy = false
                recording = true
            } catch {
                guard voiceGeneration == generation else { return }
                resetSpeech()
                switch error as? PhoneSpeech.SpeechFailure {
                case .permission: message = "Allow microphone and speech recognition access on your iPhone."
                case .unavailable: message = "On-device speech recognition is unavailable for this language."
                default: message = "The iPhone microphone could not start."
                }
            }
        }
    }

    private func finishDictation() {
        guard let generation = voiceGeneration, let target else { return }
        busy = true
        recording = false
        Task {
            let text = await speech.finish()
            guard voiceGeneration == generation else { return }
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                resetSpeech()
                message = "No final speech result. Try speaking again."
                return
            }
            self.target = nil
            let reply = await relay.send(.insertDictation(target, text))
            guard voiceGeneration == generation else { return }
            resetSpeech()
            if case .accepted = reply {
                message = "Text submitted to the Mac."
            } else {
                unsentText = text
                showFailure(reply)
            }
        }
    }

    private func resetSpeech() {
        if let target { Task { _ = await relay.send(.cancelDictation(target)) } }
        target = nil
        voiceGeneration = nil
        recording = false
        busy = false
        speech.cancel()
    }

    private func showFailure(_ reply: ControlReply) {
        if case .failure(let failure) = reply {
            message = failure.message
        } else {
            message = ControlFailure.invalidRequest.message
        }
    }
}
