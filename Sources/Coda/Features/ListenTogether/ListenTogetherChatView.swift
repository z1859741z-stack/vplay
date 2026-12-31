#if os(iOS)
import Combine
import SwiftUI
import UIKit

// 「一起听 聊天」 pieces of the 一起听 sheet (build 122): the two avatars with
// each person's latest message floating above them, the typing bubble, ❤️,
// the current lyric line, the input pill and the history drawer. Built only
// while ListenTogetherChatController is active (NetEase room + friend there),
// except the header, which also shows the waiting state without any chat.

private enum ChatStyle {
    /// Translucent bubbles on the dark sheet: mine red, the friend's grey.
    static let mineFill = Theme.accent.opacity(0.34)
    static let friendFill = Color.white.opacity(0.12)
    static let pillFill = Color.white.opacity(0.08)
}

// MARK: - Header: avatars + bubbles

/// Me and the friend side by side, joined by a dashed line; each person's
/// latest message (or 「正在输入」) floats above their own avatar. The bubble
/// row keeps its height whether or not a bubble is showing, so nothing moves.
struct ListenTogetherRoomHeader: View {
    @ObservedObject private var chat = ListenTogetherChatController.shared
    let me: ListenTogetherUser?
    let friend: ListenTogetherUser?
    let connected: Bool
    /// Collapsed sheet with the chat on: reserve and show the bubble row.
    let showsBubbles: Bool
    let onOpenHistory: () -> Void

    static let columnWidth: CGFloat = 132
    static let columnGap: CGFloat = 8
    static let avatarSide: CGFloat = 64
    @ScaledMetric(relativeTo: .footnote) private var bubbleRowHeight: CGFloat = 56
    @State private var dashPhase: CGFloat = 0
    @State private var waitingPulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(me: ListenTogetherUser?, friend: ListenTogetherUser?, connected: Bool, showsBubbles: Bool,
         onOpenHistory: @escaping () -> Void) {
        self.me = me
        self.friend = friend
        self.connected = connected
        self.showsBubbles = showsBubbles
        self.onOpenHistory = onOpenHistory
    }

    var body: some View {
        VStack(spacing: 6) {
            if showsBubbles {
                HStack(alignment: .bottom, spacing: Self.columnGap) {
                    bubbleSlot(mine: true)
                    bubbleSlot(mine: false)
                }
                .frame(height: bubbleRowHeight, alignment: .bottom)
                .transition(.opacity)
            }
            HStack(spacing: Self.columnGap) {
                avatar(me, label: String(localized: "我"))
                    .frame(width: Self.columnWidth)
                friendColumn
                    .frame(width: Self.columnWidth)
            }
            .background(alignment: .leading) { link }
            .overlay(alignment: .topLeading) {
                ListenTogetherHeartLayer(source: .sheet)
                    .frame(width: Self.columnWidth * 2 + Self.columnGap, height: Self.avatarSide)
                    .allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.2) : AppAnimation.spring, value: chat.myBubble?.id)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : AppAnimation.spring, value: chat.friendBubble?.id)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : AppAnimation.spring, value: chat.friendTyping)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) { dashPhase = 1 }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { waitingPulse = true }
        }
    }

    // MARK: Bubbles

    @ViewBuilder
    private func bubbleSlot(mine: Bool) -> some View {
        ZStack(alignment: .bottom) {
            if mine, let bubble = chat.myBubble {
                speech(bubble, mine: true)
            } else if !mine, chat.friendTyping {
                Button(action: onOpenHistory) {
                    ListenTogetherSpeechBubble(fill: ChatStyle.friendFill) { ListenTogetherTypingLabel() }
                }
                .buttonStyle(.plain)
                .id("typing")
                .transition(bubbleTransition)
                .accessibilityLabel(String(localized: "对方正在输入"))
            } else if !mine, let bubble = chat.friendBubble {
                speech(bubble, mine: false)
            }
        }
        .frame(width: Self.columnWidth, alignment: .bottom)
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private func speech(_ bubble: ListenTogetherChatBubble, mine: Bool) -> some View {
        Button(action: onOpenHistory) {
            ListenTogetherSpeechBubble(fill: mine ? ChatStyle.mineFill : ChatStyle.friendFill) {
                Text(bubble.isLyric ? "♪ " + bubble.text : bubble.text)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.white.opacity(mine ? 0.96 : 0.9))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
            }
        }
        .buttonStyle(.plain)
        .id(bubble.id)
        .transition(bubbleTransition)
        .accessibilityLabel(mine ? String(localized: "我：\(bubble.text)")
                                 : String(localized: "\(friend?.nickname ?? "")：\(bubble.text)"))
        .accessibilityHint(String(localized: "打开聊天记录"))
    }

    private var bubbleTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(insertion: .scale(scale: 0.6, anchor: .bottom).combined(with: .opacity),
                           removal: .opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
    }

    // MARK: Avatars

    private func avatar(_ user: ListenTogetherUser?, label: String) -> some View {
        CachedAsyncImage(url: user?.avatarURL) {
            ZStack { Circle().fill(.quaternary); Image(systemName: "person.fill").foregroundStyle(.secondary) }
        }
        .frame(width: Self.avatarSide, height: Self.avatarSide)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Theme.accent.opacity(connected ? 0.9 : 0), lineWidth: 2))
        .accessibilityElement()
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private var friendColumn: some View {
        if let friend {
            avatar(friend, label: friend.nickname)
                .contentShape(Circle())
                .onTapGesture(count: 2) {
                    guard chat.canSend else { return }
                    chat.sendHeart()
                }
                .accessibilityAction(named: Text("送一颗 ❤️")) { chat.sendHeart() }
                .transition(.scale(scale: 0.6).combined(with: .opacity))
        } else {
            Circle()
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                .foregroundStyle(.secondary)
                .frame(width: Self.avatarSide, height: Self.avatarSide)
                .overlay(Image(systemName: "person.badge.plus").font(.system(size: 22)).foregroundStyle(.secondary))
                .scaleEffect(waitingPulse ? 1.05 : 0.95)
                .accessibilityLabel(String(localized: "等待好友"))
                .transition(.opacity)
        }
    }

    /// The dashed line between the two avatars (flowing once connected).
    private var link: some View {
        let half = Self.columnWidth / 2, radius = Self.avatarSide / 2
        let start = half + radius + 6
        let end = Self.columnWidth + Self.columnGap + half - radius - 6
        return Path { path in
            path.move(to: CGPoint(x: start, y: Self.avatarSide / 2))
            path.addLine(to: CGPoint(x: end, y: Self.avatarSide / 2))
        }
        .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [5, 5], dashPhase: connected ? -dashPhase * 10 : 0))
        .foregroundStyle(connected ? Theme.accent : Color.secondary.opacity(0.5))
        .frame(width: Self.columnWidth * 2 + Self.columnGap, height: Self.avatarSide)
        .animation(AppAnimation.smooth, value: connected)
        .accessibilityHidden(true)
    }
}

// MARK: - Speech bubble

/// A rounded bubble with a small tail at the bottom centre, pointing down at an avatar or button.
struct ListenTogetherSpeechBubble<Content: View>: View {
    let fill: Color
    @ViewBuilder let content: () -> Content

    static var tailHeight: CGFloat { 6 }

    var body: some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .padding(.bottom, Self.tailHeight)
            .background(ListenTogetherSpeechBubbleShape(tailHeight: Self.tailHeight).fill(fill))
            .contentShape(Rectangle())
    }
}

struct ListenTogetherSpeechBubbleShape: Shape {
    var tailHeight: CGFloat
    var tailWidth: CGFloat = 12

    func path(in rect: CGRect) -> Path {
        let body = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - tailHeight)
        let radius = min(15, body.height / 2)
        var path = Path(roundedRect: body, cornerRadius: radius, style: .continuous)
        let mid = rect.midX
        path.move(to: CGPoint(x: mid - tailWidth / 2, y: body.maxY - 0.5))
        path.addQuadCurve(to: CGPoint(x: mid, y: rect.maxY), control: CGPoint(x: mid - 1.5, y: body.maxY + 1))
        path.addQuadCurve(to: CGPoint(x: mid + tailWidth / 2, y: body.maxY - 0.5), control: CGPoint(x: mid + 1.5, y: body.maxY + 1))
        path.closeSubpath()
        return path
    }
}

/// 「正在输入 · · ·」 with the dots bouncing in turn.
struct ListenTogetherTypingLabel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            Text("正在输入")
                .font(Theme.Typography.caption)
                .foregroundStyle(.white.opacity(0.85))
            ListenTogetherTypingDots(animating: !reduceMotion)
        }
        .lineLimit(1)
    }
}

struct ListenTogetherTypingDots: View {
    let animating: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animating)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { index in
                    let phase = animating ? (sin((t * 2 * .pi / 1.1) - Double(index) * 0.9) + 1) / 2 : 0.5
                    Circle()
                        .fill(Color.white.opacity(0.45 + 0.45 * phase))
                        .frame(width: 4, height: 4)
                        .offset(y: -2.5 * phase)
                }
            }
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }
}

// MARK: - Hearts

/// ❤️ floating up. In the sheet they rise over the receiver's avatar (the
/// friend's when I sent it, mine when the friend did); by the toolbar button
/// they rise from the button while the sheet is closed.
struct ListenTogetherHeartLayer: View {
    enum Source { case sheet, toolbar }

    let source: Source
    @ObservedObject private var chat = ListenTogetherChatController.shared
    @State private var hearts: [ListenTogetherHeart] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(source: Source) {
        self.source = source
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(hearts) { heart in
                    ListenTogetherFloatingHeart(reduceMotion: reduceMotion, rise: source == .sheet ? 120 : 90)
                        .position(origin(for: heart, in: geo.size))
                }
            }
        }
        .onReceive(chat.hearts) { heart in
            switch source {
            case .sheet: guard chat.sheetOpen else { return }
            case .toolbar: guard !chat.sheetOpen, !heart.fromMe else { return }
            }
            hearts.append(heart)
            if hearts.count > 8 { hearts.removeFirst(hearts.count - 8) }
            let id = heart.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                hearts.removeAll { $0.id == id }
            }
        }
    }

    private func origin(for heart: ListenTogetherHeart, in size: CGSize) -> CGPoint {
        switch source {
        case .toolbar:
            return CGPoint(x: size.width / 2, y: size.height / 2)
        case .sheet:
            let half = ListenTogetherRoomHeader.columnWidth / 2
            let friendX = ListenTogetherRoomHeader.columnWidth + ListenTogetherRoomHeader.columnGap + half
            return CGPoint(x: heart.fromMe ? friendX : half, y: size.height / 2)
        }
    }
}

struct ListenTogetherFloatingHeart: View {
    let reduceMotion: Bool
    let rise: CGFloat
    @State private var popped = false
    @State private var risen = false
    @State private var faded = false
    @State private var drift = CGFloat.random(in: -18...18)
    @State private var tilt = Double.random(in: -14...14)

    init(reduceMotion: Bool, rise: CGFloat) {
        self.reduceMotion = reduceMotion
        self.rise = rise
    }

    var body: some View {
        Text("❤️")
            .font(.system(size: 30))
            .scaleEffect(popped ? (risen ? 1.1 : 1.25) : 0.3)
            .rotationEffect(.degrees(risen ? tilt : 0))
            .offset(x: risen ? drift : 0, y: risen ? -rise : 0)
            .opacity(faded ? 0 : 1)
            .shadow(color: Theme.accent.opacity(0.45), radius: 8, y: 2)
            .onAppear {
                if reduceMotion {
                    popped = true
                    withAnimation(.easeOut(duration: 0.3).delay(0.9)) { faded = true }
                    return
                }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.55)) { popped = true }
                withAnimation(.easeOut(duration: 1.5)) { risen = true }
                withAnimation(.easeIn(duration: 0.7).delay(0.8)) { faded = true }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Current lyric line

/// One line of the current lyric under the now-playing card (original · translation).
/// Shown while the song has lyrics; it hides only after they have been gone
/// 1.5 s, so a song change does not make the sheet jump twice. Long-press
/// sends the line as a quote.
///
/// Timing (123): the line is chosen from `LyricsCursor` itself — the same
/// projected engine clock, per-song offset, 0.2 s line lead and line
/// selection as the lyrics page — and redrawn by a TimelineView scheduled at
/// the exact next line boundary, instead of waiting for the cursor to publish
/// `activeIndex` (which off the lyrics page only happens on a 200 ms sample or
/// a sleep-based transition) and then cross-fading for 0.25 s. Seeks, pauses
/// and song changes re-plan at once through `timingRevision`. The text swaps
/// without animation (114 rule: no motion here at all).
struct ListenTogetherLyricLine: View {
    @ObservedObject private var cursor = PlayerService.shared.lyricsCursor
    @ObservedObject private var chat = ListenTogetherChatController.shared
    @ObservedObject private var budget = RenderBudget.shared
    let trackID: Int?
    let songName: String?
    @State private var shown = false
    /// The last line shown, kept through an empty (interlude) line.
    @State private var held: (trackID: Int?, text: String)?
    @State private var hideCheck: DispatchWorkItem?
    /// 「一起听 歌词行」 is logged once per song.
    @MainActor private static var loggedTrackID: Int?

    init(trackID: Int?, songName: String?) {
        self.trackID = trackID
        self.songName = songName
    }

    var body: some View {
        Group {
            if shown {
                TimelineView(.explicit(boundaries)) { context in
                    lineView(Self.currentText(at: max(context.date, Date()), cursor: cursor) ?? heldText)
                }
                .transition(.opacity)
            }
        }
        .onAppear {
            // First layout: no animation, so the sheet measures its final height at once.
            shown = Self.hasLyrics
            PlayerService.shared.listenTogetherLyricLineVisible = true
            refresh()
        }
        .onDisappear {
            PlayerService.shared.listenTogetherLyricLineVisible = false
        }
        .onChange(of: cursor.activeIndex) { _ in refresh() }
        .onChange(of: cursor.timingRevision) { _ in refresh() }
        .onChange(of: trackID) { _ in
            held = nil
            refresh()
        }
    }

    private var heldText: String? {
        guard let held, held.trackID == trackID else { return nil }
        return held.text
    }

    /// The next few line boundaries on the wall clock (each nudged 2 ms past
    /// the boundary so the redraw lands on the new line). Empty while paused,
    /// inactive (background / locked) or with the sheet's line hidden; the
    /// view re-plans on every focus change, seek, pause or song change.
    private var boundaries: [Date] {
        _ = cursor.timingRevision
        guard budget.isActive, cursor.isAdvancing else { return [] }
        var dates: [Date] = []
        var from = Date()
        while dates.count < 6, let next = cursor.nextFocusChange(after: from) {
            let date = next.addingTimeInterval(0.002)
            dates.append(date)
            from = date
        }
        return dates
    }

    private func lineView(_ line: String?) -> some View {
        Text("♪ " + (line ?? "· · ·"))
            .font(Theme.Typography.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .contextMenu { menu(line) }
            .accessibilityLabel(line.map { String(localized: "当前歌词：\($0)") } ?? String(localized: "歌词"))
    }

    @ViewBuilder
    private func menu(_ line: String?) -> some View {
        if chat.canSend, let line, !line.isEmpty {
            Button {
                chat.sendLyric(Self.quoteText(line), song: songName)
            } label: {
                Label("发送这句歌词", systemImage: "quote.bubble")
            }
        }
    }

    /// The original line only (no translation) for the quote.
    private static func quoteText(_ display: String) -> String {
        display.components(separatedBy: "  ·  ").first ?? display
    }

    private static var hasLyrics: Bool {
        PlayerService.shared.lyrics.map { !$0.isEmpty && !$0.isInstrumental } ?? false
    }

    /// The text of the line the lyrics page focuses at `date`.
    private static func currentText(at date: Date, cursor: LyricsCursor) -> String? {
        guard hasLyrics, let lyrics = PlayerService.shared.lyrics,
              let index = cursor.focusIndex(at: date) else { return nil }
        return text(in: lyrics, at: index)
    }

    private func refresh() {
        let has = Self.hasLyrics
        if has, let text = Self.currentText(at: Date(), cursor: cursor) {
            if held?.text != text || held?.trackID != trackID { held = (trackID, text) }
        }
        if has {
            logTimingOnce()
            hideCheck?.cancel(); hideCheck = nil
            if !shown { withAnimation(AppAnimation.smooth) { shown = true } }
        } else if shown, hideCheck == nil {
            let work = DispatchWorkItem {
                hideCheck = nil
                if !Self.hasLyrics { withAnimation(AppAnimation.smooth) { shown = false } }
            }
            hideCheck = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        }
    }

    private func logTimingOnce() {
        guard let trackID, Self.loggedTrackID != trackID,
              PlayerService.shared.currentTrack?.id == trackID else { return }
        Self.loggedTrackID = trackID
        let lead = cursor.leadTime, offset = cursor.songOffset
        RunLog.info(.playback, "一起听 歌词行 \(trackID) 时间源=LyricsCursor 引擎时钟投影（与歌词页同一时钟与选行）"
            + " 提前 \(String(format: "%.1f", lead))s（\(lead > 0 ? "逐行" : "逐字")）"
            + " 单曲偏移 \(String(format: "%+.1f", offset))s · 刷新=行边界定时"
            + (budget.isActive ? "" : "（未激活，暂停）"))
    }

    static func text(in lyrics: ParsedLyrics, at index: Int) -> String? {
        let original: String
        let translation: String?
        if lyrics.timeline == nil {
            guard lyrics.lines.indices.contains(index) else { return nil }
            original = lyrics.lines[index].text
            translation = lyrics.lines[index].translation
        } else {
            let lines = lyrics.synchronizedLines
            guard lines.indices.contains(index) else { return nil }
            original = lines[index].text
            translation = lines[index].translation
        }
        let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let translation = translation?.trimmingCharacters(in: .whitespacesAndNewlines), !translation.isEmpty {
            return trimmed + "  ·  " + translation
        }
        return trimmed
    }
}

// MARK: - Input pill

/// 「说点什么…」 with 「聊天记录 ︿」 and the unread badge inside; the send
/// button replaces them once there is text.
struct ListenTogetherChatInputPill: View {
    @ObservedObject private var chat = ListenTogetherChatController.shared
    @Binding var draft: String
    var focus: FocusState<Bool>.Binding
    let expanded: Bool
    let onOpenHistory: () -> Void

    init(draft: Binding<String>, focus: FocusState<Bool>.Binding, expanded: Bool, onOpenHistory: @escaping () -> Void) {
        _draft = draft
        self.focus = focus
        self.expanded = expanded
        self.onOpenHistory = onOpenHistory
    }

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasText: Bool { !trimmed.isEmpty }

    var body: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.small) {
            TextField(chat.canSend ? String(localized: "说点什么…") : String(localized: "聊天连接中…"),
                      text: $draft, axis: .vertical)
                .lineLimit(1...4)
                .font(Theme.Typography.body)
                .focused(focus)
                .submitLabel(.send)
                .onSubmit(send)
                .padding(.vertical, 11)
                .accessibilityLabel(String(localized: "聊天输入框"))
                .onChange(of: draft) { value in
                    if value.count > ListenTogetherChatPayload.maxCharacters {
                        draft = String(value.prefix(ListenTogetherChatPayload.maxCharacters))
                        return
                    }
                    chat.draftChanged(value)
                }
            trailing
                .frame(minHeight: 44)
        }
        .padding(.leading, 18)
        .padding(.trailing, hasText ? 6 : 14)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(ChatStyle.pillFill))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.05), lineWidth: 0.5))
        .animation(AppAnimation.snappy, value: hasText)
        .animation(AppAnimation.standard, value: expanded)
    }

    @ViewBuilder
    private var trailing: some View {
        if hasText {
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(chat.canSend ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.white.opacity(0.18))))
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .disabled(!chat.canSend)
            .accessibilityLabel(String(localized: "发送"))
            .transition(.scale(scale: 0.5).combined(with: .opacity))
        } else if !expanded {
            Button(action: onOpenHistory) {
                HStack(spacing: 3) {
                    Text("聊天记录")
                    Image(systemName: "chevron.up").font(.caption2.weight(.semibold))
                }
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
                .padding(.trailing, chat.unread > 0 ? 6 : 0)
                .overlay(alignment: .topTrailing) {
                    if chat.unread > 0 {
                        ListenTogetherChatUnreadBadge(count: chat.unread)
                            .offset(x: 8, y: -4)
                            .transition(.scale(scale: 0.5).combined(with: .opacity))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .animation(AppAnimation.bouncy, value: chat.unread > 0)
            .accessibilityLabel(String(localized: "聊天记录"))
            .accessibilityValue(chat.unread > 0 ? String(localized: "\(chat.unread) 条未读消息") : "")
            .transition(.opacity)
        }
    }

    private func send() {
        guard chat.canSend, hasText else { return }
        if chat.send(draft) { draft = "" }
        // Keep the keyboard up for the next message.
        focus.wrappedValue = true
    }
}

// MARK: - History drawer

/// The full chat (memory only, this session) in the expanded sheet.
struct ListenTogetherChatHistory: View {
    @ObservedObject private var chat = ListenTogetherChatController.shared
    @ObservedObject private var controller = ListenTogetherController.shared
    var focus: FocusState<Bool>.Binding
    let onCollapse: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(focus: FocusState<Bool>.Binding, onCollapse: @escaping () -> Void) {
        self.focus = focus
        self.onCollapse = onCollapse
    }

    private static let bottomAnchor = "lt-chat-bottom"

    var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.white.opacity(0.18))
                .frame(width: 34, height: 4)
                .padding(.top, 7)
                .accessibilityHidden(true)
            HStack {
                Text("聊天")
                    .font(Theme.Typography.secondary.weight(.semibold))
                Spacer()
                Button(action: onCollapse) {
                    HStack(spacing: 3) {
                        Text("收起")
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                    }
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(String(localized: "收起聊天记录"))
            }
            .padding(.horizontal, Theme.Spacing.component)
            .padding(.top, 2)
            messages
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .fill(Color.white.opacity(0.045))
                // Runs on under the input pill to the bottom of the sheet.
                .padding(.bottom, -160)
        )
    }

    @ViewBuilder
    private var messages: some View {
        if chat.messages.isEmpty && !chat.friendTyping {
            VStack(spacing: 6) {
                Image(systemName: "ellipsis.bubble")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                Text(controller.friend.map { String(localized: "和 \($0.nickname) 打个招呼吧") } ?? String(localized: "打个招呼吧"))
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                Text("对方也要用 Coda")
                    .font(Theme.Typography.badge)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(chat.messages.enumerated()), id: \.element.id) { index, message in
                            row(message, index: index)
                                .transition(insertion(for: message))
                        }
                        if chat.friendTyping {
                            typingRow
                                .padding(.top, 8)
                                .transition(.opacity)
                        }
                        Color.clear.frame(height: 1).id(Self.bottomAnchor)
                    }
                    .padding(.horizontal, Theme.Spacing.control)
                    .padding(.vertical, Theme.Spacing.small)
                    .animation(reduceMotion ? .easeOut(duration: 0.15) : AppAnimation.spring, value: chat.messages.count)
                    .animation(AppAnimation.standard, value: chat.friendTyping)
                }
                .scrollDismissesKeyboard(.interactively)
                .mask(fadeMask)
                .onAppear { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
                .onChange(of: chat.messages.last?.id) { _ in scrollToBottom(proxy) }
                .onChange(of: chat.friendTyping) { typing in if typing { scrollToBottom(proxy) } }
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

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : AppAnimation.smooth) {
            proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
        }
    }

    private var typingRow: some View {
        HStack(alignment: .top, spacing: 8) {
            ListenTogetherAvatar(user: controller.friend, side: 30)
                .accessibilityHidden(true)
            ListenTogetherTypingLabel()
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(Capsule().fill(ChatStyle.friendFill))
            Spacer(minLength: 48)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "对方正在输入"))
    }

    /// Soft top and bottom edges, so bubbles slide out of view instead of being cut.
    private var fadeMask: some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: 0.04),
            .init(color: .black, location: 0.96),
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

    @ViewBuilder
    private var content: some View {
        if message.isLyric {
            // Quote style: a bar on the leading edge, the line, and the song under it.
            HStack(alignment: .top, spacing: 8) {
                Capsule()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: 2.5)
                VStack(alignment: .leading, spacing: 3) {
                    Text(message.text)
                        .font(Theme.Typography.body)
                        .foregroundStyle(Color.white.opacity(0.95))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("♪ " + (message.song.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "歌词")))
                        .font(Theme.Typography.badge)
                        .foregroundStyle(Color.white.opacity(0.6))
                        .lineLimit(1)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(message.text)
                .font(Theme.Typography.body)
                .foregroundStyle(Color.white.opacity(message.isMine ? 0.97 : 0.92))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var bubble: some View {
        content
            .textSelection(.enabled)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(
                ListenTogetherChatBubbleShape(isMine: message.isMine, startsGroup: startsGroup, endsGroup: endsGroup)
                    .fill(message.isMine ? ChatStyle.mineFill : ChatStyle.friendFill)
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
        let prefix = message.isLyric ? String(localized: "歌词 ") : ""
        return "\(who)：\(prefix)\(message.text)\(state)"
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

// MARK: - Toolbar toast

/// The friend's latest message as a small bubble above the 一起听 toolbar
/// button while the sheet is closed (same 5–10 s as in the sheet). Tap opens
/// the sheet on the history.
struct ListenTogetherToolbarToast: View {
    @ObservedObject private var chat = ListenTogetherChatController.shared
    @ObservedObject private var controller = ListenTogetherController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            if !chat.sheetOpen, chat.isActive, controller.room != nil, let bubble = chat.friendBubble {
                Button {
                    chat.requestHistory()
                    controller.present(from: .nowPlaying)
                } label: {
                    ListenTogetherSpeechBubble(fill: Color(white: 0.2).opacity(0.92)) {
                        HStack(alignment: .top, spacing: 6) {
                            ListenTogetherAvatar(user: controller.friend, side: 18)
                            Text(bubble.isLyric ? "♪ " + bubble.text : bubble.text)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .truncationMode(.tail)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: 190, alignment: .leading)
                    }
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                }
                .buttonStyle(.pressable)
                .id(bubble.id)
                .transition(reduceMotion ? .opacity
                            : .scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
                .accessibilityLabel(String(localized: "\(controller.friend?.nickname ?? "")：\(bubble.text)"))
                .accessibilityHint(String(localized: "打开聊天记录"))
            }
        }
        .fixedSize()
        .animation(reduceMotion ? .easeOut(duration: 0.2) : AppAnimation.spring, value: chat.friendBubble?.id)
        .animation(AppAnimation.standard, value: chat.sheetOpen)
    }
}

// MARK: - Unread badge

/// The count of unread chat messages (toolbar button, 聊天记录).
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
