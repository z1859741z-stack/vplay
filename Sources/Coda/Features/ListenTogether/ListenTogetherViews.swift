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
        let presented = controller.sheetOrigin == origin
        content
            // The page above the half-height sheet shows through blurred.
            .overlay {
                ZStack {
                    if presented {
                        Rectangle()
                            .fill(.ultraThinMaterial)
                            .ignoresSafeArea()
                            .transition(.opacity)
                    }
                }
                .allowsHitTesting(false)
                .animation(AppAnimation.smooth, value: presented)
            }
            .sheet(isPresented: Binding(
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
    @ObservedObject private var chat = ListenTogetherChatController.shared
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
                        if active, chat.isActive, chat.unread > 0 {
                            // 一起听 聊天: unread messages while the sheet is closed.
                            ListenTogetherChatUnreadBadge(count: chat.unread)
                                .padding(.top, 4)
                                .padding(.trailing, 0)
                                .transition(.scale(scale: 0.5).combined(with: .opacity))
                        } else if active {
                            ListenTogetherLiveDot(color: dotColor, animating: controller.phase == .connected)
                                .padding(.top, 9)
                                .padding(.trailing, 5)
                        }
                    }
                    .animation(AppAnimation.bouncy, value: chat.unread > 0)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(active ? String(localized: "一起听中") : String(localized: "一起听"))
            .accessibilityValue(chat.isActive && chat.unread > 0 ? String(localized: "\(chat.unread) 条未读消息") : "")
            // 一起听 聊天 while the sheet is closed: the friend's message above the button, and ❤️.
            .overlay(alignment: .top) {
                if active, chat.isActive {
                    ListenTogetherToolbarToast()
                        .alignmentGuide(.top) { $0[.bottom] + 2 }
                }
            }
            .overlay {
                if active, chat.isActive {
                    ListenTogetherHeartLayer(source: .toolbar)
                        .frame(width: 44, height: 44)
                        .allowsHitTesting(false)
                }
            }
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
    @ObservedObject private var chat = ListenTogetherChatController.shared
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var joining = false
    @State private var inviteText = ""
    @State private var confirmingEnd = false
    @FocusState private var inviteFocused: Bool
    // Room layout (build 122): a half-height sheet that fits its content, and
    // the large one with the chat history.
    @State private var expanded = false
    @State private var headerHeight: CGFloat = 0
    @State private var pillHeight: CGFloat = 0
    @State private var collapsedHeight: CGFloat = ListenTogetherSheetMetrics.lastCollapsedHeight
    @State private var draft = ""
    @FocusState private var chatFocused: Bool

    /// Waiting for / listening with the friend: the compact room sheet.
    private var usesRoomLayout: Bool {
        guard ListenTogetherController.isAvailable(account: account) else { return false }
        switch controller.phase {
        case .waiting, .connected, .reconnecting: return true
        default: return false
        }
    }

    private var chatShown: Bool { usesRoomLayout && chat.isActive }
    private var showsHistory: Bool { expanded && chatShown }

    var body: some View {
        Group {
            if usesRoomLayout {
                roomLayout
            } else {
                classicLayout
            }
        }
        .presentationDetents(detents, selection: detentSelection)
        .presentationDragIndicator(.visible)
        .onAppear {
            chat.sheetOpen = true
            consumeHistoryRequest()
            chat.isVisible = showsHistory
        }
        .onDisappear {
            chat.sheetOpen = false
            chat.isVisible = false
            chatFocused = false
            chat.draftChanged("")
        }
        .onChange(of: showsHistory) { shown in chat.isVisible = shown }
        .onChange(of: chat.historyRequested) { requested in if requested { consumeHistoryRequest() } }
        .onChange(of: usesRoomLayout) { _ in expanded = false }
        .onChange(of: chat.isActive) { active in
            if !active {
                if expanded, usesRoomLayout { withAnimation(AppAnimation.smooth) { expanded = false } }
                pillHeight = 0
                updateCollapsedHeight()
            }
        }
        .task { await controller.checkForRoomToResume() }
        .alert(String(localized: "结束一起听？"), isPresented: $confirmingEnd) {
            Button(String(localized: "取消"), role: .cancel) {}
            Button(String(localized: "结束"), role: .destructive) {
                Haptics.light()
                Task { await controller.end() }
            }
        } message: {
            Text("对方会收到通知，聊天也会断开")
        }
    }

    // MARK: Detents

    private var fitDetent: PresentationDetent { .height(max(collapsedHeight, 240)) }

    private var detents: Set<PresentationDetent> {
        guard usesRoomLayout else { return [.medium, .large] }
        return chatShown ? [fitDetent, .large] : [fitDetent]
    }

    /// The selection always names a detent in `detents`: it is derived from
    /// `expanded`, and a drag to the large detent sets `expanded`.
    private var detentSelection: Binding<PresentationDetent> {
        Binding(
            get: {
                if usesRoomLayout { return showsHistory ? .large : fitDetent }
                return expanded ? .large : .medium
            },
            set: { detent in
                let large = detent == .large
                guard large != expanded else { return }
                withAnimation(reduceMotion ? .easeOut(duration: 0.2) : AppAnimation.smooth) { expanded = large }
                if large, chatShown { Haptics.selectionChanged() }
            })
    }

    private func openHistory() {
        guard chatShown, !expanded else { return }
        Haptics.selectionChanged()
        withAnimation(reduceMotion ? .easeOut(duration: 0.2) : AppAnimation.smooth) { expanded = true }
    }

    private func collapseHistory() {
        guard expanded else { return }
        withAnimation(reduceMotion ? .easeOut(duration: 0.2) : AppAnimation.smooth) { expanded = false }
    }

    private func consumeHistoryRequest() {
        guard chat.historyRequested else { return }
        chat.historyRequested = false
        if chatShown { expanded = true }
    }

    /// Collapsed height = content + input pill + the home-indicator inset.
    /// Measured only while collapsed (the expanded layout drops the bubbles and lyric line).
    private func updateCollapsedHeight() {
        guard !expanded, headerHeight > 0 else { return }
        let pill = chatShown ? pillHeight : 0
        let height = (headerHeight + pill + ListenTogetherSheetMetrics.bottomInset).rounded()
        guard abs(height - collapsedHeight) >= 1 else { return }
        withAnimation(reduceMotion ? nil : AppAnimation.smooth) { collapsedHeight = height }
        ListenTogetherSheetMetrics.lastCollapsedHeight = height
    }

    // MARK: Layouts

    private var classicLayout: some View {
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
        }
        .scrollDismissesKeyboard(.interactively)
    }

    /// Collapsed: header, title, now playing, lyric line, input pill; sized to fit.
    /// Expanded: the same header (without bubbles and lyric) over the history drawer.
    private var roomLayout: some View {
        VStack(spacing: 0) {
            ScrollView {
                roomView
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        headerHeight = height
                        updateCollapsedHeight()
                    }
            }
            .scrollDismissesKeyboard(.interactively)
            .modifier(ListenTogetherBounceWhenNeeded())
            // Exactly its content when there is room; scrolls when the keyboard leaves less.
            .frame(maxHeight: headerHeight > 0 ? headerHeight : nil)
            if showsHistory {
                ListenTogetherChatHistory(focus: $chatFocused, onCollapse: collapseHistory)
                    .padding(.horizontal, Theme.Spacing.small)
                    .frame(minHeight: 140, maxHeight: .infinity)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if chatShown {
                ListenTogetherChatInputPill(draft: $draft, focus: $chatFocused, expanded: showsHistory,
                                            onOpenHistory: openHistory)
                    .padding(.horizontal, Theme.Spacing.phonePage)
                    .padding(.top, Theme.Spacing.small)
                    .padding(.bottom, Theme.Spacing.control)
                    .frame(maxWidth: 560)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        pillHeight = height
                        updateCollapsedHeight()
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(AppAnimation.smooth, value: chatShown)
        .animation(AppAnimation.smooth, value: controller.friend?.id)
        .animation(AppAnimation.smooth, value: controller.phase)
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
        VStack(spacing: 0) {
            HStack {
                Spacer()
                moreMenu
            }
            .padding(.top, 10)
            .padding(.trailing, Theme.Spacing.small)
            VStack(spacing: Theme.Spacing.component) {
                ListenTogetherRoomHeader(me: controller.me, friend: controller.friend,
                                         connected: controller.phase == .connected,
                                         showsBubbles: chatShown && !expanded,
                                         onOpenHistory: openHistory)
                VStack(spacing: Theme.Spacing.tight) {
                    Text(roomTitle)
                        .font(.title3.bold())
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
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
                    VStack(spacing: Theme.Spacing.small) {
                        nowPlaying(track)
                        if !showsHistory {
                            ListenTogetherLyricLine(trackID: track.id, songName: track.name)
                        }
                    }
                }
            }
            .padding(.horizontal, Theme.Spacing.largeSection)
            .padding(.bottom, chatShown ? Theme.Spacing.small : Theme.Spacing.largeSection)
        }
    }

    /// ••• at the top right: 复制邀请链接 (when this side has one) and 结束一起听.
    private var moreMenu: some View {
        Menu {
            if let url = controller.shareURL {
                Button {
                    UIPasteboard.general.string = "来和我一起听歌吧！用网易云音乐打开这个链接加入：" + url.absoluteString
                    Haptics.light()
                    ToastCenter.shared.show(String(localized: "邀请链接已复制"))
                } label: {
                    Label("复制邀请链接", systemImage: "link")
                }
            }
            Button(role: .destructive) {
                confirmingEnd = true
            } label: {
                Label("结束一起听", systemImage: "xmark.circle")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(String(localized: "更多"))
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

// MARK: - Sheet metrics

enum ListenTogetherSheetMetrics {
    /// Remembered between presentations so the sheet opens at its last size.
    nonisolated(unsafe) static var lastCollapsedHeight: CGFloat = 460

    /// The home-indicator inset of the window (never the keyboard): part of a
    /// height detent, below the input pill.
    @MainActor static var bottomInset: CGFloat {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        return (windows.first(where: \.isKeyWindow) ?? windows.first)?.safeAreaInsets.bottom ?? 0
    }
}

/// Bounces only when the content is taller than the scroll view (iOS 16.4+).
struct ListenTogetherBounceWhenNeeded: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.scrollBounceBehavior(.basedOnSize)
        } else {
            content
        }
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
#endif
