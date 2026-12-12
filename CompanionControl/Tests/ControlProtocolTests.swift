import Foundation
import Network
import Security
import XCTest
@testable import ControlCore

final class ControlProtocolTests: XCTestCase {
    @MainActor
    func testCompanionCannotToggleARecordingOwnedByTheRemote() async throws {
        let service = "com.sayall.control.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: service))
        var changes = [Bool]()
        let host = ControlHost(store: MacPairingStore(service: service), defaults: defaults,
                               canStartDictation: { false },
                               onDictationActivityChanged: { changes.append($0) })
        defer {
            host.stop()
            defaults.removePersistentDomain(forName: service)
            SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                           kSecAttrService as String: service] as CFDictionary)
        }
        host.start()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while host.state == .starting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let invitation = try XCTUnwrap(host.invitation)
        for source in [VoiceSource.watch, .phone] {
            let client = ControlClientExchange(.startMacVoice, invitation: invitation, voiceSource: source,
                                               bufferedWatch: source == .watch, sequencedWatch: source == .watch)
            let response = await withCheckedContinuation { continuation in
                client.start { continuation.resume(returning: $0) }
            }
            client.cancel()
            XCTAssertEqual(response, .failure(.macVoiceBusy))
        }
        XCTAssertNotEqual(host.status, .ready)
        XCTAssertTrue(changes.isEmpty)
    }

    @MainActor
    func testPowerReusesPairingAcrossHostsAndResetRevokesIt() async throws {
        let name = "com.sayall.control.test.\(UUID())"
        let store = MacPairingStore(service: name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                           kSecAttrService as String: name] as CFDictionary)
        }
        var routes: [Bool] = []
        func makeHost() -> ControlHost {
            ControlHost(store: store, defaults: defaults, setPowerInput: { routes.append($0); return true })
        }
        func ready(_ host: ControlHost) async throws -> ControlInvitation {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while host.state == .starting && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(host.state, .ready)
            return try XCTUnwrap(host.invitation)
        }
        func ping(_ invitation: ControlInvitation) async -> ControlReply {
            await withCheckedContinuation { continuation in
                ControlClientExchange(.ping, invitation: invitation).start { continuation.resume(returning: $0) }
            }
        }
        let first = makeHost()
        XCTAssertEqual(first.status, .idle)
        first.powerOn()
        first.powerOn()
        let original = try await ready(first)
        XCTAssertEqual(routes, [true])
        XCTAssertTrue(first.needsPairing)
        XCTAssertEqual(first.status, .waiting)
        let discovery = PairedMacDiscovery()
        defer { discovery.stop() }
        let connected = expectation(description: "Automatically authenticate the saved Mac")
        let renewed = expectation(description: "Refresh presence while the app stays in front")
        let stopped = expectation(description: "Observe the service disappear")
        let reconnected = expectation(description: "Reconnect without a user command")
        var responses: [Bool] = []
        discovery.start(original) { online in
            if responses.last == online {
                if responses == [true] { renewed.fulfill() }
                return
            }
            responses.append(online)
            switch responses {
            case [true]: connected.fulfill()
            case [true, false]: stopped.fulfill()
            case [true, false, true]: reconnected.fulfill()
            default: XCTFail("Unexpected sequence of presence changes")
            }
        }
        await fulfillment(of: [connected], timeout: 8)
        XCTAssertTrue(first.receivedRequest)
        XCTAssertFalse(first.needsPairing)
        XCTAssertNotEqual(first.status, .waiting)
        // A one-shot request closes its socket. Presence must survive that
        // close, expire without further contact, then recover on a new ping.
        first.refreshStatus(now: .now.advanced(by: CompanionPresence.lifetime))
        XCTAssertEqual(first.status, .waiting)
        XCTAssertFalse(first.needsPairing)
        await fulfillment(of: [renewed], timeout: 17)
        XCTAssertNotEqual(first.status, .waiting)
        first.powerOn()
        XCTAssertTrue(first.invitation == original)
        first.stop()
        XCTAssertEqual(first.status, .off)
        XCTAssertNil(first.invitation)
        XCTAssertFalse(first.receivedRequest)
        XCTAssertEqual(routes.last, false)
        await fulfillment(of: [stopped], timeout: 8)

        let next = makeHost()
        defer { next.stop() }
        next.powerOn()
        let saved = try await ready(next)
        XCTAssertTrue(saved == original)
        XCTAssertFalse(next.needsPairing)
        await fulfillment(of: [reconnected], timeout: 8)
        XCTAssertTrue(next.receivedRequest)
        discovery.stop()
        next.resetPairing()
        let rotated = try await ready(next)
        XCTAssertTrue(rotated != original)
        XCTAssertTrue(next.needsPairing)
        let rejected = await ping(original)
        XCTAssertEqual(rejected, .failure(.unreachable))
        XCTAssertFalse(next.receivedRequest)
        XCTAssertEqual(next.status, .waiting)
        let accepted = await ping(rotated)
        XCTAssertEqual(accepted, .accepted)
        next.stop()
        next.powerOn()
        next.stop()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(next.state, .stopped)
        XCTAssertEqual(next.status, .off)
        XCTAssertNil(next.invitation)
        XCTAssertEqual(routes.last, false)
    }

    func testInvitationRoundTripAndRotation() {
        let invitation = ControlInvitation()
        XCTAssertEqual(ControlInvitation(code: " " + invitation.code + "\n"), invitation)
        XCTAssertNotEqual(ControlInvitation().key, invitation.key)
        XCTAssertNil(ControlInvitation(code: invitation.code.replacingOccurrences(of: "control:1", with: "control:2")))
        XCTAssertNil(ControlInvitation(code: "sayall-control:1:" + invitation.serviceName + ":YQ=="))
    }

    func testFrameRoundTripAndBounds() throws {
        let request = ControlRequest(.insertDictation(UUID(), "测试 👋"))
        let frame = try ControlFrame.encode(request)
        let header = Data(frame.prefix(4))
        XCTAssertEqual(ControlFrame.payloadLength(header), frame.count - 4)
        XCTAssertEqual(try JSONDecoder().decode(ControlRequest.self, from: frame.dropFirst(4)).command, request.command)
        XCTAssertNil(ControlFrame.payloadLength(Data([0, 0, 0, 0])))
        XCTAssertNil(ControlFrame.payloadLength(Data([0, 0, 128, 1])))
        XCTAssertNil(ControlFrame.payloadLength(Data([0, 0, 4])))
        XCTAssertThrowsError(try ControlFrame.encode(String(repeating: "a", count: 40_000)))

        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: frame.dropFirst(4)) as? [String: Any])
        payload["version"] = 2
        let wrongVersion = try JSONSerialization.data(withJSONObject: payload)
        XCTAssertThrowsError(try JSONDecoder().decode(ControlRequest.self, from: wrongVersion))
    }

    func testSwipeAccumulatesDistanceAndBoundsBursts() {
        var swipe = ScrollSteps()
        XCTAssertEqual(swipe.consume(points: 4, pointsPerLine: 9), 0)
        XCTAssertEqual(swipe.consume(points: 15, pointsPerLine: 9), 2)
        XCTAssertEqual(swipe.consume(points: -8, pointsPerLine: 9), 0)
        XCTAssertEqual(swipe.consume(points: -3, pointsPerLine: 9), -1)
        XCTAssertEqual(swipe.consume(points: 900, pointsPerLine: 9), ScrollSteps.maximumBatch)
        XCTAssertEqual(swipe.consume(points: -900, pointsPerLine: 9), -ScrollSteps.maximumBatch)
    }

    func testCrownBoostAndMacVoicePacketBounds() throws {
        XCTAssertEqual(ScrollSteps.crownLines(from: 1, to: 2), 4)
        XCTAssertEqual(ScrollSteps.crownLines(from: 3, to: 2), -4)
        XCTAssertEqual(ScrollSteps.crownLines(from: 0, to: 60), ScrollSteps.maximumBatch)
        XCTAssertEqual(ScrollSteps.crownLines(from: 2, to: 2), 0)
        let session = UUID()
        let bytes = Data(repeating: 42, count: MacVoiceAudio.packetBytes)
        XCTAssertTrue(MacVoiceAudio.valid(bytes))
        XCTAssertFalse(MacVoiceAudio.valid(Data([1])))
        XCTAssertFalse(MacVoiceAudio.valid(Data(repeating: 0, count: bytes.count + 2)))
        for command: ControlCommand in [.startMacVoice, .macVoiceAudio(session, bytes),
                                       .finishMacVoice(session), .cancelMacVoice(session)] {
            let frame = try ControlFrame.encode(ControlRequest(command))
            XCTAssertEqual(try JSONDecoder().decode(ControlRequest.self, from: frame.dropFirst(4)).command, command)
        }
    }

    func testRemotePadCommandsAndSelectionRoundTrip() throws {
        let token = UUID()
        let commands: [ControlCommand] = [
            .scroll(-4), .cycleApps(nil), .cycleApps(token), .confirmApp(token), .cancelApp(token),
            .action(.enter), .action(.backspace), .action(.lastApp),
            .listApps, .switchApp(token), .action(.up), .action(.down), .action(.newLine)
        ]
        for command in commands {
            let encoded = try ControlFrame.encode(ControlRequest(command))
            let request = try JSONDecoder().decode(ControlRequest.self, from: encoded.dropFirst(4))
            XCTAssertEqual(request.command, command)
        }
        let choices = [
            RemoteAppSelection(token: token, name: "预览"),
            RemoteAppSelection(token: UUID(), name: "TextEdit")
        ]
        let list = ControlReply.appList(choices)
        let listFrame = try ControlFrame.encode(list)
        XCTAssertEqual(try JSONDecoder().decode(ControlReply.self, from: listFrame.dropFirst(4)), list)
        let selection = ControlReply.appSelection(RemoteAppSelection(token: token, name: "预览"))
        let frame = try ControlFrame.encode(selection)
        XCTAssertEqual(try JSONDecoder().decode(ControlReply.self, from: frame.dropFirst(4)), selection)
    }

    func testAppGridKeepsEveryNameWhenIconsExceedFrameBudget() throws {
        let apps = (0..<64).map { index in
            RemoteAppSelection(
                token: UUID(), name: "App \(index)",
                iconPNG: Data(repeating: 255, count: 1_400)
            )
        }
        let frame = try ControlFrame.encode(ControlFrame.appList(apps))
        guard case .appList(let choices) = try JSONDecoder().decode(ControlReply.self, from: frame.dropFirst(4)) else {
            return XCTFail("Expected app grid payload")
        }
        XCTAssertEqual(choices.map(\.token), apps.map(\.token))
        XCTAssertEqual(choices.map(\.name), apps.map(\.name))
        XCTAssertEqual(choices.first?.iconPNG, apps.first?.iconPNG)
        XCTAssertNil(choices.last?.iconPNG)
    }

    func testVoiceSourceAndMultiplePacketsUseOneTLSConnection() async throws {
        let invitation = ControlInvitation()
        let parameters = ControlConnection.parameters(invitation)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let queue = DispatchQueue(label: "sayall.control.voice.tests")
        let ready = expectation(description: "voice listener ready")
        let connectionAccepted = expectation(description: "one voice connection")
        connectionAccepted.assertForOverFulfill = true
        let session = UUID()
        let bytes = Data(repeating: 42, count: MacVoiceAudio.packetBytes)

        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            connectionAccepted.fulfill()
            connection.stateUpdateHandler = { [weak connection] state in
                guard case .ready = state, let connection else { return }
                XCTAssertTrue(ControlConnection.authenticated(connection))
                ControlConnection.receive(ControlRequest.self, on: connection) { start in
                    XCTAssertEqual(start?.command, .startMacVoice)
                    XCTAssertEqual(start?.voiceSource, .watch)
                    ControlConnection.send(ControlReply.macVoiceStarted(session), on: connection) { sent in
                        XCTAssertTrue(sent)
                        ControlConnection.receive(ControlRequest.self, on: connection) { audio in
                            XCTAssertEqual(audio?.command, .macVoiceAudio(session, bytes))
                            XCTAssertNil(audio?.voiceSource)
                            ControlConnection.send(ControlReply.accepted, on: connection) { sent in
                                XCTAssertTrue(sent)
                                ControlConnection.receive(ControlRequest.self, on: connection) { stop in
                                    XCTAssertEqual(stop?.command, .finishMacVoice(session))
                                    ControlConnection.send(ControlReply.accepted, on: connection) { sent in
                                        XCTAssertTrue(sent)
                                        connection.cancel()
                                    }
                                }
                            }
                        }
                    }
                }
            }
            connection.start(queue: queue)
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let client = ControlClientExchange(
            .startMacVoice, invitation: invitation, endpoint: .hostPort(host: "127.0.0.1", port: port),
            voiceSource: .watch
        )
        defer { client.cancel() }
        let startReply = await withCheckedContinuation { continuation in
            client.start { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(startReply, .macVoiceStarted(session))
        for command in [ControlCommand.macVoiceAudio(session, bytes), .finishMacVoice(session)] {
            let reply = await withCheckedContinuation { continuation in
                client.sendNext(command) { continuation.resume(returning: $0) }
            }
            XCTAssertEqual(reply, .accepted)
        }
        await fulfillment(of: [connectionAccepted], timeout: 1)
    }

    func testAuthenticatedLocalExchangeRejectsWrongKey() async throws {
        let invitation = ControlInvitation()
        let parameters = ControlConnection.parameters(invitation)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let queue = DispatchQueue(label: "sayall.control.tests")
        let ready = expectation(description: "TLS listener ready")
        let handled = expectation(description: "only valid client command")
        handled.assertForOverFulfill = true

        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard ControlConnection.authenticated(connection) else { connection.cancel(); return }
                    ControlConnection.receive(ControlRequest.self, on: connection) { request in
                        XCTAssertEqual(request?.command, .action(.pageDown))
                        ControlConnection.send(ControlReply.accepted, on: connection) { sent in
                            XCTAssertTrue(sent)
                            handled.fulfill()
                            connection.cancel()
                            connection.stateUpdateHandler = nil
                        }
                    }
                case .failed, .cancelled:
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                default: break
                }
            }
            connection.start(queue: queue)
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 5)
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(listener.port))
        let forgedPairing = try XCTUnwrap(ControlInvitation(
            code: "sayall-control:1:" + invitation.serviceName + ":" + ControlInvitation().key.base64EncodedString()
        ))
        let rejected = await send(.insertDictation(UUID(), "must not arrive"), invitation: forgedPairing, to: endpoint)
        XCTAssertEqual(rejected, .failure(.unreachable))
        let accepted = await send(.action(.pageDown), invitation: invitation, to: endpoint)
        XCTAssertEqual(accepted, .accepted)
        await fulfillment(of: [handled], timeout: 5)
    }

    private func send(_ command: ControlCommand, invitation: ControlInvitation, to endpoint: NWEndpoint) async -> ControlReply {
        await withCheckedContinuation { continuation in
            ControlClientExchange(command, invitation: invitation, endpoint: endpoint).start {
                continuation.resume(returning: $0)
            }
        }
    }
}
