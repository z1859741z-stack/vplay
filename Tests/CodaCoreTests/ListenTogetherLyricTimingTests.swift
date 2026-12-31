import Foundation
import Testing
@testable import CodaCore

/// 123: the 一起听 sheet's lyric line reads the line straight from
/// `LyricsCursor` (same clock, offsets and selection as the lyrics page).
@Suite struct ListenTogetherLyricTimingTests {
    private let lyrics = ParsedLyrics(lines: [
        LyricLine(id: 0, time: 10, text: "第一句"),
        LyricLine(id: 1, time: 14, text: "第二句"),
        LyricLine(id: 2, time: 18, text: "第三句"),
    ])

    @Test func sharedSelectionSwitchesExactlyAtTheBoundary() {
        let lines = lyrics.synchronizedLines
        #expect(LyricsCursor.focusIndex(at: 9.999, in: lines) == nil)
        #expect(LyricsCursor.focusIndex(at: 10, in: lines) == 0)
        #expect(LyricsCursor.focusIndex(at: 13.999, in: lines) == 0)
        #expect(LyricsCursor.focusIndex(at: 14, in: lines) == 1)
        #expect(LyricsCursor.focusIndex(at: 18, in: lines) == 2)
        #expect(LyricsCursor.focusIndex(at: 999, in: lines) == 2)
        #expect(LyricsCursor.focusIndex(at: .nan, in: lines) == nil)
        #expect(lyrics.activeIndex(at: 14) == LyricsCursor.focusIndex(at: 14, in: lines))
    }

    @MainActor @Test func focusAtADateMatchesThePublishedLineWithLeadAndSongOffset() {
        let cursor = LyricsCursor()
        let start = Date(timeIntervalSince1970: 5_000)
        // Line lead 0.2 s + per-song offset +0.3 s: line 1 (14 s) focuses at engine 13.5 s.
        cursor.synchronize(lyrics: lyrics, at: 13.0, playing: true, rate: 1, duration: 200,
                           advanceTime: 0.2, timeOffset: 0.3, sampledAt: start)
        #expect(cursor.activeIndex == 0)
        #expect(cursor.focusIndex(at: start.addingTimeInterval(0.499)) == 0)
        #expect(cursor.focusIndex(at: start.addingTimeInterval(0.501)) == 1)
        let next = cursor.nextFocusChange(after: start)
        #expect(next.map { abs($0.timeIntervalSince(start) - 0.5) < 0.000001 } == true)
        #expect(cursor.focusIndex(at: next!.addingTimeInterval(0.002)) == 1)
        #expect(cursor.leadTime == 0.2 && cursor.songOffset == 0.3)
        // The published index agrees once a sample lands at the same moment.
        cursor.synchronize(lyrics: lyrics, at: 13.5, playing: true, rate: 1, duration: 200,
                           advanceTime: 0.2, timeOffset: 0.3, sampledAt: start.addingTimeInterval(0.5))
        #expect(cursor.activeIndex == cursor.focusIndex(at: start.addingTimeInterval(0.5)))
    }

    @MainActor @Test func pauseSeekAndSongChangeReplanAtOnce() {
        let cursor = LyricsCursor()
        let start = Date(timeIntervalSince1970: 6_000)
        cursor.synchronize(lyrics: lyrics, at: 11, playing: true, rate: 1, duration: 200, sampledAt: start)
        let afterPlay = cursor.timingRevision
        // Paused: frozen, nothing scheduled.
        cursor.synchronize(lyrics: lyrics, at: 11.2, playing: false, rate: 1, duration: 200,
                           sampledAt: start.addingTimeInterval(0.2))
        #expect(cursor.timingRevision != afterPlay)
        #expect(cursor.nextFocusChange(after: start.addingTimeInterval(5)) == nil)
        #expect(cursor.focusIndex(at: start.addingTimeInterval(60)) == 0)
        // Seek forward while playing applies at once.
        cursor.synchronize(lyrics: lyrics, at: 11.2, playing: true, rate: 1, duration: 200,
                           sampledAt: start.addingTimeInterval(1))
        let beforeSeek = cursor.timingRevision
        cursor.synchronize(lyrics: lyrics, at: 18.5, playing: true, rate: 1, duration: 200,
                           sampledAt: start.addingTimeInterval(1.1))
        #expect(cursor.timingRevision != beforeSeek)
        #expect(cursor.focusIndex(at: start.addingTimeInterval(1.1)) == 2)
        // A routine small-jitter sample does not re-plan.
        let steady = cursor.timingRevision
        cursor.synchronize(lyrics: lyrics, at: 18.53, playing: true, rate: 1, duration: 200,
                           sampledAt: start.addingTimeInterval(1.133))
        #expect(cursor.timingRevision == steady)
        // Song change.
        let other = ParsedLyrics(lines: [LyricLine(id: 0, time: 0, text: "新歌")])
        cursor.synchronize(lyrics: other, at: 0.1, playing: true, rate: 1, duration: 100,
                           sampledAt: start.addingTimeInterval(2))
        #expect(cursor.timingRevision != steady)
        #expect(cursor.focusIndex(at: start.addingTimeInterval(2)) == 0)
    }
}
