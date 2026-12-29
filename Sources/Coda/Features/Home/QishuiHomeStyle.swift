#if os(iOS)
import SwiftUI

/// Metrics and pieces of the 汽水 home page on iPhone and iPad: a full-width
/// hero, compact listening-mode tiles and a single-row radio carousel.
/// Layout only — every piece is handed its data and actions by its caller.
enum QishuiHomeStyle {
    static let heroAspectRatio: CGFloat = 4.0 / 3.0
    static let heroCornerRadius: CGFloat = 22

    static let modeRows = 2
    static let modeSpacing: CGFloat = 10
    static let modeTileHeight: CGFloat = 64
    static let modeCornerRadius: CGFloat = 16

    static let radioSpacing: CGFloat = 12
    static let radioCornerRadius: CGFloat = 16

    /// Three whole columns and a small peek of the fourth on every iPhone;
    /// wider windows keep the tile readable and simply show more columns.
    static func modeTileWidth(available: CGFloat, inset: CGFloat) -> CGFloat {
        guard available > 0 else { return 112 }
        let peek: CGFloat = 28
        let width = (available - inset - 3 * modeSpacing - peek) / 3
        return min(max(width, 100), 136).rounded(.down)
    }

    /// Two whole cards and a peek of the third on iPhone.
    static func radioCardWidth(available: CGFloat, inset: CGFloat) -> CGFloat {
        guard available > 0 else { return 152 }
        let peek: CGFloat = 44
        let width = (available - inset - 2 * radioSpacing - peek) / 2
        return min(max(width, 132), 160).rounded(.down)
    }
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
            .aspectRatio(QishuiHomeStyle.heroAspectRatio, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .background(provider.palette[2])
            .overlay { CachedAsyncImage(url: coverURL) }
            .overlay {
                LinearGradient(stops: [.init(color: .black.opacity(0), location: 0.38),
                                       .init(color: .black.opacity(0.28), location: 0.62),
                                       .init(color: .black.opacity(0.62), location: 1)],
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
                .font(.footnote.weight(.semibold))
                .opacity(0.78)
                .lineLimit(1)
            Text(headline)
                .font(.title2.bold())
                .lineLimit(1)
            Text(detail)
                .font(.subheadline)
                .opacity(0.85)
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.18), radius: 6, y: 1)
        .padding(.leading, 20)
        // Room for the play button on the trailing edge.
        .padding(.trailing, 84)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var mark: some View {
        HStack(spacing: 5) {
            PlatformMark(provider: provider, size: 15)
            Text(provider.shortName).font(.system(size: 13, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(.white)
        .opacity(0.9)
        .shadow(color: .black.opacity(0.35), radius: 4)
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
        .padding(.trailing, 18)
        .padding(.bottom, 18)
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
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 4) {
                    icon
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 21, height: 21)
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                    Spacer(minLength: 0)
                    indicator(tint: tint)
                }
                Spacer(minLength: 2)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 9)
            .frame(width: width, height: height, alignment: .leading)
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
    private func background(mood: ListeningModeMood, dark: Bool, shape: RoundedRectangle) -> some View {
        let strength: Double = isActive ? 1.6 : 1
        return shape
            .fill(Color(uiColor: .secondarySystemBackground))
            .overlay {
                shape.fill(LinearGradient(colors: [mood.palette[0].opacity((dark ? 0.30 : 0.15) * strength),
                                                   mood.palette[3].opacity((dark ? 0.12 : 0.06) * strength)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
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
                .scaleEffect(0.85, anchor: .topTrailing)
        }
    }
}

// MARK: - Radio

/// One row of square radio covers that snaps card by card.
struct QishuiRadioCarousel<Card: View>: View {
    let playlists: [PlaylistSummary]
    @ViewBuilder let card: (PlaylistSummary, CGFloat) -> Card
    @State private var availableWidth: CGFloat = 0

    var body: some View {
        let inset = Theme.Layout.contentInset
        let width = QishuiHomeStyle.radioCardWidth(available: availableWidth, inset: inset)
        ScenePreservingScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: QishuiHomeStyle.radioSpacing) {
                ForEach(playlists) { playlist in card(playlist, width) }
            }
            .qishuiSnapTargets(inset: inset)
        }
        .qishuiSnapping(inset: inset)
        .compatScrollClipDisabled()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("qishuiRadioCarousel")
    }
}
#endif
