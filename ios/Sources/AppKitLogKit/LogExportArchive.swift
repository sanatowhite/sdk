import Foundation

/// Writes the export archive: one **zip** holding every `.logkit` file plus a human-readable
/// `manifest.txt`.
///
/// Zip, not concatenation — same reasoning as Android's `LogExporter`. Concatenating would need
/// another length-prefixed container plus a second recovery scanner (new bug surface for no gain),
/// whereas `unzip` is on every support engineer's machine and `manifest.txt` can be read with
/// `cat`.
///
/// Entries are **STORED** (method 0) because the payload is already encrypted, hence
/// incompressible: deflating it would only burn CPU. Android's zip writer keeps method DEFLATED at
/// level 0, which stores the same bytes inside deflate's stored-block framing; every unzip
/// implementation reads both, and neither platform parses this archive programmatically, so the
/// bytes need not match — the contents do.
///
/// ⚠️ The zip container is **little-endian**; nothing else in this module is. Do not "unify" these
/// writers — see `ByteWriter.le16/le32`.
enum LogExportArchive {
    static let manifestEntryName = "manifest.txt"

    /// Builds the archive at `destination` from the files in `directory`.
    ///
    /// - Returns: `false` if the archive could not be written (the partial file is deleted rather
    ///   than left behind half-valid).
    static func export(
        directory: URL,
        destination: URL,
        manifestExtra: String = "",
        modifiedAt: Date = Date()
    ) -> Bool {
        let files = LogDirectory.existingFiles(in: directory).sorted { $0.sequence < $1.sequence }
        var manifest = "logkit export manifest\n"
        manifest += "fileCount=\(files.count)\n"

        var archive = Data()
        var centralDirectory = Data()
        var entryCount = 0

        func addEntry(name: String, contents: Data) {
            let nameBytes = Data(name.utf8)
            let crc = Crc32.checksum(contents, from: 0, to: contents.count)
            let (dosTime, dosDate) = Self.dosTimestamp(modifiedAt)
            let localOffset = archive.count

            var local = ByteWriter()
            local.le32(0x0403_4B50) // local file header signature
            local.le16(20) // version needed to extract (2.0)
            local.le16(0x0800) // bit 11: file name is UTF-8
            local.le16(0) // method 0 = stored
            local.le16(dosTime)
            local.le16(dosDate)
            local.le32(crc)
            local.le32(UInt32(contents.count))
            local.le32(UInt32(contents.count))
            local.le16(UInt16(nameBytes.count))
            local.le16(0) // extra field length
            archive.append(local.data)
            archive.append(nameBytes)
            archive.append(contents)

            var entry = ByteWriter()
            entry.le32(0x0201_4B50) // central directory header signature
            entry.le16(20) // version made by
            entry.le16(20) // version needed
            entry.le16(0x0800)
            entry.le16(0)
            entry.le16(dosTime)
            entry.le16(dosDate)
            entry.le32(crc)
            entry.le32(UInt32(contents.count))
            entry.le32(UInt32(contents.count))
            entry.le16(UInt16(nameBytes.count))
            entry.le16(0) // extra
            entry.le16(0) // comment
            entry.le16(0) // disk number start
            entry.le16(0) // internal attributes
            entry.le32(0) // external attributes
            entry.le32(UInt32(localOffset))
            centralDirectory.append(entry.data)
            centralDirectory.append(nameBytes)
            entryCount += 1
        }

        for file in files {
            guard let contents = try? Data(contentsOf: file.url) else { continue }
            manifest += "file=\(file.url.lastPathComponent) bytes=\(contents.count)\n"
            addEntry(name: file.url.lastPathComponent, contents: contents)
        }
        if !manifestExtra.isEmpty {
            manifest += manifestExtra + "\n"
        }
        addEntry(name: manifestEntryName, contents: Data(manifest.utf8))

        let centralDirectoryOffset = archive.count
        archive.append(centralDirectory)
        var footer = ByteWriter()
        footer.le32(0x0605_4B50) // end of central directory signature
        footer.le16(0) // this disk
        footer.le16(0) // disk with central directory
        footer.le16(UInt16(entryCount))
        footer.le16(UInt16(entryCount))
        footer.le32(UInt32(centralDirectory.count))
        footer.le32(UInt32(centralDirectoryOffset))
        footer.le16(0) // comment length
        archive.append(footer.data)

        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try archive.write(to: destination, options: .atomic)
            return true
        } catch {
            try? FileManager.default.removeItem(at: destination)
            return false
        }
    }

    /// MS-DOS date/time as zip stores it (2-second resolution, 1980 epoch).
    static func dosTimestamp(_ date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        // The zip format gives the year 7 bits from 1980, so 2107 is a hard ceiling — not a
        // sanity check. A device clock set past 2107 (or a restore that moves it into the future)
        // used to trap inside `UInt16(...)` while exporting logs.
        let year = min(max(1980, parts.year ?? 1980), 2107)
        let month = min(max(1, parts.month ?? 1), 12)
        let day = min(max(1, parts.day ?? 1), 31)
        let hour = min(max(0, parts.hour ?? 0), 23)
        let minute = min(max(0, parts.minute ?? 0), 59)
        let second = min(max(0, parts.second ?? 0), 59)
        let dosTime = UInt16(hour << 11 | minute << 5 | (second / 2))
        let dosDate = UInt16((year - 1980) << 9 | month << 5 | day)
        return (dosTime, dosDate)
    }
}
