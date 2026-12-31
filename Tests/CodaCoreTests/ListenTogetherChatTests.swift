import CryptoKit
import Foundation
import Testing
@testable import CodaCore

// 一起听 聊天: MQTT packets, room key / topic, sealing, gating, limits.

private func bytes(_ data: Data) -> [UInt8] { [UInt8](data) }
private func keyBytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

// MARK: - MQTT codec

@Test func listenTogetherChatRemainingLengthEncoding() {
    #expect(bytes(MQTTCodec.encodeRemainingLength(0)) == [0x00])
    #expect(bytes(MQTTCodec.encodeRemainingLength(127)) == [0x7F])
    #expect(bytes(MQTTCodec.encodeRemainingLength(128)) == [0x80, 0x01])
    #expect(bytes(MQTTCodec.encodeRemainingLength(16_383)) == [0xFF, 0x7F])
    #expect(bytes(MQTTCodec.encodeRemainingLength(16_384)) == [0x80, 0x80, 0x01])
}

@Test func listenTogetherChatConnectBytes() {
    let packet = MQTTPacket.connect(clientID: "c", username: "u", password: "p", keepAlive: 30, cleanSession: true)
    #expect(bytes(MQTTCodec.encode(packet)) == [
        0x10, 0x13,
        0x00, 0x04, 0x4D, 0x51, 0x54, 0x54, 0x04, 0xC2, 0x00, 0x1E,
        0x00, 0x01, 0x63, 0x00, 0x01, 0x75, 0x00, 0x01, 0x70,
    ])
    // No credentials (public fallbacks): only clean session in the flags.
    let anonymous = bytes(MQTTCodec.encode(.connect(clientID: "c", username: nil, password: nil, keepAlive: 30, cleanSession: true)))
    #expect(anonymous[9] == 0x02)
    #expect(anonymous.count == 2 + 10 + 3)
}

@Test func listenTogetherChatPublishAndSubscribeBytes() {
    let publish = MQTTPacket.publish(topic: "a/b", payload: Data("hi".utf8), qos: 1, packetID: 10, retain: false, dup: false)
    #expect(bytes(MQTTCodec.encode(publish)) == [0x32, 0x09, 0x00, 0x03, 0x61, 0x2F, 0x62, 0x00, 0x0A, 0x68, 0x69])
    let qos0 = MQTTPacket.publish(topic: "a/b", payload: Data("hi".utf8), qos: 0, packetID: nil, retain: false, dup: false)
    #expect(bytes(MQTTCodec.encode(qos0)) == [0x30, 0x07, 0x00, 0x03, 0x61, 0x2F, 0x62, 0x68, 0x69])
    #expect(bytes(MQTTCodec.encode(.subscribe(packetID: 1, topic: "a/b", qos: 1))) == [0x82, 0x08, 0x00, 0x01, 0x00, 0x03, 0x61, 0x2F, 0x62, 0x01])
    #expect(bytes(MQTTCodec.encode(.puback(packetID: 258))) == [0x40, 0x02, 0x01, 0x02])
    #expect(bytes(MQTTCodec.encode(.pingreq)) == [0xC0, 0x00])
    #expect(bytes(MQTTCodec.encode(.disconnect)) == [0xE0, 0x00])
}

@Test func listenTogetherChatPacketsRoundTrip() throws {
    let big = Data((0 ..< 300).map { UInt8($0 % 256) })
    let packets: [MQTTPacket] = [
        .connect(clientID: "coda-abc", username: "coda-app", password: "secret", keepAlive: 30, cleanSession: true),
        .connack(sessionPresent: false, returnCode: 0),
        .publish(topic: "coda/lt/v1/abc", payload: big, qos: 1, packetID: 77, retain: false, dup: false),
        .publish(topic: "coda/lt/v1/abc", payload: Data([1, 2, 3]), qos: 0, packetID: nil, retain: false, dup: false),
        .puback(packetID: 77),
        .subscribe(packetID: 5, topic: "coda/lt/v1/abc", qos: 1),
        .suback(packetID: 5, returnCodes: [1]),
        .pingreq, .pingresp, .disconnect,
    ]
    for packet in packets {
        let encoded = MQTTCodec.encode(packet)
        let decoded = try #require(try MQTTCodec.decode(encoded))
        #expect(decoded.packet == packet)
        #expect(decoded.consumed == encoded.count)
    }
}

@Test func listenTogetherChatDecodesBrokerReplies() throws {
    let refused = try #require(try MQTTCodec.decode(Data([0x20, 0x02, 0x00, 0x05])))
    #expect(refused.packet == .connack(sessionPresent: false, returnCode: 5))
    let suback = try #require(try MQTTCodec.decode(Data([0x90, 0x03, 0x00, 0x01, 0x80])))
    #expect(suback.packet == .suback(packetID: 1, returnCodes: [0x80]))
    #expect(try MQTTCodec.decode(Data([0xD0, 0x00]))?.packet == .pingresp)
}

@Test func listenTogetherChatIncompleteAndMalformed() throws {
    #expect(try MQTTCodec.decode(Data()) == nil)
    #expect(try MQTTCodec.decode(Data([0x32])) == nil)
    #expect(try MQTTCodec.decode(Data([0x32, 0x09, 0x00, 0x03])) == nil)
    #expect(try MQTTCodec.decode(Data([0x32, 0x80])) == nil) // length continues
    #expect(throws: MQTTCodecError.self) { try MQTTCodec.decode(Data([0x30, 0xFF, 0xFF, 0xFF, 0xFF, 0x01])) }
    #expect(throws: MQTTCodecError.self) { try MQTTCodec.decode(Data([0x20, 0x01, 0x00])) } // CONNACK too short
    #expect(throws: MQTTCodecError.self) { try MQTTCodec.decode(Data([0xF0, 0x00])) }
}

@Test func listenTogetherChatStreamParserSplitsAndJoinsFrames() throws {
    let first = MQTTCodec.encode(.publish(topic: "t", payload: Data("one".utf8), qos: 1, packetID: 1, retain: false, dup: false))
    let second = MQTTCodec.encode(.pingresp)
    let third = MQTTCodec.encode(.publish(topic: "t", payload: Data(repeating: 7, count: 200), qos: 0, packetID: nil, retain: false, dup: false))
    let stream = first + second + third
    var parser = MQTTStreamParser()
    var got: [MQTTPacket] = []
    // Feed in uneven chunks.
    var index = 0
    for size in [1, 2, 5, 3, 40, 1, 500] where index < stream.count {
        let end = min(index + size, stream.count)
        parser.append(stream.subdata(in: index ..< end))
        index = end
        while let packet = try parser.next() { got.append(packet) }
    }
    #expect(got.count == 3)
    #expect(got[1] == .pingresp)
    #expect(parser.buffer.isEmpty)
}

// MARK: - Room key and topic

@Test func listenTogetherChatTopicIsHashedRoomID() {
    let topic = ListenTogetherChatRoomKey.topic(roomID: "1234567890")
    #expect(topic == "coda/lt/v1/c775e7b757ede630cd0aa1113bd10266")
    #expect(topic.hasPrefix("coda/lt/v1/"))
    #expect(!topic.contains("1234567890"))
}

@Test func listenTogetherChatKeyIsSymmetricAndRoomBound() {
    let a = ListenTogetherChatRoomKey.deriveKey(roomID: "r1", memberIDs: ["100", "200"])
    let b = ListenTogetherChatRoomKey.deriveKey(roomID: "r1", memberIDs: ["200", "100"])
    let otherRoom = ListenTogetherChatRoomKey.deriveKey(roomID: "r2", memberIDs: ["100", "200"])
    let otherMember = ListenTogetherChatRoomKey.deriveKey(roomID: "r1", memberIDs: ["100", "300"])
    #expect(keyBytes(a) == keyBytes(b))
    #expect(keyBytes(a).count == 32)
    #expect(keyBytes(a) != keyBytes(otherRoom))
    #expect(keyBytes(a) != keyBytes(otherMember))
}

// MARK: - Sealing

private func payload(_ text: String = "你好 👋", uid: String = "100") -> ListenTogetherChatPayload {
    ListenTogetherChatPayload(v: 1, id: "m-1", uid: uid, name: "我", ts: 1_800_000_000_000, text: text)
}

@Test func listenTogetherChatSealOpenRoundTrip() throws {
    let mine = ListenTogetherChatRoomKey(roomID: "r1", memberIDs: ["100", "200"])
    let theirs = ListenTogetherChatRoomKey(roomID: "r1", memberIDs: ["200", "100"])
    let sealed = try ListenTogetherChatCodec.seal(payload(), with: mine)
    #expect(sealed.first == 1)
    #expect(!String(decoding: sealed, as: UTF8.self).contains("你好"))
    #expect(try ListenTogetherChatCodec.open(sealed, with: theirs) == payload())
    // Fresh nonce every time.
    #expect(try ListenTogetherChatCodec.seal(payload(), with: mine) != sealed)
}

@Test func listenTogetherChatOpenRejectsForeignOrTampered() throws {
    let room = ListenTogetherChatRoomKey(roomID: "r1", memberIDs: ["100", "200"])
    let sealed = try ListenTogetherChatCodec.seal(payload(), with: room)
    let outsider = ListenTogetherChatRoomKey(roomID: "r1", memberIDs: ["100", "999"])
    #expect(throws: (any Error).self) { try ListenTogetherChatCodec.open(sealed, with: outsider) }
    var tampered = sealed
    tampered[tampered.count - 1] ^= 0x01
    #expect(throws: (any Error).self) { try ListenTogetherChatCodec.open(tampered, with: room) }
    var wrongVersion = sealed
    wrongVersion[0] = 9
    #expect(throws: ListenTogetherChatCodecError.badEnvelope) { try ListenTogetherChatCodec.open(wrongVersion, with: room) }
    #expect(throws: ListenTogetherChatCodecError.badEnvelope) { try ListenTogetherChatCodec.open(Data([1, 2, 3]), with: room) }
}

@Test func listenTogetherChatOpenRejectsInvalidPayloads() throws {
    let room = ListenTogetherChatRoomKey(roomID: "r1", memberIDs: ["100", "200"])
    let long = try ListenTogetherChatCodec.seal(payload(String(repeating: "a", count: 501)), with: room)
    #expect(throws: ListenTogetherChatCodecError.invalid) { try ListenTogetherChatCodec.open(long, with: room) }
    let blank = try ListenTogetherChatCodec.seal(payload("   \n"), with: room)
    #expect(throws: ListenTogetherChatCodecError.invalid) { try ListenTogetherChatCodec.open(blank, with: room) }
    var future = payload()
    future.v = 2
    let v2 = try ListenTogetherChatCodec.seal(future, with: room)
    #expect(throws: ListenTogetherChatCodecError.badVersion) { try ListenTogetherChatCodec.open(v2, with: room) }
    let max = try ListenTogetherChatCodec.seal(payload(String(repeating: "字", count: 500)), with: room)
    #expect(try ListenTogetherChatCodec.open(max, with: room).text.count == 500)
}

@Test func listenTogetherChatCleanText() {
    #expect(ListenTogetherChatCodec.clean("  hi \n") == "hi")
    #expect(ListenTogetherChatCodec.clean(" \n\t ") == nil)
    #expect(ListenTogetherChatCodec.clean(String(repeating: "x", count: 600))?.count == 500)
}

// MARK: - Gating

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private func gate(_ change: (inout ListenTogetherChatGate) -> Void = { _ in }) -> ListenTogetherChatGate {
    var gate = ListenTogetherChatGate(neteaseActive: true, signedIn: true, roomID: "r1", selfID: "200",
                                      friendID: "100", sessionLive: true, backgroundSince: nil)
    change(&gate)
    return gate
}

@Test func listenTogetherChatGateWantsRoomAndFriend() {
    let target = gate().target(now: now)
    #expect(target == ListenTogetherChatGate.Target(roomID: "r1", selfID: "200", friendID: "100"))
    #expect(target?.memberIDs == ["100", "200"])
    // Each condition alone turns the chat off (closures kept outside #expect).
    let blocked: [ListenTogetherChatGate] = [
        gate { $0.neteaseActive = false }, // 汽水 or another platform
        gate { $0.signedIn = false },
        gate { $0.roomID = nil },
        gate { $0.roomID = "" },
        gate { $0.friendID = nil },        // waiting for the friend
        gate { $0.friendID = "200" },
        gate { $0.selfID = nil },
        gate { $0.sessionLive = false },
    ]
    let targets = blocked.map { $0.target(now: now) }
    #expect(targets.allSatisfy { $0 == nil })
}

@Test func listenTogetherChatGateBackgroundGrace() {
    let thirty = gate { $0.backgroundSince = now.addingTimeInterval(-30) }
    let sixty = gate { $0.backgroundSince = now.addingTimeInterval(-60) }
    let over = gate { $0.backgroundSince = now.addingTimeInterval(-61) }
    let results = [thirty, sixty, over].map { $0.target(now: now) != nil }
    #expect(results == [true, true, false])
}

// MARK: - Limits and log

@Test func listenTogetherChatRateLimit() {
    var limit = ListenTogetherChatRateLimit()
    let first = limit.take(at: now)
    let tooSoon = limit.take(at: now.addingTimeInterval(0.3))
    let later = limit.take(at: now.addingTimeInterval(0.5))
    #expect(first)
    #expect(!tooSoon)
    #expect(later)
    #expect(!limit.allows(at: now.addingTimeInterval(0.9)))
    #expect(limit.allows(at: now.addingTimeInterval(1.0)))
}

@Test func listenTogetherChatBackoffSteps() {
    #expect((0 ... 8).map(ListenTogetherChatBackoff.delay(afterFailures:)) == [0, 2, 4, 8, 16, 30, 60, 60, 60])
}

private func message(_ id: String, mine: Bool = false, state: ListenTogetherChatMessage.State = .sent) -> ListenTogetherChatMessage {
    ListenTogetherChatMessage(id: id, senderID: mine ? "200" : "100", senderName: "x", text: "t", date: now, isMine: mine, state: state)
}

@Test func listenTogetherChatLogDedupesAndCaps() {
    var log = ListenTogetherChatLog()
    let added = log.append(message("a"))
    let again = log.append(message("a"))
    #expect(added)
    #expect(!again)
    #expect(log.messages.count == 1)
    for i in 0 ..< ListenTogetherChatLog.limit + 10 { log.append(message("m\(i)")) }
    #expect(log.messages.count == ListenTogetherChatLog.limit)
    #expect(log.contains("a")) // still deduped after it scrolled away
    log.removeAll()
    #expect(log.messages.isEmpty)
    #expect(!log.contains("a"))
}

@Test func listenTogetherChatLogStates() {
    var log = ListenTogetherChatLog()
    log.append(message("s", mine: true, state: .sending))
    log.setState(.sent, for: "s")       // echo from the broker
    log.setState(.failed, for: "s")     // a late PUBACK timeout does not undo it
    #expect(log.messages.first?.state == .sent)
    log.append(message("f", mine: true, state: .sending))
    log.setState(.failed, for: "f")
    #expect(log.messages.last?.state == .failed)
    log.setState(.sending, for: "f")
    #expect(log.messages.last?.state == .sending)
}

// MARK: - Build 122: events, quotes, typing, bubbles

@Test func listenTogetherChatEventsSealAndOpenWithoutText() throws {
    let room = ListenTogetherChatRoomKey(roomID: "r1", memberIDs: ["100", "200"])
    for kind in [ListenTogetherChatKind.typing, .typingStop, .heart] {
        let event = ListenTogetherChatPayload.event(kind, id: "e-\(kind.rawValue)", uid: "100", name: "我", ts: 1_800_000_000_000)
        #expect(event.text.isEmpty)
        #expect(event.kind == kind.rawValue)
        let opened = try ListenTogetherChatCodec.open(try ListenTogetherChatCodec.seal(event, with: room), with: room)
        #expect(opened == event)
        #expect(opened.resolvedKind == kind)
        #expect(opened.resolvedKind?.isMessage == false)
    }
    // Wire names are part of the protocol between phones.
    #expect(ListenTogetherChatKind.typing.rawValue == "typing")
    #expect(ListenTogetherChatKind.typingStop.rawValue == "typing.stop")
    #expect(ListenTogetherChatKind.heart.rawValue == "heart")
    #expect(ListenTogetherChatKind.lyric.rawValue == "lyric")
}

@Test func listenTogetherChatEventJSONShape() throws {
    let event = ListenTogetherChatPayload.event(.heart, id: "e1", uid: "100", name: "n", ts: 5)
    let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
    #expect(json["kind"] as? String == "heart")
    #expect(json["text"] as? String == "")
    #expect(json["song"] == nil)
    #expect(json["v"] as? Int == 1)
}

@Test func listenTogetherChatBuild121PayloadReadsAsText() throws {
    // A build 121 message has no "kind": it is a text message.
    let old = Data(#"{"v":1,"id":"m1","uid":"100","name":"a","ts":1,"text":"hi"}"#.utf8)
    let decoded = try JSONDecoder().decode(ListenTogetherChatPayload.self, from: old)
    #expect(decoded.kind == nil)
    #expect(decoded.resolvedKind == .text)
    #expect(decoded.resolvedKind?.isMessage == true)
    #expect(payload().resolvedKind == .text)
}

@Test func listenTogetherChatRejectsBadEvents() throws {
    let room = ListenTogetherChatRoomKey(roomID: "r1", memberIDs: ["100", "200"])
    // A message kind still needs text.
    var emptyLyric = payload("  ")
    emptyLyric.kind = "lyric"
    let sealedEmptyLyric = try ListenTogetherChatCodec.seal(emptyLyric, with: room)
    #expect(throws: ListenTogetherChatCodecError.invalid) { try ListenTogetherChatCodec.open(sealedEmptyLyric, with: room) }
    // Unknown kinds from a future build are dropped.
    var unknown = payload()
    unknown.kind = "sticker"
    let sealedUnknown = try ListenTogetherChatCodec.seal(unknown, with: room)
    #expect(throws: ListenTogetherChatCodecError.invalid) { try ListenTogetherChatCodec.open(sealedUnknown, with: room) }
    // Events still need an id and a sender.
    let noID = ListenTogetherChatPayload.event(.typing, id: "", uid: "100", name: "", ts: 1)
    let sealedNoID = try ListenTogetherChatCodec.seal(noID, with: room)
    #expect(throws: ListenTogetherChatCodecError.invalid) { try ListenTogetherChatCodec.open(sealedNoID, with: room) }
    // Another room's key cannot open an event either.
    let heart = try ListenTogetherChatCodec.seal(.event(.heart, uid: "100", name: "", ts: 1), with: room)
    let other = ListenTogetherChatRoomKey(roomID: "r2", memberIDs: ["100", "200"])
    #expect(throws: (any Error).self) { try ListenTogetherChatCodec.open(heart, with: other) }
}

@Test func listenTogetherChatLyricQuoteRoundTrip() throws {
    let room = ListenTogetherChatRoomKey(roomID: "r1", memberIDs: ["100", "200"])
    var quote = payload("사귈래 나랑 사귈래")
    quote.kind = ListenTogetherChatKind.lyric.rawValue
    quote.song = "나랑 사귈래"
    let opened = try ListenTogetherChatCodec.open(try ListenTogetherChatCodec.seal(quote, with: room), with: room)
    #expect(opened.resolvedKind == .lyric)
    #expect(opened.resolvedKind?.isMessage == true)
    #expect(opened.song == "나랑 사귈래")
    #expect(opened.text == "사귈래 나랑 사귈래")
}

@Test func listenTogetherChatBubbleDuration() {
    // ≈ 4 s + 0.15 s per character, clamped to 5–10 s.
    #expect(ListenTogetherBubbleTiming.duration(for: "") == 5)
    #expect(ListenTogetherBubbleTiming.duration(for: "hi") == 5)
    #expect(abs(ListenTogetherBubbleTiming.duration(for: String(repeating: "字", count: 10)) - 5.5) < 0.0001)
    #expect(abs(ListenTogetherBubbleTiming.duration(for: String(repeating: "a", count: 20)) - 7) < 0.0001)
    #expect(ListenTogetherBubbleTiming.duration(for: String(repeating: "a", count: 40)) == 10)
    #expect(ListenTogetherBubbleTiming.duration(for: String(repeating: "a", count: 500)) == 10)
    let bubble = ListenTogetherChatBubble(id: "b", text: String(repeating: "a", count: 20), isLyric: false, shownAt: now)
    let visibility = [6.9, 7.01].map { bubble.isVisible(at: now.addingTimeInterval($0)) }
    #expect(visibility == [true, false])
}

@Test func listenTogetherChatTypingThrottle() {
    var throttle = ListenTogetherTypingThrottle()
    let steps: [ListenTogetherChatKind?] = [
        throttle.update(draftIsEmpty: false, at: now),                          // first keystroke
        throttle.update(draftIsEmpty: false, at: now.addingTimeInterval(1.0)),  // too soon
        throttle.update(draftIsEmpty: false, at: now.addingTimeInterval(1.99)),
        throttle.update(draftIsEmpty: false, at: now.addingTimeInterval(2.0)),  // 2 s later
        throttle.update(draftIsEmpty: true, at: now.addingTimeInterval(2.5)),   // cleared
        throttle.update(draftIsEmpty: true, at: now.addingTimeInterval(2.6)),   // still empty
        throttle.update(draftIsEmpty: false, at: now.addingTimeInterval(2.7)),  // typing again at once
    ]
    #expect(steps == [.typing, nil, nil, .typing, .typingStop, nil, .typing])
    // Sent: one stop, then nothing until typing starts again.
    let afterSend = [throttle.stop(), throttle.stop()]
    #expect(afterSend == [.typingStop, nil])
}

@Test func listenTogetherChatTypingIndicatorTimesOut() {
    var indicator = ListenTogetherTypingIndicator()
    #expect(!indicator.isTyping(at: now))
    indicator.typing(at: now)
    let states = [0, 2.9, 3.0, 10].map { indicator.isTyping(at: now.addingTimeInterval($0)) }
    #expect(states == [true, true, false, false])
    #expect(abs((indicator.remaining(at: now.addingTimeInterval(1)) ?? 0) - 2) < 0.0001)
    // A newer typing event extends it; a stop (or a message) ends it at once.
    indicator.typing(at: now.addingTimeInterval(2.5))
    #expect(indicator.isTyping(at: now.addingTimeInterval(5)))
    indicator.stop()
    #expect(!indicator.isTyping(at: now.addingTimeInterval(2.6)))
    #expect(indicator.remaining(at: now) == nil)
}

@Test func listenTogetherChatHeartRateLimitOnePerSecond() {
    var limit = ListenTogetherChatRateLimit(minimumInterval: 1)
    let taps = [0, 0.4, 0.99, 1.0, 1.5, 2.1].map { limit.take(at: now.addingTimeInterval($0)) }
    #expect(taps == [true, false, false, true, false, true])
}

@Test func listenTogetherChatEventsNeverCountAsMessages() {
    let messageKinds = ListenTogetherChatKind.allCases.filter(\.isMessage)
    #expect(Set(messageKinds) == [.text, .lyric])
}

@Test func listenTogetherChatGateNeedsEverythingForEvents() {
    // Typing / hearts ride the same connection, so the same gate applies:
    // NetEase + signed in + in a room + friend present, foreground (or < 60 s background).
    #expect(gate().target(now: now) != nil)
    let blocked = [
        gate { $0.neteaseActive = false },
        gate { $0.signedIn = false },
        gate { $0.roomID = nil },
        gate { $0.friendID = nil },
        gate { $0.sessionLive = false },
        gate { $0.backgroundSince = now.addingTimeInterval(-120) },
    ].map { $0.target(now: now) }
    #expect(blocked.allSatisfy { $0 == nil })
}

@Test func listenTogetherChatLogKeepsLyricFlag() {
    var log = ListenTogetherChatLog()
    log.append(ListenTogetherChatMessage(id: "q", senderID: "100", senderName: "a", text: "line", date: now,
                                         isMine: false, state: .sent, isLyric: true, song: "s"))
    #expect(log.messages.first?.isLyric == true)
    #expect(log.messages.first?.song == "s")
}
