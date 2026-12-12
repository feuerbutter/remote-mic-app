import CryptoKit
import Foundation

// Ordinary control sockets close after one reply. Foreground clients
// renew presence, allowing for one missed check without a flicker.
enum CompanionPresence {
    static let interval: Duration = .seconds(10)
    static let lifetime: Duration = .seconds(25)
}

enum MacAction: String, Codable, CaseIterable, Sendable {
    case scrollUp, scrollDown, pageUp, pageDown, previousPage, nextPage, lastApp, missionControl
    case enter, backspace, up, down, newLine
}

enum ControlCommand: Codable, Equatable, Sendable {
    case ping
    case action(MacAction)
    case scroll(Int)
    case listApps
    case switchApp(UUID)
    case cycleApps(UUID?)
    case confirmApp(UUID)
    case cancelApp(UUID)
    case beginDictation
    case insertDictation(UUID, String)
    case cancelDictation(UUID)
    case startMacVoice
    case macVoiceAudio(UUID, Data)
    case finishMacVoice(UUID)
    case cancelMacVoice(UUID)
    case endMacVoice(UUID, VoiceCaptureReport)
    case watchPacket(WatchVoiceDelivery)
}

enum VoiceInputPort: String, Codable, Sendable { case builtIn, other, unavailable }

enum VoiceEndReason: String, Codable, Sendable {
    case finished, cancelled, background, interruption, noBuffers, captureFailure, backlog, linkFailure, durationLimit

    var failure: ControlFailure? {
        switch self {
        case .durationLimit: return .expired
        case .noBuffers: return .microphoneNoAudio
        case .captureFailure: return .microphoneUnavailable
        case .backlog, .interruption, .linkFailure: return .macVoiceInterrupted
        case .finished, .cancelled, .background: return nil
        }
    }
}

struct VoiceCaptureReport: Codable, Equatable, Sendable {
    let build: Int
    let port: VoiceInputPort
    let rate: Int
    let inputFrames: Int
    let inputPeak: Int
    let pcmPeak: Int
    let reason: VoiceEndReason
    var pcmFrames: Int?
}

enum VoiceSource: String, Codable, Sendable {
    case phone, watch
}

enum ControlFailure: String, Codable, Error, Sendable {
    case unpaired, unreachable, permissionRequired, noEditableField, targetChanged
    case expired, invalidText, insertionUnavailable, eventUnavailable, invalidRequest
    case noSwitchableApps, appSelectionExpired
    case macVoiceUnavailable, virtualInputRequired, macVoiceBusy, microphoneUnavailable, macVoiceInterrupted
    case microphoneNoAudio, microphoneMuted
}

enum ControlReply: Codable, Equatable, Sendable {
    case accepted
    case dictationTarget(UUID)
    case macVoiceStarted(UUID)
    case bufferedWatchStarted(UUID)
    case sequencedWatchStarted(UUID)
    case appSelection(RemoteAppSelection)
    case appList([RemoteAppSelection])
    case failure(ControlFailure)
}

struct RemoteAppSelection: Codable, Equatable, Identifiable, Sendable {
    let token: UUID
    let name: String
    let iconPNG: Data?
    var id: UUID { token }

    init(token: UUID, name: String, iconPNG: Data? = nil) {
        self.token = token
        self.name = name
        self.iconPNG = iconPNG
    }
}

enum MacVoiceAudio {
    static let sampleRate = 16_000.0
    static let packetBytes = 6_400
    static let firstPacketBytes = 2_560

    static func valid(_ data: Data) -> Bool {
        (2...packetBytes).contains(data.count) && data.count.isMultiple(of: 2)
    }
}

struct ScrollSteps {
    static let maximumBatch = 12
    private var remainder = 0.0

    static func crownLines(from previous: Double, to current: Double) -> Int {
        let lines = ((current - previous) * 4).rounded()
        return Int(max(-Double(maximumBatch), min(Double(maximumBatch), lines)))
    }

    mutating func consume(points: Double, pointsPerLine: Double) -> Int {
        let distance = remainder + points
        let wholeLines = (distance / pointsPerLine).rounded(.towardZero)
        remainder = distance - wholeLines * pointsPerLine
        return Int(min(Double(Self.maximumBatch), max(-Double(Self.maximumBatch), wholeLines)))
    }
}

struct ControlRequest: Codable, Sendable {
    let version = 1
    let id: UUID
    let command: ControlCommand
    let voiceSource: VoiceSource?
    let bufferedWatch: Bool?
    let sequencedWatch: Bool?

    private enum CodingKeys: String, CodingKey { case version, id, command, voiceSource, bufferedWatch, sequencedWatch }

    init(_ command: ControlCommand, voiceSource: VoiceSource? = nil, bufferedWatch: Bool = false,
         sequencedWatch: Bool = false) {
        id = UUID()
        self.command = command
        self.voiceSource = voiceSource
        self.bufferedWatch = bufferedWatch ? true : nil
        self.sequencedWatch = sequencedWatch ? true : nil
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard try fields.decode(Int.self, forKey: .version) == version else {
            throw ControlFailure.invalidRequest
        }
        id = try fields.decode(UUID.self, forKey: .id)
        command = try fields.decode(ControlCommand.self, forKey: .command)
        voiceSource = try fields.decodeIfPresent(VoiceSource.self, forKey: .voiceSource)
        bufferedWatch = try fields.decodeIfPresent(Bool.self, forKey: .bufferedWatch)
        sequencedWatch = try fields.decodeIfPresent(Bool.self, forKey: .sequencedWatch)
    }
}

struct ControlInvitation: Equatable {
    static let serviceType = "_sayallctl._tcp"
    let id: UUID
    let key: Data

    var serviceName: String { id.uuidString.lowercased() }
    var code: String { "sayall-control:1:" + serviceName + ":" + key.base64EncodedString() }

    init() {
        id = UUID()
        key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    init?(code: String) {
        let fields = code.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard fields.count == 4, fields[0] == "sayall-control", fields[1] == "1",
              let id = UUID(uuidString: String(fields[2])),
              let key = Data(base64Encoded: String(fields[3])), key.count == 32 else { return nil }
        self.id = id
        self.key = key
    }
}

enum ControlFrame {
    static let maximumLength = 32_768
    // One 48 kB Watch batch plus base64 and the command envelope.
    static let maximumWatchLength = 65_536
    static let maximumTextBytes = 2_000

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let payload = try encoder.encode(value)
        guard !payload.isEmpty, validLength(payload.count, for: value) else { throw ControlFailure.invalidRequest }
        var size = UInt32(payload.count).bigEndian
        var frame = withUnsafeBytes(of: &size) { Data($0) }
        frame.append(payload)
        return frame
    }

    static func appList(_ apps: [RemoteAppSelection]) -> ControlReply {
        let names = apps.map { RemoteAppSelection(token: $0.token, name: $0.name) }
        let encoder = JSONEncoder()
        guard let namesSize = try? encoder.encode(ControlReply.appList(names)).count else {
            return .appList(names)
        }
        var remaining = maximumLength - namesSize
        let choices = zip(names, apps).map { name, app in
            guard let icon = app.iconPNG, let bytes = try? encoder.encode(icon).count else { return name }
            // Add the JSON field name, colon, and comma to the encoded data value.
            let fieldSize = bytes + #","iconPNG":"#.utf8.count
            guard fieldSize <= remaining else { return name }
            remaining -= fieldSize
            return app
        }
        return .appList(choices)
    }

    static func validLength<T>(_ size: Int, for value: T) -> Bool {
        if let request = value as? ControlRequest, case .watchPacket = request.command {
            return size <= maximumWatchLength
        }
        return size <= maximumLength
    }

    static func payloadLength(_ header: Data, allowWatch: Bool = false) -> Int? {
        guard header.count == 4 else { return nil }
        let size = header.reduce(0) { ($0 << 8) | Int($1) }
        return (1...(allowWatch ? maximumWatchLength : maximumLength)).contains(size) ? size : nil
    }
}
