import AVFoundation
import OSLog
import SwiftUI

@MainActor
final class LiveDictation: ObservableObject {
    enum Phase { case idle, starting, listening, finishing }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var message: LocalizedStringKey?
    private let noReplyMessage: () -> LocalizedStringKey
    private var microphone: LiveMicrophone?
    private var cancelReason: VoiceEndReason?
    private var recordingTask: Task<Void, Never>?

    init(noReplyMessage: @escaping () -> LocalizedStringKey = { ControlFailure.unreachable.message }) {
        self.noReplyMessage = noReplyMessage
    }

    var isActive: Bool { phase != .idle }
    var listening: Bool { phase == .listening }
    var recordedFrames: Int { microphone?.packets.recordedFrames ?? 0 }
    var recordedSeconds: Int { recordedFrames / Int(MacVoiceAudio.sampleRate) }

    func toggle(using send: @escaping (ControlCommand) async -> ControlReply?) {
        if listening {
            phase = .finishing
            microphone?.stop()
            return
        }
        guard phase == .idle else { return }
        phase = .starting
        message = nil
        cancelReason = nil
        recordingTask = Task { await run(send) }
    }

    #if os(watchOS)
    func cancelTransfer() {
        guard phase == .finishing else { return }
        cancelReason = .cancelled
        message = "Dictation canceled."
        recordingTask?.cancel()
    }
    #endif

    func cancel(_ reason: VoiceEndReason = .cancelled) {
        guard isActive else { return }
        cancelReason = reason
        phase = .finishing
        microphone?.stop()
    }

    private func run(_ send: (ControlCommand) async -> ControlReply?) async {
        let capture = LiveMicrophone()
        defer {
            capture.stop()
            microphone = nil
            recordingTask = nil
            phase = .idle
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            message = ControlFailure.microphoneUnavailable.message
            return
        }
        guard cancelReason == nil else { return }
        do { try await capture.start() } catch {
            message = ((error as? ControlFailure) ?? .microphoneUnavailable).message
            return
        }
        microphone = capture
        guard cancelReason == nil else { return }
        let start = await send(.startMacVoice)
        guard case .macVoiceStarted(let id) = start else { showFailure(start); return }
        if cancelReason == nil { phase = .listening }
        let maximumDuration = Task {
            try? await Task.sleep(for: .seconds(WatchVoiceTiming.captureSeconds))
            if !Task.isCancelled && listening { cancel(.durationLimit) }
        }
        defer { maximumDuration.cancel() }
        let firstAudioDeadline = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { capture.requireFirstBuffer() }
        }
        defer { firstAudioDeadline.cancel() }
        #if os(watchOS)
        let batchLimit = WatchVoiceBatch.maximumPCM
        #else
        let batchLimit = MacVoiceAudio.packetBytes
        #endif
        transfer: for await _ in capture.packets.ready {
            while cancelReason == nil, capture.failure == nil, let data = capture.packets.pop(upTo: batchLimit) {
                firstAudioDeadline.cancel()
                let reply = await send(.macVoiceAudio(id, data))
                if Task.isCancelled { return }
                if reply != .accepted {
                    capture.stop()
                    let report = capture.report(reason: .linkFailure)
                    if reply != nil { _ = await send(.endMacVoice(id, report)) }
                    if cancelReason == nil { showFailure(reply) }
                    return
                }
            }
            if cancelReason != nil || capture.failure != nil { break transfer }
        }
        capture.stop()
        let reason = cancelReason ?? capture.failure ?? .finished
        let report = capture.report(reason: reason)
        let end = await send(.endMacVoice(id, report))
        if Task.isCancelled { return }
        if let failure = reason.failure { message = failure.message }
        else if cancelReason == nil && end != .accepted { showFailure(end) }
    }

    private func showFailure(_ reply: ControlReply?) {
        if case .failure(let failure) = reply { message = failure.message }
        else { message = reply == nil ? noReplyMessage() : ControlFailure.invalidRequest.message }
    }
}

private final class LiveMicrophone: NSObject {
    let packets = VoicePacketBuffer()
    private let lock = NSLock()
    private let log = Logger(subsystem: "com.sayall.companion-control", category: "capture")
    private var encoder: VoicePCMEncoder?
    private var format: AVAudioFormat?
    private var inputPort = VoiceInputPort.unavailable
    private var stopped = false
    private var sessionActive = false
    private var endedBecause: VoiceEndReason?
    private var interruption: NSObjectProtocol?
    #if os(iOS)
    private let captureQueue = DispatchQueue(label: "sayall.phone.microphone")
    private var deviceCapture: AVCaptureSession?
    private var runtimeError: NSObjectProtocol?
    #else
    private var engine: AVAudioEngine?
    #endif

    var failure: VoiceEndReason? {
        lock.lock()
        defer { lock.unlock() }
        return endedBecause
    }

    func start() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        sessionActive = true
        guard !AVAudioApplication.shared.isInputMuted else { throw ControlFailure.microphoneMuted }
        #if os(iOS)
        guard let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
            throw ControlFailure.microphoneUnavailable
        }
        try session.setPreferredInput(builtIn)
        #endif
        guard session.isInputAvailable else { throw ControlFailure.microphoneUnavailable }
        inputPort = session.currentRoute.inputs.contains(where: { $0.portType == .builtInMic }) ? .builtIn : .other
        interruption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: nil
        ) { [weak self] note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  type == AVAudioSession.InterruptionType.began.rawValue else { return }
            self?.interrupt(.interruption)
        }

        #if os(iOS)
        // Bind capture to the handset microphone explicitly. AVFoundation delivers its native PCM.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            captureQueue.async {
                do { try self.startPhoneCapture(); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
        #else
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { throw ControlFailure.microphoneUnavailable }
        input.installTap(onBus: 0, bufferSize: 2_048, format: format) { [weak self] buffer, _ in
            self?.receive(buffer)
        }
        self.engine = engine
        engine.prepare()
        try engine.start()
        #endif
    }

    func stop() {
        if let interruption { NotificationCenter.default.removeObserver(interruption); self.interruption = nil }
        #if os(iOS)
        // AVCapture's delegate and stop run on the same serial queue. Drain callbacks before the encoder.
        captureQueue.sync {
            if let runtimeError { NotificationCenter.default.removeObserver(runtimeError); self.runtimeError = nil }
            deviceCapture?.stopRunning()
            deviceCapture = nil
        }
        #else
        if let engine {
            self.engine = nil
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        #endif
        lock.lock()
        if !stopped {
            if endedBecause == nil { convert(nil) }
            stopped = true
            packets.finish()
        }
        lock.unlock()
        if sessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
    }

    func requireFirstBuffer() {
        lock.lock()
        defer { lock.unlock() }
        if !stopped && (encoder?.inputFrames ?? 0) == 0 { fail(.noBuffers) }
    }

    private func interrupt(_ reason: VoiceEndReason) {
        lock.lock()
        defer { lock.unlock() }
        if !stopped { fail(reason) }
    }

    private func fail(_ reason: VoiceEndReason) {
        guard endedBecause == nil else { return }
        endedBecause = reason
        packets.finish()
    }

    private func receive(_ input: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, endedBecause == nil, input.frameLength > 0 else { return }
        if format == nil {
            format = input.format
            encoder = VoicePCMEncoder(input: input.format)
        }
        guard format == input.format, encoder != nil else { fail(.captureFailure); return }
        convert(input)
    }

    private func convert(_ input: AVAudioPCMBuffer?) {
        do { try encoder?.convert(input, append: packets.append) }
        catch ControlFailure.macVoiceInterrupted { fail(.backlog) }
        catch { fail(.captureFailure) }
    }

    func report(reason: VoiceEndReason) -> VoiceCaptureReport {
        lock.lock()
        defer { lock.unlock() }
        let report = VoiceCaptureReport(
            build: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0,
            port: inputPort, rate: Int(format?.sampleRate ?? 0), inputFrames: encoder?.inputFrames ?? 0,
            inputPeak: encoder?.inputPeak ?? 0, pcmPeak: encoder?.pcmPeak ?? 0, reason: reason,
            pcmFrames: packets.recordedFrames
        )
        log.notice("capture ended reason=\(reason.rawValue, privacy: .public) port=\(report.port.rawValue, privacy: .public) frames=\(report.inputFrames, privacy: .public) input_peak=\(report.inputPeak, privacy: .public) pcm_peak=\(report.pcmPeak, privacy: .public)")
        return report
    }
}

#if os(iOS)
extension LiveMicrophone: AVCaptureAudioDataOutputSampleBufferDelegate {
    private func startPhoneCapture() throws {
        guard let mic = AVCaptureDevice.default(.microphone, for: .audio, position: .unspecified) else {
            throw ControlFailure.microphoneUnavailable
        }
        let capture = AVCaptureSession()
        capture.automaticallyConfiguresApplicationAudioSession = false
        let input = try AVCaptureDeviceInput(device: mic)
        let output = AVCaptureAudioDataOutput()
        guard capture.canAddInput(input) else { throw ControlFailure.microphoneUnavailable }
        capture.addInput(input)
        guard capture.canAddOutput(output) else { throw ControlFailure.microphoneUnavailable }
        capture.addOutput(output)
        output.setSampleBufferDelegate(self, queue: captureQueue)
        runtimeError = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: capture, queue: nil
        ) { [weak self] _ in self?.interrupt(.captureFailure) }
        deviceCapture = capture
        capture.startRunning()
        guard capture.isRunning else { throw ControlFailure.microphoneUnavailable }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0 else { return }
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(cmAudioFormatDescription: description),
                                            frameCapacity: AVAudioFrameCount(frames)) else {
            interrupt(.captureFailure)
            return
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames),
                                                           into: buffer.mutableAudioBufferList) == noErr else {
            interrupt(.captureFailure)
            return
        }
        receive(buffer)
    }
}
#endif
