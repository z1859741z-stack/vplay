import Combine
import Foundation
#if os(iOS)
import UIKit
#endif

/// 「一起听 聊天」: Coda-to-Coda text chat inside a NetEase 一起听 room, over
/// MQTT (WebSocket + TLS). Connected only while NetEase is the active
/// signed-in platform, this device is in a room, the friend is there and the
/// app is in the foreground (or has been in the background < 60 s). At any
/// other time there is no connection and nothing is shown. The official
/// NetEase app cannot see these messages.
///
/// Every message is sealed with AES-GCM under a key derived from the room id
/// and both member ids; the broker only ever sees a hashed topic and
/// ciphertext. No history, no retained messages: only what arrives while
/// connected, kept in memory for the session.
///
/// Reads ListenTogetherController's published state; never touches its sync.
@MainActor
final class ListenTogetherChatController: ObservableObject {
    static let shared = ListenTogetherChatController()

    enum Status: Equatable {
        /// No room / no friend / not NetEase: no connection, nothing shown.
        case off
        case connecting
        case connected
        /// Every broker failed; retrying with backoff.
        case unavailable
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var messages: [ListenTogetherChatMessage] = []
    /// Friend messages received while the chat history was not on screen.
    @Published private(set) var unread = 0
    /// The friend is typing (typing events, 3 s after the last one).
    @Published private(set) var friendTyping = false
    /// The latest message of each person, floating over their avatar for 5–10 s.
    @Published private(set) var myBubble: ListenTogetherChatBubble?
    @Published private(set) var friendBubble: ListenTogetherChatBubble?
    /// The 一起听 sheet is open (any detent). While closed, the friend's
    /// bubble shows as a small toast by the 一起听 toolbar button.
    @Published var sheetOpen = false
    /// Someone tapped a bubble / toast while the sheet was closed: open it on the history.
    @Published var historyRequested = false
    /// ❤️ to float up: `fromMe` true for the one this device sent.
    let hearts = PassthroughSubject<ListenTogetherHeart, Never>()
    /// The chat history is on screen (the sheet is expanded).
    var isVisible = false {
        didSet { if isVisible, unread != 0 { unread = 0 } }
    }

    var isActive: Bool { status != .off }

    // MARK: Brokers

    /// Primary: EMQX Cloud Serverless (ACL: coda-app may only use coda/lt/v1/#).
    /// Fallbacks: public brokers, no credentials. Tried in order, 5 s each.
    static let brokers: [MQTTWebSocketConnection.Broker] = [
        .init(url: URL(string: "wss://b2bc56c0.aka.ap-southeast-1.emqxsl.com:8084/mqtt")!,
              username: "coda-app", password: "ErszdIyXDTvihCmbfYbppGnz"),
        .init(url: URL(string: "wss://broker-cn.emqx.io:8084/mqtt")!, username: nil, password: nil),
        .init(url: URL(string: "wss://broker.hivemq.com:8884/mqtt")!, username: nil, password: nil),
    ]
    private static let connectTimeout: TimeInterval = 5
    private static let keepAlive: UInt16 = 30
    /// While on a fallback, how often to see whether the primary works again.
    private static let primaryProbeInterval: TimeInterval = 180
    /// A friend who vanishes from one status read may be back on the next.
    private static let dropGrace: TimeInterval = 3
    /// Random per launch; public brokers limit clients per username, so none is used there.
    private static let clientID = "coda-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20).lowercased()

    // MARK: State

    private var gate = ListenTogetherChatGate(neteaseActive: false, signedIn: false, roomID: nil, selfID: nil,
                                              friendID: nil, sessionLive: false, backgroundSince: nil)
    private var target: ListenTogetherChatGate.Target?
    private var roomKey: ListenTogetherChatRoomKey?
    private var log = ListenTogetherChatLog()
    private var limiter = ListenTogetherChatRateLimit()
    private var heartLimiter = ListenTogetherChatRateLimit(minimumInterval: 1)
    /// Incoming hearts: at most 3 a second on screen, whatever the sender does.
    private var incomingHeartLimiter = ListenTogetherChatRateLimit(minimumInterval: 0.33)
    private var typingThrottle = ListenTogetherTypingThrottle()
    private var typingIndicator = ListenTogetherTypingIndicator()
    private var typingExpiry: Task<Void, Never>?
    private var myBubbleExpiry: Task<Void, Never>?
    private var friendBubbleExpiry: Task<Void, Never>?
    private var connection: MQTTWebSocketConnection?
    private var brokerIndex = 0
    private var runTask: Task<Void, Never>?
    private var pendingDrop: Task<Void, Never>?
    private var backgroundCheck: Task<Void, Never>?
    private var observers: Set<AnyCancellable> = []
    private var started = false
    private var failures = 0
    private var sentCount = 0
    private var receivedCount = 0
    private var droppedCount = 0
    private var lastCountLog = Date()

    private init() {}

    /// Starts watching the 一起听 session (once, at launch). Connects nothing by itself.
    func start() {
        guard !started else { return }
        started = true
        let controller = ListenTogetherController.shared
        let account = AccountStore.shared
        let signals: [AnyPublisher<Void, Never>] = [
            controller.$room.map { _ in () }.eraseToAnyPublisher(),
            controller.$friend.map { _ in () }.eraseToAnyPublisher(),
            controller.$phase.map { _ in () }.eraseToAnyPublisher(),
            controller.$me.map { _ in () }.eraseToAnyPublisher(),
            account.$provider.map { _ in () }.eraseToAnyPublisher(),
            account.$profile.map { _ in () }.eraseToAnyPublisher(),
        ]
        // @Published fires before the value is stored: read it a beat later.
        Publishers.MergeMany(signals)
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] in self?.reevaluate() }
            .store(in: &observers)
        #if os(iOS)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.didEnterBackground() }
            .store(in: &observers)
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in self?.willEnterForeground() }
            .store(in: &observers)
        #endif
        reevaluate()
    }

    // MARK: Gating

    private func currentGate() -> ListenTogetherChatGate {
        let controller = ListenTogetherController.shared
        let account = AccountStore.shared
        var next = gate
        next.neteaseActive = account.provider == .netease
        next.signedIn = account.isLoggedIn
        next.roomID = controller.isInRoom ? controller.room?.id : nil
        next.selfID = controller.me?.id
        next.friendID = controller.friend?.id
        switch controller.phase {
        case .connected, .reconnecting: next.sessionLive = true
        default: next.sessionLive = false
        }
        return next
    }

    private func reevaluate() {
        gate = currentGate()
        // The room is gone: its messages go with it.
        if gate.roomID == nil, !log.messages.isEmpty, target == nil {
            log.removeAll()
            publishMessages()
        }
        let next = gate.target(now: Date())
        if next == target {
            pendingDrop?.cancel(); pendingDrop = nil
            return
        }
        guard let next else {
            scheduleDrop()
            return
        }
        pendingDrop?.cancel(); pendingDrop = nil
        if target?.roomID != next.roomID {
            log.removeAll()
            publishMessages()
            unread = 0
        }
        clearEphemeral()
        shutdown(reason: target == nil ? nil : "成员或房间变化")
        target = next
        roomKey = ListenTogetherChatRoomKey(roomID: next.roomID, memberIDs: next.memberIDs)
        failures = 0
        brokerIndex = 0
        status = .connecting
        trace("开始（房间成员已到齐，topic …\(roomKey!.topic.suffix(6))）")
        runTask = Task { [weak self] in await self?.run(for: next) }
    }

    private func scheduleDrop() {
        guard target != nil, pendingDrop == nil else { return }
        pendingDrop = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.dropGrace * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.pendingDrop = nil
            self.gate = self.currentGate()
            guard self.gate.target(now: Date()) == nil else { return self.reevaluate() }
            self.shutdown(reason: self.dropReason())
            self.target = nil
            self.roomKey = nil
            self.status = .off
            self.clearEphemeral()
            if self.gate.roomID == nil { self.log.removeAll(); self.publishMessages(); self.unread = 0 }
        }
    }

    private func dropReason() -> String {
        if !gate.neteaseActive || !gate.signedIn { return "已不在网易云" }
        if gate.roomID == nil { return "房间已结束" }
        if gate.friendID == nil || !gate.sessionLive { return "好友已离开" }
        if gate.backgroundSince != nil { return "后台超过 60 秒" }
        return "条件不满足"
    }

    private func didEnterBackground() {
        gate.backgroundSince = Date()
        backgroundCheck?.cancel()
        backgroundCheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((ListenTogetherChatGate.backgroundGrace + 1) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.reevaluate()
        }
    }

    private func willEnterForeground() {
        backgroundCheck?.cancel(); backgroundCheck = nil
        gate.backgroundSince = nil
        reevaluate()
    }

    // MARK: Connection loop

    private func run(for target: ListenTogetherChatGate.Target) async {
        while !Task.isCancelled, self.target == target {
            if let live = await connectAny(), !Task.isCancelled, self.target == target {
                failures = 0
                status = .connected
                await stayConnected(live, target: target)
                guard !Task.isCancelled, self.target == target else { return }
                status = .connecting
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            guard !Task.isCancelled, self.target == target else { return }
            failures += 1
            status = .unavailable
            let wait = ListenTogetherChatBackoff.delay(afterFailures: failures)
            trace("所有服务器都连不上（第 \(failures) 轮），\(Int(wait))s 后重试", warning: true)
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, self.target == target else { return }
            status = .connecting
        }
    }

    /// Tries each broker in order from the primary; the first that connects and subscribes wins.
    private func connectAny() async -> MQTTWebSocketConnection? {
        for index in Self.brokers.indices {
            guard !Task.isCancelled else { return nil }
            if let live = await open(Self.brokers[index]) {
                brokerIndex = index
                return live
            }
        }
        return nil
    }

    private func open(_ broker: MQTTWebSocketConnection.Broker) async -> MQTTWebSocketConnection? {
        guard let roomKey else { return nil }
        let candidate = MQTTWebSocketConnection(broker: broker)
        let started = Date()
        trace("连接 \(broker.host)")
        do {
            try await candidate.connect(clientID: Self.clientID, keepAlive: Self.keepAlive, timeout: Self.connectTimeout)
            try await candidate.subscribe(topic: roomKey.topic, qos: 1)
        } catch {
            candidate.close()
            trace("连接 \(broker.host) 失败：\(Self.describe(error))（\(Int(Date().timeIntervalSince(started) * 1000))ms）", warning: true)
            return nil
        }
        guard !Task.isCancelled, self.roomKey?.topic == roomKey.topic else { candidate.close(); return nil }
        trace("已连接 \(broker.host)，已订阅（\(Int(Date().timeIntervalSince(started) * 1000))ms）")
        candidate.onMessage = { [weak self, weak candidate] topic, data in
            guard let self, let candidate, candidate === self.connection else { return }
            self.receive(topic: topic, data: data)
        }
        candidate.onClose = { [weak self] error in
            self?.trace("连接断开：\(error.map(Self.describe) ?? "-")", warning: true)
        }
        connection?.close()
        connection = candidate
        return candidate
    }

    /// Waits while the connection lives; on a fallback, probes the primary now and then
    /// so both sides end up on the same broker again.
    private func stayConnected(_ live: MQTTWebSocketConnection, target: ListenTogetherChatGate.Target) async {
        var lastProbe = Date()
        while !Task.isCancelled, self.target == target, let current = connection, current.isConnected {
            try? await Task.sleep(nanoseconds: 500_000_000)
            logCountsIfDue()
            if brokerIndex > 0, Date().timeIntervalSince(lastProbe) >= Self.primaryProbeInterval {
                lastProbe = Date()
                trace("当前在备用服务器，尝试回到主服务器")
                if let primary = await open(Self.brokers[0]) {
                    brokerIndex = 0
                    _ = primary
                }
            }
        }
        logCounts()
    }

    private func shutdown(reason: String?) {
        runTask?.cancel(); runTask = nil
        guard let connection else { return }
        logCounts()
        connection.close()
        self.connection = nil
        if let reason { trace("断开（\(reason)）") }
    }

    // MARK: Sending

    var canSend: Bool { status == .connected }

    /// Sends one message; false when it was empty, too soon, or the chat is not connected.
    @discardableResult
    func send(_ text: String) -> Bool {
        guard status == .connected, let target, let clean = ListenTogetherChatCodec.clean(text),
              limiter.take(at: Date()) else { return false }
        let controller = ListenTogetherController.shared
        let name = controller.me?.nickname ?? AccountStore.shared.profile?.nickname ?? ""
        let payload = ListenTogetherChatPayload(v: ListenTogetherChatPayload.version, id: UUID().uuidString,
                                                uid: target.selfID, name: name,
                                                ts: Int64(Date().timeIntervalSince1970 * 1000), text: clean)
        log.append(ListenTogetherChatMessage(id: payload.id, senderID: target.selfID, senderName: name, text: clean,
                                             date: Date(), isMine: true, state: .sending))
        publishMessages()
        showBubble(ListenTogetherChatBubble(id: payload.id, text: clean, isLyric: false, shownAt: Date()), mine: true)
        Haptics.light()
        publish(payload)
        if typingThrottle.stop() != nil { publishEvent(.typingStop) }
        return true
    }

    /// Sends the lyric line as a quote; false when empty, too soon or not connected.
    @discardableResult
    func sendLyric(_ line: String, song: String?) -> Bool {
        guard status == .connected, let target, let clean = ListenTogetherChatCodec.clean(line),
              limiter.take(at: Date()) else { return false }
        let name = ListenTogetherController.shared.me?.nickname ?? AccountStore.shared.profile?.nickname ?? ""
        let songName = song.map { String($0.prefix(200)) }
        var payload = ListenTogetherChatPayload(v: ListenTogetherChatPayload.version, id: UUID().uuidString,
                                                uid: target.selfID, name: name,
                                                ts: Int64(Date().timeIntervalSince1970 * 1000), text: clean)
        payload.kind = ListenTogetherChatKind.lyric.rawValue
        payload.song = songName
        log.append(ListenTogetherChatMessage(id: payload.id, senderID: target.selfID, senderName: name, text: clean,
                                             date: Date(), isMine: true, state: .sending, isLyric: true, song: songName))
        publishMessages()
        showBubble(ListenTogetherChatBubble(id: payload.id, text: clean, isLyric: true, shownAt: Date()), mine: true)
        Haptics.light()
        publish(payload)
        return true
    }

    /// The draft changed: tells the friend we are typing (at most every 2 s) or stopped.
    func draftChanged(_ text: String) {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard status == .connected else {
            if empty { _ = typingThrottle.stop() }
            return
        }
        if let kind = typingThrottle.update(draftIsEmpty: empty, at: Date()) { publishEvent(kind) }
    }

    /// Sends a ❤️ (at most one a second); it floats up here too. False when too soon.
    @discardableResult
    func sendHeart() -> Bool {
        guard status == .connected, target != nil, heartLimiter.take(at: Date()) else { return false }
        hearts.send(ListenTogetherHeart(fromMe: true))
        Haptics.light()
        publishEvent(.heart)
        return true
    }

    /// A bubble or the toast was tapped while the sheet was closed.
    func requestHistory() {
        historyRequested = true
    }

    /// Typing / stop / heart: QoS 0, fire and forget, never stored.
    private func publishEvent(_ kind: ListenTogetherChatKind) {
        guard let roomKey, let connection, let target else { return }
        let name = ListenTogetherController.shared.me?.nickname ?? ""
        let payload = ListenTogetherChatPayload.event(kind, uid: target.selfID, name: name,
                                                      ts: Int64(Date().timeIntervalSince1970 * 1000))
        Task {
            guard let sealed = try? ListenTogetherChatCodec.seal(payload, with: roomKey) else { return }
            try? await connection.publish(topic: roomKey.topic, payload: sealed, qos: 0)
        }
    }

    /// Sends a failed message again (same id, so the friend never sees it twice).
    func retry(_ message: ListenTogetherChatMessage) {
        guard message.isMine, message.state == .failed, status == .connected, let target else { return }
        log.setState(.sending, for: message.id)
        publishMessages()
        var payload = ListenTogetherChatPayload(v: ListenTogetherChatPayload.version, id: message.id, uid: target.selfID,
                                                name: message.senderName, ts: Int64(message.date.timeIntervalSince1970 * 1000),
                                                text: message.text)
        if message.isLyric {
            payload.kind = ListenTogetherChatKind.lyric.rawValue
            payload.song = message.song
        }
        publish(payload)
    }

    private func publish(_ payload: ListenTogetherChatPayload) {
        // (messages only: QoS 1, marked sent on PUBACK or on our own echo)
        guard let roomKey, let connection else { return markFailed(payload.id, "未连接") }
        Task { [weak self] in
            do {
                let sealed = try ListenTogetherChatCodec.seal(payload, with: roomKey)
                try await connection.publish(topic: roomKey.topic, payload: sealed, qos: 1)
                guard let self else { return }
                self.sentCount += 1
                self.log.setState(.sent, for: payload.id)
                self.publishMessages()
            } catch {
                self?.markFailed(payload.id, Self.describe(error))
            }
        }
    }

    private func markFailed(_ id: String, _ reason: String) {
        trace("发送失败：\(reason)", warning: true)
        log.setState(.failed, for: id)
        publishMessages()
    }

    // MARK: Receiving

    private func receive(topic: String, data: Data) {
        guard let roomKey, let target, topic == roomKey.topic else { return }
        let payload: ListenTogetherChatPayload
        do {
            payload = try ListenTogetherChatCodec.open(data, with: roomKey)
        } catch {
            droppedCount += 1
            if droppedCount <= 3 || droppedCount % 50 == 0 { trace("丢弃无法解密的消息（共 \(droppedCount) 条）", warning: true) }
            return
        }
        let kind = payload.resolvedKind ?? .text
        if payload.uid == target.selfID {
            // Our own message coming back from the broker: it got there. Own events: nothing to do.
            guard kind.isMessage else { return }
            log.setState(.sent, for: payload.id)
            publishMessages()
            return
        }
        guard payload.uid == target.friendID else {
            droppedCount += 1
            trace("丢弃非房间成员的消息", warning: true)
            return
        }
        switch kind {
        case .typing:
            setFriendTyping(true)
            return
        case .typingStop:
            setFriendTyping(false)
            return
        case .heart:
            guard incomingHeartLimiter.take(at: Date()) else { return }
            hearts.send(ListenTogetherHeart(fromMe: false))
            Haptics.light()
            return
        case .text, .lyric:
            break
        }
        guard !log.contains(payload.id) else { return }
        let friend = ListenTogetherController.shared.friend
        let name = friend?.id == payload.uid ? friend!.nickname : payload.name
        let text = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLyric = kind == .lyric
        log.append(ListenTogetherChatMessage(id: payload.id, senderID: payload.uid, senderName: name,
                                             text: text, date: Date(), isMine: false, state: .sent,
                                             isLyric: isLyric, song: isLyric ? payload.song : nil))
        receivedCount += 1
        publishMessages()
        setFriendTyping(false)
        showBubble(ListenTogetherChatBubble(id: payload.id, text: text, isLyric: isLyric, shownAt: Date()), mine: false)
        if !isVisible { unread = min(unread + 1, 99) }
        Haptics.light()
    }

    // MARK: Typing and bubbles

    private func setFriendTyping(_ typing: Bool) {
        typingExpiry?.cancel(); typingExpiry = nil
        if typing {
            typingIndicator.typing(at: Date())
            typingExpiry = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(ListenTogetherTypingIndicator.timeout * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.typingIndicator.stop()
                if self.friendTyping { self.friendTyping = false }
            }
        } else {
            typingIndicator.stop()
        }
        let now = typingIndicator.isTyping(at: Date())
        if friendTyping != now { friendTyping = now }
    }

    /// Shows a person's latest message over their avatar; a new one replaces it and restarts the timer.
    private func showBubble(_ bubble: ListenTogetherChatBubble, mine: Bool) {
        let expiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(bubble.duration * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if mine, self.myBubble?.id == bubble.id { self.myBubble = nil }
            if !mine, self.friendBubble?.id == bubble.id { self.friendBubble = nil }
        }
        if mine {
            myBubbleExpiry?.cancel(); myBubbleExpiry = expiry
            myBubble = bubble
        } else {
            friendBubbleExpiry?.cancel(); friendBubbleExpiry = expiry
            friendBubble = bubble
        }
    }

    /// Typing, bubbles and pending events go with the connection.
    private func clearEphemeral() {
        typingExpiry?.cancel(); typingExpiry = nil
        myBubbleExpiry?.cancel(); myBubbleExpiry = nil
        friendBubbleExpiry?.cancel(); friendBubbleExpiry = nil
        typingIndicator.stop()
        typingThrottle = ListenTogetherTypingThrottle()
        if friendTyping { friendTyping = false }
        if myBubble != nil { myBubble = nil }
        if friendBubble != nil { friendBubble = nil }
        historyRequested = false
    }

    // MARK: Helpers

    private func publishMessages() { messages = log.messages }

    private func logCountsIfDue() {
        guard Date().timeIntervalSince(lastCountLog) >= 60, sentCount + receivedCount > 0 else { return }
        logCounts()
    }

    private func logCounts() {
        lastCountLog = Date()
        guard sentCount + receivedCount + droppedCount > 0 else { return }
        trace("发送 \(sentCount) 条，接收 \(receivedCount) 条，丢弃 \(droppedCount) 条（\(connection?.broker.host ?? "未连接")）")
        sentCount = 0; receivedCount = 0; droppedCount = 0
    }

    /// Run-log line. Never the password and never message text.
    private func trace(_ text: String, warning: Bool = false) {
        let line = "一起听 聊天 " + text
        if warning { RunLog.warning(.playback, line) } else { RunLog.info(.playback, line) }
    }

    private static func describe(_ error: Error) -> String {
        if let mqtt = error as? MQTTConnectionError { return mqtt.errorDescription ?? "\(mqtt)" }
        if let url = error as? URLError { return "URLError \(url.code.rawValue)" }
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }
}

/// One ❤️ floating up.
struct ListenTogetherHeart: Identifiable, Equatable, Sendable {
    let id = UUID()
    let fromMe: Bool
}
