#!/usr/bin/env swift
//
// logkit-keygen.swift — the iOS counterpart of Android's `tools/logkit-keygen.sh`.
//
// Generates the P-256 key-agreement pair archives are encrypted to, writes the **private** key to a
// directory outside the repository, and prints the Swift constants to paste into
// `logkit/ios/Sources/AppKitLogKit/LogKitConfig.swift`'s `BuiltInRecipientKey`.
//
// Why this cannot be automated for you: the private key must never be in the repository (that is
// the entire security model — off-device decryption only), and the public key must be a literal so
// the SDK has no key-loading step at runtime. So the last step is a human (or an AI following the
// README) editing one constant.
//
// Usage:
//     swift tools/logkit-keygen.swift --out-dir ~/.logkit-keys
//
// Never pass an --out-dir inside this repository.
import Foundation
import CryptoKit

let arguments = CommandLine.arguments
func value(for flag: String) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

guard let outDirArgument = value(for: "--out-dir") else {
    print("usage: swift tools/logkit-keygen.swift --out-dir <directory outside the repo>")
    exit(2)
}

let outDir = URL(fileURLWithPath: (outDirArgument as NSString).expandingTildeInPath, isDirectory: true)
// A key inside the working tree is one `git add .` away from being published. Refuse outright.
let workingTree = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
let resolvedOut = outDir.resolvingSymlinksInPath()
if resolvedOut.path.hasPrefix(workingTree.path) {
    FileHandle.standardError.write(
        Data("error: --out-dir must not be inside the repository (\(workingTree.path))\n".utf8)
    )
    exit(2)
}

let privateKey = P256.KeyAgreement.PrivateKey()
let publicKeyDER = privateKey.publicKey.derRepresentation
let digest = SHA256.hash(data: publicKeyDER)
let keyID = digest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }

do {
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let privateURL = outDir.appendingPathComponent("logkit-recipient-private.pem")

    // PKCS#8-ish PEM: the DER of the raw key, base64-wrapped with a header. Enough for
    // `P256.KeyAgreement.PrivateKey(derRepresentation:)` after unwrapping, and obviously not
    // world-readable.
    let pemBody = privateKey.derRepresentation.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
    let pem = "-----BEGIN PRIVATE KEY-----\n\(pemBody)\n-----END PRIVATE KEY-----\n"
    try pem.write(to: privateURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateURL.path)

    print("private key (0600): \(privateURL.path)")
    print("")
    print("Paste this into logkit/ios/Sources/AppKitLogKit/LogKitConfig.swift → BuiltInRecipientKey:")
    print("")
    print("    public static let keyID: UInt32 = \(keyID)")
    print("")
    print("    public static let publicKeyBase64 = \"\(publicKeyDER.base64EncodedString())\"")
    print("")
    print("Then verify: swift build && swift test --filter LogKitTests")
    print("Archives written before the swap are still readable with the OLD private key — keep both.")
} catch {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
    exit(1)
}
