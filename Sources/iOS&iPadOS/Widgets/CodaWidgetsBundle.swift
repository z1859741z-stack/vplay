import SwiftUI
import WidgetKit

@main
struct CodaWidgetsBundle: WidgetBundle {
    var body: some Widget {
        CodaNowPlayingLiveActivity()
        CodaNowPlayingWidget()
        if #available(iOS 18.0, *) {
            CodaPlayPauseControl()
            CodaNextTrackControl()
        }
    }
}
