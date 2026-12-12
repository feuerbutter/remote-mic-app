import Foundation
import OSLog
import Security
import UIKit
import WatchConnectivity

final class PhoneRelay: NSObject, WCSessionDelegate {
    static let shared = PhoneRelay()
    private let voiceRelay = PhoneVoiceRelay()
    private let inbox = WatchVoiceInbox()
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
        _ command: ControlCommand, using invitation: ControlInvitation? = nil, source: VoiceSource = .phone,
        bufferedWatch: Bool = false
    ) async -> ControlReply {
        switch command {
        case .startMacVoice:
            guard let invitation = invitation ?? pairing else { return .failure(.unpaired) }
            return await voiceRelay.start(source: source, invitation: invitation, buffered: bufferedWatch)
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
            if data.count <= WatchVoiceBatch.maximumWire,
               let delivery = try? PropertyListDecoder().decode(WatchVoiceDelivery.self, from: data) {
                Task {
                    let reply = await inbox.receive(delivery) { [voiceRelay] command in
                        await voiceRelay.send(command, source: .watch)
                    }
                    replyHandler((try? encoder.encode(reply)) ?? Data())
                }
                return
            }
            // Older Watches only send unnumbered audio and never retransmit.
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
            let numbered = request.voiceSource == .watch
            let reply = await send(request.command, source: .watch, bufferedWatch: numbered && request.bufferedWatch == true)
            if case .bufferedWatchStarted(let id) = reply {
                await inbox.begin(id)
                replyHandler((try? encoder.encode(WatchVoiceReady(session: id, buffered: true))) ?? Data())
                return
            }
            if numbered, case .macVoiceStarted(let id) = reply {
                await inbox.begin(id)
                replyHandler((try? encoder.encode(WatchVoiceReady(session: id, buffered: nil))) ?? Data())
                return
            }
            replyHandler((try? encoder.encode(reply)) ?? Data())
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}

// Ask for time to finish a user-initiated relay when the phone locks. iOS
// decides the budget. Subsequent Watch messages can still wake the app.
@MainActor
private final class WatchRelayActivity {
    private let log = Logger(subsystem: "com.sayall.companion-control", category: "relay")
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Watch dictation") { [weak self] in
            self?.end(reason: "expired")
        }
        log.notice("watch relay background_granted=\(self.identifier != .invalid)")
    }

    func end(reason: String) {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
        log.notice("watch relay background_ended reason=\(reason, privacy: .public)")
    }
}

private actor PhoneVoiceRelay {
    private struct Stream {
        var client: ControlClientExchange
        var buffered = false
        var activity: WatchRelayActivity?
        var idleCheck: Task<Void, Never>?
        var session: UUID?
        var lastActivity = ContinuousClock.now
    }

    private var streams: [VoiceSource: Stream] = [:]

    func start(source: VoiceSource, invitation: ControlInvitation, buffered: Bool) async -> ControlReply {
        if let current = streams[source] {
            guard current.lastActivity.duration(to: .now) > .seconds(9) else {
                return .failure(.macVoiceBusy)
            }
            close(current.client, source: source)
        }

        let client = ControlClientExchange(.startMacVoice, invitation: invitation, voiceSource: source,
                                           bufferedWatch: buffered)
        streams[source] = Stream(client: client)
        if source == .watch {
            let activity = await WatchRelayActivity()
            guard streams[source]?.client === client else {
                await activity.end(reason: "superseded")
                return .failure(.macVoiceInterrupted)
            }
            streams[source]?.activity = activity
        }
        let reply = await withCheckedContinuation { continuation in
            client.start { continuation.resume(returning: $0) }
        }
        guard streams[source]?.client === client else { return .failure(.macVoiceInterrupted) }
        switch reply {
        case .macVoiceStarted(let session), .bufferedWatchStarted(let session):
            streams[source]?.session = session
            streams[source]?.buffered = reply == .bufferedWatchStarted(session)
            streams[source]?.lastActivity = .now
            streams[source]?.idleCheck = Task { [weak self] in await self?.expireIdle(session, source: source) }
        default:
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
        guard var stream = streams[source], stream.session == session else {
            return .failure(.macVoiceInterrupted)
        }
        // A backgrounded iPhone may have lost its socket. Reconnect BEFORE
        // sending a fresh packet. Never replay one with an ambiguous Mac reply.
        let reconnect = stream.buffered && stream.lastActivity.duration(to: .now) > .seconds(5)
        if reconnect {
            guard let invitation = PhoneRelay.shared.pairing else {
                close(stream.client, source: source)
                return .failure(.unpaired)
            }
            stream.client.cancel()
            stream.client = ControlClientExchange(command, invitation: invitation, voiceSource: .watch, bufferedWatch: true)
            streams[source]?.client = stream.client
        }
        streams[source]?.lastActivity = .now
        let reply: ControlReply = await withCheckedContinuation { continuation in
            let done: (ControlReply) -> Void = { continuation.resume(returning: $0) }
            if reconnect { stream.client.start(completion: done) }
            else { stream.client.sendNext(command, completion: done) }
        }
        if case .macVoiceAudio = command, reply == .accepted { return reply }
        close(stream.client, source: source)
        return reply
    }

    private func expireIdle(_ session: UUID, source: VoiceSource) async {
        while let stream = streams[source], stream.session == session {
            let limit = stream.buffered ? WatchVoiceTiming.drainSeconds + 1 : 9
            let deadline = stream.lastActivity.advanced(by: .seconds(limit))
            if deadline <= .now {
                close(stream.client, source: source)
                return
            }
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
        }
    }

    private func close(_ client: ControlClientExchange, source: VoiceSource) {
        if streams[source]?.client === client, let stream = streams.removeValue(forKey: source) {
            stream.idleCheck?.cancel()
            if let activity = stream.activity { Task { await activity.end(reason: "stream_closed") } }
        }
        client.cancel()
    }
}
