import Foundation
import Testing
@testable import CodaCore

private let me = "100"
private let friend = "200"
private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func command(_ type: String = "GOTO", song: String, ms: Int = 0, playing: Bool = true,
                     from user: String = friend, seq: Int = 1, server: Int = 1) -> ListenTogetherCommand {
    ListenTogetherCommand(type: type, targetSongId: song, formerSongId: "", progressMs: ms, isPlaying: playing,
                          userId: user, clientSeq: seq, serverSeq: server, serverTimeMs: nil)
}

private func snapshot(_ ids: [String], _ command: ListenTogetherCommand?, random: [String] = [],
                      mode: String = "ORDER_LOOP", versions: [String: Int] = [:]) -> ListenTogetherSnapshot {
    ListenTogetherSnapshot(displayIds: ids, randomIds: random, playMode: mode, versions: versions, command: command)
}

private func local(_ song: String?, playing: Bool = true, ms: Int = 0, queue: [String] = []) -> ListenTogetherLocalState {
    ListenTogetherLocalState(songId: song, isPlaying: playing, positionMs: ms, queueIds: queue)
}

/// A tuning with no latency guess, so positions are exact in assertions.
private var exact: ListenTogetherSyncEngine.Tuning {
    var tuning = ListenTogetherSyncEngine.Tuning()
    tuning.observationLatency = 0
    return tuning
}

@Suite("一起听 invite links")
struct ListenTogetherInviteTests {
    @Test func parsesShareLinkInsideText() {
        let text = "我正在和你一起听，快来！https://st.music.163.com/listen-together/share/?songId=1372188635&roomId=abc123&inviterId=987654 （来自网易云音乐）"
        #expect(ListenTogetherInvite.parse(text) == ListenTogetherInvite(roomId: "abc123", inviterId: "987654", songId: "1372188635"))
    }

    @Test func parsesMultishareAndEscapes() {
        let text = "https://st.music.163.com/listen-together/multishare/index.html?roomId=r-9_X&amp;inviterUid=42"
        #expect(ListenTogetherInvite.parse(text) == ListenTogetherInvite(roomId: "r-9_X", inviterId: "42", songId: nil))
        let encoded = "https://example.com/?u=https%3A%2F%2Fst.music.163.com%2Flisten-together%2Fshare%2F%3FroomId%3Dzz1%26inviterId%3D5"
        #expect(ListenTogetherInvite.parse(encoded)?.roomId == "zz1")
    }

    @Test func rejectsIncompleteOrUnsafe() {
        #expect(ListenTogetherInvite.parse("roomId=abc") == nil)
        #expect(ListenTogetherInvite.parse("roomId=a%20b&inviterId=1") == nil)
        #expect(ListenTogetherInvite.parse("roomId=abc&inviterId=0x1") == nil)
        #expect(ListenTogetherInvite.parse("") == nil)
    }

    @Test func buildsShareURLThatParsesBack() throws {
        let url = try #require(ListenTogetherInvite.shareURL(roomId: "room1", inviterId: "100", songId: "33"))
        #expect(url.host == "st.music.163.com")
        #expect(ListenTogetherInvite.parse(url.absoluteString) == ListenTogetherInvite(roomId: "room1", inviterId: "100", songId: "33"))
    }

    @Test func findsShortLinks() {
        let links = ListenTogetherInvite.shortLinks(in: "一起听 http://163cn.tv/AbCd 点击加入")
        #expect(links.map(\.host) == ["163cn.tv"])
    }
}

@Suite("一起听 sync state machine")
struct ListenTogetherSyncTests {
    @Test func creatorWithMusicPublishesFirst() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: true, tuning: exact)
        let actions = engine.ingest(snapshot([], nil), local: local("1", queue: ["1", "2"]), now: t0)
        #expect(actions == [.publishLocalState])
    }

    @Test func guestAdoptsRoomOnJoin() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        let actions = engine.ingest(snapshot(["1", "2", "3"], command(song: "2", ms: 30_000)),
                                    local: local("9", queue: ["9"]), now: t0)
        #expect(actions == [.replaceQueue(ids: ["1", "2", "3"], startAt: "2", positionMs: 30_000, play: true)])
    }

    @Test func guestJoiningEmptyRoomWaits() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        let r1 = engine.ingest(snapshot([], nil), local: local("9", queue: ["9"]), now: t0)
        #expect(r1.isEmpty)
        // The host then publishes: follow it.
        let actions = engine.ingest(snapshot(["1", "2"], command(song: "1", ms: 0)), local: local("9", queue: ["9"]),
                                    now: t0.addingTimeInterval(5))
        #expect(actions == [.replaceQueue(ids: ["1", "2"], startAt: "1", positionMs: 0, play: true)])
    }

    @Test func remotePauseAndPlay() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1"], command(song: "1", ms: 0, seq: 1, server: 1)), local: local(nil), now: t0)
        let paused = engine.ingest(snapshot(["1"], command("PAUSE", song: "1", ms: 10_000, playing: false, seq: 2, server: 2)),
                                   local: local("1", ms: 10_200, queue: ["1"]), now: t0.addingTimeInterval(10))
        #expect(paused == [.setPlaying(false)])
        let resumed = engine.ingest(snapshot(["1"], command("PLAY", song: "1", ms: 10_000, playing: true, seq: 3, server: 3)),
                                    local: local("1", playing: false, ms: 10_200, queue: ["1"]), now: t0.addingTimeInterval(20))
        #expect(resumed == [.setPlaying(true)])
    }

    @Test func remoteSeekBeyondToleranceSeeks() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1"], command(song: "1", seq: 1, server: 1)), local: local(nil), now: t0)
        let actions = engine.ingest(snapshot(["1"], command("PROGRESS", song: "1", ms: 90_000, seq: 2, server: 2)),
                                    local: local("1", ms: 12_000, queue: ["1"]), now: t0.addingTimeInterval(12))
        #expect(actions == [.seek(positionMs: 90_000)])
    }

    @Test func smallDriftOnPlayIsLeftAlone() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1"], command(song: "1", seq: 1, server: 1)), local: local(nil), now: t0)
        let actions = engine.ingest(snapshot(["1"], command("PLAY", song: "1", ms: 20_000, seq: 2, server: 2)),
                                    local: local("1", ms: 20_600, queue: ["1"]), now: t0.addingTimeInterval(20))
        #expect(actions.isEmpty)
    }

    @Test func remoteSongChangeJumpsWithinQueue() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1", "2"], command(song: "1", seq: 1, server: 1)), local: local(nil), now: t0)
        let actions = engine.ingest(snapshot(["1", "2"], command("NEXT", song: "2", seq: 2, server: 2)),
                                    local: local("1", ms: 50_000, queue: ["1", "2"]), now: t0.addingTimeInterval(50))
        #expect(actions == [.jump(songId: "2", positionMs: 0, play: true)])
    }

    @Test func remoteSongOutsideBothQueuesLoadsIt() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1"], command(song: "1", seq: 1, server: 1)), local: local(nil), now: t0)
        let actions = engine.ingest(snapshot(["1"], command(song: "77", seq: 2, server: 2)),
                                    local: local("1", queue: ["1"]), now: t0.addingTimeInterval(3))
        #expect(actions == [.loadSong(songId: "77", positionMs: 0, play: true)])
    }

    @Test func remoteQueueChangeKeepsCurrentSong() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1", "2"], command(song: "2", seq: 1, server: 1)), local: local(nil), now: t0)
        let actions = engine.ingest(snapshot(["5", "2", "6"], command(song: "2", seq: 1, server: 1)),
                                    local: local("2", ms: 42_000, queue: ["1", "2"]), now: t0.addingTimeInterval(42))
        #expect(actions == [.replaceQueue(ids: ["5", "2", "6"], startAt: "2", positionMs: 42_000, play: true)])
    }

    @Test func shuffleModeUsesRandomList() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        let actions = engine.ingest(snapshot(["1", "2", "3"], command(song: "3"), random: ["3", "1", "2"], mode: "RANDOM"),
                                    local: local(nil), now: t0)
        #expect(actions == [.replaceQueue(ids: ["3", "1", "2"], startAt: "3", positionMs: 0, play: true)])
    }

    @Test func ownCommandsAreNotFollowed() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: true, tuning: exact)
        _ = engine.ingest(snapshot([], nil), local: local("1", queue: ["1"]), now: t0)
        let actions = engine.ingest(snapshot(["1"], command("PAUSE", song: "1", ms: 5_000, playing: false, from: me, seq: 7, server: 3)),
                                    local: local("1", ms: 9_000, queue: ["1"]), now: t0.addingTimeInterval(9))
        #expect(actions.isEmpty)
        // …and the counter stays ahead of what the room saw from this side.
        let r2 = engine.nextClientSeq()
        #expect(r2 == 8)
    }

    @Test func versionStaysAheadOfRoom() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: true, tuning: exact)
        _ = engine.ingest(snapshot(["1"], nil, versions: [me: 12, friend: 40]), local: local("1", queue: ["1"]), now: t0)
        let r3 = engine.nextPlaylistVersion()
        #expect(r3 == 13)
    }

    @Test func appliedRemoteChangesAreNotEchoed() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1", "2"], command(song: "1", seq: 1, server: 1)), local: local(nil), now: t0)
        _ = engine.ingest(snapshot(["1", "2"], command("NEXT", song: "2", seq: 2, server: 2)),
                          local: local("1", queue: ["1", "2"]), now: t0.addingTimeInterval(5))
        let soon = t0.addingTimeInterval(5.5)
        #expect(!engine.shouldReport(.songChanged(from: "1", to: "2"), now: soon))
        #expect(!engine.shouldReport(.play(songId: "2"), now: soon))
        #expect(!engine.shouldReport(.seek(songId: "2", positionMs: 0), now: soon))
        #expect(!engine.shouldReport(.queueChanged(ids: ["1", "2"]), now: soon))
        // The user pausing during the echo window is a real change.
        #expect(engine.shouldReport(.pause(songId: "2"), now: soon))
        // A user seek after the window is reported.
        #expect(engine.shouldReport(.seek(songId: "2", positionMs: 60_000), now: t0.addingTimeInterval(9)))
    }

    @Test func repeatedStateIsNotReportedTwice() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: true, tuning: exact)
        #expect(engine.shouldReport(.songChanged(from: nil, to: "1"), now: t0))
        engine.didReport(songId: "1", isPlaying: true)
        #expect(!engine.shouldReport(.play(songId: "1"), now: t0.addingTimeInterval(1)))
        #expect(engine.shouldReport(.pause(songId: "1"), now: t0.addingTimeInterval(2)))
        engine.didReportQueue(["1", "2"])
        #expect(!engine.shouldReport(.queueChanged(ids: ["1", "2"]), now: t0.addingTimeInterval(3)))
        #expect(engine.shouldReport(.queueChanged(ids: ["1", "2", "3"]), now: t0.addingTimeInterval(3)))
        engine.forgetReported()
        #expect(engine.shouldReport(.play(songId: "1"), now: t0.addingTimeInterval(4)))
    }

    @Test func ownQueueEchoIsIgnored() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: true, tuning: exact)
        _ = engine.ingest(snapshot([], nil), local: local("1", queue: ["1", "2"]), now: t0)
        engine.didReportQueue(["1", "2", "3"])
        let actions = engine.ingest(snapshot(["1", "2", "3"], nil), local: local("1", queue: ["1", "2"]), now: t0.addingTimeInterval(1))
        #expect(actions.isEmpty)
    }

    @Test func periodicDriftCorrection() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        let start = command(song: "1", ms: 0, seq: 1, server: 1)
        _ = engine.ingest(snapshot(["1"], start), local: local(nil), now: t0)
        // 20 s later the follower is 3 s behind (it buffered): seek to the room's clock.
        let actions = engine.ingest(snapshot(["1"], start), local: local("1", ms: 17_000, queue: ["1"]), now: t0.addingTimeInterval(20))
        #expect(actions == [.seek(positionMs: 20_000)])
        // Within the cooldown nothing more happens, and the seek it caused is no echo to report.
        let r4 = engine.ingest(snapshot(["1"], start), local: local("1", ms: 18_000, queue: ["1"]), now: t0.addingTimeInterval(21))
        #expect(r4.isEmpty)
        #expect(!engine.shouldReport(.seek(songId: "1", positionMs: 20_000), now: t0.addingTimeInterval(20.5)))
        // Within tolerance nothing happens either.
        let r5 = engine.ingest(snapshot(["1"], start), local: local("1", ms: 29_400, queue: ["1"]), now: t0.addingTimeInterval(30))
        #expect(r5.isEmpty)
    }

    @Test func driftIsNotCorrectedAfterLeading() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        let start = command(song: "1", ms: 0, seq: 1, server: 1)
        _ = engine.ingest(snapshot(["1"], start), local: local(nil), now: t0)
        engine.didReport(songId: "1", isPlaying: true)
        let r6 = engine.ingest(snapshot(["1"], start), local: local("1", ms: 2_000, queue: ["1"]), now: t0.addingTimeInterval(30))
        #expect(r6.isEmpty)
    }

    @Test func fullResyncAfterForeground() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        let cmd = command(song: "2", ms: 10_000, playing: false, seq: 1, server: 1)
        _ = engine.ingest(snapshot(["1", "2"], cmd), local: local(nil), now: t0)
        engine.needsFullResync = true
        let actions = engine.ingest(snapshot(["1", "2"], cmd), local: local("1", playing: true, ms: 0, queue: ["1", "2"]),
                                    now: t0.addingTimeInterval(100))
        #expect(actions == [.jump(songId: "2", positionMs: 10_000, play: false)])
    }

    @Test func playingCommandPositionAdvancesWithTime() {
        let cmd = command(song: "1", ms: 5_000)
        #expect(ListenTogetherSyncEngine.position(of: cmd, seenAt: t0, now: t0.addingTimeInterval(2), latency: 0.5) == 7_500)
        var paused = cmd
        paused.isPlaying = false
        #expect(ListenTogetherSyncEngine.position(of: paused, seenAt: t0, now: t0.addingTimeInterval(60), latency: 0.5) == 5_000)
        var stamped = cmd
        stamped.serverTimeMs = Int64((t0.timeIntervalSince1970 - 1.25) * 1000)
        #expect(ListenTogetherSyncEngine.position(of: stamped, seenAt: t0, now: t0, latency: 0.5) == 6_250)
    }

    @Test func resyncKeepsOwnStaleCommand() {
        // This side led (GOTO at 0 s, 3 minutes ago) and still plays that song: no rewind.
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: true, tuning: exact)
        let own = command(song: "1", ms: 0, from: me, seq: 1, server: 1)
        _ = engine.ingest(snapshot([], nil), local: local("1", queue: ["1"]), now: t0)
        engine.needsFullResync = true
        let actions = engine.ingest(snapshot(["1"], own), local: local("1", ms: 180_000, queue: ["1"]), now: t0.addingTimeInterval(180))
        #expect(actions.isEmpty)
    }

    @Test func resyncExtrapolatesFromFirstSighting() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        let cmd = command(song: "1", ms: 10_000, seq: 1, server: 1)
        _ = engine.ingest(snapshot(["1"], cmd), local: local(nil), now: t0)
        engine.needsFullResync = true
        // Back from the background 60 s later, 5 s behind: seek to 70 s, not to 10 s.
        let actions = engine.ingest(snapshot(["1"], cmd), local: local("1", ms: 65_000, queue: ["1"]), now: t0.addingTimeInterval(60))
        #expect(actions == [.seek(positionMs: 70_000)])
    }

    @Test func partiallyLoadedQueueIsNotReportedBack() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1", "2", "3"], command(song: "1")), local: local(nil), now: t0)
        // Song 2 could not be loaded here; the local queue is 1, 3.
        engine.didApplyQueue(["1", "3"])
        #expect(!engine.shouldReport(.queueChanged(ids: ["1", "3"]), now: t0.addingTimeInterval(10)))
        // …and the unchanged room does not make it reload the queue.
        let r = engine.ingest(snapshot(["1", "2", "3"], command(song: "1")), local: local("1", ms: 10_000, queue: ["1", "3"]), now: t0.addingTimeInterval(10))
        #expect(r.isEmpty)
    }
}
