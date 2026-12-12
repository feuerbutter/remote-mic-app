import Foundation
import Network
import Security

enum ControlConnection {
    private static let cipher = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!

    static func parameters(_ invitation: ControlInvitation) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, cipher)
        let key = invitation.key.withUnsafeBytes { DispatchData(bytes: $0) }
        let name = Data(invitation.serviceName.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, name as __DispatchData)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: tls, tcp: tcp)
    }

    static func authenticated(_ connection: NWConnection) -> Bool {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition)
            as? NWProtocolTLS.Metadata else { return false }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata.securityProtocolMetadata) == cipher
    }

    static func receive<T: Decodable & Sendable>(
        _: T.Type,
        on connection: NWConnection,
        completion: @escaping (T?) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, error in
            guard error == nil, let header,
                  let length = ControlFrame.payloadLength(header, allowWatch: T.self == ControlRequest.self) else {
                completion(nil)
                return
            }
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { payload, _, _, error in
                guard error == nil, let payload, payload.count == length else { completion(nil); return }
                guard let value = try? JSONDecoder().decode(T.self, from: payload),
                      ControlFrame.validLength(length, for: value) else { completion(nil); return }
                completion(value)
            }
        }
    }

    static func send<T: Encodable>(
        _ value: T,
        on connection: NWConnection,
        completion: @escaping (Bool) -> Void
    ) {
        guard let frame = try? ControlFrame.encode(value) else { completion(false); return }
        connection.send(content: frame, completion: .contentProcessed { error in completion(error == nil) })
    }
}

#if !os(watchOS)
/// Discover only the saved Mac. A Bonjour advertisement alone never establishes
/// trust. Send a fresh authenticated ping, without putting a user command in a queue.
@MainActor
final class PairedMacDiscovery {
    private var browser: NWBrowser?
    private var probe: ControlClientExchange?
    private var renewal: Task<Void, Never>?
    private var advertised = false

    func start(_ invitation: ControlInvitation, onResponse: @escaping (Bool) -> Void) {
        stop()
        let browser = NWBrowser(for: .bonjour(type: ControlInvitation.serviceType, domain: "local."), using: .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            let present = results.contains { result in
                guard case .service(let name, _, _, _) = result.endpoint else { return false }
                return name == invitation.serviceName
            }
            Task { @MainActor in
                guard let self, let browser, self.browser === browser, present != self.advertised else { return }
                self.advertised = present
                self.renewal?.cancel()
                self.probe?.cancel()
                self.probe = nil
                guard present else { onResponse(false); return }
                self.check(invitation, onResponse: onResponse)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard case .failed = state else { return }
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.stop()
                onResponse(false)
            }
        }
        browser.start(queue: .main)
    }

    private func check(_ invitation: ControlInvitation, onResponse: @escaping (Bool) -> Void) {
        let probe = ControlClientExchange(.ping, invitation: invitation)
        self.probe = probe
        probe.start { [weak self, weak probe] reply in
            Task { @MainActor in
                guard let self, let probe, self.probe === probe else { return }
                self.probe = nil
                self.renewal = Task { [weak self] in
                    do { try await Task.sleep(for: CompanionPresence.interval) } catch { return }
                    self?.check(invitation, onResponse: onResponse)
                }
                onResponse(reply == .accepted)
            }
        }
    }

    func stop() {
        renewal?.cancel()
        renewal = nil
        browser?.cancel()
        browser = nil
        advertised = false
        probe?.cancel()
        probe = nil
    }
}
#endif

final class ControlClientExchange {
    private let connection: NWConnection
    private let request: ControlRequest
    private let queue = DispatchQueue(label: "sayall.control.client")
    private var completion: ((ControlReply) -> Void)?
    private var pendingRequest: UUID?
    private var closed = false

    init(
        _ command: ControlCommand,
        invitation: ControlInvitation,
        endpoint: NWEndpoint? = nil,
        voiceSource: VoiceSource? = nil,
        bufferedWatch: Bool = false,
        sequencedWatch: Bool = false
    ) {
        let destination = endpoint ?? .service(
            name: invitation.serviceName, type: ControlInvitation.serviceType, domain: "local.", interface: nil
        )
        connection = NWConnection(to: destination, using: ControlConnection.parameters(invitation))
        request = ControlRequest(command, voiceSource: voiceSource, bufferedWatch: bufferedWatch,
                                 sequencedWatch: sequencedWatch)
    }

    func start(completion: @escaping (ControlReply) -> Void) {
        queue.async { [self] in
            guard prepare(request, completion: completion) else { return }
            connection.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    guard ControlConnection.authenticated(connection) else {
                        finish(.failure(.unreachable), close: true)
                        return
                    }
                    exchange(request)
                case .failed, .cancelled:
                    finish(.failure(.unreachable), close: true)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func sendNext(_ command: ControlCommand, completion: @escaping (ControlReply) -> Void) {
        queue.async { [self] in
            let next = ControlRequest(command)
            guard request.voiceSource != nil else { completion(.failure(.invalidRequest)); return }
            guard prepare(next, completion: completion) else { return }
            exchange(next)
        }
    }

    func cancel() {
        queue.async { [self] in finish(.failure(.unreachable), close: true) }
    }

    private func prepare(_ request: ControlRequest, completion: @escaping (ControlReply) -> Void) -> Bool {
        guard !closed, pendingRequest == nil else { completion(.failure(.unreachable)); return false }
        self.completion = completion
        pendingRequest = request.id
        let timeout: Int
        if case .watchPacket(let packet) = request.command, case .end = packet.payload {
            timeout = WatchVoiceTiming.drainSeconds
        } else if self.request.bufferedWatch == true, case .endMacVoice = request.command {
            timeout = WatchVoiceTiming.drainSeconds
        } else { timeout = 5 }
        queue.asyncAfter(deadline: .now() + .seconds(timeout)) { [weak self] in
            guard let self, self.pendingRequest == request.id else { return }
            self.finish(.failure(.unreachable), close: true)
        }
        return true
    }

    private func exchange(_ request: ControlRequest) {
        ControlConnection.send(request, on: connection) { [self] sent in
            guard pendingRequest == request.id else { return }
            guard sent else { finish(.failure(.unreachable), close: true); return }
            ControlConnection.receive(ControlReply.self, on: connection) { [self] reply in
                guard pendingRequest == request.id else { return }
                finish(reply ?? .failure(.unreachable), close: reply == nil)
            }
        }
    }

    private func finish(_ reply: ControlReply, close: Bool = false) {
        let callback = completion
        completion = nil
        pendingRequest = nil
        if close || request.voiceSource == nil {
            closed = true
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        callback?(reply)
    }
}
