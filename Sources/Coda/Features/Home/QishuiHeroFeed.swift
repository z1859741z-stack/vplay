#if os(iOS)
import Combine
import SwiftUI
import UIKit

/// A fresh batch of 「汽水推荐」 for the hero to show: fetched through the same
/// 汽水 feed the hero's play button uses (`QishuiQueueContinuation`, scene
/// 默认推荐), at most once a minute on appearance and on every listening-mode
/// switch. The hero rotates through its covers and plays it from the shown one.
@MainActor
final class QishuiHeroFeed: ObservableObject {
    static let shared = QishuiHeroFeed()

    @Published private(set) var tracks: [Track] = []
    @Published private(set) var index = 0
    /// Dominant colors of covers already decoded, by URL.
    @Published private(set) var tints: [URL: Color] = [:]

    private var state: QishuiFeedState?
    private var lastFetch: Date?
    private var isLoading = false
    private let continuation = QishuiQueueContinuation()
    static let throttle: TimeInterval = 60
    static let forcedGap: TimeInterval = 5
    static let coverPixels = 600

    var shownTrack: Track? { tracks.indices.contains(index) ? tracks[index] : nil }
    var shownCoverURL: URL? { shownTrack.flatMap(Self.coverURL) }

    static func coverURL(_ track: Track) -> URL? {
        track.album.picUrl?.resizedImageURL(coverPixels)
    }

    static func isHeroSource(_ source: PlaySource) -> Bool {
        source.qishuiFeed?.kind == .scene(.defaultRecommendation)
    }

    /// A new batch; throttled unless `force`. Requests coalesce: one in flight
    /// is joined, never cancelled and repeated, and forced ones are at least a
    /// few seconds apart (the hero used to fetch twice within ~3s).
    func refresh(force: Bool) {
        guard MusicProvider.qishui.platform is any PlatformQishuiFeed else { return }
        if isLoading { return }
        if let lastFetch, Date().timeIntervalSince(lastFetch) < (force ? Self.forcedGap : Self.throttle) { return }
        // While 汽水推荐 itself plays the hero shows its now-playing cover, not a batch.
        if !force, Self.isHeroSource(PlayerService.shared.source), PlayerService.shared.hasCurrentTrack { return }
        isLoading = true
        lastFetch = Date()
        let state = QishuiFeedState(kind: .scene(.defaultRecommendation), startedAt: Int64(Date().timeIntervalSince1970))
        let started = Date()
        continuation.load(state, excluding: []) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.isLoading = false
                switch result {
                case .success(let batch):
                    let shown = batch.tracks.filter { Self.coverURL($0) != nil }
                    guard !shown.isEmpty else { return }
                    RunLog.info(.playback, "汽水推荐封面：取到 \(shown.count) 首，用时 \(Int(Date().timeIntervalSince(started) * 1000))ms")
                    // The first cover is decoded before it replaces the old one: no flash.
                    if let first = Self.coverURL(shown[0]) { await self.load(first) }
                    self.state = batch.state
                    self.tracks = shown
                    self.index = 0
                    self.prefetch(after: 0)
                    self.warmPlayback()
                case .failure:
                    // Keep whatever is shown (or the static cover); retry after the throttle.
                    break
                }
            }
        }
    }

    /// The next cover, only once its pixels are in memory; else it loads it for the next tick.
    func advance() {
        guard tracks.count > 1 else { return }
        let next = (index + 1) % tracks.count
        guard let url = Self.coverURL(tracks[next]) else { return }
        if ImageCache.shared.cachedImage(for: url) != nil {
            index = next
            if tints[url] == nil { tints[url] = Self.tint(of: ImageCache.shared.cachedImage(for: url)) }
            prefetch(after: next)
            warmPlayback()
        } else {
            Task { await load(url) }
        }
    }

    /// Resolves, in the background, the songs a tap on the hero would start:
    /// the batch's first song and the one on screen (into the player's
    /// resolve-ahead cache, which honours each address's expiry). No audio.
    func warmPlayback() {
        let player = PlayerService.shared
        guard !tracks.isEmpty, !(Self.isHeroSource(player.source) && player.hasCurrentTrack) else { return }
        player.warmResolve(tracks.first, kind: "hero-first", renews: true)
        let shown = shownTrack
        player.warmResolve(shown?.id == tracks.first?.id ? nil : shown, kind: "hero-shown")
    }

    /// The hero's source changed. Starting 汽水推荐 from the hero makes its batch
    /// the queue and shows the now-playing cover, so no new batch is fetched then;
    /// any other switch (another mode, leaving 汽水推荐) brings a fresh one.
    func sourceKindChanged(_ kind: QishuiFeedState.Kind?) {
        if kind == .scene(.defaultRecommendation) { return }
        refresh(force: true)
    }

    /// Plays the batch from the shown track on; false when there is none to play.
    func playShown() -> Bool {
        guard let state, !tracks.isEmpty, tracks.indices.contains(index) else { return false }
        let ordered = Array(tracks[index...]) + Array(tracks[..<index])
        PlayerService.shared.play(tracks: ordered, source: .qishuiFeed(state, playlistID: nil))
        // That batch is the queue now; the next appearance fetches a new one.
        lastFetch = nil
        return true
    }

    func prefetch(after position: Int) {
        guard tracks.count > 1 else { return }
        let next = tracks[(position + 1) % tracks.count]
        guard let url = Self.coverURL(next), ImageCache.shared.cachedImage(for: url) == nil else { return }
        Task { await load(url) }
    }

    /// Decodes a cover into the cache and reads its tint.
    func load(_ url: URL) async {
        let image = await ImageCache.shared.image(for: url)
        if tints[url] == nil, let tint = Self.tint(of: image) { tints[url] = tint }
    }

    func tint(for url: URL?) -> Color? {
        guard let url else { return nil }
        if let tint = tints[url] { return tint }
        return Self.tint(of: ImageCache.shared.cachedImage(for: url))
    }

    /// The cover's average color, darkened enough for white text on it.
    nonisolated static func tint(of image: UIImage?) -> Color? {
        guard let cgImage = image?.cgImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let color = UIColor(red: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255,
                            blue: CGFloat(pixel[2]) / 255, alpha: 1)
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return Color(hue: Double(hue), saturation: Double(min(saturation * 1.15, 0.9)),
                     brightness: Double(min(max(brightness, 0.22), 0.5)))
    }
}

/// The hero's artwork: the batch's covers crossfading every 6s with a slow
/// Ken Burns drift, the now-playing cover while 「汽水推荐」 plays, or the
/// static cover until a batch arrives. Tints the card from the shown cover.
struct QishuiHeroArtwork: View {
    let fallbackURL: URL?
    let fallbackTint: Color

    @ObservedObject private var feed = QishuiHeroFeed.shared
    @State private var nowPlaying: URL?
    @State private var isVisible = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let interval: UInt64 = 6_000_000_000
    private static let crossfade = Animation.easeInOut(duration: 0.7)

    private var shownURL: URL? { nowPlaying ?? feed.shownCoverURL ?? fallbackURL }

    private var rotates: Bool {
        nowPlaying == nil && isVisible && scenePhase == .active && !reduceMotion && feed.tracks.count > 1
    }

    var body: some View {
        let url = shownURL
        let tint = feed.tint(for: url) ?? fallbackTint
        ZStack {
            tint
            ZStack {
                QishuiKenBurnsImage(url: url, drifts: rotates)
                    .id(url)
                    .transition(.opacity)
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.25) : Self.crossfade, value: url)
            // The scrim takes the cover's color, so the words sit on a matching wash.
            LinearGradient(stops: [.init(color: tint.opacity(0), location: 0.3),
                                   .init(color: tint.opacity(0.45), location: 0.62),
                                   .init(color: tint.opacity(0.92), location: 1)],
                           startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [.black.opacity(0), .black.opacity(0.3)], startPoint: .center, endPoint: .bottom)
        }
        .animation(Self.crossfade, value: tint)
        .onGeometryChange(for: Bool.self) { proxy in
            let frame = proxy.frame(in: .global)
            let screen = UIScreen.main.bounds
            return frame.maxY > 0 && frame.minY < screen.height && frame.maxX > 0 && frame.minX < screen.width
        } action: { isVisible = $0 }
        .onAppear {
            isVisible = true
            feed.refresh(force: false)
        }
        .onDisappear { isVisible = false }
        .onChange(of: scenePhase) { phase in
            if phase == .active { feed.refresh(force: false) }
        }
        // 「汽水推荐」 playing: its current cover, not the rotation.
        .onReceive(PlayerService.shared.$source.combineLatest(PlayerService.shared.$currentTrack)
            .map { source, track -> URL? in
                guard QishuiHeroFeed.isHeroSource(source), let track else { return nil }
                return QishuiHeroFeed.coverURL(track)
            }
            .removeDuplicates()) { url in
                if let url { Task { await feed.load(url) } }
                nowPlaying = url
            }
        // Every listening-mode switch brings a fresh batch.
        .onReceive(PlayerService.shared.$source.map { $0.qishuiFeed?.kind }.removeDuplicates().dropFirst()) { kind in
            feed.sourceKindChanged(kind)
        }
        .task(id: rotates) {
            guard rotates else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.interval)
                guard !Task.isCancelled else { return }
                withAnimation(Self.crossfade) { feed.advance() }
            }
        }
    }
}

/// One cover, drifting from 1.0 to 1.04 while it is shown.
private struct QishuiKenBurnsImage: View {
    let url: URL?
    let drifts: Bool
    @State private var scale: CGFloat = 1

    var body: some View {
        CachedAsyncImage(url: url) { Color.clear }
            .scaleEffect(scale)
            .onAppear { startDrift() }
            .onChange(of: drifts) { _ in startDrift() }
    }

    private func startDrift() {
        guard drifts else {
            withAnimation(.easeOut(duration: 0.4)) { scale = 1 }
            return
        }
        scale = 1
        withAnimation(.linear(duration: 6.8)) { scale = 1.04 }
    }
}
#endif
