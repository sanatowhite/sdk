import XCTest
@testable import AppKitPermissionKit

/// The Info.plist side of the contract: a permission prompt with no usage description makes iOS
/// terminate the app on the spot (`NSPhotoLibraryUsageDescription` missing → SIGABRT the moment
/// the prompt is attempted). Hosts need a way to assert their plist is complete *before* shipping.
final class PermissionKindTests: XCTestCase {
    func testEveryKindWithASystemPromptExposesItsUsageDescriptionKey() {
        XCTAssertEqual(PermissionKind.camera.usageDescriptionKey, "NSCameraUsageDescription")
        XCTAssertEqual(PermissionKind.microphone.usageDescriptionKey, "NSMicrophoneUsageDescription")
        XCTAssertEqual(PermissionKind.photos.usageDescriptionKey, "NSPhotoLibraryUsageDescription")
        XCTAssertEqual(PermissionKind.tracking.usageDescriptionKey, "NSUserTrackingUsageDescription")
    }

    /// Notifications are the one kind with no plist key: `UNUserNotificationCenter` reads no usage
    /// description, and adding one is harmless but meaningless. `nil` says so instead of shipping
    /// a made-up key name that a host would then "fix" by adding dead strings to its plist.
    func testNotificationsNeedsNoUsageDescriptionKey() {
        XCTAssertNil(PermissionKind.notifications.usageDescriptionKey)
    }

    func testUsageDescriptionKeysAreDistinct() {
        let keys = PermissionKind.allCases.compactMap(\.usageDescriptionKey)
        XCTAssertEqual(keys.count, 4, "four of the five kinds need a plist key")
        XCTAssertEqual(Set(keys).count, keys.count, "two kinds sharing a key means one of them is wrong")
    }

    func testTheSwitchCoversEveryKind() {
        for kind in PermissionKind.allCases {
            // Touching the property for every case is the assertion: an exhaustive switch in the
            // implementation plus `CaseIterable` here means a new kind cannot be forgotten.
            _ = kind.usageDescriptionKey
        }
        XCTAssertEqual(PermissionKind.allCases.count, 5)
    }

    func testRequiredUsageDescriptionKeysIsWhatAHostMustShip() {
        XCTAssertEqual(
            Set(PermissionKind.requiredUsageDescriptionKeys),
            [
                "NSCameraUsageDescription",
                "NSMicrophoneUsageDescription",
                "NSPhotoLibraryUsageDescription",
                "NSUserTrackingUsageDescription",
            ]
        )
        XCTAssertEqual(PermissionKind.requiredUsageDescriptionKeys.count, 4)
    }

    func testMissingUsageDescriptionKeysReportsExactlyTheAbsentOnes() {
        XCTAssertEqual(PermissionKind.missingUsageDescriptionKeys { _ in true }, [])

        let missing = PermissionKind.missingUsageDescriptionKeys { key in
            key != "NSMicrophoneUsageDescription" && key != "NSUserTrackingUsageDescription"
        }
        XCTAssertEqual(
            Set(missing),
            ["NSMicrophoneUsageDescription", "NSUserTrackingUsageDescription"]
        )
        XCTAssertEqual(missing.count, 2, "each absent key is reported once")
    }

    func testKindRawValuesAreStableStrings() {
        // Raw values are the wire format for host-side persistence/analytics; renaming a case must
        // not silently change them.
        XCTAssertEqual(PermissionKind.camera.rawValue, "camera")
        XCTAssertEqual(PermissionKind.microphone.rawValue, "microphone")
        XCTAssertEqual(PermissionKind.photos.rawValue, "photos")
        XCTAssertEqual(PermissionKind.notifications.rawValue, "notifications")
        XCTAssertEqual(PermissionKind.tracking.rawValue, "tracking")
    }
}
