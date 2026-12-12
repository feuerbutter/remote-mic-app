import AVFoundation
import Compression
import Foundation
import OSLog

/// Only the wakeup is coalesced. Microphone samples stay in order until the sender takes them.
final class VoicePacketBuffer {
    let ready: AsyncStream<Void>
    private let wake: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var pending = Data()
    private var recordedBytes = 0
    var recordedFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedBytes / 2
    }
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
        recordedBytes += data.count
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
struct WatchVoiceBatch: Codable, Equatable, Sendable {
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

// A new Watch asks for this reply on start. A plain macVoiceStarted reply means
// the phone predates numbered messages, so the Watch must never retry audio.
struct WatchVoiceReady: Codable {
    let session: UUID
    let buffered: Bool?
    var sequenced: Bool?
}

// The microphone stops at 90 s. A wrist-down interval may require transferring
// and playing the remainder after Stop. None of these timers extends capture.
enum WatchVoiceTiming {
    static let captureSeconds = 90
    static let deliverySeconds = 120
    static let drainSeconds = captureSeconds + 10
    static let sessionSeconds = deliverySeconds + drainSeconds
    static let frameLimit = Int(MacVoiceAudio.sampleRate) * (captureSeconds + 2)

    static func expired(buffered: Bool, elapsed: Duration, idle: Duration, finishing: Bool) -> Bool {
        if buffered {
            return elapsed >= .seconds(sessionSeconds) || (!finishing && idle >= .seconds(captureSeconds + 5))
        }
        return elapsed >= .seconds(captureSeconds) || (!finishing && idle > .seconds(8))
    }
}

struct WatchVoiceDelivery: Codable, Equatable, Sendable {
    enum Payload: Codable, Equatable, Sendable {
        case audio(WatchVoiceBatch)
        case end(UUID, VoiceCaptureReport)
    }

    let index: Int
    let payload: Payload
    var sequenced: Bool?

    var session: UUID {
        switch payload {
        case .audio(let batch): return batch.session
        case .end(let id, _): return id
        }
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let wire = try encoder.encode(self)
        guard wire.count <= WatchVoiceBatch.maximumWire else { throw ControlFailure.invalidRequest }
        return wire
    }

    // Only audio and its terminal report use this path. The same bytes are
    // retried, never a second start, shortcut, text insertion or button press.
    func transmit(
        interval: Duration = .seconds(2),
        retryUntil: ContinuousClock.Instant? = nil,
        onWaiting: @escaping @Sendable () -> Void = {},
        send: @escaping (Data, @escaping (Data?) -> Void) -> Void
    ) async -> ControlReply? {
        guard let wire = try? encoded() else { return .failure(.invalidRequest) }
        let log = Logger(subsystem: "com.sayall.companion-control", category: "watch")
        let (replies, sink) = AsyncStream<ControlReply>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let attempts = Task {
            defer { sink.finish() }
            var attempt = 0
            while attempt < 3 || (retryUntil.map { .now < $0 } ?? false) {
                guard !Task.isCancelled else { return }
                attempt += 1
                if attempt == 2 {
                    onWaiting()
                    log.notice("watch relay retry packet=\(index) attempt=\(attempt)")
                }
                send(wire) { bytes in
                    guard let bytes else { return }
                    let reply = (try? JSONDecoder().decode(ControlReply.self, from: bytes)) ?? .failure(.invalidRequest)
                    // The Mac itself acknowledges these sequence numbers, including
                    // Stop. If its reply is lost, resending cannot repeat playback.
                    if sequenced == true && reply == .failure(.unreachable) { return }
                    sink.yield(reply)
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
        defer { attempts.cancel(); sink.finish() }
        for await reply in replies { return reply }
        log.error("watch relay no_reply packet=\(index)")
        return nil
    }
}

// The Watch waits for one reply at a time. Share an in-flight result or the
// most recent acknowledgement, even when Stop has already closed the Mac stream.
actor WatchVoiceInbox {
    private var session: UUID?
    private var next = 0
    private var result: Task<ControlReply, Never>?
    private var closed = false

    func begin(_ id: UUID) {
        session = id
        next = 0
        result = nil
        closed = false
    }

    func receive(
        _ delivery: WatchVoiceDelivery,
        forward: @escaping @Sendable (ControlCommand) async -> ControlReply
    ) async -> ControlReply {
        guard session == delivery.session else { return .failure(.macVoiceInterrupted) }
        if delivery.index == next - 1, let result { return await result.value }
        guard delivery.index == next, !closed else { return .failure(.macVoiceInterrupted) }
        if case .end = delivery.payload { closed = true }
        next += 1
        let previous = result
        let task = Task<ControlReply, Never> {
            if let previous, await previous.value != .accepted { return .failure(.macVoiceInterrupted) }
            switch delivery.payload {
            case .audio(let batch):
                guard let pcm = batch.decodedPCM() else { return .failure(.invalidRequest) }
                for offset in stride(from: 0, to: pcm.count, by: MacVoiceAudio.packetBytes) {
                    let end = min(offset + MacVoiceAudio.packetBytes, pcm.count)
                    let reply = await forward(.macVoiceAudio(batch.session, pcm.subdata(in: offset..<end)))
                    if reply != .accepted { return reply }
                }
                return .accepted
            case .end(let id, let report):
                return await forward(.endMacVoice(id, report))
            }
        }
        result = task
        return await task.value
    }
}
