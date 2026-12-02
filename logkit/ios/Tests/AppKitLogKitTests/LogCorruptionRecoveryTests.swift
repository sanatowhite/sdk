import CryptoKit
import XCTest
@testable import AppKitLogKit

/// Invariant: a damaged archive costs **the damaged part**, never the whole file, and never silently.
///
/// The recovery policy here is the one Android's `LogFileDecoder` implements, because a support
/// engineer reads the same words on both platforms:
///
///  - an unusable header makes the whole file unusable (no partial-header recovery);
///  - a wrong key is reported as a wrong key, not as "this archive has no records";
///  - a frame that fails authentication is skipped *and counted*;
///  - a frame header that fails its CRC triggers a byte-by-byte resync to the next valid `LKFR`;
///  - a truncated tail costs the tail;
///  - length fields are never used to allocate or seek before their CRC passed.
///
/// Every test below is one of those sentences, with an assertion that fails loudly if it stops being
/// true.
final class LogCorruptionRecoveryTests: LogKitTestCase {
    // MARK: - The happy path, field by field

    /// A correct key gives every field back exactly — `seq`, clocks, thread identity, level, tag,
    /// message — including the awkward-but-legal empty ones.
    func testEveryRecordFieldSurvivesTheRoundTrip() throws {
        let records = [
            record(0, level: .verbose, tag: "alpha", message: "first ✓", threadID: -7, threadName: "worker-1", timestampMillis: 1_700_000_000_111, elapsedNanos: 5_000),
            record(1, level: .info, tag: "", message: "", threadID: 2_147_483_647, threadName: "", timestampMillis: 1_700_000_000_222, elapsedNanos: -3),
            record(2, level: .error, tag: "unicode", message: "中文 🚀 émoji", threadID: 0, threadName: "main", timestampMillis: 0, elapsedNanos: 0),
        ]
        let data = try makeArchive([records])
        let detailed = try LogArchiveReader.readDetailed(data: data, privateKey: generated.privateKey)

        XCTAssertEqual(detailed.records.count, 3)
        for (decoded, expected) in zip(detailed.records, records) {
            XCTAssertEqual(decoded.seq, expected.seq)
            XCTAssertEqual(decoded.level, expected.level)
            XCTAssertEqual(decoded.tag, expected.tag)
            XCTAssertEqual(decoded.message, expected.message)
            XCTAssertEqual(decoded.threadID, expected.threadID)
            XCTAssertEqual(decoded.threadName, expected.threadName)
            XCTAssertEqual(decoded.timestampMillis, expected.timestampMillis)
            XCTAssertEqual(decoded.elapsedNanos, expected.elapsedNanos)
        }
        XCTAssertEqual(detailed.diagnostics.frames, 1)
        XCTAssertEqual(detailed.diagnostics.resyncs, 0)
        XCTAssertEqual(detailed.diagnostics.authenticationFailures, 0)
        XCTAssertEqual(detailed.diagnostics.truncatedTailBytes, 0)

        // The published reader must agree with the wide one.
        let publicRecords = try LogArchiveReader.read(data: data, privateKey: generated.privateKey)
        XCTAssertEqual(publicRecords.map(\.message), records.map(\.message))
    }

    // MARK: - Wrong key

    /// A wrong key throws `keyIDMismatch` — it must never look like "a valid archive with no records",
    /// which is what a support engineer would report as "the logs were empty".
    func testAWrongKeyIsReportedAsAKeyMismatchNotAsAnEmptyArchive() throws {
        let data = try makeArchive([[record(0, message: "hello")]])
        let other = P256.KeyAgreement.PrivateKey()
        XCTAssertThrowsError(try LogArchiveReader.read(data: data, privateKey: other)) { error in
            guard case .keyIDMismatch = (error as? LogFormatError) ?? .truncated else {
                return XCTFail("expected keyIDMismatch, got \(self.errorKind(error))")
            }
        }
        XCTAssertThrowsError(try LogArchiveReader.scan(data: data, privateKey: other)) { error in
            XCTAssertTrue(self.errorKind(error).hasPrefix("keyIDMismatch"), "got \(self.errorKind(error))")
        }
    }

    /// A *correct* key id with a tampered key blob is `decryptionFailed` — a different, equally explicit
    /// failure. Nothing here may degrade into an empty record list.
    func testATamperedWrappedKeyIsReportedAsDecryptionFailed() throws {
        var data = try makeArchive([[record(0, message: "hello")]])
        let header = try LogFileHeader.decode(from: data)
        // Kill the key wrap: corrupt the middle of the GCM ciphertext inside `wrappedKey`
        // (layout: ephPoint 65 ‖ kwNonce 12 ‖ ciphertext 32 ‖ tag 16).
        let wrappedKeyOffset = LogFormat.fixedHeaderLength + Data(header.processTag.utf8).count
        data.flipByte(at: wrappedKeyOffset + 90)
        rewriteHeaderChecksum(&data, headerLength: header.headerLength)

        XCTAssertThrowsError(try LogArchiveReader.read(data: data, privateKey: generated.privateKey)) { error in
            XCTAssertEqual(self.errorKind(error), "decryptionFailed", "the keyID still matches, so this is not a key mismatch")
        }
    }

    /// Corrupting the header's CRC (or its magic) makes the whole file unreadable — there is no
    /// partial-header recovery, and that is deliberate: a header read half-written is a header whose
    /// `nonceSalt` and `wrappedKey` cannot be trusted.
    func testACorruptHeaderMakesTheFileUnusableInsteadOfYieldingRecords() throws {
        let original = try makeArchive([[record(0, message: "hello")]])
        let header = try LogFileHeader.decode(from: original)

        var badMagic = original
        badMagic.flipByte(at: 1)
        XCTAssertThrowsError(try LogArchiveReader.read(data: badMagic, privateKey: generated.privateKey)) { error in
            XCTAssertEqual(self.errorKind(error), "badMagic")
        }

        // The last byte of the header tail (padding) is covered by the CRC, so this is a checksum
        // failure and nothing else. `reserved1` (bytes 60..64) is deliberately *not* covered.
        var badCrc = original
        badCrc.flipByte(at: header.headerLength - 1)
        XCTAssertThrowsError(try LogArchiveReader.read(data: badCrc, privateKey: generated.privateKey)) { error in
            XCTAssertEqual(self.errorKind(error), "truncated")
        }

        XCTAssertThrowsError(try LogArchiveReader.read(data: Data(original.prefix(40)), privateKey: generated.privateKey)) { error in
            XCTAssertEqual(self.errorKind(error), "truncated", "a header that does not even fit is truncated, not empty")
        }
    }

    // MARK: - One frame at a time

    /// A single frame that fails authentication costs that frame only: the count goes up, the frames
    /// around it still decode.
    func testOneBadFrameIsDroppedAndItsNeighboursSurvive() throws {
        var data = try makeArchive([[record(0)], [record(1)], [record(2)]])
        let layout = try archiveLayout(data)
        XCTAssertEqual(layout.frames.count, 3)
        // Flip a ciphertext byte of the *middle* frame: its header CRC stays valid, so this is a pure
        // authentication failure, not a resync.
        data.flipByte(at: layout.frames[1].lowerBound + LogFormat.frameHeaderLength + 3)

        let detailed = try LogArchiveReader.readDetailed(data: data, privateKey: generated.privateKey)
        XCTAssertEqual(detailed.records.map(\.seq), [0, 2], "only the damaged frame may be lost")
        XCTAssertEqual(detailed.diagnostics.authenticationFailures, 1)
        XCTAssertEqual(detailed.diagnostics.frames, 2)
        XCTAssertEqual(detailed.diagnostics.resyncs, 0)
        XCTAssertEqual(detailed.diagnostics.truncatedTailBytes, 0)
    }

    /// A frame header whose CRC no longer matches triggers the byte-by-byte resync: the reader must
    /// find the *next* valid `LKFR` and keep going, not declare the file corrupt.
    func testABrokenFrameHeaderResyncsToTheNextFrame() throws {
        var data = try makeArchive([[record(0)], [record(1)], [record(2)]])
        let layout = try archiveLayout(data)
        XCTAssertEqual(layout.frames.count, 3)
        // The reserved bytes sit before the CRC, so flipping one breaks the checksum but not the magic:
        // this is exactly "the frame header CRC is wrong".
        data.flipByte(at: layout.frames[1].lowerBound + 5)

        let detailed = try LogArchiveReader.readDetailed(data: data, privateKey: generated.privateKey)
        XCTAssertEqual(detailed.diagnostics.resyncs, 1, "the reader must resync instead of giving up")
        XCTAssertEqual(detailed.records.map(\.seq), [0, 2], "the frames before and after the damaged one must survive")
        XCTAssertEqual(detailed.diagnostics.frames, 2)
        XCTAssertEqual(detailed.diagnostics.truncatedTailBytes, 0)
    }

    /// Garbage between two frames — what a partially flushed write or a filesystem block of zeros looks
    /// like — must be skipped by the same resync scan.
    func testARunOfGarbageBetweenFramesIsSkipped() throws {
        let data = try makeArchive([[record(0, message: "before")], [record(1, message: "after")]])
        let layout = try archiveLayout(data)
        XCTAssertEqual(layout.frames.count, 2)

        // `0x5A` repeated: no `LKFR` magic anywhere, so the only valid frame boundary is the real one.
        let junk = Data(repeating: 0x5A, count: 37)
        let splicePoint = layout.frames[1].lowerBound
        var spliced = Data(data[data.startIndex..<data.startIndex + splicePoint])
        spliced.append(junk)
        spliced.append(contentsOf: data[(data.startIndex + splicePoint)...])

        let detailed = try LogArchiveReader.readDetailed(data: spliced, privateKey: generated.privateKey)
        XCTAssertEqual(detailed.records.map(\.message), ["before", "after"])
        XCTAssertEqual(detailed.diagnostics.resyncs, 1)
        XCTAssertEqual(detailed.diagnostics.authenticationFailures, 0)
        XCTAssertEqual(detailed.diagnostics.truncatedTailBytes, 0)
    }

    /// Junk *before the first frame* is equally survivable, and junk inside the header is not (the header
    /// is a single write, so a damaged header is a damaged file — asserted separately above).
    func testGarbageAfterTheHeaderIsSkipped() throws {
        let data = try makeArchive([[record(0, message: "payload")]])
        let layout = try archiveLayout(data)
        var spliced = Data(data[data.startIndex..<data.startIndex + layout.headerLength])
        spliced.append(Data(repeating: 0x00, count: 64)) // a zeroed block, as a torn write leaves
        spliced.append(contentsOf: data[(data.startIndex + layout.headerLength)...])

        let detailed = try LogArchiveReader.readDetailed(data: spliced, privateKey: generated.privateKey)
        XCTAssertEqual(detailed.records.map(\.message), ["payload"])
        XCTAssertEqual(detailed.diagnostics.resyncs, 1)
    }

    /// A truncated tail costs the tail only, and the byte count is reported so a support engineer can
    /// tell "we cut this file" from "this file was always short".
    func testATruncatedTailReportsItsSizeAndKeepsTheCompleteFrames() throws {
        let data = try makeArchive([[record(0)], [record(1)]])
        let layout = try archiveLayout(data)
        XCTAssertEqual(layout.frames.count, 2)

        let cut = 5
        let truncated = Data(data.prefix(data.count - cut))
        let detailed = try LogArchiveReader.readDetailed(data: truncated, privateKey: generated.privateKey)
        XCTAssertEqual(detailed.records.map(\.seq), [0])
        XCTAssertEqual(
            detailed.diagnostics.truncatedTailBytes,
            layout.frames[1].count - cut,
            "every byte that could not form a complete frame must be reported"
        )
    }

    /// A clean cut *at* a frame boundary is not damage: nothing is missing, so nothing is reported.
    func testACleanCutAtAFrameBoundaryReportsNoDamage() throws {
        let data = try makeArchive([[record(0)], [record(1)], [record(2)]])
        let layout = try archiveLayout(data)
        let prefix = Data(data.prefix(layout.frames[2].lowerBound))
        let detailed = try LogArchiveReader.readDetailed(data: prefix, privateKey: generated.privateKey)
        XCTAssertEqual(detailed.records.map(\.seq), [0, 1])
        XCTAssertEqual(detailed.diagnostics.truncatedTailBytes, 0)
        XCTAssertEqual(detailed.diagnostics.resyncs, 0)
        XCTAssertEqual(detailed.diagnostics.authenticationFailures, 0)
    }

    // MARK: - Length fields

    /// `payloadLen`/`plaintextLen` are bounds-checked *before* anything is allocated or seeked to, so
    /// an absurd header cannot make the reader reserve gigabytes. The CRC is re-sealed here on purpose:
    /// the assertion has to be about the bound, not about the checksum catching it first.
    func testAbsurdLengthFieldsAreRejectedWithoutAllocating() throws {
        let data = try makeArchive([[record(0, message: "hello")]])
        let layout = try archiveLayout(data)
        let frameOffset = try XCTUnwrap(layout.frames.first?.lowerBound)

        // Frame header layout: magic(0) flags(4) rsv(5) frameIndex(8) firstRecordSeq(16)
        // recordCount(24) plaintextLength(28) payloadLength(32) crc(36).
        let absurd: [(name: String, field: Int, value: UInt32)] = [
            ("payloadLength = UInt32.max", 32, UInt32.max),
            ("payloadLength just over the bound", 32, UInt32(LogFormat.maxPlaintextBytes + LogFormat.tagLength + 1)),
            ("plaintextLength = UInt32.max", 28, UInt32.max),
            ("plaintextLength just over the bound", 28, UInt32(LogFormat.maxPlaintextBytes + 1)),
        ]
        for case_ in absurd {
            let patched = patchFrameHeader(data, frameOffset: frameOffset, fieldOffset: case_.field, value: case_.value)
            XCTAssertThrowsError(
                try LogFrameCodec.decodeHeader(patched, offset: frameOffset),
                "\(case_.name) must be refused before it is used to allocate or seek"
            ) { error in
                XCTAssertEqual(self.errorKind(error), "truncated", "\(case_.name) → \(self.errorKind(error))")
            }

            // The whole-file read must not hang, crash or invent records either.
            let started = DispatchTime.now()
            let detailed = try LogArchiveReader.readDetailed(data: patched, privateKey: generated.privateKey)
            let seconds = Double(DispatchTime.now().uptimeNanoseconds &- started.uptimeNanoseconds) / 1_000_000_000
            XCTAssertLessThan(seconds, 5, "reading a hostile frame header must not take seconds")
            XCTAssertTrue(detailed.records.isEmpty, "\(case_.name) must not produce records")
            XCTAssertGreaterThan(detailed.diagnostics.truncatedTailBytes, 0)
        }
    }

    /// `recordCount` must never reach `reserveCapacity` as a number the payload cannot possibly
    /// hold.
    ///
    /// There are two ways to get there and they need different defences:
    ///
    ///  * **Tampering** — `recordCount` is inside the GCM AAD, so a flipped value fails
    ///    authentication. That is what this test used to assert, and it was true.
    ///  * **Forging** — the recipient *public* key ships inside the framework, so anyone can
    ///    produce a frame that authenticates with any `recordCount` they like. Authentication
    ///    cannot help here. Only the header's own internal consistency can: a record encodes to
    ///    at least `4 + fixedLength` bytes, so `recordCount <= plaintextLength / minEncodedBytes`.
    ///
    /// The header check now fires first, so the frame is rejected as malformed rather than as an
    /// authentication failure — strictly earlier and strictly safer. Android has had the same
    /// guard (`FrameCodec.decode`) since this class of bug was found there.
    func testAnAbsurdRecordCountCannotReachTheDecoder() throws {
        let data = try makeArchive([[record(0, message: "hello")]])
        let layout = try archiveLayout(data)
        let frameOffset = try XCTUnwrap(layout.frames.first?.lowerBound)
        let patched = patchFrameHeader(data, frameOffset: frameOffset, fieldOffset: 24, value: UInt32.max)

        // Deterministic rejection at parse time, with no dependence on GCM at all.
        XCTAssertThrowsError(
            try LogFrameCodec.decodeHeader(patched, offset: frameOffset),
            "an unsatisfiable recordCount must be refused before it is used to size an array"
        )

        let detailed = try LogArchiveReader.readDetailed(data: patched, privateKey: generated.privateKey)
        XCTAssertTrue(detailed.records.isEmpty, "a hostile frame must not produce records")
        XCTAssertEqual(detailed.diagnostics.authenticationFailures, 0, "rejected at parse time, before any AEAD work")
        XCTAssertGreaterThan(
            detailed.diagnostics.resyncs + detailed.diagnostics.truncatedTailBytes,
            0,
            "the malformed frame must still be reported, not silently dropped"
        )
    }

    /// A record that claims more bytes than its frame holds is rejected rather than read out of bounds.
    func testARecordThatClaimsMoreBytesThanItHasIsRejected() {
        for (name, claimed) in [("far past the end", UInt32(LogRecordCodec.fixedLength + 100)), ("absurd", UInt32.max), ("too short", 4)] {
            var writer = ByteWriter()
            writer.u32(claimed)
            writer.i64(0) // seq
            writer.i64(0) // wallMillis
            writer.i64(0) // elapsedNanos
            writer.i32(0) // threadId
            writer.u8(0) // level
            writer.u8(0) // tagLen
            writer.u16(0) // threadNameLen
            writer.u32(0) // messageLen
            var offset = 0
            XCTAssertThrowsError(try LogRecordCodec.decode(writer.data, offset: &offset), "\(name) must be refused") { error in
                XCTAssertEqual(self.errorKind(error), "corruptRecord", "\(name) → \(self.errorKind(error))")
            }
            XCTAssertEqual(offset, 0, "a rejected record must not advance the cursor")
        }
    }

    /// The record decoder accepts trailing bytes it was told not to read, but never reads past the
    /// frame — the length prefix is what makes a partially recovered frame still yield its records.
    func testTheRecordDecoderStopsAtTheFrameBoundary() throws {
        var writer = ByteWriter()
        let encoded = LogRecordCodec.encode(record(7, message: "kept"), maxMessageBytes: 8192)
        writer.bytes(encoded)
        writer.zeros(32) // slack an attacker could point the next length prefix at
        var offset = 0
        let decoded = try LogRecordCodec.decode(writer.data, offset: &offset)
        XCTAssertEqual(decoded.seq, 7)
        XCTAssertEqual(decoded.message, "kept")
        XCTAssertEqual(offset, encoded.count)
    }

    // MARK: - Header field rules

    /// Only the current version and the current algorithm ids are readable: an archive from a future
    /// build must fail loudly instead of being decoded as if it were this one.
    func testAnUnsupportedHeaderIsRejectedByName() throws {
        let data = try makeArchive([[record(0)]])
        let header = try LogFileHeader.decode(from: data)

        // version(4) kem(5) aead(6) compression(7) — all before the length field.
        for (offset, expected) in [(4, "unsupportedVersion"), (5, "unsupportedAlgorithm"), (6, "unsupportedAlgorithm"), (7, "unsupportedAlgorithm")] {
            var patched = data
            patched[patched.startIndex + offset] = 9
            rewriteHeaderChecksum(&patched, headerLength: header.headerLength)
            XCTAssertThrowsError(try LogArchiveReader.read(data: patched, privateKey: generated.privateKey)) { error in
                XCTAssertTrue(
                    self.errorKind(error).hasPrefix(expected),
                    "header byte \(offset) → \(self.errorKind(error)), expected \(expected)"
                )
            }
        }
    }

    /// The header is readable **without the private key** — that is what makes an archive triageable, and
    /// it is also why `metadata` must never carry PII.
    func testTheHeaderMetadataIsReadableWithoutThePrivateKey() throws {
        var configured = config!
        configured.metadata = ["app": "tests", "build": "7", "device": "iPhone17,1"]
        let data = try makeArchive([[record(0)]], config: configured)
        let files = LogDirectory.existingFiles(in: directory.appendingPathComponent("archive"))
        let url = try XCTUnwrap(files.first?.url)

        let header = try LogArchiveReader.header(url: url)
        XCTAssertEqual(header.metadata, ["app": "tests", "build": "7", "device": "iPhone17,1"])
        XCTAssertEqual(header.keyID, generated.keyID)
        XCTAssertEqual(header.formatVersion, LogFormat.formatVersion)
        // …and the ciphertext really is opaque: no plaintext marker leaks into the file.
        XCTAssertNil(data.range(of: Data("message-0".utf8)))
    }

    /// A damaged file must be reported through the **scan** API too (that is what the offline CLI uses),
    /// with the same counts as the in-module reader.
    func testThePublicScanReportsTheSameDiagnostics() throws {
        var data = try makeArchive([[record(0)], [record(1)]])
        let layout = try archiveLayout(data)
        data.flipByte(at: layout.frames[1].lowerBound + LogFormat.frameHeaderLength + 2)

        let scan = try LogArchiveReader.scan(data: data, privateKey: generated.privateKey)
        XCTAssertEqual(scan.records.map(\.seq), [0])
        XCTAssertEqual(scan.authenticationFailures, 1)
        XCTAssertTrue(scan.hasDiagnostics)
        XCTAssertEqual(scan.records.first?.message, "message-0")
        XCTAssertEqual(scan.records.first?.threadName, "main")
        XCTAssertEqual(scan.frames, 1)
    }
}
