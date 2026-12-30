import Combine
import Foundation
#if os(iOS)
import UIKit
#endif

/// How much the now-playing page may animate right now.
///
/// - `isActive`: the app is frontmost and the screen unlocked. The dynamic
///   background and the word-by-word wipe stop the moment it resigns active
///   (lock, Control Center, app switcher), not only on entering the background.
/// - `reduced`: the phone is hot (thermal state serious / critical) or in Low
///   Power Mode. The dynamic background then settles into a static blurred
///   cover and lyrics fall back to whole-line highlighting, until it recovers.
///   Every switch is written to the run log (category 性能).
@MainActor
public final class RenderBudget: ObservableObject {
    public static let shared = RenderBudget()

    @Published public private(set) var reduced = false
    @Published public private(set) var isActive = true
    private var observers: [NSObjectProtocol] = []

    /// Dynamic background and karaoke wipes may run.
    public var allowsMotion: Bool { isActive && !reduced }

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { RenderBudget.shared.evaluate() }
        })
        observers.append(center.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { RenderBudget.shared.evaluate() }
        })
        #if os(iOS)
        isActive = UIApplication.shared.applicationState == .active
        for (name, active) in [(UIApplication.didBecomeActiveNotification, true),
                               (UIApplication.willResignActiveNotification, false),
                               (UIApplication.didEnterBackgroundNotification, false),
                               (UIApplication.protectedDataWillBecomeUnavailableNotification, false)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { RenderBudget.shared.setActive(active) }
            })
        }
        #endif
        evaluate(initial: true)
    }

    private func setActive(_ value: Bool) {
        if isActive != value { isActive = value }
    }

    private static var reason: String? {
        let info = ProcessInfo.processInfo
        switch info.thermalState {
        case .critical: return "温度 危急"
        case .serious: return "温度 严重"
        default: break
        }
        return info.isLowPowerModeEnabled ? "低电量模式" : nil
    }

    private func evaluate(initial: Bool = false) {
        let reason = Self.reason
        let next = reason != nil
        guard next != reduced || initial else { return }
        reduced = next
        if next {
            RunLog.warning(.performance, "渲染降级（\(reason ?? "")）：动态背景 → 静态模糊封面，逐字歌词 → 整行高亮")
        } else if !initial {
            RunLog.info(.performance, "渲染恢复：动态背景与逐字歌词恢复正常")
        }
    }
}
