#if os(iOS)
import SwiftUI
import UIKit

// 「一起听」 interface: the sheet (create / join / live status / end), the
// status pill on the now-playing page, and the sheet host. Everything here is
// shown only while NetEase is the active, signed-in platform
// (ListenTogetherController.isAvailable); on 汽水 none of it appears.

// MARK: - Sheet host

/// Presents the 一起听 sheet for one place it can be opened from.
struct ListenTogetherSheetHost: ViewModifier {
    let origin: ListenTogetherController.SheetOrigin
    @ObservedObject private var controller = ListenTogetherController.shared

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { controller.sheetOrigin == origin },
            set: { shown in if !shown, controller.sheetOrigin == origin { controller.sheetOrigin = nil } }
        )) {
            ListenTogetherSheet()
        }
    }
}

extension View {
    func listenTogetherSheet(from origin: ListenTogetherController.SheetOrigin) -> some View {
        modifier(ListenTogetherSheetHost(origin: origin))
    }
}

// MARK: - Toolbar button

/// 「一起听」 in the now-playing bottom bar, left of 歌曲评论: same size and
/// style as its neighbours. Only on NetEase (signed in); tinted with a dot
/// while a session is open (green once the friend is connected).
struct ListenTogetherToolbarButton: View {
    @ObservedObject private var controller = ListenTogetherController.shared
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        if ListenTogetherController.isAvailable(account: account) {
            let active = controller.room != nil
            Button { controller.present(from: .nowPlaying) } label: {
                Image(systemName: active ? "person.2.fill" : "person.2")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(active ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.white.opacity(0.65)))
                    .frame(width: 44, height: 44)
                    .overlay(alignment: .topTrailing) {
                        if active {
                            ListenTogetherLiveDot(color: dotColor, animating: controller.phase == .connected)
                                .padding(.top, 9)
                                .padding(.trailing, 5)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(active ? String(localized: "一起听中") : String(localized: "一起听"))
        }
    }

    private var dotColor: Color {
        switch controller.phase {
        case .connected: .green
        case .reconnecting: .orange
        default: .white.opacity(0.7)
        }
    }
}

// MARK: - Status pill

/// A small capsule at the top of the player while a room is open: the
/// friend's avatar and 「一起听中」 (or waiting / reconnecting). Tap for details.
struct ListenTogetherStatusPill: View {
    @ObservedObject private var controller = ListenTogetherController.shared
    @EnvironmentObject private var account: AccountStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var visible: Bool { controller.showsStatusPill(account: account) }

    var body: some View {
        ZStack {
            if visible {
                Button { controller.present(from: .nowPlaying) } label: { pill }
                    .buttonStyle(.pressable)
                    .transition(.move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.9, anchor: .top)))
                    .accessibilityLabel(accessibilityText)
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : AppAnimation.bouncy, value: visible)
        .animation(AppAnimation.smooth, value: controller.phase)
        .animation(AppAnimation.smooth, value: controller.friend?.id)
    }

    private var pill: some View {
        HStack(spacing: 7) {
            ZStack(alignment: .bottomTrailing) {
                ListenTogetherAvatar(user: controller.friend, side: 22)
                ListenTogetherLiveDot(color: dotColor, animating: controller.phase == .connected)
                    .offset(x: 2, y: 2)
            }
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .contentTransition(.opacity)
                .id(title)
        }
        .padding(.leading, 4)
        .padding(.trailing, 11)
        .frame(height: 30)
        .compatGlass(in: Capsule())
        .contentShape(Capsule())
    }

    private var title: String {
        switch controller.phase {
        case .connected: String(localized: "一起听中")
        case .waiting: String(localized: "等待好友加入")
        case .reconnecting: String(localized: "正在重连…")
        case .resumable: String(localized: "继续一起听")
        default: ""
        }
    }

    private var dotColor: Color {
        switch controller.phase {
        case .connected: .green
        case .reconnecting: .orange
        default: .white.opacity(0.7)
        }
    }

    private var accessibilityText: String {
        if let friend = controller.friend, controller.phase == .connected { return String(localized: "正在和 \(friend.nickname) 一起听") }
        return title
    }
}

// MARK: - Sheet

struct ListenTogetherSheet: View {
    @ObservedObject private var controller = ListenTogetherController.shared
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss
    @State private var joining = false
    @State private var inviteText = ""
    @State private var confirmingEnd = false
    @FocusState private var inviteFocused: Bool
    @State private var chatText = ""
    @FocusState private var chatFocused: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.group) {
                content
            }
            .padding(.horizontal, Theme.Spacing.largeSection)
            .padding(.top, 28)
            .padding(.bottom, Theme.Spacing.largeSection)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .animation(AppAnimation.smooth, value: controller.phase)
            .animation(AppAnimation.smooth, value: joining)
            .animation(AppAnimation.smooth, value: controller.friend?.id)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task { await controller.checkForRoomToResume() }
        .confirmationDialog(controller.isCreator ? String(localized: "结束一起听？") : String(localized: "退出一起听？"),
                            isPresented: $confirmingEnd, titleVisibility: .visible) {
            Button(controller.isCreator ? String(localized: "结束房间") : String(localized: "退出房间"), role: .destructive) {
                Task { await controller.end() }
            }
        } message: {
            Text(controller.isCreator ? "房间会关闭，好友那边也会停止同步。" : "你会离开房间，好友可以继续听。")
        }
    }

    @ViewBuilder
    private var content: some View {
        if !ListenTogetherController.isAvailable(account: account) {
            unavailable
        } else {
            switch controller.phase {
            case .starting(let text):
                header(symbol: "person.2.fill", title: String(localized: "一起听"), subtitle: text)
                ProgressView().controlSize(.large).padding(.top, 8)
                    .transition(.opacity)
            case .waiting:
                roomView
            case .connected, .reconnecting:
                roomView
            case .resumable:
                resumable
            case .idle, .ended:
                start
            }
        }
    }

    // MARK: Start

    private var start: some View {
        VStack(spacing: Theme.Spacing.group) {
            header(symbol: "person.2.fill", title: String(localized: "一起听"),
                   subtitle: String(localized: "和用网易云音乐 App 的好友实时同步：播放、暂停、进度、切歌和播放列表两边一致。"))
            if case .ended(let reason) = controller.phase {
                notice(reason, symbol: "info.circle", tint: .secondary)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            VStack(spacing: Theme.Spacing.control) {
                primaryButton(String(localized: "创建房间"), symbol: "plus.circle.fill") {
                    Task { await controller.createRoom() }
                }
                if joining {
                    joinForm
                        .transition(.opacity.combined(with: .move(edge: .top)))
                } else {
                    secondaryButton(String(localized: "加入好友的房间"), symbol: "link") {
                        joining = true
                        inviteFocused = true
                    }
                }
            }
            Text("创建后把邀请链接发给好友，好友用网易云音乐 App 打开即可加入。")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var joinForm: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            HStack(alignment: .top, spacing: Theme.Spacing.small) {
                TextField(String(localized: "粘贴好友分享的一起听链接"), text: $inviteText, axis: .vertical)
                    .lineLimit(1...4)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($inviteFocused)
                    .font(Theme.Typography.body)
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in
                        inviteText = strings.first ?? inviteText
                        if ListenTogetherInvite.parse(inviteText) != nil { join() }
                    }
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.capsule)
                .tint(Theme.accent)
            }
            .padding(Theme.Spacing.control)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground)))
            if !inviteText.isEmpty, ListenTogetherInvite.parse(inviteText) == nil, ListenTogetherInvite.shortLinks(in: inviteText).isEmpty {
                Text("没有识别到邀请链接，请复制好友分享的完整内容")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.orange)
                    .transition(.opacity)
            } else {
                Text("在网易云音乐 App 里，好友打开「一起听」点「邀请好友」，把链接发给你后粘贴到这里。")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: Theme.Spacing.control) {
                secondaryButton(String(localized: "取消"), symbol: nil) {
                    joining = false
                    inviteText = ""
                    inviteFocused = false
                }
                primaryButton(String(localized: "加入"), symbol: "arrow.right.circle.fill", action: join)
                    .disabled(inviteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(inviteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.5 : 1)
            }
        }
    }

    private func join() {
        let text = inviteText
        inviteFocused = false
        Task {
            await controller.join(text: text)
            if controller.isInRoom { joining = false; inviteText = "" }
        }
    }

    // MARK: Room

    private var roomView: some View {
        VStack(spacing: Theme.Spacing.group) {
            ListenTogetherPair(me: controller.me, friend: controller.friend,
                               connected: controller.phase == .connected)
                .padding(.top, 4)
            VStack(spacing: Theme.Spacing.tight) {
                Text(roomTitle)
                    .font(.system(size: 20, weight: .bold))
                    .multilineTextAlignment(.center)
                    .contentTransition(.opacity)
                HStack(spacing: 6) {
                    ListenTogetherLiveDot(color: statusColor, animating: controller.phase == .connected)
                    Text(statusText)
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                }
            }
            if let notice = controller.unplayableNotice {
                self.notice(notice, symbol: "exclamationmark.triangle.fill", tint: .orange)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if controller.friend == nil, controller.isCreator, let url = controller.shareURL {
                inviteCard(url)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
            if let track = player.currentTrack {
                nowPlaying(track)
            }
            if controller.chatSupported {
                chatSection
            }
            Button(role: .destructive) { confirmingEnd = true } label: {
                Text(controller.isCreator ? "结束一起听" : "退出一起听")
                    .font(Theme.Typography.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.control)
                    .background(Capsule().fill(Color.red.opacity(0.12)))
                    .foregroundStyle(.red)
                    .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
        }
    }

    // MARK: Chat (实验)

    private var chatSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            HStack(spacing: 6) {
                Label("房间聊天", systemImage: "bubble.left.and.bubble.right")
                    .font(Theme.Typography.secondary.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("实验")
                    .font(Theme.Typography.badge)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                    .foregroundStyle(.orange)
                Spacer(minLength: 0)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if controller.chatMessages.isEmpty {
                            Text("还没有消息。网易云的双人一起听可能不支持第三方读取聊天，这里只是试验。")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(controller.chatMessages) { message in
                            chatBubble(message).id(message.id)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(minHeight: 60, maxHeight: 180)
                .onChange(of: controller.chatMessages.count) { _ in
                    if let last = controller.chatMessages.last {
                        withAnimation(AppAnimation.standard) { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            if let lock = controller.chatLock {
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    if lock.isLocked(at: context.date) {
                        Label("聊天将在 \(lock.minutesLeft(at: context.date)) 分钟后解锁", systemImage: "lock.fill")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("（推测：网易云要求一起听满一定时长才能聊天，按服务器的 unlockTextChatNeededMs 倒计时）")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let notice = controller.chatNotice {
                Text(notice)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Theme.Spacing.control) {
                TextField("说点什么…", text: $chatText)
                    .textFieldStyle(.plain)
                    .focused($chatFocused)
                    .submitLabel(.send)
                    .onSubmit(sendChat)
                    .padding(.vertical, 9)
                    .padding(.horizontal, 14)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                Button(action: sendChat) {
                    Image(systemName: controller.chatSending ? "ellipsis" : "paperplane.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(Theme.accent))
                        .contentShape(Circle())
                }
                .buttonStyle(.pressable)
                .disabled(controller.chatSending || chatLocked || chatText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(Theme.Spacing.component)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
            .fill(Color(uiColor: .secondarySystemBackground)))
    }

    private func chatBubble(_ message: ListenTogetherChatMessage) -> some View {
        let name = message.isMine ? String(localized: "我")
            : (message.nickname.isEmpty ? (controller.friend?.nickname ?? String(localized: "好友")) : message.nickname)
        return VStack(alignment: message.isMine ? .trailing : .leading, spacing: 2) {
            Text(message.isPending ? name + " · " + String(localized: "未确认") : name)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            Text(message.text)
                .font(Theme.Typography.body)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(message.isMine ? Theme.accent.opacity(0.18) : Color.primary.opacity(0.07)))
                .opacity(message.isPending ? 0.6 : 1)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: message.isMine ? .trailing : .leading)
    }

    /// Sending is off while the room's chat unlock wait is still running.
    private var chatLocked: Bool { controller.chatLock?.isLocked(at: Date()) == true }

    private func sendChat() {
        let text = chatText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !controller.chatSending, !chatLocked else { return }
        chatText = ""
        Task { await controller.sendChat(text) }
    }

    private var roomTitle: String {
        if let friend = controller.friend { return String(localized: "正在和 \(friend.nickname) 一起听") }
        return String(localized: "等待好友加入")
    }

    private var statusText: String {
        switch controller.phase {
        case .connected: String(localized: "已连接 · 播放实时同步")
        case .reconnecting: String(localized: "网络不稳定，正在重新连接…")
        default: controller.isCreator ? String(localized: "房间已创建，把链接发给好友") : String(localized: "已加入房间")
        }
    }

    private var statusColor: Color {
        switch controller.phase {
        case .connected: .green
        case .reconnecting: .orange
        default: .secondary
        }
    }

    private func inviteCard(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            Label("邀请链接", systemImage: "link")
                .font(Theme.Typography.secondary.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(url.absoluteString)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.8))
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
            HStack(spacing: Theme.Spacing.control) {
                ShareLink(item: url, subject: Text("一起听"),
                          message: Text("来和我一起听歌吧！用网易云音乐打开这个链接加入：")) {
                    Label("邀请好友", systemImage: "square.and.arrow.up")
                        .font(Theme.Typography.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Capsule().fill(Theme.accent))
                        .contentShape(Capsule())
                }
                .buttonStyle(.pressable)
                Button {
                    UIPasteboard.general.string = "来和我一起听歌吧！用网易云音乐打开这个链接加入：" + url.absoluteString
                    Haptics.light()
                    ToastCenter.shared.show(String(localized: "邀请链接已复制"))
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(Theme.Typography.body.weight(.semibold))
                        .padding(.vertical, 11)
                        .padding(.horizontal, 18)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.pressable)
            }
            Text("好友需要用网易云音乐 App 打开。长时间没人加入时，网易云可能会关闭房间，到时重新创建即可。")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
        .padding(Theme.Spacing.component)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
            .fill(Color(uiColor: .secondarySystemBackground)))
    }

    private func nowPlaying(_ track: Track) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            CachedAsyncImage(url: track.album.picUrl.flatMap(URL.init(string:))) {
                RoundedRectangle(cornerRadius: Theme.Radius.small).fill(.quaternary)
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name).font(Theme.Typography.trackTitle).lineLimit(1)
                Text(track.artistNames).font(Theme.Typography.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if track.provider != .netease {
                Text("不同步")
                    .font(Theme.Typography.badge)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                    .foregroundStyle(.orange)
            } else {
                Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 22)
            }
        }
        .padding(Theme.Spacing.control)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
            .fill(Color(uiColor: .secondarySystemBackground)))
        .animation(AppAnimation.standard, value: track.id)
    }

    // MARK: Resumable / unavailable

    private var resumable: some View {
        VStack(spacing: Theme.Spacing.group) {
            header(symbol: "person.2.fill", title: String(localized: "你还在一个一起听房间里"),
                   subtitle: controller.friend.map { String(localized: "上次和 \($0.nickname) 一起听，房间还没有关闭。") }
                    ?? String(localized: "上次的房间还没有关闭，可以继续，也可以退出。"))
            primaryButton(String(localized: "继续一起听"), symbol: "play.circle.fill") { controller.resume() }
            secondaryButton(String(localized: "退出房间"), symbol: nil) { Task { await controller.end() } }
        }
    }

    private var unavailable: some View {
        VStack(spacing: Theme.Spacing.group) {
            header(symbol: "person.2.slash", title: String(localized: "一起听"),
                   subtitle: String(localized: "一起听只在网易云音乐登录时可用。请先切换到网易云音乐并登录，再更新网易云插件到 1.2.0 或更高版本。"))
            secondaryButton(String(localized: "好"), symbol: nil) { dismiss() }
        }
    }

    // MARK: Building blocks

    private func header(symbol: String, title: String, subtitle: String) -> some View {
        VStack(spacing: Theme.Spacing.control) {
            ZStack {
                Circle().fill(Theme.accentGradient).frame(width: 64, height: 64)
                Image(systemName: symbol)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .shadow(color: Theme.accent.opacity(0.35), radius: 14, y: 6)
            Text(title).font(.system(size: 22, weight: .bold)).multilineTextAlignment(.center)
            Text(subtitle)
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func notice(_ text: String, symbol: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.small) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).font(Theme.Typography.caption).foregroundStyle(.primary.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(Theme.Spacing.control)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
            .fill(tint.opacity(0.1)))
    }

    private func primaryButton(_ title: String, symbol: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text(title) } icon: { if let symbol { Image(systemName: symbol) } }
                .font(Theme.Typography.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(Capsule().fill(Theme.accent))
                .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
        .disabled(controller.isBusy)
    }

    private func secondaryButton(_ title: String, symbol: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text(title) } icon: { if let symbol { Image(systemName: symbol) } }
                .font(Theme.Typography.body.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
        .disabled(controller.isBusy)
    }
}

// MARK: - Pieces

struct ListenTogetherAvatar: View {
    let user: ListenTogetherUser?
    let side: CGFloat

    var body: some View {
        CachedAsyncImage(url: user?.avatarURL) {
            ZStack {
                Circle().fill(Color.white.opacity(0.18))
                Image(systemName: user == nil ? "person.fill.questionmark" : "person.fill")
                    .font(.system(size: side * 0.45, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .frame(width: side, height: side)
        .clipShape(Circle())
    }
}

/// A status dot; while connected it breathes.
struct ListenTogetherLiveDot: View {
    let color: Color
    let animating: Bool
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if animating && !reduceMotion {
                Circle().fill(color.opacity(0.45))
                    .scaleEffect(pulse ? 2.2 : 1)
                    .opacity(pulse ? 0 : 0.8)
            }
            Circle().fill(color)
        }
        .frame(width: 8, height: 8)
        .overlay(Circle().strokeBorder(.black.opacity(0.25), lineWidth: 0.5))
        .onAppear { startPulse() }
        .onChange(of: animating) { _ in startPulse() }
        .accessibilityHidden(true)
    }

    private func startPulse() {
        pulse = false
        guard animating, !reduceMotion else { return }
        withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { pulse = true }
    }
}

/// The two listeners side by side, joined by a flowing line once connected.
struct ListenTogetherPair: View {
    let me: ListenTogetherUser?
    let friend: ListenTogetherUser?
    let connected: Bool
    @State private var phase: CGFloat = 0
    @State private var waitingPulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            person(me, label: String(localized: "我"))
            link
                .frame(width: 72, height: 24)
            if let friend {
                person(friend, label: friend.nickname)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            } else {
                VStack(spacing: 6) {
                    Circle()
                        .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                        .foregroundStyle(.secondary)
                        .frame(width: 64, height: 64)
                        .overlay(Image(systemName: "person.badge.plus").font(.system(size: 22)).foregroundStyle(.secondary))
                        .scaleEffect(waitingPulse ? 1.05 : 0.95)
                    Text("等待好友").font(Theme.Typography.caption).foregroundStyle(.secondary)
                }
                .transition(.opacity)
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) { phase = 1 }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { waitingPulse = true }
        }
    }

    private func person(_ user: ListenTogetherUser?, label: String) -> some View {
        VStack(spacing: 6) {
            CachedAsyncImage(url: user?.avatarURL) {
                ZStack { Circle().fill(.quaternary); Image(systemName: "person.fill").foregroundStyle(.secondary) }
            }
            .frame(width: 64, height: 64)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(Theme.accent.opacity(connected ? 0.9 : 0), lineWidth: 2))
            Text(label).font(Theme.Typography.caption).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: 90)
        }
    }

    private var link: some View {
        GeometryReader { geo in
            let y = geo.size.height / 2 - 10
            Path { path in
                path.move(to: CGPoint(x: 4, y: y))
                path.addLine(to: CGPoint(x: geo.size.width - 4, y: y))
            }
            .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 6], dashPhase: connected ? -phase * 9 : 0))
            .foregroundStyle(connected ? Theme.accent : Color.secondary.opacity(0.5))
            if connected {
                Image(systemName: "music.note")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .position(x: geo.size.width / 2, y: y - 9)
                    .transition(.opacity)
            }
        }
        .animation(AppAnimation.smooth, value: connected)
    }
}
#endif
