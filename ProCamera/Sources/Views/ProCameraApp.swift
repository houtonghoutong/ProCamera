import SwiftUI
import Photos

@main
struct ProCameraApp: App {
    init() {
        AestheticProfile.migrateLegacyDefaults()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}
