#if os(iOS)
import Combine
import Foundation
import UIKit
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Feeds the Home Screen / Lock Screen widgets (CodaWidget extension).
///
/// Writes a small now-playing snapshot (JSON + ≤300px cover JPEGs) into the
/// shared App Group container and asks WidgetKit to reload, throttled, on
/// track / play-state / like / up-next changes. The JSON keys must match
/// `CodaWidgetSnapshot` in Sources/CodaWidget/Shared.
@MainActor
final class WidgetSnapshotPublisher {
    static let shared = WidgetSnapshotPublisher()

    /// App Group resolved by the app target (CodaAppGroup, shared with the
    /// widget extension). Never a hardcoded literal: a re-signed build carries
    /// the installer's own group.
    private(set) var appGroup: String?
    /// Widget folders inside every granted group container, primary first.
    private var directories: [URL] = []

    private struct Snapshot: Codable {
        struct Item: Codable {
            let trackID: Int
            let index: Int
            let title: String
            let artist: String
            let cover: String?
        }
        var version = 1
        var trackID: Int?
        var title: String
        var artist: String
        var source: String
        var cover: String?
        var tint: [Double]?
        var elapsed: Double
        var duration: Double
        var timestamp: Double
        var isPlaying: Bool
        var isLiked: Bool
        var upNext: [Item]
    }

    /// The last snapshot written, rewritten as-is (paused, live position) when
    /// the app leaves or quits so the widgets keep the last song.
    private var lastSnapshot: Snapshot?

    private var cancellables: Set<AnyCancellable> = []
    private var pending: Task<Void, Never>?
    private var lastReload = Date.distantPast
    private var drift: Task<Void, Never>?
    private var lastPublished: (elapsed: Double, at: Date, playing: Bool)?
    private var coverFiles: [String: String] = [:]   // url → file name

    private var container: URL? { directories.first }

    func configure(appGroup: String?, directories: [URL], diagnostic: String) {
        self.appGroup = appGroup
        self.directories = directories
        CodaWidgetGroupInfo.current = diagnostic
    }

    func start() {
        guard cancellables.isEmpty else { return }
        guard container != nil else {
            RunLog.info(.playback, "小组件：没有可用的 App Group（\(CodaWidgetGroupInfo.current)），跳过")
            return
        }
        RunLog.info(.playback, "小组件：App Group \(appGroup ?? "-")，写入 \(directories.count) 处")
        let player = PlayerService.shared
        // Launch and every return to the foreground: always re-publish + reload.
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.willEnterForegroundNotification] {
            NotificationCenter.default.publisher(for: name)
                .sink { [weak self] _ in self?.schedule(reload: true) }
                .store(in: &cancellables)
        }
        // Leaving / quitting: write at once (a delayed task may never run once
        // suspended), so the snapshot on disk outlives the process.
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                self?.writeImmediately(forcePaused: false)
                self?.schedule(reload: true)
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.writeImmediately(forcePaused: true) }
            .store(in: &cancellables)
        player.$currentTrack.map { $0?.id }.removeDuplicates().sink { [weak self] _ in self?.schedule(reload: true) }
            .store(in: &cancellables)
        player.$isPlaying.removeDuplicates().sink { [weak self] _ in self?.schedule(reload: true) }
            .store(in: &cancellables)
        player.$duration.removeDuplicates().sink { [weak self] _ in self?.schedule(reload: true) }
            .store(in: &cancellables)
        player.$queue.combineLatest(player.$playNextList, player.$currentIndex)
            .map { _ in () }.sink { [weak self] in self?.schedule(reload: true) }
            .store(in: &cancellables)
        AccountStore.shared.$likedTrackIDs.removeDuplicates().sink { [weak self] _ in self?.schedule(reload: true) }
            .store(in: &cancellables)
        // Source switches (e.g. into / between 汽水 feeds) change the widget's source line.
        player.$source.dropFirst().sink { [weak self] _ in self?.schedule(reload: true) }
            .store(in: &cancellables)
        schedule(reload: true)
        // Seeks: re-publish when the live position drifts from what the widget assumes.
        drift = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                self?.checkDrift()
            }
        }
    }

    func refreshNow() { schedule(reload: true) }

    private func checkDrift() {
        let player = PlayerService.shared
        guard let last = lastPublished, player.hasCurrentTrack else { return }
        let expected = last.playing ? last.elapsed + Date().timeIntervalSince(last.at) : last.elapsed
        if abs(expected - player.livePlaybackTime) > 2.5 { schedule(reload: true) }
    }

    /// Coalesces bursts (a track change touches several publishers) into one write.
    private func schedule(reload: Bool) {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            await self?.publish(reload: reload)
        }
    }

    private func publish(reload: Bool) async {
        guard let dir = container else { return }
        for folder in directories {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let player = PlayerService.shared
        let track = player.currentTrack
        // No current song (nothing restored, or the queue was cleared): keep the
        // last one on the widgets, paused, instead of the empty state, which is
        // only for a player that never played anything.
        if track == nil, let kept = lastSnapshot ?? readSnapshot(in: dir), kept.trackID != nil {
            var paused = kept
            paused.isPlaying = false
            paused.elapsed = kept.isPlaying ? min(kept.elapsed + max(0, Date().timeIntervalSince1970 - kept.timestamp),
                                                  max(kept.duration, 0)) : kept.elapsed
            paused.timestamp = Date().timeIntervalSince1970
            write(paused)
            await reloadThrottled(reload)
            return
        }
        var cover: String?
        var tint: [Double]?
        if let track, let url = track.album.picUrl?.resizedImageURL(300) {
            if let image = await ImageCache.shared.image(for: url) {
                cover = write(image, key: url.absoluteString, prefix: "cover", side: 300, in: dir)
                tint = Self.tint(of: image)
            }
        }
        let upcoming = Array(player.upcomingTracks.prefix(4))
        var items: [Snapshot.Item] = []
        for (index, next) in upcoming.enumerated() {
            var file: String?
            if let url = next.album.picUrl?.resizedImageURL(120), let image = await ImageCache.shared.image(for: url) {
                file = write(image, key: url.absoluteString, prefix: "next", side: 120, in: dir)
            }
            items.append(.init(trackID: next.id, index: index, title: next.name, artist: next.artistNames, cover: file))
        }
        let elapsed = track == nil ? 0 : max(0, player.livePlaybackTime)
        let duration = player.duration > 0 ? player.duration : (track?.duration ?? 0)
        let snapshot = Snapshot(trackID: track?.id, title: track?.name ?? "", artist: track?.artistNames ?? "",
                                source: sourceTitle(player.source), cover: cover, tint: tint,
                                elapsed: elapsed.isFinite ? elapsed : 0, duration: duration.isFinite ? duration : 0,
                                timestamp: Date().timeIntervalSince1970, isPlaying: player.isPlaying,
                                isLiked: track.map { AccountStore.shared.isLiked($0.id) } ?? false,
                                upNext: items)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: dir.appendingPathComponent("nowplaying.json"), options: .atomic)
        lastSnapshot = snapshot
        lastPublished = (snapshot.elapsed, Date(), snapshot.isPlaying)
        let keep = Set([cover].compactMap { $0 } + items.compactMap(\.cover))
        pruneCovers(keeping: keep, in: dir)
        // Mirror into the other granted groups (same file names) for a widget
        // whose entitlements resolve to a different group than the app's.
        for other in directories.dropFirst() {
            for name in keep {
                let target = other.appendingPathComponent(name)
                if !FileManager.default.fileExists(atPath: target.path) {
                    try? FileManager.default.copyItem(at: dir.appendingPathComponent(name), to: target)
                }
            }
            try? data.write(to: other.appendingPathComponent("nowplaying.json"), options: .atomic)
            if let names = try? FileManager.default.contentsOfDirectory(atPath: other.path) {
                for name in names where name.hasSuffix(".jpg") && !keep.contains(name) {
                    try? FileManager.default.removeItem(at: other.appendingPathComponent(name))
                }
            }
        }
        await reloadThrottled(reload)
    }

    private func reloadThrottled(_ reload: Bool) async {
        guard reload else { return }
        // At most one reload a second; a trailing one catches the last change.
        let wait = 1.0 - Date().timeIntervalSince(lastReload)
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        guard !Task.isCancelled else { return }
        lastReload = Date()
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    private func readSnapshot(in dir: URL) -> Snapshot? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("nowplaying.json")) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    /// Writes a snapshot JSON to every granted group (cover files are already there).
    private func write(_ snapshot: Snapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        for folder in directories {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: folder.appendingPathComponent("nowplaying.json"), options: .atomic)
        }
        lastSnapshot = snapshot
        lastPublished = (snapshot.elapsed, Date(), snapshot.isPlaying)
    }

    /// Synchronous rewrite of the last snapshot with the live position and play
    /// state; `forcePaused` on termination, when playback is ending with the process.
    private func writeImmediately(forcePaused: Bool) {
        guard let dir = container, var snapshot = lastSnapshot ?? readSnapshot(in: dir) else { return }
        let player = PlayerService.shared
        if let track = player.currentTrack, track.id == snapshot.trackID {
            let elapsed = player.livePlaybackTime
            if elapsed.isFinite { snapshot.elapsed = max(0, elapsed) }
            snapshot.isPlaying = forcePaused ? false : player.isPlaying
            snapshot.isLiked = AccountStore.shared.isLiked(track.id)
        } else {
            snapshot.isPlaying = false
        }
        snapshot.timestamp = Date().timeIntervalSince1970
        write(snapshot)
        #if canImport(WidgetKit)
        lastReload = Date()
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    private func sourceTitle(_ source: PlaySource) -> String {
        if let feed = source.qishuiFeed {
            switch feed.kind {
            case .scene(let scene): return String(localized: "汽水推荐") + " · " + scene.title
            case .radio: return String(localized: "汽水电台")
            }
        }
        return ""
    }

    private func write(_ image: UIImage, key: String, prefix: String, side: CGFloat, in dir: URL) -> String? {
        if let name = coverFiles[key], FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) {
            return name
        }
        let scale = min(1, side / max(image.size.width, image.size.height, 1))
        let size = CGSize(width: max(1, (image.size.width * scale).rounded()), height: max(1, (image.size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = small.jpegData(compressionQuality: 0.82) else { return nil }
        let name = "\(prefix)-\(UInt(bitPattern: key.hashValue)).jpg"
        do {
            try data.write(to: dir.appendingPathComponent(name), options: .atomic)
            coverFiles[key] = name
            return name
        } catch { return nil }
    }

    private func pruneCovers(keeping: Set<String>, in dir: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names where name.hasSuffix(".jpg") && !keeping.contains(name) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        coverFiles = coverFiles.filter { keeping.contains($0.value) }
    }

    /// The cover's average color as RGB 0…1.
    private static func tint(of image: UIImage) -> [Double]? {
        guard let cgImage = image.cgImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return [Double(pixel[0]) / 255, Double(pixel[1]) / 255, Double(pixel[2]) / 255]
    }
}

/// The widget App Group the app resolved, for Settings › 关于.
public enum CodaWidgetGroupInfo {
    @MainActor public static var current: String = "未解析"
}

/// What the widget buttons ask the app to do. Called from the app target's
/// AppIntents (AudioPlaybackIntent), which iOS runs inside the app process.
public enum CodaWidgetCommands {
    /// - Parameters:
    ///   - appGroup: the App Group the app target resolved at runtime (CodaAppGroup).
    ///   - directories: "<container>/Widget" for every granted group, primary first.
    ///   - diagnostic: shown in Settings › 关于 (group id, or 无共享组 <bundle id>).
    @MainActor public static func start(appGroup: String?, directories: [URL], diagnostic: String) {
        WidgetSnapshotPublisher.shared.configure(appGroup: appGroup, directories: directories, diagnostic: diagnostic)
        WidgetSnapshotPublisher.shared.start()
    }

    /// Re-publish the snapshot and reload every widget timeline now.
    @MainActor public static func refresh() {
        WidgetSnapshotPublisher.shared.refreshNow()
    }

    @MainActor public static func perform(_ command: String, index: Int? = nil, trackID: Int? = nil) async {
        let player = PlayerService.shared
        RunLog.info(.playback, "小组件：\(command)")
        // A button can launch the app cold: iOS runs the intent right after
        // didFinishLaunching, before 汽水's plugin has registered and its account
        // is restored. Acting then hit the placeholder platform (「没有可用的音源」 /
        // 「当前音乐平台暂不支持此功能」), so every command waits for it first.
        guard player.hasCurrentTrack else {
            // Nothing was ever played (or the account was switched): nothing to resume.
            RunLog.info(.playback, "小组件：没有上次播放的歌曲，忽略 \(command)")
            WidgetSnapshotPublisher.shared.refreshNow()
            return
        }
        let ready = await player.prepareRestoredSession(timeout: 15, label: "小组件 \(command)")
        guard ready else {
            ToastCenter.shared.show(String(localized: "汽水音乐还没准备好，请稍后再试"))
            WidgetSnapshotPublisher.shared.refreshNow()
            return
        }
        switch command {
        case "playPause":
            // Resumes the last song where it was (the restored queue stays the queue).
            player.togglePlayPause()
        case "next": player.next()
        case "previous": player.previous()
        case "like":
            if let track = player.currentTrack {
                // The account store switches to 汽水's account just after its plugin arrives.
                for _ in 0..<50 where !AccountStore.shared.isLoggedIn {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
        case "playQueueItem":
            guard let index, let trackID else { break }
            player.jumpToUpcoming(at: index, matching: trackID)
        default:
            // Retired commands (e.g. the old 「播放汽水推荐」 button on a stale timeline): resume.
            if !player.isPlaying { player.togglePlayPause() }
        }
        WidgetSnapshotPublisher.shared.refreshNow()
    }
}
#endif
