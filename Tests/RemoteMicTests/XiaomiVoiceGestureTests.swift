import CoreAudio
import Foundation
import Testing
@testable import RemoteMic

@Suite("Xiaomi microphone gestures")
struct XiaomiVoiceGestureTests {
    private let remote = UUID()
    private let target: pid_t = 51

    @Test func longHoldPreservesStartAndClosesOnceAfterTheTail() {
        var gesture = XiaomiVoiceGesture()
        gesture.begin(device: remote, target: target, now: 0)
        let buffered = gesture.bufferIfDeciding([1, 2, 3])
        #expect(buffered)
        #expect(!gesture.holdDue(at: 0.17))
        #expect(gesture.holdDue(at: 0.4))

        let scheduler = VoiceInputManualScheduler()
        var keys: [Bool] = []
        var played: [Int16] = []
        var drained: (() -> Void)?
        let session = VoiceFnTapSessionController(
            schedule: scheduler.schedule,
            setFunctionKeyPressed: { keys.append($0); return true },
            enqueueAudio: { played.append(contentsOf: $0) },
            drainAudio: { _, done in drained = done },
            onFailure: { _ in Issue.record("Unexpected trigger failure") }
        )
        session.setEnabled(true)
        #expect(session.startVoice())
        #expect(session.receive(gesture.confirmHold() ?? []))
        #expect(gesture.confirmHold() == nil)
        scheduler.advance(by: 45.6)
        let bufferedTail = gesture.bufferIfDeciding([4])
        #expect(!bufferedTail)
        #expect(session.receive([4]))
        #expect(played == [1, 2, 3, 4])
        #expect(gesture.release(now: 45.6, target: target, timedOut: false) == .finish)
        gesture.finish()
        #expect(session.stopVoice())
        // The remote can still have 15,360 samples buffered after a long hold.
        let tail = 15_360.0 / 16_000
        #expect(VoiceFnTapSessionController.playbackDrainLimit > tail)
        scheduler.advance(by: tail)
        #expect(session.phase == .draining(1))
        #expect(keys == [true, false])
        drained?()
        scheduler.advance(by: 0.2)
        drained?()
        #expect(keys == [true, false, true, false])
        #expect(session.phase == .idle)

        // The recovery tap after a long hold must not create another session.
        gesture.begin(device: remote, target: target, now: 46.1)
        #expect(gesture.release(now: 46.22, target: target, timedOut: false) == .tap)
        gesture.finish()
        #expect(gesture.confirmHold() == nil)
    }

    @Test func handsFreeRequiresTwoShortReleasesAndDoesNotForwardTheirAudio() {
        var gesture = XiaomiVoiceGesture()
        gesture.begin(device: remote, target: target, now: 1)
        let first = gesture.bufferIfDeciding([7])
        #expect(first)
        #expect(gesture.release(now: 1.13, target: target, timedOut: false) == .tap)
        gesture.finish()
        #expect(!gesture.active)
        gesture.begin(device: remote, target: target, now: 1.32)
        #expect(gesture.phase == .deciding)
        let second = gesture.bufferIfDeciding([8])
        #expect(second)
        #expect(gesture.release(now: 1.45, target: target, timedOut: false) == .handsFree)
        #expect(gesture.active && !gesture.held)
        #expect(gesture.confirmHold() == nil)
        #expect(gesture.release(now: 1.48, target: target, timedOut: false) == .ignore)
        gesture.finish()
        gesture.begin(device: remote, target: target, now: 1.75)
        #expect(gesture.confirmHold() == [])
    }

    @Test func delayedSecondTapDifferentTargetTimeoutAndStopNeverLatch() {
        for scenario in ["late", "different_app", "different_device", "timeout", "stop", "held"] {
            var gesture = XiaomiVoiceGesture()
            gesture.begin(device: remote, target: target, now: 0)
            #expect(gesture.release(now: 0.1, target: target, timedOut: false) == .tap)
            gesture.finish()
            if scenario == "stop" { gesture.forgetTap() }
            let now = scenario == "late" ? 0.7 : 0.25
            let app = scenario == "different_app" ? target + 1 : target
            gesture.begin(device: scenario == "different_device" ? UUID() : remote, target: app, now: now)
            if scenario == "held" { _ = gesture.confirmHold() }
            let end = gesture.release(now: now + 0.1, target: app, timedOut: scenario == "timeout")
            #expect(end == (["timeout", "held"].contains(scenario) ? .finish : .tap))
        }
    }

    @Test func closedLidCannotPromoteContinuityAndUnavailableInputIsSafe() {
        let devices = (1...7).map { AudioDeviceInfo(id: UInt32($0), uid: String($0), name: "Microphone") }
        let types: [UInt32: UInt32] = [
            1: kAudioDeviceTransportTypeContinuityCaptureWireless,
            2: kAudioDeviceTransportTypeContinuityCaptureWired,
            3: kAudioDeviceTransportTypeVirtual,
            4: kAudioDeviceTransportTypeBluetooth,
            5: kAudioDeviceTransportTypeBuiltIn,
            6: kAudioDeviceTransportTypeUSB
        ]
        func selected(_ devices: [AudioDeviceInfo], closed: Bool, preferred: String) -> UInt32? {
            HandsFreeMicrophone.select(from: devices, preferredUID: preferred, lidClosed: closed) { types[$0] }?.id
        }
        #expect(selected(devices, closed: true, preferred: "1") == 6)
        #expect(selected(devices, closed: false, preferred: "2") == 5)
        #expect(selected(devices, closed: false, preferred: "6") == 6)
        #expect(selected(devices.filter { $0.id != 6 }, closed: true, preferred: "5") == nil)
    }

    @Test func onlyExplicitDictationControlsMatch() {
        typealias State = CodexDictationControl.State
        #expect(State(label: "Stop dictation") == .recording)
        #expect(State(label: "Finishing dictation") == .finishing)
        #expect(State(label: "Dictate") == .idle)
        for label in ["Stop", "Cancel dictation", "Send", "Stop running task", ""] {
            #expect(State(label: label) == .unknown)
        }
    }

    @Test func stopShortcutRequiresAnEnabledRecordingInTheOriginalForegroundWindow() {
        typealias State = CodexDictationControl.State
        #expect(State.recording.stopAction(enabled: true, sameForegroundWindow: true) == .shortcut)
        #expect(State.recording.stopAction(enabled: true, sameForegroundWindow: false) == .press)
        #expect(State.recording.stopAction(enabled: false, sameForegroundWindow: true) == .skip)
        for state in [State.idle, .finishing, .unknown] {
            #expect(state.stopAction(enabled: true, sameForegroundWindow: true) == .skip)
            #expect(state.stopAction(enabled: true, sameForegroundWindow: false) == .skip)
        }
    }

    @Test func activeQuestionPromptWinsOverIdleMainComposerInEitherOrder() {
        typealias State = CodexDictationControl.State
        let buttons = ["Stop", "Dictate", "Send", "Stop dictation", "Cancel dictation"]
        for order in [buttons, Array(buttons.reversed())] {
            var controls = CodexDictationControl.Controls<Int>()
            for (index, label) in order.enumerated() {
                controls.observe(State(label: label), button: index)
            }
            #expect(controls.count == 2)
            #expect(controls.button == order.firstIndex(of: "Stop dictation"))
            #expect(controls.state.stopAction(
                enabled: true, sameForegroundWindow: true, multipleEditors: controls.count > 1
            ) == .click)
            #expect(controls.state.stopAction(
                enabled: true, sameForegroundWindow: false, multipleEditors: true
            ) == .press)
        }
    }

    @Test func finishingPromptDoesNotToggleTheIdleMainEditor() {
        var controls = CodexDictationControl.Controls<Int>()
        controls.observe(.idle, button: 1)
        controls.observe(.finishing, button: 2)
        controls.observe(.idle, button: 3)
        #expect(controls.state == .finishing)
        #expect(controls.state.stopAction(
            enabled: true, sameForegroundWindow: true, multipleEditors: true
        ) == .skip)
    }
}
