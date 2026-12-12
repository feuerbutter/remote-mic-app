import ApplicationServices
import Foundation
import Network
import OSLog
import Security

/// A saved pairing or a running listener alone cannot establish presence.
public enum CompanionStatus: Sendable {
    case idle, off, waiting, unavailable
    case needsAccessibility, needsInput, needsApp, busy
    case ready, dictating
}

/// The phone already keeps this invitation in its Keychain. Keep the same
/// Bonjour name and PSK across listener lifetimes until an explicit reset.
struct MacPairingStore {
    let service: String

    init(service: String = (Bundle.main.bundleIdentifier ?? "com.sayall.control") + ".companion-pairing") {
        self.service = service
    }

    private var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: "local-host"]
    }

    func invitation(reset: Bool) throws -> (value: ControlInvitation, created: Bool) {
        if !reset {
            var query = item
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess {
                guard let data = result as? Data,
                      let value = ControlInvitation(code: String(decoding: data, as: UTF8.self))
                else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode)) }
                return (value, false)
            }
            // A locked or denied Keychain must not silently replace a working pairing.
            guard status == errSecItemNotFound else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
        }
        let value = ControlInvitation()
        let payload = [kSecValueData as String: Data(value.code.utf8)]
        var status = reset ? SecItemUpdate(item as CFDictionary, payload as CFDictionary) : errSecItemNotFound
        if status == errSecItemNotFound {
            var addition = item.merging(payload) { _, new in new }
            addition[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(addition as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return (value, true)
    }
}

@MainActor
final class ControlHost: ObservableObject {
    enum State { case stopped, starting, ready, unavailable }

    @Published private(set) var state = State.stopped {
        didSet { refreshStatus() }
    }
    @Published private(set) var status = CompanionStatus.idle
    private var lastContact: ContinuousClock.Instant?
    private var statusRefresh: Task<Void, Never>?
    @Published private(set) var invitation: ControlInvitation?
    @Published private(set) var needsPairing = true
    @Published private(set) var receivedRequest = false
    @Published private(set) var pairingUnavailable = false
    @Published private(set) var inputProblem = false
    var onNeedsAttention: () -> Void = {}

    @Published var dictationMode: DictationMode {
        didSet { UserDefaults.standard.set(dictationMode.rawValue, forKey: "companionDictationMode") }
    }

    init(
        syntheticEventMarker: Int64? = nil,
        store: MacPairingStore = MacPairingStore(),
        defaults: UserDefaults = .standard,
        setPowerInput: @escaping (Bool) -> Bool = { _ in true },
        canStartDictation: @escaping () -> Bool = { true },
        onDictationActivityChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.store = store
        self.defaults = defaults
        self.setPowerInput = setPowerInput
        self.canStartDictation = canStartDictation
        actions = MacActions(syntheticEventMarker: syntheticEventMarker)
        dictationMode = UserDefaults.standard.string(forKey: "companionDictationMode")
            .flatMap(DictationMode.init(rawValue:)) ?? .automatic
        actions.nativeDictation.onDictationActivityChanged = { [weak self] active in
            onDictationActivityChanged(active)
            self?.refreshStatus()
        }
    }

    private var listener: NWListener?
    private let store: MacPairingStore
    private let defaults: UserDefaults
    private let setPowerInput: (Bool) -> Bool
    private let canStartDictation: () -> Bool
    private var powerRequested = false
    private var operation = 0
    private let pairedKey = "companionReceivedAuthenticatedRequest"
    private var connections: [UUID: NWConnection] = [:]
    private var voiceStreams: [UUID: UUID] = [:]
    // Only a negotiated Watch stream may reconnect after the phone suspends.
    // The dictation watchdog, focus checks and listener shutdown still apply.
    private var bufferedWatchID: UUID?
    private var sequencedWatchID: UUID?
    private var watchInbox = WatchVoiceInbox()
    private let actions: MacActions
    private let log = Logger(subsystem: "com.sayall.companion-control", category: "host")

    private func recordContact() {
        lastContact = .now
        // Audio packets also renew contact. Never run the readiness checks
        // or allocate a new task for each packet.
        guard statusRefresh == nil else { return }
        refreshStatus()
        statusRefresh = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                self.refreshStatus()
            }
        }
    }

    func refreshStatus(now: ContinuousClock.Instant = .now) {
        let next: CompanionStatus
        switch state {
        case .stopped: next = .off
        case .unavailable: next = .unavailable
        case .starting: next = .waiting
        case .ready:
            if actions.nativeDictation.isActive {
                next = .dictating
            } else if let lastContact, lastContact.duration(to: now) < CompanionPresence.lifetime {
                next = actions.nativeDictation.readiness(mode: dictationMode, canStart: canStartDictation)
            } else {
                clearContact()
                next = .waiting
            }
        }
        if status != next { status = next }
    }

    private func clearContact() {
        lastContact = nil
        statusRefresh?.cancel()
        statusRefresh = nil
    }

    func start() {
        guard state != .ready, state != .starting else { return }
        begin(reset: false)
    }

    func powerOn() {
        powerRequested = true
        if state == .ready {
            applyPowerInput()
        } else {
            start()
        }
    }

    func resetPairing() {
        closeListener()
        begin(reset: true)
    }

    private func begin(reset: Bool) {
        operation += 1
        pairingUnavailable = false
        state = .starting
        log.info("listener operation_id=\(self.operation) phase=starting reset=\(reset) power=\(self.powerRequested)")
        let invitation: ControlInvitation
        do {
            let stored = try store.invitation(reset: reset)
            invitation = stored.value
            if stored.created { defaults.set(false, forKey: pairedKey) }
            needsPairing = !defaults.bool(forKey: pairedKey)
        } catch {
            pairingUnavailable = true
            log.error("listener operation_id=\(self.operation) phase=pairing_failed error_code=\((error as NSError).code)")
            fail()
            return
        }
        do {
            let listener = try NWListener(using: ControlConnection.parameters(invitation))
            listener.service = .init(name: invitation.serviceName, type: ControlInvitation.serviceType)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        guard self.state == .starting else { return }
                        self.invitation = invitation
                        self.state = .ready
                        self.log.notice("listener operation_id=\(self.operation) ready accessibility=\(AXIsProcessTrusted(), privacy: .public)")
                        if self.powerRequested { self.applyPowerInput() }
                    case .failed, .waiting:
                        self.fail()
                    default:
                        break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener, self.state == .ready
                    else { connection.cancel(); return }
                    self.accept(connection)
                }
            }
            self.listener = listener
            listener.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak listener] in
                guard let self, let listener, self.listener === listener, self.state == .starting else { return }
                self.log.error("listener operation_id=\(self.operation) start_timeout")
                self.fail()
            }
        } catch {
            fail()
        }
    }

    private func applyPowerInput() {
        inputProblem = !setPowerInput(true)
        refreshStatus()
        log.notice("listener operation_id=\(self.operation) power_input_ready=\(!self.inputProblem) needs_pairing=\(self.needsPairing)")
        if needsPairing || inputProblem || !AXIsProcessTrusted() { onNeedsAttention() }
    }

    private func fail() {
        let show = powerRequested
        stop()
        // A retry from the window should finish the original Power request.
        powerRequested = show
        state = .unavailable
        log.error("listener operation_id=\(self.operation) unavailable")
        if show { onNeedsAttention() }
    }

    func stop() {
        closeListener()
        if powerRequested || inputProblem { inputProblem = !setPowerInput(false) }
        powerRequested = false
        state = .stopped
    }

    private func closeListener() {
        clearContact()
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        voiceStreams.removeAll()
        bufferedWatchID = nil
        sequencedWatchID = nil
        watchInbox = WatchVoiceInbox()
        actions.reset()
        if state != .stopped { log.info("listener operation_id=\(self.operation) stopped") }
        invitation = nil
        receivedRequest = false
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 16 else { connection.cancel(); return }
        let id = UUID()
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, let connection = self.connections[id] else { return }
                switch state {
                case .ready:
                    guard ControlConnection.authenticated(connection) else {
                        self.close(id)
                        return
                    }
                    self.receive(id, on: connection)
                case .failed, .cancelled:
                    self.log.debug("peer disconnected before completion")
                    self.close(id)
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.voiceStreams[id] == nil else { return }
            self.close(id)
        }
    }

    private func receive(_ id: UUID, on connection: NWConnection) {
        ControlConnection.receive(ControlRequest.self, on: connection) { [weak self] request in
            Task { @MainActor in
                guard let self, self.connections[id] != nil else { return }
                guard let request else { self.close(id); return }
                guard self.allows(request, on: id) else {
                    if case .watchPacket = request.command {
                        ControlConnection.send(ControlReply.failure(.macVoiceInterrupted), on: connection) { _ in
                            Task { @MainActor in self.close(id) }
                        }
                    } else { self.close(id) }
                    return
                }
                self.recordContact()
                if !self.receivedRequest {
                    self.receivedRequest = true
                    self.needsPairing = false
                    self.defaults.set(true, forKey: self.pairedKey)
                    self.log.notice("listener operation_id=\(self.operation) authenticated_request")
                }
                let buffered = request.voiceSource == .watch && request.bufferedWatch == true
                if case .watchPacket(let packet) = request.command {
                    await self.receiveWatch(packet, id: id, connection: connection)
                    return
                }
                if buffered, request.command != .startMacVoice, let session = self.bufferedWatchID {
                    self.voiceStreams[id] = session
                    self.log.notice("watch transport resumed")
                }
                var reply: ControlReply
                if request.command == .startMacVoice && !self.canStartDictation() {
                    self.log.notice("mac voice rejected reason=existing_audio_session")
                    reply = .failure(.macVoiceBusy)
                } else {
                    reply = await self.actions.run(
                        request.command, source: request.voiceSource, mode: self.dictationMode, bufferedWatch: buffered
                    )
                }
                guard self.connections[id] != nil else {
                    if case .macVoiceStarted(let session) = reply {
                        self.actions.cancelVoice(session, reason: "disconnected_during_start")
                    }
                    return
                }
                let outcome: String
                if case .failure(let failure) = reply { outcome = failure.rawValue } else { outcome = "accepted" }
                if (request.command.logName != "mac_voice_audio" && request.command != .ping) || reply != .accepted {
                    self.log.info("kind=\(request.command.logName, privacy: .public) result=\(outcome, privacy: .public)")
                }
                if request.voiceSource != nil, case .macVoiceStarted(let session) = reply {
                    self.voiceStreams[id] = session
                    self.bufferedWatchID = buffered ? session : nil
                    self.sequencedWatchID = nil
                    if buffered && request.sequencedWatch == true {
                        self.sequencedWatchID = session
                        self.watchInbox = WatchVoiceInbox()
                        await self.watchInbox.begin(session)
                        reply = .sequencedWatchStarted(session)
                    } else if buffered { reply = .bufferedWatchStarted(session) }
                }
                if buffered || request.command == .startMacVoice {
                    let limit = buffered ? WatchVoiceTiming.sessionSeconds + 5 : 95
                    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(limit)) { [weak self] in self?.close(id) }
                }
                let keepReading: Bool
                switch (request.command, reply) {
                case (.startMacVoice, .macVoiceStarted), (.startMacVoice, .bufferedWatchStarted),
                     (.startMacVoice, .sequencedWatchStarted), (.macVoiceAudio, .accepted):
                    keepReading = self.voiceStreams[id] != nil
                default:
                    keepReading = false
                    if self.voiceStreams[id] == self.bufferedWatchID { self.bufferedWatchID = nil }
                }
                let response = reply
                ControlConnection.send(response, on: connection) { [weak self] sent in
                    Task { @MainActor in
                        guard let self, self.connections[id] != nil else { return }
                        if !sent, case .bufferedWatchStarted = response { self.bufferedWatchID = nil }
                        if !sent, case .sequencedWatchStarted = response { self.bufferedWatchID = nil }
                        if sent && keepReading {
                            self.receive(id, on: connection)
                        } else {
                            self.close(id)
                        }
                    }
                }
            }
        }
    }

    // Preserve the sequence number all the way to the playback boundary.
    // An authenticated replacement socket can obtain a pending or completed
    // reply, even if the iPhone was suspended just as it sent the last batch.
    private func receiveWatch(_ packet: WatchVoiceDelivery, id: UUID, connection: NWConnection) async {
        if voiceStreams[id] == nil {
            voiceStreams[id] = packet.session
            log.notice("watch sequenced transport resumed packet=\(packet.index)")
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(WatchVoiceTiming.sessionSeconds)) { [weak self] in
                self?.close(id)
            }
        }
        let mode = dictationMode
        let reply = await watchInbox.receive(packet) { [actions] command in
            await actions.run(command, source: .watch, mode: mode, bufferedWatch: true)
        }
        guard connections[id] != nil else { return }
        let reading: Bool
        if case .audio = packet.payload, reply == .accepted {
            reading = true
        } else {
            reading = false
            log.notice("watch packet terminal index=\(packet.index) accepted=\(reply == .accepted)")
        }
        ControlConnection.send(reply, on: connection) { [weak self] sent in
            Task { @MainActor in
                guard let self, self.connections[id] != nil else { return }
                if sent && reading { self.receive(id, on: connection) }
                else { self.close(id) }
            }
        }
    }

    private func allows(_ request: ControlRequest, on connection: UUID) -> Bool {
        if case .watchPacket(let packet) = request.command {
            guard packet.sequenced == true, packet.session == sequencedWatchID else { return false }
            if let stream = voiceStreams[connection] { return stream == packet.session && request.voiceSource == nil }
            return request.voiceSource == .watch && request.bufferedWatch == true
        }
        if let session = voiceStreams[connection] {
            guard session != sequencedWatchID else { return false }
            switch request.command {
            case .macVoiceAudio(let id, _), .finishMacVoice(let id), .cancelMacVoice(let id), .endMacVoice(let id, _):
                return session == id && request.voiceSource == nil
            default:
                return false
            }
        }
        if request.bufferedWatch == true {
            guard request.voiceSource == .watch else { return false }
            switch request.command {
            case .startMacVoice: return true
            case .macVoiceAudio(let id, _), .endMacVoice(let id, _):
                return bufferedWatchID == id && sequencedWatchID != id
            default: return false
            }
        }
        return request.voiceSource == nil || request.command == .startMacVoice
    }

    private func close(_ id: UUID) {
        if let session = voiceStreams.removeValue(forKey: id), session != bufferedWatchID {
            actions.cancelVoice(session, reason: "stream_closed")
        }
        connections.removeValue(forKey: id)?.cancel()
    }
}

private extension ControlCommand {
    var logName: String {
        switch self {
        case .ping: return "ping"
        case .action(let action): return action.rawValue
        case .scroll: return "scroll"
        case .listApps: return "list_apps"
        case .switchApp: return "switch_app"
        case .cycleApps: return "cycle_apps"
        case .confirmApp: return "confirm_app"
        case .cancelApp: return "cancel_app"
        case .beginDictation: return "begin_dictation"
        case .insertDictation: return "insert_dictation"
        case .cancelDictation: return "cancel_dictation"
        case .startMacVoice: return "mac_voice_start"
        case .macVoiceAudio: return "mac_voice_audio"
        case .finishMacVoice: return "mac_voice_finish"
        case .cancelMacVoice: return "mac_voice_cancel"
        case .endMacVoice: return "mac_voice_end"
        case .watchPacket: return "watch_packet"
        }
    }
}
