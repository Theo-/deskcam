import SwiftUI

@main
struct DesktopCamApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var metrics = MetricsMonitor()

    var body: some Scene {
        Window("Desktop Cam", id: "main") {
            RootView()
                .environmentObject(model)
                .environmentObject(metrics)
                .ignoresSafeArea()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 480, height: 270)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        MenuBarExtra {
            MenuBarContent()
                .environmentObject(model)
                .environmentObject(metrics)
        } label: {
            MenuBarLabel(metrics: metrics)
        }
    }
}

/// The menu bar item: an icon for the baby's state and how long it has lasted.
private struct MenuBarLabel: View {
    @ObservedObject var metrics: MetricsMonitor

    var body: some View {
        if let sleep = metrics.sleep {
            Image(systemName: sleep.symbol)
            Text("\(sleep.label) \(Formatters.duration(from: sleep.since, to: max(metrics.clock, Date())))")
        } else {
            Image(systemName: "moon.stars.fill")
        }
    }
}

private struct MenuBarContent: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var metrics: MetricsMonitor
    @Environment(\.openWindow) private var openWindow
    @AppStorage("useFahrenheit") private var useFahrenheit = Formatters.fahrenheitByDefault

    var body: some View {
        if model.phase != .signedIn {
            Text("Not signed in")
        } else if let sleep = metrics.sleep {
            Text("\(model.selectedBaby?.name ?? "Baby"): \(sleep.label.lowercased()) for \(Formatters.duration(from: sleep.since, to: Date()))")
            if let asOf = sleep.asOf {
                Text("Nanit's reading from \(Formatters.clock(asOf))")
            }
        } else {
            Text("Waiting for sleep status…")
        }
        if let temperature = metrics.room.temperatureC {
            let humidity = metrics.room.humidity.map { " · \(Int($0.rounded()))% humidity" } ?? ""
            Text("\(Formatters.temperature(temperature, fahrenheit: useFahrenheit))\(humidity)")
        }
        Divider()
        Button("Show Camera") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit Desktop Cam") { NSApp.terminate(nil) }
    }
}
