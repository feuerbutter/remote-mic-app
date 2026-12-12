import AVFoundation
import XCTest
@testable import ControlCore

final class VoiceAudioTests: XCTestCase {
    func testNativePCMReachesMacFormatAndSilenceStaysZero() throws {
        for amplitude in [Float(0), 0.36] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
            let encoder = try XCTUnwrap(VoicePCMEncoder(input: format))
            var bytes = Data()
            for start in stride(from: 0, to: 48_000, by: 1_000) {
                let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_000))
                block.frameLength = 1_000
                let channel = try XCTUnwrap(block.floatChannelData?[0])
                for i in 0..<1_000 {
                    channel[i] = amplitude * sin(Float(start + i) * (2 * .pi * 440 / 48_000))
                }
                try encoder.convert(block) { bytes.append($0); return true }
            }
            try encoder.convert(nil) { bytes.append($0); return true }
            XCTAssertEqual(bytes.count, 32_000)
            XCTAssertEqual(encoder.inputFrames, 48_000)
            let peak = bytes.withUnsafeBytes { b in
                stride(from: 0, to: b.count, by: 2).reduce(0) {
                    max($0, abs(Int(b.loadUnaligned(fromByteOffset: $1, as: Int16.self))))
                }
            }
            XCTAssertEqual(encoder.pcmPeak, peak)
            XCTAssertEqual(encoder.inputPeak, Int(amplitude * 32768), accuracy: 3)
            XCTAssertEqual(peak, Int(amplitude * 32768), accuracy: 150)
        }
    }

    func testSlowWatchRelayPreservesFirstAndLastSamplesAndOrder() throws {
        let queue = VoicePacketBuffer()
        let id = UUID()
        let first = Data(repeating: 1, count: MacVoiceAudio.firstPacketBytes)
        XCTAssertTrue(queue.append(first))
        XCTAssertEqual(queue.pop(upTo: WatchVoiceBatch.maximumPCM), first)
        var expected = Data()
        for i in 1...35 {
            let pcm = Data(repeating: UInt8(i), count: MacVoiceAudio.packetBytes)
            expected.append(pcm)
            XCTAssertTrue(queue.append(pcm))
        }
        let tail = Data([31, 42])
        expected.append(tail)
        XCTAssertTrue(queue.append(tail))
        queue.finish()
        var received = Data()
        var transfers = 0
        while let pcm = queue.pop(upTo: WatchVoiceBatch.maximumPCM) {
            let wire = try XCTUnwrap(WatchVoiceBatch(session: id, pcm: pcm)).encoded()
            XCTAssertLessThanOrEqual(wire.count, WatchVoiceBatch.maximumWire)
            let batch = try PropertyListDecoder().decode(WatchVoiceBatch.self, from: wire)
            XCTAssertEqual(batch.session, id)
            received.append(try XCTUnwrap(batch.decodedPCM()))
            transfers += 1
        }
        XCTAssertEqual(received, expected)
        XCTAssertEqual(transfers, 5)
    }

    func testWatchWirePreservesHighEntropyPCM() throws {
        var rng: UInt64 = 1
        let pcm = Data((0..<WatchVoiceBatch.maximumPCM).map { _ in
            rng = rng &* 6364136223846793005 &+ 1
            return UInt8(rng >> 56)
        })
        let wire = try XCTUnwrap(WatchVoiceBatch(session: UUID(), pcm: pcm)).encoded()
        XCTAssertLessThanOrEqual(wire.count, WatchVoiceBatch.maximumWire)
        XCTAssertEqual(try PropertyListDecoder().decode(WatchVoiceBatch.self, from: wire).decodedPCM(), pcm)
        let packet = WatchVoiceDelivery(index: 450, payload: .audio(try XCTUnwrap(WatchVoiceBatch(session: UUID(), pcm: pcm))),
                                        sequenced: true)
        XCTAssertLessThanOrEqual(try packet.encoded().count, WatchVoiceBatch.maximumWire)
        let frame = try ControlFrame.encode(ControlRequest(.watchPacket(packet), voiceSource: .watch, bufferedWatch: true))
        XCTAssertNil(ControlFrame.payloadLength(frame.prefix(4)))
        XCTAssertEqual(ControlFrame.payloadLength(frame.prefix(4), allowWatch: true), frame.count - 4)
        let request = try JSONDecoder().decode(ControlRequest.self, from: frame.dropFirst(4))
        XCTAssertEqual(request.command, .watchPacket(packet))
        XCTAssertThrowsError(try ControlFrame.encode(ControlRequest(.macVoiceAudio(packet.session, pcm))))
    }

    private actor Sink {
        var bytes = Data()
        var stops = 0
        func forward(_ command: ControlCommand) async -> ControlReply {
            switch command {
            case .macVoiceAudio(_, let data):
                bytes.append(data)
                await Task.yield()
            case .endMacVoice: stops += 1
            default: return .failure(.invalidRequest)
            }
            return .accepted
        }
    }

    func testLostWatchRepliesDoNotRepeatSamplesOrStop() async throws {
        let inbox = WatchVoiceInbox()
        let sink = Sink()
        let session = UUID()
        await inbox.begin(session)
        let pcm = Data((0..<12_802).map { UInt8(truncatingIfNeeded: $0) })
        let batch = try XCTUnwrap(WatchVoiceBatch(session: session, pcm: pcm))
        let report = VoiceCaptureReport(build: 11, port: .builtIn, rate: 16000, inputFrames: pcm.count / 2,
                                        inputPeak: 200, pcmPeak: 200, reason: .finished)
        let audio = WatchVoiceDelivery(index: 0, payload: .audio(batch))
        let stop = WatchVoiceDelivery(index: 1, payload: .end(session, report))
        for packet in [audio, stop] {
            var attempts = 0
            let reply = await packet.transmit(interval: .milliseconds(80)) { wire, callback in
                attempts += 1
                let attempt = attempts
                if attempt == 1 { callback(nil); return } // Phone hasn't woken up.
                Task {
                    do {
                        let decoded = try PropertyListDecoder().decode(WatchVoiceDelivery.self, from: wire)
                        let result = await inbox.receive(decoded) { await sink.forward($0) }
                        if attempt == 2 { return } // Mac received it, Watch missed the reply.
                        callback(try JSONEncoder().encode(result))
                    } catch {
                        XCTFail("Watch message failed to round-trip: \(error)")
                        callback(nil)
                    }
                }
            }
            XCTAssertEqual(reply, .accepted)
            XCTAssertEqual(attempts, 3)
        }
        let old = await inbox.receive(audio) { await sink.forward($0) }
        XCTAssertEqual(old, .failure(.macVoiceInterrupted))
        await inbox.begin(UUID())
        let stale = await inbox.receive(stop) { await sink.forward($0) }
        XCTAssertEqual(stale, .failure(.macVoiceInterrupted))
        let received = await sink.bytes
        let stops = await sink.stops
        XCTAssertEqual(received, pcm)
        XCTAssertEqual(stops, 1)
    }

    func testPhoneLosingMacAcknowledgementsCanRetryWholeBatchAndStop() async throws {
        let session = UUID()
        let inbox = WatchVoiceInbox()
        await inbox.begin(session)
        let sink = Sink()
        let pcm = Data((0..<48_000).map { UInt8(truncatingIfNeeded: $0) })
        let queue = VoicePacketBuffer()
        XCTAssertTrue(queue.append(pcm))
        queue.finish()
        var payloads = [WatchVoiceDelivery.Payload]()
        while let data = queue.pop(upTo: WatchVoiceBatch.maximumPCM) {
            payloads.append(.audio(try XCTUnwrap(WatchVoiceBatch(session: session, pcm: data))))
        }
        XCTAssertEqual(payloads.count, 2) // Short first packet followed by a larger batch.
        let report = VoiceCaptureReport(build: 13, port: .builtIn, rate: 48_000, inputFrames: 72_000, inputPeak: 200,
                                        pcmPeak: 200, reason: .finished, pcmFrames: queue.recordedFrames)
        XCTAssertEqual(report.pcmFrames, 24_000)
        payloads.append(.end(session, report))
        for (number, payload) in payloads.enumerated() {
            let packet = WatchVoiceDelivery(index: number, payload: payload, sequenced: true)
            var attempts = 0
            let reply = await packet.transmit(interval: .milliseconds(80)) { wire, callback in
                attempts += 1
                let first = attempts == 1
                do {
                    let received = try PropertyListDecoder().decode(WatchVoiceDelivery.self, from: wire)
                    let frame = try ControlFrame.encode(ControlRequest(.watchPacket(received), voiceSource: .watch,
                                                                       bufferedWatch: true))
                    let decoded = try JSONDecoder().decode(ControlRequest.self, from: frame.dropFirst(4))
                    guard case .watchPacket(let delivery) = decoded.command else { return XCTFail("Missing packet") }
                    Task {
                        let mac = await inbox.receive(delivery) { await sink.forward($0) }
                        callback(try? JSONEncoder().encode(first ? ControlReply.failure(.unreachable) : mac))
                    }
                } catch { XCTFail("Watch packet encoding failed: \(error)") }
            }
            XCTAssertEqual(reply, .accepted)
            XCTAssertEqual(attempts, 2)
        }
        let played = await sink.bytes
        let stops = await sink.stops
        XCTAssertEqual(played, pcm)
        XCTAssertEqual(stops, 1)
    }

    func testWatchInFlightDuplicateSharesResultAndGapIsRejected() async throws {
        let inbox = WatchVoiceInbox()
        let sink = Sink()
        let session = UUID()
        await inbox.begin(session)
        let pcm = Data(repeating: 42, count: 6_402)
        let batch = try XCTUnwrap(WatchVoiceBatch(session: session, pcm: pcm))
        let skipped = await inbox.receive(.init(index: 1, payload: .audio(batch))) { await sink.forward($0) }
        XCTAssertEqual(skipped, .failure(.macVoiceInterrupted))
        let delivery = WatchVoiceDelivery(index: 0, payload: .audio(batch))
        let (arrived, gate) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        async let first = inbox.receive(delivery) { command in
            gate.yield(())
            for await _ in resume { break }
            return await sink.forward(command)
        }
        for await _ in arrived { break }
        async let duplicate = inbox.receive(delivery) { _ in .failure(.invalidRequest) }
        release.finish()
        let replies = await [first, duplicate]
        XCTAssertEqual(replies, [.accepted, .accepted])
        let received = await sink.bytes
        XCTAssertEqual(received, pcm)
    }

    func testWatchStopsRetryingOnExplicitFailureOrExhaustion() async throws {
        let batch = try XCTUnwrap(WatchVoiceBatch(session: UUID(), pcm: Data([1, 0])))
        let delivery = WatchVoiceDelivery(index: 0, payload: .audio(batch))
        let failure = try JSONEncoder().encode(ControlReply.failure(.macVoiceInterrupted))
        var count = 0
        let explicit = await delivery.transmit(interval: .milliseconds(50)) { _, reply in
            count += 1
            reply(failure)
        }
        XCTAssertEqual(explicit, .failure(.macVoiceInterrupted))
        XCTAssertEqual(count, 1)
        count = 0
        let missing = await delivery.transmit(interval: .milliseconds(10)) { _, _ in count += 1 }
        XCTAssertNil(missing)
        XCTAssertEqual(count, 3)
    }

    func testWristDownKeepsRecordingAndDrainsAfterTheFourthAttempt() async throws {
        let queue = VoicePacketBuffer()
        let session = UUID()
        let inbox = WatchVoiceInbox()
        let sink = Sink()
        await inbox.begin(session)
        let head = Data(repeating: 9, count: MacVoiceAudio.firstPacketBytes)
        XCTAssertTrue(queue.append(head))
        let first = try XCTUnwrap(queue.pop(upTo: WatchVoiceBatch.maximumPCM))
        let packet = WatchVoiceDelivery(index: 0, payload: .audio(try XCTUnwrap(WatchVoiceBatch(session: session, pcm: first))))
        let tail = Data([77, 42])
        let middle = Data((0..<Int(MacVoiceAudio.sampleRate * 2 * 40)).map { UInt8(truncatingIfNeeded: $0 / 29) })
        var attempts = 0
        let result = await packet.transmit(interval: .milliseconds(25), retryUntil: .now.advanced(by: .seconds(2))) { _, reply in
            attempts += 1
            if attempts == 1 {
                XCTAssertTrue(queue.append(middle))
                XCTAssertTrue(queue.append(tail))
                queue.finish()
            }
            guard attempts >= 5 else { reply(nil); return }
            Task {
                let outcome = await inbox.receive(packet) { await sink.forward($0) }
                reply(try? JSONEncoder().encode(outcome))
            }
        }
        XCTAssertEqual(result, .accepted)
        var index = 1
        while let bytes = queue.pop(upTo: WatchVoiceBatch.maximumPCM) {
            let batch = try XCTUnwrap(WatchVoiceBatch(session: session, pcm: bytes))
            let reply = await inbox.receive(.init(index: index, payload: .audio(batch))) { await sink.forward($0) }
            XCTAssertEqual(reply, .accepted)
            index += 1
        }
        let received = await sink.bytes
        XCTAssertEqual(received, head + middle + tail)
        XCTAssertFalse(WatchVoiceTiming.expired(buffered: true, elapsed: .seconds(55), idle: .seconds(40), finishing: false))
        XCTAssertTrue(WatchVoiceTiming.expired(buffered: false, elapsed: .seconds(55), idle: .seconds(40), finishing: false))
        XCTAssertTrue(WatchVoiceTiming.expired(buffered: true, elapsed: .seconds(110), idle: .seconds(96), finishing: false))
        XCTAssertFalse(WatchVoiceTiming.expired(buffered: true, elapsed: .seconds(115), idle: .seconds(42), finishing: true))
        XCTAssertTrue(WatchVoiceTiming.expired(buffered: true, elapsed: .seconds(221), idle: .seconds(0), finishing: true))
    }
}
