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
    }
}
