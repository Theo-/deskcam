import SwiftUI

@main
struct DesktopCamApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("Desktop Cam", id: "main") {
            RootView()
                .environmentObject(model)
                .ignoresSafeArea()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 480, height: 270)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
