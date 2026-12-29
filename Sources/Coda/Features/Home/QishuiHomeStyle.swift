#if os(iOS)
import SwiftUI

/// Metrics and pieces of the 汽水 home page on iPhone and iPad: a full-width
/// hero, compact listening-mode tiles and a single-row radio carousel.
/// Layout only — every piece is handed its data and actions by its caller.
enum QishuiHomeStyle {
    static let heroHeight: CGFloat = 228
    static let heroCornerRadius: CGFloat = 22

    static let modeRows = 2
    static let modeSpacing: CGFloat = 10
    static let modeTileWidth: CGFloat = 128
    static let modeTileHeight: CGFloat = 64
    static let modeCornerRadius: CGFloat = 16
    static let modeIconSide: CGFloat = 32

    static let radioCardWidth: CGFloat = 150
    static let radioSpacing: CGFloat = 14
    static let radioCornerRadius: CGFloat = 14
}

extension View {
    /// Snaps a horizontal shelf to whole items, aligned with the page margin.
    /// The margin moves into the scroll view's content margins (iOS 17+), so
    /// a snapped item lines up with the section header instead of the screen edge.
    @ViewBuilder
    func qishuiSnapping(inset: CGFloat) -> some View {
        if #available(iOS 17.0, *) {
            self.contentMargins(.horizontal, inset, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
        } else {
            self
        }
    }

    /// Marks the items of a `qishuiSnapping` shelf; pads them on iOS 16, which has no content margins.
    @ViewBuilder
    func qishuiSnapTargets(inset: CGFloat) -> some View {
        if #available(iOS 17.0, *) {
            self.scrollTargetLayout()
        } else {
            self.padding(.horizontal, inset)
        }
    }
}

// MARK: - Hero

/// 「汽水推荐」 as a full-width card: the artwork, a soft scrim, and the words on it.
/// The single play button sits outside, in `AggregateFeatureCard`, so it keeps its taps.
struct QishuiHeroCard: View {
    let provider: MusicProvider
    let coverURL: URL?
    let headline: String
    let caption: String
    let detail: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: QishuiHomeStyle.heroCornerRadius, style: .continuous)
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: QishuiHomeStyle.heroHeight)
            .background(provider.palette[2])
            .overlay { CachedAsyncImage(url: coverURL) }
            .overlay {
                LinearGradient(stops: [.init(color: .black.opacity(0), location: 0.35),
                                       .init(color: .black.opacity(0.3), location: 0.62),
                                       .init(color: .black.opacity(0.72), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .overlay(alignment: .bottomLeading) { labels }
            .overlay(alignment: .topLeading) { mark }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5) }
            .contentShape(shape)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(provider.name)，\(headline)，\(detail)")
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(caption)
                .font(.caption.weight(.medium))
                .opacity(0.66)
                .lineLimit(1)
            Text(headline)
                .font(.title2.bold())
                .lineLimit(1)
            Text(detail)
                .font(.footnote)
                .opacity(0.75)
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.18), radius: 6, y: 1)
        .padding(.leading, 18)
        // Room for the play button on the trailing edge.
        .padding(.trailing, 80)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var mark: some View {
        HStack(spacing: 5) {
            PlatformMark(provider: provider, size: 13)
            Text(provider.shortName).font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial.opacity(0.9), in: Capsule())
        .environment(\.colorScheme, .dark)
        .padding(.top, 16)
        .padding(.leading, 18)
    }
}

/// The hero's one play button.
struct QishuiHeroPlayButton: View {
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.black)
                .offset(x: 1.5)
                .frame(width: 50, height: 50)
                .background(.white, in: Circle())
                .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle(pressScale: reduceMotion ? 1 : 0.92))
        // The card itself offers playing as an accessibility action.
        .accessibilityHidden(true)
        .padding(.trailing, 16)
        .padding(.bottom, 16)
    }
}

// MARK: - Listening modes

/// A listening mode as a small tinted tile: its icon, its name, and — when it
/// is the mode playing — a ring and playing bars in the mode's own color.
struct QishuiModeTile: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.mode == rhs.mode && lhs.icon == rhs.icon
            && lhs.status == rhs.status && lhs.width == rhs.width && lhs.height == rhs.height
    }

    let title: String
    let mode: String
    let icon: Image
    let status: ListeningModeCard.Status
    let width: CGFloat
    let height: CGFloat
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isCurrent: Bool { if case .current = status { return true } else { return false } }
    private var isActive: Bool { status != .idle }

    var body: some View {
        let mood = ListeningModeMood(mode: mode)
        let dark = colorScheme == .dark
        let tint = dark ? mood.palette[1] : mood.palette[2]
        let shape = RoundedRectangle(cornerRadius: QishuiHomeStyle.modeCornerRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 9) {
                icon
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                    .foregroundStyle(tint)
                    .frame(width: QishuiHomeStyle.modeIconSide, height: QishuiHomeStyle.modeIconSide)
                    .background(mood.palette[0].opacity(dark ? 0.24 : 0.15),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .frame(width: width, height: height, alignment: .leading)
            .overlay(alignment: .topTrailing) { indicator(tint: tint).padding(.top, 9).padding(.trailing, 10) }
            .background { background(mood: mood, dark: dark, shape: shape) }
            .overlay {
                if isActive {
                    shape.strokeBorder(tint.opacity(dark ? 0.9 : 0.75), lineWidth: 1.5)
                } else {
                    shape.strokeBorder(.primary.opacity(dark ? 0.07 : 0.05), lineWidth: 0.5)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(PressableButtonStyle(pressScale: reduceMotion ? 1 : 0.96))
        .contentShape(.hoverEffect, shape)
        .hoverEffect(.highlight)
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: status)
        .accessibilityLabel(title)
        .accessibilityHint("播放此场景的推荐歌曲")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    /// The mood's colors, softened: a quiet wash over the grouped surface,
    /// a little stronger for the mode that is playing.
    @ViewBuilder
    private func background(mood: ListeningModeMood, dark: Bool, shape: RoundedRectangle) -> some View {
        shape
            .fill(Color(uiColor: .secondarySystemBackground))
            .overlay {
                if isActive {
                    shape.fill(LinearGradient(colors: [mood.palette[0].opacity(dark ? 0.22 : 0.12),
                                                       mood.palette[3].opacity(dark ? 0.08 : 0.04)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing))
                }
            }
    }

    @ViewBuilder
    private func indicator(tint: Color) -> some View {
        switch status {
        case .idle:
            EmptyView()
        case .loading:
            ProgressView().controlSize(.mini).tint(tint)
        case .current(let isPlaying):
            PlayingIndicator(animating: isPlaying && !reduceMotion, color: tint)
                .scaleEffect(0.7, anchor: .topTrailing)
        }
    }
}

// MARK: - Radio

/// One row of square radio covers that snaps card by card.
struct QishuiRadioCarousel<Card: View>: View {
    let playlists: [PlaylistSummary]
    @ViewBuilder let card: (PlaylistSummary, CGFloat) -> Card

    var body: some View {
        let inset = Theme.Layout.contentInset
        let width = QishuiHomeStyle.radioCardWidth
        ScenePreservingScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: QishuiHomeStyle.radioSpacing) {
                ForEach(playlists) { playlist in card(playlist, width) }
            }
            .qishuiSnapTargets(inset: inset)
        }
        .qishuiSnapping(inset: inset)
        .compatScrollClipDisabled()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("qishuiRadioCarousel")
    }
}
#endif
