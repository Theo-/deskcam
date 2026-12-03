import AVFoundation
import HaishinKit
import RTMPHaishinKit
import SwiftUI

/// Tracks decoded frames so we can tell when the stream is live, its size, and when it stalls.
private final class FrameMonitor: StreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var lastFrame: Date?
    private var size: CGSize = .zero
    var onSizeChange: (@Sendable (CGSize) -> Void)?

    func stream(_ stream: some StreamConvertible, didOutput audio: AVAudioBuffer, when: AVAudioTime) {}

    func stream(_ stream: some StreamConvertible, didOutput video: CMSampleBuffer) {
        var newSize: CGSize?
        if let format = video.formatDescription {
            let dims = CMVideoFormatDescriptionGetDimensions(format)
            newSize = CGSize(width: CGFloat(dims.width), height: CGFloat(dims.height))
        }
        lock.lock()
        lastFrame = Date()
        let changed = newSize != nil && newSize != size
        if let newSize, changed { size = newSize }
        lock.unlock()
        if changed, let newSize { onSizeChange?(newSize) }
    }

    func reset() {
        lock.lock(); lastFrame = nil; lock.unlock()
    }

    var secondsSinceLastFrame: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return lastFrame.map { Date().timeIntervalSince($0) }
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

    @Published private(set) var status: Status = .idle
    @Published private(set) var videoSize: CGSize = CGSize(width: 16, height: 9)
    /// Playback volume from 0 (muted) to 1. Starts muted so it never surprises a call.
    @Published var volume: Double = UserDefaults.standard.object(forKey: "volume") as? Double ?? 0 {
        didSet {
            if volume > 0 { lastAudibleVolume = volume }
            UserDefaults.standard.set(volume, forKey: "volume")
            applyVolume()
        }
    }
    private var lastAudibleVolume: Double = 0.6

    var isMuted: Bool { volume <= 0 }

    /// Silences the live sound while a recording is being watched.
    var isAudioSuspended = false {
        didSet { applyVolume() }
    }

    func toggleMute() {
        volume = isMuted ? lastAudibleVolume : 0
    }

    let view: PiPHKView = {
        let view = PiPHKView(frame: .zero)
        view.videoGravity = .resizeAspect
        return view
    }()

    private let audioEngine = AVAudioEngine()
    private lazy var audioPlayer = AudioPlayer(audioEngine: audioEngine)
    private let monitor = FrameMonitor()
    private var runTask: Task<Void, Never>?
    private var activity: NSObjectProtocol?

    /// Seconds to wait for the first frame, and to tolerate a frozen picture, before reconnecting.
    private let startTimeout: TimeInterval = 20
    private let stallTimeout: TimeInterval = 10

    init() {
        monitor.onSizeChange = { [weak self] size in
            Task { @MainActor in self?.videoSize = size }
        }
        if volume > 0 { lastAudibleVolume = volume }
        applyVolume()
    }

    func start(endpoint: @escaping @MainActor (_ forceRefresh: Bool) async throws -> StreamEndpoint) {
        stop()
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
                failures += 1
                self.status = .reconnecting(reason)
                let delay = min(Double(failures) * 2, 15)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func stop() {
        runTask?.cancel()
        runTask = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        status = .idle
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
        monitor.reset()
        resetDisplay()
        await stream.addOutput(view)
        await stream.addOutput(monitor)
        await stream.attachAudioPlayer(audioPlayer)

        let reason: String
        do {
            _ = try await connection.connect(target.app)
            _ = try await stream.play(target.key)
            applyVolume()
            reason = await watch(connection: connection, onPlaying: onPlaying)
        } catch is CancellationError {
            reason = "Cancelled"
        } catch {
            reason = "Could not connect to the camera"
        }

        await stream.removeOutput(monitor)
        await stream.removeOutput(view)
        _ = try? await stream.close()
        try? await connection.close()
        resetDisplay()
        return reason
    }

    /// Polls stream health until it should be torn down.
    private func watch(connection: RTMPConnection, onPlaying: () -> Void) async -> String {
        let started = Date()
        var sawFrame = false
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { break }
            if let idle = monitor.secondsSinceLastFrame {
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

    /// Drops queued frames and the last picture so a dead stream never shows a stale image.
    private func resetDisplay() {
        (view.layer as? AVSampleBufferDisplayLayer)?.flushAndRemoveImage()
    }

    private func applyVolume() {
        audioEngine.mainMixerNode.outputVolume = isAudioSuspended ? 0 : Float(min(max(volume, 0), 1))
    }
}

struct VideoSurface: NSViewRepresentable {
    let view: PiPHKView
    func makeNSView(context: Context) -> PiPHKView { view }
    func updateNSView(_ nsView: PiPHKView, context: Context) {}
}
