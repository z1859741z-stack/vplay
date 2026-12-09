import Combine
import Foundation
import MediaPlayer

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
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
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
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        #if os(iOS)
        // Dislike feedback mirrors the FM trash button (CarPlay shows the same
        // control only in FM mode), so it is enabled only while FM plays.
        center.dislikeCommand.localizedTitle = "不喜欢"
        center.dislikeCommand.localizedShortTitle = "不喜欢"
        center.dislikeCommand.isEnabled = player.isFMMode
        center.dislikeCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            guard player.isFMMode else { return .commandFailed }
            player.fmTrash()
            return .success
        }
        player.$isFMMode
            .removeDuplicates()
            .sink { center.dislikeCommand.isEnabled = $0 }
            .store(in: &playbackStateCancellables)
        // Coda has no user-facing speed setting (AutoMix owns the engine rate),
        // so the speed command stays off instead of offering a dead control.
        center.changePlaybackRateCommand.isEnabled = false
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        // Keep the Live Activity / widgets in step with the heart state when it
        // changes from anywhere in the app.
        AccountStore.shared.objectWillChange
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { _ in
                MainActor.assumeIsolated { NowPlayingManager.shared.refreshLikeState() }
            }
            .store(in: &playbackStateCancellables)
        #endif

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
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
        publishSnapshot()
    }

    /// Queue position for the system Now Playing info (lock screen, CarPlay).
    private func applyQueuePosition() {
        #if os(iOS)
        guard let player, !player.isFMMode else {
            info.removeValue(forKey: MPNowPlayingInfoPropertyPlaybackQueueIndex)
            info.removeValue(forKey: MPNowPlayingInfoPropertyPlaybackQueueCount)
            return
        }
        let count = player.activeQueue.count
        if count > 0, player.currentIndex >= 0, player.currentIndex < count {
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = player.currentIndex
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = count
        }
        #endif
    }

    /// Hands the current state to the app target's Live Activity and widgets.
    private func publishSnapshot() {
        #if os(iOS)
        guard let player, let track = player.currentTrack, !info.isEmpty else {
            CodaSystemControls.publish(nil)
            return
        }
        let rate = info[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0
        let elapsed = info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? 0
        let duration = info[MPMediaItemPropertyPlaybackDuration] as? Double ?? track.duration
        CodaSystemControls.publish(CodaNowPlayingSnapshot(
            trackID: track.id,
            title: track.name,
            artist: track.artistNames,
            album: track.album.name,
            artworkURL: track.album.picUrl?.resizedImageURL(300),
            isPlaying: rate > 0,
            elapsed: elapsed,
            duration: duration,
            timestamp: Date(),
            isLiked: AccountStore.shared.isLiked(track.id),
            queueIndex: player.currentIndex,
            queueCount: player.activeQueue.count))
        #endif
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
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        applyQueuePosition()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
        refreshLikeState()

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
        publishSnapshot()
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
        #if os(iOS)
        CodaSystemControls.publish(nil)
        #endif
    }
}
