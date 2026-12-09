import AppIntents
import SwiftUI
import WidgetKit

struct CodaNowPlayingEntry: TimelineEntry {
    let date: Date
    /// nil when the app has no App Group (typical after re-signing): the
    /// widget then shows a generic Coda card whose buttons still work.
    let item: CodaWidgetStore.Item?
}

struct CodaNowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> CodaNowPlayingEntry {
        CodaNowPlayingEntry(date: Date(), item: .init(title: "Coda", artist: "正在播放", isPlaying: false, updated: Date()))
    }

    func getSnapshot(in context: Context, completion: @escaping (CodaNowPlayingEntry) -> Void) {
        completion(CodaNowPlayingEntry(date: Date(), item: CodaWidgetStore.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CodaNowPlayingEntry>) -> Void) {
        let entry = CodaNowPlayingEntry(date: Date(), item: CodaWidgetStore.read())
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(30 * 60))))
    }
}

struct CodaNowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CodaNowPlayingWidget", provider: CodaNowPlayingProvider()) { entry in
            CodaNowPlayingWidgetView(entry: entry)
                .containerBackground(for: .widget) {
                    LinearGradient(colors: [Color(red: 0.95, green: 0.27, blue: 0.45), Color(red: 0.45, green: 0.18, blue: 0.62)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
        }
        .configurationDisplayName("Coda 正在播放")
        .description("播放、暂停、切歌，轻点打开 Coda。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}

struct CodaNowPlayingWidgetView: View {
    let entry: CodaNowPlayingEntry
    @Environment(\.widgetFamily) private var family

    private var title: String { entry.item?.title ?? "Coda" }
    private var subtitle: String { entry.item?.artist ?? "音乐" }
    private var isPlaying: Bool { entry.item?.isPlaying ?? false }
    /// Without shared data the play state is unknown, so offer a toggle.
    private var playIcon: String {
        guard entry.item != nil else { return "playpause.fill" }
        return isPlaying ? "pause.fill" : "play.fill"
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            Button(intent: CodaTogglePlayPauseIntent()) {
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: playIcon).font(.title3)
                }
            }
            .buttonStyle(.plain)
        case .accessoryInline:
            Label(entry.item.map { "\($0.title) · \($0.artist)" } ?? "Coda", systemImage: "music.note")
        case .accessoryRectangular:
            HStack {
                VStack(alignment: .leading) {
                    Text(title).font(.headline).lineLimit(1)
                    Text(subtitle).font(.caption).lineLimit(1)
                }
                Spacer(minLength: 2)
                Button(intent: CodaTogglePlayPauseIntent()) {
                    Image(systemName: playIcon).font(.title3)
                }
                .buttonStyle(.plain)
            }
        case .systemMedium:
            HStack(spacing: 14) {
                artwork(side: 72)
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.headline).lineLimit(1)
                        Text(subtitle).font(.subheadline).opacity(0.8).lineLimit(1)
                    }
                    controls(size: 22)
                }
            }
            .foregroundStyle(.white)
        default:
            VStack(alignment: .leading, spacing: 6) {
                artwork(side: 40)
                Spacer(minLength: 0)
                Text(title).font(.headline).lineLimit(1)
                Text(subtitle).font(.caption).opacity(0.8).lineLimit(1)
                controls(size: 17)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(.white)
        }
    }

    private func artwork(side: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: side * 0.22, style: .continuous)
            .fill(.white.opacity(0.22))
            .frame(width: side, height: side)
            .overlay(Image(systemName: "music.note").font(.system(size: side * 0.45, weight: .semibold)))
    }

    private func controls(size: CGFloat) -> some View {
        HStack(spacing: 0) {
            Button(intent: CodaPreviousTrackIntent()) {
                Image(systemName: "backward.fill").font(.system(size: size)).frame(maxWidth: .infinity)
            }
            Button(intent: CodaTogglePlayPauseIntent()) {
                Image(systemName: playIcon).font(.system(size: size + 4)).frame(maxWidth: .infinity)
            }
            Button(intent: CodaNextTrackIntent()) {
                Image(systemName: "forward.fill").font(.system(size: size)).frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.plain)
    }
}
