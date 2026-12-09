import AppIntents
import SwiftUI
import WidgetKit

/// iOS 18 Control Center / Lock Screen / Action button controls. Stateless
/// buttons on purpose: a toggle would need the play state from the app,
/// which is not shareable without an App Group.
@available(iOS 18.0, *)
struct CodaPlayPauseControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.ethan.coda.control.playpause") {
            ControlWidgetButton(action: CodaTogglePlayPauseIntent()) {
                Label("Coda 播放/暂停", systemImage: "playpause.fill")
            }
        }
        .displayName("Coda 播放/暂停")
        .description("播放或暂停 Coda。")
    }
}

@available(iOS 18.0, *)
struct CodaNextTrackControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.ethan.coda.control.next") {
            ControlWidgetButton(action: CodaNextTrackIntent()) {
                Label("Coda 下一首", systemImage: "forward.fill")
            }
        }
        .displayName("Coda 下一首")
        .description("切到 Coda 的下一首歌。")
    }
}
