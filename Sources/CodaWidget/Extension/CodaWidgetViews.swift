import AppIntents
import SwiftUI
import UIKit
import WidgetKit

// MARK: - Shared pieces

/// A cover from the App Group, or a soft placeholder.
struct CodaCover: View {
    let file: String?
    var radius: CGFloat = 12

    var body: some View {
        Group {
            if let url = CodaWidgetStore.fileURL(file), let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.08)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note").font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// As in the app: the blurred current cover, darkened with its own average tint.
struct CodaCoverBackground: View {
    let snapshot: CodaWidgetSnapshot?

    private var tint: Color {
        guard let t = snapshot?.tint, t.count == 3 else { return Color(red: 0.2, green: 0.2, blue: 0.24) }
        let color = UIColor(red: t[0], green: t[1], blue: t[2], alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return Color(hue: Double(h), saturation: Double(min(s * 1.15, 0.9)), brightness: Double(min(max(b, 0.22), 0.45)))
    }

    var body: some View {
        ZStack {
            tint
            if let url = CodaWidgetStore.fileURL(snapshot?.cover), let image = UIImage(contentsOfFile: url.path) {
                Color.clear.overlay {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                        .blur(radius: 28).scaleEffect(1.35)
                }
                .clipped()
                .opacity(0.55)
            }
            LinearGradient(colors: [tint.opacity(0.35), tint.opacity(0.85)], startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [.black.opacity(0.05), .black.opacity(0.45)], startPoint: .top, endPoint: .bottom)
        }
    }
}

/// Live progress: animates by itself from the song's start date while playing.
struct CodaProgressBar: View {
    let snapshot: CodaWidgetSnapshot

    var body: some View {
        Group {
            if snapshot.isPlaying, snapshot.duration > 0 {
                ProgressView(timerInterval: snapshot.startDate...snapshot.endDate, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
            } else {
                ProgressView(value: snapshot.duration > 0 ? min(snapshot.elapsed / snapshot.duration, 1) : 0)
            }
        }
        .progressViewStyle(.linear)
        .tint(.white)
        .labelsHidden()
    }
}

func codaTime(_ seconds: Double) -> String {
    let s = Int(max(0, seconds.isFinite ? seconds : 0))
    return String(format: "%d:%02d", s / 60, s % 60)
}

struct CodaControlButton<I: AppIntent>: View {
    let intent: I
    let symbol: String
    var size: CGFloat = 22

    var body: some View {
        Button(intent: intent) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size * 1.9, height: size * 1.6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct CodaEmptyState: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: "music.note").font(.system(size: 22, weight: .semibold))
            Spacer(minLength: 0)
            Text("Coda").font(.system(size: 16, weight: .bold))
            Text("还没有播放过歌曲").font(.system(size: 12, weight: .medium)).opacity(0.8)
            // Diagnostic: which App Group this widget resolved (compare with the app's 关于 page).
            Text(CodaWidgetStore.diagnostic)
                .font(.system(size: 9, weight: .regular)).opacity(0.45)
                .lineLimit(1).minimumScaleFactor(0.6)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(16)
    }
}

// MARK: - 正在播放 (small / medium / large)

struct CodaNowPlayingView: View {
    let entry: CodaEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .containerBackground(for: .widget) { CodaCoverBackground(snapshot: entry.snapshot) }
    }

    @ViewBuilder
    private var content: some View {
        if let snapshot = entry.snapshot, snapshot.hasTrack {
            switch family {
            case .systemSmall: small(snapshot)
            case .systemLarge: large(snapshot)
            default: medium(snapshot)
            }
        } else {
            CodaEmptyState()
        }
    }

    private func small(_ s: CodaWidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                CodaCover(file: s.cover, radius: 12).frame(width: 64, height: 64)
                Spacer(minLength: 0)
                Button(intent: CodaPlayPauseIntent()) {
                    Image(systemName: s.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(.white))
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 6)
            Text(s.title).font(.system(size: 15, weight: .bold)).lineLimit(1)
            Text(s.artist).font(.system(size: 12, weight: .medium)).opacity(0.8).lineLimit(1)
            CodaProgressBar(snapshot: s).padding(.top, 8)
        }
        .foregroundStyle(.white)
        .padding(16)
    }

    private func controls(_ s: CodaWidgetSnapshot) -> some View {
        HStack(spacing: 4) {
            CodaControlButton(intent: CodaPreviousTrackIntent(), symbol: "backward.fill")
            CodaControlButton(intent: CodaPlayPauseIntent(), symbol: s.isPlaying ? "pause.fill" : "play.fill", size: 26)
            CodaControlButton(intent: CodaNextTrackIntent(), symbol: "forward.fill")
            Spacer(minLength: 0)
            CodaControlButton(intent: CodaLikeTrackIntent(), symbol: s.isLiked ? "heart.fill" : "heart", size: 20)
        }
    }

    private func header(_ s: CodaWidgetSnapshot, cover: CGFloat, showsSource: Bool) -> some View {
        HStack(alignment: .top, spacing: 14) {
            CodaCover(file: s.cover, radius: 14).frame(width: cover, height: cover)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.title).font(.system(size: 17, weight: .bold)).lineLimit(1)
                Text(s.artist).font(.system(size: 13, weight: .medium)).opacity(0.85).lineLimit(1)
                if showsSource, !s.source.isEmpty {
                    Text(s.source).font(.system(size: 11, weight: .medium)).opacity(0.65).lineLimit(1)
                }
                Spacer(minLength: 0)
                controls(s)
            }
            .frame(height: cover)
        }
    }

    private func medium(_ s: CodaWidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            header(s, cover: 86, showsSource: true)
            CodaProgressBar(snapshot: s)
            HStack {
                if s.isPlaying {
                    Text(s.startDate, style: .timer).monospacedDigit()
                } else {
                    Text(codaTime(s.elapsed)).monospacedDigit()
                }
                Spacer()
                Text(codaTime(s.duration)).monospacedDigit()
            }
            .font(.system(size: 10, weight: .medium))
            .opacity(0.75)
        }
        .foregroundStyle(.white)
        .padding(14)
    }

    private func large(_ s: CodaWidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            header(s, cover: 100, showsSource: false)
            CodaProgressBar(snapshot: s)
            Text("接下来").font(.system(size: 14, weight: .bold)).padding(.top, 4)
            if s.upNext.isEmpty {
                Text("队列里没有更多歌曲").font(.system(size: 12, weight: .medium)).opacity(0.7)
            }
            ForEach(s.upNext.prefix(4), id: \.self) { item in
                Button(intent: CodaPlayQueueItemIntent(index: item.index, trackID: item.trackID)) {
                    HStack(spacing: 10) {
                        CodaCover(file: item.cover, radius: 8).frame(width: 40, height: 40)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            Text(item.artist).font(.system(size: 11, weight: .medium)).opacity(0.75).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(.white.opacity(0.18)))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(16)
    }
}

// MARK: - 汽水 · 上次播放 (small)

/// The current or last played song with one play / pause button that resumes
/// it (no song of its own choosing); the empty state only before any song.
struct CodaQishuiView: View {
    let entry: CodaEntry

    var body: some View {
        Group {
            if let s = entry.snapshot, s.hasTrack {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top) {
                        CodaCover(file: s.cover, radius: 12).frame(width: 60, height: 60)
                            .shadow(color: .black.opacity(0.2), radius: 6, y: 3)
                        Spacer(minLength: 0)
                        Button(intent: CodaPlayPauseIntent()) {
                            Image(systemName: s.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.black)
                                .frame(width: 40, height: 40)
                                .background(Circle().fill(.white))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 4)
                    Text(s.title).font(.system(size: 15, weight: .heavy)).lineLimit(1)
                    Text(s.artist).font(.system(size: 11, weight: .medium)).opacity(0.9).lineLimit(1)
                    Text(s.isPlaying ? "正在播放" : "上次播放 · 点按继续")
                        .font(.system(size: 10, weight: .medium)).opacity(0.75).padding(.top, 6)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(14)
            } else {
                CodaEmptyState()
            }
        }
        .containerBackground(for: .widget) {
            if entry.snapshot?.hasTrack == true {
                CodaCoverBackground(snapshot: entry.snapshot)
            } else {
                LinearGradient(colors: [Color(red: 1, green: 0.35, blue: 0.6), Color(red: 0.75, green: 0.3, blue: 0.85),
                                        Color(red: 0.5, green: 0.27, blue: 0.9)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
    }
}

// MARK: - Lock Screen

struct CodaAccessoryView: View {
    let entry: CodaEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular: circular
            default: rectangular
            }
        }
        .containerBackground(for: .widget) { AccessoryWidgetBackground() }
    }

    private var rectangular: some View {
        HStack(spacing: 8) {
            CodaCover(file: entry.snapshot?.cover, radius: 6).frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.snapshot?.hasTrack == true ? entry.snapshot!.title : "Coda")
                    .font(.system(size: 15, weight: .bold)).lineLimit(1)
                Text(entry.snapshot?.hasTrack == true ? entry.snapshot!.artist : "未在播放")
                    .font(.system(size: 12, weight: .medium)).opacity(0.75).lineLimit(1)
                if entry.snapshot?.hasTrack != true {
                    Text(CodaWidgetStore.diagnostic)
                        .font(.system(size: 9)).opacity(0.5).lineLimit(1).minimumScaleFactor(0.6)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var circular: some View {
        let s = entry.snapshot
        ZStack {
            if let s, s.hasTrack, s.isPlaying, s.duration > 0 {
                ProgressView(timerInterval: s.startDate...s.endDate, countsDown: false) {
                    EmptyView()
                } currentValueLabel: { EmptyView() }
                .progressViewStyle(.circular)
            } else {
                ProgressView(value: (s?.duration ?? 0) > 0 ? min((s?.elapsed ?? 0) / (s?.duration ?? 1), 1) : 0)
                    .progressViewStyle(.circular)
            }
            Button(intent: CodaPlayPauseIntent()) {
                Image(systemName: s?.isPlaying == true ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .bold))
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
    }
}
