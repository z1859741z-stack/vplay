#if os(iOS)
import UIKit
#endif

/// Light taps for play/pause, next/previous and like on iPhone/iPad.
///
/// UIKit's feedback generators already follow the system switch
/// (Settings › Sounds & Haptics › System Haptics) and stay silent in Low
/// Power Mode; on top of that nothing fires unless Coda is the active app,
/// so lock-screen, Control Center, widget and CarPlay commands stay silent.
@MainActor
enum Haptics {
    #if os(iOS)
    private static var suppressDepth = 0
    private static let impact = UIImpactFeedbackGenerator(style: .light)
    private static let selection = UISelectionFeedbackGenerator()
    private static let notification = UINotificationFeedbackGenerator()

    private static var allowed: Bool {
        suppressDepth == 0 && UIApplication.shared.applicationState == .active
    }
    #endif

    /// Play/pause and like.
    static func light() {
        #if os(iOS)
        guard allowed else { return }
        impact.impactOccurred()
        #endif
    }

    /// Next/previous.
    static func selectionChanged() {
        #if os(iOS)
        guard allowed else { return }
        selection.selectionChanged()
        #endif
    }

    /// Something finished: joined, a friend arrived (一起听).
    static func success() {
        #if os(iOS)
        guard allowed else { return }
        notification.notificationOccurred(.success)
        #endif
    }

    /// Runs `body` with no haptics: remote commands (headphones, Siri) and
    /// gestures that already gave their own feedback.
    @discardableResult
    static func withoutFeedback<T>(_ body: () throws -> T) rethrows -> T {
        #if os(iOS)
        suppressDepth += 1
        defer { suppressDepth -= 1 }
        #endif
        return try body()
    }
}
