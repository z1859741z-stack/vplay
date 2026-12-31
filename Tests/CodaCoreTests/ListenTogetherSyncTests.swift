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

    // MARK: 1.2.1 sync fixes (build 118)

    @Test func partnerCommandIsFollowedWhenOwnServerSeqIsHigher() {
        // Our own report shows in the room at serverSeq 50; the friend's newer
        // command arrives with serverSeq 14 (another counter): it is followed.
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: true, tuning: exact)
        _ = engine.ingest(snapshot([], nil), local: local("1", queue: ["1", "2"]), now: t0)
        _ = engine.ingest(snapshot(["1", "2"], command(song: "1", from: me, seq: 9, server: 50)),
                          local: local("1", queue: ["1", "2"]), now: t0.addingTimeInterval(1))
        let actions = engine.ingest(snapshot(["1", "2"], command("NEXT", song: "2", seq: 3, server: 14)),
                                    local: local("1", ms: 2_000, queue: ["1", "2"]), now: t0.addingTimeInterval(2))
        #expect(actions == [.jump(songId: "2", positionMs: 0, play: true)])
        #expect(engine.staleStreak == 0)
    }

    @Test func staleCopyOfAnOldPartnerCommandNeverRewinds() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        let first = command(song: "1", seq: 4, server: 20)
        _ = engine.ingest(snapshot(["1", "2"], first), local: local(nil), now: t0)
        let next = command("NEXT", song: "2", seq: 5, server: 21)
        #expect(engine.ingest(snapshot(["1", "2"], next), local: local("1", ms: 60_000, queue: ["1", "2"]),
                              now: t0.addingTimeInterval(60)) == [.jump(songId: "2", positionMs: 0, play: true)])
        // The server hands out the old room state again, for a long time (seen for 2 min in a real log).
        for second in 1...10 {
            let r = engine.ingest(snapshot(["1", "2", "9"], first), local: local("2", ms: second * 1_000, queue: ["1", "2"]),
                                  now: t0.addingTimeInterval(60 + Double(second)))
            #expect(r.isEmpty)
        }
        #expect(engine.staleStreak == 10)
        // Fresh again: a new command is followed at once.
        let after = engine.ingest(snapshot(["1", "2"], command("PROGRESS", song: "2", ms: 40_000, seq: 6, server: 22)),
                                  local: local("2", ms: 11_000, queue: ["1", "2"]), now: t0.addingTimeInterval(71))
        #expect(after == [.seek(positionMs: 40_000)])
        #expect(engine.staleStreak == 0)
    }

    @Test func olderNeverSeenCommandIsTakenOnceItPersists() {
        // The friend's app restarted its counter: clientSeq 1 after 10.
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1", "2"], command(song: "1", seq: 10, server: 30)), local: local(nil), now: t0)
        let restarted = command(song: "2", seq: 1, server: 2)
        let r1 = engine.ingest(snapshot(["1", "2"], restarted), local: local("1", ms: 5_000, queue: ["1", "2"]), now: t0.addingTimeInterval(5))
        let r2 = engine.ingest(snapshot(["1", "2"], restarted), local: local("1", ms: 5_300, queue: ["1", "2"]), now: t0.addingTimeInterval(5.3))
        #expect(r1.isEmpty && r2.isEmpty)
        let r3 = engine.ingest(snapshot(["1", "2"], restarted), local: local("1", ms: 5_600, queue: ["1", "2"]), now: t0.addingTimeInterval(5.6))
        #expect(r3 == [.jump(songId: "2", positionMs: 0, play: true)])
    }

    @Test func pluginStaleHintSkipsThePoll() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1", "2"], command(song: "1", seq: 1, server: 1)), local: local(nil), now: t0)
        let flagged = engine.ingest(snapshot(["7"], command(song: "7", seq: 2, server: 2)),
                                    local: local("1", ms: 3_000, queue: ["1", "2"]), now: t0.addingTimeInterval(3), staleHint: true)
        #expect(flagged.isEmpty)
        #expect(engine.staleStreak == 1)
    }

    @Test func goToIsCompensatedFromTheServerStampWithClockOffset() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        _ = engine.ingest(snapshot(["1", "2"], command(song: "1", seq: 1, server: 1)), local: local(nil), now: t0)
        // The server clock runs 5 s ahead of this device; the friend's GOTO was
        // stamped 20 s ago by the server's clock (replica lag): start at 20 s, not 0.
        engine.clockOffsetMs = 5_000
        let now = t0.addingTimeInterval(30)
        var goTo = command("GOTO", song: "2", ms: 0, seq: 2, server: 2)
        goTo.serverTimeMs = Int64((now.timeIntervalSince1970 + 5 - 20) * 1000)
        let actions = engine.ingest(snapshot(["1", "2"], goTo), local: local("1", ms: 30_000, queue: ["1", "2"]), now: now)
        #expect(actions == [.jump(songId: "2", positionMs: 20_000, play: true)])
        #expect(engine.lastObservation?.stamped == true)
        #expect(engine.lastObservation?.ageMs == 20_000)
    }

    @Test func stampOlderThanFifteenSecondsIsStillUsed() {
        let now = t0
        var cmd = command(song: "1", ms: 1_000)
        cmd.serverTimeMs = Int64((now.timeIntervalSince1970 - 25) * 1000)
        #expect(ListenTogetherSyncEngine.position(of: cmd, seenAt: now, now: now, latency: 0.5) == 26_000)
        // A stamp far away is not a send time: fall back to the poll estimate.
        cmd.serverTimeMs = Int64((now.timeIntervalSince1970 - 3_600) * 1000)
        #expect(ListenTogetherSyncEngine.position(of: cmd, seenAt: now, now: now, latency: 0.5) == 1_500)
    }

    @Test func unstampedCommandUsesObservationLatency() {
        var tuning = exact
        tuning.observationLatency = 0.55
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: tuning)
        _ = engine.ingest(snapshot(["1", "2"], command(song: "1", seq: 1, server: 1)), local: local(nil), now: t0)
        let actions = engine.ingest(snapshot(["1", "2"], command("NEXT", song: "2", seq: 2, server: 2)),
                                    local: local("1", ms: 9_000, queue: ["1", "2"]), now: t0.addingTimeInterval(9))
        #expect(actions == [.jump(songId: "2", positionMs: 550, play: true)])
        #expect(engine.lastObservation?.stamped == false)
    }

    @Test func smallDriftNeedsTwoReadingsLargeDriftIsImmediate() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        let start = command(song: "1", ms: 0, seq: 1, server: 1)
        _ = engine.ingest(snapshot(["1"], start), local: local(nil), now: t0)
        // 0.7 s behind once: nothing; still 0.7 s behind a second later: seek.
        let a = engine.ingest(snapshot(["1"], start), local: local("1", ms: 9_300, queue: ["1"]), now: t0.addingTimeInterval(10))
        #expect(a.isEmpty)
        let b = engine.ingest(snapshot(["1"], start), local: local("1", ms: 10_300, queue: ["1"]), now: t0.addingTimeInterval(11))
        #expect(b == [.seek(positionMs: 11_000)])
        // Right after the seek (cooldown, seek still settling) nothing is chased.
        let c = engine.ingest(snapshot(["1"], start), local: local("1", ms: 11_000, queue: ["1"]), now: t0.addingTimeInterval(12))
        #expect(c.isEmpty)
        // Drift that flips direction is not confirmed (no ping-pong on noisy readings).
        let d1 = engine.ingest(snapshot(["1"], start), local: local("1", ms: 15_700, queue: ["1"]), now: t0.addingTimeInterval(15))
        let d2 = engine.ingest(snapshot(["1"], start), local: local("1", ms: 15_300, queue: ["1"]), now: t0.addingTimeInterval(16))
        #expect(d1.isEmpty && d2.isEmpty)
        // 3 s off: corrected on the first reading.
        let e = engine.ingest(snapshot(["1"], start), local: local("1", ms: 17_000, queue: ["1"]), now: t0.addingTimeInterval(20))
        #expect(e == [.seek(positionMs: 20_000)])
    }

    @Test func driftWithinHalfASecondIsLeftAlone() {
        var engine = ListenTogetherSyncEngine(selfID: me, isCreator: false, tuning: exact)
        let start = command(song: "1", ms: 0, seq: 1, server: 1)
        _ = engine.ingest(snapshot(["1"], start), local: local(nil), now: t0)
        for second in 10...14 {
            let r = engine.ingest(snapshot(["1"], start), local: local("1", ms: second * 1_000 - 400, queue: ["1"]),
                                  now: t0.addingTimeInterval(Double(second)))
            #expect(r.isEmpty)
        }
    }
}

@Suite("一起听 server clock")
struct ListenTogetherClockTests {
    @Test func boundsNarrowToTheTrueOffset() throws {
        // Server clock 2 345 ms ahead; Date headers are whole seconds; RTT 60 ms.
        var clock = ListenTogetherClock()
        let truth = 2_345.0
        var sent = 1_800_000_000_000.0
        for step in 0..<40 {
            sent += 1_037 + Double(step % 7) * 13
            let atServer = sent + 30 + truth
            let date = (atServer / 1000).rounded(.down) * 1000
            clock.add(serverDateMs: date, sentMs: sent, receivedMs: sent + 60)
        }
        let offset = try #require(clock.offsetMs)
        #expect(abs(offset - truth) <= 60)
        #expect(clock.uncertaintyMs! <= 60)
        #expect(clock.rttMs == 60)
    }

    @Test func clockJumpStartsOver() {
        var clock = ListenTogetherClock()
        clock.add(serverDateMs: 1_000_000, sentMs: 1_000_000, receivedMs: 1_000_050)
        clock.add(serverDateMs: 1_000_000, sentMs: 900_000, receivedMs: 900_050)
        #expect(clock.samples == 1)
        #expect(clock.offsetMs! > 99_000)
    }
}

@Suite("一起听 chat (实验)")
struct ListenTogetherChatTests {
    @Test func mergeDedupesBySenderAndTimeAndConfirmsPending() {
        let a = ListenTogetherChatMessage(userId: "200", nickname: "f", text: "你好", time: 1_000, isMine: false)
        let pending = ListenTogetherChatMessage(userId: "100", nickname: "", text: "在吗", time: 0, isMine: true, isPending: true)
        var shown = ListenTogetherChatMessage.merge([], with: [a])
        shown.append(pending)
        // History before the server has our message: pending stays, a not doubled.
        shown = ListenTogetherChatMessage.merge(shown, with: [a])
        #expect(shown.map(\.text) == ["你好", "在吗"])
        #expect(shown.last?.isPending == true)
        // The server has it now: the pending copy is replaced.
        let mine = ListenTogetherChatMessage(userId: "100", nickname: "", text: "在吗", time: 2_000, isMine: true)
        shown = ListenTogetherChatMessage.merge(shown, with: [mine, a])
        #expect(shown.map(\.text) == ["你好", "在吗"])
        #expect(shown.allSatisfy { !$0.isPending })
    }
}

@Suite("一起听 chat lock (实验)")
struct ListenTogetherChatLockTests {
    @Test func noLockWhenZeroOrMissing() {
        #expect(ListenTogetherChatLock.from(nil, at: t0) == nil)
        #expect(ListenTogetherChatLock.from(ListenTogetherChatState(hasChatRoomId: true), at: t0) == nil)
        #expect(ListenTogetherChatLock.from(ListenTogetherChatState(unlockTextChatNeededMs: 0, unlockChatNeededMs: 600_000), at: t0) == nil)
    }

    @Test func textValueGatesAndFallsBackToGeneral() {
        let text = ListenTogetherChatLock.from(ListenTogetherChatState(unlockTextChatNeededMs: 540_000, unlockChatNeededMs: 0), at: t0)
        #expect(text?.remainingMs == 540_000)
        let general = ListenTogetherChatLock.from(ListenTogetherChatState(unlockChatNeededMs: 90_000), at: t0)
        #expect(general?.remainingMs == 90_000)
    }

    @Test func countsDownLocallyAndRoundsMinutesUp() {
        let lock = ListenTogetherChatLock(remainingMs: 540_000, readAt: t0)
        #expect(lock.minutesLeft(at: t0) == 9)
        #expect(lock.minutesLeft(at: t0.addingTimeInterval(1)) == 9)
        #expect(lock.minutesLeft(at: t0.addingTimeInterval(481)) == 1)
        #expect(lock.isLocked(at: t0.addingTimeInterval(539)))
        #expect(!lock.isLocked(at: t0.addingTimeInterval(540)))
        #expect(lock.minutesLeft(at: t0.addingTimeInterval(600)) == 0)
        #expect(ListenTogetherChatLock(remainingMs: 1, readAt: t0).minutesLeft(at: t0) == 1)
    }
}
