import SwiftUI

@main struct MyApp: App {
    @UIApplicationDelegateAdaptor(RepairModelBackgroundDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if CommandLine.arguments.contains("--cinematic-glow-probe") { CinematicGlowDeviceProbe() }
            else if CommandLine.arguments.contains("--relighting-phases-probe") || CommandLine.arguments.contains("--lighting-halo-probe") { RelightingDeviceProbe() }
            else if CommandLine.arguments.contains("--depth-lens-probe") { DepthLensDeviceProbe() }
            else { ContentView() }
            #else
            ContentView()
            #endif
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            RepairModelDownload.shared.setAppActive(phase == .active)
        }
    }
}
