#if os(iOS)
import SwiftUI
import UIKit

// 「一起听 聊天」 inside the 一起听 sheet, below the now-playing card. Shown only
// while ListenTogetherChatController is active (NetEase room + friend there);
// otherwise this view is never built. Bubbles in the NetEase 一起听 style:
// mine on the right in the accent colour, the friend's on the left with the
// avatar from the room info.

struct ListenTogetherChatSection: View {
    @ObservedObject private var chat = ListenTogetherChatController.shared
    @ObservedObject private var controller = ListenTogetherController.shared
    var focus: FocusState<Bool>.Binding
    @State private var draft = ""
    @ScaledMetric(relativeTo: .body) private var listHeight: CGFloat = 228
    @ScaledMetric(relativeTo: .body) private var emptyHeight: CGFloat = 76
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(focus: FocusState<Bool>.Binding) {
        self.focus = focus
    }

    static let inputAnchor = "lt-chat-input"
    private static let bottomAnchor = "lt-chat-bottom"

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, Theme.Spacing.component)
                .padding(.top, Theme.Spacing.control)
                .padding(.bottom, Theme.Spacing.small)
            messageList
            inputBar
                .padding(.horizontal, Theme.Spacing.control)
                .padding(.top, Theme.Spacing.small)
                .padding(.bottom, Theme.Spacing.control)
                .id(Self.inputAnchor)
        }
        .background(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
            .fill(Color(uiColor: .secondarySystemBackground)))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
            .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Theme.Spacing.small) {
            Label("聊天", systemImage: "bubble.left.and.bubble.right.fill")
                .font(Theme.Typography.secondary.weight(.semibold))
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.hierarchical)
            Spacer(minLength: Theme.Spacing.small)
            HStack(spacing: 5) {
                if chat.status == .connecting {
                    ProgressView().controlSize(.mini).tint(Color.secondary)
                } else {
                    Circle().fill(statusColor).frame(width: 6, height: 6)
                }
                Text(statusText)
                    .font(Theme.Typography.badge)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
            .animation(AppAnimation.standard, value: chat.status)
            .accessibilityElement(children: .combine)
        }
    }

    private var statusText: String {
        switch chat.status {
        case .connected: String(localized: "已连接聊天")
        case .connecting: String(localized: "连接中")
        case .unavailable, .off: String(localized: "聊天暂不可用")
        }
    }

    private var statusColor: Color {
        switch chat.status {
        case .connected: .green
        case .connecting: .orange
        case .unavailable, .off: .secondary
        }
    }

    // MARK: Messages

    @ViewBuilder
    private var messageList: some View {
        if chat.messages.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "ellipsis.bubble")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                Text(controller.friend.map { String(localized: "和 \($0.nickname) 打个招呼吧") } ?? String(localized: "打个招呼吧"))
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                Text("对方也要用 Coda 才能看到，网易云官方 App 看不到这里的消息")
                    .font(Theme.Typography.badge)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, Theme.Spacing.component)
            .frame(maxWidth: .infinity)
            .frame(minHeight: emptyHeight)
            .transition(.opacity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(chat.messages.enumerated()), id: \.element.id) { index, message in
                            row(message, index: index)
                                .transition(insertion(for: message))
                        }
                        Color.clear.frame(height: 1).id(Self.bottomAnchor)
                    }
                    .padding(.horizontal, Theme.Spacing.control)
                    .padding(.vertical, Theme.Spacing.tight)
                    // Few messages sit at the bottom, next to the input, like a chat.
                    .frame(minHeight: listHeight, alignment: .bottom)
                    .animation(reduceMotion ? .easeOut(duration: 0.15) : AppAnimation.spring, value: chat.messages.count)
                }
                .frame(height: listHeight)
                .scrollDismissesKeyboard(.interactively)
                .mask(fadeMask)
                .onAppear { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
                .onChange(of: chat.messages.last?.id) { _ in
                    withAnimation(reduceMotion ? nil : AppAnimation.smooth) {
                        proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
                    }
                }
                .onChange(of: focus.wrappedValue) { focused in
                    guard focused else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
                    }
                }
            }
            .transition(.opacity)
        }
    }

    /// Soft top and bottom edges, so bubbles slide out of view instead of being cut.
    private var fadeMask: some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: 0.05),
            .init(color: .black, location: 0.95),
            .init(color: .clear, location: 1),
        ], startPoint: .top, endPoint: .bottom)
    }

    private func insertion(for message: ListenTogetherChatMessage) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .scale(scale: 0.85, anchor: message.isMine ? .bottomTrailing : .bottomLeading)
                .combined(with: .opacity)
                .combined(with: .offset(y: 8)),
            removal: .opacity)
    }

    @ViewBuilder
    private func row(_ message: ListenTogetherChatMessage, index: Int) -> some View {
        let messages = chat.messages
        let previous = index > 0 ? messages[index - 1] : nil
        let next = index + 1 < messages.count ? messages[index + 1] : nil
        let showsTime = previous.map { message.date.timeIntervalSince($0.date) > 5 * 60 } ?? true
        let startsGroup = showsTime || previous?.senderID != message.senderID
        let endsGroup = next == nil || next?.senderID != message.senderID
            || (next.map { $0.date.timeIntervalSince(message.date) > 5 * 60 } ?? false)
        VStack(spacing: 0) {
            if showsTime {
                Text(message.date, style: .time)
                    .font(Theme.Typography.badge)
                    .foregroundStyle(.tertiary)
                    .padding(.top, index == 0 ? 2 : 10)
                    .padding(.bottom, 6)
            }
            ListenTogetherChatBubbleRow(message: message,
                                        friend: controller.friend,
                                        startsGroup: startsGroup,
                                        endsGroup: endsGroup,
                                        onRetry: { chat.retry(message) })
                .padding(.top, startsGroup && !showsTime ? 8 : 2)
        }
    }

    // MARK: Input

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { chat.canSend && !trimmedDraft.isEmpty }

    private var inputBar: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(alignment: .bottom, spacing: Theme.Spacing.small) {
                TextField(chat.canSend ? String(localized: "说点什么…") : String(localized: "聊天连接中…"),
                          text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .font(Theme.Typography.body)
                    .focused(focus)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .onChange(of: draft) { value in
                        if value.count > ListenTogetherChatPayload.maxCharacters {
                            draft = String(value.prefix(ListenTogetherChatPayload.maxCharacters))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.primary.opacity(0.07)))
                    .accessibilityLabel(String(localized: "聊天输入框"))
                Button(action: send) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(canSend ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(0.15))))
                        .scaleEffect(canSend ? 1 : 0.92)
                        .contentShape(Circle())
                }
                .buttonStyle(.pressable)
                .disabled(!canSend)
                .animation(AppAnimation.snappy, value: canSend)
                .accessibilityLabel(String(localized: "发送"))
                .padding(.bottom, 1)
            }
            if draft.count > ListenTogetherChatPayload.maxCharacters - 50 {
                Text("\(draft.count)/\(ListenTogetherChatPayload.maxCharacters)")
                    .font(Theme.Typography.badge.monospacedDigit())
                    .foregroundStyle(draft.count >= ListenTogetherChatPayload.maxCharacters ? Color.orange : Color.secondary)
                    .transition(.opacity)
            }
        }
        .animation(AppAnimation.standard, value: draft.count > ListenTogetherChatPayload.maxCharacters - 50)
    }

    private func send() {
        guard canSend else { return }
        if chat.send(draft) {
            draft = ""
        }
        // Keep the keyboard up for the next message.
        focus.wrappedValue = true
    }
}

// MARK: - Bubble row

struct ListenTogetherChatBubbleRow: View {
    let message: ListenTogetherChatMessage
    let friend: ListenTogetherUser?
    let startsGroup: Bool
    let endsGroup: Bool
    let onRetry: () -> Void
    @ScaledMetric(relativeTo: .body) private var avatarSide: CGFloat = 30

    init(message: ListenTogetherChatMessage, friend: ListenTogetherUser?, startsGroup: Bool, endsGroup: Bool,
         onRetry: @escaping () -> Void) {
        self.message = message
        self.friend = friend
        self.startsGroup = startsGroup
        self.endsGroup = endsGroup
        self.onRetry = onRetry
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if message.isMine {
                Spacer(minLength: 48)
                HStack(alignment: .bottom, spacing: 6) {
                    stateMark
                    bubble
                }
            } else {
                Group {
                    if startsGroup {
                        ListenTogetherAvatar(user: friend, side: avatarSide)
                    } else {
                        Color.clear.frame(width: avatarSide, height: 1)
                    }
                }
                .accessibilityHidden(true)
                bubble
                Spacer(minLength: 48)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var bubble: some View {
        Text(message.text)
            .font(Theme.Typography.body)
            .foregroundStyle(message.isMine ? Color.white : Color.primary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(
                ListenTogetherChatBubbleShape(isMine: message.isMine, startsGroup: startsGroup, endsGroup: endsGroup)
                    .fill(message.isMine ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.white.opacity(0.11)))
            )
            .opacity(message.state == .sending ? 0.75 : 1)
            .animation(AppAnimation.standard, value: message.state)
    }

    @ViewBuilder
    private var stateMark: some View {
        switch message.state {
        case .sending:
            ProgressView().controlSize(.mini).tint(Color.secondary)
                .transition(.opacity)
        case .failed:
            Button(action: onRetry) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(.red)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(String(localized: "发送失败，点按重试"))
            .transition(.scale.combined(with: .opacity))
        case .sent:
            EmptyView()
        }
    }

    private var accessibilityText: String {
        let who = message.isMine ? String(localized: "我") : message.senderName
        let state: String
        switch message.state {
        case .sending: state = String(localized: "，发送中")
        case .failed: state = String(localized: "，发送失败")
        case .sent: state = ""
        }
        return "\(who)：\(message.text)\(state)"
    }
}

/// A bubble with a tighter corner on the sender's side between grouped messages.
struct ListenTogetherChatBubbleShape: Shape {
    let isMine: Bool
    let startsGroup: Bool
    let endsGroup: Bool

    func path(in rect: CGRect) -> Path {
        let big: CGFloat = 18, small: CGFloat = 5
        let limit = min(rect.width, rect.height) / 2
        // NetEase-style: the first bubble of a group has a small corner by the
        // avatar; inside a group the sender's side stays tight, the last one rounds off.
        let sideTop = small
        let sideBottom = endsGroup ? big : small
        let tl = min(isMine ? big : sideTop, limit)
        let tr = min(isMine ? sideTop : big, limit)
        let bl = min(isMine ? big : sideBottom, limit)
        let br = min(isMine ? sideBottom : big, limit)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - tr, y: rect.minY + tr), radius: tr,
                    startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        path.addArc(center: CGPoint(x: rect.maxX - br, y: rect.maxY - br), radius: br,
                    startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + bl, y: rect.maxY - bl), radius: bl,
                    startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
        path.addArc(center: CGPoint(x: rect.minX + tl, y: rect.minY + tl), radius: tl,
                    startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}

// MARK: - Unread badge

/// The count of unread chat messages on the 一起听 toolbar button.
struct ListenTogetherChatUnreadBadge: View {
    let count: Int

    var body: some View {
        Text(count > 9 ? "9+" : "\(count)")
            .font(.system(size: 10, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .frame(minWidth: 16, minHeight: 16)
            .background(Capsule().fill(Color.red))
            .overlay(Capsule().strokeBorder(.black.opacity(0.35), lineWidth: 1))
            .fixedSize()
            .accessibilityLabel(String(localized: "\(count) 条未读消息"))
    }
}
#endif
