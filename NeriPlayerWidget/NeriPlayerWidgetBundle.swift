import SwiftUI
import WidgetKit

@main
struct NeriPlayerWidgetBundle: WidgetBundle {
    var body: some Widget {
        NowPlayingWidget()
        if #available(iOS 16.1, *) {
            NeriNowPlayingLiveActivity()
        }
    }
}
