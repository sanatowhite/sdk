// logkit-decrypt — the iOS counterpart of Android's `tools/logkit-decrypt`.
//
// Interface parity is deliberate (flags, output formats and exit codes are the same table in
// `logkit/README.md`'s "归档格式" section), so a support runbook works on both platforms without a
// translation step:
//
//   logkit-decrypt --private-key <pkcs8.pem> --in <file|dir> [--out <file>|-] [--json]
//                  [--verify-seq] [--strict]
//
// Exit codes: 0 ok / 1 usage / 2 key mismatch / 3 unsupported format version / 4 --verify-seq failed.
import AppKitLogKit
import CryptoKit
import Foundation

private let usage = """
logkit-decrypt --private-key <pkcs8.pem | 64-hex-scalar> --in <file|dir> [--out <file>|-] [--json] \
[--verify-seq] [--strict]

  --private-key <path>   PKCS#8 PEM private key, or a file containing the raw 32-byte P-256
                         scalar as 64 hex characters. Also read from LOGKIT_PRIVATE_KEY_FILE.
                         Deliberately no --private-key-inline: a key must not land in shell history.
  --in <path>            One .logkit file, or a directory (every .logkit file in it).
  --out <path>|-         Default: standard output.
  --json                 One JSON object per record; default is human readable.
  --verify-seq           Assert `seq` is strictly increasing with no duplicates; gaps are a WARN.
  --strict               An unusable header fails the run (default: skip that file, keep going).

Exit codes: 0 ok / 1 usage / 2 key mismatch / 3 unsupported format version / 4 --verify-seq failed
"""

private struct Options {
    var privateKeyPath: String?
    var input: URL
    var outPath: String?
    var json = false
    var verifySeq = false
    var strict = false
}

private func parse(_ arguments: [String]) throws -> Options {
    var privateKeyPath: String?
    var input: String?
    var outPath: String?
    var json = false
    var verifySeq = false
    var strict = false
    var index = 0
    while index < arguments.count {
        switch arguments[index] {
        case "--private-key":
            index += 1
            guard index < arguments.count else { throw CliError.usage("--private-key needs a value") }
            privateKeyPath = arguments[index]
        case "--in":
            index += 1
            guard index < arguments.count else { throw CliError.usage("--in needs a value") }
            input = arguments[index]
        case "--out":
            index += 1
            guard index < arguments.count else { throw CliError.usage("--out needs a value") }
            outPath = arguments[index]
        case "--json": json = true
        case "--verify-seq": verifySeq = true
        case "--strict": strict = true
        case "-h", "--help":
            print(usage)
            exit(0)
        default:
            throw CliError.usage("unknown argument \(arguments[index])")
        }
        index += 1
    }
    guard let input else { throw CliError.usage("missing --in") }
    return Options(
        privateKeyPath: privateKeyPath,
        input: URL(fileURLWithPath: input),
        outPath: outPath,
        json: json,
        verifySeq: verifySeq,
        strict: strict
    )
}

private enum CliError: Error {
    case usage(String)
    case missingKey
    case noInputFiles(URL)
    case keyMismatch([String])
    case unsupportedFormat([String])
    case unusableHeader([String])
    case verifySeqFailed(duplicate: Bool, ordered: Bool)
}

// MARK: - Private key loading

/// Minimal PKCS#8 (RFC 5958) unwrap for an EC P-256 key.
///
/// CryptoKit has no PEM importer and pulling in a full ASN.1 library for one button is not worth
/// it: the structure is fixed for a PEM written by `logkit-keygen`, so a ~40-line walker that
/// rejects anything unexpected is both smaller and stricter than a general parser.
private func loadPrivateKey(from url: URL) throws -> P256.KeyAgreement.PrivateKey {
    let text = try String(contentsOf: url, encoding: .utf8)
    let hex = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !hex.contains("-----BEGIN"), hex.count == 64, hex.allSatisfy(\.isHexDigit) {
        var bytes = [UInt8]()
        var cursor = hex.startIndex
        while cursor < hex.endIndex {
            let next = hex.index(cursor, offsetBy: 2)
            guard let byte = UInt8(hex[cursor ..< next], radix: 16) else { throw CliError.usage("bad key hex") }
            bytes.append(byte)
            cursor = next
        }
        return try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(bytes))
    }

    let body = text
        .split(whereSeparator: \.isNewline)
        .filter { !$0.hasPrefix("-----") }
        .joined()
    guard let der = Data(base64Encoded: body) else {
        throw CliError.usage("--private-key is neither PKCS#8 PEM nor a 64-character hex scalar")
    }
    let scalar = try pkcs8P256Scalar(der)
    return try P256.KeyAgreement.PrivateKey(rawRepresentation: scalar)
}

/// `PrivateKeyInfo ::= SEQUENCE { version, AlgorithmIdentifier, privateKey OCTET STRING }`, where
/// the OCTET STRING holds `ECPrivateKey ::= SEQUENCE { version, privateKey OCTET STRING, ... }`.
private func pkcs8P256Scalar(_ der: Data) throws -> Data {
    var reader = DERReader(der)
    var outer = try reader.sequence()
    _ = try outer.integer() // version 0
    _ = try outer.sequence() // AlgorithmIdentifier (id-ecPublicKey + prime256v1)
    let inner = try outer.octetString()
    var innerReader = DERReader(inner)
    var ec = try innerReader.sequence()
    _ = try ec.integer() // SEC1 version 1
    let scalar = try ec.octetString()
    guard scalar.count == 32 else { throw CliError.usage("unexpected EC private key length \(scalar.count)") }
    return scalar
}

private struct DERReader {
    private let data: Data
    private(set) var offset = 0

    init(_ data: Data) {
        self.data = data
    }

    mutating func sequence() throws -> DERReader {
        try expect(tag: 0x30)
        let length = try readLength()
        guard offset + length <= data.count else { throw CliError.usage("truncated DER") }
        // `Data(...)` rather than passing the slice: a slice keeps the original indices, and a
        // reader that starts at 0 would then subscript out of bounds.
        let inner = DERReader(Data(data[offset ..< offset + length]))
        offset += length
        return inner
    }

    mutating func integer() throws -> Int {
        try expect(tag: 0x02)
        let length = try readLength()
        guard offset + length <= data.count else { throw CliError.usage("truncated DER") }
        var value = 0
        for byte in data[offset ..< offset + length] { value = value << 8 | Int(byte) }
        offset += length
        return value
    }

    mutating func octetString() throws -> Data {
        try expect(tag: 0x04)
        let length = try readLength()
        guard offset + length <= data.count else { throw CliError.usage("truncated DER") }
        let value = Data(data[offset ..< offset + length])
        offset += length
        return value
    }

    private mutating func expect(tag: UInt8) throws {
        guard offset < data.count, data[offset] == tag else {
            throw CliError.usage(String(format: "unexpected DER tag at %d", offset))
        }
        offset += 1
    }

    private mutating func readLength() throws -> Int {
        guard offset < data.count else { throw CliError.usage("truncated DER length") }
        let first = Int(data[offset])
        offset += 1
        if first < 0x80 { return first }
        let byteCount = first & 0x7F
        guard byteCount > 0, byteCount <= 4, offset + byteCount <= data.count else {
            throw CliError.usage("unsupported DER length")
        }
        var length = 0
        for byte in data[offset ..< offset + byteCount] { length = length << 8 | Int(byte) }
        offset += byteCount
        return length
    }
}

// MARK: - Output

private struct SourcedRecord {
    let record: LogArchiveRecord
    let sourceFile: String
}

private let levelChars: [LogLevel: Character] = [.verbose: "V", .debug: "D", .info: "I", .warning: "W", .error: "E"]

private func humanReadable(_ record: LogArchiveRecord) -> String {
    let millis = record.timestampMillis
    let seconds = Double(millis) / 1_000
    let secondsWhole = Int(seconds.rounded(.down))
    let fraction = Int(((seconds - Double(secondsWhole)) * 1_000).rounded())
    let date = Date(timeIntervalSince1970: TimeInterval(secondsWhole))
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.formatOptions = [.withInternetDateTime]
    let stamp = formatter.string(from: date).replacingOccurrences(of: "Z", with: "")
    let level = levelChars[record.level] ?? "?"
    return "\(stamp).\(String(format: "%03d", fraction))Z  \(level)  seq=\(record.seq) "
        + "\(record.tag)/\(record.threadName): \(record.message)"
}

private func jsonLine(_ sourced: SourcedRecord) -> String {
    func escape(_ value: String) -> String {
        var out = ""
        for character in value.unicodeScalars {
            switch character {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.unicodeScalars.append(character)
            }
        }
        return out
    }
    let record = sourced.record
    return "{\"seq\":\(record.seq),\"wallMillis\":\(record.timestampMillis),"
        + "\"elapsedNanos\":\(record.elapsedNanos),\"threadId\":\(record.threadID),"
        + "\"level\":\(record.level.rawValue),\"tag\":\"\(escape(record.tag))\","
        + "\"threadName\":\"\(escape(record.threadName))\","
        + "\"message\":\"\(escape(record.message))\","
        + "\"sourceFile\":\"\(escape(sourced.sourceFile))\"}"
}

// MARK: - Entry point

private func run() throws -> Never {
    let options: Options
    do {
        options = try parse(Array(CommandLine.arguments.dropFirst()))
    } catch let CliError.usage(message) {
        FileHandle.standardError.write(Data("\(message)\n\(usage)".utf8))
        exit(1)
    }

    let keyPath = options.privateKeyPath ?? ProcessInfo.processInfo.environment["LOGKIT_PRIVATE_KEY_FILE"]
    guard let keyPath, FileManager.default.fileExists(atPath: keyPath) else {
        FileHandle.standardError.write(Data("missing --private-key (or LOGKIT_PRIVATE_KEY_FILE)\n\(usage)".utf8))
        exit(1)
    }
    let privateKey = try loadPrivateKey(from: URL(fileURLWithPath: keyPath))

    let files: [URL]
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: options.input.path, isDirectory: &isDirectory) else {
        throw CliError.noInputFiles(options.input)
    }
    if isDirectory.boolValue {
        let contents = try FileManager.default.contentsOfDirectory(
            at: options.input,
            includingPropertiesForKeys: nil
        )
        files = contents.filter { $0.pathExtension == "logkit" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    } else {
        files = [options.input]
    }
    guard !files.isEmpty else { throw CliError.noInputFiles(options.input) }

    var keyMismatches: [String] = []
    var unsupportedFormat: [String] = []
    var unusableHeaders: [String] = []
    var sourced: [SourcedRecord] = []
    var diagnostics: [(String, LogArchiveScan)] = []

    for file in files {
        let name = file.lastPathComponent
        do {
            let scan = try LogArchiveReader.scan(url: file, privateKey: privateKey)
            sourced.append(contentsOf: scan.records.map { SourcedRecord(record: $0, sourceFile: name) })
            if scan.hasDiagnostics { diagnostics.append((name, scan)) }
        } catch LogFormatError.keyIDMismatch, LogFormatError.invalidRecipientKey, LogFormatError.decryptionFailed {
            keyMismatches.append(name)
        } catch LogFormatError.unsupportedVersion, LogFormatError.unsupportedAlgorithm {
            unsupportedFormat.append(name)
        } catch {
            if options.strict {
                unusableHeaders.append(name)
            } else {
                FileHandle.standardError.write(Data("\(name): skipped (\(error))\n".utf8))
            }
        }
    }

    // `seq` is the only total order; never sort by timestamp (same rule as Android).
    sourced.sort { $0.record.seq < $1.record.seq }

    let output: FileHandle
    if let outPath = options.outPath, outPath != "-" {
        FileManager.default.createFile(atPath: outPath, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: outPath) else {
            throw CliError.usage("cannot open \(outPath) for writing")
        }
        output = handle
    } else {
        output = FileHandle.standardOutput
    }
    var buffer = ""
    for record in sourced {
        buffer += options.json ? jsonLine(record) + "\n" : humanReadable(record.record) + "\n"
    }
    output.write(Data(buffer.utf8))
    try? output.close()

    for (name, scan) in diagnostics {
        var line = "\(name): "
        if scan.resyncs > 0 { line += "resyncs=\(scan.resyncs) " }
        if scan.authenticationFailures > 0 { line += "authFailed=\(scan.authenticationFailures) " }
        if scan.truncatedTailBytes > 0 { line += "truncatedTailBytes=\(scan.truncatedTailBytes) " }
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    if !keyMismatches.isEmpty {
        FileHandle.standardError.write(Data("key mismatch (wrong --private-key) for: \(keyMismatches.joined(separator: ", "))\n".utf8))
        exit(2)
    }
    if !unsupportedFormat.isEmpty {
        FileHandle.standardError.write(Data("unsupported formatVersion for: \(unsupportedFormat.joined(separator: ", "))\n".utf8))
        exit(3)
    }
    if !unusableHeaders.isEmpty {
        FileHandle.standardError.write(Data("unusable header (strict mode) for: \(unusableHeaders.joined(separator: ", "))\n".utf8))
        exit(3)
    }

    if options.verifySeq {
        let seqs = sourced.map(\.record.seq)
        let hasDuplicate = Set(seqs).count != seqs.count
        let ordered = seqs == seqs.sorted()
        if hasDuplicate || !ordered {
            FileHandle.standardError.write(Data("--verify-seq FAILED: duplicate=\(hasDuplicate) orderedBySeq=\(ordered)\n".utf8))
            exit(4)
        }
        let hasGap = zip(seqs, seqs.dropFirst()).contains { $1 - $0 > 1 }
        if hasGap {
            // A gap is not necessarily a bug: the queue drops the oldest records on overflow and
            // says so in a synthetic WARN record. Same policy as the Android tool.
            FileHandle.standardError.write(Data("--verify-seq WARN: gaps found in seq sequence (check for overflow-drop records)\n".utf8))
        }
        FileHandle.standardError.write(Data("--verify-seq OK: \(seqs.count) records, seq strictly ordered, no duplicates\n".utf8))
    }

    exit(0)
}

do {
    try run()
} catch let CliError.noInputFiles(url) {
    FileHandle.standardError.write(Data("no .logkit files found at \(url.path)\n".utf8))
    exit(1)
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
