import AppKitCommon
import XCTest

@testable import AppKitAuth

private let email = "a@b.com"
private let password = "hunter2"

/// Pins the semantics `InMemoryAuthRepository` advertises — it is this module's only executable
/// statement of them, so each rule gets its own test (one rule per test, so flipping a single
/// decision reddens exactly one of them).
final class InMemoryAuthRepositoryTests: XCTestCase {
    // MARK: Rule 1 — cold start

    func testInitialStateIsUnknownSoAColdStartDoesNotFlashASignInForm() {
        let repo = InMemoryAuthRepository(accounts: [.init(email: email, password: password)])
        XCTAssertEqual(repo.currentState, .unknown)
        XCTAssertFalse(repo.currentState.isSignedOut)
    }

    func testInitialUserStartsSignedInAndNeverPassesThroughSignedOut() {
        let user = AuthUser(uid: email, email: email, isEmailVerified: true, providers: [.password])
        let repo = InMemoryAuthRepository(initialUser: user)
        XCTAssertEqual(repo.currentState, .signedIn(user))
    }

    // MARK: Rule 2 — credential failures are neutral

    func testSigningInWithTheRightPasswordBecomesSignedIn() async {
        let repo = InMemoryAuthRepository(accounts: [.init(email: email, password: password)])

        let result = await repo.signIn(email: email, password: password)

        guard let user = result.value else { return XCTFail("expected success, got \(String(describing: result.error))") }
        XCTAssertEqual(user.email, email)
        XCTAssertEqual(repo.currentState, .signedIn(user))
    }

    func testAWrongPasswordReportsInvalidCredentials() async {
        let repo = InMemoryAuthRepository(accounts: [.init(email: email, password: password)])

        let error = authError(await repo.signIn(email: email, password: "not-the-password"))

        XCTAssertEqual(error?.kind, .invalidCredentials)
    }

    func testAnUnknownAccountReportsInvalidCredentialsTooSoTheTwoAreIndistinguishable() async {
        let repo = InMemoryAuthRepository(accounts: [.init(email: email, password: password)])

        let wrongPassword = authError(await repo.signIn(email: email, password: "not-the-password"))
        let unknownAccount = authError(await repo.signIn(email: "nobody@b.com", password: password))

        XCTAssertEqual(wrongPassword?.kind, unknownAccount?.kind)
        XCTAssertEqual(wrongPassword?.localizedDescription, unknownAccount?.localizedDescription)
    }

    // MARK: Rule 3 — signUp leaves the account unconfirmed

    func testSignUpLeavesTheAccountUnconfirmed() async {
        let repo = InMemoryAuthRepository()

        let signedUp = await repo.signUp(email: email, password: password)

        XCTAssertEqual(signedUp.value?.isEmailVerified, false)
    }

    func testSigningInBeforeConfirmingReportsEmailNotVerifiedNotInvalidCredentials() async {
        let repo = InMemoryAuthRepository()
        _ = await repo.signUp(email: email, password: password)
        _ = await repo.signOut()

        let error = authError(await repo.signIn(email: email, password: password))

        // The password was right — reporting a credential failure would send the user off to retype
        // a working password instead of clicking the verification link.
        XCTAssertEqual(error?.kind, .emailNotVerified)
    }

    func testConfirmingTheEmailLetsTheAccountSignIn() async {
        let repo = InMemoryAuthRepository()
        _ = await repo.signUp(email: email, password: password)
        _ = await repo.signOut()

        await repo.confirmEmail(email)

        let result = await repo.signIn(email: email, password: password)
        XCTAssertTrue(result.isSuccess)
    }

    // MARK: Rule 4 — drain stores, then flip

    func testSignOutDrainsSessionScopedStoresBeforeFlippingTheState() async {
        let recorder = StateRecorder()
        let repo = InMemoryAuthRepository(
            accounts: [.init(email: email, password: password)],
            sessionStores: [recorder]
        )
        recorder.readState = { [weak repo] in repo?.currentState ?? .unknown }
        _ = await repo.signIn(email: email, password: password)

        _ = await repo.signOut()

        // A screen reacting to the state change must already see empty stores — so the clear has to
        // happen while the state is still `.signedIn`, not after.
        guard case .signedIn = recorder.stateWhenCleared else {
            return XCTFail("stores were drained in state \(String(describing: recorder.stateWhenCleared))")
        }
        XCTAssertEqual(repo.currentState, .signedOut(reason: .userInitiated))
    }

    // MARK: Rule 5 — no session is a result, not a crash

    func testRefreshTokenWithNoSessionThrowsNotSignedIn() async {
        let repo = InMemoryAuthRepository(accounts: [.init(email: email, password: password)])

        do {
            _ = try await repo.refreshToken()
            XCTFail("expected a throw")
        } catch let error as AuthError {
            XCTAssertEqual(error.kind, .notSignedIn)
        } catch {
            XCTFail("expected AuthError, got \(error)")
        }
    }

    func testSessionOnlyOperationsReportNotSignedInInsteadOfCrashing() async {
        let repo = InMemoryAuthRepository(accounts: [.init(email: email, password: password)])

        let reload = await repo.reloadUser()
        let delete = await repo.deleteAccount()
        let verify = await repo.sendEmailVerification()

        XCTAssertEqual(authError(reload)?.kind, .notSignedIn)
        XCTAssertEqual(authError(delete)?.kind, .notSignedIn)
        XCTAssertEqual(authError(verify)?.kind, .notSignedIn)
    }

    func testChangingThePasswordAlsoChangesWhatReauthenticationComparesAgainst() async {
        let repo = InMemoryAuthRepository(accounts: [.init(email: email, password: password)])
        _ = await repo.signIn(email: email, password: password)

        _ = await repo.updatePassword("new-password")

        // The session's own account has to follow the change, or reauthentication compares against
        // the password the user just replaced.
        let fresh = await repo.reauthenticateWithPassword("new-password")
        let stale = await repo.reauthenticateWithPassword(password)
        XCTAssertTrue(fresh.isSuccess)
        XCTAssertEqual(authError(stale)?.kind, .invalidCredentials)
    }

    // MARK: Rule 6 — observable state

    func testObserveStateEmitsTheCurrentValueFirstThenEveryChange() async {
        let repo = InMemoryAuthRepository(accounts: [.init(email: email, password: password)])
        var iterator = repo.observeState().makeAsyncIterator()

        let first = await iterator.next()
        XCTAssertEqual(first, .unknown)

        _ = await repo.signIn(email: email, password: password)

        guard case let .signedIn(user)? = await iterator.next() else {
            return XCTFail("the transition was not observed")
        }
        XCTAssertEqual(user.email, email)
    }

    func testASubscriberThatArrivesLateStillGetsTheFinalState() async {
        let repo = InMemoryAuthRepository(accounts: [.init(email: email, password: password)])
        _ = await repo.signIn(email: email, password: password)

        var iterator = repo.observeState().makeAsyncIterator()

        guard case .signedIn? = await iterator.next() else {
            return XCTFail("a late subscriber missed the final state")
        }
    }

    // MARK: helpers

    private func authError<T>(_ result: AppResult<T>) -> AuthError? {
        result.error as? AuthError
    }
}

private final class StateRecorder: SessionScopedStore {
    var readState: (() -> AuthState)?
    private(set) var stateWhenCleared: AuthState?

    func clearForSignOut() async {
        stateWhenCleared = readState?()
    }
}
