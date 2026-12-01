import AppKitAuth
import AppKitCommon
import AppKitFlags
import AppKitPermissionKit
import AppKitTelemetry
import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// Errors the demo throws when it asserts something the SDK should not do.
enum MatrixError: Error, CustomStringConvertible {
    case expectation(String)
    case io(String)

    var description: String {
        switch self {
        case let .expectation(message): return "expectation failed: \(message)"
        case let .io(message): return "io failed: \(message)"
        }
    }
}

// MARK: - Telemetry spy

/// Records every typed signal so the matrix can show what actually arrived instead of asserting on
/// an invisible backend. `isEnabled` is a real property, because `CompositeTelemetry` and
/// `eventIfEnabled` behaviour depend on it.
final class RecordingTelemetry: Telemetry, @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true
    private var lines: [String] = []

    var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return enabled
        }
        set {
            lock.lock()
            enabled = newValue
            lock.unlock()
        }
    }

    var recorded: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    private func record(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func event(_ name: String, params: [String: String]) {
        let rendered = params.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        record("event \(name) \(rendered)")
    }

    func screenView(_ screenName: String) {
        record("screenView \(screenName)")
    }

    func startup(_ report: StartupReport) {
        record("startup \(report.launchType.rawValue) ttid=\(report.timeToInitialDisplayMillis)ms")
    }

    func frame(_ report: FrameReport) {
        record("frame \(report.screenName) \(report.jankyFrames)/\(report.totalFrames) janky")
    }

    func networkRequest(_ report: NetworkRequestReport) {
        record(
            "networkRequest \(report.method) \(report.routeTemplate) status=\(report.httpStatus.map(String.init) ?? "nil") \(report.totalMillis)ms failed=\(report.failed)"
        )
    }

    func crash(_ error: any Error, fatal: Bool) {
        record("crash fatal=\(fatal) \(error)")
    }

    func anr(_ report: AnrReport) {
        record("anr \(report.source.rawValue)")
    }
}

// MARK: - Auth doubles

/// The host's side of `AuthRepository`. `AppKitAuth` ships protocols only, so "a fake repo" is
/// exactly what a real host writes — this is also the six calls a host has to get right.
final class FakeAuthRepository: AuthRepository, @unchecked Sendable {
    /// Host-side steps. `AppKitAuth.AuthState` has no "in progress" case on purpose; the demo
    /// records the in-flight step itself so the whole journey is visible.
    enum Step: Equatable, CustomStringConvertible {
        case unknown
        case signedOut(SignOutReason)
        case signingIn
        case signedIn(String)

        var description: String {
            switch self {
            case .unknown: return "unknown"
            case let .signedOut(reason): return "signedOut(\(reason.rawValue))"
            case .signingIn: return "signingIn (host UI state)"
            case let .signedIn(uid): return "signedIn(\(uid))"
            }
        }
    }

    private let lock = NSLock()
    private var state: AuthState = .unknown
    private var steps: [Step] = [.unknown]
    private var continuations: [UUID: AsyncStream<AuthState>.Continuation] = [:]

    var currentState: AuthState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    var journey: [Step] {
        lock.lock()
        defer { lock.unlock() }
        return steps
    }

    func observeState() -> AsyncStream<AuthState> {
        AsyncStream { continuation in
            lock.lock()
            continuation.yield(state)
            let id = UUID()
            continuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.lock.lock()
                self?.continuations[id] = nil
                self?.lock.unlock()
            }
        }
    }

    /// Cold start with nothing stored: the SDK requires this to be a *confirmed* sign-out, not
    /// `.unknown` forever.
    func restoreNoSession() {
        emit(.signedOut(reason: .neverSignedIn), step: .signedOut(.neverSignedIn))
    }

    func signIn(email: String, password: String) async -> AppResult<AuthUser> {
        guard !email.isEmpty, !password.isEmpty else {
            return .failure(AuthError(kind: .invalidCredentials))
        }
        emit(state, step: .signingIn)
        let user = AuthUser(
            uid: "uid-demo",
            email: email,
            displayName: "Demo Pilot",
            isEmailVerified: true,
            providers: [.password]
        )
        emit(.signedIn(user), step: .signedIn(user.uid))
        return .success(user)
    }

    func signOut() async -> AppResult<Void> {
        emit(.signedOut(reason: .userInitiated), step: .signedOut(.userInitiated))
        return .success(())
    }

    private func emit(_ newState: AuthState, step: Step) {
        lock.lock()
        state = newState
        steps.append(step)
        let streams = Array(continuations.values)
        lock.unlock()
        for stream in streams { stream.yield(newState) }
    }

    // Everything a demo does not drive answers honestly instead of pretending to work.
    private var notConfigured: AuthError { AuthError(kind: .providerNotEnabled) }

    func signUp(email: String, password: String) async -> AppResult<AuthUser> { .failure(notConfigured) }
    func sendPasswordResetEmail(_ email: String) async -> AppResult<Void> { .failure(notConfigured) }
    func sendEmailVerification() async -> AppResult<Void> { .failure(notConfigured) }
    func updatePassword(_ newPassword: String) async -> AppResult<Void> { .failure(notConfigured) }
    func signInWithApple() async -> AppResult<AuthUser> { .failure(notConfigured) }
    func signInWithGoogle() async -> AppResult<AuthUser> { .failure(notConfigured) }
    func deleteAccount() async -> AppResult<Void> { .failure(notConfigured) }
    func reauthenticateWithPassword(_ password: String) async -> AppResult<Void> { .failure(notConfigured) }
    func reloadUser() async -> AppResult<AuthUser> { .failure(notConfigured) }
    func availableProviders() async -> Set<AuthProvider> { [.password] }
}

/// Token provider whose first token is always rejected, so the bridge has something to refresh.
final class FakeAuthTokenProvider: AuthTokenProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var refreshes = 0
    private var current = "stale-token"

    var refreshCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return refreshes
    }

    var token: String {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func currentToken() async throws -> String {
        lock.withLock { current }
    }

    func refreshToken() async throws -> String {
        lock.withLock {
            refreshes += 1
            current = "fresh-token"
            return current
        }
    }
}

// MARK: - Flag doubles

/// Remote half: a fixed table, or a failure, decided at construction.
struct FakeFlagSource: FlagSource {
    let values: [String: FlagValue]

    func fetch() async -> AppResult<[String: FlagValue]> { .success(values) }
}

final class RecordingFlagCache: FlagCache, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: FlagValue]
    private(set) var writes = 0

    init(_ values: [String: FlagValue]) {
        self.values = values
    }

    func read() async -> [String: FlagValue] {
        lock.withLock { values }
    }

    func write(_ values: [String: FlagValue]) async {
        lock.withLock {
            self.values = values
            writes += 1
        }
    }
}

// MARK: - Permission double

/// Scripted `PermissionGateway`: no system dialog, no simulator, no human. Counts prompts so the
/// coordinator's single-flight claim can be checked instead of trusted.
final class DemoPermissionGateway: PermissionGateway, @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [PermissionKind: PermissionStatus]
    private var prompts = 0
    private var settings = 0

    init(_ statuses: [PermissionKind: PermissionStatus] = [:]) {
        self.statuses = statuses
    }

    var promptCount: Int { locked { prompts } }
    var settingsOpened: Int { locked { settings } }

    /// `NSLock` must not be held across an `await`, and `lock()` is unavailable from async
    /// contexts in Swift 6 — so every critical section is a synchronous closure.
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func status(_ kind: PermissionKind) async -> PermissionStatus {
        locked { statuses[kind] ?? .unsupported }
    }

    func request(_ kind: PermissionKind) async -> PermissionStatus {
        let current = locked { () -> PermissionStatus in
            prompts += 1
            // The prompt is answered "allow" so the outcome is deterministic.
            if statuses[kind] == .notDetermined { statuses[kind] = .granted }
            return statuses[kind] ?? .unsupported
        }
        // A real prompt takes a beat; this keeps concurrent callers overlapping.
        try? await Task.sleep(nanoseconds: 20_000_000)
        return current
    }

    func openSettings() async -> Bool {
        locked { settings += 1 }
        return true
    }

    func canAskAgain(_ kind: PermissionKind) async -> Bool {
        await status(kind) == .notDetermined
    }
}

// MARK: - Small helpers

enum DemoPaths {
    static var documents: URL {
        (try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
    }

    /// A fresh scratch directory per check, so runs cannot inherit each other's state.
    static func scratch(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sanato-demo-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func wipe(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

enum DemoHash {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(ofFileAt url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return sha256Hex(data)
    }
}

/// Lays a real SwiftUI screen out for real, off-screen, and reports what UIKit ended up with.
///
/// This is what makes "the screen rendered without crashing" a *checked* claim rather than a
/// comment: the view is built with demo data, attached to a window in the running scene, and laid
/// out. A body that traps, an unsatisfiable layout or a missing environment value fails here.
@MainActor
enum HostRender {
    static func render<V: View>(_ view: V, size: CGSize = CGSize(width: 390, height: 700)) async -> String {
        let controller = UIHostingController(rootView: view)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            // No scene means no UIKit layout pass; saying so is better than a fake "rendered".
            return "not rendered: the app has no active window scene"
        }
        let window = UIWindow(windowScene: scene)
        // Parked outside the visible area: it must be in a real window (List/CATiledLayer need a
        // scene) but must not disturb the screen we are screenshotting.
        window.frame = CGRect(x: -4000, y: -4000, width: size.width, height: size.height)
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let height = controller.sizeThatFits(in: size)
        // One bounded turn of the run loop so UIKit finishes the pass it just started.
        try? await Task.sleep(nanoseconds: 30_000_000)
        window.layoutIfNeeded()
        let subviews = controller.view.subviews.count
        window.isHidden = true
        window.rootViewController = nil
        return "\(Int(size.width))×\(Int(size.height)) laid out, \(subviews) root subview(s), fitted \(Int(height.height))pt"
    }
}
