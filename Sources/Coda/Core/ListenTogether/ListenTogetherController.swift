import Combine
import Foundation
#if os(iOS)
import UIKit
#endif

/// 「一起听」: one NetEase 1v1 Listen Together room at a time, kept in sync
/// with the player both ways. Only while NetEase is the active, signed-in
/// platform; anything else ends the session.
///
/// Loop: poll the room's state about once a second (there is no push channel
/// for third-party clients), check the room every 5 s (friend joined / left,
/// room ended), heartbeat at the interval the server names (5 s otherwise).
/// Local changes (song, play/pause, seek, queue) are reported unless they are
/// echoes of what the room just asked for (ListenTogetherSyncEngine decides).
@MainActor
final class ListenTogetherController: ObservableObject {
    static let shared = ListenTogetherController()

    enum Phase: Equatable {
        case idle
        /// Creating or joining; the text says which.
        case starting(String)
        /// In a room this account was already in when Coda started; continues on the user's word.
        case resumable
        /// In a room, nobody else there yet.
        case waiting
        case connected
        case reconnecting
        /// The last session ended for this reason (shown until the next one).
        case ended(String)
    }

    enum SheetOrigin: Equatable { case nowPlaying, library }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var room: ListenTogetherRoom?
    @Published private(set) var me: ListenTogetherUser?
    @Published private(set) var friend: ListenTogetherUser?
    @Published private(set) var isCreator = false
    @Published private(set) var shareURL: URL?
    /// The friend's song when this side could not play it (VIP, no copyright…).
    @Published private(set) var unplayableNotice: String?
    @Published var sheetOrigin: SheetOrigin? {
        didSet { if sheetOrigin != nil, oldValue == nil { chatPollSoon() } }
    }

    // 实验: room chat (the multi room's HTTP chat API, tried on the 1v1 room).
    @Published private(set) var chatMessages: [ListenTogetherChatMessage] = []
    /// A line under the chat: the server's refusal, or why it is paused.
    @Published private(set) var chatNotice: String?
    @Published private(set) var chatSending = false
    /// Send lock from the room's unlock fields (inferred: listening time still
    /// needed before text chat unlocks), counted down locally between status reads.
    @Published private(set) var chatLock: ListenTogetherChatLock?
    var chatSupported: Bool { ListenTogetherClient.netease()?.supportsChat == true }

    var isInRoom: Bool { room != nil && phase != .resumable }
    var isBusy: Bool { if case .starting = phase { true } else { false } }

    private var engine: ListenTogetherSyncEngine?
    private var selfID: String?
    private var loop: Task<Void, Never>?
    private var reportChain: Task<Void, Never>?
    private var observers: Set<AnyCancellable> = []
    private var accountObservers: Set<AnyCancellable> = []
    /// > 0 while the controller itself drives the player.
    private var applyingRemote = 0
    private var failures = 0
    private var firstFailureAt: Date?
    private var heartbeatInterval: TimeInterval = 5
    private var lastHeartbeat: Date = .distantPast
    private var lastStatusCheck: Date = .distantPast
    private var pollDue: Date = .distantPast
    private var lastSnapshotRandomMode = false
    private var lastSongID: String?
    private var warnedNonNetease = false
    /// After a trial-only or unplayable song: stay quiet until the room moves.
    private var holdingForRoom = false
    private var pendingSeek: Task<Void, Never>?
    private var restoreChecked = false
    private var clock = ListenTogetherClock()
    /// Polls left at the short interval after a stale or failed one.
    private var quickRetries = 0
    private var loggedObservation: ListenTogetherSyncEngine.Observation?
    private var lastClockLog: Date = .distantPast
    private var chatLoop: Task<Void, Never>?
    private var chatDue: Date = .distantPast
    private var chatBackoff: TimeInterval = 0
    private var chatBlockedUntil: Date = .distantPast
    private var lastChatSend: Date = .distantPast
    private var chatLoggedHealthy: Date = .distantPast
    private var chatLastVia: String?
    private var chatUnlockLogged: (text: Int?, chat: Int?, at: Date)?

    private static let pollInterval: TimeInterval = 1
    /// After a stale copy or a failed poll: ask again this soon (a few times).
    private static let quickPollInterval: TimeInterval = 0.3
    private static let quickRetryLimit = 4
    private static let backgroundPollInterval: TimeInterval = 2
    private static let chatInterval: TimeInterval = 3
    private static let chatSendSpacing: TimeInterval = 2
    private static let statusInterval: TimeInterval = 5
    private static let giveUpAfter: TimeInterval = 10 * 60

    private init() {
        observeAccount()
        #if os(iOS)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.didBecomeActive() }
            .store(in: &accountObservers)
        #endif
    }

    // MARK: - Availability

    /// 「一起听」 shows only while NetEase is the active platform, signed in,
    /// with a plugin that has the capability.
    static func isAvailable(account: AccountStore) -> Bool {
        account.provider == .netease && account.isLoggedIn && ListenTogetherClient.isPluginCapable
    }

    /// Opens the sheet. Deferred a tick so a tap from a closing menu still
    /// presents, and a stale origin left by a presentation that never showed
    /// is cleared first (setting the same value again would change nothing).
    func present(from origin: SheetOrigin) {
        if sheetOrigin != nil { sheetOrigin = nil }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            self?.sheetOrigin = origin
        }
    }

    /// Whether the now-playing status pill is on screen.
    func showsStatusPill(account: AccountStore) -> Bool {
        guard Self.isAvailable(account: account), room != nil else { return false }
        switch phase {
        case .waiting, .connected, .reconnecting, .resumable: return true
        default: return false
        }
    }

    /// The room this app was in, kept across launches so only a session it
    /// really had can be offered as 「继续一起听」.
    private static let persistedRoomKey = "listenTogether.activeRoomID"
    private static var persistedRoomID: String? {
        get { UserDefaults.standard.string(forKey: persistedRoomKey) }
        set { UserDefaults.standard.set(newValue, forKey: persistedRoomKey) }
    }

    // MARK: - Starting

    func createRoom() async {
        guard !isBusy, room == nil || phase == .resumable else { return }
        guard let client = ListenTogetherClient.netease() else { return fail(String(localized: "请先登录网易云音乐")) }
        if phase == .resumable { await leaveQuietly() }
        phase = .starting(String(localized: "正在创建房间…"))
        log("创建房间")
        do {
            let uid = try await client.me()
            if let existing = try? await client.status() {
                // NetEase keeps one room per account: leave the old one first.
                log("已在房间 \(existing.id)，先结束")
                try? await client.endRoom(roomID: existing.id)
            }
            let created = try await client.createRoom()
            log("房间已创建 \(created.id) extras=\(created.extras)")
            begin(created, selfID: uid, creator: true)
            Haptics.success()
        } catch {
            log("创建失败：\(RunLog.describe(error))", level: .error)
            fail(Self.message(for: error, fallback: String(localized: "创建房间失败")))
        }
    }

    /// Joins from pasted text: a full invite link, or a short link to one.
    func join(text: String) async {
        guard !isBusy else { return }
        guard let client = ListenTogetherClient.netease() else { return fail(String(localized: "请先登录网易云音乐")) }
        phase = .starting(String(localized: "正在加入房间…"))
        var invite = ListenTogetherInvite.parse(text)
        if invite == nil {
            for link in ListenTogetherInvite.shortLinks(in: text) {
                if let found = await Self.resolve(link) { invite = found; break }
            }
        }
        guard let invite else {
            phase = room == nil ? .idle : phase
            return fail(String(localized: "没有识别到一起听邀请链接，请复制好友分享的完整链接"))
        }
        log("加入房间 \(invite.roomId) 邀请人 \(invite.inviterId)")
        do {
            let uid = try await client.me()
            if invite.inviterId == uid {
                phase = .idle
                return fail(String(localized: "这是你自己创建的房间链接，请发给好友加入"))
            }
            if let current = room, current.id != invite.roomId { await leaveQuietly() }
            let joined = try await client.joinRoom(invite)
            log("已加入 \(joined.id) 成员 \(joined.users.count) extras=\(joined.extras)")
            begin(joined, selfID: uid, creator: joined.creatorId == uid)
            Haptics.success()
        } catch {
            log("加入失败：\(RunLog.describe(error))", level: .error)
            fail(Self.message(for: error, fallback: String(localized: "加入房间失败")))
        }
    }

    /// At launch: an account that is still in a room (the app was closed
    /// mid-session) can continue it. Nothing plays until the user says so.
    func checkForRoomToResume() async {
        guard !restoreChecked, room == nil, Self.isAvailable(account: .shared),
              let client = ListenTogetherClient.netease() else { return }
        restoreChecked = true
        guard let existing = try? await client.status(), let uid = try? await client.me() else { return }
        guard room == nil else { return }
        // Only a room this app itself was in when it closed can be continued;
        // a room the server still lists (opened in the official app, or left
        // over) is not ours to offer.
        guard let ownRoomID = Self.persistedRoomID, ownRoomID == existing.id else {
            log("启动时服务器仍有房间 \(existing.id)，但不是本机上次的会话，忽略")
            Self.persistedRoomID = nil
            return
        }
        log("启动时发现仍在房间 \(existing.id)")
        room = existing
        selfID = uid
        isCreator = existing.creatorId == uid
        updateMembers(existing, announce: false)
        shareURL = isCreator ? ListenTogetherInvite.shareURL(roomId: existing.id, inviterId: uid, songId: lastLocalSongID()) : nil
        phase = .resumable
    }

    func resume() {
        guard phase == .resumable, let room, let selfID else { return }
        log("继续房间 \(room.id)")
        begin(room, selfID: selfID, creator: isCreator)
    }

    // MARK: - Ending

    /// The user ends (host) or leaves (guest).
    func end() async {
        guard let room else { return }
        let client = ListenTogetherClient.netease()
        log("结束房间 \(room.id)（\(isCreator ? "房主" : "成员")）")
        stop(reason: nil)
        do { try await client?.endRoom(roomID: room.id) } catch {
            log("结束请求失败：\(RunLog.describe(error))", level: .warning)
        }
        ToastCenter.shared.show(String(localized: "已结束一起听"))
    }

    private func leaveQuietly() async {
        guard let room else { return }
        let client = ListenTogetherClient.netease()
        stop(reason: nil)
        try? await client?.endRoom(roomID: room.id)
    }

    /// Ends the session here. `reason` is shown to the user (nil: they ended it).
    private func stop(reason: String?) {
        loop?.cancel(); loop = nil
        reportChain?.cancel(); reportChain = nil
        pendingSeek?.cancel(); pendingSeek = nil
        chatLoop?.cancel(); chatLoop = nil
        chatSending = false
        chatLock = nil
        observers.removeAll()
        if PlayerService.shared.listenTogetherHooks === self { PlayerService.shared.listenTogetherHooks = nil }
        engine = nil
        room = nil
        Self.persistedRoomID = nil
        friend = nil
        shareURL = nil
        unplayableNotice = nil
        holdingForRoom = false
        failures = 0
        firstFailureAt = nil
        if let reason {
            phase = .ended(reason)
            log("会话结束：\(reason)")
            ToastCenter.shared.show(reason)
        } else {
            phase = .idle
        }
    }

    // MARK: - Session

    private func begin(_ joined: ListenTogetherRoom, selfID: String, creator: Bool) {
        loop?.cancel()
        observers.removeAll()
        room = joined
        Self.persistedRoomID = joined.id
        self.selfID = selfID
        isCreator = creator
        engine = ListenTogetherSyncEngine(selfID: selfID, isCreator: creator)
        failures = 0
        firstFailureAt = nil
        holdingForRoom = false
        unplayableNotice = nil
        warnedNonNetease = false
        lastHeartbeat = .distantPast
        lastStatusCheck = Date()
        pollDue = .distantPast
        heartbeatInterval = ListenTogetherClient.heartbeatInterval(in: joined.extras) ?? 5
        let expiry = joined.extras.filter { $0.key.lowercased().contains("expire") }
        log("心跳间隔 \(Int(heartbeatInterval))s" + (expiry.isEmpty ? "" : "，过期字段 \(expiry)"))
        updateMembers(joined, announce: false)
        shareURL = creator ? ListenTogetherInvite.shareURL(roomId: joined.id, inviterId: selfID, songId: lastLocalSongID()) : nil
        phase = friend == nil ? .waiting : .connected
        lastSongID = lastLocalSongID()
        PlayerService.shared.listenTogetherHooks = self
        observePlayer()
        clock = ListenTogetherClock()
        quickRetries = 0
        loggedObservation = nil
        chatMessages = []
        chatNotice = nil
        chatBackoff = 0
        chatBlockedUntil = .distantPast
        chatLastVia = nil
        chatLock = nil
        chatUnlockLogged = nil
        noteChat(joined.chat)
        let roomID = joined.id
        loop = Task { [weak self] in await self?.run(roomID: roomID) }
        chatLoop?.cancel()
        chatLoop = Task { [weak self] in await self?.runChat(roomID: roomID) }
    }

    private func run(roomID: String) async {
        while !Task.isCancelled, room?.id == roomID, phase != .resumable {
            guard let client = ListenTogetherClient.netease() else {
                stop(reason: String(localized: "网易云已退出登录，一起听已结束"))
                return
            }
            let now = Date()
            if now.timeIntervalSince(lastStatusCheck) >= Self.statusInterval {
                lastStatusCheck = now
                await refreshStatus(client: client, roomID: roomID)
                guard !Task.isCancelled, room?.id == roomID else { return }
            }
            do {
                let (snapshot, info) = try await client.poll(roomID: roomID)
                guard !Task.isCancelled, room?.id == roomID else { return }
                recovered()
                noteClock(info)
                let skipped = await apply(snapshot, stale: info.stale, client: client)
                if !skipped { lastSnapshotRandomMode = snapshot.randomMode }
                // A stale copy: ask again soon instead of waiting a full interval.
                if skipped || info.stale != nil {
                    if quickRetries == 0 { log("房间副本过期（\(info.stale ?? "旧指令")），稍后快速重读", level: .warning) }
                    quickRetries = min(quickRetries + 1, Self.quickRetryLimit + 1)
                } else {
                    quickRetries = 0
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, room?.id == roomID else { return }
                if handle(error) { return }
            }
            if Date().timeIntervalSince(lastHeartbeat) >= heartbeatInterval {
                await heartbeat(client: client, roomID: roomID)
            }
            await sleepUntilNextPoll()
        }
    }

    private func sleepUntilNextPoll() async {
        var interval = Self.pollInterval
        #if os(iOS)
        if UIApplication.shared.applicationState != .active { interval = Self.backgroundPollInterval }
        #endif
        if quickRetries > 0, quickRetries <= Self.quickRetryLimit { interval = Self.quickPollInterval }
        // The first failure is retried quickly; repeated ones back off.
        if failures == 1 { interval = 0.5 }
        if failures > 1 { interval = min(pow(2, Double(failures - 1)), 15) }
        engine?.tuning.observationLatency = interval / 2 + clock.rttMs / 2000
        pollDue = Date().addingTimeInterval(interval)
        // Short slices, so a local change or returning to the app polls at once.
        while !Task.isCancelled, Date() < pollDue {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func pollSoon() { pollDue = .distantPast }

    private func refreshStatus(client: ListenTogetherClient, roomID: String) async {
        do {
            guard let current = try await client.status() else {
                return stop(reason: String(localized: "一起听已结束（房间被关闭或已过期）"))
            }
            guard current.id == roomID else {
                return stop(reason: String(localized: "你已在网易云的另一个一起听房间里，这边的会话已结束"))
            }
            if let interval = ListenTogetherClient.heartbeatInterval(in: current.extras), interval != heartbeatInterval {
                heartbeatInterval = interval
                log("心跳间隔改为 \(Int(interval))s")
            }
            room = current
            noteChat(current.chat)
            updateMembers(current, announce: true)
            if phase != .reconnecting { phase = friend == nil ? .waiting : .connected }
        } catch {
            if Self.kind(of: error) == .authRequired {
                stop(reason: String(localized: "网易云登录已失效，一起听已结束"))
            } else {
                log("房间状态读取失败：\(RunLog.describe(error))", level: .warning)
            }
        }
    }

    private func updateMembers(_ current: ListenTogetherRoom, announce: Bool) {
        guard let selfID else { return }
        if let mine = current.users.first(where: { $0.id == selfID }) {
            me = mine
        } else if let profile = AccountStore.shared.profile {
            me = ListenTogetherUser(id: selfID, nickname: profile.nickname, avatarURL: profile.avatarUrl.flatMap(URL.init(string:)))
        }
        let next = current.friend(of: selfID)
        if announce, next?.id != friend?.id {
            if let next {
                log("好友加入 \(next.id)")
                ToastCenter.shared.show(String(localized: "\(next.nickname) 加入了一起听"))
                Haptics.success()
                // The friend sees the room's state; make sure it is ours if we lead.
                if isCreator { republishLocalState() }
            } else if let old = friend {
                log("好友离开 \(old.id)")
                ToastCenter.shared.show(String(localized: "\(old.nickname) 离开了一起听，房间仍保留，可再次邀请"))
            }
        }
        friend = next
    }

    // MARK: - Room → player

    /// Applies one poll; true when the engine skipped it as a stale copy.
    @discardableResult
    private func apply(_ snapshot: ListenTogetherSnapshot, stale: String?, client: ListenTogetherClient) async -> Bool {
        guard var engine else { return false }
        if let offset = clock.offsetMs { engine.clockOffsetMs = offset }
        let actions = engine.ingest(snapshot, local: localState(), now: Date(), staleHint: stale != nil)
        let skipped = engine.staleStreak > 0
        self.engine = engine
        logObservation(engine.lastObservation)
        guard !actions.isEmpty else { return skipped }
        if holdingForRoom, actions.contains(where: Self.movesSong) {
            holdingForRoom = false
            unplayableNotice = nil
        }
        for action in actions {
            guard !Task.isCancelled else { return skipped }
            await perform(action, client: client)
        }
        return skipped
    }

    /// The server clock offset from this poll's Date header; logged when it settles or moves.
    private func noteClock(_ info: ListenTogetherClient.PollInfo) {
        guard let date = info.serverDateMs, let sent = info.sentMs, let received = info.receivedMs else { return }
        let before = clock.offsetMs
        clock.add(serverDateMs: date, sentMs: sent, receivedMs: received)
        guard let offset = clock.offsetMs, let spread = clock.uncertaintyMs else { return }
        let moved = before.map { abs($0 - offset) > 250 } ?? true
        if moved || Date().timeIntervalSince(lastClockLog) > 300 {
            lastClockLog = Date()
            log("服务器时差 \(Int(offset.rounded()))ms ±\(Int(spread.rounded()))ms（\(clock.samples) 次采样，RTT \(Int(clock.rttMs))ms）")
        }
    }

    /// One line per newly adopted partner command: how old it was when first seen.
    private func logObservation(_ observation: ListenTogetherSyncEngine.Observation?) {
        guard let observation, observation != loggedObservation else { return }
        loggedObservation = observation
        let c = observation.command
        let offset = clock.offsetMs.map { "\(Int($0.rounded()))ms" } ?? "未知"
        log("对方指令 \(c.type) \(c.targetSongId) @\(c.progressMs / 1000)s seq=\(c.clientSeq)/\(c.serverSeq)，"
            + "首次看到时已过 \(String(format: "%.1f", Double(observation.ageMs) / 1000))s"
            + "（\(observation.stamped ? "按服务器时间戳" : "无时间戳，按轮询估计")，时差 \(offset)，RTT \(Int(clock.rttMs))ms）")
    }

    private static func movesSong(_ action: ListenTogetherAction) -> Bool {
        switch action {
        case .replaceQueue, .jump, .loadSong: true
        default: false
        }
    }

    private func perform(_ action: ListenTogetherAction, client: ListenTogetherClient) async {
        let player = PlayerService.shared
        switch action {
        case .publishLocalState:
            log("首次同步：发布本地播放列表与当前歌曲")
            republishLocalState()

        case .replaceQueue(let ids, let startAt, let positionMs, let play):
            log("应用对方播放列表 \(ids.count) 首，当前 \(startAt) @\(String(format: "%.1f", Double(positionMs) / 1000))s \(play ? "播放" : "暂停")")
            let tracks = await resolveTracks(ids, client: client)
            guard let start = tracks.first(where: { Self.neteaseID(of: $0) == startAt }) else {
                return songUnavailableLocally(id: startAt)
            }
            driving { player.applyListenTogetherQueue(tracks, startAt: start, position: Double(positionMs) / 1000, playing: play) }
            engine?.didApplyQueue(Self.effectiveOrder())

        case .jump(let songID, let positionMs, let play):
            log("切到 \(songID) @\(String(format: "%.1f", Double(positionMs) / 1000))s")
            guard let track = localTrack(songID) else {
                return await perform(.loadSong(songId: songID, positionMs: positionMs, play: play), client: client)
            }
            driving { player.jumpListenTogether(to: track, position: Double(positionMs) / 1000, playing: play) }
            engine?.didApplyQueue(Self.effectiveOrder())

        case .loadSong(let songID, let positionMs, let play):
            log("加载对方的歌曲 \(songID)")
            guard let track = await resolveTracks([songID], client: client).first else { return songUnavailableLocally(id: songID) }
            driving { player.insertListenTogether(track, position: Double(positionMs) / 1000, playing: play) }
            engine?.didApplyQueue(Self.effectiveOrder())

        case .seek(let positionMs):
            let localMs = Int(player.livePlaybackTime * 1000)
            log("对齐进度 → \(String(format: "%.1f", Double(positionMs) / 1000))s（本地 \(String(format: "%.1f", Double(localMs) / 1000))s，差 \(positionMs - localMs)ms）")
            driving { player.seek(to: Double(positionMs) / 1000) }

        case .setPlaying(let playing):
            log(playing ? "对方继续播放" : "对方暂停")
            driving { player.setListenTogetherPlaying(playing) }
        }
        lastSongID = lastLocalSongID()
    }

    private func driving(_ body: () -> Void) {
        applyingRemote += 1
        Haptics.withoutFeedback(body)
        applyingRemote -= 1
    }

    /// Tracks for ids, local copies first, then the rest from NetEase.
    private func resolveTracks(_ ids: [String], client: ListenTogetherClient) async -> [Track] {
        var known: [String: Track] = [:]
        for track in Self.localTracks() { if let id = Self.neteaseID(of: track) { known[id] = track } }
        let missing = ids.filter { known[$0] == nil }
        if !missing.isEmpty {
            do {
                for track in try await client.tracks(ids: missing) {
                    if let id = Self.neteaseID(of: track) { known[id] = track }
                }
            } catch {
                log("读取歌曲信息失败：\(RunLog.describe(error))", level: .warning)
            }
        }
        let resolved = ids.compactMap { known[$0] }
        if resolved.count < ids.count { log("有 \(ids.count - resolved.count) 首歌在这里读不到，已跳过", level: .warning) }
        return resolved
    }

    private func songUnavailableLocally(id: String) {
        log("对方的歌曲 \(id) 在这里读不到", level: .warning)
        let text = String(localized: "对方正在听的歌在你这里无法获取（可能下架或地区限制），等对方切到下一首后会自动跟上")
        unplayableNotice = text
        holdingForRoom = true
        ToastCenter.shared.show(text)
    }

    // MARK: - Player → room

    private func observePlayer() {
        let player = PlayerService.shared
        player.$currentTrack
            .map { $0?.id }
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.localSongChanged() }
            .store(in: &observers)
        player.$isPlaying
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] playing in self?.localPlayingChanged(playing) }
            .store(in: &observers)
        Publishers.CombineLatest3(player.$queue, player.$shuffledQueue, player.$playNextList)
            .map { _ in () }
            .dropFirst()
            .debounce(for: .milliseconds(800), scheduler: RunLoop.main)
            .sink { [weak self] in self?.localQueueChanged() }
            .store(in: &observers)
        player.$isTrial
            .removeDuplicates()
            .filter { $0 }
            .sink { [weak self] _ in self?.localTrialStarted() }
            .store(in: &observers)
    }

    private var canReport: Bool { room != nil && engine != nil && applyingRemote == 0 && phase != .resumable }

    private func localSongChanged() {
        guard canReport else { lastSongID = lastLocalSongID(); return }
        let former = lastSongID
        guard let song = currentSongID() else { return }
        lastSongID = song
        unplayableNotice = nil
        holdingForRoom = false
        let event = ListenTogetherLocalEvent.songChanged(from: former, to: song)
        guard engine?.shouldReport(event, now: Date()) == true else { return }
        report(.goTo, songID: song, former: former)
        if isCreator { shareURL = ListenTogetherInvite.shareURL(roomId: room!.id, inviterId: selfID ?? "", songId: song) }
    }

    private func localPlayingChanged(_ playing: Bool) {
        guard canReport, !holdingForRoom, let song = currentSongID() else { return }
        // A song still resolving reads as playing; only a settled state counts.
        guard PlayerService.shared.isPlaying == playing else { return }
        let event: ListenTogetherLocalEvent = playing ? .play(songId: song) : .pause(songId: song)
        guard engine?.shouldReport(event, now: Date()) == true else { return }
        report(playing ? .play : .pause, songID: song, former: song)
    }

    private func localQueueChanged() {
        guard canReport else { return }
        let ids = Self.effectiveOrder()
        guard engine?.shouldReport(.queueChanged(ids: ids), now: Date()) == true else { return }
        reportQueue()
    }

    private func localTrialStarted() {
        guard room != nil, let track = PlayerService.shared.currentTrack else { return }
        let text = String(localized: "「\(track.name)」在你这里只能试听（需要会员），对方可以完整收听；试听结束后会停在这里，等对方切歌")
        log("试听片段 \(Self.neteaseID(of: track) ?? "?")", level: .warning)
        unplayableNotice = text
        ToastCenter.shared.show(text)
    }

    private func report(_ kind: ListenTogetherCommand.Kind, songID: String, former: String?) {
        guard let roomID = room?.id, var engine else { return }
        let player = PlayerService.shared
        let seq = engine.nextClientSeq()
        let playing = player.isPlaying
        engine.didReport(songId: songID, isPlaying: playing)
        self.engine = engine
        let position = Int(max(0, player.livePlaybackTime) * 1000)
        log("上报 \(kind.rawValue) \(songID) @\(position / 1000)s seq=\(seq)")
        enqueue { [weak self] client in
            do {
                try await client.reportCommand(roomID: roomID, kind: kind, songID: songID, formerSongID: former,
                                               positionMs: position, isPlaying: playing, clientSeq: seq)
            } catch {
                guard let self, self.room?.id == roomID else { return }
                self.log("上报失败：\(RunLog.describe(error))", level: .warning)
                self.engine?.forgetReported()
                _ = self.handle(error)
            }
        }
    }

    private func reportQueue() {
        guard let roomID = room?.id, let selfID, var engine else { return }
        let player = PlayerService.shared
        let display = Self.effectiveOrder(shuffled: false)
        let random = player.shuffleEnabled ? Self.effectiveOrder(shuffled: true) : display
        guard !display.isEmpty else { return }
        let version = engine.nextPlaylistVersion()
        engine.didReportQueue(lastSnapshotRandomMode ? random : display)
        self.engine = engine
        log("上报播放列表 \(display.count) 首 version=\(version)")
        enqueue { [weak self] client in
            do {
                try await client.reportPlaylist(roomID: roomID, userID: selfID, version: version, displayIDs: display, randomIDs: random)
            } catch {
                guard let self, self.room?.id == roomID else { return }
                self.log("播放列表上报失败：\(RunLog.describe(error))", level: .warning)
                _ = self.handle(error)
            }
        }
    }

    /// The room takes this side's queue and song (first sync as host, or a friend just joined).
    private func republishLocalState() {
        guard let song = currentSongID() else {
            warnNonNeteaseIfNeeded()
            return
        }
        reportQueue()
        report(.goTo, songID: song, former: song)
    }

    /// Reports go out one at a time, in order.
    private func enqueue(_ work: @escaping @MainActor (ListenTogetherClient) async -> Void) {
        let previous = reportChain
        reportChain = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, self?.room != nil, let client = ListenTogetherClient.netease() else { return }
            await work(client)
            self?.pollSoon()
        }
    }

    private func heartbeat(client: ListenTogetherClient, roomID: String) async {
        lastHeartbeat = Date()
        let player = PlayerService.shared
        guard let song = currentSongID() ?? engine?.remoteClock?.command.targetSongId else { return }
        do {
            let extras = try await client.heartbeat(roomID: roomID, songID: song, isPlaying: player.isPlaying,
                                                    positionMs: Int(max(0, player.livePlaybackTime) * 1000))
            let named = extras.compactMapValues { $0.string ?? $0.bool.map { $0 ? "true" : "false" } }
            if let interval = ListenTogetherClient.heartbeatInterval(in: named), interval != heartbeatInterval {
                heartbeatInterval = interval
                log("服务器心跳间隔 \(Int(interval))s")
            }
        } catch {
            log("心跳失败：\(RunLog.describe(error))", level: .warning)
            _ = handle(error)
        }
    }

    // MARK: - Chat (实验)

    private static let chatHistoryPath = "/api/listen/together/multi/match/msg/history"
    private static let chatSendPath = "/api/middle/im/chatroom/send"

    private func chatPollSoon() { chatDue = .distantPast }

    /// Reads the room's chat about every 3 s while the sheet is open. A refusal
    /// pauses it (30 s, doubling to 5 min; 5 min straight away on 405 / 407 / -462)
    /// and is shown under the chat.
    private func runChat(roomID: String) async {
        while !Task.isCancelled, room?.id == roomID {
            let now = Date()
            if sheetOrigin != nil, phase != .resumable, now >= chatDue, now >= chatBlockedUntil,
               let client = ListenTogetherClient.netease(), client.supportsChat, let selfID {
                chatDue = now.addingTimeInterval(Self.chatInterval)
                do {
                    let (messages, via, chat) = try await client.chatHistory(roomID: roomID, selfID: selfID)
                    guard !Task.isCancelled, room?.id == roomID else { return }
                    if let chat { noteChat(chat) }
                    let before = chatMessages.count
                    chatMessages = ListenTogetherChatMessage.merge(chatMessages, with: messages)
                    chatBackoff = 0
                    if chatNotice != nil, chatSending == false { chatNotice = nil }
                    let changed = chatMessages.count != before || via != chatLastVia
                    if changed || Date().timeIntervalSince(chatLoggedHealthy) >= 60 {
                        chatLoggedHealthy = Date()
                        log("聊天 history \(Self.chatHistoryPath) code=200 via=\(via) 收到 \(messages.count) 条（显示 \(chatMessages.count)）")
                    }
                    chatLastVia = via
                } catch {
                    guard !Task.isCancelled, room?.id == roomID else { return }
                    chatFailed(error, call: "history", path: Self.chatHistoryPath)
                }
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// Sends one message (at most one every 2 s; nothing while paused by a refusal).
    func sendChat(_ text: String) async {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, let roomID = room?.id, let selfID, !chatSending else { return }
        guard let client = ListenTogetherClient.netease(), client.supportsChat else {
            chatNotice = String(localized: "网易云插件版本过旧，请安装 1.2.1-ethan 以上")
            return
        }
        let now = Date()
        if let chatLock, chatLock.isLocked(at: now) {
            chatNotice = String(localized: "聊天将在 \(chatLock.minutesLeft(at: now)) 分钟后解锁，暂不能发送")
            return
        }
        if now < chatBlockedUntil {
            chatNotice = String(localized: "聊天暂停中（服务器拒绝过），\(Int(chatBlockedUntil.timeIntervalSince(now)) + 1) 秒后可再试")
            return
        }
        guard now.timeIntervalSince(lastChatSend) >= Self.chatSendSpacing else {
            chatNotice = String(localized: "发送太快了，请稍等两秒")
            return
        }
        lastChatSend = now
        chatSending = true
        defer { chatSending = false }
        let pending = ListenTogetherChatMessage(userId: selfID, nickname: me?.nickname ?? "", text: message,
                                                time: 0, isMine: true, isPending: true)
        chatMessages.append(pending)
        do {
            let sent = try await client.chatSend(roomID: roomID, text: message)
            guard room?.id == roomID else { return }
            log("聊天 send \(Self.chatSendPath) code=200 via=\(sent.via) ltType=\(sent.ltType)（试了 \(sent.tried) 种）")
            chatNotice = nil
            chatPollSoon()
        } catch {
            guard room?.id == roomID else { return }
            chatMessages.removeAll { $0.isPending && $0.text == message }
            chatFailed(error, call: "send", path: Self.chatSendPath)
        }
    }

    /// Takes the room's chat fields from a status (or history) reply: updates the
    /// send lock and logs the unlock numbers when they first appear, when the lock
    /// opens or closes, and otherwise once a minute (to see them count down).
    private func noteChat(_ chat: ListenTogetherChatState?) {
        guard let chat else { return }
        let now = Date()
        let wasLocked = chatLock?.isLocked(at: now) ?? false
        chatLock = ListenTogetherChatLock.from(chat, at: now)
        let isLocked = chatLock != nil
        let text = chat.unlockTextChatNeededMs, general = chat.unlockChatNeededMs
        let previous = chatUnlockLogged
        let changedLock = previous == nil || wasLocked != isLocked
        // Once a minute even when unchanged: a value that stays the same is as telling as one that falls.
        guard changedLock || now.timeIntervalSince(previous!.at) >= 60 else { return }
        func show(_ value: Int?) -> String { value.map(String.init) ?? "无" }
        var line = "聊天解锁字段 unlockTextChatNeededMs=\(show(text)) unlockChatNeededMs=\(show(general)) chatRoomId=\(chat.hasChatRoomId ? "有" : "无")"
        if let ltType = chat.ltType { line += " ltType=\(ltType)" }
        if let previous, let before = previous.text ?? previous.chat, let after = text ?? general {
            let elapsed = Int(now.timeIntervalSince(previous.at) * 1000)
            line += "（距上次 \(elapsed / 1000)s，变化 \(after - before) ms）"
        }
        line += isLocked ? " → 发送锁定（推测：一起听时长未满）" : " → 可发送"
        log(line)
        chatUnlockLogged = (text, general, now)
    }

    private func chatFailed(_ error: Error, call: String, path: String) {
        let plugin = error as? PluginError
        let code = plugin?.details?["code"]?.string ?? plugin?.code ?? "?"
        let http = plugin?.details?["http"]?.int
        // No chat room id yet (status had none): not a server refusal, nothing was sent.
        if code == "no-chatroom" {
            log("聊天 \(call) 未发送：status 里还没有 chatRoomId（不会用 roomId 代替）", level: .warning)
            chatNotice = String(localized: "还没拿到聊天室信息，稍后再试")
            lastStatusCheck = .distantPast
            return
        }
        let verify = plugin?.details?["verify"]?.bool == true
        // 499 「受网络环境影响，发送失败」: seen on a 1v1 room (12-31) while the
        // room still had chat unlock time left; backed off like 405 / 407.
        let hard = verify || code == "405" || code == "407" || code == "499" || code == "-462"
        chatBackoff = hard ? 300 : min(max(chatBackoff * 2, 30), 300)
        chatBlockedUntil = Date().addingTimeInterval(chatBackoff)
        let reason = plugin?.message ?? RunLog.describe(error)
        let httpText = http.map { " HTTP\($0)" } ?? ""
        var unlockText = ""
        if code == "499" {
            let chat = room?.chat
            func show(_ value: Int?) -> String { value.map(String.init) ?? "无" }
            unlockText = "；此刻 unlockTextChatNeededMs=\(show(chat?.unlockTextChatNeededMs)) unlockChatNeededMs=\(show(chat?.unlockChatNeededMs))"
            if let chatLock { unlockText += "（本地倒计时剩 \(chatLock.remaining(at: Date())) ms）" }
        }
        log("聊天 \(call) \(path)\(httpText) code=\(code) 失败：\(reason)\(unlockText)；\(Int(chatBackoff))s 后再试", level: .warning)
        if code == "499" {
            let locked = (room?.chat?.lockMs ?? 0) > 0 || chatLock?.isLocked(at: Date()) == true
            chatNotice = locked
                ? String(localized: "聊天暂未解锁（服务器拒绝 499：\(reason)）。可能要一起听满一定时长，\(Int(chatBackoff / 60)) 分钟内不再发送")
                : String(localized: "服务器拒绝 499：\(reason)。\(Int(chatBackoff / 60)) 分钟内不再发送")
        } else {
            chatNotice = String(localized: "服务器拒绝（\(code)）：\(reason)。\(Int(chatBackoff)) 秒内不再请求")
        }
        if Self.kind(of: error) == .authRequired { _ = handle(error) }
    }

    // MARK: - Failures

    private enum ErrorKind { case authRequired, verify, network, rejected, other }

    private static func kind(of error: Error) -> ErrorKind {
        if let plugin = error as? PluginError {
            if plugin.details?["verify"]?.bool == true { return .verify }
            switch plugin.code {
            case "auth-required": return .authRequired
            case "network", "timeout", "not-running": return .network
            case "rejected": return .rejected
            default: return .other
            }
        }
        if error is URLError { return .network }
        return .other
    }

    /// Counts a failure; true when it ended the session.
    @discardableResult
    private func handle(_ error: Error) -> Bool {
        guard room != nil else { return true }
        switch Self.kind(of: error) {
        case .authRequired:
            stop(reason: String(localized: "网易云登录已失效，一起听已结束"))
            return true
        case .verify:
            stop(reason: (error as? PluginError)?.message ?? String(localized: "网易云要求安全验证，一起听已暂停"))
            return true
        case .rejected:
            // Usually the room is gone: let the status check decide now.
            lastStatusCheck = .distantPast
        default:
            break
        }
        failures += 1
        if firstFailureAt == nil { firstFailureAt = Date() }
        if failures == 2, phase != .reconnecting {
            phase = .reconnecting
            log("连接中断，重连中（\(RunLog.describe(error))）", level: .warning)
            ToastCenter.shared.show(String(localized: "网络不稳定，一起听正在重新连接…"))
        }
        if let first = firstFailureAt, Date().timeIntervalSince(first) > Self.giveUpAfter {
            stop(reason: String(localized: "长时间连不上网易云，一起听已断开"))
            return true
        }
        return false
    }

    private func recovered() {
        if phase == .reconnecting {
            log("已重新连接")
            ToastCenter.shared.show(String(localized: "一起听已重新连接"))
            phase = friend == nil ? .waiting : .connected
            engine?.needsFullResync = true
        }
        failures = 0
        firstFailureAt = nil
    }

    private func didBecomeActive() {
        guard room != nil, engine != nil, phase != .resumable else { return }
        log("回到前台，重新对齐")
        engine?.needsFullResync = true
        lastStatusCheck = .distantPast
        pollSoon()
    }

    // MARK: - Account

    private func observeAccount() {
        let account = AccountStore.shared
        account.$provider
            .removeDuplicates()
            .sink { [weak self] provider in
                guard let self, self.room != nil, provider != .netease else { return }
                Task { await self.endForAccount(String(localized: "已切换到其他平台，一起听已结束")) }
            }
            .store(in: &accountObservers)
        account.$profile
            .map { $0?.userId }
            .removeDuplicates()
            .sink { [weak self] userID in
                guard let self, self.room != nil, let userID, let selfID = self.selfID,
                      AccountStore.shared.provider == .netease, String(userID) != selfID else { return }
                self.stop(reason: String(localized: "网易云账号已切换，一起听已结束"))
            }
            .store(in: &accountObservers)
    }

    /// Switching away from NetEase leaves its session in place, so the room can still be ended properly.
    private func endForAccount(_ reason: String) async {
        guard let room else { return }
        let client = ListenTogetherClient.netease()
        stop(reason: reason)
        try? await client?.endRoom(roomID: room.id)
    }

    // MARK: - Local state

    private func localState() -> ListenTogetherLocalState {
        let player = PlayerService.shared
        return ListenTogetherLocalState(songId: currentSongID(), isPlaying: player.isPlaying,
                                        positionMs: Int(max(0, player.livePlaybackTime) * 1000),
                                        queueIds: Self.effectiveOrder())
    }

    private func currentSongID() -> String? {
        guard let track = PlayerService.shared.currentTrack else { return nil }
        guard let id = Self.neteaseID(of: track) else {
            warnNonNeteaseIfNeeded()
            return nil
        }
        return id
    }

    private func lastLocalSongID() -> String? { PlayerService.shared.currentTrack.flatMap(Self.neteaseID(of:)) }

    private func warnNonNeteaseIfNeeded() {
        guard room != nil, !warnedNonNetease, PlayerService.shared.currentTrack != nil else { return }
        warnedNonNetease = true
        ToastCenter.shared.show(String(localized: "当前歌曲不是网易云的歌，好友听不到；换一首网易云歌曲即可继续同步"))
    }

    private func localTrack(_ id: String) -> Track? { Self.localTracks().first { Self.neteaseID(of: $0) == id } }

    private static func localTracks() -> [Track] {
        let player = PlayerService.shared
        return player.playNextList + player.activeQueue + player.queue
    }

    /// The order songs will play in, NetEase songs only: the queue up to the
    /// current song, the play-next list, then the rest.
    static func effectiveOrder(shuffled: Bool? = nil) -> [String] {
        let player = PlayerService.shared
        let useShuffled = shuffled ?? player.shuffleEnabled
        let list = useShuffled && !player.shuffledQueue.isEmpty ? player.shuffledQueue : player.queue
        var tracks = list
        if !player.playNextList.isEmpty {
            let current = player.currentTrack.flatMap { song in list.firstIndex { $0.id == song.id } }
            let at = current.map { $0 + 1 } ?? tracks.endIndex
            tracks.insert(contentsOf: player.playNextList, at: min(at, tracks.endIndex))
        }
        var seen = Set<String>()
        return tracks.compactMap(neteaseID(of:)).filter { seen.insert($0).inserted }
    }

    static func neteaseID(of track: Track) -> String? {
        guard track.provider == .netease, !track.isCloud else { return nil }
        let id = PlatformCatalogStore.shared.song(of: track)?.platformHandle ?? String(track.id)
        return ListenTogetherInvite.isNumericID(id) ? id : nil
    }

    // MARK: - Helpers

    private func fail(_ message: String) {
        if case .starting = phase { phase = room == nil ? .idle : (friend == nil ? .waiting : .connected) }
        ToastCenter.shared.show(message)
    }

    private func log(_ message: String, level: RunLog.Level = .info) {
        let text = "一起听 " + message
        switch level {
        case .info: RunLog.info(.playback, text)
        case .warning: RunLog.warning(.playback, text)
        case .error: RunLog.error(.playback, text)
        }
    }

    private static func message(for error: Error, fallback: String) -> String {
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return text.isEmpty ? fallback : text
    }

    /// Follows a short link to the invite it stands for.
    private static func resolve(_ link: URL) async -> ListenTogetherInvite? {
        var request = URLRequest(url: link, timeoutInterval: 10)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return nil }
        if let final = response.url?.absoluteString, let invite = ListenTogetherInvite.parse(final) { return invite }
        let body = String(decoding: data.prefix(256 * 1024), as: UTF8.self)
        return ListenTogetherInvite.parse(body)
    }
}

// MARK: - Player hooks

extension ListenTogetherController: ListenTogetherPlayerHooks {
    func playerDidSeek(to seconds: TimeInterval) {
        guard canReport, let song = currentSongID() else { return }
        let ms = Int(seconds * 1000)
        guard engine?.shouldReport(.seek(songId: song, positionMs: ms), now: Date()) == true else { return }
        // Scrubbing can seek several times; the last one is reported.
        pendingSeek?.cancel()
        pendingSeek = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.canReport, self.currentSongID() == song else { return }
            self.report(.progress, songID: song, former: song)
        }
    }

    func playerCannotPlay(_ track: Track, reason: String) -> Bool {
        guard room != nil, phase != .resumable else { return false }
        log("无法播放 \(Self.neteaseID(of: track) ?? String(track.id))：\(reason)", level: .warning)
        let text = String(localized: "「\(track.name)」在你这里无法播放（\(reason)）。对方会继续听，等对方切到下一首后自动跟上")
        unplayableNotice = text
        holdingForRoom = true
        ToastCenter.shared.show(text)
        return true
    }

    func playerShouldHoldAtEnd(of track: Track, wasTrial: Bool) -> Bool {
        guard room != nil, phase != .resumable, wasTrial else { return false }
        log("试听结束，停在 \(Self.neteaseID(of: track) ?? "?") 等待对方切歌")
        holdingForRoom = true
        return true
    }

    func playerWillResetForAccountChange() {
        guard let room else { return }
        // End the room while the old session's cookies may still work; stop here at once.
        let client = ListenTogetherClient.netease()
        stop(reason: String(localized: "网易云账号已变更，一起听已结束"))
        Task { try? await client?.endRoom(roomID: room.id) }
    }
}
