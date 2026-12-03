import Foundation
import os

private let log = Logger(subsystem: "com.local.desktopcam", category: "metrics")

struct RoomReadings: Equatable {
    var temperatureC: Double?
    var humidity: Double?
    var lightLux: Int?
    var isNight: Bool?

    var isEmpty: Bool { temperatureC == nil && humidity == nil && lightLux == nil && isNight == nil }
}

struct ActivityEvent: Identifiable, Equatable {
    let id: String
    let key: String
    let title: String
    let date: Date
}

/// Camera switches that can be read and changed over the live camera connection.
struct CameraControls: Equatable {
    var nightLight: Bool?
    var standby: Bool?
    var statusLight: Bool?
}

/// One stretch of a single state in Nanit's sleep tracking.
struct SleepInterval: Equatable {
    let title: String
    let begin: Date
    let end: Date
}

struct SleepStatus: Equatable {
    enum State { case asleep, awake, outOfCrib }
    let state: State
    let since: Date
    /// The moment Nanit's tracking had reached; nil when it is unknown. The state may have changed since.
    var asOf: Date?

    /// Reads the current state off the end of Nanit's tracked intervals.
    static func derive(from intervals: [SleepInterval]) -> SleepStatus? {
        func state(_ title: String) -> State? {
            switch title {
            case "ASLEEP": return .asleep
            case "AWAKE": return .awake
            case "ABSENT": return .outOfCrib
            default: return nil  // PARENT_INTERVENTION and anything new: not a state of the baby
            }
        }
        let ordered = intervals.sorted { $0.end < $1.end }
        guard let asOf = ordered.last?.end,
              let current = ordered.last(where: { state($0.title) != nil }).flatMap({ state($0.title) }) else { return nil }
        // Walk back through the unbroken run of the same state to find when it began.
        var since = asOf
        for interval in ordered.reversed() {
            guard let s = state(interval.title) else { continue }
            if s != current { break }
            since = interval.begin
        }
        return SleepStatus(state: current, since: since, asOf: asOf)
    }

    var label: String {
        switch state {
        case .asleep: return "Asleep"
        case .awake: return "Awake"
        case .outOfCrib: return "Out of crib"
        }
    }

    var symbol: String {
        switch state {
        case .asleep: return "moon.zzz.fill"
        case .awake: return "sun.max.fill"
        case .outOfCrib: return "figure.and.child.holdinghands"
        }
    }

    /// Works out where the baby is from the newest state-changing event in the activity feed.
    static func derive(from events: [ActivityEvent]) -> SleepStatus? {
        for event in events.sorted(by: { $0.date > $1.date }) {
            switch event.key {
            case "FELL_ASLEEP", "PUT_TO_SLEEP": return SleepStatus(state: .asleep, since: event.date)
            case "WOKE_UP", "PUT_IN_BED": return SleepStatus(state: .awake, since: event.date)
            case "REMOVED", "REMOVED_ASLEEP", "LEAVING": return SleepStatus(state: .outOfCrib, since: event.date)
            default: continue
            }
        }
        return nil
    }
}

/// Keeps room readings (live from the camera) and sleep activity (from Nanit's feed) up to date.
@MainActor
final class MetricsMonitor: ObservableObject {
    @Published private(set) var room = RoomReadings()
    @Published private(set) var sleep: SleepStatus?
    @Published private(set) var recent: [ActivityEvent] = []
    @Published private(set) var controls = CameraControls()
    /// Advances twice a minute so durations shown in the menu bar keep counting.
    @Published private(set) var clock = Date()

    private var runningBabyUID: String?

    private var socket: URLSessionWebSocketTask?
    private var requestID: UInt64 = 0

    private var tasks: [Task<Void, Never>] = []
    typealias TokenProvider = @MainActor (_ forceRefresh: Bool) async throws -> String

    func start(baby: Baby, token: @escaping TokenProvider) {
        // Reopening the window must not restart monitoring that is already running.
        guard runningBabyUID != baby.uid else { return }
        stop()
        runningBabyUID = baby.uid
        startClock()
        tasks.append(Task { [weak self] in await self?.pollActivity(babyUID: baby.uid, token: token) })
        if let cameraUID = baby.cameraUID, !cameraUID.isEmpty {
            tasks.append(Task { [weak self] in await self?.followSensors(cameraUID: cameraUID, token: token) })
        }
    }

    private func startClock() {
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                self?.clock = Date()
            }
        })
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        runningBabyUID = nil
        socket = nil
        controls = CameraControls()
        room = RoomReadings()
        sleep = nil
        recent = []
    }

    /// Sample readings so the interface can be shown without an account.
    func loadSample() {
        stop()
        let now = Date()
        room = RoomReadings(temperatureC: 21.4, humidity: 46, lightLux: 2, isNight: true)
        sleep = SleepStatus(state: .asleep, since: now.addingTimeInterval(-82 * 60), asOf: now)
        controls = CameraControls(nightLight: false, standby: false, statusLight: true)
        startClock()
        recent = [(82, "FELL_ASLEEP", "Baby fell asleep"), (96, "PUT_IN_BED", "Put in bed"), (240, "REMOVED", "Parent took baby out")]
            .enumerated().map { index, row in
                ActivityEvent(id: "sample-\(index)", key: row.1, title: row.2, date: now.addingTimeInterval(-Double(row.0) * 60))
            }
    }

    // MARK: - Camera controls

    func setNightLight(_ on: Bool) {
        controls.nightLight = on
        sendCommand(CameraProtocol.setNightLight(id: nextRequestID(), on: on))
    }

    /// Standby turns the camera off: no video or sound until it is switched back on.
    func setStandby(_ on: Bool) {
        controls.standby = on
        sendCommand(CameraProtocol.setSetting(id: nextRequestID(), field: CameraProtocol.sleepModeField, on: on))
    }

    func setStatusLight(_ on: Bool) {
        controls.statusLight = on
        sendCommand(CameraProtocol.setSetting(id: nextRequestID(), field: CameraProtocol.statusLightField, on: on))
    }

    private func nextRequestID() -> UInt64 {
        requestID += 1
        return requestID
    }

    /// Sends a change, then asks the camera for its state so the switches show what really happened.
    private func sendCommand(_ command: Data) {
        guard let socket else { return }
        Task { [weak self] in
            do {
                try await socket.send(.data(command))
                try await Task.sleep(for: .seconds(1.5))
                guard let self, self.socket === socket else { return }
                try await socket.send(.data(CameraProtocol.controlQuery(id: self.nextRequestID())))
                try await socket.send(.data(CameraProtocol.settingsQuery(id: self.nextRequestID())))
            } catch {
                log.error("camera command failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Activity feed

    private func pollActivity(babyUID: String, token: TokenProvider) async {
        var failed = false
        var round = 0
        var events: [ActivityEvent] = []
        while !Task.isCancelled {
            do {
                let accessToken = try await token(failed)
                // The event list is large and slow to change, so it is fetched every fifth minute;
                // the small sleep-tracking record is fetched every minute.
                if round % 5 == 0 || events.isEmpty {
                    events = try await NanitAPI.events(babyUID: babyUID, accessToken: accessToken, limit: 30)
                }
                round += 1
                failed = false
                // The stats record is far fresher than the event feed, which can run hours behind.
                let intervals = (try? await NanitAPI.sleepIntervals(babyUID: babyUID, accessToken: accessToken)) ?? []
                sleep = SleepStatus.derive(from: intervals) ?? SleepStatus.derive(from: events)
                recent = Array(events
                    .filter { !["SOUND", "MOTION"].contains($0.key) }
                    .sorted { $0.date > $1.date }
                    .prefix(8))
            } catch {
                failed = true
                log.error("activity feed failed: \(error.localizedDescription, privacy: .public)")
            }
            try? await Task.sleep(for: .seconds(60))
        }
    }

    // MARK: - Camera sensors

    private func followSensors(cameraUID: String, token: TokenProvider) async {
        var failures = 0
        while !Task.isCancelled {
            do {
                let accessToken = try await token(failures > 0)
                try await runSensorSocket(cameraUID: cameraUID, accessToken: accessToken) { failures = 0 }
            } catch {
                log.error("sensor socket ended: \(error.localizedDescription, privacy: .public)")
            }
            if Task.isCancelled { return }
            failures += 1
            // Do not keep showing old readings once the camera has been unreachable for a while.
            if failures >= 3 {
                room = RoomReadings()
                controls = CameraControls()
            }
            try? await Task.sleep(for: .seconds(min(Double(failures) * 5, 60)))
        }
    }

    private func runSensorSocket(cameraUID: String, accessToken: String, onData: @escaping @MainActor () -> Void) async throws {
        guard let url = URL(string: "wss://api.nanit.com/focus/cameras/\(cameraUID)/user_connect") else { return }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        socket.resume()
        self.socket = socket
        defer {
            if self.socket === socket { self.socket = nil }
            socket.cancel(with: .goingAway, reason: nil)
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                guard let self else { return }
                try await socket.send(.data(CameraProtocol.controlQuery(id: await self.nextRequestID())))
                try await socket.send(.data(CameraProtocol.settingsQuery(id: await self.nextRequestID())))
                while !Task.isCancelled {
                    try await socket.send(.data(CameraProtocol.sensorDataRequest(id: await self.nextRequestID())))
                    try await Task.sleep(for: .seconds(20))
                    try await socket.send(.data(CameraProtocol.keepAlive))
                    try await Task.sleep(for: .seconds(10))
                }
            }
            group.addTask { [weak self] in
                while !Task.isCancelled {
                    guard case .data(let data) = try await socket.receive() else { continue }
                    let update = CameraProtocol.decode(data)
                    guard !update.isEmpty else { continue }
                    await self?.apply(update)
                    await onData()
                }
            }
            try await group.next()
            group.cancelAll()
        }
    }

    private func apply(_ update: CameraProtocol.Update) {
        var switches = controls
        if let value = update.nightLight { switches.nightLight = value }
        if let value = update.standby { switches.standby = value }
        if let value = update.statusLight { switches.statusLight = value }
        if switches != controls { controls = switches }

        var updated = room
        for reading in update.sensors {
            switch reading.type {
            case 2: updated.temperatureC = reading.scaledValue
            case 3: updated.humidity = reading.scaledValue
            case 4: updated.lightLux = reading.scaledValue.map { Int($0.rounded()) }
            case 5: updated.isNight = reading.scaledValue.map { $0 != 0 }
            default: break
            }
        }
        if updated != room { room = updated }
    }
}

/// The small slice of Nanit's camera protocol (protobuf over websocket) needed to read sensors.
enum CameraProtocol {
    struct SensorReading {
        let type: UInt64
        let value: Int32?
        let valueMilli: Int32?
        var scaledValue: Double? {
            if let valueMilli { return Double(valueMilli) / 1000 }
            return value.map(Double.init)
        }
    }

    /// Message{type: KEEPALIVE}
    static let keepAlive = Data([0x08, 0x00])

    /// Message{type: REQUEST, request: {id, type: GET_SENSOR_DATA, getSensorData: {all: true}}}
    static func sensorDataRequest(id: UInt64) -> Data {
        let getSensorData = field(1, varint: 1)
        let request = field(1, varint: id) + field(2, varint: 12) + field(12, bytes: getSensorData)
        return field(1, varint: 1) + field(2, bytes: request)
    }

    /// Settings.sleepMode and Settings.statusLightOn
    static let sleepModeField = 11
    static let statusLightField = 12

    /// Request{type: GET_CONTROL, getControl: {nightLight: true}}
    static func controlQuery(id: UInt64) -> Data {
        request(id: id, type: 6, payloadField: 17, payload: field(2, varint: 1))
    }

    /// Request{type: GET_SETTINGS}
    static func settingsQuery(id: UInt64) -> Data {
        field(1, varint: 1) + field(2, bytes: field(1, varint: id) + field(2, varint: 4))
    }

    /// Request{type: PUT_CONTROL, control: {nightLight: ON/OFF}}
    static func setNightLight(id: UInt64, on: Bool) -> Data {
        request(id: id, type: 7, payloadField: 15, payload: field(3, varint: on ? 1 : 0))
    }

    /// Request{type: PUT_SETTINGS, settings: {<field>: on}}
    static func setSetting(id: UInt64, field settingField: Int, on: Bool) -> Data {
        request(id: id, type: 5, payloadField: 5, payload: field(settingField, varint: on ? 1 : 0))
    }

    private static func request(id: UInt64, type: UInt64, payloadField: Int, payload: Data) -> Data {
        let body = field(1, varint: id) + field(2, varint: type) + field(payloadField, bytes: payload)
        return field(1, varint: 1) + field(2, bytes: body)
    }

    struct Update {
        var sensors: [SensorReading] = []
        var nightLight: Bool?
        var standby: Bool?
        var statusLight: Bool?
        var isEmpty: Bool { sensors.isEmpty && nightLight == nil && standby == nil && statusLight == nil }
    }

    /// Reads sensors and switch states out of a response to us or a push from the camera.
    static func decode(_ message: Data) -> Update {
        var update = Update()
        update.sensors = sensorReadings(in: message)
        for top in parse(message) {
            guard let body = top.bytes, top.number == 2 || top.number == 3 else { continue }
            // Request carries control in 15 and settings in 5; Response uses 13 and 6.
            let controlField = top.number == 2 ? 15 : 13
            let settingsField = top.number == 2 ? 5 : 6
            for inner in parse(body) {
                guard let raw = inner.bytes else { continue }
                if inner.number == controlField {
                    for f in parse(raw) where f.number == 3 { update.nightLight = f.varint.map { $0 != 0 } }
                } else if inner.number == settingsField {
                    for f in parse(raw) {
                        if f.number == sleepModeField { update.standby = f.varint.map { $0 != 0 } }
                        if f.number == statusLightField { update.statusLight = f.varint.map { $0 != 0 } }
                    }
                }
            }
        }
        return update
    }

    /// Pulls sensor data out of either a response to our request or a push from the camera.
    static func sensorReadings(in message: Data) -> [SensorReading] {
        var readings: [SensorReading] = []
        for top in parse(message) {
            guard let body = top.bytes else { continue }
            // Message.request = 2 carries sensorData in field 13; Message.response = 3 in field 9.
            let sensorField = top.number == 2 ? 13 : top.number == 3 ? 9 : -1
            for inner in parse(body) where inner.number == sensorField {
                guard let raw = inner.bytes else { continue }
                var type: UInt64?
                var value: Int32?
                var milli: Int32?
                for f in parse(raw) {
                    guard let v = f.varint else { continue }
                    switch f.number {
                    case 1: type = v
                    case 3: value = Int32(truncatingIfNeeded: v)
                    case 6: milli = Int32(truncatingIfNeeded: v)
                    default: break
                    }
                }
                if let type { readings.append(SensorReading(type: type, value: value, valueMilli: milli)) }
            }
        }
        return readings
    }

    // MARK: Minimal protobuf wire format

    struct Field {
        let number: Int
        var varint: UInt64?
        var bytes: Data?
    }

    private static func varint(_ value: UInt64) -> Data {
        var value = value
        var out = Data()
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            out.append(byte)
        } while value != 0
        return out
    }

    private static func field(_ number: Int, varint value: UInt64) -> Data {
        varint(UInt64(number << 3)) + varint(value)
    }

    private static func field(_ number: Int, bytes: Data) -> Data {
        varint(UInt64(number << 3 | 2)) + varint(UInt64(bytes.count)) + bytes
    }

    static func parse(_ data: Data) -> [Field] {
        let bytes = [UInt8](data)
        var index = 0
        var fields: [Field] = []

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < bytes.count, shift < 64 {
                let byte = bytes[index]
                index += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
            }
            return nil
        }

        while index < bytes.count {
            guard let tag = readVarint() else { return fields }
            let number = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                guard let value = readVarint() else { return fields }
                fields.append(Field(number: number, varint: value))
            case 1:
                index += 8
            case 2:
                guard let length = readVarint(), index + Int(length) <= bytes.count else { return fields }
                fields.append(Field(number: number, bytes: Data(bytes[index..<index + Int(length)])))
                index += Int(length)
            case 5:
                index += 4
            default:
                return fields
            }
        }
        return fields
    }
}
