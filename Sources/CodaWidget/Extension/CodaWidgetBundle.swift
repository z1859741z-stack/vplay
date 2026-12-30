import AppIntents
import SwiftUI
import WidgetKit

@main
struct CodaWidgetBundle: WidgetBundle {
    var body: some Widget {
        CodaNowPlayingWidget()
        CodaQishuiWidget()
        CodaLockScreenWidget()
    }
}

// MARK: - Timeline

struct CodaEntry: TimelineEntry {
    let date: Date
    let snapshot: CodaWidgetSnapshot?
}

struct CodaProvider: TimelineProvider {
    func placeholder(in context: Context) -> CodaEntry { CodaEntry(date: Date(), snapshot: .preview) }

    func getSnapshot(in context: Context, completion: @escaping (CodaEntry) -> Void) {
        let now = Date()
        completion(CodaEntry(date: now, snapshot: CodaWidgetStore.load()?.displayed(at: now) ?? (context.isPreview ? .preview : nil)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CodaEntry>) -> Void) {
        let now = Date()
        // Persisted across app termination: the last song stays (paused) when nothing plays.
        let snapshot = CodaWidgetStore.load()?.displayed(at: now)
        let entry = CodaEntry(date: now, snapshot: snapshot)
        // Progress animates on its own (timerInterval). If the app is gone at the
        // song's end, a later entry shows it paused there.
        if let snapshot, snapshot.isPlaying, snapshot.duration > 0, snapshot.endDate > now {
            let stale = snapshot.endDate.addingTimeInterval(21)
            completion(Timeline(entries: [entry, CodaEntry(date: stale, snapshot: snapshot.displayed(at: stale))],
                                policy: .after(snapshot.endDate.addingTimeInterval(2))))
        } else {
            completion(Timeline(entries: [entry], policy: .never))
        }
    }
}

extension CodaWidgetSnapshot {
    static let preview = CodaWidgetSnapshot(
        trackID: 1, title: "Starboy (Kygo Remix)", artist: "The Weeknd / Daft Punk", source: "汽水推荐 · 默认推荐",
        cover: nil, tint: [0.35, 0.36, 0.42], elapsed: 102, duration: 211,
        timestamp: Date().timeIntervalSince1970, isPlaying: true, isLiked: false,
        upNext: [.init(trackID: 2, index: 0, title: "Differences", artist: "Ginuwine", cover: nil),
                 .init(trackID: 3, index: 1, title: "Blinding Lights", artist: "The Weeknd", cover: nil),
                 .init(trackID: 4, index: 2, title: "晴天", artist: "周杰伦", cover: nil),
                 .init(trackID: 5, index: 3, title: "Die For You", artist: "The Weeknd", cover: nil)])
}

// MARK: - Widgets

struct CodaNowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CodaNowPlaying", provider: CodaProvider()) { entry in
            CodaNowPlayingView(entry: entry)
        }
        .configurationDisplayName("正在播放")
        .description("当前歌曲、切歌和接下来要播的歌。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

struct CodaQishuiWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CodaQishui", provider: CodaProvider()) { entry in
            CodaQishuiView(entry: entry)
        }
        .configurationDisplayName("汽水 · 上次播放")
        .description("正在播放或上次播放的歌曲，一键继续。")
        .supportedFamilies([.systemSmall])
        .contentMarginsDisabled()
    }
}

struct CodaLockScreenWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CodaLockScreen", provider: CodaProvider()) { entry in
            CodaAccessoryView(entry: entry)
        }
        .configurationDisplayName("Coda 正在播放")
        .description("锁屏上的正在播放与播放 / 暂停。")
        .supportedFamilies([.accessoryRectangular, .accessoryCircular])
    }
}
