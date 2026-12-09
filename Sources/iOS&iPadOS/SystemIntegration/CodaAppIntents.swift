// App-only App Intents: Siri, Shortcuts and Spotlight.
import AppIntents
import CodaCore
import Foundation

@available(iOS 17.0, *)
struct CodaSearchAndPlayIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "搜索并播放歌曲"
    static let description = IntentDescription("在 Coda 里搜索一首歌并立即播放（与 App 内搜索同一来源）。")

    @Parameter(title: "歌曲", requestValueDialog: IntentDialog("要用 Coda 播放哪首歌？"))
    var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("用 Coda 播放 \(\.$query)")
    }

    init() {}

    init(query: String) {
        self.query = query
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        CodaSystemControls.prepare()
        let name = try await CodaSystemControls.searchAndPlay(query)
        return .result(dialog: IntentDialog("正在播放 \(name)"))
    }
}

@available(iOS 17.0, *)
struct CodaOpenNowPlayingIntent: AppIntent {
    static let title: LocalizedStringResource = "打开正在播放"
    static let description = IntentDescription("打开 Coda 并显示正在播放界面。")
    static let openAppWhenRun: Bool = true

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        CodaSystemControls.prepare()
        CodaSystemControls.showNowPlaying()
        return .result()
    }
}

@available(iOS 17.0, *)
struct CodaWhatIsPlayingIntent: AppIntent {
    static let title: LocalizedStringResource = "正在播放什么"
    static let description = IntentDescription("说出 Coda 当前播放的歌曲。")

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let now = CodaSystemControls.currentSnapshot else {
            return .result(value: "", dialog: IntentDialog("Coda 现在没有在播放"))
        }
        let text = "\(now.title) - \(now.artist)"
        return .result(value: text, dialog: IntentDialog("正在播放 \(text)"))
    }
}

@available(iOS 17.0, *)
struct CodaSetLiveActivityIntent: AppIntent {
    static let title: LocalizedStringResource = "Coda 实时活动开关"
    static let description = IntentDescription("打开或关闭 Coda 的锁屏实时活动和灵动岛。系统自带的“正在播放”不受影响。")

    @Parameter(title: "开启", default: true)
    var enabled: Bool

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        CodaLiveActivitySettings.enabled = enabled
        if #available(iOS 16.2, *) { CodaLiveActivityController.shared.settingChanged() }
        return .result(dialog: IntentDialog(enabled ? "已开启 Coda 实时活动" : "已关闭 Coda 实时活动"))
    }
}

@available(iOS 17.0, *)
struct CodaAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CodaSearchAndPlayIntent(),
            phrases: [
                "用\(.applicationName)播放",
                "用\(.applicationName)播放歌曲",
                "用\(.applicationName)搜歌",
                "在\(.applicationName)里放首歌",
                "Play a song with \(.applicationName)",
            ],
            shortTitle: "搜索并播放",
            systemImageName: "magnifyingglass")
        AppShortcut(
            intent: CodaTogglePlayPauseIntent(),
            phrases: [
                "\(.applicationName)播放暂停",
                "用\(.applicationName)暂停",
                "用\(.applicationName)继续播放",
                "Pause \(.applicationName)",
            ],
            shortTitle: "播放/暂停",
            systemImageName: "playpause.fill")
        AppShortcut(
            intent: CodaNextTrackIntent(),
            phrases: [
                "\(.applicationName)下一首",
                "用\(.applicationName)切歌",
                "Next song in \(.applicationName)",
            ],
            shortTitle: "下一首",
            systemImageName: "forward.fill")
        AppShortcut(
            intent: CodaPreviousTrackIntent(),
            phrases: [
                "\(.applicationName)上一首",
                "Previous song in \(.applicationName)",
            ],
            shortTitle: "上一首",
            systemImageName: "backward.fill")
        AppShortcut(
            intent: CodaToggleLikeIntent(),
            phrases: [
                "在\(.applicationName)里喜欢这首歌",
                "\(.applicationName)收藏这首歌",
            ],
            shortTitle: "喜欢",
            systemImageName: "heart.fill")
        AppShortcut(
            intent: CodaOpenNowPlayingIntent(),
            phrases: [
                "打开\(.applicationName)正在播放",
                "\(.applicationName)正在播放",
            ],
            shortTitle: "正在播放",
            systemImageName: "music.note")
        AppShortcut(
            intent: CodaWhatIsPlayingIntent(),
            phrases: [
                "\(.applicationName)在放什么",
                "\(.applicationName)放的是什么歌",
            ],
            shortTitle: "在放什么",
            systemImageName: "questionmark.circle")
    }
}
