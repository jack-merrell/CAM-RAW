import ExtensionKit
import LockedCameraCapture
import SwiftUI

@main
struct RawLockedCamera: LockedCameraCaptureExtension {
    var body: some LockedCameraCaptureExtensionScene {
        LockedCameraCaptureUIScene { session in
            CameraScreen(lockedSession: session)
                .preferredColorScheme(.dark)
        }
    }
}
