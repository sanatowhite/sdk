import XCTest
@testable import AppKitLogKit

/// A frame header carries `recordCount` and `plaintextLength` independently, and the CRC over
/// the header only proves the bytes were not damaged in transit — not that they were written by
/// the app. The recipient public key ships inside the framework, so anyone can produce a frame
/// whose header CRC is correct and whose payload authenticates; the only defence is the
/// header's own internal consistency.
///
/// Android has had this check since the same class of bug was found there
/// (`FrameCodec.decode`): `recordCount == Int.max` used to travel all the way to
/// `Array.reserveCapacity` and take the process down with an `OutOfMemoryError` — an error, not
/// a `LogFormatError`, so the archive reader could not report it as a bad file.
final class FrameHeaderRecordCountTests: XCTestCase {
    /// The smallest a record can encode to: the 4-byte length prefix plus the fixed part.
    private var minEncodedBytes: Int { 4 + LogRecordCodec.fixedLength }

    private func header(recordCount: Int, plaintextLength: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes += LogFormat.frameMagic
        bytes += [0, 0, 0, 0] // flags, reserved x3
        bytes += withUnsafeBytes(of: UInt64(0).bigEndian, Array.init) // frameIndex
        bytes += withUnsafeBytes(of: Int64(0).bigEndian, Array.init) // firstRecordSeq
        bytes += withUnsafeBytes(of: UInt32(recordCount).bigEndian, Array.init)
        bytes += withUnsafeBytes(of: UInt32(plaintextLength).bigEndian, Array.init)
        bytes += withUnsafeBytes(of: UInt32(plaintextLength + LogFormat.tagLength).bigEndian, Array.init)
        let crc = Crc32.checksum(Data(bytes), from: 0, to: bytes.count)
        bytes += withUnsafeBytes(of: crc.bigEndian, Array.init)
        return bytes
    }

    func testRecordCountThatCannotFitInThePlaintextIsRejected() {
        // 4 billion records in 16 bytes of plaintext: one record alone needs 35+ bytes.
        let bytes = header(recordCount: Int(UInt32.max), plaintextLength: 16)
        XCTAssertThrowsError(try LogFrameCodec.decodeHeader(Data(bytes), offset: 0)) { error in
            XCTAssertTrue(
                error is LogFormatError,
                "must be reported as a format error so LogArchiveReader can classify the file, got \(error)"
            )
        }
    }

    func testExactBoundaryIsAccepted() {
        // Positive control: `plaintextLength / minEncodedBytes` records do fit, and rejecting
        // that would make every legitimate frame unreadable.
        let count = 3
        let bytes = header(recordCount: count, plaintextLength: count * minEncodedBytes)
        XCTAssertNoThrow(try LogFrameCodec.decodeHeader(Data(bytes), offset: 0))
    }

    func testOneRecordMoreThanFitsIsRejected() {
        let count = 3
        let bytes = header(recordCount: count, plaintextLength: count * minEncodedBytes - 1)
        XCTAssertThrowsError(try LogFrameCodec.decodeHeader(Data(bytes), offset: 0))
    }
}
