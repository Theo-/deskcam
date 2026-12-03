import Foundation
import SwiftUI

struct StreamEndpoint: Equatable {
    /// e.g. rtmps://media-secured.nanit.com/nanit
    let app: String
    /// e.g. {baby_uid}.{access_token}
    let key: String
}

@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case signedOut
        case mfa(email: String, password: String, mfaToken: String, hint: String?)
        case signedIn
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var babies: [Baby] = []
    @Published var selectedBabyUID: String? {
        didSet { UserDefaults.standard.set(selectedBabyUID, forKey: "selectedBabyUID") }
    }
    @Published var errorMessage: String?
    @Published private(set) var isBusy = false

    private var tokens: NanitTokens?
    private var tokensFetchedAt = Date.distantPast
    private var refreshTask: Task<NanitTokens, Error>?
    /// Access tokens are short lived; refresh well before they lapse.
    private let tokenMaxAge: TimeInterval = 30 * 60

    /// Development hook: play an arbitrary RTMP URL without signing in.
    let debugEndpoint: StreamEndpoint? = {
        guard let raw = ProcessInfo.processInfo.environment["NANIT_STREAM_URL"],
              let slash = raw.lastIndex(of: "/") else { return nil }
        return StreamEndpoint(app: String(raw[..<slash]), key: String(raw[raw.index(after: slash)...]))
    }()

    var selectedBaby: Baby? {
        babies.first { $0.uid == selectedBabyUID } ?? babies.first
    }

    init() {
        selectedBabyUID = UserDefaults.standard.string(forKey: "selectedBabyUID")
    }

    // MARK: - Session

    func bootstrap() async {
        if debugEndpoint != nil {
            babies = [Baby(uid: "debug", name: "Test stream", cameraUID: nil)]
            phase = .signedIn
            return
        }
        // Development hook: show the sign-in screen without touching the saved session.
        if ProcessInfo.processInfo.environment["NANIT_PREVIEW_AUTH"] != nil {
            phase = .signedOut
            return
        }
        guard let stored = Keychain.loadTokens() else {
            phase = .signedOut
            return
        }
        tokens = stored
        phase = .loading
        do {
            _ = try await freshTokens(force: true)
            try await loadBabies()
            phase = .signedIn
        } catch NanitError.sessionExpired {
            signOut(message: NanitError.sessionExpired.errorDescription)
        } catch {
            // Likely offline: keep the session and let the user retry.
            errorMessage = error.localizedDescription
            phase = .loading
        }
    }

    func signIn(email: String, password: String) async {
        await authenticate { try await NanitAPI.login(email: email, password: password) } onMFA: { token, hint in
            self.phase = .mfa(email: email, password: password, mfaToken: token, hint: hint)
        }
    }

    func submitMFA(code: String) async {
        guard case .mfa(let email, let password, let mfaToken, _) = phase else { return }
        await authenticate {
            try await NanitAPI.login(email: email, password: password, mfaToken: mfaToken, mfaCode: code)
        } onMFA: { _, _ in }
    }

    func cancelMFA() {
        errorMessage = nil
        phase = .signedOut
    }

    func signOut(message: String? = nil) {
        Keychain.clear()
        tokens = nil
        babies = []
        errorMessage = message
        phase = .signedOut
    }

    private func authenticate(_ request: () async throws -> LoginResult, onMFA: (String, String?) -> Void) async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            switch try await request() {
            case .success(let newTokens):
                store(newTokens)
                try await loadBabies()
                phase = .signedIn
            case .mfaRequired(let token, let hint):
                onMFA(token, hint)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadBabies() async throws {
        let token = try await freshTokens().accessToken
        babies = try await NanitAPI.babies(accessToken: token)
    }

    private func store(_ newTokens: NanitTokens) {
        tokens = newTokens
        tokensFetchedAt = Date()
        Keychain.save(newTokens)
    }

    /// Returns usable tokens, refreshing them if they are old or `force` is set.
    private func freshTokens(force: Bool = false) async throws -> NanitTokens {
        if let refreshTask { return try await refreshTask.value }
        guard let current = tokens else { throw NanitError.sessionExpired }
        if !force, Date().timeIntervalSince(tokensFetchedAt) < tokenMaxAge { return current }

        let task = Task { try await NanitAPI.refresh(current.refreshToken) }
        refreshTask = task
        defer { refreshTask = nil }
        let renewed = try await task.value
        store(renewed)
        return renewed
    }

    /// A usable access token for API calls outside this class. Signs out if the session is gone.
    func accessToken(forceRefresh: Bool = false) async throws -> String {
        do {
            return try await freshTokens(force: forceRefresh).accessToken
        } catch NanitError.sessionExpired {
            signOut(message: NanitError.sessionExpired.errorDescription)
            throw NanitError.sessionExpired
        }
    }

    // MARK: - Streaming

    /// Resolves where to connect for the selected camera. Called before every (re)connect.
    func streamEndpoint(forceRefresh: Bool) async throws -> StreamEndpoint {
        if let debugEndpoint { return debugEndpoint }
        guard let baby = selectedBaby else { throw NanitError.badResponse }
        let token = try await accessToken(forceRefresh: forceRefresh)
        return StreamEndpoint(app: NanitAPI.streamApp, key: "\(baby.uid).\(token)")
    }
}
