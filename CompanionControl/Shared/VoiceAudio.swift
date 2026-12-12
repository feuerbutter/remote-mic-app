import AVFoundation
import Compression
import Foundation

/// Only the wakeup is coalesced. Microphone samples stay in order until the sender takes them.
final class VoicePacketBuffer {
    let ready: AsyncStream<Void>
    private let wake: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var pending = Data()
    private var first = true
    private var ended = false
    private let maximumPending = Int(MacVoiceAudio.sampleRate) * 2 * 90

    init() {
        (ready, wake) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func append(_ data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !ended, data.count <= maximumPending - pending.count else { return false }
        pending.append(data)
        if pending.count >= minimum { wake.yield(()) }
        return true
    }

    func pop(upTo limit: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !pending.isEmpty, ended || pending.count >= minimum else { return nil }
        let count = min(pending.count, first ? MacVoiceAudio.firstPacketBytes : limit)
        first = false
        let chunk = Data(pending.prefix(count))
        pending.removeFirst(count)
        return chunk
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return }
        ended = true
        wake.yield(())
        wake.finish()
    }

    private var minimum: Int { first ? MacVoiceAudio.firstPacketBytes : MacVoiceAudio.packetBytes }
}

final class VoicePCMEncoder {
    static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: MacVoiceAudio.sampleRate,
                                      channels: 1, interleaved: false)!
    private let converter: AVAudioConverter
    private(set) var inputFrames = 0
    private(set) var inputPeak = 0
    private(set) var pcmPeak = 0

    init?(input: AVAudioFormat) {
        guard input.channelCount > 0, input.sampleRate > 0,
              let converter = AVAudioConverter(from: input, to: Self.format) else { return nil }
        converter.downmix = true
        self.converter = converter
    }

    /// Supply every hardware buffer once, then drain the resampler on stop.
    func convert(_ input: AVAudioPCMBuffer?, append: (Data) -> Bool) throws {
        if let input {
            inputFrames += Int(input.frameLength)
            inputPeak = max(inputPeak, Self.inputPeak(of: input))
        }
        let capacity = input.map {
            AVAudioFrameCount(ceil(Double($0.frameLength) * MacVoiceAudio.sampleRate / $0.format.sampleRate)) + 512
        } ?? 512
        var supplied = false
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: capacity) else {
                throw ControlFailure.microphoneUnavailable
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if let input, !supplied {
                    supplied = true
                    state.pointee = .haveData
                    return input
                }
                state.pointee = input == nil ? .endOfStream : .noDataNow
                return nil
            }
            guard error == nil, status != .error else { throw ControlFailure.microphoneUnavailable }
            if output.frameLength > 0, let samples = output.int16ChannelData?[0] {
                let count = Int(output.frameLength)
                for index in 0..<count { pcmPeak = max(pcmPeak, abs(Int(samples[index]))) }
                guard append(Data(bytes: samples, count: count * 2)) else { throw ControlFailure.macVoiceInterrupted }
            }
            if status != .haveData || output.frameLength == 0 { return }
        }
    }

    private static func inputPeak(of buffer: AVAudioPCMBuffer) -> Int {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        let step = buffer.stride
        var peak = 0
        for channel in 0..<channels {
            if let values = buffer.floatChannelData?[channel] {
                var largest: Float = 0
                for frame in 0..<frames { largest = max(largest, abs(values[frame * step])) }
                peak = max(peak, Int(min(largest, 1) * 32768))
            } else if let values = buffer.int16ChannelData?[channel] {
                for frame in 0..<frames { peak = max(peak, abs(Int(values[frame * step]))) }
            } else if let values = buffer.int32ChannelData?[channel] {
                for frame in 0..<frames { peak = max(peak, abs(Int(values[frame * step])) >> 16) }
            }
        }
        return peak
    }
}

/// Binary Watch Connectivity messages avoid base64 and carry more audio per round trip
/// when the link falls behind. Compression is lossless and optional.
struct WatchVoiceBatch: Codable {
    static let maximumPCM = 48_000
    static let maximumWire = maximumPCM + 512
    let session: UUID
    private let byteCount: Int
    private let payload: Data

    init?(session: UUID, pcm: Data) {
        guard Self.valid(pcm.count) else { return nil }
        self.session = session
        byteCount = pcm.count
        var compressed = Data(count: pcm.count)
        let size = compressed.withUnsafeMutableBytes { out in
            pcm.withUnsafeBytes { source in
                compression_encode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, out.count,
                                          source.bindMemory(to: UInt8.self).baseAddress!, source.count,
                                          nil, COMPRESSION_LZFSE)
            }
        }
        payload = (size > 0 && size < pcm.count) ? Data(compressed.prefix(size)) : pcm
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    func decodedPCM() -> Data? {
        guard Self.valid(byteCount), !payload.isEmpty, payload.count <= byteCount else { return nil }
        if payload.count == byteCount { return payload }
        var output = Data(count: byteCount)
        let written = output.withUnsafeMutableBytes { out in
            payload.withUnsafeBytes { source in
                compression_decode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, out.count,
                                          source.bindMemory(to: UInt8.self).baseAddress!, source.count,
                                          nil, COMPRESSION_LZFSE)
            }
        }
        return written == byteCount ? output : nil
    }

    private static func valid(_ size: Int) -> Bool { (2...maximumPCM).contains(size) && size.isMultiple(of: 2) }
}
