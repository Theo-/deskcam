import Foundation

/// Client for the (unofficial) Nanit REST API used by the mobile apps.
struct NanitTokens: Codable, Equatable {
    var accessToken: String
    var refreshToken: String
}

struct Baby: Codable, Identifiable, Hashable {
    let uid: String
    let name: String
    var cameraUID: String?
    var id: String { uid }

    enum CodingKeys: String, CodingKey {
        case uid, name
        case cameraUID = "camera_uid"
    }
}

enum LoginResult {
    case success(NanitTokens)
    case mfaRequired(mfaToken: String, hint: String?)
}

enum NanitError: LocalizedError {
    case invalidCredentials
    case invalidMFACode
    case sessionExpired
    case http(Int)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .invalidCredentials: return "Email or password was not accepted."
        case .invalidMFACode: return "That verification code was not accepted."
        case .sessionExpired: return "Your session expired. Please sign in again."
        case .http(let code): return "Nanit responded with an unexpected status (\(code))."
        case .badResponse: return "Nanit sent a response this app could not read."
        }
    }
}

enum NanitAPI {
    private static let base = URL(string: "https://api.nanit.com")!
    static let streamApp = "rtmps://media-secured.nanit.com/nanit"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    private struct AuthPayload: Decodable {
        let access_token: String?
        let refresh_token: String?
        let mfa_token: String?
        let phone_suffix: String?
        let channel: String?
    }

    static func login(email: String, password: String, mfaToken: String? = nil, mfaCode: String? = nil) async throws -> LoginResult {
        var body: [String: String] = ["email": email, "password": password, "channel": "email"]
        if let mfaToken, let mfaCode {
            body["mfa_token"] = mfaToken
            body["mfa_code"] = mfaCode
        }
        var request = URLRequest(url: base.appendingPathComponent("login"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Required for accounts with MFA enabled.
        request.setValue("1", forHTTPHeaderField: "nanit-api-version")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, status) = try await send(request)
        let payload = try? JSONDecoder().decode(AuthPayload.self, from: data)

        if let access = payload?.access_token, let refresh = payload?.refresh_token, (200..<300).contains(status) {
            return .success(NanitTokens(accessToken: access, refreshToken: refresh))
        }
        if mfaCode == nil, let token = payload?.mfa_token {
            let hint = payload?.phone_suffix.map { "phone ending in \($0)" } ?? payload?.channel
            return .mfaRequired(mfaToken: token, hint: hint)
        }
        if status == 401 || status == 403 {
            throw mfaCode == nil ? NanitError.invalidCredentials : NanitError.invalidMFACode
        }
        throw (200..<300).contains(status) ? NanitError.badResponse : NanitError.http(status)
    }

    static func refresh(_ refreshToken: String) async throws -> NanitTokens {
        var request = URLRequest(url: base.appendingPathComponent("tokens/refresh"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["refresh_token": refreshToken])

        let (data, status) = try await send(request)
        if status == 404 || status == 401 { throw NanitError.sessionExpired }
        guard (200..<300).contains(status) else { throw NanitError.http(status) }
        guard let payload = try? JSONDecoder().decode(AuthPayload.self, from: data),
              let access = payload.access_token, let refresh = payload.refresh_token else {
            throw NanitError.badResponse
        }
        return NanitTokens(accessToken: access, refreshToken: refresh)
    }

    static func babies(accessToken: String) async throws -> [Baby] {
        struct Payload: Decodable { let babies: [Baby] }
        var request = URLRequest(url: base.appendingPathComponent("babies"))
        request.setValue(accessToken, forHTTPHeaderField: "Authorization")

        let (data, status) = try await send(request)
        if status == 401 { throw NanitError.sessionExpired }
        guard status == 200 else { throw NanitError.http(status) }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else { throw NanitError.badResponse }
        return payload.babies
    }

    /// Newest entries in the camera's activity feed (fell asleep, woke up, visits, ...).
    /// With `window` it returns events in that time range instead of just the newest.
    static func events(babyUID: String, accessToken: String, limit: Int = 100,
                       window: ClosedRange<Date>? = nil) async throws -> [ActivityEvent] {
        var components = URLComponents(url: base.appendingPathComponent("babies/\(babyUID)/events"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "limit", value: String(limit))]
        if let window {
            components.queryItems? += [
                URLQueryItem(name: "start", value: String(Int(window.lowerBound.timeIntervalSince1970))),
                URLQueryItem(name: "end", value: String(Int(window.upperBound.timeIntervalSince1970))),
            ]
        }
        var request = URLRequest(url: components.url!)
        request.setValue(accessToken, forHTTPHeaderField: "Authorization")

        let (data, status) = try await send(request)
        if status == 401 { throw NanitError.sessionExpired }
        guard status == 200 else { throw NanitError.http(status) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["events"] as? [[String: Any]] else { throw NanitError.badResponse }
        return rows.compactMap { row in
            guard let key = row["key"] as? String else { return nil }
            let seconds = (row["time"] as? NSNumber)?.doubleValue ?? (row["time"] as? String).flatMap(Double.init)
            guard let seconds else { return nil }
            let title = (row["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? key.replacingOccurrences(of: "_", with: " ").capitalized
            let id = (row["uid"] as? String) ?? (row["uid"] as? NSNumber)?.stringValue ?? "\(key)@\(seconds)"
            return ActivityEvent(id: id, key: key, title: title, date: Date(timeIntervalSince1970: seconds))
        }
    }

    /// Nanit's own tracking of the current day or night as a run of states
    /// (ASLEEP, AWAKE, ABSENT, PARENT_INTERVENTION). Runs minutes behind real time.
    static func sleepIntervals(babyUID: String, accessToken: String) async throws -> [SleepInterval] {
        let now = Int(Date().timeIntervalSince1970)
        var components = URLComponents(url: base.appendingPathComponent("babies/\(babyUID)/stats"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "start", value: String(now - 3600)),
                                 URLQueryItem(name: "end", value: String(now))]
        var request = URLRequest(url: components.url!)
        request.setValue(accessToken, forHTTPHeaderField: "Authorization")

        let (data, status) = try await send(request)
        if status == 401 { throw NanitError.sessionExpired }
        guard status == 200 else { throw NanitError.http(status) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NanitError.badResponse }
        let rows = (root["states"] ?? (root["stats"] as? [String: Any])?["states"]) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let title = row["title"] as? String,
                  let begin = (row["begin_ts"] as? NSNumber)?.doubleValue,
                  let end = (row["end_ts"] as? NSNumber)?.doubleValue,
                  (row["obsolete"] as? Bool) != true else { return nil }
            return SleepInterval(title: title, begin: Date(timeIntervalSince1970: begin), end: Date(timeIntervalSince1970: end))
        }
    }

    /// Nanit's continuous recording between two moments, as stretches of two-minute files.
    /// The links are temporary, so fetch shortly before playing.
    static func recording(babyUID: String, accessToken: String, from: Date, to: Date) async throws -> [RecordedSegment] {
        var components = URLComponents(url: base.appendingPathComponent("babies/\(babyUID)/cvr"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "from", value: String(Int(from.timeIntervalSince1970))),
                                 URLQueryItem(name: "to", value: String(Int(to.timeIntervalSince1970)))]
        var request = URLRequest(url: components.url!)
        request.setValue(accessToken, forHTTPHeaderField: "Authorization")

        let (data, status) = try await send(request)
        if status == 401 { throw NanitError.sessionExpired }
        guard status == 200 else { throw NanitError.http(status) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NanitError.badResponse }
        let rows = (root["playlist"] as? [String: Any])?["segments"] as? [[String: Any]] ?? []
        var segments: [RecordedSegment] = rows.compactMap { row in
            guard (row["filler"] as? Bool) != true,
                  let text = row["video_url"] as? String, let url = URL(string: text), url.scheme == "https",
                  let fileStart = (row["start_time"] as? NSNumber)?.doubleValue,
                  let from = (row["start_position"] as? NSNumber)?.doubleValue,
                  let to = (row["end_position"] as? NSNumber)?.doubleValue, to > from else { return nil }
            return RecordedSegment(url: url, fileStart: Date(timeIntervalSince1970: fileStart), from: from, to: to)
        }
        segments.sort { $0.start < $1.start }
        // Join back-to-back stretches of the same file so playback has fewer seams.
        var joined: [RecordedSegment] = []
        for segment in segments {
            if var last = joined.last, last.url == segment.url, abs(last.to - segment.from) < 0.5 {
                last.to = segment.to
                joined[joined.count - 1] = last
            } else {
                joined.append(segment)
            }
        }
        return joined
    }

    private static func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NanitError.badResponse }
        return (data, http.statusCode)
    }
}
