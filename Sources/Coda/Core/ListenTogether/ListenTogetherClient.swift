import Foundation

/// The NetEase plugin's `x.listenTogether@1` capability, typed. Every call
/// goes through the plugin, so it uses the same signed-in session, cookies and
/// request profile as the rest of NetEase in Coda.
@MainActor
struct ListenTogetherClient {
    static let capability = "x.listenTogether@1"

    let platform: ScriptPlatform

    /// The NetEase platform when its plugin speaks 一起听 and holds a session.
    static func netease() -> ListenTogetherClient? {
        guard let platform = MusicProvider.netease.platform as? ScriptPlatform,
              platform.has(capability, "createRoom"), platform.hasSession else { return nil }
        return ListenTogetherClient(platform: platform)
    }

    /// The plugin is new enough, whatever the session.
    static var isPluginCapable: Bool {
        (MusicProvider.netease.platform as? ScriptPlatform)?.has(capability, "createRoom") == true
    }

    func me() async throws -> String {
        let value = try await invoke("me", [])
        guard let id = value["userId"]?.string, ListenTogetherInvite.isNumericID(id) else {
            throw ListenTogetherError.message(String(localized: "没能读取网易云账号"))
        }
        return id
    }

    func status() async throws -> ListenTogetherRoom? {
        let value = try await invoke("status", [])
        guard value["inRoom"]?.bool == true else { return nil }
        return Self.room(value["room"])
    }

    func createRoom() async throws -> ListenTogetherRoom {
        let value = try await invoke("createRoom", [], timeout: 30)
        guard let room = Self.room(value) else { throw ListenTogetherError.message(String(localized: "网易云没有返回有效的一起听房间")) }
        return room
    }

    func joinRoom(_ invite: ListenTogetherInvite) async throws -> ListenTogetherRoom {
        let value = try await invoke("joinRoom", [.string(invite.roomId), .string(invite.inviterId)], timeout: 45)
        guard let room = Self.room(value) else { throw ListenTogetherError.message(String(localized: "已加入，但没能读取房间信息")) }
        return room
    }

    /// What a poll says about itself (plugin 1.2.1+; nil fields on older plugins).
    struct PollInfo: Sendable {
        /// Why the plugin thinks the reply is an old copy of the room (both variants tried), or nil.
        var stale: String?
        /// The server's Date header (epoch ms) and when the request left / came back (device epoch ms).
        var serverDateMs: Double?
        var sentMs: Double?
        var receivedMs: Double?
    }

    func playback(roomID: String) async throws -> ListenTogetherSnapshot {
        try await poll(roomID: roomID).snapshot
    }

    func poll(roomID: String) async throws -> (snapshot: ListenTogetherSnapshot, info: PollInfo) {
        let value = try await invoke("playback", [.string(roomID)])
        let info = PollInfo(stale: value["stale"]?.string, serverDateMs: value["clock"]?["date"]?.double,
                            sentMs: value["clock"]?["sent"]?.double, receivedMs: value["clock"]?["recv"]?.double)
        return (Self.snapshot(value), info)
    }

    private static func snapshot(_ value: JSONValue) -> ListenTogetherSnapshot {
        let ids: (JSONValue?) -> [String] = { ($0?.array ?? []).compactMap(\.string) }
        var versions: [String: Int] = [:]
        for row in value["versions"]?.array ?? [] {
            if let user = row["userId"]?.string, let version = row["version"]?.int { versions[user] = version }
        }
        var command: ListenTogetherCommand?
        if let raw = value["command"], let target = raw["targetSongId"]?.string, !target.isEmpty {
            let status = raw["playStatus"]?.string?.uppercased() ?? ""
            command = ListenTogetherCommand(
                type: raw["type"]?.string ?? "",
                targetSongId: target,
                formerSongId: raw["formerSongId"]?.string ?? "",
                progressMs: max(0, raw["progress"]?.int ?? 0),
                // MeloX reads a missing status as playing; the official app always sends one.
                isPlaying: status.isEmpty || status == "PLAY" || status == "PLAYING",
                userId: raw["userId"]?.string ?? "",
                clientSeq: raw["clientSeq"]?.int ?? 0,
                serverSeq: raw["serverSeq"]?.int ?? 0,
                serverTimeMs: timestamp(in: raw["extras"]?.object ?? [:]))
        }
        return ListenTogetherSnapshot(displayIds: ids(value["displayIds"]), randomIds: ids(value["randomIds"]),
                                      playMode: value["playMode"]?.string ?? "", versions: versions, command: command)
    }

    /// NetEase songs by id, as Coda tracks, in the order asked.
    func tracks(ids: [String]) async throws -> [Track] {
        guard !ids.isEmpty else { return [] }
        let value = try await invoke("songs", [.array(ids.map(JSONValue.string))])
        return try platform.tracks(value)
    }

    func reportCommand(roomID: String, kind: ListenTogetherCommand.Kind, songID: String, formerSongID: String?,
                       positionMs: Int, isPlaying: Bool, clientSeq: Int) async throws {
        let command: JSONValue = .object([
            "type": .string(kind.rawValue), "targetSongId": .string(songID),
            "formerSongId": .string(formerSongID ?? ""), "progress": .number(Double(max(0, positionMs))),
            "playing": .bool(isPlaying), "clientSeq": .number(Double(clientSeq)),
        ])
        _ = try await invoke("reportCommand", [.string(roomID), command])
    }

    func reportPlaylist(roomID: String, userID: String, version: Int, displayIDs: [String], randomIDs: [String]) async throws {
        let playlist: JSONValue = .object([
            "userId": .string(userID), "version": .number(Double(version)),
            "displayIds": .array(displayIDs.map(JSONValue.string)), "randomIds": .array(randomIDs.map(JSONValue.string)),
        ])
        _ = try await invoke("reportPlaylist", [.string(roomID), playlist], timeout: 40)
    }

    /// The reply's scalar fields, for an interval the server may name.
    func heartbeat(roomID: String, songID: String, isPlaying: Bool, positionMs: Int) async throws -> [String: JSONValue] {
        let value = try await invoke("heartbeat", [.string(roomID), .string(songID), .bool(isPlaying), .number(Double(max(0, positionMs)))])
        return value["extras"]?.object ?? [:]
    }

    func endRoom(roomID: String) async throws {
        _ = try await invoke("endRoom", [.string(roomID)])
    }

    // MARK: - Chat (实验)

    /// The plugin has the experimental chat calls (1.2.1-ethan+).
    var supportsChat: Bool { platform.has(Self.capability, "chatHistory") && platform.has(Self.capability, "chatSend") }

    func chatHistory(roomID: String, selfID: String) async throws -> (messages: [ListenTogetherChatMessage], via: String, chat: ListenTogetherChatState?) {
        let value = try await invoke("chatHistory", [.string(roomID)], timeout: 15)
        let messages: [ListenTogetherChatMessage] = (value["messages"]?.array ?? []).compactMap { row in
            guard let text = row["text"]?.string, !text.isEmpty else { return nil }
            let user = row["userId"]?.string ?? ""
            return ListenTogetherChatMessage(userId: user, nickname: row["nickname"]?.string ?? "", text: text,
                                             time: Int64(row["time"]?.double ?? 0), isMine: user == selfID)
        }
        return (messages, value["via"]?.string ?? "?", Self.chatState(value["chat"]))
    }

    /// Where it went (always the chat room id from 1.2.2-ethan), the ltType that worked and how many were tried.
    func chatSend(roomID: String, text: String) async throws -> (via: String, ltType: String, tried: Int) {
        let value = try await invoke("chatSend", [.string(roomID), .string(text)], timeout: 20)
        return (value["via"]?.string ?? "?", value["ltType"]?.string ?? "?", value["tried"]?.int ?? 1)
    }


    // MARK: - Calls

    /// One call into the plugin; its request trace (variant, HTTP status,
    /// NetEase code, ms — never cookies) goes to the run log.
    private func invoke(_ member: String, _ arguments: [JSONValue], timeout: TimeInterval = 25) async throws -> JSONValue {
        do {
            let value = try await platform.call(Self.capability, member, arguments: arguments, timeout: timeout)
            ListenTogetherTrace.record(member: member, trace: value["trace"]?.array, failure: nil)
            return value
        } catch let error as PluginError {
            ListenTogetherTrace.record(member: member, trace: error.details?["trace"]?.array, failure: "\(error.code) \(error.message)")
            throw error
        } catch {
            ListenTogetherTrace.record(member: member, trace: nil, failure: RunLog.describe(error))
            throw error
        }
    }

    // MARK: - Decoding

    static func room(_ value: JSONValue?) -> ListenTogetherRoom? {
        guard let value, let id = value["roomId"]?.string, ListenTogetherInvite.isRoomID(id) else { return nil }
        let users: [ListenTogetherUser] = (value["users"]?.array ?? []).compactMap { row in
            guard let uid = row["userId"]?.string, !uid.isEmpty else { return nil }
            return ListenTogetherUser(id: uid, nickname: row["nickname"]?.string ?? String(localized: "网易云用户"),
                                      avatarURL: row["avatarUrl"]?.string.flatMap(URL.init(string:)))
        }
        var extras: [String: String] = [:]
        for (key, item) in value["extras"]?.object ?? [:] {
            if let text = item.string ?? item.bool.map({ $0 ? "true" : "false" }) { extras[key] = text }
        }
        return ListenTogetherRoom(id: id, creatorId: value["creatorId"]?.string ?? "", users: users, extras: extras,
                                  chat: chatState(value["chat"]))
    }

    /// The plugin's `chat` summary (1.2.2-ethan+): has-id flag, ltType and the unlock numbers.
    static func chatState(_ value: JSONValue?) -> ListenTogetherChatState? {
        guard let value, value.object != nil else { return nil }
        func ms(_ key: String) -> Int? { value[key]?.double.map { Int($0.rounded()) } }
        return ListenTogetherChatState(hasChatRoomId: value["hasChatRoomId"]?.bool == true, ltType: value["ltType"]?.string,
                                       unlockTextChatNeededMs: ms("unlockTextChatNeededMs"), unlockChatNeededMs: ms("unlockChatNeededMs"))
    }

    /// An epoch-milliseconds field whose name says it is a time, when the reply carries one.
    static func timestamp(in extras: [String: JSONValue]) -> Int64? {
        for (key, value) in extras where key.lowercased().contains("time") {
            guard let number = value.double, number > 1.5e12, number < 2.5e12 else { continue }
            return Int64(number)
        }
        return nil
    }

    /// A heartbeat interval the server names (`…interval…` / `…heartbeat…`), in seconds.
    static func heartbeatInterval(in extras: [String: String]) -> TimeInterval? {
        for (key, value) in extras {
            let name = key.lowercased()
            guard name.contains("interval") || name.contains("heartbeat"), let number = Double(value), number > 0 else { continue }
            let seconds = number >= 1000 ? number / 1000 : number
            return min(max(seconds, 3), 30)
        }
        return nil
    }
}

enum ListenTogetherError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { text } else { nil } }
}

/// Run-log lines for every listen-together request. Healthy polls and
/// heartbeats are folded into one line per minute so the log stays readable;
/// every failure, fallback, retry or stale copy is written as it happens.
@MainActor
enum ListenTogetherTrace {
    private static var quiet: [String: (count: Int, since: Date, signature: String)] = [:]
    private static let foldedMembers: Set<String> = ["playback", "heartbeat", "chatHistory"]

    static func record(member: String, trace: [JSONValue]?, failure: String?) {
        let steps = (trace ?? []).map(describe)
        let line = steps.isEmpty ? "-" : steps.joined(separator: " → ")
        let clean = failure == nil && (trace ?? []).count == 1 && (trace?.first?["code"]?.int == 200)
        if clean, foldedMembers.contains(member) {
            let signature = line.replacingOccurrences(of: #"\d+ms"#, with: "", options: .regularExpression)
            var entry = quiet[member] ?? (0, Date(), "")
            if entry.signature != signature {
                RunLog.info(.playback, "一起听 请求 \(member)：\(line)")
                entry = (0, Date(), signature)
            }
            entry.count += 1
            if Date().timeIntervalSince(entry.since) >= 60 {
                RunLog.info(.playback, "一起听 请求 \(member)：过去 \(Int(Date().timeIntervalSince(entry.since)))s 正常 \(entry.count) 次（\(line)）")
                entry = (0, Date(), signature)
            }
            quiet[member] = entry
            return
        }
        quiet[member] = nil
        if let failure {
            RunLog.warning(.playback, "一起听 请求 \(member) 失败：\(failure)｜\(line)")
        } else {
            RunLog.info(.playback, "一起听 请求 \(member)：\(line)")
        }
    }

    private static func describe(_ step: JSONValue) -> String {
        if let stale = step["stale"]?.string {
            return "过期副本(\(stale))→改用\(step["retried"]?.string ?? "?")" + (step["fresher"]?.bool == true ? "✓" : "✗")
        }
        if let version = step["retryVersion"]?.int { return "版本重试 v\(version)" }
        if let keys = step["chatKeys"]?.array {
            let names = keys.compactMap(\.string)
            return "聊天字段[\(names.isEmpty ? "无" : names.joined(separator: ","))] chatRoomId=\(step["chatRoomId"]?.bool == true ? "有" : "无")"
        }
        if let seq = step["seq"], seq["clientSeq"] != nil {
            let stamps = (seq["stampKeys"]?.array ?? []).compactMap(\.string)
            return "新指令 \(seq["type"]?.string ?? "?") 来自\(seq["author"]?.string == "self" ? "自己" : "对方") clientSeq=\(seq["clientSeq"]?.int ?? 0) serverSeq=\(seq["serverSeq"]?.int ?? 0) 时间字段[\(stamps.isEmpty ? "无" : stamps.joined(separator: ","))]"
        }
        if step["call"]?.string == "chatStatus" {
            return "聊天前先读 status → chatRoomId=\(step["chatRoomId"]?.bool == true ? "有" : "无")"
        }
        if step["call"]?.string == "chatSend", let ltType = step["ltType"]?.string {
            let outcome = step["ok"]?.bool == true ? "成功" : "失败 code=\(step["code"]?.string ?? step["code"]?.int.map(String.init) ?? "?")"
            return "chatSend via=\(step["via"]?.string ?? "?") ltType=\(ltType) \(outcome)"
        }
        if let via = step["via"]?.string, let call = step["call"]?.string, call.hasPrefix("chat") {
            if let rows = step["rows"]?.int {
                let keys = (step["keys"]?.array ?? []).compactMap(\.string).joined(separator: ",")
                return "\(call) via=\(via) 条数=\(rows) 字段[\(keys)]"
            }
            return "\(call) via=\(via)"
        }
        let variant = step["v"]?.string ?? "?"
        let http = step["http"]?.int.map { $0 == 200 ? "" : " HTTP\($0)" } ?? ""
        var code = step["code"]?.string ?? step["code"]?.int.map(String.init) ?? step["err"]?.string ?? "?"
        if let body = step["bodyCode"]?.int { code += " 返回体code=\(body)" }
        if let said = step["bodyMessage"]?.string, !said.isEmpty { code += "「\(said)」" }
        let attempt = (step["n"]?.int ?? 0) > 0 ? " 重试\(step["n"]!.int!)" : ""
        let ms = step["ms"]?.int.map { " \($0)ms" } ?? ""
        return "\(variant)\(http) code=\(code)\(attempt)\(ms)"
    }
}
