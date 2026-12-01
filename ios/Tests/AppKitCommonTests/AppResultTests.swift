import XCTest
@testable import AppKitCommon

final class AppResultTests: XCTestCase {
    private struct TestError: Error {}

    func testMapTransformsSuccess() {
        let result = AppResult<Int>.success(2).map { $0 * 3 }
        XCTAssertEqual(result.value, 6)
        XCTAssertNil(result.error)
    }

    func testMapPassesFailureThroughUnchanged() {
        let original = TestError()
        let result = AppResult<Int>.failure(original).map { $0 * 3 }
        XCTAssertNil(result.value)
        // The identity of the error matters: a re-wrapped error would lose its classification.
        XCTAssertTrue(result.error is TestError)
    }

    func testOnSuccessAndOnFailureAreSideEffectOnly() {
        var seen: [String] = []
        AppResult<Int>.success(1)
            .onSuccess { _ in seen.append("success") }
            .onFailure { _ in seen.append("failure") }
        AppResult<Int>.failure(TestError())
            .onSuccess { _ in seen.append("success") }
            .onFailure { _ in seen.append("failure") }
        XCTAssertEqual(seen, ["success", "failure"])
    }

    func testGetRethrowsFailure() {
        XCTAssertThrowsError(try AppResult<Int>.failure(TestError()).get())
        XCTAssertEqual(try AppResult<Int>.success(7).get(), 7)
    }
}

final class UiStateTests: XCTestCase {
    func testLoadingKeepsPreviousData() {
        let state = UiState<Int>.loading(previous: 5)
        XCTAssertEqual(state.data, 5)
        XCTAssertTrue(state.isLoading)
        XCTAssertTrue(state.isRefreshing)
        XCTAssertFalse(state.isInitialLoading)
        XCTAssertFalse(state.isEmpty)
    }

    func testFailureKeepsPreviousData() {
        let state = UiState<Int>.failure(TestError(), previous: 3)
        XCTAssertEqual(state.data, 3)
        XCTAssertNotNil(state.error)
        XCTAssertFalse(state.isEmpty)
    }

    func testEmptyWhenNothingLoadedLoadingOrFailed() {
        XCTAssertTrue(UiState<Int>().isEmpty)
        XCTAssertFalse(UiState<Int>.success(0).isEmpty)
    }

    private struct TestError: Error {}
}

final class AppBuildInfoTests: XCTestCase {
    func testNumericVersionCodeOnlyAcceptsPureDigits() {
        XCTAssertEqual(AppBuildInfo.numericVersionCode(from: "42"), 42)
        XCTAssertEqual(AppBuildInfo.numericVersionCode(from: "1.2.3"), 0)
        XCTAssertEqual(AppBuildInfo.numericVersionCode(from: ""), 0)
        XCTAssertEqual(AppBuildInfo.numericVersionCode(from: "-1"), 0)
    }

    func testDisplayVersionHidesRedundantBuildNumber() {
        let info = AppBuildInfo(
            bundleIdentifier: "io.example",
            appName: "Example",
            versionName: "1.4.0",
            buildNumber: "42",
            versionCode: 42,
            isDebugBuild: false
        )
        XCTAssertEqual(info.displayVersion, "1.4.0 (42)")
        XCTAssertEqual(info.formattedBuildTime(), "-")
    }

    func testFormattedBuildTimeRendersInjectedMillis() throws {
        let info = AppBuildInfo(
            bundleIdentifier: "io.example",
            appName: "Example",
            versionName: "1.0",
            buildNumber: "1",
            versionCode: 1,
            buildTimeMillis: 1_700_000_000_000,
            isDebugBuild: true
        )
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let formatter = DateFormatter()
        formatter.timeZone = utc
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let expected = formatter.string(from: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(
            info.formattedBuildTime(locale: Locale(identifier: "en_US_POSIX"), timeZone: utc),
            expected
        )
    }

    func testCurrentReadsBundleValues() {
        let environment = RuntimeBuildEnvironment(isDebugBuild: true)
        let info = AppBuildInfo.current(bundle: .main, environment: environment)
        XCTAssertTrue(info.isDebugBuild)
        XCTAssertFalse(info.bundleIdentifier.isEmpty)
    }
}
