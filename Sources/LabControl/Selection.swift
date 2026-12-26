import ConversationCore

public struct Endpoint: Codable, Equatable, Sendable {
    public let uid: String
    public let deviceID: UInt32
    public let name: String
    public let transport: UInt32
    public let inputChannels: Int
    public let outputChannels: Int
    public internal(set) var headsetFamily: HeadsetFamily?
}

public struct Selection: Decodable, Sendable {
    struct Pair: Decodable, Sendable {
        let inputUID: String
        let outputUID: String
    }
    let schemaVersion: Int
    let participantA: Pair
    let participantB: Pair

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case participantA = "a"
        case participantB = "b"
    }

    public enum Problem: Error, Equatable {
        case unsupportedVersion, emptyUID, sharedEndpoint, ambiguousUID(String), wrongDirection(String)
        case unavailable(String)
    }

    func validateStructure() throws {
        guard schemaVersion == 1 else { throw Problem.unsupportedVersion }
        let first = Set([participantA.inputUID, participantA.outputUID])
        let second = Set([participantB.inputUID, participantB.outputUID])
        guard !first.contains(""), !second.contains("") else { throw Problem.emptyUID }
        guard first.isDisjoint(with: second) else { throw Problem.sharedEndpoint }
    }

    public func resolve(in inventory: [Endpoint]) throws -> [String: Endpoint] {
        try validateStructure()
        func endpoint(_ uid: String, channels: KeyPath<Endpoint, Int>) throws -> Endpoint {
            var matches = inventory.lazy.filter { $0.uid == uid }.makeIterator()
            guard let device = matches.next() else { throw Problem.unavailable(uid) }
            guard matches.next() == nil else { throw Problem.ambiguousUID(uid) }
            guard device[keyPath: channels] > 0 else { throw Problem.wrongDirection(uid) }
            return device
        }
        return try [
            "aInput": endpoint(participantA.inputUID, channels: \.inputChannels),
            "aOutput": endpoint(participantA.outputUID, channels: \.outputChannels),
            "bInput": endpoint(participantB.inputUID, channels: \.inputChannels),
            "bOutput": endpoint(participantB.outputUID, channels: \.outputChannels)
        ]
    }
}
