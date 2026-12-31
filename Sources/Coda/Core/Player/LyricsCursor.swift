// SPDX-License-Identifier: GPL-3.0-only
// Synchronization loop adapted from MeloX NowPlayingLyricSynchronizer.
// See ThirdPartyNotices/MeloX.md for source revision and integration changes.
import Combine
import Foundation

/// One lyric clock drives line focus, overlapping vocals and per-glyph progress.
/// Engine samples replace its anchor; neither SwiftUI nor the scrubber owns time.
@MainActor
final class LyricsCursor: ObservableObject {
    @Published var activeIndex: Int?
    @Published private(set) var activeIndices: Set<Int> = []
    @Published var seekRevision: UInt = 0 {
        didSet { restartTransitions() }
    }
    /// Bumps when the clock's basis changes (lyrics, rate/pause, lead, per-song
    /// offset, or a re-anchor too large to slew such as a seek), never on a
    /// routine sample, so a view that schedules its own updates from the
    /// clock (the 一起听 lyric line) re-plans at once.
    @Published private(set) var timingRevision: UInt = 0

    private var clock = LyricPlaybackClock()
    private var lyrics: ParsedLyrics?
    /// The caller's lyrics revision; when given, it replaces comparing the
    /// whole lyrics on every clock sample.
    private var lyricsRevision: UInt?
    private var lines: [TimedLyricLine] = []
    private var indicesByID: [String: Int] = [:]
    private var rate: Double = 0
    private var duration: TimeInterval = 0
    private var advanceTime: TimeInterval = 0
    private var timeOffset: TimeInterval = 0
    private var transition: Task<Void, Never>?
    private var lastSample = Date.distantPast
    private var lastNextTransitionTime: TimeInterval?

    /// Larger differences are seeks or stalls and take effect at once.
    private static let slewLimit: TimeInterval = 0.12

    var playbackTime: TimeInterval { clock.position(duration: duration) + timeOffset }

    func timeUntilFocus(at lyricTime: TimeInterval) -> TimeInterval? {
        guard rate > 0 else { return nil }
        return (lyricTime - (playbackTime + advanceTime)) / rate
    }

    func synchronize(lyrics: ParsedLyrics?, revision: UInt? = nil, at time: TimeInterval, playing: Bool,
                     rate: Double = 1, duration: TimeInterval = 0,
                     advanceTime: TimeInterval = 0, timeOffset: TimeInterval = 0, sampledAt date: Date = Date()) {
        guard time.isFinite, timeOffset.isFinite else { return }
        let changed = revision.map { $0 != lyricsRevision } ?? (self.lyrics != lyrics)
        let nextRate = playing && rate.isFinite ? max(rate, 0) : 0
        let stateChanged = nextRate != self.rate || advanceTime != self.advanceTime || timeOffset != self.timeOffset
        let previousNextTransitionTime = lastNextTransitionTime
        if changed {
            self.lyrics = lyrics
            lyricsRevision = revision
            lines = lyrics?.synchronizedLines ?? []
            indicesByID = Dictionary(uniqueKeysWithValues: lines.enumerated().map { ($0.element.id, $0.offset) })
            lastNextTransitionTime = nil
        }
        // The engine reports whole render blocks, so samples jitter around the
        // true position. Snapping to each one stutters the wipe and can bounce
        // focus back across a line boundary; slew small errors, never reversing.
        var anchor = time
        var slewed = false
        if !changed, timeOffset == self.timeOffset, advanceTime == self.advanceTime,
           nextRate > 0, self.rate > 0 {
            let projected = clock.position(at: date, duration: self.duration)
            let drift = time - projected
            if abs(drift) < Self.slewLimit {
                let elapsed = max(date.timeIntervalSince(lastSample), 0)
                anchor = projected + max(drift * 0.08, -elapsed * self.rate * 0.5)
                slewed = true
            }
        }
        lastSample = date
        self.duration = duration
        self.advanceTime = advanceTime
        self.timeOffset = timeOffset
        self.rate = nextRate
        clock.reanchor(to: anchor, rate: nextRate, at: date)
        let current = publishPosition(at: date)
        if changed || stateChanged || (!slewed && nextRate > 0) {
            timingRevision &+= 1
        }
        if changed || stateChanged || transition == nil
            || previousNextTransitionTime != current.nextTransitionTime {
            restartTransitions()
        }
    }

    // MARK: Reading the clock without waiting for a publish

    /// The lyric time the line focus is chosen at: the projected engine
    /// clock plus the per-song offset and the line lead, exactly as published.
    func focusTime(at date: Date = Date()) -> TimeInterval {
        clock.position(at: date, duration: duration) + timeOffset + advanceTime
    }

    /// The line the lyrics page focuses at `date`, computed from the same
    /// clock, offsets and selection as `activeIndex`, without waiting for the
    /// next sample or scheduled transition to publish it.
    func focusIndex(at date: Date = Date()) -> Int? {
        Self.focusIndex(at: focusTime(at: date), in: lines, indicesByID: indicesByID)
    }

    /// When the focus can next change on the wall clock; nil while paused or
    /// after the last line.
    func nextFocusChange(after date: Date = Date()) -> Date? {
        guard rate > 0 else { return nil }
        let time = focusTime(at: date)
        guard let next = LyricPlaybackTimeline.position(at: time, in: lines).nextTransitionTime else { return nil }
        return date.addingTimeInterval(max(next - time, 0) / rate)
    }

    /// The line lead (0.2 s for line-timed lyrics, 0 with word timing) and the per-song offset.
    var leadTime: TimeInterval { advanceTime }
    var songOffset: TimeInterval { timeOffset }
    var isAdvancing: Bool { rate > 0 }

    /// The shared line selection: the highlighted line at `lyricTime`, as an
    /// index into `ParsedLyrics.synchronizedLines` (== `lines` indices).
    nonisolated static func focusIndex(at lyricTime: TimeInterval, in lines: [TimedLyricLine],
                           indicesByID: [String: Int]? = nil) -> Int? {
        guard lyricTime.isFinite else { return nil }
        let position = LyricPlaybackTimeline.position(at: lyricTime, in: lines)
        guard let id = position.highlightedLyricID else { return nil }
        if let indicesByID { return indicesByID[id] }
        return lines.firstIndex { $0.id == id }
    }

    @discardableResult
    private func publishPosition(at date: Date = Date()) -> LyricPlaybackPosition {
        let position = LyricPlaybackTimeline.position(at: focusTime(at: date), in: lines)
        lastNextTransitionTime = position.nextTransitionTime
        let index = position.highlightedLyricID.flatMap { indicesByID[$0] }
        let active = Set(position.activeLyricIDs.compactMap { indicesByID[$0] })
        if activeIndex != index { activeIndex = index }
        if activeIndices != active { activeIndices = active }
        return position
    }

    private func nextTransitionDelay() -> TimeInterval? {
        let position = publishPosition()
        guard let next = position.nextTransitionTime else { return nil }
        return timeUntilFocus(at: next)
    }

    private func restartTransitions() {
        transition?.cancel()
        transition = nil
        guard rate > 0, !lines.isEmpty else { return }
        // Schedule the next authored transition, then consult the
        // projected engine clock again. A seek/pause/source change cancels it.
        transition = Task { [weak self] in
            while !Task.isCancelled {
                guard let remaining = self?.nextTransitionDelay() else { return }
                guard remaining > 0 else {
                    await Task.yield()
                    continue
                }
                do { try await Task.sleep(for: .seconds(remaining)) }
                catch { return }
            }
        }
    }

    deinit { transition?.cancel() }
}
