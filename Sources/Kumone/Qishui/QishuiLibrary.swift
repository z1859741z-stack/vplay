// SPDX-License-Identifier: AGPL-3.0-or-later
// Kumone 汽水: the signed-in 汽水音乐 account and its library (playlists, liked songs).
import Combine
import Foundation

@MainActor
final class QishuiLibrary: ObservableObject {
    static let shared = QishuiLibrary()

    @Published private(set) var isLoggedIn = false
    @Published private(set) var nickname = ""
    @Published private(set) var avatarURL: String?
    /// nil while unknown. The server decides playback either way; this is display only.
    @Published private(set) var isVIP: Bool?
    @Published private(set) var likedPlaylist: PlaylistSummary?
    @Published private(set) var createdPlaylists: [PlaylistSummary] = []
    @Published private(set) var savedPlaylists: [PlaylistSummary] = []
    @Published private(set) var likedTrackIDs: Set<Int> = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastError: String?

    private let api = QishuiMusicAPI.shared
    private var refreshTask: Task<Void, Never>?

    private init() {
        syncAccount()
    }

    private func syncAccount() {
        isLoggedIn = api.isLoggedIn
        nickname = isLoggedIn ? api.nickname : ""
        let avatar = api.credentials["avatar"] ?? ""
        avatarURL = isLoggedIn && !avatar.isEmpty ? avatar : nil
        if !isLoggedIn {
            isVIP = nil
            likedPlaylist = nil
            createdPlaylists = []
            savedPlaylists = []
            likedTrackIDs = []
        }
    }

    /// Saves a confirmed login (QR or cookie) and loads the library.
    func didLogin(_ account: [String: String]) {
        do { try api.restore(account) } catch { lastError = error.localizedDescription }
        syncAccount()
        refresh()
    }

    func logout() {
        refreshTask?.cancel()
        try? api.logout()
        syncAccount()
    }

    func refresh() {
        guard api.isLoggedIn else { syncAccount(); return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in await self?.load() }
    }

    private func load() async {
        isRefreshing = true
        lastError = nil
        defer { isRefreshing = false }
        let account = api.credentials
        _ = await api.refreshProfile()
        if let member = try? await api.membership(credentials: api.credentials) { isVIP = member }
        guard !Task.isCancelled, api.isCurrentSession(account) else { return }
        syncAccount()
        do {
            async let own = api.userPlaylists()
            async let collected = api.collectionItems(.playlist)
            let created = try await own
            let rows = (try? await collected) ?? []
            guard !Task.isCancelled, api.isCurrentSession(account) else { return }
            let liked = created.first { $0.type == 1 }
            likedPlaylist = liked.flatMap { QishuiBridge.playlist($0, name: "我喜欢的音乐") }
            createdPlaylists = created.filter { $0.type != 1 }.compactMap { QishuiBridge.playlist($0) }
            let ownIDs = Set(created.map(\.playlistID))
            savedPlaylists = rows.compactMap(QishuiMusicAPI.playlist)
                .filter { !ownIDs.contains($0.playlistID) }
                .compactMap { QishuiBridge.playlist($0) }
            if let liked {
                let detail = try? await api.playlistDetail(liked.reference)
                guard !Task.isCancelled, api.isCurrentSession(account) else { return }
                if let songs = detail?.songs { updateLiked(QishuiBridge.tracks(songs).map(\.id)) }
            }
        } catch QishuiError.expiredLogin {
            lastError = QishuiError.expiredLogin.localizedDescription
        } catch is CancellationError {
        } catch {
            lastError = error.localizedDescription
        }
    }

    func updateLiked(_ ids: [Int]) {
        likedTrackIDs = Set(ids)
        AccountStore.shared.objectWillChange.send()
    }

    func isLiked(_ trackID: Int) -> Bool { likedTrackIDs.contains(trackID) }

    func toggleLike(trackID: Int) async {
        guard api.isLoggedIn else {
            ToastCenter.shared.show(String(localized: "登录汽水音乐后即可收藏汽水歌曲"))
            return
        }
        let like = !likedTrackIDs.contains(trackID)
        if like { likedTrackIDs.insert(trackID) } else { likedTrackIDs.remove(trackID) }
        do {
            try await QishuiBridge.setLiked(id: trackID, liked: like)
        } catch {
            if like { likedTrackIDs.remove(trackID) } else { likedTrackIDs.insert(trackID) }
            ToastCenter.shared.show(error.localizedDescription)
        }
    }
}
