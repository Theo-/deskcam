import AVFoundation
import HaishinKit
import RTMPHaishinKit
import SwiftUI
import os

private let log = Logger(subsystem: "com.local.desktopcam", category: "stream")

/// Shows live video. Each frame is displayed the moment it arrives rather than being
/// scheduled by its timestamp, so the picture can never quietly queue up and fall behind.
/// It also measures how far the stream's own clock has slipped behind real time.
final class LiveVideoView: NSView, StreamOutput, @unchecked Sendable {
    private let displayLayer = AVSampleBufferDisplayLayer()
    private let lock = NSLock()
    private var lastFrame: Date?
    private var size: CGSize = .zero
    private var firstHostTime: CFTimeInterval?
    private var firstStreamTime: Double?
    private var lag: Double = 0
    var onSizeChange: (@Sendable (CGSize) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer = displayLayer
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func stream(_ stream: some StreamConvertible, didOutput audio: AVAudioBuffer, when: AVAudioTime) {}

    func stream(_ stream: some StreamConvertible, didOutput video: CMSampleBuffer) {
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(video, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        var newSize: CGSize?
        if let format = video.formatDescription {
            let dims = CMVideoFormatDescriptionGetDimensions(format)
            newSize = CGSize(width: CGFloat(dims.width), height: CGFloat(dims.height))
        }
        let hostTime = CACurrentMediaTime()
        let streamTime = video.presentationTimeStamp.seconds

        lock.lock()
        lastFrame = Date()
        if streamTime.isFinite {
            if let firstHostTime, let firstStreamTime {
                lag = (hostTime - firstHostTime) - (streamTime - firstStreamTime)
            } else {
                firstHostTime = hostTime
                firstStreamTime = streamTime
            }
        }
        let changed = newSize != nil && newSize != size
        if let newSize, changed { size = newSize }
        lock.unlock()
        if changed, let newSize { onSizeChange?(newSize) }

        DispatchQueue.main.async { [displayLayer] in
            if displayLayer.status == .failed { displayLayer.flush() }
            displayLayer.enqueue(video)
        }
    }

    /// Clears the picture and all timing, ready for a new connection.
    func reset() {
        lock.lock()
        lastFrame = nil
        firstHostTime = nil
        firstStreamTime = nil
        lag = 0
        lock.unlock()
        displayLayer.flushAndRemoveImage()
    }

    var secondsSinceLastFrame: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return lastFrame.map { Date().timeIntervalSince($0) }
    }

    /// Seconds the picture has fallen behind real time since this connection began.
    var secondsBehind: Double {
        lock.lock(); defer { lock.unlock() }
        return lag
    }
}

/// Plays the stream's sound as it arrives. The player library would otherwise time the
/// video off its own audio playback, and every audio hiccup would push the picture further
/// behind real time. Playing sound here keeps the two independent and both current.
final class LiveAudio: StreamOutput, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "com.local.desktopcam.audio")
    private var format: AVAudioFormat?
    private var attached = false
    private var enabled = false
    /// Seconds of sound scheduled but not yet played.
    private var pending: Double = 0
    /// Beyond this backlog the sound is late, so the backlog is dropped.
    private let maxPending: Double = 0.6

    func stream(_ stream: some StreamConvertible, didOutput video: CMSampleBuffer) {}

    func stream(_ stream: some StreamConvertible, didOutput audio: AVAudioBuffer, when: AVAudioTime) {
        guard let buffer = audio as? AVAudioPCMBuffer, buffer.frameLength > 0 else { return }
        queue.async { self.play(buffer) }
    }

    func setEnabled(_ on: Bool) {
        queue.async {
            guard on != self.enabled else { return }
            self.enabled = on
            if !on {
                self.node.stop()
                self.engine.stop()
                self.pending = 0
            }
        }
    }

    func setVolume(_ volume: Float) {
        queue.async { self.engine.mainMixerNode.outputVolume = volume }
    }

    private func play(_ buffer: AVAudioPCMBuffer) {
        guard enabled else { return }
        if format != buffer.format {
            engine.stop()
            if !attached {
                engine.attach(node)
                attached = true
            }
            engine.connect(node, to: engine.mainMixerNode, format: buffer.format)
            format = buffer.format
            pending = 0
        }
        if !engine.isRunning {
            do { try engine.start() } catch { return }
        }
        if pending > maxPending {
            node.stop()
            pending = 0
        }
        if !node.isPlaying { node.play() }
        let duration = Double(buffer.frameLength) / buffer.format.sampleRate
        pending += duration
        node.scheduleBuffer(buffer) { [weak self] in
            self?.queue.async {
                guard let self else { return }
                self.pending = max(0, self.pending - duration)
            }
        }
    }
}

@MainActor
final class StreamPlayer: ObservableObject {
    enum Status: Equatable {
        case idle
        case connecting
        case playing
        case reconnecting(String)
    }

    @Published private(set) var status: Status = .idle {
        didSet {
            if status != oldValue { log.notice("stream status: \(String(describing: self.status), privacy: .public)") }
        }
    }
    /// Whether the picture on screen is known to be current.
    enum Health: Equatable {
        /// Frames are arriving and the picture is within a second or two of real time.
        case live
        /// Playing, but the picture has slipped this many seconds behind (or frames have stopped).
        case lagging(Int)
        /// No picture yet: connecting or reconnecting.
        case connecting
    }

    @Published private(set) var health: Health = .connecting {
        didSet {
            if health != oldValue { log.notice("health: \(String(describing: self.health), privacy: .public)") }
        }
    }

    @Published private(set) var videoSize: CGSize = CGSize(width: 16, height: 9)
    /// Playback volume from 0 (muted) to 1. Starts muted so it never surprises a call.
    @Published var volume: Double = UserDefaults.standard.object(forKey: "volume") as? Double ?? 0 {
        didSet {
            if volume > 0 { lastAudibleVolume = volume }
            UserDefaults.standard.set(volume, forKey: "volume")
            applyVolume()
            if (volume > 0) != (oldValue > 0) {
                updateAudioRoute()
                updateSuspension()
            }
        }
    }
    private var lastAudibleVolume: Double = 0.6

    var isMuted: Bool { volume <= 0 }

    /// Silences the live sound while a recording is being watched.
    var isAudioSuspended = false {
        didSet {
            applyVolume()
            updateAudioRoute()
        }
    }

    /// Whether any of the video window is on screen. While it is hidden and the sound is off,
    /// nobody can see or hear the stream, so it is disconnected to save power.
    var isWindowVisible = true {
        didSet { if isWindowVisible != oldValue { updateSuspension() } }
    }

    func toggleMute() {
        volume = isMuted ? lastAudibleVolume : 0
    }

    let view = LiveVideoView(frame: .zero)

    private let audio = LiveAudio()
    /// How far the picture may trail real time before the stream is restarted to catch up.
    private let maxLag: TimeInterval = 4
    private var runTask: Task<Void, Never>?
    private var endpoint: (@MainActor (_ forceRefresh: Bool) async throws -> StreamEndpoint)?
    private var currentStream: RTMPStream?
    private var audioAttached = false
    private var isSuspended = false
    private var suspendTask: Task<Void, Never>?
    /// How long the window must stay hidden before the stream is dropped.
    private let suspendDelay: TimeInterval = 10
    private var activity: NSObjectProtocol?

    /// Seconds to wait for the first frame, and to tolerate a frozen picture, before reconnecting.
    private let startTimeout: TimeInterval = 20
    private let stallTimeout: TimeInterval = 10

    init() {
        view.onSizeChange = { [weak self] size in
            Task { @MainActor in self?.videoSize = size }
        }
        if volume > 0 { lastAudibleVolume = volume }
        applyVolume()
    }

    func start(endpoint: @escaping @MainActor (_ forceRefresh: Bool) async throws -> StreamEndpoint) {
        stop()
        self.endpoint = endpoint
        isSuspended = false
        run(endpoint)
    }

    func stop() {
        suspendTask?.cancel()
        suspendTask = nil
        endpoint = nil
        isSuspended = false
        halt()
    }

    /// Drops the stream when it cannot be seen or heard, and brings it back when it can.
    private func updateSuspension() {
        suspendTask?.cancel()
        suspendTask = nil
        guard let endpoint else { return }
        let needed = isWindowVisible || !isMuted
        if needed {
            if isSuspended {
                isSuspended = false
                run(endpoint)
            }
        } else if !isSuspended {
            suspendTask = Task { [weak self, suspendDelay] in
                try? await Task.sleep(for: .seconds(suspendDelay))
                guard let self, !Task.isCancelled else { return }
                self.isSuspended = true
                self.halt()
                log.notice("stream suspended while hidden and muted")
            }
        }
    }

    private func run(_ endpoint: @escaping @MainActor (_ forceRefresh: Bool) async throws -> StreamEndpoint) {
        halt()
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Live camera stream")
        runTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                self.status = failures == 0 ? .connecting : self.status
                let reason = await self.playOnce(endpoint: endpoint, forceRefresh: failures > 0) {
                    failures = 0
                }
                if Task.isCancelled { return }
                if reason == Self.catchUpReason {
                    // Not a failure: reconnect straight away to rejoin the live edge.
                    failures = 0
                    self.status = .connecting
                    continue
                }
                failures += 1
                self.status = .reconnecting(reason)
                let delay = min(Double(failures) * 2, 15)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func halt() {
        runTask?.cancel()
        runTask = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        status = .idle
        health = .connecting
    }

    /// Connects and plays until the stream ends or stalls. Returns a short reason.
    private func playOnce(
        endpoint: @MainActor (_ forceRefresh: Bool) async throws -> StreamEndpoint,
        forceRefresh: Bool,
        onPlaying: () -> Void
    ) async -> String {
        let target: StreamEndpoint
        do {
            target = try await endpoint(forceRefresh)
        } catch {
            return error.localizedDescription
        }

        let connection = RTMPConnection()
        let stream = RTMPStream(connection: connection)
        view.reset()
        await stream.addOutput(view)
        await stream.addOutput(audio)
        currentStream = stream
        audioAttached = false

        let reason: String
        do {
            _ = try await connection.connect(target.app)
            _ = try await stream.play(target.key)
            applyVolume()
            await routeAudio(on: stream)
            reason = await watch(connection: connection, onPlaying: onPlaying)
        } catch is CancellationError {
            reason = "Cancelled"
        } catch {
            reason = "Could not connect to the camera"
        }

        if currentStream === stream { currentStream = nil }
        audio.setEnabled(false)
        await stream.removeOutput(audio)
        await stream.removeOutput(view)
        _ = try? await stream.close()
        try? await connection.close()
        view.reset()
        health = .connecting
        return reason
    }

    /// Polls stream health until it should be torn down.
    private func watch(connection: RTMPConnection, onPlaying: () -> Void) async -> String {
        let started = Date()
        var sawFrame = false
        var ticks = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { break }
            ticks += 1
            let lag = view.secondsBehind
            if ticks == 10 || ticks % 60 == 0 { log.notice("picture is \(lag, format: .fixed(precision: 1))s behind real time") }
            // A live picture that has slipped behind is worse than a brief reconnect.
            if lag > maxLag, lag < 3600 {
                log.notice("restarting stream to catch up (\(lag, format: .fixed(precision: 1))s behind)")
                return Self.catchUpReason
            }
            updateHealth(lag: lag)
            if let idle = view.secondsSinceLastFrame {
                if !sawFrame {
                    sawFrame = true
                    status = .playing
                    onPlaying()
                }
                if idle > stallTimeout { return "Stream stalled" }
            } else if Date().timeIntervalSince(started) > startTimeout {
                return "Camera did not send video"
            }
            if await !connection.connected { return "Connection lost" }
        }
        return "Cancelled"
    }

    private static let catchUpReason = "Catching up to live"

    /// "Live" is only claimed while frames are arriving right now and have not slipped behind.
    private func updateHealth(lag: Double) {
        guard let idle = view.secondsSinceLastFrame else {
            health = .connecting
            return
        }
        if idle > 2 {
            health = .lagging(Int(idle.rounded()))
        } else if lag > 1.5 {
            health = .lagging(Int(lag.rounded()))
        } else {
            health = .live
        }
    }

    private var wantsAudio: Bool { !isMuted && !isAudioSuspended }

    private func updateAudioRoute() {
        guard let stream = currentStream else { return }
        Task { await routeAudio(on: stream) }
    }

    /// Sound is only received and played while it can be heard. Muted, the server is asked
    /// not to send it and the audio engine is shut down.
    private func routeAudio(on stream: RTMPStream) async {
        let wanted = wantsAudio
        guard wanted != audioAttached, currentStream === stream else { return }
        audioAttached = wanted
        audio.setEnabled(wanted)
        try? await stream.receiveAudio(wanted)
        log.notice("audio \(wanted ? "on" : "off", privacy: .public)")
    }

    private func applyVolume() {
        audio.setVolume(isAudioSuspended ? 0 : Float(min(max(volume, 0), 1)))
    }
}

struct VideoSurface: NSViewRepresentable {
    let view: LiveVideoView
    func makeNSView(context: Context) -> LiveVideoView { view }
    func updateNSView(_ nsView: LiveVideoView, context: Context) {}
}
