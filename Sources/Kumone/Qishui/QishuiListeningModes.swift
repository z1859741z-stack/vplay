// SPDX-License-Identifier: AGPL-3.0-or-later
// Kumone 汽水: the official app's 「听歌模式」 — 默认 / 熟悉 / 新鲜 plus scene modes —
// each an endless personalised 汽水 feed.
// Feed protocol ported from Wow-CaiCai/Coda QishuiListeningScenes.swift
// (reference: SodaM f43a22b, libresoda 5edd2ff).
import SwiftUI

struct QishuiListeningScene: Identifiable, Codable, Hashable {
    let title: String
    let mode: String
    let sceneID: Int?

    var id: String { mode }

    static let defaultMode = Self(title: "默认模式", mode: "default", sceneID: nil)
    static let preferences = [
        defaultMode,
        Self(title: "熟悉模式", mode: "familiar", sceneID: nil),
        Self(title: "新鲜模式", mode: "fresh", sceneID: nil),
    ]

    /// Modes whose feed is not plain audio Kumone can play (videos, a 0.8x
    /// slowed engine), plus app-only entries. Hidden from the picker.
    static func isSupported(title: String) -> Bool {
        let blocked = ["音乐视频", "视频", "0.8", "双人", "一起听", "续费"]
        return !blocked.contains { title.contains($0) }
    }

    /// An SF Symbol for the mode, matched by its title.
    var symbol: String {
        let table: [(String, String)] = [
            ("EMO", "cloud.moon"), ("助眠", "moon.zzz"), ("DJ", "headphones"), ("欧美", "globe.americas"),
            ("健身", "figure.run"), ("抖音", "music.note"), ("洗澡", "shower"), ("Chill", "leaf"),
            ("快乐", "face.smiling"), ("电音", "waveform"), ("好运", "sparkles"), ("图书馆", "books.vertical"),
            ("粤语", "character.bubble"), ("通勤", "bus"), ("失恋", "heart.slash"), ("躺平", "bed.double"),
            ("打扫", "sparkles.rectangle.stack"), ("国风", "fan"), ("全景声", "dot.radiowaves.left.and.right"),
            ("会员", "crown"), ("游戏", "gamecontroller"), ("驾车", "car"), ("专注", "scope"), ("说唱", "mic"),
            ("夜晚", "moon.stars"), ("治愈", "cross.case"), ("轻音乐", "music.quarternote.3"), ("小酒馆", "wineglass"),
            ("KTV", "music.mic"), ("起床", "alarm"), ("情歌", "heart"), ("摇滚", "guitars"), ("R&B", "music.note.list"),
            ("佛系", "leaf.circle"), ("怀旧", "clock.arrow.circlepath"), ("民谣", "guitars.fill"), ("女声", "person.wave.2"),
            ("K-pop", "star"), ("日语", "character.ja"), ("旅行", "airplane"), ("摸鱼", "fish"), ("儿歌", "teddybear"),
            ("雨天", "cloud.rain"), ("海边", "beach.umbrella"), ("乡村", "tree"), ("古典", "pianokeys"),
        ]
        let name = table.first { title.localizedCaseInsensitiveContains($0.0) }?.1 ?? "music.note"
        #if os(iOS)
        // Older iOS versions lack some symbols; fall back rather than draw nothing.
        if UIImage(systemName: name) == nil { return "music.note" }
        #endif
        return name
    }
}

/// The last fetched mode list per account, shown at once while a fresh one loads.
private enum QishuiSceneCache {
    static func key(_ userID: String) -> String { "qishui.scenes.v1.\(userID)" }
    static func load(_ userID: String) -> [QishuiListeningScene] {
        guard let data = UserDefaults.standard.data(forKey: key(userID)) else { return [] }
        return (try? JSONDecoder().decode([QishuiListeningScene].self, from: data)) ?? []
    }
    static func save(_ scenes: [QishuiListeningScene], _ userID: String) {
        if let data = try? JSONEncoder().encode(scenes) { UserDefaults.standard.set(data, forKey: key(userID)) }
    }
}

struct QishuiFeedState: Hashable {
    let scene: QishuiListeningScene
    let startedAt: Int64
    var requestCount = 0
    var hasMore = true
}

extension QishuiMusicAPI {
    /// The account's scene modes (`/luna/pc/feed/mode`), after the three preference modes.
    func listeningScenes() async throws -> [QishuiListeningScene] {
        let body = try await signedPCPost(path: "/luna/pc/feed/mode", payload: [:])
        guard let blocks = body["feed_mode_block"] as? [[String: Any]] else { throw QishuiError.invalidResponse }
        var seen = Set(QishuiListeningScene.preferences.map(\.id))
        let scenes = blocks.flatMap { $0["feed_mode"] as? [[String: Any]] ?? [] }.compactMap { entry -> QishuiListeningScene? in
            let entity = entry["entity"] as? [String: Any]
            let scene = entity?["feed_scene_mode"] as? [String: Any]
            let mode = Self.string(scene?["sub_queue_type"])
            let title = Self.string(entry["text"])
            guard let id = Int(Self.string(scene?["scene_mode_id"])), id >= 0,
                  !mode.isEmpty, !title.isEmpty, seen.insert(mode).inserted else { return nil }
            return .init(title: title, mode: mode, sceneID: id)
        }
        return QishuiListeningScene.preferences + scenes
    }

    /// One page of the mode's feed (`/luna/pc/feed/song-tab`).
    func feedPage(_ state: QishuiFeedState, played: [[String: Any]]) async throws -> (songs: [QishuiSong], state: QishuiFeedState) {
        var next = state
        next.requestCount += 1
        let first = state.requestCount == 0
        var payload: [String: Any] = [
            "played_media": played,
            "did_first_use_time": state.startedAt,
            "is_first_request": first,
            "is_did_first_request": first,
            "feed_counts": ["mix_session_count": next.requestCount],
        ]
        if let id = state.scene.sceneID {
            payload["feed_preference"] = ["scene_mode_id": id]
        } else if state.scene.mode != QishuiListeningScene.defaultMode.mode {
            payload["feed_preference"] = ["preference_mode": state.scene.mode]
        }
        let body = try await signedPCPost(path: "/luna/pc/feed/song-tab", payload: payload)
        next.hasMore = body["has_more"].map(Self.boolean) ?? true
        guard let items = body["items"] as? [[String: Any]] else { throw QishuiError.invalidResponse }
        return (items.compactMap { Self.song(Self.trackEntity($0)) }, next)
    }
}

/// Feeds one listening mode into the player's FM queue, page by page.
@MainActor
final class QishuiFeedRunner {
    private var state: QishuiFeedState
    private var served: [Track] = []
    private var seen = Set<Int>()

    init(scene: QishuiListeningScene) {
        state = QishuiFeedState(scene: scene, startedAt: Int64(Date().timeIntervalSince1970))
    }

    func next() async throws -> [Track] {
        // Tell the feed what was already handed out, newest first, so it tunes the next page.
        let played: [[String: Any]] = served.suffix(20).reversed().compactMap { track in
            guard let id = QishuiBridge.qishuiID(track.id) else { return nil }
            let seconds = Int(max(0, track.duration))
            return ["media_id": id, "type": "track", "duration": seconds, "played_mills": seconds * 1000]
        }
        for _ in 0..<3 {
            try Task.checkCancellation()
            let page = try await QishuiMusicAPI.shared.feedPage(state, played: played)
            state = page.state
            let fresh = QishuiBridge.tracks(page.songs).filter { seen.insert($0.id).inserted }
            if !fresh.isEmpty {
                served += fresh
                if served.count > 200 { served.removeFirst(served.count - 200) }
                return fresh
            }
            if !state.hasMore { break }
        }
        return []
    }
}

#if os(iOS)
/// 「听歌模式」 sheet: three preference buttons, then the scene grid.
struct QishuiListeningModeSheet: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var library = QishuiLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var scenes: [QishuiListeningScene] = []
    @State private var loading = false
    @State private var error: String?
    @State private var showLogin = false

    private var sceneModes: [QishuiListeningScene] {
        scenes.filter { $0.sceneID != nil && QishuiListeningScene.isSupported(title: $0.title) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !library.isLoggedIn {
                        Button("登录汽水音乐后使用听歌模式") { showLogin = true }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(QishuiListeningScene.preferences) { scene in
                        Button { start(scene) } label: {
                            HStack(spacing: 8) {
                                if isCurrent(scene) { Image(systemName: "waveform") }
                                Text(scene.title).font(.system(size: 17, weight: .semibold))
                            }
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .foregroundStyle(isCurrent(scene) ? Color.black : Color.primary)
                            .background(isCurrent(scene) ? Color.white : Color.secondary.opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(!library.isLoggedIn)
                    }
                    if loading && sceneModes.isEmpty {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                    } else if let error, sceneModes.isEmpty {
                        Text(error).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    }
                    if !sceneModes.isEmpty {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 22) {
                            ForEach(sceneModes) { scene in
                                Button { start(scene) } label: {
                                    VStack(spacing: 8) {
                                        Image(systemName: scene.symbol)
                                            .font(.system(size: 22, weight: .medium))
                                            .frame(height: 26)
                                        Text(scene.title)
                                            .font(.system(size: 13))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.8)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .foregroundStyle(isCurrent(scene) ? Theme.accent : Color.primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 20)
                        .padding(.horizontal, 6)
                        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                }
                .padding(16)
            }
            .navigationTitle("听歌模式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
        .task(id: library.isLoggedIn) { await load() }
        .sheet(isPresented: $showLogin) { QishuiLoginSheet() }
    }

    private func isCurrent(_ scene: QishuiListeningScene) -> Bool {
        player.isFMMode && player.qishuiFeedTitle == scene.title
    }

    private func load() async {
        let api = QishuiMusicAPI.shared
        guard api.isLoggedIn else { scenes = []; return }
        let user = api.userID
        if scenes.isEmpty { scenes = QishuiSceneCache.load(user) }
        loading = true
        defer { loading = false }
        do {
            let fresh = try await api.listeningScenes()
            scenes = fresh
            QishuiSceneCache.save(fresh, user)
            error = nil
        } catch {
            self.error = "场景模式加载失败：\(error.localizedDescription)"
        }
    }

    private func start(_ scene: QishuiListeningScene) {
        player.startQishuiFeed(scene)
        ToastCenter.shared.show("汽水 · \(scene.title)")
        dismiss()
    }
}

/// A small entry button for the 听歌模式 sheet.
struct QishuiListeningModeButton: View {
    @EnvironmentObject private var player: PlayerService
    @State private var show = false

    var body: some View {
        Button { show = true } label: {
            Label(player.qishuiFeedTitle.map { "汽水 · \($0)" } ?? "汽水听歌模式", systemImage: "dial.medium")
        }
        .sheet(isPresented: $show) {
            QishuiListeningModeSheet().environmentObject(player)
        }
    }
}
#endif
