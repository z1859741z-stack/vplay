// SPDX-License-Identifier: AGPL-3.0-or-later
// Kumone 汽水: the 汽水音乐 parts of the 「我的」 page and the settings.
import SwiftUI

/// 「我的」 page: the 汽水 account and its playlists, under the NetEase sections.
struct QishuiLibrarySection: View {
    @ObservedObject private var library = QishuiLibrary.shared
    @State private var showLogin = false

    var body: some View {
        Group {
            Section {
                if library.isLoggedIn {
                    HStack(spacing: 12) {
                        CachedAsyncImage(url: library.avatarURL.flatMap(URL.init(string:)))
                            .frame(width: 40, height: 40)
                            .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(library.nickname).font(.headline)
                                if library.isVIP == true { QishuiVIPBadge() }
                            }
                            Text(library.isVIP == true ? "汽水音乐 · 会员" : "汽水音乐")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if library.isRefreshing { ProgressView().controlSize(.small) }
                    }
                    .padding(.vertical, 2)
                    #if os(iOS)
                    QishuiListeningModeButton()
                    #endif
                    if let liked = library.likedPlaylist {
                        NavigationLink(value: Destination.playlist(liked.id)) {
                            Label("汽水 · 我喜欢的音乐", systemImage: "heart.fill")
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    if let error = library.lastError {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Button {
                        showLogin = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "drop.circle")
                                .font(.system(size: 30))
                                .foregroundStyle(Theme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("登录汽水音乐")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text("听汽水的歌、同步汽水的我喜欢与歌单")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            } header: {
                Text("汽水音乐")
            }

            if library.isLoggedIn, !library.createdPlaylists.isEmpty {
                Section("汽水 · 创建的歌单") { rows(library.createdPlaylists) }
            }
            if library.isLoggedIn, !library.savedPlaylists.isEmpty {
                Section("汽水 · 收藏的歌单") { rows(library.savedPlaylists) }
            }
        }
        .sheet(isPresented: $showLogin) { QishuiLoginSheet() }
        .task { if library.isLoggedIn && library.likedPlaylist == nil { library.refresh() } }
    }

    private func rows(_ playlists: [PlaylistSummary]) -> some View {
        ForEach(playlists) { playlist in
            NavigationLink(value: Destination.playlist(playlist.id)) {
                HStack(spacing: 10) {
                    CachedAsyncImage(url: playlist.coverURL.flatMap(URL.init(string:)), animated: false)
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(playlist.name)
                            .font(.system(size: 14))
                            .lineLimit(1)
                        Text("\(playlist.trackCount) 首")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

/// Settings: 汽水 account status, sign in / out, and how its requests are signed.
struct QishuiSettingsSection: View {
    @ObservedObject private var library = QishuiLibrary.shared
    @State private var showLogin = false

    var body: some View {
        Section {
            if library.isLoggedIn {
                LabeledContent("当前账号", value: library.nickname)
                LabeledContent("会员", value: library.isVIP == true ? "汽水会员" : library.isVIP == false ? "非会员" : "未知")
                Button("刷新汽水资料") { library.refresh() }
                Button("退出汽水登录", role: .destructive) { library.logout() }
            } else {
                Button("登录汽水音乐") { showLogin = true }
            }
        } header: {
            Text("汽水音乐")
        } footer: {
            Text("汽水歌曲能否完整播放由汽水服务器按你的账号决定（会员可在官方 App 看广告领取）。部分请求经第三方签名服务（SodaM 公共默认 103.236.75.83:8899）签名，该服务能看到这些请求的 Cookie。")
        }
        .sheet(isPresented: $showLogin) { QishuiLoginSheet() }
    }
}

private struct QishuiVIPBadge: View {
    var body: some View {
        Text("VIP")
            .font(.system(size: 9, weight: .heavy))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .foregroundStyle(.white)
            .background(Theme.accent, in: Capsule())
    }
}
