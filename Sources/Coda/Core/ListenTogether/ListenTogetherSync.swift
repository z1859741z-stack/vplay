import Foundation

// 一起听 (NetEase 1v1 Listen Together): the parts with no UI and no network —
// invite links, the room's wire state and the sync state machine that turns
// what the room says into what the local player should do, and decides which
// local changes are worth telling the room. Foundation only, so it is unit
// tested on its own (ListenTogetherSyncTests).
//
// Protocol notes (api-enhanced listentogether_* modules, MeloX-Android's
// NeteaseListenTogetherTransport): the room keeps one shared queue
// (`displayList`, plus `randomList` in shuffle mode) versioned per user, and
// the last play command (`commandType`, `targetSongId`, `progress` in ms,
// `playStatus`, the sender's `userId`, its `clientSeq`, the server's
// `serverSeq`). There is no push channel for third-party clients: each side
// polls `sync/playlist/get`, and the server keeps the room alive while
// heartbeats arrive.

// MARK: - Invite links

struct ListenTogetherInvite: Equatable, Sendable {
    var roomId: String
    var inviterId: String
    var songId: String?

    /// Every invite format seen so far, anywhere in pasted text:
    /// `/listen-together/share/?roomId=…&inviterId=…`,
    /// `/listen-together/multishare/index.html?roomId=…&inviterUid=…`,
    /// HTML-escaped ampersands and percent-encoded values included.
    static func parse(_ text: String) -> ListenTogetherInvite? {
        var normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized = normalized.replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
        guard !normalized.isEmpty else { return nil }
        // A link that was percent-encoded as a whole (inside another URL).
        if normalized.range(of: "roomId%3D", options: .caseInsensitive) != nil,
           let decoded = normalized.removingPercentEncoding {
            normalized = decoded.replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
        }
        var values: [String: String] = [:]
        let pattern = #"(?i)(?:[?&#]|^|\s)(roomId|inviterId|inviterUid|songId)=([^&#\s)\]"'<>，。]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(normalized.startIndex..., in: normalized)
        for match in regex.matches(in: normalized, range: range) {
            guard let keyRange = Range(match.range(at: 1), in: normalized),
                  let valueRange = Range(match.range(at: 2), in: normalized) else { continue }
            let key = normalized[keyRange].lowercased()
            let raw = String(normalized[valueRange])
            let value = (raw.removingPercentEncoding ?? raw).trimmingCharacters(in: .whitespaces)
            if !value.isEmpty, values[key] == nil { values[key] = value }
        }
        guard let roomId = values["roomid"], isRoomID(roomId) else { return nil }
        guard let inviter = values["inviterid"] ?? values["inviteruid"], isNumericID(inviter) else { return nil }
        let song = values["songid"].flatMap { isNumericID($0) ? $0 : nil }
        return ListenTogetherInvite(roomId: roomId, inviterId: inviter, songId: song)
    }

    /// Short links the official app's share text may use instead of the full one.
    static func shortLinks(in text: String) -> [URL] {
        guard let regex = try? NSRegularExpression(pattern: #"(?i)https?://[^\s，。、"'<>()（）\]\[]+"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match -> URL? in
            guard let found = Range(match.range, in: text) else { return nil }
            return URL(string: String(text[found]))
        }.filter { url in
            guard let host = url.host?.lowercased() else { return false }
            return host == "163cn.tv" || host.hasSuffix(".163cn.tv") || host == "y.music.163.com"
                || host == "st.music.163.com" || host == "music.163.com" || host.hasSuffix(".music.163.com")
        }
    }

    /// The link the official app opens (the same page api-enhanced's host demo shares).
    static func shareURL(roomId: String, inviterId: String, songId: String?) -> URL? {
        var components = URLComponents(string: "https://st.music.163.com/listen-together/share/")
        var items: [URLQueryItem] = []
        if let songId, isNumericID(songId) { items.append(URLQueryItem(name: "songId", value: songId)) }
        items.append(URLQueryItem(name: "roomId", value: roomId))
        items.append(URLQueryItem(name: "inviterId", value: inviterId))
        components?.queryItems = items
        return components?.url
    }

    static func isRoomID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128 && value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" || $0 == "-"
        }
    }

    static func isNumericID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 20 && value.first != "0" && value.allSatisfy(\.isASCIIDigit)
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

// MARK: - Wire state

struct ListenTogetherUser: Equatable, Sendable, Identifiable {
    var id: String
    var nickname: String
    var avatarURL: URL?
}

struct ListenTogetherRoom: Equatable, Sendable {
    var id: String
    var creatorId: String
    var users: [ListenTogetherUser]
    /// Scalar fields the plugin passed through (expiry, intervals…), by name.
    var extras: [String: String] = [:]
    /// What the room replies said about its chat (plugin 1.2.2-ethan+), nil when unknown.
    var chat: ListenTogetherChatState? = nil

    func friend(of selfID: String) -> ListenTogetherUser? { users.first { $0.id != selfID } }
}

struct ListenTogetherCommand: Equatable, Sendable {
    enum Kind: String, Sendable {
        case play = "PLAY", pause = "PAUSE", next = "NEXT", previous = "PREV", goTo = "GOTO", progress = "PROGRESS"
    }

    var type: String
    var targetSongId: String
    var formerSongId: String
    var progressMs: Int
    var isPlaying: Bool
    var userId: String
    var clientSeq: Int
    var serverSeq: Int
    /// A server timestamp of the command, when the reply carried one (epoch ms).
    var serverTimeMs: Int64?

    var kind: Kind? { Kind(rawValue: type.uppercased()) }
    var signature: String { "\(serverSeq):\(clientSeq):\(userId):\(targetSongId):\(progressMs):\(isPlaying):\(type)" }
}

struct ListenTogetherSnapshot: Equatable, Sendable {
    var displayIds: [String]
    var randomIds: [String]
    var playMode: String
    /// Queue version per user id.
    var versions: [String: Int]
    var command: ListenTogetherCommand?

    var randomMode: Bool {
        let mode = playMode.uppercased()
        return mode.contains("RANDOM") || mode.contains("SHUFFLE")
    }

    /// The order songs actually play in: the shuffled list in shuffle mode.
    var playbackIds: [String] { randomMode && !randomIds.isEmpty ? randomIds : displayIds }
    var queueSignature: String { playMode + "|" + displayIds.joined(separator: ",") + "|" + randomIds.joined(separator: ",") }
}

/// What the local player is doing, in NetEase ids (nil: not a NetEase song).
struct ListenTogetherLocalState: Equatable, Sendable {
    var songId: String?
    var isPlaying: Bool
    var positionMs: Int
    /// The local play order, NetEase songs only.
    var queueIds: [String]
}

/// What the player should do to match the room.
enum ListenTogetherAction: Equatable, Sendable {
    /// Load the room's queue and start at `startAt`.
    case replaceQueue(ids: [String], startAt: String, positionMs: Int, play: Bool)
    /// Play a song already in the local queue.
    case jump(songId: String, positionMs: Int, play: Bool)
    /// A song in neither queue: load it alone.
    case loadSong(songId: String, positionMs: Int, play: Bool)
    case seek(positionMs: Int)
    case setPlaying(Bool)
    /// This side created the room and has music: tell the room its queue and song.
    case publishLocalState
}

/// A local change the controller considers telling the room about.
enum ListenTogetherLocalEvent: Equatable, Sendable {
    case play(songId: String)
    case pause(songId: String)
    case seek(songId: String, positionMs: Int)
    case songChanged(from: String?, to: String)
    case queueChanged(ids: [String])
}

// MARK: - Server clock

/// This device's offset to NetEase's clock, from the HTTP `Date` header of
/// poll replies (whole seconds). Each reply bounds the offset: the server's
/// second `D` started at or before the reply left the server and ended after
/// the request arrived, so `D - recv ≤ offset < D + 1000 - sent`. Intersecting
/// the bounds of many replies narrows the offset to well under a second.
struct ListenTogetherClock: Equatable, Sendable {
    private(set) var lowerMs: Double = -.infinity
    private(set) var upperMs: Double = .infinity
    private(set) var samples = 0
    /// The last round trip, ms.
    private(set) var rttMs: Double = 0

    /// One reply: the server's Date (epoch ms, whole seconds), when the request
    /// left and when its answer arrived (this device's epoch ms).
    mutating func add(serverDateMs: Double, sentMs: Double, receivedMs: Double) {
        guard receivedMs >= sentMs, receivedMs - sentMs < 10_000 else { return }
        rttMs = receivedMs - sentMs
        let lower = serverDateMs - receivedMs
        let upper = serverDateMs + 1000 - sentMs
        if lower > upperMs || upper < lowerMs {
            // Inconsistent with what was learned (the device clock jumped): start over.
            lowerMs = lower
            upperMs = upper
            samples = 1
            return
        }
        lowerMs = max(lowerMs, lower)
        upperMs = min(upperMs, upper)
        samples += 1
    }

    /// Server time minus device time, ms (nil before the first sample).
    var offsetMs: Double? { samples > 0 ? (lowerMs + upperMs) / 2 : nil }
    /// ± how far off `offsetMs` can be, ms.
    var uncertaintyMs: Double? { samples > 0 ? (upperMs - lowerMs) / 2 : nil }
}

// MARK: - Chat (实验)

/// The room's chat as the status reply describes it (numbers only; the chat
/// room id itself stays in the plugin). `unlockTextChatNeededMs` /
/// `unlockChatNeededMs` are inferred to be the listening time still needed
/// before (text) chat unlocks; the run log watches them to confirm they fall.
struct ListenTogetherChatState: Equatable, Sendable {
    var hasChatRoomId = false
    var ltType: String?
    var unlockTextChatNeededMs: Int?
    var unlockChatNeededMs: Int?

    /// The wait that gates sending text: the text-chat one, else the general one.
    var lockMs: Int? { unlockTextChatNeededMs ?? unlockChatNeededMs }
}

/// The send lock, counted down locally between status reads.
struct ListenTogetherChatLock: Equatable, Sendable {
    /// ms still needed when last read from the server, and when that was.
    var remainingMs: Int
    var readAt: Date

    /// ms left at `now` (never below 0).
    func remaining(at now: Date) -> Int {
        max(0, remainingMs - Int(now.timeIntervalSince(readAt) * 1000))
    }
    func isLocked(at now: Date) -> Bool { remaining(at: now) > 0 }
    /// Whole minutes shown in 「聊天将在 X 分钟后解锁」 (rounded up, at least 1 while locked).
    func minutesLeft(at now: Date) -> Int {
        let ms = remaining(at: now)
        return ms <= 0 ? 0 : max(1, Int((Double(ms) / 60_000).rounded(.up)))
    }
    /// From a status reply: a lock while the gating value is > 0, else nil.
    static func from(_ chat: ListenTogetherChatState?, at now: Date) -> ListenTogetherChatLock? {
        guard let ms = chat?.lockMs, ms > 0 else { return nil }
        return ListenTogetherChatLock(remainingMs: ms, readAt: now)
    }
}

struct ListenTogetherChatMessage: Equatable, Sendable, Identifiable {
    var userId: String
    var nickname: String
    var text: String
    /// Epoch ms as the server stamped it (0: unknown).
    var time: Int64
    var isMine: Bool
    /// Not confirmed by the server yet (sent from here, history not caught up).
    var isPending = false

    /// The server gives no message id: sender + send time (+ text for messages without a time).
    var id: String { time > 0 ? "\(userId):\(time)" : "\(userId):0:\(text)" }

    /// History merged into what is shown: deduplicated by sender + send time,
    /// oldest first, a pending local copy dropped once the server has it.
    static func merge(_ shown: [ListenTogetherChatMessage], with fetched: [ListenTogetherChatMessage],
                      limit: Int = 200) -> [ListenTogetherChatMessage] {
        var byID: [String: ListenTogetherChatMessage] = [:]
        for message in shown where !message.isPending { byID[message.id] = message }
        for message in fetched { byID[message.id] = message }
        var merged = byID.values.sorted { ($0.time, $0.id) < ($1.time, $1.id) }
        let confirmed = Set(merged.filter(\.isMine).map(\.text))
        merged += shown.filter { $0.isPending && !confirmed.contains($0.text) }
        return Array(merged.suffix(limit))
    }
}

// MARK: - Sync engine

/// The room ↔ player state machine. One per room session; all times come in
/// as arguments so it is deterministic under test.
struct ListenTogetherSyncEngine: Sendable {
    struct Tuning: Sendable {
        /// On a partner's PLAY / PAUSE, a follower more than this far from the room's position seeks.
        var driftToleranceMs = 800
        /// On a partner's explicit seek (PROGRESS / GOTO), the tolerance is this.
        var seekToleranceMs = 300
        /// The periodic check corrects drift above this, once it is seen on
        /// `driftConfirmations` polls in a row in the same direction (one
        /// sample can be a buffering blip; two in a row is real drift).
        var periodicDriftMs = 500
        var driftConfirmations = 2
        /// Drift above this is corrected on the first sample.
        var largeDriftMs = 2_000
        /// A periodic drift fix waits this long after the previous one (and
        /// after any seek), so a seek that has not settled is not chased.
        var driftCooldown: TimeInterval = 3
        /// A server-stamped command is trusted up to this old (with the clock offset applied).
        var stampWindow: TimeInterval = 300
        /// A stale copy that keeps coming back this many polls in a row, with a
        /// command never seen before, is taken as the room's real state (the
        /// partner's app restarted its counter).
        var staleAcceptAfter = 3
        /// Extrapolating an old command stops being trustworthy after this.
        var extrapolationLimit: TimeInterval = 10 * 60
        /// Local changes matching what the room just asked for are echoes for this long.
        var echoWindow: TimeInterval = 3
        /// Seeks right after applying a remote seek or song change are echoes for this long.
        var seekEchoWindow: TimeInterval = 2
        /// The average age of a command when a poll first sees it (half the poll interval plus the round trip).
        var observationLatency: TimeInterval = 0.6
    }

    /// How a partner command was timed when it was first adopted (for the run log).
    struct Observation: Equatable, Sendable {
        var command: ListenTogetherCommand
        /// The command's age when first seen, ms.
        var ageMs: Int
        /// True when the age came from the command's server stamp.
        var stamped: Bool
    }

    struct Expectation: Equatable, Sendable {
        var songId: String
        var isPlaying: Bool
        var until: Date
    }

    let selfID: String
    var isCreator: Bool
    var tuning = Tuning()

    private(set) var hasSynced = false
    private(set) var lastQueueSignature: String?
    private(set) var lastCommandSignature: String?
    /// The partner's last command and when it was first seen; the follower's clock.
    private(set) var remoteClock: (command: ListenTogetherCommand, seenAt: Date)?
    private(set) var expectation: Expectation?
    private(set) var seekEchoUntil: Date = .distantPast
    private(set) var lastDriftFix: Date = .distantPast
    /// The queue this side last told the room, and the one it last took from it.
    private(set) var lastReportedQueue: [String]?
    private(set) var lastAppliedQueue: [String]?
    /// What this side last told the room it is playing.
    private(set) var lastReported: (songId: String, isPlaying: Bool)?
    private(set) var clientSeq = 0
    private(set) var playlistVersion = 0
    /// Server time minus device time, ms (from ListenTogetherClock).
    var clockOffsetMs: Double = 0
    /// The newest command seen per partner, by (clientSeq, serverSeq), and the
    /// signatures of partner commands already seen: an older or repeated one
    /// is a stale copy of the room and is never applied again.
    private(set) var newestByAuthor: [String: (clientSeq: Int, serverSeq: Int)] = [:]
    private(set) var seenPartnerSignatures: [String] = []
    /// Consecutive stale replies, and the signature they carried.
    private(set) var staleStreak = 0
    private var staleSignature: String?
    private(set) var lastObservation: Observation?
    private var driftSamples: (count: Int, sign: Int, at: Date) = (0, 0, .distantPast)
    /// Set when the app returns to the foreground or reconnects: the next
    /// snapshot is applied in full, not only what changed.
    var needsFullResync = false

    init(selfID: String, isCreator: Bool, tuning: Tuning = Tuning()) {
        self.selfID = selfID
        self.isCreator = isCreator
        self.tuning = tuning
    }

    // MARK: Sequencing

    mutating func nextClientSeq() -> Int {
        clientSeq += 1
        return clientSeq
    }

    mutating func nextPlaylistVersion() -> Int {
        playlistVersion += 1
        return playlistVersion
    }

    // MARK: Room → player

    /// Where the room's song is now, by the partner's last command.
    func expectedRemotePositionMs(now: Date) -> Int? {
        guard let clock = remoteClock else { return nil }
        return position(of: clock.command, seenAt: clock.seenAt, now: now)
    }

    private func position(of command: ListenTogetherCommand, seenAt: Date, now: Date) -> Int {
        Self.position(of: command, seenAt: seenAt, now: now, latency: tuning.observationLatency,
                      clockOffsetMs: clockOffsetMs, stampWindow: tuning.stampWindow)
    }

    /// The command's age at `now`, seconds, and whether its server stamp gave it.
    static func age(of command: ListenTogetherCommand, seenAt: Date, now: Date, latency: TimeInterval,
                    clockOffsetMs: Double = 0, stampWindow: TimeInterval = 300) -> (seconds: TimeInterval, stamped: Bool) {
        if let stamp = command.serverTimeMs {
            // The stamp is the server's clock; compare it with the server's now.
            let serverNow = now.timeIntervalSince1970 + clockOffsetMs / 1000
            let stamped = serverNow - Double(stamp) / 1000
            // A stamp slightly in the future is clock noise; a far one is not a send time.
            if stamped >= -2, stamped <= stampWindow { return (max(0, stamped), true) }
        }
        return (max(0, now.timeIntervalSince(seenAt) + latency), false)
    }

    static func position(of command: ListenTogetherCommand, seenAt: Date, now: Date, latency: TimeInterval,
                         clockOffsetMs: Double = 0, stampWindow: TimeInterval = 300) -> Int {
        guard command.isPlaying else { return max(0, command.progressMs) }
        let age = age(of: command, seenAt: seenAt, now: now, latency: latency, clockOffsetMs: clockOffsetMs, stampWindow: stampWindow).seconds
        return max(0, command.progressMs + Int((age * 1000).rounded()))
    }

    // MARK: Stale copies

    /// Whether a partner command is older than (or the same as) one already seen from that partner.
    func isOldPartnerCommand(_ command: ListenTogetherCommand) -> Bool {
        guard command.userId != selfID, !command.userId.isEmpty else { return false }
        if command.signature != lastCommandSignature, seenPartnerSignatures.contains(command.signature) { return true }
        guard let newest = newestByAuthor[command.userId] else { return false }
        if command.clientSeq > 0, newest.clientSeq > 0, command.clientSeq != newest.clientSeq {
            return command.clientSeq < newest.clientSeq
        }
        if command.clientSeq == newest.clientSeq, command.serverSeq > 0, newest.serverSeq > 0 {
            return command.serverSeq < newest.serverSeq
        }
        return false
    }

    private mutating func notePartner(_ command: ListenTogetherCommand) {
        guard command.userId != selfID, !command.userId.isEmpty else { return }
        newestByAuthor[command.userId] = (command.clientSeq, command.serverSeq)
        if !seenPartnerSignatures.contains(command.signature) {
            seenPartnerSignatures.append(command.signature)
            if seenPartnerSignatures.count > 32 { seenPartnerSignatures.removeFirst(seenPartnerSignatures.count - 32) }
        }
    }

    /// Reads one poll of the room and returns what the player should do.
    mutating func ingest(_ snapshot: ListenTogetherSnapshot, local: ListenTogetherLocalState, now: Date,
                         staleHint: Bool = false) -> [ListenTogetherAction] {
        // Keep this side's counters ahead of anything the room already saw from it.
        if let version = snapshot.versions[selfID] { playlistVersion = max(playlistVersion, version) }
        if let command = snapshot.command, command.userId == selfID { clientSeq = max(clientSeq, command.clientSeq) }

        // A stale copy of the room (an older partner command, or one the
        // plugin flagged) is not applied: following it would rewind the song.
        // The partner's clock keeps running meanwhile, so drift is still kept.
        if hasSynced {
            let repeated = snapshot.command.map { $0.userId != selfID && $0.signature != lastCommandSignature
                && seenPartnerSignatures.contains($0.signature) } ?? false
            let older = snapshot.command.map { isOldPartnerCommand($0) } ?? false
            if repeated || older || staleHint {
                let signature = snapshot.command?.signature ?? "-"
                staleStreak = signature == staleSignature ? staleStreak + 1 : 1
                staleSignature = signature
                // A command seen before is never taken again; a never-seen
                // older one, or a plugin hint alone, is taken once it persists.
                if repeated || staleStreak < tuning.staleAcceptAfter {
                    if let fix = driftFix(local: local, now: now) { return [fix] }
                    return []
                }
                if let command = snapshot.command, command.userId != selfID { newestByAuthor[command.userId] = nil }
            }
        }
        staleStreak = 0
        staleSignature = nil
        if let command = snapshot.command { notePartner(command) }

        let queueChanged = snapshot.queueSignature != lastQueueSignature
        let commandChanged = snapshot.command?.signature != lastCommandSignature
        lastQueueSignature = snapshot.queueSignature
        lastCommandSignature = snapshot.command?.signature

        if !hasSynced {
            hasSynced = true
            needsFullResync = false
            if isCreator, local.songId != nil, !local.queueIds.isEmpty {
                return [.publishLocalState]
            }
            return applyFully(snapshot, local: local, now: now)
        }
        if needsFullResync {
            needsFullResync = false
            return applyFully(snapshot, local: local, now: now)
        }

        var actions: [ListenTogetherAction] = []
        var working = local
        let remoteIds = snapshot.playbackIds
        if queueChanged, !remoteIds.isEmpty, remoteIds != lastReportedQueue, remoteIds != local.queueIds {
            // Keep the current song when it is still in the new queue and no new
            // command moves it; otherwise follow the command's song.
            let command = snapshot.command
            let commandMoves = commandChanged && command.map { $0.userId != selfID } == true
            let startAt: String
            if commandMoves, let target = command?.targetSongId, remoteIds.contains(target) {
                startAt = target
            } else if let current = local.songId, remoteIds.contains(current) {
                startAt = current
            } else if let target = command?.targetSongId, remoteIds.contains(target) {
                startAt = target
            } else {
                startAt = remoteIds[0]
            }
            let keepsSong = startAt == local.songId
            let position = keepsSong && !commandMoves ? local.positionMs : startPosition(for: snapshot, songId: startAt, now: now)
            let play = commandMoves ? (command?.isPlaying ?? local.isPlaying) : local.isPlaying
            actions.append(.replaceQueue(ids: remoteIds, startAt: startAt, positionMs: position, play: play))
            expect(songId: startAt, isPlaying: play, now: now, seeks: !keepsSong || position != local.positionMs)
            lastAppliedQueue = remoteIds
            working.queueIds = remoteIds
            working.songId = startAt
            working.positionMs = position
            working.isPlaying = play
            if commandMoves, let command {
                adopt(command, now: now)
                return actions
            }
        }

        if commandChanged, let command = snapshot.command, command.userId != selfID, !command.targetSongId.isEmpty {
            adopt(command, now: now)
            actions += follow(command, snapshot: snapshot, local: working, now: now)
            return actions
        }

        // No news: the follower keeps its position within tolerance of the partner's clock.
        if actions.isEmpty, let fix = driftFix(local: local, now: now) { actions.append(fix) }
        return actions
    }

    private func startPosition(for snapshot: ListenTogetherSnapshot, songId: String, now: Date) -> Int {
        guard let command = snapshot.command, command.targetSongId == songId else { return 0 }
        let seenAt = remoteClock?.command == command ? remoteClock!.seenAt : now
        return position(of: command, seenAt: seenAt, now: now)
    }

    /// The partner's command becomes the follower's clock.
    private mutating func adopt(_ command: ListenTogetherCommand, now: Date) {
        if remoteClock?.command != command {
            let age = Self.age(of: command, seenAt: now, now: now, latency: tuning.observationLatency,
                               clockOffsetMs: clockOffsetMs, stampWindow: tuning.stampWindow)
            lastObservation = Observation(command: command, ageMs: Int((age.seconds * 1000).rounded()), stamped: age.stamped)
            remoteClock = (command, now)
        }
    }

    private mutating func applyFully(_ snapshot: ListenTogetherSnapshot, local: ListenTogetherLocalState, now: Date) -> [ListenTogetherAction] {
        let remoteIds = snapshot.playbackIds
        let command = snapshot.command
        let target = command.map(\.targetSongId).flatMap { $0.isEmpty ? nil : $0 }
        // This side's own last word, and it still plays that song: it is the
        // room's truth already (an old command must not rewind it).
        if let command, command.userId == selfID, target != nil, local.songId == target {
            lastAppliedQueue = remoteIds.isEmpty ? nil : remoteIds
            return []
        }
        // A command seen before keeps the time it was first seen.
        let seenAt = (remoteClock.map { $0.command == command } == true) ? remoteClock!.seenAt : now
        if let command, !command.targetSongId.isEmpty, command.userId != selfID {
            if remoteClock?.command == command { remoteClock = (command, seenAt) } else { adopt(command, now: now) }
        }
        let play = command?.isPlaying ?? false
        guard let songId = target ?? remoteIds.first else { return [] }
        let position = command?.targetSongId == songId ? self.position(of: command!, seenAt: seenAt, now: now) : 0
        lastAppliedQueue = remoteIds.isEmpty ? nil : remoteIds

        var actions: [ListenTogetherAction] = []
        if !remoteIds.isEmpty, remoteIds.contains(songId) {
            if remoteIds == local.queueIds, local.songId == songId {
                if abs(local.positionMs - position) > tuning.driftToleranceMs { actions.append(.seek(positionMs: position)) }
                if local.isPlaying != play { actions.append(.setPlaying(play)) }
            } else if remoteIds == local.queueIds {
                actions.append(.jump(songId: songId, positionMs: position, play: play))
            } else {
                actions.append(.replaceQueue(ids: remoteIds, startAt: songId, positionMs: position, play: play))
            }
        } else if local.queueIds.contains(songId) {
            if local.songId == songId {
                if abs(local.positionMs - position) > tuning.driftToleranceMs { actions.append(.seek(positionMs: position)) }
                if local.isPlaying != play { actions.append(.setPlaying(play)) }
            } else {
                actions.append(.jump(songId: songId, positionMs: position, play: play))
            }
        } else {
            actions.append(.loadSong(songId: songId, positionMs: position, play: play))
        }
        if !actions.isEmpty {
            expect(songId: songId, isPlaying: play, now: now, seeks: true)
            lastDriftFix = now
        }
        return actions
    }

    /// The partner did something: do the same here.
    private mutating func follow(_ command: ListenTogetherCommand, snapshot: ListenTogetherSnapshot,
                                 local: ListenTogetherLocalState, now: Date) -> [ListenTogetherAction] {
        let target = command.targetSongId
        let position = self.position(of: command, seenAt: now, now: now)
        let play = command.isPlaying
        var actions: [ListenTogetherAction] = []
        if local.songId != target {
            if local.queueIds.contains(target) {
                actions.append(.jump(songId: target, positionMs: position, play: play))
            } else if snapshot.playbackIds.contains(target) {
                actions.append(.replaceQueue(ids: snapshot.playbackIds, startAt: target, positionMs: position, play: play))
                lastAppliedQueue = snapshot.playbackIds
            } else {
                actions.append(.loadSong(songId: target, positionMs: position, play: play))
            }
            expect(songId: target, isPlaying: play, now: now, seeks: true)
        } else {
            let explicitSeek = command.kind == .progress || command.kind == .goTo
            let drift = abs(local.positionMs - position)
            if drift > tuning.driftToleranceMs || (explicitSeek && drift > tuning.seekToleranceMs) {
                actions.append(.seek(positionMs: position))
                lastDriftFix = now
                driftSamples = (0, 0, .distantPast)
            }
            if local.isPlaying != play { actions.append(.setPlaying(play)) }
            if !actions.isEmpty { expect(songId: target, isPlaying: play, now: now, seeks: actions.contains { if case .seek = $0 { true } else { false } }) }
        }
        return actions
    }

    private mutating func driftFix(local: ListenTogetherLocalState, now: Date) -> ListenTogetherAction? {
        guard let clock = remoteClock, clock.command.userId != selfID,
              local.songId == clock.command.targetSongId,
              local.isPlaying == clock.command.isPlaying,
              now.timeIntervalSince(clock.seenAt) <= tuning.extrapolationLimit,
              now.timeIntervalSince(lastDriftFix) >= tuning.driftCooldown,
              now >= seekEchoUntil,
              let expected = expectedRemotePositionMs(now: now) else {
            driftSamples = (0, 0, .distantPast)
            return nil
        }
        let drift = expected - local.positionMs
        let size = abs(drift)
        guard size > tuning.periodicDriftMs else {
            driftSamples = (0, 0, .distantPast)
            return nil
        }
        if size <= tuning.largeDriftMs {
            // Small drift: only when it holds on consecutive polls, same direction
            // (a single reading right after buffering or a seek is not trusted).
            let sign = drift > 0 ? 1 : -1
            let continues = driftSamples.sign == sign && now.timeIntervalSince(driftSamples.at) <= 3
            driftSamples = (continues ? driftSamples.count + 1 : 1, sign, now)
            guard driftSamples.count >= tuning.driftConfirmations else { return nil }
        }
        driftSamples = (0, 0, .distantPast)
        lastDriftFix = now
        seekEchoUntil = now.addingTimeInterval(tuning.seekEchoWindow)
        return .seek(positionMs: expected)
    }

    private mutating func expect(songId: String, isPlaying: Bool, now: Date, seeks: Bool) {
        expectation = Expectation(songId: songId, isPlaying: isPlaying, until: now.addingTimeInterval(tuning.echoWindow))
        if seeks { seekEchoUntil = now.addingTimeInterval(tuning.seekEchoWindow) }
        // What the room shows is what this side now plays: no need to say it again.
        lastReported = (songId, isPlaying)
    }

    // MARK: Player → room

    /// Whether a local change should be told to the room (false: an echo of
    /// what the room asked for, or nothing new).
    func shouldReport(_ event: ListenTogetherLocalEvent, now: Date) -> Bool {
        let echo = expectation.map { now < $0.until } == true ? expectation : nil
        switch event {
        case .play(let song), .pause(let song):
            let playing: Bool = if case .play = event { true } else { false }
            if let echo, echo.songId == song, echo.isPlaying == playing { return false }
            if let last = lastReported, last.songId == song, last.isPlaying == playing { return false }
            return true
        case .seek:
            return now >= seekEchoUntil
        case .songChanged(_, let to):
            if let echo, echo.songId == to { return false }
            if let last = lastReported, last.songId == to { return false }
            return true
        case .queueChanged(let ids):
            guard !ids.isEmpty else { return false }
            return ids != lastReportedQueue && ids != lastAppliedQueue
        }
    }

    /// The room accepted a command from this side.
    mutating func didReport(songId: String, isPlaying: Bool) {
        lastReported = (songId, isPlaying)
        // This side leads now; the partner's old clock no longer applies.
        remoteClock = nil
    }

    mutating func didReportQueue(_ ids: [String]) { lastReportedQueue = ids }

    /// The local queue as it stands after applying the room's (songs this
    /// side could not load are missing from it): not a change to report.
    mutating func didApplyQueue(_ ids: [String]) { lastAppliedQueue = ids }

    /// A report failed: say it again next time.
    mutating func forgetReported() { lastReported = nil }
}
