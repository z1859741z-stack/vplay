import SwiftUI

#if os(iOS)
import UIKit

// The iOS / iPadOS 音乐库 layout: a compact profile card, a row of labeled
// shortcuts, the 「我喜欢的音乐」 card and the playlists as a list or a grid.
// macOS keeps `LibraryAccountHeader` and the cover grid.

/// The motion the library page shares, all dropped under Reduce Motion.
enum PhoneLibraryMotion {
    /// Press feedback and small state changes.
    static let press = Animation.spring(response: 0.3, dampingFraction: 0.82)
    /// The list ↔ grid morph and rows settling into a new order.
    static let morph = Animation.spring(response: 0.42, dampingFraction: 0.86)

    static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }

    @MainActor static func selectionHaptic() {
        UISelectionFeedbackGenerator().selectionChanged()
    }

    @MainActor static func lightHaptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

/// How the library shows its playlists on iOS; kept on this device.
enum PhoneLibraryPlaylistStyle: String {
    case list
    case grid

    static let storageKey = "libraryPlaylistStyle"
}

/// The library's cards, tiles and rows: a 0.96 press scale on the app's pulse press.
extension PrimitiveButtonStyle where Self == CardPressStyle {
    static var libraryPress: CardPressStyle { CardPressStyle(pressScale: 0.96) }
}

/// The surface every block of the library sits on.
struct PhoneLibrarySurface: ViewModifier {
    var cornerRadius: CGFloat = 20

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemBackground))
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

extension View {
    func phoneLibrarySurface(cornerRadius: CGFloat = 20) -> some View {
        modifier(PhoneLibrarySurface(cornerRadius: cornerRadius))
    }
}

// MARK: - Zoom into a playlist

/// Hands the playlist page the cover it was opened from, so iOS 18+ zooms it out
/// of that cover. Only the library sets it, right before it opens a playlist; the
/// page takes it once, and anything pushed later or from elsewhere pushes as usual.
@MainActor
enum LibraryZoomTransition {
    private struct Pending {
        let playlistID: Int
        let sourceID: String
        let namespace: Namespace.ID
        let date: Date
    }

    private static var pending: Pending?

    static func prepare(playlistID: Int, sourceID: String, namespace: Namespace.ID) {
        pending = Pending(playlistID: playlistID, sourceID: sourceID, namespace: namespace, date: Date())
    }

    /// The source for a playlist page being built now, consumed on read.
    static func take(for destination: Destination) -> (sourceID: String, namespace: Namespace.ID)? {
        guard let item = pending else { return nil }
        guard case .playlist(let id) = destination, id == item.playlistID,
              Date().timeIntervalSince(item.date) < 1.5 else { return nil }
        pending = nil
        return (item.sourceID, item.namespace)
    }
}

/// The pushed page's half of the zoom: kept for the page's whole life, so the
/// swipe back shrinks it into the same cover.
struct LibraryZoomDestination: ViewModifier {
    @State private var source: (sourceID: String, namespace: Namespace.ID)?

    init(destination: Destination) {
        _source = State(initialValue: LibraryZoomTransition.take(for: destination))
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if let source {
            if #available(iOS 18.0, *) {
                content.navigationTransition(.zoom(sourceID: source.sourceID, in: source.namespace))
            } else {
                content
            }
        } else {
            content
        }
    }
}

extension View {
    /// The cover a playlist page zooms out of, on iOS 18+.
    @ViewBuilder
    func libraryZoomSource(_ id: String, in namespace: Namespace.ID?) -> some View {
        if let namespace {
            if #available(iOS 18.0, *) {
                matchedTransitionSource(id: id, in: namespace) { source in
                    source.clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            } else {
                self
            }
        } else {
            self
        }
    }
}

// MARK: - Profile card

/// Every signed-in account in one compact card: the avatars, the first name,
/// the platforms on one small status line, and the remaining shortcuts behind •••.
struct PhoneLibraryProfileCard: View {
    let entries: [LibraryAccountEntry]
    let extras: [LibraryShortcut]
    let onLogin: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            avatars
            VStack(alignment: .leading, spacing: 3) {
                nameLine
                statusLine
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !extras.isEmpty { moreMenu }
        }
        .padding(14)
        .phoneLibrarySurface()
    }

    private var avatars: some View {
        let shown = Array(entries.prefix(3))
        return ZStack(alignment: .leading) {
            if shown.isEmpty {
                placeholder.frame(width: 52, height: 52).clipShape(Circle())
            }
            ForEach(Array(shown.enumerated()), id: \.element.id) { depth, entry in
                CachedAsyncImage(url: entry.avatarURL.flatMap(URL.init(string:))) { placeholder }
                    .frame(width: depth == 0 ? 52 : 26, height: depth == 0 ? 52 : 26)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(Color(uiColor: .secondarySystemBackground),
                                                   lineWidth: depth == 0 ? 0 : 2))
                    .offset(x: depth == 0 ? 0 : 34 + CGFloat(depth - 1) * 14, y: depth == 0 ? 0 : 16)
                    .zIndex(Double(-depth))
            }
        }
        .frame(width: 52 + (shown.count > 1 ? CGFloat(shown.count - 2) * 14 + 8 : 0), height: 52, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entries.isEmpty ? String(localized: "未登录") : entries.map(\.nickname).joined(separator: "、"))
    }

    private var placeholder: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            Image(systemName: "person.fill")
                .font(.system(size: 21))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var nameLine: some View {
        if let first = entries.first {
            Text(first.nickname)
                .font(.system(size: 17, weight: .bold))
                .lineLimit(1)
                .truncationMode(.tail)
        } else {
            Button(action: onLogin) {
                Text("登录 Coda")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
        }
    }

    private var statusLine: some View {
        HStack(spacing: 5) {
            if entries.isEmpty {
                Circle().fill(.secondary).frame(width: 6, height: 6)
                Text("未登录")
            } else {
                Circle().fill(Color(uiColor: .systemGreen)).frame(width: 6, height: 6)
                ForEach(entries) { PlatformMark(provider: $0.provider, size: 12) }
                Text(entries.map(\.provider.name).joined(separator: " · "))
                    .lineLimit(1)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private var moreMenu: some View {
        Menu {
            ForEach(extras) { extra in
                Button(action: extra.action) { Label(extra.title, systemImage: extra.icon) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 36, height: 36)
                .background(Circle().fill(Color(uiColor: .tertiarySystemBackground)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多操作")
    }
}

// MARK: - Shortcuts

/// The library's four labeled shortcuts. 新建 lists the platforms a playlist can
/// be created on, as the + menu did.
struct PhoneLibraryQuickActions {
    let hasCloud: Bool
    let onCloud: () -> Void
    let onRecents: () -> Void
    let onDownloads: () -> Void
    /// Playlists zoom out of their covers (iOS 18+, phone stacks only).
    var zoomsIntoPlaylists = false
}

struct PhoneLibraryQuickActionRow: View {
    let actions: PhoneLibraryQuickActions
    /// Platforms a playlist can be created on; empty dims 新建.
    var creatableProviders: [MusicProvider] = []
    var onCreate: (MusicProvider) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: actions.onCloud) { tile(String(localized: "云盘"), icon: "icloud") }
                .buttonStyle(.libraryPress)
                .disabled(!actions.hasCloud)
                .opacity(actions.hasCloud ? 1 : 0.4)
                .accessibilityIdentifier("profileCloud")
            Button(action: actions.onRecents) { tile(String(localized: "最近"), icon: "clock") }
                .buttonStyle(.libraryPress)
            Button(action: actions.onDownloads) { tile(String(localized: "下载"), icon: "arrow.down.circle") }
                .buttonStyle(.libraryPress)
            createTile
        }
    }

    @ViewBuilder
    private var createTile: some View {
        if creatableProviders.isEmpty {
            tile(String(localized: "新建"), icon: "plus")
                .opacity(0.4)
                .accessibilityLabel("新建歌单")
        } else {
            Menu {
                Section("新建歌单") {
                    ForEach(creatableProviders) { provider in
                        Button(provider.name) { onCreate(provider) }
                    }
                }
            } label: {
                tile(String(localized: "新建"), icon: "plus")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("新建歌单")
        }
    }

    private func tile(_ title: String, icon: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(height: 24)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .phoneLibrarySurface(cornerRadius: 16)
    }
}

// MARK: - 我喜欢的音乐

/// The liked-songs list as a wide card over its own cover, with a play button.
///
/// Layout is driven only by the text column and the fixed 126pt height: every
/// image sits in `.background` / `.overlay` inside a fixed or proposed frame.
/// (A `.fill` artwork given `maxHeight: .infinity` inside the card's ZStack used
/// to report a full-width square height, inflating the card to ~350pt so the
/// 120pt clip showed only its middle: no title, no subtitle, no gradient.)
struct PhoneLibraryLikedCard: View {
    let entry: LibraryPlaylistEntry
    let showsPlatform: Bool
    let onOpen: () -> Void
    let onPlay: () -> Void

    private static let height: CGFloat = 126
    private static let coverSize: CGFloat = 84
    /// Play button (44) + its 16pt inset + an 8pt gap before the cover.
    private static let coverTrailing: CGFloat = 68

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 0) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 22, weight: .semibold))
                Spacer(minLength: 0)
                // Always 「我喜欢的音乐」, whatever the platform calls the list.
                Text("我喜欢的音乐")
                    .font(.system(size: 19, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(subtitle)
                    .font(.system(size: 13, weight: .medium))
                    .opacity(0.85)
                    .lineLimit(1)
                    .padding(.top, 2)
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
            .padding(16)
            .padding(.trailing, Self.coverSize + Self.coverTrailing - 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .frame(height: Self.height)
            .background { background }
            .overlay(alignment: .trailing) { cover }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.libraryPress)
        .overlay(alignment: .bottomTrailing) { playButton }
        .accessibilityElement(children: .contain)
    }

    private var subtitle: String {
        let count = String(localized: "\(entry.playlist.trackCount) 首")
        return "\(count) · \(entry.provider.name)"
    }

    /// The vivid pink → purple gradient, with the cover only as a faint blurred wash.
    private var background: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 1, green: 0.216, blue: 0.373),
                                    Color(red: 0.749, green: 0.165, blue: 0.541),
                                    Color(red: 0.369, green: 0.231, blue: 0.839)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Color.clear
                .overlay {
                    PlaylistArtwork(playlist: entry.playlist, pixelSize: 256)
                        .blur(radius: 22)
                        .scaleEffect(1.4)
                }
                .clipped()
                .opacity(0.28)
            LinearGradient(colors: [.clear, .black.opacity(0.16)],
                           startPoint: .top, endPoint: .bottom)
        }
        .environment(\.colorScheme, .dark)
        .accessibilityHidden(true)
    }

    /// The real cover, upright-ish and fully inside the card, left of the play button.
    private var cover: some View {
        Color.clear
            .frame(width: Self.coverSize, height: Self.coverSize)
            .overlay { PlaylistArtwork(playlist: entry.playlist, pixelSize: 256) }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
            .rotationEffect(.degrees(4))
            .padding(.trailing, Self.coverTrailing)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var playButton: some View {
        Button(action: onPlay) {
            Image(systemName: "play.fill")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.black)
                .frame(width: 44, height: 44)
                .background(Circle().fill(.white))
                .contentShape(Circle())
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        }
        .buttonStyle(.pressable)
        .padding(16)
        .accessibilityLabel("播放")
    }
}

// MARK: - Playlist rows and tiles

/// One playlist as an inset-grouped row: 56pt cover, one-line title, 「N 首」, chevron.
struct PhoneLibraryPlaylistRow: View {
    let entry: LibraryPlaylistEntry
    let showsPlatform: Bool
    let namespace: Namespace.ID
    let zoomNamespace: Namespace.ID?

    var body: some View {
        HStack(spacing: 12) {
            PlaylistArtwork(playlist: entry.playlist, pixelSize: 168)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .matchedGeometryEffect(id: "cover:\(entry.id)", in: namespace)
                .libraryZoomSource(entry.id, in: zoomNamespace)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.playlist.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .matchedGeometryEffect(id: "title:\(entry.id)", in: namespace, properties: .position)
                PhoneLibraryCountLine(entry: entry, showsPlatform: showsPlatform, size: 13)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// One playlist as a grid tile: a rounded cover and a one-line title.
struct PhoneLibraryPlaylistTile: View {
    let entry: LibraryPlaylistEntry
    let showsPlatform: Bool
    let namespace: Namespace.ID
    let zoomNamespace: Namespace.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    PlaylistArtwork(playlist: entry.playlist, pixelSize: 384)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .matchedGeometryEffect(id: "cover:\(entry.id)", in: namespace)
                .libraryZoomSource(entry.id, in: zoomNamespace)
            Text(entry.playlist.name)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.top, 7)
                .matchedGeometryEffect(id: "title:\(entry.id)", in: namespace, properties: .position)
            PhoneLibraryCountLine(entry: entry, showsPlatform: showsPlatform, size: 12)
                .padding(.top, 1)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// 「N 首」, with the platform's mark once more than one platform is signed in.
struct PhoneLibraryCountLine: View {
    let entry: LibraryPlaylistEntry
    let showsPlatform: Bool
    let size: CGFloat

    var body: some View {
        HStack(spacing: 4) {
            if showsPlatform { PlatformMark(provider: entry.provider, size: size - 1) }
            Text("\(entry.playlist.trackCount) 首")
                .monospacedDigit()
        }
        .font(.system(size: size, weight: .regular))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

/// Rows slide up and fade in once, on the page's first appearance: at most
/// 80ms of stagger over a 170ms ease, so the whole entrance stays under 250ms.
struct PhoneLibraryEntrance: ViewModifier {
    let index: Int
    let isShown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(isShown ? 1 : 0)
            .offset(y: isShown || reduceMotion ? 0 : 8)
            .animation(reduceMotion ? .easeOut(duration: 0.15)
                                    : .easeOut(duration: 0.17).delay(Double(min(index, 8)) * 0.01),
                       value: isShown)
    }
}
#endif
