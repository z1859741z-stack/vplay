import Foundation

// A small, dependency-free MQTT 3.1.1 client for the 一起听 chat, carried
// over a WebSocket (subprotocol "mqtt"). Only what the chat needs: CONNECT /
// CONNACK, SUBSCRIBE / SUBACK, PUBLISH (QoS 0 and 1) / PUBACK, PINGREQ /
// PINGRESP and DISCONNECT. Clean session, no retained messages, no will.

// MARK: - Packets

enum MQTTPacket: Equatable, Sendable {
    case connect(clientID: String, username: String?, password: String?, keepAlive: UInt16, cleanSession: Bool)
    case connack(sessionPresent: Bool, returnCode: UInt8)
    case publish(topic: String, payload: Data, qos: UInt8, packetID: UInt16?, retain: Bool, dup: Bool)
    case puback(packetID: UInt16)
    case subscribe(packetID: UInt16, topic: String, qos: UInt8)
    case suback(packetID: UInt16, returnCodes: [UInt8])
    case pingreq
    case pingresp
    case disconnect
}

enum MQTTCodecError: Error, Equatable {
    case malformedLength
    case truncated
    case unsupportedPacket(UInt8)
    case invalidString
    case tooLarge
}

enum MQTTCodec {
    /// Packets larger than this are refused (the chat sends < 2 KB).
    static let maxPacketSize = 256 * 1024

    // MARK: Encode

    static func encode(_ packet: MQTTPacket) -> Data {
        var body = Data()
        let header: UInt8
        switch packet {
        case let .connect(clientID, username, password, keepAlive, cleanSession):
            header = 0x10
            appendString("MQTT", to: &body)
            body.append(0x04) // protocol level 3.1.1
            var flags: UInt8 = cleanSession ? 0x02 : 0
            if username != nil { flags |= 0x80 }
            if password != nil { flags |= 0x40 }
            body.append(flags)
            appendUInt16(keepAlive, to: &body)
            appendString(clientID, to: &body)
            if let username { appendString(username, to: &body) }
            if let password { appendBinary(Data(password.utf8), to: &body) }
        case let .connack(sessionPresent, returnCode):
            header = 0x20
            body.append(sessionPresent ? 1 : 0)
            body.append(returnCode)
        case let .publish(topic, payload, qos, packetID, retain, dup):
            header = 0x30 | (dup ? 0x08 : 0) | ((qos & 0x03) << 1) | (retain ? 0x01 : 0)
            appendString(topic, to: &body)
            if qos > 0 { appendUInt16(packetID ?? 0, to: &body) }
            body.append(payload)
        case let .puback(packetID):
            header = 0x40
            appendUInt16(packetID, to: &body)
        case let .subscribe(packetID, topic, qos):
            header = 0x82
            appendUInt16(packetID, to: &body)
            appendString(topic, to: &body)
            body.append(qos & 0x03)
        case let .suback(packetID, codes):
            header = 0x90
            appendUInt16(packetID, to: &body)
            body.append(contentsOf: codes)
        case .pingreq: header = 0xC0
        case .pingresp: header = 0xD0
        case .disconnect: header = 0xE0
        }
        var out = Data([header])
        out.append(encodeRemainingLength(body.count))
        out.append(body)
        return out
    }

    static func encodeRemainingLength(_ length: Int) -> Data {
        var value = length
        var out = Data()
        repeat {
            var byte = UInt8(value % 128)
            value /= 128
            if value > 0 { byte |= 0x80 }
            out.append(byte)
        } while value > 0
        return out
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value >> 8))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendString(_ string: String, to data: inout Data) {
        appendBinary(Data(string.utf8), to: &data)
    }

    private static func appendBinary(_ bytes: Data, to data: inout Data) {
        appendUInt16(UInt16(min(bytes.count, 0xFFFF)), to: &data)
        data.append(bytes.prefix(0xFFFF))
    }

    // MARK: Decode

    /// One packet from the front of `buffer`: nil when it is not complete yet.
    /// On success, `consumed` is how many bytes it took.
    static func decode(_ buffer: Data) throws -> (packet: MQTTPacket, consumed: Int)? {
        let bytes = [UInt8](buffer)
        guard bytes.count >= 2 else { return nil }
        var multiplier = 1
        var length = 0
        var index = 1
        while true {
            guard index < bytes.count else { return nil }
            guard index <= 4 else { throw MQTTCodecError.malformedLength }
            let byte = bytes[index]
            length += Int(byte & 0x7F) * multiplier
            index += 1
            if byte & 0x80 == 0 { break }
            multiplier *= 128
        }
        guard length <= maxPacketSize else { throw MQTTCodecError.tooLarge }
        guard bytes.count >= index + length else { return nil }
        let body = Array(bytes[index ..< index + length])
        let packet = try decodeBody(first: bytes[0], body: body)
        return (packet, index + length)
    }

    private static func decodeBody(first: UInt8, body: [UInt8]) throws -> MQTTPacket {
        var reader = Reader(bytes: body)
        switch first >> 4 {
        case 1:
            let name = try reader.string()
            guard name == "MQTT" || name == "MQIsdp" else { throw MQTTCodecError.invalidString }
            _ = try reader.byte()
            let flags = try reader.byte()
            let keepAlive = try reader.uint16()
            let clientID = try reader.string()
            var username: String?
            var password: String?
            if flags & 0x80 != 0 { username = try reader.string() }
            if flags & 0x40 != 0 { password = try reader.string() }
            return .connect(clientID: clientID, username: username, password: password,
                            keepAlive: keepAlive, cleanSession: flags & 0x02 != 0)
        case 2:
            let ack = try reader.byte()
            let code = try reader.byte()
            return .connack(sessionPresent: ack & 0x01 != 0, returnCode: code)
        case 3:
            let qos = (first >> 1) & 0x03
            let topic = try reader.string()
            var packetID: UInt16?
            if qos > 0 { packetID = try reader.uint16() }
            return .publish(topic: topic, payload: Data(reader.rest()), qos: qos, packetID: packetID,
                            retain: first & 0x01 != 0, dup: first & 0x08 != 0)
        case 4:
            return .puback(packetID: try reader.uint16())
        case 8:
            let id = try reader.uint16()
            let topic = try reader.string()
            let qos = try reader.byte()
            return .subscribe(packetID: id, topic: topic, qos: qos)
        case 9:
            let id = try reader.uint16()
            return .suback(packetID: id, returnCodes: reader.rest())
        case 12: return .pingreq
        case 13: return .pingresp
        case 14: return .disconnect
        default:
            throw MQTTCodecError.unsupportedPacket(first >> 4)
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        mutating func byte() throws -> UInt8 {
            guard index < bytes.count else { throw MQTTCodecError.truncated }
            defer { index += 1 }
            return bytes[index]
        }

        mutating func uint16() throws -> UInt16 {
            let high = try byte(), low = try byte()
            return UInt16(high) << 8 | UInt16(low)
        }

        mutating func string() throws -> String {
            let count = Int(try uint16())
            guard index + count <= bytes.count else { throw MQTTCodecError.truncated }
            defer { index += count }
            guard let text = String(bytes: bytes[index ..< index + count], encoding: .utf8) else { throw MQTTCodecError.invalidString }
            return text
        }

        mutating func rest() -> [UInt8] {
            defer { index = bytes.count }
            return Array(bytes[index...])
        }
    }
}

/// Collects WebSocket frames and hands out whole MQTT packets (a frame may
/// carry part of one, or several).
struct MQTTStreamParser {
    private(set) var buffer = Data()

    mutating func append(_ data: Data) { buffer.append(data) }

    mutating func next() throws -> MQTTPacket? {
        guard let (packet, consumed) = try MQTTCodec.decode(buffer) else { return nil }
        buffer = Data(buffer.dropFirst(consumed))
        return packet
    }
}

// MARK: - Connection

enum MQTTConnectionError: LocalizedError, Equatable {
    case timeout(String)
    case refused(UInt8)
    case subscribeRefused
    case closed
    case notConnected

    var errorDescription: String? {
        switch self {
        case .timeout(let step): "MQTT 超时（\(step)）"
        case .refused(let code): "MQTT 拒绝连接 code=\(code)"
        case .subscribeRefused: "MQTT 订阅被拒绝"
        case .closed: "MQTT 连接已断开"
        case .notConnected: "MQTT 未连接"
        }
    }
}

/// One MQTT session over one WebSocket. Not reusable: make a new one to reconnect.
@MainActor
final class MQTTWebSocketConnection {
    struct Broker: Equatable, Sendable {
        var url: URL
        var username: String?
        var password: String?

        var host: String { url.host ?? url.absoluteString }
    }

    /// A message arrived on a subscribed topic.
    var onMessage: (@MainActor (String, Data) -> Void)?
    /// The connection is gone (after it was up). Not called after `close()`.
    var onClose: (@MainActor (Error?) -> Void)?

    let broker: Broker
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var parser = MQTTStreamParser()
    private var waiters: [Waiter: CheckedContinuation<Void, Error>] = [:]
    private var nextPacketID: UInt16 = 0
    private var receiveLoop: Task<Void, Never>?
    private var pingLoop: Task<Void, Never>?
    private var lastInbound = Date()
    private var closed = false
    private(set) var isConnected = false

    private enum Waiter: Hashable { case connack, suback(UInt16), puback(UInt16) }

    init(broker: Broker) {
        self.broker = broker
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    /// Opens the socket and waits for CONNACK (accepted) within `timeout`.
    func connect(clientID: String, keepAlive: UInt16, timeout: TimeInterval) async throws {
        let task = session.webSocketTask(with: broker.url, protocols: ["mqtt"])
        task.maximumMessageSize = MQTTCodec.maxPacketSize
        self.task = task
        task.resume()
        startReceiving(task)
        let packet = MQTTPacket.connect(clientID: clientID, username: broker.username, password: broker.password,
                                        keepAlive: keepAlive, cleanSession: true)
        send(packet)
        try await wait(for: .connack, timeout: timeout, step: "CONNACK")
        isConnected = true
        lastInbound = Date()
        startPinging(every: TimeInterval(keepAlive) * 0.8, deadAfter: TimeInterval(keepAlive) * 1.5)
    }

    func subscribe(topic: String, qos: UInt8, timeout: TimeInterval = 5) async throws {
        guard isConnected else { throw MQTTConnectionError.notConnected }
        let id = packetID()
        send(.subscribe(packetID: id, topic: topic, qos: qos))
        try await wait(for: .suback(id), timeout: timeout, step: "SUBACK")
    }

    /// QoS 1 waits for PUBACK; QoS 0 returns once handed to the socket.
    func publish(topic: String, payload: Data, qos: UInt8, timeout: TimeInterval = 10) async throws {
        guard isConnected else { throw MQTTConnectionError.notConnected }
        if qos == 0 {
            send(.publish(topic: topic, payload: payload, qos: 0, packetID: nil, retain: false, dup: false))
            return
        }
        let id = packetID()
        send(.publish(topic: topic, payload: payload, qos: 1, packetID: id, retain: false, dup: false))
        try await wait(for: .puback(id), timeout: timeout, step: "PUBACK")
    }

    /// Sends DISCONNECT and closes; no `onClose` afterwards.
    func close() {
        guard !closed else { return }
        if isConnected { send(.disconnect) }
        teardown(error: nil, notify: false)
    }

    // MARK: Internals

    private func packetID() -> UInt16 {
        nextPacketID = nextPacketID == UInt16.max ? 1 : nextPacketID + 1
        return nextPacketID
    }

    private func send(_ packet: MQTTPacket) {
        guard let task, !closed else { return }
        task.send(.data(MQTTCodec.encode(packet))) { [weak self] error in
            guard let error else { return }
            Task { @MainActor [weak self] in self?.teardown(error: error, notify: true) }
        }
    }

    private func wait(for waiter: Waiter, timeout: TimeInterval, step: String) async throws {
        if closed { throw MQTTConnectionError.closed }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiters[waiter] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.resolve(waiter, with: .failure(MQTTConnectionError.timeout(step)))
            }
        }
    }

    private func resolve(_ waiter: Waiter, with result: Result<Void, Error>) {
        guard let continuation = waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(with: result)
    }

    private func startReceiving(_ task: URLSessionWebSocketTask) {
        receiveLoop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self, !self.closed else { return }
                    switch message {
                    case .data(let data): self.ingest(data)
                    case .string(let text): self.ingest(Data(text.utf8))
                    @unknown default: break
                    }
                } catch {
                    self?.teardown(error: error, notify: true)
                    return
                }
            }
        }
    }

    private func ingest(_ data: Data) {
        lastInbound = Date()
        parser.append(data)
        do {
            while let packet = try parser.next() { handle(packet) }
        } catch {
            teardown(error: error, notify: true)
        }
    }

    private func handle(_ packet: MQTTPacket) {
        switch packet {
        case let .connack(_, code):
            resolve(.connack, with: code == 0 ? .success(()) : .failure(MQTTConnectionError.refused(code)))
        case let .suback(id, codes):
            let refused = codes.isEmpty || codes.contains { $0 & 0x80 != 0 }
            resolve(.suback(id), with: refused ? .failure(MQTTConnectionError.subscribeRefused) : .success(()))
        case let .puback(id):
            resolve(.puback(id), with: .success(()))
        case let .publish(topic, payload, qos, packetID, _, _):
            if qos == 1, let packetID { send(.puback(packetID: packetID)) }
            onMessage?(topic, payload)
        case .pingresp, .pingreq, .connect, .subscribe, .disconnect:
            break
        }
    }

    private func startPinging(every interval: TimeInterval, deadAfter: TimeInterval) {
        pingLoop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(max(interval, 5) * 1_000_000_000))
                guard let self, !self.closed, !Task.isCancelled else { return }
                if Date().timeIntervalSince(self.lastInbound) > deadAfter {
                    self.teardown(error: MQTTConnectionError.timeout("PINGRESP"), notify: true)
                    return
                }
                self.send(.pingreq)
            }
        }
    }

    private func teardown(error: Error?, notify: Bool) {
        guard !closed else { return }
        closed = true
        let wasConnected = isConnected
        isConnected = false
        receiveLoop?.cancel(); receiveLoop = nil
        pingLoop?.cancel(); pingLoop = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session.invalidateAndCancel()
        for (_, continuation) in waiters { continuation.resume(throwing: error ?? MQTTConnectionError.closed) }
        waiters.removeAll()
        if notify, wasConnected { onClose?(error) }
    }
}
