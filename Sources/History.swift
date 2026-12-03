import AVKit
import SwiftUI
import os

private let log = Logger(subsystem: "com.local.desktopcam", category: "history")

/// One playable stretch of Nanit's continuous recording.
struct RecordedSegment: Equatable {
    let url: URL
    /// Wall-clock time of the start of the file.
    let fileStart: Date
    /// Seconds into the file to play from and to.
    var from: Double
    var to: Double

    var start: Date { fileStart.addingTimeInterval(from) }
    var end: Date { fileStart.addingTimeInterval(to) }
}

/// Loads recent events for the timeline and plays the continuous recording from any point on it.
@MainActor
final class HistoryModel: ObservableObject {
    enum ClipState: Equatable {
        case live
        case loading
        case playing
        case noRecording
        case failed
    }

    typealias TokenProvider = @MainActor (_ forceRefresh: Bool) async throws -> String

    @Published private(set) var events: [ActivityEvent] = []
    @Published private(set) var window: ClosedRange<Date> = Date().addingTimeInterval(-12 * 3600)...Date()
    @Published private(set) var isLoading = false
    @Published private(set) var loadFailed = false
    @Published private(set) var clipState: ClipState = .live {
        didSet {
            if clipState != oldValue { log.notice("recording state: \(String(describing: self.clipState), privacy: .public)") }
        }
    }
    @Published private(set) var selected: ActivityEvent?
    /// Where the playhead sits; nil means live.
    @Published private(set) var playhead: Date?
    @Published var hours: Int = UserDefaults.standard.object(forKey: "historyHours") as? Int ?? 12 {
        didSet { UserDefaults.standard.set(hours, forKey: "historyHours") }
    }

    let player = AVQueuePlayer()
    var volume: Double = 0 {
        didSet { player.volume = Float(volume) }
    }

    var isShowingRecording: Bool { clipState != .live }

    private var babyUID: String?
    private var token: TokenProvider?
    private var segments: [ObjectIdentifier: RecordedSegment] = [:]
    private var statusObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var generation = 0
    private var isScrubbing = false
    private var isFetchingMore = false
    /// How far the queued recording reaches; the next fetch continues from here.
    private var queuedUntil = Date.distantPast
    /// How much recording to queue per request.
    private let chunk: TimeInterval = 10 * 60

    init() {
        player.actionAtItemEnd = .advance
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Spans where the baby was asleep, for shading the timeline.
    var sleepSpans: [ClosedRange<Date>] {
        var spans: [ClosedRange<Date>] = []
        var start: Date?
        for event in events {
            switch event.key {
            case "FELL_ASLEEP", "PUT_TO_SLEEP":
                if start == nil { start = event.date }
            case "WOKE_UP", "REMOVED", "REMOVED_ASLEEP":
                if let begin = start, begin <= event.date { spans.append(begin...event.date) }
                start = nil
            default:
                break
            }
        }
        return spans
    }

    // MARK: - Loading

    func load(babyUID: String, token: @escaping TokenProvider) async {
        self.babyUID = babyUID
        self.token = token
        isLoading = true
        defer { isLoading = false }
        let end = Date()
        let range = end.addingTimeInterval(-Double(hours) * 3600)...end
        do {
            let accessToken = try await token(false)
            let loaded = try await NanitAPI.events(babyUID: babyUID, accessToken: accessToken, limit: 500, window: range)
            window = range
            events = loaded.sorted { $0.date < $1.date }
            loadFailed = false
            log.notice("history loaded: \(loaded.count) events")
            // Development hook: jump straight to a point in the recording.
            if let minutes = ProcessInfo.processInfo.environment["NANIT_HISTORY_SEEK"].flatMap(Double.init), playhead == nil {
                play(from: end.addingTimeInterval(-minutes * 60))
            }
        } catch {
            loadFailed = true
            log.error("history load failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Sample data so the timeline can be exercised without an account.
    func loadSample() {
        let end = Date()
        window = end.addingTimeInterval(-Double(hours) * 3600)...end
        let script: [(Double, String, String)] = [
            (0.08, "PUT_IN_BED", "Put in bed"), (0.11, "FELL_ASLEEP", "Baby fell asleep"), (0.2, "MOTION", "Motion"),
            (0.31, "SOUND", "Sound"), (0.38, "WOKE_UP", "Baby woke up"), (0.4, "VISIT", "Parent approaching"),
            (0.42, "REMOVED", "Parent took baby out"), (0.66, "PUT_IN_BED", "Put in bed"),
            (0.7, "FELL_ASLEEP", "Baby fell asleep"), (0.82, "MOTION", "Motion"), (0.93, "WOKE_UP", "Baby woke up"),
        ]
        let length = window.upperBound.timeIntervalSince(window.lowerBound)
        events = script.enumerated().map { index, row in
            ActivityEvent(id: "sample-\(index)", key: row.1, title: row.2,
                          date: window.lowerBound.addingTimeInterval(row.0 * length))
        }
    }

    // MARK: - Scrubbing

    /// The event closest to `date`, if one is near enough to count as "at" that point.
    func nearestEvent(to date: Date) -> ActivityEvent? {
        let tolerance = window.upperBound.timeIntervalSince(window.lowerBound) * 0.02
        return events
            .min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            .flatMap { abs($0.date.timeIntervalSince(date)) <= tolerance ? $0 : nil }
    }

    /// Called continuously while dragging: moves the playhead and shows what happened there.
    func scrub(to date: Date) {
        if !isScrubbing {
            isScrubbing = true
            player.pause()
        }
        playhead = min(max(date, window.lowerBound), window.upperBound)
        selected = playhead.flatMap(nearestEvent)
    }

    /// Called when the drag ends: plays the recording from the playhead.
    func commitScrub() {
        isScrubbing = false
        guard let playhead else { return }
        // Dropping the playhead at the very end means "back to now".
        if window.upperBound.timeIntervalSince(playhead) < 60 {
            goLive()
        } else {
            play(from: playhead)
        }
    }

    func step(_ direction: Int) {
        guard !events.isEmpty else { return }
        let reference = playhead ?? window.upperBound
        let target = direction < 0
            ? events.last { $0.date < reference.addingTimeInterval(-20) }
            : events.first { $0.date > reference.addingTimeInterval(1) }
        // Start a little early so the moment itself is seen.
        if let target { play(from: target.date.addingTimeInterval(-8)) }
    }

    func goLive() {
        reset()
        selected = nil
        playhead = nil
        clipState = .live
    }

    private func reset() {
        generation += 1
        statusObservation = nil
        isFetchingMore = false
        player.pause()
        player.removeAllItems()
        segments = [:]
    }

    // MARK: - Playback

    private func play(from date: Date) {
        reset()
        playhead = date
        selected = nearestEvent(to: date)
        guard babyUID != nil else {
            clipState = .noRecording
            return
        }
        clipState = .loading
        let current = generation
        Task {
            do {
                let queued = try await enqueue(from: date, generation: current)
                guard generation == current else { return }
                if queued == 0 {
                    clipState = .noRecording
                } else {
                    player.volume = Float(volume)
                    player.play()
                }
            } catch {
                guard generation == current else { return }
                clipState = .failed
                log.error("recording load failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Fetches the next stretch of recording starting at `date` and adds it to the queue.
    private func enqueue(from date: Date, generation current: Int) async throws -> Int {
        guard let babyUID, let token else { return 0 }
        let until = date.addingTimeInterval(chunk)
        let accessToken = try await token(false)
        let fetched = try await NanitAPI.recording(babyUID: babyUID, accessToken: accessToken, from: date, to: until)
        guard generation == current else { return 0 }
        queuedUntil = until

        var count = 0
        for var segment in fetched where segment.end > date.addingTimeInterval(0.5) {
            // Begin the first file at the requested moment rather than at its start.
            if segment.start < date { segment.from = date.timeIntervalSince(segment.fileStart) }
            let asset = AVURLAsset(url: segment.url, options: ["AVURLAssetOutOfBandMIMETypeKey": "video/mp4"])
            let item = AVPlayerItem(asset: asset)
            item.forwardPlaybackEndTime = CMTime(seconds: segment.to, preferredTimescale: 600)
            if segment.from > 0 {
                await item.seek(to: CMTime(seconds: segment.from, preferredTimescale: 600),
                                toleranceBefore: .zero, toleranceAfter: .zero)
            }
            guard generation == current else { return count }
            segments[ObjectIdentifier(item)] = segment
            if count == 0, player.items().isEmpty { observe(item, generation: current) }
            player.insert(item, after: nil)
            count += 1
        }
        return count
    }

    private func observe(_ item: AVPlayerItem, generation current: Int) {
        statusObservation = item.observe(\.status) { [weak self] item, _ in
            let status = item.status
            let message = item.error?.localizedDescription ?? "unknown"
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                if status == .readyToPlay, self.clipState == .loading {
                    self.clipState = .playing
                } else if status == .failed {
                    log.error("recording playback failed: \(message, privacy: .public)")
                    self.clipState = .failed
                }
            }
        }
    }

    /// Runs twice a second during playback: follows the playhead and keeps the queue topped up.
    private func tick() {
        guard isShowingRecording, !isScrubbing, clipState == .playing || clipState == .loading else { return }
        if let item = player.currentItem, let segment = segments[ObjectIdentifier(item)] {
            if item.status == .readyToPlay {
                clipState = .playing
                let position = item.currentTime().seconds
                if position.isFinite {
                    let now = segment.fileStart.addingTimeInterval(position)
                    playhead = now
                    selected = nearestEvent(to: now)
                }
            }
            if player.items().count <= 1 { fetchMore() }
        } else if clipState == .playing, !isFetchingMore {
            // Ran off the end of everything queued.
            if Date().timeIntervalSince(queuedUntil) < 180 { goLive() } else { fetchMore() }
        }
    }

    private func fetchMore() {
        guard !isFetchingMore else { return }
        // Nothing newer exists yet: let the queue finish, then tick() returns to live.
        guard queuedUntil < Date().addingTimeInterval(-90) else { return }
        isFetchingMore = true
        let current = generation
        let start = queuedUntil
        Task {
            defer { if generation == current { isFetchingMore = false } }
            let added = (try? await enqueue(from: start, generation: current)) ?? 0
            guard generation == current else { return }
            if added > 0, player.rate == 0, clipState == .playing { player.play() }
        }
    }
}

/// Shows a recorded clip over the live picture.
struct ClipSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {}
}

// MARK: - Panel

struct HistoryPanel: View {
    @ObservedObject var history: HistoryModel
    let reload: () -> Void

    static let height: CGFloat = 86

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                stepButton("chevron.left", help: "Previous event") { history.step(-1) }
                stepButton("chevron.right", help: "Next event") { history.step(1) }
                Text(caption)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                if history.isLoading { ProgressView().controlSize(.mini).colorScheme(.dark) }
                Spacer(minLength: 4)
                Picker("Range", selection: $history.hours) {
                    Text("3h").tag(3)
                    Text("12h").tag(12)
                    Text("24h").tag(24)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
                .fixedSize()
                .colorScheme(.dark)
                .onChange(of: history.hours) { reload() }
                Button(action: history.goLive) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(history.isShowingRecording ? Color.white.opacity(0.5) : Color.red)
                            .frame(width: 6, height: 6)
                        Text("Live").font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.white.opacity(history.isShowingRecording ? 0.18 : 0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Return to the live view")
            }
            Timeline(history: history)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
        .background(Color(red: 0.07, green: 0.07, blue: 0.11))
    }

    private var caption: String {
        if history.loadFailed { return "Could not load history" }
        guard let playhead = history.playhead else {
            return history.events.isEmpty && !history.isLoading ? "Live · no events in this period" : "Live"
        }
        var parts = [playhead.formatted(date: Calendar.current.isDateInToday(playhead) ? .omitted : .abbreviated,
                                        time: .standard)]
        if let event = history.selected { parts.append(event.title) }
        switch history.clipState {
        case .noRecording: parts.append("no recording")
        case .failed: parts.append("could not play")
        default: break
        }
        return parts.joined(separator: " · ")
    }

    private func stepButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .frame(width: 20, height: 20)
                .background(.white.opacity(0.1), in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// The scrubbable track: sleep shading, hour ticks, an event marker per event, and the playhead.
private struct Timeline: View {
    @ObservedObject var history: HistoryModel

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                Canvas { canvas, size in draw(in: &canvas, size: size) }
                ScrubCatcher { fraction, ended in
                    let length = history.window.upperBound.timeIntervalSince(history.window.lowerBound)
                    history.scrub(to: history.window.lowerBound.addingTimeInterval(Double(fraction) * length))
                    if ended { history.commitScrub() }
                }
            }
            .frame(width: size.width, height: size.height)
        }
    }

    private func x(_ date: Date, width: CGFloat) -> CGFloat {
        let length = history.window.upperBound.timeIntervalSince(history.window.lowerBound)
        guard length > 0 else { return 0 }
        return CGFloat(date.timeIntervalSince(history.window.lowerBound) / length) * width
    }

    private func draw(in canvas: inout GraphicsContext, size: CGSize) {
        let trackHeight = size.height - 14
        let track = CGRect(x: 0, y: 0, width: size.width, height: trackHeight)
        canvas.fill(Path(roundedRect: track, cornerRadius: 5), with: .color(.white.opacity(0.08)))

        for span in history.sleepSpans {
            let start = max(0, x(span.lowerBound, width: size.width))
            let end = min(size.width, x(span.upperBound, width: size.width))
            guard end > start else { continue }
            let rect = CGRect(x: start, y: 0, width: end - start, height: trackHeight)
            canvas.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(EventStyle.sleep.opacity(0.35)))
        }

        // Hour ticks, thinned out so labels never collide.
        let calendar = Calendar.current
        let stride = history.hours <= 3 ? 1 : history.hours <= 12 ? 2 : 4
        var tick = calendar.nextDate(after: history.window.lowerBound, matching: DateComponents(minute: 0),
                                     matchingPolicy: .nextTime) ?? history.window.upperBound
        while tick < history.window.upperBound {
            let position = x(tick, width: size.width)
            let labelled = calendar.component(.hour, from: tick) % stride == 0
            var line = Path()
            line.move(to: CGPoint(x: position, y: trackHeight - (labelled ? 6 : 3)))
            line.addLine(to: CGPoint(x: position, y: trackHeight))
            canvas.stroke(line, with: .color(.white.opacity(0.3)), lineWidth: 1)
            if labelled, position > 14, position < size.width - 14 {
                let label = Text(tick.formatted(.dateTime.hour())).font(.system(size: 9)).foregroundColor(.white.opacity(0.5))
                canvas.draw(label, at: CGPoint(x: position, y: trackHeight + 7))
            }
            tick = tick.addingTimeInterval(3600)
        }

        for event in history.events {
            let style = EventStyle.forKey(event.key)
            let position = x(event.date, width: size.width)
            let isSelected = event.id == history.selected?.id
            let height = trackHeight * style.height
            let rect = CGRect(x: position - (isSelected ? 2 : 1), y: (trackHeight - height) / 2,
                              width: isSelected ? 4 : 2, height: height)
            canvas.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(style.color.opacity(isSelected ? 1 : 0.85)))
        }

        let headX = min(max(history.playhead.map { x($0, width: size.width) } ?? size.width, 1), size.width - 1)
        var head = Path()
        head.move(to: CGPoint(x: headX, y: -2))
        head.addLine(to: CGPoint(x: headX, y: trackHeight + 2))
        canvas.stroke(head, with: .color(history.playhead == nil ? .red : .white), lineWidth: 2)
        canvas.fill(Path(ellipseIn: CGRect(x: headX - 4, y: -4, width: 8, height: 8)),
                    with: .color(history.playhead == nil ? .red : .white))
    }
}

private struct EventStyle {
    let color: Color
    /// Marker height as a share of the track.
    let height: CGFloat

    static let sleep = Color(red: 0.49, green: 0.56, blue: 1.0)

    static func forKey(_ key: String) -> EventStyle {
        switch key {
        case "FELL_ASLEEP", "PUT_TO_SLEEP": return EventStyle(color: sleep, height: 1)
        case "WOKE_UP": return EventStyle(color: Color(red: 1, green: 0.8, blue: 0.35), height: 1)
        case "VISIT", "PUT_IN_BED", "REMOVED", "REMOVED_ASLEEP", "LEAVING":
            return EventStyle(color: Color(red: 0.35, green: 0.9, blue: 0.6), height: 0.75)
        case "SOUND": return EventStyle(color: Color(red: 1, green: 0.55, blue: 0.4), height: 0.45)
        default: return EventStyle(color: .white.opacity(0.7), height: 0.3)
        }
    }
}

/// Captures click-and-drag on the timeline. A plain AppKit view so the drag scrubs
/// instead of moving the window, which is draggable by its background.
private struct ScrubCatcher: NSViewRepresentable {
    let onScrub: (_ fraction: CGFloat, _ ended: Bool) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onScrub = onScrub
        return view
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.onScrub = onScrub
    }

    final class CatcherView: NSView {
        var onScrub: ((CGFloat, Bool) -> Void)?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { report(event, ended: false) }
        override func mouseDragged(with event: NSEvent) { report(event, ended: false) }
        override func mouseUp(with event: NSEvent) { report(event, ended: true) }

        private func report(_ event: NSEvent, ended: Bool) {
            guard bounds.width > 0 else { return }
            let point = convert(event.locationInWindow, from: nil)
            onScrub?(min(max(point.x / bounds.width, 0), 1), ended)
        }
    }
}
