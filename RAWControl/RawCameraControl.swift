import AppIntents
import SwiftUI
import WidgetKit

@main
struct RawCameraControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.jackmerrell.rawcam.camera-control") {
            ControlWidgetButton(action: OpenRawCameraIntent()) {
                Label("RAW", image: "RawWordmark")
            }
        }
        .displayName("RAW Camera")
        .description("Open RAW to take a photo.")
    }
}
