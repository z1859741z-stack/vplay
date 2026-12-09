// Compiled into both the app and the widget extension. Buttons in the Live
// Activity, the widgets and the Control Center control use these intents;
// LiveActivityIntent / AudioPlaybackIntent make the system run `perform()`
// inside the app process, where CODA_MAIN_APP is defined and the player
// lives. In the extension the bodies compile to no-ops.
import AppIntents
import Foundation
#if CODA_MAIN_APP
import CodaCore
#endif

@available(iOS 17.0, *)
struct CodaTogglePlayPauseIntent: AudioPlaybackIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "播放/暂停"
    static let description = IntentDescription("在 Coda 中播放或暂停当前歌曲。")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if CODA_MAIN_APP
        CodaSystemControls.prepare()
        CodaSystemControls.togglePlayPause()
        #endif
        return .result()
    }
}

@available(iOS 17.0, *)
struct CodaPlayIntent: AudioPlaybackIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "播放"
    static let description = IntentDescription("继续播放 Coda 中的歌曲。")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if CODA_MAIN_APP
        CodaSystemControls.prepare()
        CodaSystemControls.play()
        #endif
        return .result()
    }
}

@available(iOS 17.0, *)
struct CodaPauseIntent: AudioPlaybackIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "暂停"
    static let description = IntentDescription("暂停 Coda。")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if CODA_MAIN_APP
        CodaSystemControls.pause()
        #endif
        return .result()
    }
}

@available(iOS 17.0, *)
struct CodaNextTrackIntent: AudioPlaybackIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "下一首"
    static let description = IntentDescription("在 Coda 中切到下一首。")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if CODA_MAIN_APP
        CodaSystemControls.prepare()
        CodaSystemControls.next()
        #endif
        return .result()
    }
}

@available(iOS 17.0, *)
struct CodaPreviousTrackIntent: AudioPlaybackIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "上一首"
    static let description = IntentDescription("在 Coda 中回到上一首。")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if CODA_MAIN_APP
        CodaSystemControls.prepare()
        CodaSystemControls.previous()
        #endif
        return .result()
    }
}

@available(iOS 17.0, *)
struct CodaToggleLikeIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "喜欢当前歌曲"
    static let description = IntentDescription("把正在播放的歌曲加入或移出“喜欢”。")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if CODA_MAIN_APP
        _ = await CodaSystemControls.toggleLikeCurrent()
        #endif
        return .result()
    }
}
