import Foundation
import Security
import WatchConnectivity

final class PhoneRelay: NSObject, WCSessionDelegate {
    static let shared = PhoneRelay()
    private let voiceRelay = PhoneVoiceRelay()
    private let credential: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.sayall.companion-control.pairing",
        kSecAttrAccount as String: "mac"
    ]

    func activateWatch() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    var pairing: ControlInvitation? {
        var query = credential
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let code = String(data: data, encoding: .utf8) else { return nil }
        return ControlInvitation(code: code)
    }

    func save(_ invitation: ControlInvitation) -> Bool {
        let value = [kSecValueData as String: Data(invitation.code.utf8)]
        let result = SecItemUpdate(credential as CFDictionary, value as CFDictionary)
        if result == errSecSuccess { return true }
        guard result == errSecItemNotFound else { return false }
        let addition = credential.merging(value) { _, new in new }.merging([
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]) { _, new in new }
        return SecItemAdd(addition as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    func forget() -> Bool {
        let result = SecItemDelete(credential as CFDictionary)
        return result == errSecSuccess || result == errSecItemNotFound
    }

    func send(
        _ command: ControlCommand, using invitation: ControlInvitation? = nil, source: VoiceSource = .phone
    ) async -> ControlReply {
        switch command {
        case .startMacVoice:
            guard let invitation = invitation ?? pairing else { return .failure(.unpaired) }
            return await voiceRelay.start(source: source, invitation: invitation)
        case .macVoiceAudio, .finishMacVoice, .cancelMacVoice, .endMacVoice:
            return await voiceRelay.send(command, source: source)
        default:
            return await withCheckedContinuation { continuation in
                send(command, using: invitation) { continuation.resume(returning: $0) }
            }
        }
    }

    private func send(
        _ command: ControlCommand,
        using invitation: ControlInvitation? = nil,
        completion: @escaping (ControlReply) -> Void
    ) {
        guard let invitation = invitation ?? pairing else { completion(.failure(.unpaired)); return }
        ControlClientExchange(command, invitation: invitation).start(completion: completion)
    }

    func session(
        _ session: WCSession, didReceiveMessageData data: Data,
        replyHandler: @escaping (Data) -> Void
    ) {
        let encoder = JSONEncoder()
        if data.starts(with: Data("bplist00".utf8)) {
            guard data.count <= WatchVoiceBatch.maximumWire,
                  let batch = try? PropertyListDecoder().decode(WatchVoiceBatch.self, from: data),
                  let pcm = batch.decodedPCM() else {
                replyHandler((try? encoder.encode(ControlReply.failure(.invalidRequest))) ?? Data())
                return
            }
            Task {
                var reply = ControlReply.accepted
                for offset in stride(from: 0, to: pcm.count, by: MacVoiceAudio.packetBytes) {
                    let end = min(offset + MacVoiceAudio.packetBytes, pcm.count)
                    reply = await send(.macVoiceAudio(batch.session, pcm.subdata(in: offset..<end)), source: .watch)
                    if reply != .accepted { break }
                }
                replyHandler((try? encoder.encode(reply)) ?? Data())
            }
            return
        }
        guard data.count <= ControlFrame.maximumLength,
              let request = try? JSONDecoder().decode(ControlRequest.self, from: data) else {
            replyHandler((try? encoder.encode(ControlReply.failure(.invalidRequest))) ?? Data())
            return
        }
        Task {
            let reply = await send(request.command, source: .watch)
            replyHandler((try? encoder.encode(reply)) ?? Data())
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}

private actor PhoneVoiceRelay {
    private struct Stream {
        let client: ControlClientExchange
        var session: UUID?
        var lastActivity = ContinuousClock.now
    }

    private var streams: [VoiceSource: Stream] = [:]

    func start(source: VoiceSource, invitation: ControlInvitation) async -> ControlReply {
        if let current = streams[source] {
            guard current.lastActivity.duration(to: .now) > .seconds(9) else {
                return .failure(.macVoiceBusy)
            }
            close(current.client, source: source)
        }

        let client = ControlClientExchange(.startMacVoice, invitation: invitation, voiceSource: source)
        streams[source] = Stream(client: client)
        let reply = await withCheckedContinuation { continuation in
            client.start { continuation.resume(returning: $0) }
        }
        if case .macVoiceStarted(let session) = reply, streams[source]?.client === client {
            streams[source]?.session = session
            streams[source]?.lastActivity = .now
        } else {
            close(client, source: source)
        }
        return reply
    }

    func send(_ command: ControlCommand, source: VoiceSource) async -> ControlReply {
        let session: UUID
        switch command {
        case .macVoiceAudio(let id, _), .finishMacVoice(let id), .cancelMacVoice(let id), .endMacVoice(let id, _):
            session = id
        default:
            return .failure(.invalidRequest)
        }
        guard let stream = streams[source], stream.session == session else {
            return .failure(.macVoiceInterrupted)
        }
        streams[source]?.lastActivity = .now
        let reply = await withCheckedContinuation { continuation in
            stream.client.sendNext(command) { continuation.resume(returning: $0) }
        }
        if case .macVoiceAudio = command, reply == .accepted { return reply }
        close(stream.client, source: source)
        return reply
    }

    private func close(_ client: ControlClientExchange, source: VoiceSource) {
        if streams[source]?.client === client { streams.removeValue(forKey: source) }
        client.cancel()
    }
}
