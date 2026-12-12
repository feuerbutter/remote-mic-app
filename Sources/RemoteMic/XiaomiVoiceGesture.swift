import CoreAudio
import Foundation

/// Only the Bluetooth stream counts as a press. The parallel HID notification
/// can stop hands-free, but must never count as a second tap.
struct XiaomiVoiceGesture {
    static let holdDelay: TimeInterval = 0.32
    static let doubleTapInterval: TimeInterval = 0.40

    enum Phase { case idle, deciding, holding, handsFree }
    enum Release: Equatable { case tap, handsFree, finish, ignore }

    private struct Tap {
        let device: UUID
        let target: pid_t
        let time: TimeInterval
    }

    private(set) var phase = Phase.idle
    private var first: Tap?
    private var press: Tap?
    private var isSecond = false
    private var preRoll: [Int16] = []

    var active: Bool { phase != .idle }
    var held: Bool { phase == .deciding || phase == .holding }

    mutating func begin(device: UUID, target: pid_t, now: TimeInterval) {
        isSecond = first.map {
            $0.device == device && $0.target == target && now >= $0.time &&
                now - $0.time <= Self.doubleTapInterval
        } ?? false
        first = nil
        press = Tap(device: device, target: target, time: now)
        phase = .deciding
        preRoll.removeAll(keepingCapacity: true)
    }

    /// Use the same upper bound as the Fn session if the main queue is busy.
    mutating func bufferIfDeciding(_ samples: [Int16]) -> Bool {
        guard phase == .deciding else { return false }
        preRoll.append(contentsOf: samples)
        if preRoll.count > 80_000 { preRoll.removeFirst(preRoll.count - 80_000) }
        return true
    }

    mutating func confirmHold() -> [Int16]? {
        guard phase == .deciding else { return nil }
        phase = .holding
        let samples = preRoll
        preRoll = []
        return samples
    }

    func holdDue(at now: TimeInterval) -> Bool {
        guard phase == .deciding, let press else { return false }
        return now - press.time >= Self.holdDelay
    }

    mutating func release(now: TimeInterval, target: pid_t, timedOut: Bool) -> Release {
        guard held, let press else { return .ignore }
        if timedOut || phase == .holding { return .finish }
        preRoll.removeAll(keepingCapacity: true)
        guard target == press.target else { return .finish }
        if isSecond {
            phase = .handsFree
            return .handsFree
        }
        first = Tap(device: press.device, target: target, time: now)
        return .tap
    }

    mutating func forgetTap() { first = nil }

    mutating func finish() {
        phase = .idle
        press = nil
        isSecond = false
        preRoll.removeAll(keepingCapacity: true)
    }
}

enum HandsFreeMicrophone {
    /// Unknown, virtual, aggregate, Bluetooth and both Continuity transports
    /// are deliberately absent. A closed laptop cannot supply its built-in mic.
    static func select(
        from devices: [AudioDeviceInfo], preferredUID: String, lidClosed: Bool,
        transport: (AudioDeviceID) -> AudioDevicePropertyID?
    ) -> AudioDeviceInfo? {
        let eligible = devices.filter { device in
            switch transport(device.id) {
            case kAudioDeviceTransportTypeBuiltIn: return !lidClosed
            case kAudioDeviceTransportTypeUSB: return true
            default: return false
            }
        }
        return eligible.first(where: { $0.uid == preferredUID }) ??
            eligible.first(where: { transport($0.id) == kAudioDeviceTransportTypeBuiltIn }) ??
            eligible.first
    }
}
