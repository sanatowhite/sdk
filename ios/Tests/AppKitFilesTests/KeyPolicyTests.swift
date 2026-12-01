import XCTest
@testable import AppKitFiles

/// `KeyPolicy` is the only thing standing between a host-supplied string and a filesystem path, so
/// every rejection rule gets its own assertion — a "clever" simplification of the check is exactly
/// the change that reopens traversal.
final class KeyPolicyTests: XCTestCase {
    func testRejectsTraversalAndEmptyKeys() {
        let rejected = [
            "",
            ".",
            "..",
            "../escape.txt",
            "/abs",
            "a/../../b",
            "a/./b",
            "a//b",
            "a/",
            "a\\b",
            "..\\..\\b",
        ]
        for key in rejected {
            XCTAssertFalse(KeyPolicy.isValid(key), "expected \"\(key)\" to be rejected")
            XCTAssertNotNil(KeyPolicy.rejectionReason(for: key))
        }
    }

    func testRejectsControlCharactersAndNul() {
        XCTAssertFalse(KeyPolicy.isValid("a\u{0}b"))
        XCTAssertFalse(KeyPolicy.isValid("a\nb"))
        XCTAssertFalse(KeyPolicy.isValid("a\tb"))
        XCTAssertFalse(KeyPolicy.isValid("a\u{7F}b"))
        XCTAssertTrue(KeyPolicy.isValid("a b"), "a plain space is not a control character")
    }

    func testAcceptsNestedAndUnicodeKeys() {
        let accepted = [
            "a",
            "a/b/c.txt",
            "settings.json",
            "a.b.c",
            "with space",
            "笔记/2026-12-01.md",
            "🎙️/转录.json",
            "..a",
            "a..",
            "a.b..c",
            "-",
        ]
        for key in accepted {
            XCTAssertTrue(KeyPolicy.isValid(key), "expected \"\(key)\" to be accepted: \(KeyPolicy.rejectionReason(for: key) ?? "")")
            XCTAssertNil(KeyPolicy.rejectionReason(for: key))
        }
    }

    func testRejectsSegmentsOverTheFilesystemLimit() {
        // 255 ASCII characters is exactly the filesystem's limit; 256 is not a key, and must be
        // refused *here* rather than surfacing as ENAMETOOLONG from three layers down.
        XCTAssertTrue(KeyPolicy.isValid(String(repeating: "a", count: 255)))
        XCTAssertFalse(KeyPolicy.isValid(String(repeating: "a", count: 256)))
        XCTAssertFalse(KeyPolicy.isValid("dir/" + String(repeating: "a", count: 256) + "/leaf"))

        // The limit is in UTF-8 bytes, which is what APFS actually enforces: 85 CJK characters are
        // 255 bytes and legal, 86 are 258 and are not, even though both are far under 255
        // *characters* — checking characters would let an unrepresentable key through.
        XCTAssertTrue(KeyPolicy.isValid(String(repeating: "字", count: 85)))
        XCTAssertFalse(KeyPolicy.isValid(String(repeating: "字", count: 86)))
    }

    func testRejectsKeysThatLookLikeTemporaryFiles() {
        XCTAssertFalse(KeyPolicy.isValid("a/b.tmp"))
        XCTAssertFalse(KeyPolicy.isValid(".tmp"))
        XCTAssertTrue(KeyPolicy.isValid("a/b.tmp.json"), "only the *suffix* is reserved")

        // The rule follows the store's configured suffix, not the default one.
        XCTAssertFalse(KeyPolicy.isValid("a/b.part", temporarySuffix: ".part"))
        XCTAssertTrue(KeyPolicy.isValid("a/b.tmp", temporarySuffix: ".part"))
    }

    func testReservesTheMigrationMarker() {
        XCTAssertFalse(KeyPolicy.isValid(".version"))
        XCTAssertTrue(KeyPolicy.isValid("dir/.version"), "only the root-level marker name is reserved")
    }
}
