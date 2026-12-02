import AppKitCommon
import XCTest
@testable import AppKitUI

final class StatePresentationTests: XCTestCase {
    private struct TestError: Error {}

    func testInitialLoadingHasNoData() {
        XCTAssertEqual(StatePresentation.mode(for: UiState<Int>.loading()), .loading)
    }

    func testRefreshKeepsContentVisible() {
        XCTAssertEqual(
            StatePresentation.mode(for: UiState<Int>.loading(previous: 1)),
            .content(isRefreshing: true)
        )
    }

    func testErrorWithNoFallbackIsErrorState() {
        XCTAssertEqual(
            StatePresentation.mode(for: UiState<Int>.failure(TestError())),
            .error
        )
    }

    func testErrorWithStaleDataKeepsContent() {
        XCTAssertEqual(
            StatePresentation.mode(for: UiState<Int>.failure(TestError(), previous: 2)),
            .content(isRefreshing: false)
        )
    }

    func testNothingAtAllIsEmpty() {
        XCTAssertEqual(StatePresentation.mode(for: UiState<[String]>()), .empty)
    }

    func testEmptyCollectionWithDataIsContent() {
        XCTAssertEqual(StatePresentation.mode(for: UiState<[String]>.success([])), .content(isRefreshing: false))
    }
}

final class AppSpacingTests: XCTestCase {
    func testScaleIsStrictlyIncreasing() {
        let values = AppSpacing.allCases.map(\.value)
        XCTAssertEqual(values, values.sorted())
        XCTAssertEqual(Set(values).count, values.count)
    }

    func testTokensMatchTheAndroidScale() {
        XCTAssertEqual(AppSpacing.xs.value, 4)
        XCTAssertEqual(AppSpacing.s.value, 8)
        XCTAssertEqual(AppSpacing.m.value, 16)
        XCTAssertEqual(AppSpacing.l.value, 24)
        XCTAssertEqual(AppSpacing.xl.value, 32)
    }
}
