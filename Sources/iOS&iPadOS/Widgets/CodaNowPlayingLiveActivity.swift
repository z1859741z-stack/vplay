import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct CodaNowPlayingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CodaNowPlayingAttributes.self) { context in
            CodaLockScreenActivityView(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    CodaArtworkView(data: state.artwork, side: 52, corner: 12)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Button(intent: CodaToggleLikeIntent()) {
                        Image(systemName: state.isLiked ? "heart.fill" : "heart")
                            .font(.title3)
                            .foregroundStyle(state.isLiked ? Color.pink : Color.white)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 6)
                    .padding(.top, 10)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.title).font(.headline).lineLimit(1)
                        Text(state.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        CodaProgressBar(state: state)
                        CodaTransportRow(isPlaying: state.isPlaying, size: 22)
                    }
                    .padding(.horizontal, 8)
                }
            } compactLeading: {
                CodaArtworkView(data: state.artwork, side: 22, corner: 6)
            } compactTrailing: {
                Image(systemName: state.isPlaying ? "waveform" : "pause.fill")
                    .foregroundStyle(.pink)
            } minimal: {
                CodaArtworkView(data: state.artwork, side: 22, corner: 11)
            }
            .keylineTint(.pink)
        }
    }
}

struct CodaLockScreenActivityView: View {
    let state: CodaNowPlayingAttributes.ContentState

    var body: some View {
        HStack(spacing: 12) {
            CodaArtworkView(data: state.artwork, side: 56, corner: 10)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(state.title).font(.headline).foregroundStyle(.white).lineLimit(1)
                        Text(state.artist).font(.subheadline).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button(intent: CodaToggleLikeIntent()) {
                        Image(systemName: state.isLiked ? "heart.fill" : "heart")
                            .foregroundStyle(state.isLiked ? Color.pink : Color.white)
                    }
                    .buttonStyle(.plain)
                }
                CodaProgressBar(state: state)
                CodaTransportRow(isPlaying: state.isPlaying, size: 20)
            }
        }
        .padding(14)
    }
}

struct CodaProgressBar: View {
    let state: CodaNowPlayingAttributes.ContentState

    var body: some View {
        Group {
            if state.duration > 1 {
                if state.isPlaying {
                    ProgressView(timerInterval: state.startDate...state.startDate.addingTimeInterval(state.duration),
                                 countsDown: false) {
                        EmptyView()
                    } currentValueLabel: {
                        EmptyView()
                    }
                } else {
                    ProgressView(value: min(state.elapsed, state.duration), total: state.duration)
                }
            } else {
                ProgressView(value: 0, total: 1)
            }
        }
        .progressViewStyle(.linear)
        .tint(.white)
    }
}

struct CodaTransportRow: View {
    let isPlaying: Bool
    let size: CGFloat

    var body: some View {
        HStack {
            Spacer()
            Button(intent: CodaPreviousTrackIntent()) {
                Image(systemName: "backward.fill").font(.system(size: size))
            }
            Spacer()
            Button(intent: CodaTogglePlayPauseIntent()) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill").font(.system(size: size + 6))
            }
            Spacer()
            Button(intent: CodaNextTrackIntent()) {
                Image(systemName: "forward.fill").font(.system(size: size))
            }
            Spacer()
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }
}

struct CodaArtworkView: View {
    let data: Data?
    let side: CGFloat
    let corner: CGFloat

    var body: some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [.pink, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note").font(.system(size: side * 0.45, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }
}
