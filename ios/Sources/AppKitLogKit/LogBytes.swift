import Foundation

/// Big-endian byte helpers for the `LKF1` on-disk format.
///
/// Hand-rolled because the format spec is normative: the Android writer produces these exact
/// bytes, and a decryptor must read exactly the same ones. `JSONEncoder`/`PropertyListEncoder`
/// would hide the layout and make a cross-toolchain reader impossible — which is precisely the
/// bug this module shipped with the first time round.
struct ByteWriter {
    private(set) var data = Data()

    var count: Int { data.count }

    mutating func u8(_ value: UInt8) { data.append(value) }

    mutating func u16(_ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func u32(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
    }

    mutating func u64(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }

    /// Signed values are written with their two's-complement bit pattern, matching Java's
    /// `ByteBuffer.putLong`.
    mutating func i64(_ value: Int64) { u64(UInt64(bitPattern: value)) }

    mutating func i32(_ value: Int32) { u32(UInt32(bitPattern: value)) }

    mutating func bytes(_ value: Data) { data.append(value) }

    mutating func zeros(_ count: Int) {
        guard count > 0 else { return }
        data.append(Data(repeating: 0, count: count))
    }

    /// Little-endian helpers — the zip container is little-endian even though everything the
    /// `LKF1` format writes is big-endian.
    mutating func le16(_ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func le32(_ value: UInt32) {
        for shift in stride(from: 0, through: 24, by: 8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
    }
}

/// Little-endian reader for the zip container.
struct LittleEndianReader {
    private let data: Data
    private(set) var offset: Int

    init(_ data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    var remaining: Int { data.count - offset }

    mutating func u16() throws -> UInt16 {
        guard remaining >= 2 else { throw LogFormatError.truncated }
        defer { offset += 2 }
        let base = data.startIndex + offset
        return UInt16(data[base]) | UInt16(data[base + 1]) << 8
    }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw LogFormatError.truncated }
        defer { offset += 4 }
        var value: UInt32 = 0
        for index in (0..<4).reversed() {
            value = value << 8 | UInt32(data[data.startIndex + offset + index])
        }
        return value
    }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw LogFormatError.truncated }
        defer { offset += count }
        let start = data.startIndex + offset
        return data[start..<(start + count)]
    }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, remaining >= count else { throw LogFormatError.truncated }
        offset += count
    }
}

struct ByteReader {
    private let data: Data
    private(set) var offset: Int

    init(_ data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    var remaining: Int { data.count - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw LogFormatError.truncated }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }

    mutating func u16() throws -> UInt16 {
        guard remaining >= 2 else { throw LogFormatError.truncated }
        defer { offset += 2 }
        let base = data.startIndex + offset
        return UInt16(data[base]) << 8 | UInt16(data[base + 1])
    }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw LogFormatError.truncated }
        defer { offset += 4 }
        var value: UInt32 = 0
        for index in 0..<4 {
            value = value << 8 | UInt32(data[data.startIndex + offset + index])
        }
        return value
    }

    mutating func u64() throws -> UInt64 {
        guard remaining >= 8 else { throw LogFormatError.truncated }
        defer { offset += 8 }
        var value: UInt64 = 0
        for index in 0..<8 {
            value = value << 8 | UInt64(data[data.startIndex + offset + index])
        }
        return value
    }

    mutating func i64() throws -> Int64 { Int64(bitPattern: try u64()) }

    mutating func i32() throws -> Int32 { Int32(bitPattern: try u32()) }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw LogFormatError.truncated }
        defer { offset += count }
        let start = data.startIndex + offset
        return data[start..<(start + count)]
    }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, remaining >= count else { throw LogFormatError.truncated }
        offset += count
    }
}

/// CRC-32/ISO-HDLC (the `java.util.zip.CRC32` polynomial), streaming so the header's
/// "everything except the CRC field itself and `reserved1`" rule is expressible as two updates
/// of one running value — the same shape the Android writer uses.
struct Crc32 {
    private static let table: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) == 1 ? (0xEDB8_8320 ^ (value >> 1)) : (value >> 1)
        }
        return value
    }

    private var running: UInt32 = 0xFFFF_FFFF

    mutating func update(_ data: Data, from start: Int, to end: Int) {
        guard end > start else { return }
        var index = data.startIndex + start
        let stop = data.startIndex + end
        var value = running
        while index < stop {
            value = Crc32.table[Int((value ^ UInt32(data[index])) & 0xFF)] ^ (value >> 8)
            index += 1
        }
        running = value
    }

    var checksum: UInt32 { running ^ 0xFFFF_FFFF }

    static func checksum(_ data: Data, from start: Int, to end: Int) -> UInt32 {
        var crc = Crc32()
        crc.update(data, from: start, to: end)
        return crc.checksum
    }
}

enum BigEndian {
    static func bytes(_ value: UInt32) -> Data {
        var writer = ByteWriter()
        writer.u32(value)
        return writer.data
    }

    static func bytes(_ value: Int64) -> Data {
        var writer = ByteWriter()
        writer.i64(value)
        return writer.data
    }
}
