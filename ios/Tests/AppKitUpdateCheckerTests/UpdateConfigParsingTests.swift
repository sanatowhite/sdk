import Foundation
import XCTest

@testable import AppKitUpdateChecker

/// The config document is the module's only untrusted input: it comes off the network, is written by
/// whoever owns the endpoint, and lands in an app launch path that must never break. So the contract
/// under test here is not "good JSON parses" (one test for that) but "**every** bad shape ends as a
/// normal `UpdateResult`": `check()` is `async` but deliberately not `throws`, and `UpdateResult`
/// has no "exploded" case, so the only acceptable failure surface is `.error`.
final class UpdateConfigParsingTests: XCTestCase {
    // MARK: - Happy path

    func testWellFormedConfigIsParsedFieldByField() throws {
        let data = try UpdatePayload.json([
            "versionCode": 43,
            "versionName": "1.4.0",
            "app_store_id": "1234567890",
            "release_notes": "Fixes a crash on rotate.",
            "force": true,
            "minimum_os_version": "18.0",
        ])

        let info = try UpdateConfigParser.parse(data)

        XCTAssertEqual(info.versionCode, 43)
        XCTAssertEqual(info.versionName, "1.4.0")
        XCTAssertEqual(info.appStoreID, "1234567890")
        XCTAssertEqual(info.releaseNotes, "Fixes a crash on rotate.")
        XCTAssertTrue(info.force)
        XCTAssertEqual(info.minimumOSVersion, "18.0")
    }

    func testOptionalFieldsDefaultWhenTheServerOmitsThem() throws {
        // The wire contract is additive by design: a server that ships a minimal document must not be
        // a client-breaking release.
        let info = try UpdateConfigParser.parse(UpdatePayload.json())

        XCTAssertEqual(info.releaseNotes, "")
        XCTAssertFalse(info.force, "an absent `force` must never mean 'forced'")
        XCTAssertNil(info.minimumOSVersion)
    }

    func testUnknownKeysAreIgnored() throws {
        // A newer server sending fields this client does not know yet is the normal case.
        let data = try UpdatePayload.json([
            "apk_url": "https://example.com/app.apk",
            "sha256": "deadbeef",
            "staged_rollout": ["percentage": 25, "bucket": "a"],
        ])

        let info = try UpdateConfigParser.parse(data)

        XCTAssertEqual(info.versionCode, 43)
        XCTAssertEqual(info.appStoreID, "1234567890")
    }

    func testTrailingWhitespaceAndNewlineAreTolerated() async throws {
        var data = try UpdatePayload.json()
        data.append(UpdatePayload.raw("\n\n  "))

        guard case .available = await makeChecker(data: data).check() else {
            return XCTFail("a document with a trailing newline must still parse")
        }
    }

    // MARK: - Missing required fields

    func testEachMissingRequiredFieldIsAnErrorNotACrash() async throws {
        for key in ["versionCode", "versionName", "app_store_id"] {
            let data = try UpdatePayload.json(dropping: [key])
            let result = await makeChecker(data: data).check()
            guard case let .error(message) = result else {
                return XCTFail("dropping \(key) must yield .error, got \(result)")
            }
            XCTAssertFalse(message.isEmpty, "the diagnostics string must not be empty")
        }
    }

    // MARK: - Wrong types

    func testNumericStringVersionCodeIsRejectedInsteadOfCoerced() async throws {
        // `"43"` and `43` are different documents. Coercing would silently accept a payload that a
        // Kotlin server (`getLong`) rejects, and the two platforms would disagree about who is newer.
        let data = try UpdatePayload.json(["versionCode": "43"])

        let result = await makeChecker(data: data).check()

        guard case .error = result else {
            return XCTFail("a string versionCode must be rejected, got \(result)")
        }
    }

    func testFractionalVersionCodeIsRejected() async throws {
        let data = UpdatePayload.raw(
            #"{"versionCode":43.5,"versionName":"1.4.0","app_store_id":"1234567890"}"#
        )

        let result = await makeChecker(data: data).check()

        guard case .error = result else {
            return XCTFail("a fractional versionCode must be rejected, got \(result)")
        }
    }

    func testTypeErrorsInOptionalFieldsRejectTheWholeDocument() async throws {
        // Deliberate: a typo in an optional field is a broken publish, not a request to guess. The
        // alternative (silently defaulting `force` to false) would quietly turn a forced rollout into
        // a dismissible one.
        let cases: [[String: Any]] = [
            ["force": "true"],
            ["force": 1],
            ["release_notes": 42],
            ["minimum_os_version": 18],
        ]

        for override in cases {
            let data = try UpdatePayload.json(override)
            let result = await makeChecker(data: data).check()
            guard case .error = result else {
                return XCTFail("\(override) must be rejected, got \(result)")
            }
        }
    }

    // MARK: - Not JSON at all

    func testEmptyBodyIsAnError() async {
        let result = await makeChecker(data: Data()).check()

        guard case .error = result else {
            return XCTFail("an empty body must be .error, got \(result)")
        }
    }

    func testWhitespaceOnlyBodyIsAnError() async {
        let result = await makeChecker(data: UpdatePayload.raw("  \n\t ")).check()

        guard case .error = result else {
            return XCTFail("a whitespace-only body must be .error, got \(result)")
        }
    }

    func testHTMLErrorPageIsAnError() async {
        // What a captive portal / CDN 500 page actually returns.
        let html = "<!DOCTYPE html><html><body><h1>500 Internal Server Error</h1></body></html>"

        let result = await makeChecker(data: UpdatePayload.raw(html)).check()

        guard case .error = result else {
            return XCTFail("an HTML page must be .error, got \(result)")
        }
    }

    func testTruncatedJSONIsAnError() async throws {
        var data = try UpdatePayload.json()
        data = data.dropLast(20)

        let result = await makeChecker(data: data).check()

        guard case .error = result else {
            return XCTFail("a truncated document must be .error, got \(result)")
        }
    }

    // MARK: - Semantically unusable values

    func testEmptyAppStoreIDIsMalformed() async throws {
        let result = await makeChecker(data: try UpdatePayload.json(["app_store_id": ""])).check()

        guard case .error = result else {
            return XCTFail("an empty app_store_id must be .error, got \(result)")
        }
    }

    /// **Regression test for a real bug.** `URL(string: "https://apps.apple.com/app/id0")` parses
    /// happily, so a junk id used to flow all the way to a prompt whose only action opened a page that
    /// cannot install the app — and with `force: true` that prompt has no "Later" button, i.e. a dead
    /// end. An unusable id must be a malformed config, which the host renders as "couldn't check".
    func testUnusableAppStoreIDsAreMalformed() async throws {
        let unusable = [
            "0",                    // the "id0" case
            "000",
            "abc",
            "-1",
            "+1234567890",          // `Int("+1234567890")` succeeds — a digit-only check is required
            " 1234567890",
            "1234567890 ",
            "1234567890/evil",
            "1234567890?x=1",
            "١٢٣٤٥",                // non-ASCII digits
            "1e9",
            "999999999999999999999", // overflows Int
        ]

        for id in unusable {
            let result = await makeChecker(data: try UpdatePayload.json(["app_store_id": id])).check()
            guard case .error = result else {
                return XCTFail("app_store_id \(id.debugDescription) must be .error, got \(result)")
            }
        }
    }

    func testEmptyVersionNameIsMalformed() async throws {
        let result = await makeChecker(data: try UpdatePayload.json(["versionName": ""])).check()

        guard case .error = result else {
            return XCTFail("an empty version_name must be .error, got \(result)")
        }
    }

    // MARK: - releaseNotes passthrough

    func testReleaseNotesArePassedThroughVerbatim() async throws {
        // No stripping, no HTML escaping, no truncation at the wire boundary: `Text` renders plain
        // text, and "sanitizing" here would mean the SDK silently rewrites the publisher's copy.
        let notes = """
        Fixed:
        • rotation crash
        • “smart quotes” and emoji 🎉🚀
        <b>not bold</b> &amp;
        """

        let result = await makeChecker(data: try UpdatePayload.json(["release_notes": notes])).check()

        guard case let .available(info) = result else {
            return XCTFail("expected .available, got \(result)")
        }
        XCTAssertEqual(info.releaseNotes, notes)
    }

    func testHugeReleaseNotesDoNotBreakTheCheck() async throws {
        // 200 KB of notes: a real release note is a few hundred bytes, so anything this size is either
        // a mistake or a hostile payload. The parse must stay linear and must not fail the check.
        let notes = String(repeating: "changelog line with emoji 🎉 and \"quotes\"\n", count: 4_000)
        XCTAssertGreaterThan(notes.utf8.count, 100_000)

        let result = await makeChecker(data: try UpdatePayload.json(["release_notes": notes])).check()

        guard case let .available(info) = result else {
            return XCTFail("a huge release_notes blob must not fail the check, got \(result)")
        }
        XCTAssertEqual(info.releaseNotes.count, notes.count)
    }

    // MARK: - Usable payload, unusable build number

    func testZeroVersionCodeFallsBackToTheVersionName() async throws {
        // `versionCode: 0` means "no usable build number" (the same value `BundleCurrentVersionReader`
        // returns for a dotted `CFBundleVersion`), so the dotted comparison decides. Pinned, not
        // fixed: the wire contract's build number is the server's to get right.
        let newer = await makeChecker(data: try UpdatePayload.json([
            "versionCode": 0, "versionName": "2.0.0",
        ])).check()
        guard case .available = newer else {
            return XCTFail("a 0 build number with a newer name must still offer the update, got \(newer)")
        }

        let older = await makeChecker(data: try UpdatePayload.json([
            "versionCode": 0, "versionName": "1.0.0",
        ])).check()
        guard case .upToDate = older else {
            return XCTFail("a 0 build number with an older name must be up to date, got \(older)")
        }
    }

    // MARK: - The umbrella invariant

    func testCheckAlwaysReturnsAResultForAnyInputShape() async throws {
        var payloads: [Data] = [
            Data(),
            UpdatePayload.raw("null"),
            UpdatePayload.raw("[]"),
            UpdatePayload.raw("42"),
            UpdatePayload.raw("{"),
            UpdatePayload.raw(#"{"versionCode":null,"versionName":null,"app_store_id":null}"#),
            UpdatePayload.raw("\u{0}\u{1}\u{2}"),
            try UpdatePayload.json(["versionCode": -1, "app_store_id": ""]),
            try UpdatePayload.json(dropping: ["app_store_id"]),
            try JSONSerialization.data(withJSONObject: ["versionCode": 43, "versionName": "1.4", "app_store_id": ["nested": true]]),
        ]
        payloads.append(Data(repeating: 0x7B, count: 10_000)) // 10 KB of `{`

        for payload in payloads {
            // Reaching the assertion at all is the point: `check()` is not `throws` and must never
            // trap. Anything other than `.error`/`.available`/`.upToDate` is not representable, so a
            // crash or a hang is what would actually show up — which is why this loop exists.
            let result = await makeChecker(data: payload).check()
            if case .available = result {
                XCTFail("payload \(payload.prefix(40)) must not look like an update")
            }
        }
    }
}
