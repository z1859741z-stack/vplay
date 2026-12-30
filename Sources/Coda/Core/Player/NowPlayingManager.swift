import Combine
import Foundation
import MediaPlayer
#if os(iOS)
import Darwin
import UIKit
#endif

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]

    private init() {}

    func attach(to player: PlayerService) {
        self.player = player
        playbackStateCancellables.removeAll()
        #if os(iOS)
        // Re-point the now-playing parent app whenever Coda comes back to the
        // foreground (see NowPlayingParentFix).
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { _ in NowPlayingParentFix.apply() }
            .store(in: &playbackStateCancellables)
        #endif
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { Haptics.withoutFeedback { player.togglePlayPause() } }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { Haptics.withoutFeedback { player.togglePlayPause() } }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote togglePlayPause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            Haptics.withoutFeedback { player.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            Haptics.withoutFeedback { player?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            Haptics.withoutFeedback { player?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        // Locked, the app is in the background: without a background-task
        // assertion it can be suspended the moment this handler returns
        // (always when paused), so the like request never finished, the
        // platform's in-flight guard stayed set and later taps were dropped,
        // and the heart only changed after a round trip that never came.
        // Now: the tap means the opposite of the heart the user saw, so a
        // stale heart only resyncs instead of inverting the tap; the heart
        // flips at once, and the app stays awake until the platform answers.
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            let wantsLike = !MPRemoteCommandCenter.shared().likeCommand.isActive
            PlaybackDiagnostics.note("remote like want=\(wantsLike) liked=\(AccountStore.shared.isLiked(track.id))")
            guard AccountStore.shared.isLiked(track.id) != wantsLike else {
                NowPlayingManager.shared.refreshLikeState(force: true)
                return .success
            }
            let activity = RemoteCommandActivity(name: "Coda like from lock screen")
            Task { @MainActor in
                defer { activity.end() }
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState(force: true)
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)
    }

    /// Reflects the current track's hearted state on the like command.
    /// MediaRemote only redraws the lock screen / Control Center heart when
    /// the now-playing info is published again, so a change re-publishes it.
    func refreshLikeState(force: Bool = false, republish: Bool = true) {
        let command = MPRemoteCommandCenter.shared().likeCommand
        let liked = player?.currentTrack.map { AccountStore.shared.isLiked($0.id) } ?? false
        let changed = command.isActive != liked
        command.isActive = liked
        let title = liked ? String(localized: "取消喜欢") : String(localized: "喜欢")
        command.localizedTitle = title
        command.localizedShortTitle = title
        guard republish, changed || force, let player, player.currentTrack != nil, !info.isEmpty else { return }
        // Fresh position, so re-publishing never moves the lock-screen scrubber.
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.progress
        info[MPNowPlayingInfoPropertyPlaybackRate] = player.isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        NowPlayingParentFix.apply()
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        // The heart's state rides along with this publish.
        refreshLikeState(republish: false)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
        NowPlayingParentFix.apply()
        // The local origin may only exist once the system has taken the
        // published info; point it at this app again on the next runloop.
        DispatchQueue.main.async { NowPlayingParentFix.apply() }

        artworkTask?.cancel()
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        guard let url = track.album.picUrl?.resizedImageURL(1024) else { return }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                NowPlayingParentFix.apply()
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        NowPlayingParentFix.apply()
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}

/// Tapping the song in the Dynamic Island, Control Center, or on the lock
/// screen opens the app MediaRemote holds as the now-playing origin's
/// parent application. That parent comes from the signing provisioning
/// profile's App ID, so on a self-signed install whose bundle ID was kept
/// as-is while the certificate carries a different App ID, the tap opens
/// the signing tool — or nothing (upstream Coda #45/#49/#65/#117). Point
/// the parent at the bundle ID actually installed on disk.
///
/// There is no public API for this; the two MediaRemote functions are
/// resolved dynamically and every step fails silently, leaving stock
/// behaviour untouched where they are unavailable. Same approach as
/// YTMACE's fix for sideloaded installs.
///
/// Ported from CHE-Music (AGPL-3.0, same license as Coda), commit
/// https://github.com/davi11ww/CHE-Music/commit/6f7778695cc1832e3dac5575611c25e5033f2122
enum NowPlayingParentFix {
    #if os(iOS)
    private typealias GetLocalOrigin = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias SetParentApplication = @convention(c) (UnsafeMutableRawPointer, CFString) -> Void

    /// The bundle ID in the installed Info.plist — signing tools may have
    /// rewritten it after build time, so read the file, not the bundle.
    private static let installedBundleID: String? = {
        let plist = Bundle.main.bundlePath + "/Info.plist"
        if let id = NSDictionary(contentsOfFile: plist)?["CFBundleIdentifier"] as? String,
           !id.isEmpty {
            return id
        }
        return Bundle.main.bundleIdentifier
    }()

    private static let mediaRemote: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY)

    private static let getLocalOrigin: GetLocalOrigin? = {
        guard let mediaRemote, let symbol = dlsym(mediaRemote, "MRMediaRemoteGetLocalOrigin")
        else { return nil }
        return unsafeBitCast(symbol, to: GetLocalOrigin.self)
    }()

    private static let setParentApplication: SetParentApplication? = {
        guard let mediaRemote, let symbol = dlsym(mediaRemote, "MRMediaRemoteSetParentApplication")
        else { return nil }
        return unsafeBitCast(symbol, to: SetParentApplication.self)
    }()
    #endif

    static func apply() {
        #if os(iOS)
        guard let installedBundleID, let getLocalOrigin, let setParentApplication,
              let origin = getLocalOrigin() else { return }
        setParentApplication(origin, installedBundleID as CFString)
        #endif
    }
}

/// Keeps the app running while a lock-screen command's async work finishes.
@MainActor
private final class RemoteCommandActivity {
    #if os(iOS)
    private var token: UIBackgroundTaskIdentifier = .invalid
    #endif

    init(name: String) {
        #if os(iOS)
        token = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
        #endif
    }

    func end() {
        #if os(iOS)
        guard token != .invalid else { return }
        UIApplication.shared.endBackgroundTask(token)
        token = .invalid
        #endif
    }
}
