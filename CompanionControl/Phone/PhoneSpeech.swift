import AVFoundation
import OSLog
import Speech

@MainActor
final class PhoneSpeech {
    private let engine = AVAudioEngine()
    private let log = Logger(subsystem: "com.sayall.companion-control", category: "speech")
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var completion: CheckedContinuation<String?, Never>?
    private var outcome: Result<String, SpeechFailure>?
    private var generation = UUID()
    private var timeout: Task<Void, Never>?
    private var hasTap = false
    private var sessionActive = false

    enum SpeechFailure: Error { case permission, unavailable, capture }

    func prepare() async throws -> SFSpeechRecognizer {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized, await AVAudioApplication.requestRecordPermission() else {
            throw SpeechFailure.permission
        }
        guard let recognizer = SFSpeechRecognizer(locale: .current),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            throw SpeechFailure.unavailable
        }
        return recognizer
    }

    func start(using recognizer: SFSpeechRecognizer, startedAt: ContinuousClock.Instant) throws {
        cancel()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            sessionActive = true
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else { throw SpeechFailure.capture }

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = false
            self.request = request
            let generation = self.generation
            let firstBuffer = OSAllocatedUnfairLock(initialState: true)
            input.installTap(onBus: 0, bufferSize: 512, format: format) { [log] buffer, _ in
                request.append(buffer)
                if buffer.frameLength > 0, firstBuffer.withLock({ flag in
                    defer { flag = false }
                    return flag
                }) {
                    let elapsed = startedAt.duration(to: .now).components
                    let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                    log.info("first microphone buffer ms_after_tap=\(milliseconds, privacy: .public)")
                }
            }
            hasTap = true
            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let finalText = result?.isFinal == true ? result?.bestTranscription.formattedString : nil
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    if let finalText {
                        self.complete(.success(finalText))
                    } else if error != nil {
                        self.complete(.failure(.capture))
                    }
                }
            }
            try engine.start()
            log.info("microphone started")
        } catch {
            cancel()
            log.error("microphone start failed")
            throw SpeechFailure.capture
        }
    }

    func finish() async -> String? {
        stopCapture()
        request?.endAudio()
        if let outcome { return try? outcome.get() }
        return await withCheckedContinuation { continuation in
            completion = continuation
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                self?.complete(.failure(.capture))
            }
        }
    }

    func cancel() {
        generation = UUID()
        stopCapture()
        task?.cancel()
        task = nil
        request = nil
        outcome = nil
        timeout?.cancel()
        timeout = nil
        completion?.resume(returning: nil)
        completion = nil
    }

    private func complete(_ result: Result<String, SpeechFailure>) {
        guard outcome == nil else { return }
        outcome = result
        stopCapture()
        timeout?.cancel()
        timeout = nil
        switch result {
        case .success: log.info("recognition finalized")
        case .failure: log.error("recognition did not finalize")
        }
        completion?.resume(returning: try? result.get())
        completion = nil
    }

    private func stopCapture() {
        if engine.isRunning { engine.stop() }
        if hasTap {
            engine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        if sessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
    }
}
