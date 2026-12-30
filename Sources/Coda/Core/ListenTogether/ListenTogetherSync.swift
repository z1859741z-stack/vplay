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

// MARK: - Sync engine

/// The room ↔ player state machine. One per room session; all times come in
/// as arguments so it is deterministic under test.
struct ListenTogetherSyncEngine: Sendable {
    struct Tuning: Sendable {
        /// A follower more than this far from the room's position seeks.
        var driftToleranceMs = 1_000
        /// A periodic drift fix waits this long after the previous one.
        var driftCooldown: TimeInterval = 6
        /// Extrapolating an old command stops being trustworthy after this.
        var extrapolationLimit: TimeInterval = 10 * 60
        /// Local changes matching what the room just asked for are echoes for this long.
        var echoWindow: TimeInterval = 3
        /// Seeks right after applying a remote seek or song change are echoes for this long.
        var seekEchoWindow: TimeInterval = 2
        /// The average age of a command when a poll first sees it (half the poll interval plus the round trip).
        var observationLatency: TimeInterval = 0.6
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
        return Self.position(of: clock.command, seenAt: clock.seenAt, now: now, latency: tuning.observationLatency)
    }

    static func position(of command: ListenTogetherCommand, seenAt: Date, now: Date, latency: TimeInterval) -> Int {
        guard command.isPlaying else { return max(0, command.progressMs) }
        var age = now.timeIntervalSince(seenAt) + latency
        if let stamp = command.serverTimeMs {
            let stamped = now.timeIntervalSince1970 - Double(stamp) / 1000
            // Only a sane stamp replaces the estimate (clocks differ between devices).
            if stamped >= 0, stamped <= 15 { age = stamped }
        }
        return max(0, command.progressMs + Int((max(0, age) * 1000).rounded()))
    }

    /// Reads one poll of the room and returns what the player should do.
    mutating func ingest(_ snapshot: ListenTogetherSnapshot, local: ListenTogetherLocalState, now: Date) -> [ListenTogetherAction] {
        // Keep this side's counters ahead of anything the room already saw from it.
        if let version = snapshot.versions[selfID] { playlistVersion = max(playlistVersion, version) }
        if let command = snapshot.command, command.userId == selfID { clientSeq = max(clientSeq, command.clientSeq) }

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
                remoteClock = (command, now)
                return actions
            }
        }

        if commandChanged, let command = snapshot.command, command.userId != selfID, !command.targetSongId.isEmpty {
            remoteClock = (command, now)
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
        return Self.position(of: command, seenAt: seenAt, now: now, latency: tuning.observationLatency)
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
        if let command, !command.targetSongId.isEmpty, command.userId != selfID { remoteClock = (command, seenAt) }
        let play = command?.isPlaying ?? false
        guard let songId = target ?? remoteIds.first else { return [] }
        let position = command?.targetSongId == songId
            ? Self.position(of: command!, seenAt: seenAt, now: now, latency: tuning.observationLatency) : 0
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
        let position = Self.position(of: command, seenAt: now, now: now, latency: tuning.observationLatency)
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
            if drift > tuning.driftToleranceMs || (explicitSeek && drift > 300) {
                actions.append(.seek(positionMs: position))
                lastDriftFix = now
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
              let expected = expectedRemotePositionMs(now: now) else { return nil }
        // Generous for the periodic check: buffering on either side is normal.
        guard abs(local.positionMs - expected) > tuning.driftToleranceMs + 500 else { return nil }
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
