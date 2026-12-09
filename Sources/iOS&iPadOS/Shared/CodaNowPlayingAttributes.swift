// Compiled into both the app (CodaIOS) and the widget extension (CodaWidgets).
// ActivityKit matches the two copies by type, so keep this file shared.
import Foundation
#if canImport(ActivityKit)
import ActivityKit

@available(iOS 16.1, *)
struct CodaNowPlayingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        var isPlaying: Bool
        /// Playback started (virtually) at this instant; with `duration` this
        /// drives a self-updating progress bar without per-second updates.
        var startDate: Date
        /// Elapsed seconds, for the paused state.
        var elapsed: Double
        var duration: Double
        var isLiked: Bool
        /// Small JPEG thumbnail (kept well under ActivityKit's 4 KB payload).
        var artwork: Data?
    }

    var appName: String = "Coda"
}
#endif

/// Optional data hand-off to the widgets. It only works when the installed
/// app actually carries the App Group below (a re-signing tool usually
/// strips or renames it); without it every read returns nil and the widgets
/// fall back to their generic "Coda" look with working buttons.
enum CodaWidgetStore {
    static let appGroup = "group.com.ethan.coda"
    private static let key = "coda.nowPlaying.v1"

    struct Item: Codable {
        var title: String
        var artist: String
        var isPlaying: Bool
        var updated: Date
    }

    private static var defaults: UserDefaults? {
        // containerURL is nil when the entitlement is missing; suite defaults
        // would silently be process-local in that case, so check it first.
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) != nil else {
            return nil
        }
        return UserDefaults(suiteName: appGroup)
    }

    static var isAvailable: Bool { defaults != nil }

    static func read() -> Item? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Item.self, from: data)
    }

    static func write(_ item: Item?) {
        guard let defaults else { return }
        if let item, let data = try? JSONEncoder().encode(item) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
