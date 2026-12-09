#if os(iOS)
import Combine
import Foundation
import UIKit

/// What the app target needs to know about the current song, for system
/// surfaces that live outside CodaCore (Live Activity, widgets, App Intents).
public struct CodaNowPlayingSnapshot: Equatable, Sendable {
    public var trackID: Int
    public var title: String
    public var artist: String
    public var album: String
    public var artworkURL: URL?
    public var isPlaying: Bool
    /// Elapsed playback time as of `timestamp`.
    public var elapsed: TimeInterval
    public var duration: TimeInterval
    public var timestamp: Date
    public var isLiked: Bool
    public var queueIndex: Int
    public var queueCount: Int
}

public enum CodaSystemControlError: Error, LocalizedError {
    case emptyQuery
    case noResults(String)
    case nothingPlaying

    public var errorDescription: String? {
        switch self {
        case .emptyQuery: return "没有说要播放哪首歌"
        case .noResults(let query): return "没有找到“\(query)”"
        case .nothingPlaying: return "当前没有正在播放的歌曲"
        }
    }
}

/// Public façade over the internal player for the app target's system
/// integrations. Everything here only forwards to the existing player
/// actions, so system controls behave exactly like the in-app buttons.
@MainActor
public enum CodaSystemControls {
    static let feed = CurrentValueSubject<CodaNowPlayingSnapshot?, Never>(nil)

    public static var snapshotPublisher: AnyPublisher<CodaNowPlayingSnapshot?, Never> {
        feed.eraseToAnyPublisher()
    }

    public static var currentSnapshot: CodaNowPlayingSnapshot? { feed.value }

    /// Touching the player brings up the audio session and restores the last
    /// session, which an intent launch in the background needs first.
    public static func prepare() { _ = PlayerService.shared }

    public static var hasCurrentTrack: Bool { PlayerService.shared.hasCurrentTrack }
    public static var isPlaying: Bool { PlayerService.shared.isPlaying }

    public static func togglePlayPause() { PlayerService.shared.togglePlayPause() }

    public static func play() {
        let player = PlayerService.shared
        if !player.isPlaying { player.togglePlayPause() }
    }

    public static func pause() {
        let player = PlayerService.shared
        if player.isPlaying { player.pause() }
    }

    public static func next() { PlayerService.shared.next() }
    public static func previous() { PlayerService.shared.previous() }

    public static func showNowPlaying() {
        let player = PlayerService.shared
        guard player.hasCurrentTrack else { return }
        player.showNowPlaying = true
    }

    /// Toggles 喜欢 on the current song, the same action as the heart button.
    /// Returns the new state, or nil when nothing is playing.
    @discardableResult
    public static func toggleLikeCurrent() async -> Bool? {
        guard let track = PlayerService.shared.currentTrack else { return nil }
        await AccountStore.shared.toggleLike(trackID: track.id)
        NowPlayingManager.shared.refreshLikeState()
        return AccountStore.shared.isLiked(track.id)
    }

    /// Searches the same way the in-app search does (aggregated across the
    /// enabled platforms when aggregation is on, otherwise the current
    /// platform) and plays the best playable song.
    /// - Returns: "歌名 - 歌手" of the song that started.
    public static func searchAndPlay(_ query: String) async throws -> String {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { throw CodaSystemControlError.emptyQuery }
        let result: NeteaseAPI.SearchResult
        if !AggregateMode.shared.searchProviders.isEmpty {
            result = try await AggregateSearch().search(keyword, .songs, 20, 0)
        } else {
            result = try await NeteaseAPI.search(keyword, type: .songs, limit: 20, offset: 0)
        }
        guard let songs = result.songs, !songs.isEmpty else {
            throw CodaSystemControlError.noResults(keyword)
        }
        let pick = songs.first(where: AggregateSearch.isPlayable) ?? songs[0]
        PlayerService.shared.play(tracks: [pick], source: .none)
        return "\(pick.name) - \(pick.artistNames)"
    }

    /// The app's own image cache, so system surfaces reuse downloaded covers.
    public static func artwork(for url: URL) async -> UIImage? {
        await ImageCache.shared.image(for: url)
    }

    // MARK: - Feed

    static func publish(_ snapshot: CodaNowPlayingSnapshot?) {
        guard feed.value != snapshot else { return }
        feed.send(snapshot)
    }
}

/// Light haptics for the transport and heart buttons. Visual output is
/// unchanged; the system ignores these while the app is in the background.
@MainActor
enum CodaHaptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)

    static func tap() { light.impactOccurred() }
    static func confirm() { medium.impactOccurred() }
}
#endif
