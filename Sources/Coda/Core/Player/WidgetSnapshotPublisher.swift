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

    private struct Snapshot: Encodable {
        struct Item: Encodable {
            let trackID: Int
            let index: Int
            let title: String
            let artist: String
            let cover: String?
        }
        let version = 1
        let trackID: Int?
        let title: String
        let artist: String
        let source: String
        let cover: String?
        let tint: [Double]?
        let elapsed: Double
        let duration: Double
        let timestamp: Double
        let isPlaying: Bool
        let isLiked: Bool
        let upNext: [Item]
    }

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
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.willEnterForegroundNotification,
                     UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.publisher(for: name)
                .sink { [weak self] _ in self?.schedule(reload: true) }
                .store(in: &cancellables)
        }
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
        switch command {
        case "playPause":
            if player.hasCurrentTrack { player.togglePlayPause() }
            else { player.playQishuiScene(.defaultRecommendation) }
        case "next": player.next()
        case "previous": player.previous()
        case "like":
            if let track = player.currentTrack {
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
        case "playQishui":
            // Always 汽水's own 默认推荐 feed for the signed-in account.
            if QishuiHeroFeed.isHeroSource(player.source), player.hasCurrentTrack {
                if !player.isPlaying { player.togglePlayPause() }
            } else {
                player.playQishuiScene(.defaultRecommendation)
            }
        case "playQueueItem":
            guard let index, let trackID else { return }
            player.jumpToUpcoming(at: index, matching: trackID)
        default:
            break
        }
        WidgetSnapshotPublisher.shared.refreshNow()
    }
}
#endif
