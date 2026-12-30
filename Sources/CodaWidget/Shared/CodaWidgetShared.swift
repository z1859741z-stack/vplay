import AppIntents
import Foundation

// Compiled into BOTH the app target (CodaIOS) and the widget extension
// (CodaWidget). The intents are AudioPlaybackIntent, so when a widget button
// is tapped iOS runs `perform()` inside the app's process (launching it in the
// background if needed), where `CodaWidgetBridge.handler` is set by the app.

/// App ⇄ widget shared container. The group is resolved at runtime by
/// `CodaAppGroup` (never a hardcoded literal), identically in app and widget.
enum CodaWidgetStore {
    static var appGroup: String? { CodaAppGroup.identifier }

    /// "<resolved group container>/Widget".
    static var directory: URL? {
        CodaAppGroup.containerURL?.appendingPathComponent("Widget", isDirectory: true)
    }

    /// Every granted group's Widget folder, primary first. The app writes the
    /// snapshot to all of them so a widget whose entitlements differ from the
    /// app's still finds it.
    static var allDirectories: [URL] {
        CodaAppGroup.resolution.accessible.map { $0.container.appendingPathComponent("Widget", isDirectory: true) }
    }

    /// Shown in the widget's empty state and the app's About page.
    static var diagnostic: String { CodaAppGroup.diagnostic }

    private static var loadedDirectory: URL?

    static func load() -> CodaWidgetSnapshot? {
        var best: (CodaWidgetSnapshot, URL)?
        for dir in allDirectories {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("nowplaying.json")),
                  let snap = try? JSONDecoder().decode(CodaWidgetSnapshot.self, from: data) else { continue }
            if best == nil || snap.timestamp > best!.0.timestamp { best = (snap, dir) }
        }
        loadedDirectory = best?.1
        return best?.0
    }

    static func fileURL(_ name: String?) -> URL? {
        guard let name, !name.isEmpty else { return nil }
        return (loadedDirectory ?? directory)?.appendingPathComponent(name)
    }
}

/// Written by WidgetSnapshotPublisher (CodaCore); keys must match it.
struct CodaWidgetSnapshot: Codable, Hashable {
    struct Item: Codable, Hashable {
        let trackID: Int
        let index: Int
        let title: String
        let artist: String
        let cover: String?
    }
    var version: Int = 1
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

    var hasTrack: Bool { trackID != nil && !title.isEmpty }

    /// When the current song started, on the wall clock, for timer-driven progress.
    var startDate: Date { Date(timeIntervalSince1970: timestamp - elapsed) }
    var endDate: Date { startDate.addingTimeInterval(max(duration, 1)) }

    /// As the widget should show it at `date`: a snapshot still marked playing
    /// well past its song's end means the app is gone (killed while playing),
    /// so it reads as paused at the end instead of a progress bar that never stops.
    func displayed(at date: Date) -> CodaWidgetSnapshot {
        guard isPlaying, duration > 0, date > endDate.addingTimeInterval(20) else { return self }
        var copy = self
        copy.isPlaying = false
        copy.elapsed = duration
        return copy
    }

    func elapsed(at date: Date) -> Double {
        guard isPlaying else { return elapsed }
        return min(max(0, elapsed + date.timeIntervalSince1970 - timestamp), max(duration, 0))
    }
}

/// Set by the app at launch; nil inside the widget extension.
enum CodaWidgetBridge {
    @MainActor static var handler: ((_ command: String, _ index: Int?, _ trackID: Int?) async -> Void)?

    @MainActor static func run(_ command: String, index: Int? = nil, trackID: Int? = nil) async {
        if let handler {
            await handler(command, index, trackID)
        } else {
            // Should not happen for AudioPlaybackIntent; leave a note for the app to pick up.
            if let dir = CodaWidgetStore.directory {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let body = "\(command)|\(index ?? -1)|\(trackID ?? -1)"
                try? body.data(using: .utf8)?.write(to: dir.appendingPathComponent("pending-command.txt"))
            }
        }
    }
}

@available(iOS 17.0, *)
struct CodaPlayPauseIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放 / 暂停"
    static let isDiscoverable = false
    func perform() async throws -> some IntentResult {
        await CodaWidgetBridge.run("playPause")
        return .result()
    }
}

@available(iOS 17.0, *)
struct CodaNextTrackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "下一首"
    static let isDiscoverable = false
    func perform() async throws -> some IntentResult {
        await CodaWidgetBridge.run("next")
        return .result()
    }
}

@available(iOS 17.0, *)
struct CodaPreviousTrackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "上一首"
    static let isDiscoverable = false
    func perform() async throws -> some IntentResult {
        await CodaWidgetBridge.run("previous")
        return .result()
    }
}

@available(iOS 17.0, *)
struct CodaLikeTrackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "喜欢"
    static let isDiscoverable = false
    func perform() async throws -> some IntentResult {
        await CodaWidgetBridge.run("like")
        return .result()
    }
}

@available(iOS 17.0, *)
struct CodaPlayQueueItemIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放接下来的歌曲"
    static let isDiscoverable = false

    @Parameter(title: "位置") var index: Int
    @Parameter(title: "歌曲") var trackID: Int

    init() {}
    init(index: Int, trackID: Int) {
        self.index = index
        self.trackID = trackID
    }

    func perform() async throws -> some IntentResult {
        await CodaWidgetBridge.run("playQueueItem", index: index, trackID: trackID)
        return .result()
    }
}
