import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var metrics: MetricsMonitor

    var body: some View {
        Group {
            switch model.phase {
            case .loading:
                LoadingView()
                    .frame(minWidth: 240, minHeight: 135)
            case .signedOut, .mfa:
                AuthScreen()
            case .signedIn:
                PlayerScreen()
                    .frame(minWidth: 240, minHeight: 135)
            }
        }
        .background(Color.black)
        .task { await model.bootstrap() }
        .onChange(of: model.phase) {
            if model.phase != .signedIn { metrics.stop() }
        }
    }
}

private struct LoadingView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 12) {
            if let message = model.errorMessage {
                Text(message).multilineTextAlignment(.center)
                HStack {
                    Button("Retry") {
                        model.errorMessage = nil
                        Task { await model.bootstrap() }
                    }
                    Button("Sign Out") { model.signOut() }
                }
            } else {
                ProgressView().controlSize(.small).colorScheme(.dark)
            }
        }
        .foregroundStyle(.white)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PlayerScreen: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var player = StreamPlayer()
    @EnvironmentObject private var metrics: MetricsMonitor
    @Environment(\.dismissWindow) private var dismissWindow
    @AppStorage("alwaysOnTop") private var alwaysOnTop = true
    @AppStorage("showMetrics") private var showMetrics = true
    @AppStorage("useFahrenheit") private var useFahrenheit = Formatters.fahrenheitByDefault
    /// Quarter turns clockwise applied to the picture, to match how the camera is mounted.
    @AppStorage("rotation") private var rotation = 0
    @AppStorage("mirror") private var mirror = false
    @StateObject private var history = HistoryModel()
    @State private var hovering = false
    /// Development hook: keep the hover controls visible, for screenshots.
    private static let controlsPinned = ProcessInfo.processInfo.environment["NANIT_SHOW_CONTROLS"] != nil
    @State private var showHistory = ProcessInfo.processInfo.environment["NANIT_SHOW_HISTORY"] != nil

    var body: some View {
        VStack(spacing: 0) {
            video
            if showHistory {
                HistoryPanel(history: history, reload: reloadHistory)
            }
        }
        .background(WindowConfigurator(mode: .player(
            alwaysOnTop: alwaysOnTop, aspect: displayedSize, footer: showHistory ? HistoryPanel.height : 0)))
        .task(id: model.selectedBaby?.uid) {
            guard let baby = model.selectedBaby else { return }
            history.goLive()
            player.start { force in try await model.streamEndpoint(forceRefresh: force) }
            if model.debugEndpoint == nil {
                metrics.start(baby: baby) { force in try await model.accessToken(forceRefresh: force) }
            } else {
                metrics.loadSample()
            }
            if showHistory { reloadHistory() }
        }
        .onChange(of: showHistory) {
            if showHistory { reloadHistory() } else { history.goLive() }
        }
        .onChange(of: history.isShowingRecording) { player.isAudioSuspended = history.isShowingRecording }
        .onChange(of: player.volume, initial: true) { history.volume = player.volume }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            guard let window = note.object as? NSWindow, window === player.view.window else { return }
            player.isWindowVisible = window.occlusionState.contains(.visible)
        }
        .onDisappear {
            // Closing the window stops video; the menu bar status keeps running.
            player.stop()
            history.goLive()
        }
    }

    private func reloadHistory() {
        guard let baby = model.selectedBaby else { return }
        if model.debugEndpoint != nil {
            history.loadSample()
            return
        }
        Task { await history.load(babyUID: baby.uid) { force in try await model.accessToken(forceRefresh: force) } }
    }

    private var badgeState: LiveBadge.State {
        if history.isShowingRecording { return .recorded }
        if metrics.controls.standby == true { return .standby }
        switch player.health {
        case .live: return .live
        case .lagging(let seconds): return .lagging(seconds)
        case .connecting: return .reconnecting
        }
    }

    /// The picture's shape after rotation: a quarter turn swaps width and height.
    private var displayedSize: CGSize {
        rotation % 2 == 0 ? player.videoSize : CGSize(width: player.videoSize.height, height: player.videoSize.width)
    }

    private var video: some View {
        ZStack {
            QuarterTurned(turns: rotation, mirrored: mirror) { VideoSurface(view: player.view) }
            if history.isShowingRecording {
                Color.black
                QuarterTurned(turns: rotation, mirrored: mirror) { ClipSurface(player: history.player) }
                recordingOverlay
            } else {
                statusOverlay
            }
            LiveBadge(state: badgeState)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(6)
            if showMetrics {
                MetricsBar(metrics: metrics)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(6)
            }
            controls
                .opacity(hovering || Self.controlsPinned ? 1 : 0)
                .animation(.easeInOut(duration: 0.15), value: hovering)
        }
        .onHover { hovering = $0 }
    }

    @ViewBuilder
    private var recordingOverlay: some View {
        switch history.clipState {
        case .loading:
            ProgressView().controlSize(.small).colorScheme(.dark)
        case .noRecording:
            overlayNote("No recording at this point", detail: "Try a different time, or return to Live.")
        case .failed:
            overlayNote("This recording could not be played", detail: "Try again, or pick a different time.")
        case .live, .playing:
            EmptyView()
        }
    }

    private func overlayNote(_ title: String, detail: String) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.callout.weight(.medium))
            Text(detail).font(.caption).foregroundStyle(.white.opacity(0.65))
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding()
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch player.status {
        case .playing:
            EmptyView()
        case .idle where model.babies.isEmpty:
            Text("No cameras found on this account.").foregroundStyle(.white)
        case .idle, .connecting:
            ProgressView().controlSize(.small).colorScheme(.dark)
        case .reconnecting where metrics.controls.standby == true:
            overlayNote("Camera is in standby", detail: "Turn standby off from the ••• menu to see video again.")
        case .reconnecting(let reason):
            VStack(spacing: 6) {
                ProgressView().controlSize(.small).colorScheme(.dark)
                Text("\(reason). Reconnecting…")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
    }

    private var controls: some View {
        VStack {
            Spacer()
            HStack(spacing: 4) {
                Text(model.selectedBaby?.name ?? "")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .padding(.leading, 6)
                Spacer(minLength: 4)
                controlButton(speakerSymbol, help: player.isMuted ? "Unmute" : "Mute") {
                    player.toggleMute()
                }
                Slider(value: $player.volume, in: 0...1)
                    .controlSize(.mini)
                    .frame(width: 70)
                    .tint(.white)
                    .colorScheme(.dark)
                    .help("Volume")
                if let nightLight = metrics.controls.nightLight {
                    controlButton(nightLight ? "lightbulb.fill" : "lightbulb",
                                  help: nightLight ? "Turn night light off" : "Turn night light on") {
                        metrics.setNightLight(!nightLight)
                    }
                }
                controlButton("clock.arrow.circlepath", help: showHistory ? "Hide history" : "Show history") {
                    withAnimation(.easeInOut(duration: 0.2)) { showHistory.toggle() }
                }
                .foregroundStyle(showHistory ? Color.accentColor : .white)
                controlButton(alwaysOnTop ? "pin.fill" : "pin.slash",
                              help: alwaysOnTop ? "Stop floating above other windows" : "Float above other windows") {
                    alwaysOnTop.toggle()
                }
                Menu {
                    menuContent
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .colorScheme(.dark)
            }
            .foregroundStyle(.white)
            .padding(4)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            .padding(6)
        }
    }

    private var speakerSymbol: String {
        switch player.volume {
        case ...0: return "speaker.slash.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    @ViewBuilder
    private var menuContent: some View {
        if model.babies.count > 1 {
            Picker("Camera", selection: Binding(
                get: { model.selectedBaby?.uid },
                set: { model.selectedBabyUID = $0 })) {
                ForEach(model.babies) { baby in
                    Text(baby.name).tag(Optional(baby.uid))
                }
            }
            .pickerStyle(.inline)
        }
        Picker("Rotate Picture", selection: $rotation) {
            Text("None").tag(0)
            Text("90° Clockwise").tag(1)
            Text("180°").tag(2)
            Text("90° Counterclockwise").tag(3)
        }
        Toggle("Mirror Picture", isOn: $mirror)
        Toggle("Show Metrics", isOn: $showMetrics)
        Picker("Temperature Unit", selection: $useFahrenheit) {
            Text("Celsius (°C)").tag(false)
            Text("Fahrenheit (°F)").tag(true)
        }
        if metrics.controls != CameraControls() {
            Section("Camera") {
                if let value = metrics.controls.nightLight {
                    Toggle("Night Light", isOn: Binding(get: { value }, set: { metrics.setNightLight($0) }))
                }
                if let value = metrics.controls.statusLight {
                    Toggle("Status Light", isOn: Binding(get: { value }, set: { metrics.setStatusLight($0) }))
                }
                if let value = metrics.controls.standby {
                    Toggle("Standby (camera off)", isOn: Binding(get: { value }, set: { metrics.setStandby($0) }))
                }
            }
        }
        if !metrics.room.isEmpty {
            Section("Room") {
                if let temperature = metrics.room.temperatureC {
                    Text("Temperature: \(Formatters.temperature(temperature, fahrenheit: useFahrenheit))")
                }
                if let humidity = metrics.room.humidity {
                    Text("Humidity: \(Int(humidity.rounded()))%")
                }
                if let light = metrics.room.lightLux {
                    Text("Light: \(light) lux")
                }
                if let night = metrics.room.isNight {
                    Text("Night vision: \(night ? "on" : "off")")
                }
            }
        }
        if !metrics.recent.isEmpty {
            Section("Recent Activity") {
                ForEach(metrics.recent) { event in
                    Text("\(Formatters.clock(event.date))  \(event.title)")
                }
            }
        }
        Divider()
        Button("Close Window") { dismissWindow(id: "main") }
        if model.debugEndpoint == nil {
            Button("Sign Out") {
                player.stop()
                metrics.stop()
                model.signOut()
            }
        }
        Button("Quit") { NSApp.terminate(nil) }
    }

    private func controlButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// Says plainly whether the picture is live right now.
private struct LiveBadge: View {
    enum State: Equatable {
        case live
        case lagging(Int)
        case reconnecting
        case recorded
        case standby
    }

    let state: State

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .monospacedDigit()
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.5), in: Capsule())
        .animation(.easeInOut(duration: 0.2), value: state)
    }

    private var text: String {
        switch state {
        case .live: return "Live"
        case .lagging(let seconds): return "Lagging \(seconds)s"
        case .reconnecting: return "Reconnecting"
        case .recorded: return "Recorded"
        case .standby: return "Standby"
        }
    }

    private var color: Color {
        switch state {
        case .live: return .red
        case .lagging: return .orange
        case .reconnecting, .standby: return .gray
        case .recorded: return Color(red: 0.49, green: 0.56, blue: 1.0)
        }
    }
}

/// Rotates its content by quarter turns while still filling the space it is given.
private struct QuarterTurned<Content: View>: View {
    let turns: Int
    var mirrored = false
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { proxy in
            let sideways = turns % 2 != 0
            content
                .frame(width: sideways ? proxy.size.height : proxy.size.width,
                       height: sideways ? proxy.size.width : proxy.size.height)
                .scaleEffect(x: mirrored ? -1 : 1, y: 1)
                .rotationEffect(.degrees(Double(turns) * 90))
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
    }
}

/// Always-visible strip with sleep state and room readings.
private struct MetricsBar: View {
    @ObservedObject var metrics: MetricsMonitor
    @AppStorage("useFahrenheit") private var useFahrenheit = Formatters.fahrenheitByDefault

    var body: some View {
        let hasContent = metrics.sleep != nil || metrics.room.temperatureC != nil || metrics.room.humidity != nil
        if hasContent {
            HStack(spacing: 8) {
                if let sleep = metrics.sleep {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Label(sleepText(sleep, now: context.date), systemImage: sleep.symbol)
                    }
                    .help("From Nanit's cloud tracking, which runs behind the phone app. The age shown is how old its latest reading is.")
                }
                if let temperature = metrics.room.temperatureC {
                    Label(Formatters.temperature(temperature, fahrenheit: useFahrenheit), systemImage: "thermometer.medium")
                }
                if let humidity = metrics.room.humidity {
                    Label("\(Int(humidity.rounded()))%", systemImage: "humidity.fill")
                }
            }
            .labelStyle(CompactLabelStyle())
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.5), in: Capsule())
            .transition(.opacity)
        }
    }
}

private extension MetricsBar {
    /// "Asleep 1h 20m", plus how stale Nanit's reading is once that is long enough to matter.
    func sleepText(_ sleep: SleepStatus, now: Date) -> String {
        let text = "\(sleep.label) \(Formatters.duration(from: sleep.since, to: now))"
        guard let asOf = sleep.asOf else { return text + " (may be out of date)" }
        let age = now.timeIntervalSince(asOf)
        // Nanit's tracking normally trails by about a quarter of an hour; only flag it beyond that.
        return age > 25 * 60 ? text + " (as of \(Formatters.duration(from: asOf, to: now)) ago)" : text
    }
}

private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
        .lineLimit(1)
        .fixedSize()
    }
}

enum Formatters {
    /// The unit to use until the user picks one: follows the Mac's region.
    static let fahrenheitByDefault = Locale.current.measurementSystem == .us

    static func temperature(_ celsius: Double, fahrenheit usesFahrenheit: Bool) -> String {
        let value = usesFahrenheit ? celsius * 9 / 5 + 32 : celsius
        return "\(Int(value.rounded()))°\(usesFahrenheit ? "F" : "C")"
    }

    static func duration(from start: Date, to end: Date) -> String {
        let minutes = max(0, Int(end.timeIntervalSince(start) / 60))
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours >= 24 { return "\(hours / 24)d \(hours % 24)h" }
        return "\(hours)h \(minutes % 60)m"
    }

    static func clock(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}

/// Applies window-level behaviour SwiftUI does not expose: floating, drag-anywhere, sizing.
struct WindowConfigurator: NSViewRepresentable {
    enum Mode: Equatable {
        /// A fixed-size panel for signing in.
        case auth(size: CGSize)
        /// The video window, shaped to the stream, with optional extra height below the video.
        case player(alwaysOnTop: Bool, aspect: CGSize, footer: CGFloat)
    }

    let mode: Mode

    final class Coordinator {
        var applied: Mode?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            let previous = coordinator.applied
            guard previous != mode else { return }
            coordinator.applied = mode
            window.isMovableByWindowBackground = true
            // The video window has no close/minimise/zoom buttons; the sign-in window keeps them.
            let hideButtons: Bool
            if case .player = mode { hideButtons = true } else { hideButtons = false }
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = hideButtons
            }
            switch mode {
            case .auth(let size):
                window.level = .normal
                window.collectionBehavior = [.fullScreenNone]
                // Setting resize increments clears any aspect lock left by the player.
                window.resizeIncrements = NSSize(width: 1, height: 1)
                window.styleMask.remove(.resizable)
                resize(window, to: size)
            case .player(let alwaysOnTop, let aspect, let footer):
                window.styleMask.insert(.resizable)
                window.level = alwaysOnTop ? .floating : .normal
                window.collectionBehavior = alwaysOnTop
                    ? [.canJoinAllSpaces, .fullScreenAuxiliary]
                    : [.fullScreenPrimary]
                guard aspect.width > 0, aspect.height > 0 else { return }

                // Only reshape when the video shape or the footer changed, not for pin toggles.
                if case .player(_, let oldAspect, let old)? = previous {
                    if oldAspect == aspect, old == footer { return }
                }
                let current = window.contentRect(forFrameRect: window.frame).size
                let cameFromAuth = previous.map { if case .auth = $0 { return true } else { return false } } ?? false
                let width = cameFromAuth ? 480 : current.width
                // With a footer the window is video plus panel, so it cannot be locked to one ratio.
                if footer > 0 {
                    window.resizeIncrements = NSSize(width: 1, height: 1)
                } else {
                    window.contentAspectRatio = aspect
                }
                resize(window, to: CGSize(width: width, height: width * aspect.height / aspect.width + footer))
            }
        }
    }

    /// Resizes the content area, keeping the window's top-left corner where it is.
    private func resize(_ window: NSWindow, to size: CGSize) {
        let content = window.contentRect(forFrameRect: window.frame).size
        guard abs(content.width - size.width) > 0.5 || abs(content.height - size.height) > 0.5 else { return }
        var frame = window.frameRect(forContentRect: CGRect(origin: .zero, size: size))
        frame.origin = CGPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        if let visible = window.screen?.visibleFrame {
            frame.origin.x = min(max(frame.origin.x, visible.minX), max(visible.minX, visible.maxX - frame.width))
            frame.origin.y = max(frame.origin.y, visible.minY)
        }
        window.setFrame(frame, display: true, animate: window.isVisible)
    }
}
