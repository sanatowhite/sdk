import Foundation

#if canImport(Security)
    import Security
#endif
#if canImport(CryptoKit)
    import CryptoKit
#endif
#if canImport(MachO)
    import MachO
#endif
#if canImport(UIKit) && os(iOS)
    import UIKit
#endif

/// The production `IntegrityProbing`: reads the real system and never throws.
///
/// Every read is defensive by contract — a failed lookup returns `false`/`nil` and the report says
/// `.unknown` or "no signal". A self-check that crashes the app on launch is worse than no
/// self-check, and this one is expected to run during startup.
///
/// ## How the signing identity is read (this is the part people get wrong)
///
/// There is **no** `SecCode` on iOS: `SecCodeCopySelf` / `SecCodeCopySigningInformation` are
/// macOS-only, and `SecTask` (the other easy way to read entitlements) is macOS-only too. On iOS the
/// only public data is what is embedded in this very binary:
///
/// 1. **Entitlements** — the `__TEXT,__entitlements` section when the build has one (simulator
///    builds do), otherwise the `CSSLOT_ENTITLEMENTS` blob of the embedded code signature (device
///    builds, including App Store builds, which keep *our* `application-identifier` after re-signing
///    with Apple's certificate). From there: `application-identifier` (`TEAMID.bundle.id`) and
///    `com.apple.developer.team-identifier`.
/// 2. **Certificates** — from `embedded.mobileprovision` when the build has one (development,
///    ad-hoc, enterprise). App Store builds ship **no** profile, so the digest set is empty there —
///    which is precisely why `.certificateDigests` is the enterprise mode and `.teamIdentifier` is
///    the store mode.
///
/// `macOS` keeps the `SecCode` path because it can read the whole signature including the
/// certificate chain; that makes this prober useful in a macOS host too.
///
/// Every parse below validates a magic number and a length before trusting a byte, and anything that
/// does not line up yields "nothing readable" → `.unknown`. A wrong answer here can never become
/// `.match`.
///
/// ## What the jailbreak probes cannot see (read before "improving" them)
///
/// - **Files:** on a real device the app is sandboxed, so `fileExists("/Applications/Cydia.app")` is
///   `false` whether or not Cydia is installed. These probes only ever produce a *positive* on a
///   jailbroken device whose sandbox has been widened — they are a false-negative machine by design,
///   and a `none` verdict claims nothing.
/// - **URL schemes:** `canOpenURL` answers `false` for anything not listed in
///   `LSApplicationQueriesSchemes`. Same story: silence is not innocence.
/// - **`fork()`:** only attempted on a real iOS device. On the simulator and on macOS `fork()`
///   succeeds trivially, which would manufacture a `strong` verdict on a perfectly clean machine, so
///   the probe answers `false` there.
public struct SystemIntegrityProber: IntegrityProbing {
    public init() {}

    public func fileExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func canWrite(toPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        let probe = URL(fileURLWithPath: path).appendingPathComponent(".appkit-integrity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: probe) }
        return FileManager.default.createFile(atPath: probe.path, contents: Data([0x00]))
    }

    public func canOpen(urlScheme scheme: String) -> Bool {
        #if canImport(UIKit) && os(iOS)
            guard let url = URL(string: "\(scheme)://") else { return false }
            // `UIApplication.shared` is main-actor only; probing from a background thread would be a
            // data race, and answering `false` is the honest answer to "I could not ask".
            guard Thread.isMainThread else { return false }
            return UIApplication.shared.canOpenURL(url)
        #else
            return false
        #endif
    }

    public func loadedImagePaths() -> [String] {
        #if canImport(MachO)
            (0 ..< _dyld_image_count()).compactMap { index in
                _dyld_get_image_name(index).map { String(cString: $0) }
            }
        #else
            []
        #endif
    }

    public func forkSucceeds() -> Bool {
        #if os(iOS) && !targetEnvironment(simulator)
            let pid = fork()
            if pid == 0 {
                // Child: leave immediately. Running the app's code (or any Swift runtime work) in a
                // forked child of a multithreaded process is undefined behaviour; `_exit` is
                // async-signal safe and is all this child is for.
                _exit(0)
            }
            return pid > 0
        #else
            return false
        #endif
    }

    public func isDebuggable() -> Bool {
        entitlements()["get-task-allow"] as? Bool ?? false
    }

    public func signingFacts() -> SigningFacts? {
        #if os(macOS)
            if let signature = Self.macOSSignatureFacts() {
                return SigningFacts(
                    bundleIdentifier: Bundle.main.bundleIdentifier ?? signature.bundleIdentifier,
                    teamIdentifier: signature.teamIdentifier ?? Self.teamIdentifierFromEmbeddedData(),
                    certificateDigests: signature.certificateDigests,
                    applicationIdentifier: Self.applicationIdentifierFromEmbeddedData()
                )
            }
        #endif

        let bundleIdentifier = Bundle.main.bundleIdentifier
        let applicationIdentifier = Self.applicationIdentifierFromEmbeddedData()
        let certificateDigests = Self.embeddedProfileCertificateDigests()
        // Nothing at all readable: report `nil` rather than an empty facts object, so the reason
        // says "no code-signing facts" instead of a misleading "no certificates".
        guard bundleIdentifier != nil || !certificateDigests.isEmpty || applicationIdentifier != nil else {
            return nil
        }
        return SigningFacts(
            bundleIdentifier: bundleIdentifier,
            teamIdentifier: Self.teamIdentifierFromEmbeddedData(),
            certificateDigests: certificateDigests,
            applicationIdentifier: applicationIdentifier
        )
    }

    // MARK: - Entitlements (the iOS-side identity source)

    /// The running binary's entitlements, or an empty dictionary when nothing is readable.
    ///
    /// Two sources, in order of reliability: the `__TEXT,__entitlements` Mach-O section (what a
    /// simulator build carries) and the code-signature entitlements blob (what a device build
    /// carries).
    private func entitlements() -> [String: Any] {
        #if canImport(MachO)
            if let section = Self.entitlementsFromMachOSection(), !section.isEmpty {
                return section
            }
            if let signature = Self.entitlementsFromCodeSignature(), !signature.isEmpty {
                return signature
            }
        #endif
        return [:]
    }

    private static func applicationIdentifierFromEmbeddedData() -> String? {
        #if canImport(MachO)
            return entitlementsFromMachOSection()?["application-identifier"] as? String
                ?? entitlementsFromCodeSignature()?["application-identifier"] as? String
        #else
            return nil
        #endif
    }

    private static func teamIdentifierFromEmbeddedData() -> String? {
        #if canImport(MachO)
            let entitlements = entitlementsFromMachOSection() ?? entitlementsFromCodeSignature() ?? [:]
            if let team = entitlements["com.apple.developer.team-identifier"] as? String {
                return team
            }
            if let applicationIdentifier = entitlements["application-identifier"] as? String {
                return applicationIdentifier.split(separator: ".", maxSplits: 1).first.map(String.init)
            }
            // Development / ad-hoc / enterprise installs also carry the profile, which names the team.
            return embeddedProfile()?["TeamIdentifier"] as? String
        #else
            return nil
        #endif
    }

    private static func entitlementsFromMachOSection() -> [String: Any]? {
        guard let header = _dyld_get_image_header(0) else { return nil }
        let header64 = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
        var size: UInt = 0
        guard let section = getsectiondata(header64, "__TEXT", "__entitlements", &size), size > 0 else { return nil }
        return plist(from: Data(bytes: section, count: Int(size)))
    }

    /// Walks `LC_CODE_SIGNATURE` → SuperBlob → `CSSLOT_ENTITLEMENTS` → plist.
    ///
    /// `dataoff` is a file offset; for the main executable `__TEXT` starts at file offset 0 and is
    /// mapped from the Mach-O base, so base + dataoff addresses the blob. Every step is magic- and
    /// length-checked so a layout surprise degrades to "unreadable" instead of garbage.
    private static func entitlementsFromCodeSignature() -> [String: Any]? {
        guard let header = _dyld_get_image_header(0) else { return nil }
        let base = UnsafeRawPointer(header)
        let header64 = base.assumingMemoryBound(to: mach_header_64.self)
        var command = base.advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0 ..< header64.pointee.ncmds {
            let loadCommand = command.assumingMemoryBound(to: load_command.self).pointee
            guard loadCommand.cmdsize > 0 else { return nil }
            if loadCommand.cmd == LC_CODE_SIGNATURE {
                let signature = command.assumingMemoryBound(to: linkedit_data_command.self).pointee
                return entitlementsFromSuperBlob(
                    base.advanced(by: Int(signature.dataoff)),
                    size: Int(signature.datasize)
                )
            }
            command = command.advanced(by: Int(loadCommand.cmdsize))
        }
        return nil
    }

    private static func entitlementsFromSuperBlob(_ blob: UnsafeRawPointer, size: Int) -> [String: Any]? {
        let embeddedSignatureMagic: UInt32 = 0xFADE_0CC0
        let embeddedEntitlementsMagic: UInt32 = 0xFADE_7171
        let entitlementsSlot: UInt32 = 5
        guard size > 12, readBigEndian32(blob) == embeddedSignatureMagic else { return nil }
        let count = Int(readBigEndian32(blob.advanced(by: 8)))
        guard count > 0, count < 64 else { return nil }
        for index in 0 ..< count {
            let entry = blob.advanced(by: 12 + index * 8)
            let slot = readBigEndian32(entry)
            let offset = Int(readBigEndian32(entry.advanced(by: 4)))
            guard slot == entitlementsSlot, offset > 8, offset + 8 <= size else { continue }
            let info = blob.advanced(by: offset)
            guard readBigEndian32(info) == embeddedEntitlementsMagic else { continue }
            let length = Int(readBigEndian32(info.advanced(by: 4)))
            guard length >= 8, offset + length <= size else { continue }
            return plist(from: Data(bytes: info.advanced(by: 8), count: length - 8))
        }
        return nil
    }

    private static func readBigEndian32(_ pointer: UnsafeRawPointer) -> UInt32 {
        pointer.loadUnaligned(as: UInt32.self).bigEndian
    }

    private static func plist(from data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    // MARK: - Embedded provisioning profile

    private static func embeddedProfile() -> [String: Any]? {
        guard
            let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            let data = try? Data(contentsOf: url),
            let start = data.range(of: Data("<?xml".utf8)),
            let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound ..< data.endIndex)
        else {
            return nil
        }
        // The profile is a CMS envelope whose payload is a plain XML plist; locating the payload by
        // its slice avoids needing Apple's chain to verify it (which enterprise profiles would fail).
        return plist(from: data.subdata(in: start.lowerBound ..< end.upperBound))
    }

    /// Certificate digests from `embedded.mobileprovision`, when the build has one.
    ///
    /// App Store builds ship **no** profile, so this is empty there and a `.certificateDigests`
    /// expectation correctly ends up `.unknown` rather than silently comparing nothing.
    private static func embeddedProfileCertificateDigests() -> Set<String> {
        #if canImport(CryptoKit)
            guard let certificates = embeddedProfile()?["DeveloperCertificates"] as? [Data] else { return [] }
            return Set(certificates.map { sha256Hex($0) })
        #else
            return []
        #endif
    }

    // MARK: - macOS: the full signature

    #if os(macOS) && canImport(Security)
        private struct MacOSSignatureFacts {
            let bundleIdentifier: String?
            let teamIdentifier: String?
            let certificateDigests: Set<String>
        }

        private static func macOSSignatureFacts() -> MacOSSignatureFacts? {
            var code: SecCode?
            guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
            // `SecCodeCopySigningInformation` takes the *static* half of the code object.
            var staticCode: SecStaticCode?
            guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
            var rawInfo: CFDictionary?
            guard
                SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &rawInfo) == errSecSuccess,
                let info = rawInfo as? [String: Any]
            else {
                return nil
            }
            return MacOSSignatureFacts(
                bundleIdentifier: info[kSecCodeInfoIdentifier as String] as? String,
                teamIdentifier: info[kSecCodeInfoTeamIdentifier as String] as? String,
                certificateDigests: certificateDigests(in: info[kSecCodeInfoCertificates as String] as? [Any] ?? [])
            )
        }

        private static func certificateDigests(in certificates: [Any]) -> Set<String> {
            #if canImport(CryptoKit)
                var digests: Set<String> = []
                for item in certificates {
                    let value = item as CFTypeRef
                    guard CFGetTypeID(value) == SecCertificateGetTypeID() else { continue }
                    digests.insert(sha256Hex(SecCertificateCopyData(value as! SecCertificate) as Data))
                }
                return digests
            #else
                return []
            #endif
        }
    #endif

    #if canImport(CryptoKit)
        private static func sha256Hex(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    #endif
}
