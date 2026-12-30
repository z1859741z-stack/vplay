#if os(iOS)
import SwiftUI
import UIKit

/// One owner for `isIdleTimerDisabled`: the screen stays on while any reason
/// (播放页常亮, the visible lyrics while playing) asks for it, and goes back to
/// the system's auto-lock once none does.
@MainActor
enum ScreenAwakeRequests {
    private static var reasons: Set<String> = []

    static func set(_ reason: String, _ awake: Bool) {
        if awake { reasons.insert(reason) } else { reasons.remove(reason) }
        let disabled = !reasons.isEmpty
        if UIApplication.shared.isIdleTimerDisabled != disabled {
            UIApplication.shared.isIdleTimerDisabled = disabled
        }
    }
}

/// Holds one awake reason while `enabled` and the scene is active; releases
/// it when disabled, on leaving the scene's foreground, and on disappear.
struct ScreenAwakeRequest: ViewModifier {
    let reason: String
    let enabled: Bool
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear { apply() }
            .onDisappear { ScreenAwakeRequests.set(reason, false) }
            .onChange(of: enabled) { _ in apply() }
            .onChange(of: scenePhase) { _ in apply() }
    }

    private func apply() {
        ScreenAwakeRequests.set(reason, enabled && scenePhase == .active)
    }
}
#endif
