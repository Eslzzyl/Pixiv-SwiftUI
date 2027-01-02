import Foundation

nonisolated struct CrashReport: Codable, Sendable {
    let crashType: CrashType
    let timestamp: Date
    let appVersion: String
    let buildNumber: String
    let osVersion: String
    let deviceModel: String
    let signal: CrashSignal?
    let exception: CrashException?
    let callStacks: [CrashCallStack]
}

nonisolated enum CrashType: String, Codable, Sendable {
    case crash
    case uncaughtException
    case signal
    case fatalError
    case unknown
}

nonisolated struct CrashSignal: Codable, Sendable {
    let number: Int32
}

nonisolated struct CrashException: Codable, Sendable {
    let type: Int?
    let code: UInt64?
}

nonisolated struct CrashCallStack: Codable, Sendable {
    let attributedThread: Bool?
    let frames: [CrashFrame]

    enum CodingKeys: String, CodingKey {
        case attributedThread = "threadAttributed"
        case frames = "callStackRootFrames"
    }
}

nonisolated struct CrashFrame: Codable, Sendable {
    let binaryUUID: UUID?
    let offsetIntoBinaryTextSegment: UInt64?
    let subFrames: [CrashFrame]

    enum CodingKeys: String, CodingKey {
        case binaryUUID, offsetIntoBinaryTextSegment, subFrames
    }

    private enum AlternateKeys: String, CodingKey {
        case binaryUuid
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let uuid = try values.decodeIfPresent(String.self, forKey: .binaryUUID)
            ?? decoder.container(keyedBy: AlternateKeys.self).decodeIfPresent(String.self, forKey: .binaryUuid)
        binaryUUID = uuid.flatMap(UUID.init(uuidString:))
        offsetIntoBinaryTextSegment = try values.decodeIfPresent(UInt64.self, forKey: .offsetIntoBinaryTextSegment)
        subFrames = try values.decodeIfPresent([CrashFrame].self, forKey: .subFrames) ?? []
    }
}
