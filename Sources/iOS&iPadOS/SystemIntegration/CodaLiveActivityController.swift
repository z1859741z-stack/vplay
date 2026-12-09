// Drives the now-playing Live Activity (lock screen + Dynamic Island) and the
// optional widget hand-off from the player's public snapshot feed.
import ActivityKit
import Combine
import CodaCore
import UIKit
import WidgetKit

enum CodaLiveActivitySettings {
    private static let key = "coda.liveActivity.enabled"
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

@available(iOS 16.2, *)
@MainActor
final class CodaLiveActivityController {
    static let shared = CodaLiveActivityController()

    private typealias State = CodaNowPlayingAttributes.ContentState
    private var activity: Activity<CodaNowPlayingAttributes>?
    private var lastState: State?
    private var trackID: Int?
    private var artwork: Data?
    private var artworkTask: Task<Void, Never>?
    private var lastRequestFailure: Date?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        // Activities left over from a previous run (crash, force quit) would
        // otherwise show a stale song until the system expires them.
        for stale in Activity<CodaNowPlayingAttributes>.activities {
            Task { await stale.end(nil, dismissalPolicy: .immediate) }
        }
        CodaSystemControls.snapshotPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] snapshot in
                MainActor.assumeIsolated { self?.handle(snapshot) }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.lastRequestFailure = nil
                    self?.handle(CodaSystemControls.currentSnapshot)
                }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.endAll(wait: true) }
            }
            .store(in: &cancellables)
    }

    func settingChanged() {
        handle(CodaSystemControls.currentSnapshot)
    }

    private func handle(_ snapshot: CodaNowPlayingSnapshot?) {
        CodaWidgetBridge.update(snapshot)
        guard let snapshot, CodaLiveActivitySettings.enabled else {
            endAll(wait: false)
            return
        }
        if snapshot.trackID != trackID {
            trackID = snapshot.trackID
            artwork = nil
            loadArtwork(snapshot.artworkURL, for: snapshot.trackID)
        }
        let state = makeState(snapshot)

        if let activity, activity.activityState == .active {
            if let lastState, Self.isSame(lastState, state) { return }
            push(state, to: activity)
            return
        }
        activity = nil
        // Start only once something actually plays; resume a paused session
        // from the app or the system controls first.
        guard snapshot.isPlaying, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if let failure = lastRequestFailure, Date().timeIntervalSince(failure) < 15 { return }
        do {
            activity = try Activity.request(
                attributes: CodaNowPlayingAttributes(),
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil)
            lastState = state
        } catch {
            // Usually: app not in the foreground, or Live Activities turned off.
            lastRequestFailure = Date()
        }
    }

    private func push(_ state: State, to activity: Activity<CodaNowPlayingAttributes>) {
        lastState = state
        Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
    }

    private func endAll(wait: Bool) {
        artworkTask?.cancel()
        let running = Activity<CodaNowPlayingAttributes>.activities
        activity = nil
        lastState = nil
        trackID = nil
        guard !running.isEmpty else { return }
        if wait {
            // willTerminate gives us a moment; block briefly so the island
            // does not outlive the app.
            let group = DispatchGroup()
            for item in running {
                group.enter()
                Task.detached { await item.end(nil, dismissalPolicy: .immediate); group.leave() }
            }
            _ = group.wait(timeout: .now() + 1.5)
        } else {
            for item in running { Task { await item.end(nil, dismissalPolicy: .immediate) } }
        }
    }

    private func makeState(_ s: CodaNowPlayingSnapshot) -> State {
        let elapsed = max(0, s.elapsed)
        return State(
            title: s.title,
            artist: s.artist,
            isPlaying: s.isPlaying,
            startDate: s.timestamp.addingTimeInterval(-elapsed),
            elapsed: elapsed,
            duration: max(s.duration, 0),
            isLiked: s.isLiked,
            artwork: artwork)
    }

    /// Ignores clock jitter so routine elapsed-time reports do not spend the
    /// Live Activity update budget.
    private static func isSame(_ a: State, _ b: State) -> Bool {
        a.title == b.title && a.artist == b.artist && a.isPlaying == b.isPlaying
            && a.isLiked == b.isLiked && a.artwork == b.artwork
            && abs(a.duration - b.duration) < 1
            && (a.isPlaying
                ? abs(a.startDate.timeIntervalSince(b.startDate)) < 2
                : abs(a.elapsed - b.elapsed) < 2)
    }

    private func loadArtwork(_ url: URL?, for id: Int) {
        artworkTask?.cancel()
        guard let url else { return }
        artworkTask = Task { [weak self] in
            guard let image = await CodaSystemControls.artwork(for: url), !Task.isCancelled else { return }
            let data = Self.thumbnail(image)
            guard let self, self.trackID == id, let data else { return }
            self.artwork = data
            self.handle(CodaSystemControls.currentSnapshot)
        }
    }

    /// A tiny JPEG: ActivityKit rejects payloads over 4 KB in total.
    nonisolated static func thumbnail(_ image: UIImage) -> Data? {
        for (side, quality) in [(84.0, 0.6), (64.0, 0.55), (52.0, 0.45), (40.0, 0.4)] {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let size = CGSize(width: side, height: side)
            let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            if let data = scaled.jpegData(compressionQuality: quality), data.count <= 2_200 {
                return data
            }
        }
        return nil
    }
}

/// Writes the current song for the widgets when an App Group is available,
/// and asks WidgetKit to redraw on song / play-state changes only.
@MainActor
enum CodaWidgetBridge {
    private static var lastKey: String?

    static func update(_ snapshot: CodaNowPlayingSnapshot?) {
        guard CodaWidgetStore.isAvailable else { return }
        let key = snapshot.map { "\($0.trackID)-\($0.isPlaying)" } ?? "none"
        guard key != lastKey else { return }
        lastKey = key
        CodaWidgetStore.write(snapshot.map {
            CodaWidgetStore.Item(title: $0.title, artist: $0.artist, isPlaying: $0.isPlaying, updated: Date())
        })
        WidgetCenter.shared.reloadTimelines(ofKind: "CodaNowPlayingWidget")
    }
}
