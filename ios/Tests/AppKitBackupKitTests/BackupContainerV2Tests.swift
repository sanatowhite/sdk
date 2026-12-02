import XCTest
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import AppKitBackupKit

/// The container's key derivation used to be a **single** `HKDF<SHA256>.deriveKey` over the raw
/// passphrase. HKDF is not a password hash: it is two HMACs, so an offline dictionary attack costs
/// the same as one SHA-256 — a host-chosen, low-entropy passphrase got no stretching at all
/// (Android's `SBK1` has used PBKDF2-HMAC-SHA256 for the same job from day one).
///
/// v2 fixes that: `PBKDF2-HMAC-SHA256(passphrase, salt, iterations >= 210_000)` first, HKDF only as
/// the final expand/domain-separation step. The version byte is bumped so **v1 containers still
/// open** (they are what is already in users' cloud folders) while everything newly written is v2.
///
/// The test-local `unsealAsV1Parser` below is a deliberate re-implementation of the old reader:
/// claiming "v1 is readable" is only meaningful if a v1-only parser really rejects what we write now.
final class BackupContainerV2Tests: XCTestCase {
    private let header = ManifestHeader(
        manifestVersion: 2,
        payloadSchema: "io.example.journal",
        payloadSchemaVersion: 3,
        recordCount: 1,
        createdAtMillis: 1_700_000_000_000
    )

    private let record = BackupRecord(
        id: "r1",
        createdAtMillis: 1,
        modifiedAtMillis: 2,
        body: #"{"title":"a day"}"#,
        mediaNames: ["a.jpg"]
    )

    private let passphrase = Data("correct horse battery staple".utf8)

    // MARK: - What we write

    func testSealedContainerIsVersion2AndCarriesItsIterationCount() throws {
        let container = try BackupContainer.seal(
            header: header,
            records: [record],
            passphrase: passphrase
        )

        XCTAssertEqual(Array(container.prefix(4)), BackupContainer.magic)
        XCTAssertEqual(container[container.startIndex + 4], 2, "new containers must be v2")
        let saltField = BackupContainer.magic.count + 1
        let iterations = (0..<4).reduce(0) { acc, offset in
            acc << 8 | Int(container[container.startIndex + saltField + BackupContainer.saltLength + offset])
        }
        XCTAssertGreaterThanOrEqual(
            iterations,
            210_000,
            "the iteration count must be stored in the header and be at least the OWASP baseline"
        )
        XCTAssertEqual(iterations, BackupContainer.defaultPBKDF2Iterations)
    }

    func testV2RoundTrip() throws {
        let container = try BackupContainer.seal(
            header: header,
            records: [record],
            passphrase: passphrase
        )

        let opened = try BackupContainer.unseal(container, passphrase: passphrase)

        XCTAssertEqual(opened.header, header)
        XCTAssertEqual(opened.records, [record])
    }

    func testWrongPassphraseStillFailsOnV2() throws {
        let container = try BackupContainer.seal(
            header: header,
            records: [record],
            passphrase: passphrase
        )

        XCTAssertThrowsError(try BackupContainer.unseal(container, passphrase: Data("wrong".utf8))) { error in
            guard case BackupFormatError.wrongPassphrase = error as? BackupFormatError ?? .badMagic else {
                return XCTFail("expected wrongPassphrase, got \(error)")
            }
        }
    }

    // MARK: - What we still read

    /// A container written by the shipped v1 code (HKDF only, no stretching) must still open.
    func testV1ContainerStillOpens() throws {
        let container = try makeV1Container()

        let opened = try BackupContainer.unseal(container, passphrase: passphrase)

        XCTAssertEqual(opened.header, header)
        XCTAssertEqual(opened.records, [record])
    }

    func testV1WrongPassphraseIsStillJustAWrongPassphrase() throws {
        let container = try makeV1Container()

        XCTAssertThrowsError(try BackupContainer.unseal(container, passphrase: Data("nope".utf8))) { error in
            guard case BackupFormatError.wrongPassphrase = error as? BackupFormatError ?? .badMagic else {
                return XCTFail("expected wrongPassphrase, got \(error)")
            }
        }
    }

    /// The other half of "we really bumped the version": a v1-only parser must refuse what we write.
    func testAV1OnlyParserRejectsAV2Container() throws {
        let container = try BackupContainer.seal(
            header: header,
            records: [record],
            passphrase: passphrase
        )

        XCTAssertThrowsError(try unsealAsV1Parser(container, passphrase: passphrase)) { error in
            guard case let BackupFormatError.unsupportedVersion(version) = error as? BackupFormatError ?? .badMagic else {
                return XCTFail("expected unsupportedVersion, got \(error)")
            }
            XCTAssertEqual(version, 2)
        }
    }

    // MARK: - The KDF itself

    /// RFC 7914 §11 test vector for PBKDF2-HMAC-SHA256: this is what separates a real PBKDF2 from
    /// the "iterated SHA-256 chain" this module already has in `PasswordPassphraseDerivation`.
    func testPBKDF2MatchesTheRFC7914Vector() throws {
        let derived = try XCTUnwrap(
            BackupKeyDerivation.pbkdf2HMACSHA256(
                password: Data("password".utf8),
                salt: Data("salt".utf8),
                iterations: 4096,
                keyByteCount: 32
            )
        )
        XCTAssertEqual(
            derived.map { String(format: "%02x", $0) }.joined(),
            "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a"
        )
    }

    func testTheIterationCountChangesTheKey() throws {
        let low = try XCTUnwrap(
            BackupKeyDerivation.pbkdf2HMACSHA256(
                password: passphrase,
                salt: Data(repeating: 7, count: 16),
                iterations: 1_000,
                keyByteCount: 32
            )
        )
        let high = try XCTUnwrap(
            BackupKeyDerivation.pbkdf2HMACSHA256(
                password: passphrase,
                salt: Data(repeating: 7, count: 16),
                iterations: 2_000,
                keyByteCount: 32
            )
        )
        XCTAssertNotEqual(low, high)
    }

    // MARK: - Untrusted iteration count

    /// The iteration count is in the header, i.e. before any authentication: a container claiming
    /// 2^31 iterations must be refused *without deriving anything*, and one claiming 10 must not be
    /// accepted either (that would hand back a v1-strength key in a v2 envelope).
    ///
    /// The bad value is patched into a real container rather than produced by `seal` — the writer
    /// refuses out-of-range counts on its own (next test), and a crafted file is exactly the case.
    func testIterationsOutsideTheAcceptedRangeAreRejectedBeforeAnyDerivation() throws {
        let good = try BackupContainer.seal(header: header, records: [record], passphrase: passphrase)
        for bad in [10, 99_999, 1_000_001, 2_000_000] {
            let container = patchingIterations(in: good, to: bad)
            XCTAssertThrowsError(try BackupContainer.unseal(container, passphrase: passphrase)) { error in
                guard case let BackupFormatError.invalidKDFIterations(found) = error as? BackupFormatError ?? .badMagic else {
                    return XCTFail("expected invalidKDFIterations for \(bad), got \(error)")
                }
                XCTAssertEqual(found, bad)
            }
        }
    }

    func testSealingOutsideTheAcceptedRangeIsRefusedAtWriteTime() {
        XCTAssertThrowsError(
            try BackupContainer.seal(
                header: header,
                records: [record],
                passphrase: passphrase,
                pbkdf2Iterations: 0
            )
        ) { error in
            guard case BackupFormatError.invalidKDFIterations = error as? BackupFormatError ?? .badMagic else {
                return XCTFail("expected invalidKDFIterations, got \(error)")
            }
        }
    }

    // MARK: - Fixtures

    /// Rewrites the stored iteration count in a v2 container's header.
    private func patchingIterations(in container: Data, to value: Int) -> Data {
        var copy = container
        let start = BackupContainer.magic.count + 1 + BackupContainer.saltLength
        copy.replaceSubrange(start..<(start + 4), with: [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ])
        return copy
    }

    /// The v1 format, byte for byte as the shipped code wrote it: `magic ‖ 1 ‖ salt(16) ‖ nonce(12) ‖
    /// ciphertext ‖ tag`, key = `HKDF-SHA256(passphrase, salt, info: "AppKitBackupKit/sbki/v1")`.
    private func makeV1Container() throws -> Data {
        #if canImport(CryptoKit)
        let payload = try JSONEncoder().encode(BackupContainer.Payload(header: header, records: [record]))
        let salt = Data((0..<BackupContainer.saltLength).map { _ in UInt8.random(in: 0...255) })
        let nonce = Data((0..<BackupContainer.nonceLength).map { _ in UInt8.random(in: 0...255) })
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: passphrase),
            salt: salt,
            info: Data("AppKitBackupKit/sbki/v1".utf8),
            outputByteCount: 32
        )
        let box = try AES.GCM.seal(payload, using: key, nonce: try AES.GCM.Nonce(data: nonce))
        var output = Data(BackupContainer.magic)
        output.append(1)
        output.append(salt)
        output.append(nonce)
        output.append(box.ciphertext)
        output.append(box.tag)
        return output
        #else
        throw XCTSkip("CryptoKit is not available")
        #endif
    }

    /// A faithful copy of the **v1** reader — deliberately not calling into `BackupContainer`, so
    /// this test cannot be satisfied by the reader being tolerant of both versions.
    private func unsealAsV1Parser(
        _ data: Data,
        passphrase: Data
    ) throws -> (header: ManifestHeader, records: [BackupRecord]) {
        #if canImport(CryptoKit)
        let fixed = BackupContainer.magic.count + 1 + BackupContainer.saltLength + BackupContainer.nonceLength
        guard data.count > fixed else { throw BackupFormatError.corruptPayload }
        guard Array(data.prefix(BackupContainer.magic.count)) == BackupContainer.magic else {
            throw BackupFormatError.badMagic
        }
        var reader = BackupByteReader(data)
        _ = try reader.bytes(BackupContainer.magic.count)
        let version = Int(try reader.u8())
        guard version == 1 else { throw BackupFormatError.unsupportedVersion(version) }
        let salt = try reader.bytes(BackupContainer.saltLength)
        let nonceData = try reader.bytes(BackupContainer.nonceLength)
        let sealed = try reader.bytes(reader.remaining)
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: passphrase),
            salt: salt,
            info: Data("AppKitBackupKit/sbki/v1".utf8),
            outputByteCount: 32
        )
        guard sealed.count > 16 else { throw BackupFormatError.corruptPayload }
        let box = try AES.GCM.SealedBox(
            nonce: try AES.GCM.Nonce(data: nonceData),
            ciphertext: sealed.prefix(sealed.count - 16),
            tag: sealed.suffix(16)
        )
        let payload = try JSONDecoder().decode(BackupContainer.Payload.self, from: try AES.GCM.open(box, using: key))
        return (payload.header, payload.records)
        #else
        throw XCTSkip("CryptoKit is not available")
        #endif
    }
}
