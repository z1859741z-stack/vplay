import CryptoKit
import Foundation

// 「一起听 聊天」 pieces with no UI and no network: the room's topic and key,
// sealing / opening messages, when a connection is wanted, the send limit
// and the in-memory message list. All unit-tested.

// MARK: - Room key and topic

struct ListenTogetherChatRoomKey: Sendable {
    static let topicPrefix = "coda/lt/v1/"

    let topic: String
    let key: SymmetricKey

    /// Topic `coda/lt/v1/<first 32 hex of sha256(roomId)>`; key = HKDF-SHA256
    /// over the room id and both member ids (sorted), so both sides derive the
    /// same key and only someone who knows the room and its members can read it.
    init(roomID: String, memberIDs: [String]) {
        topic = Self.topic(roomID: roomID)
        key = Self.deriveKey(roomID: roomID, memberIDs: memberIDs)
    }

    static func topic(roomID: String) -> String {
        let digest = SHA256.hash(data: Data(roomID.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return topicPrefix + String(hex.prefix(32))
    }

    static func deriveKey(roomID: String, memberIDs: [String]) -> SymmetricKey {
        let members = memberIDs.sorted().joined(separator: ",")
        let material = Data("room=\(roomID)|members=\(members)".utf8)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: material),
                                      salt: Data("coda/lt/v1/chat".utf8),
                                      info: Data("coda listen-together chat aes-gcm-256".utf8),
                                      outputByteCount: 32)
    }
}

// MARK: - Wire message

/// The plaintext inside every sealed message.
struct ListenTogetherChatPayload: Codable, Equatable, Sendable {
    static let version = 1
    static let maxCharacters = 500

    var v: Int
    var id: String
    var uid: String
    var name: String
    /// Sender's clock, epoch ms.
    var ts: Int64
    var text: String
}

enum ListenTogetherChatCodecError: Error, Equatable {
    case badEnvelope
    case badVersion
    case invalid
}

enum ListenTogetherChatCodec {
    /// First byte of every envelope; the rest is AES-GCM `combined` (nonce + ciphertext + tag).
    static let envelopeVersion: UInt8 = 1

    static func seal(_ payload: ListenTogetherChatPayload, with room: ListenTogetherChatRoomKey) throws -> Data {
        let plain = try JSONEncoder().encode(payload)
        let box = try AES.GCM.seal(plain, using: room.key, authenticating: Data(room.topic.utf8))
        guard let combined = box.combined else { throw ListenTogetherChatCodecError.badEnvelope }
        var out = Data([envelopeVersion])
        out.append(combined)
        return out
    }

    /// Opens an envelope; throws when it was not sealed with this room's key and topic, or is malformed.
    static func open(_ data: Data, with room: ListenTogetherChatRoomKey) throws -> ListenTogetherChatPayload {
        guard data.count > 1 + 12 + 16, data.first == envelopeVersion else { throw ListenTogetherChatCodecError.badEnvelope }
        let box = try AES.GCM.SealedBox(combined: Data(data.dropFirst()))
        let plain = try AES.GCM.open(box, using: room.key, authenticating: Data(room.topic.utf8))
        let payload = try JSONDecoder().decode(ListenTogetherChatPayload.self, from: plain)
        guard payload.v == ListenTogetherChatPayload.version else { throw ListenTogetherChatCodecError.badVersion }
        let text = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.id.isEmpty, payload.id.count <= 64, !payload.uid.isEmpty, !text.isEmpty,
              payload.text.count <= ListenTogetherChatPayload.maxCharacters else { throw ListenTogetherChatCodecError.invalid }
        return payload
    }

    /// What the user typed, ready to send: trimmed, at most 500 characters; nil when empty.
    static func clean(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(ListenTogetherChatPayload.maxCharacters))
    }
}

// MARK: - When to connect

/// The chat is wanted only while all of these hold. Anything else: no
/// connection at all.
struct ListenTogetherChatGate: Equatable, Sendable {
    var neteaseActive: Bool
    var signedIn: Bool
    var roomID: String?
    var selfID: String?
    var friendID: String?
    /// The 一起听 session is live (connected, or briefly reconnecting to NetEase).
    var sessionLive: Bool
    /// When the app went to the background; nil while active.
    var backgroundSince: Date?

    static let backgroundGrace: TimeInterval = 60

    struct Target: Equatable, Sendable {
        var roomID: String
        var selfID: String
        var friendID: String
        var memberIDs: [String] { [selfID, friendID].sorted() }
    }

    func target(now: Date) -> Target? {
        guard neteaseActive, signedIn, sessionLive,
              let roomID, !roomID.isEmpty, let selfID, !selfID.isEmpty,
              let friendID, !friendID.isEmpty, friendID != selfID else { return nil }
        if let since = backgroundSince, now.timeIntervalSince(since) > Self.backgroundGrace { return nil }
        return Target(roomID: roomID, selfID: selfID, friendID: friendID)
    }
}

// MARK: - Send limit

/// At most one message per `minimumInterval`.
struct ListenTogetherChatRateLimit: Sendable {
    var minimumInterval: TimeInterval = 0.5
    private(set) var lastSend: Date?

    init(minimumInterval: TimeInterval = 0.5) { self.minimumInterval = minimumInterval }

    func allows(at now: Date) -> Bool {
        guard let lastSend else { return true }
        return now.timeIntervalSince(lastSend) >= minimumInterval
    }

    /// Records a send when allowed; false when it is too soon.
    mutating func take(at now: Date) -> Bool {
        guard allows(at: now) else { return false }
        lastSend = now
        return true
    }
}

// MARK: - Reconnect backoff

enum ListenTogetherChatBackoff {
    /// 2, 4, 8, 16, 30, 60, 60… seconds.
    static func delay(afterFailures failures: Int) -> TimeInterval {
        let steps: [TimeInterval] = [0, 2, 4, 8, 16, 30, 60]
        return steps[min(max(failures, 0), steps.count - 1)]
    }
}

// MARK: - Messages

struct ListenTogetherChatMessage: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable { case sending, sent, failed }

    var id: String
    var senderID: String
    var senderName: String
    var text: String
    var date: Date
    var isMine: Bool
    var state: State
}

/// The session's messages, in arrival order, deduplicated by id. Memory only.
struct ListenTogetherChatLog: Sendable {
    static let limit = 300

    private(set) var messages: [ListenTogetherChatMessage] = []
    private var seen: Set<String> = []

    func contains(_ id: String) -> Bool { seen.contains(id) }

    /// Adds a message; false when its id is already here.
    @discardableResult
    mutating func append(_ message: ListenTogetherChatMessage) -> Bool {
        guard seen.insert(message.id).inserted else { return false }
        messages.append(message)
        if messages.count > Self.limit { messages.removeFirst(messages.count - Self.limit) }
        return true
    }

    mutating func setState(_ state: ListenTogetherChatMessage.State, for id: String) {
        guard let index = messages.lastIndex(where: { $0.id == id }) else { return }
        // A message seen echoed back by the broker stays sent.
        if messages[index].state == .sent, state == .failed { return }
        messages[index].state = state
    }

    mutating func removeAll() {
        messages.removeAll()
        seen.removeAll()
    }
}
