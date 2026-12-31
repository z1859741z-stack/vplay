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
    /// Friend messages received while the chat was not on screen.
    @Published private(set) var unread = 0
    /// The chat section is on screen (the 一起听 sheet is open).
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
        Haptics.light()
        publish(payload)
        return true
    }

    /// Sends a failed message again (same id, so the friend never sees it twice).
    func retry(_ message: ListenTogetherChatMessage) {
        guard message.isMine, message.state == .failed, status == .connected, let target else { return }
        log.setState(.sending, for: message.id)
        publishMessages()
        publish(ListenTogetherChatPayload(v: ListenTogetherChatPayload.version, id: message.id, uid: target.selfID,
                                          name: message.senderName, ts: Int64(message.date.timeIntervalSince1970 * 1000),
                                          text: message.text))
    }

    private func publish(_ payload: ListenTogetherChatPayload) {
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
        if payload.uid == target.selfID {
            // Our own message coming back from the broker: it got there.
            log.setState(.sent, for: payload.id)
            publishMessages()
            return
        }
        guard payload.uid == target.friendID else {
            droppedCount += 1
            trace("丢弃非房间成员的消息", warning: true)
            return
        }
        guard !log.contains(payload.id) else { return }
        let friend = ListenTogetherController.shared.friend
        let name = friend?.id == payload.uid ? friend!.nickname : payload.name
        log.append(ListenTogetherChatMessage(id: payload.id, senderID: payload.uid, senderName: name,
                                             text: payload.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                             date: Date(), isMine: false, state: .sent))
        receivedCount += 1
        publishMessages()
        if !isVisible { unread = min(unread + 1, 99) }
        Haptics.light()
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
