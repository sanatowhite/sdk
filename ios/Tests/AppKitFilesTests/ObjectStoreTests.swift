import Foundation
import XCTest
@testable import AppKitFiles

private struct Note: Codable, Equatable {
    var title: String
    var body: String
}

/// An older payload shape, used only to prove the migration hook and the version checks.
private struct LegacyNote: Codable, Equatable {
    var name: String
}

/// The JSON convenience layer: the envelope's version is what makes "old data is upgraded" and "new
/// data is refused" possible at all, so both directions are asserted against raw bytes.
final class ObjectStoreTests: FileStoreTestCase {
    func testRoundTripWritesAVersionedEnvelope() async throws {
        let store = makeStore()
        let objects = ObjectStore<Note>(store: store, schemaVersion: 2)

        let value = Note(title: "Recap", body: "all good")
        try unwrap(await objects.write(value, forKey: "notes/recap.json"))
        await assertValue(await objects.read(key: "notes/recap.json"), equals: value)

        let raw = try unwrap(await store.read(key: "notes/recap.json"))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(json["v"] as? Int, 2, "the payload version must travel with the payload")
        XCTAssertNotNil(json["data"] as? [String: Any])
    }

    func testObjectStoreDeleteGoesThroughTheStore() async throws {
        let store = makeStore()
        let objects = ObjectStore<Note>(store: store, schemaVersion: 1)
        try unwrap(await objects.write(Note(title: "a", body: "b"), forKey: "note"))
        try unwrap(await objects.delete(key: "note"))
        await assertBool(await store.exists(key: "note"), false)
        try unwrap(await objects.delete(key: "note"))
    }

    /// An older payload with no hook: refuse it. Decoding `{"name":…}` into `Note` would throw, but
    /// the point is that we never even try — the version says "this is not my schema".
    func testOlderPayloadWithoutHookIsSchemaMismatch() async throws {
        let store = makeStore()
        try unwrap(await store.write(Data(#"{"v":1,"data":{"name":"old"}}"#.utf8), forKey: "note"))

        let objects = ObjectStore<Note>(store: store, schemaVersion: 2)
        guard case let .schemaMismatch(found, expected) = try expectFailure(await objects.read(key: "note")) else {
            return XCTFail("expected .schemaMismatch")
        }
        XCTAssertEqual(found, 1)
        XCTAssertEqual(expected, 2)
    }

    func testMigrationHookUpgradesOlderPayloads() async throws {
        let store = makeStore()
        try unwrap(await store.write(
            Data(#"{"v":1,"data":{"name":"old title"}}"#.utf8),
            forKey: "note"
        ))

        var hookCalls: [(version: Int, payload: String)] = []
        let objects = ObjectStore<Note>(store: store, schemaVersion: 2) { version, payload in
            hookCalls.append((version, String(decoding: payload, as: UTF8.self)))
            guard var decoded = try? JSONDecoder().decode(LegacyNote.self, from: payload) else { return nil }
            decoded.name = "migrated: " + decoded.name
            return try? JSONEncoder().encode(Note(title: decoded.name, body: "from v1"))
        }

        let value = try unwrap(await objects.read(key: "note"))
        XCTAssertEqual(value, Note(title: "migrated: old title", body: "from v1"))
        XCTAssertEqual(hookCalls.count, 1)
        XCTAssertEqual(hookCalls.first?.version, 1)
        // The hook gets the *payload*, not the envelope — a hook that had to strip `{"v":…}` itself
        // would be re-implementing the store.
        XCTAssertTrue(hookCalls.first?.payload.contains("old title") ?? false)
        XCTAssertFalse(hookCalls.first?.payload.contains("\"v\"") ?? true)

        // `read` never rewrites: the old bytes are still on disk, so a rollback to the previous build
        // still works.
        let raw = String(decoding: try unwrap(await store.read(key: "note")), as: UTF8.self)
        XCTAssertTrue(raw.contains("\"v\":1"))
    }

    func testDecliningMigrationReportsSchemaMismatch() async throws {
        let store = makeStore()
        try unwrap(await store.write(Data(#"{"v":1,"data":{"name":"old"}}"#.utf8), forKey: "note"))
        let objects = ObjectStore<Note>(store: store, schemaVersion: 2) { _, _ in nil }

        guard case let .schemaMismatch(found, expected) = try expectFailure(await objects.read(key: "note")) else {
            return XCTFail("expected .schemaMismatch when the hook declines")
        }
        XCTAssertEqual(found, 1)
        XCTAssertEqual(expected, 2)
    }

    /// A payload written by a newer build must be refused, and the hook must not run: "migrate
    /// backwards" is not a thing, and decoding it into today's `Codable` would drop the fields this
    /// build has never heard of the moment the host writes it back.
    func testNewerPayloadIsRefusedAndMigrationIsNotAttempted() async throws {
        let store = makeStore()
        try unwrap(await store.write(
            Data(#"{"v":9,"data":{"title":"future","body":"unknown fields too","extra":true}}"#.utf8),
            forKey: "note"
        ))

        var hookInvocations = 0
        let objects = ObjectStore<Note>(store: store, schemaVersion: 2) { _, _ in
            hookInvocations += 1
            return nil
        }

        guard case let .newerSchema(found, supported) = try expectFailure(await objects.read(key: "note")) else {
            return XCTFail("expected .newerSchema")
        }
        XCTAssertEqual(found, 9)
        XCTAssertEqual(supported, 2)
        XCTAssertEqual(hookInvocations, 0)
    }

    /// Corrupt bytes are a typed failure, not a crash and not a silent default: an unreadable object
    /// must be distinguishable from "this key was never written".
    func testCorruptPayloadSurfacesATypedFailure() async throws {
        let store = makeStore()
        let objects = ObjectStore<Note>(store: store, schemaVersion: 1)

        try unwrap(await store.write(Data("{not json".utf8), forKey: "broken"))
        guard case let .corruptPayload(key, underlying) = try expectFailure(await objects.read(key: "broken")) else {
            return XCTFail("expected .corruptPayload for a payload that is not JSON")
        }
        XCTAssertEqual(key, "broken")
        XCTAssertTrue(underlying is DecodingError, "expected the DecodingError to be preserved, got \(type(of: underlying))")

        // Valid JSON, but no `v`: still a corrupt envelope, still typed.
        try unwrap(await store.write(Data(#"{"data":{"title":"a","body":"b"}}"#.utf8), forKey: "no-version"))
        guard case .corruptPayload = try expectFailure(await objects.read(key: "no-version")) else {
            return XCTFail("expected .corruptPayload for a missing version")
        }

        // Envelope whose payload cannot be decoded as `Note`: typed, and `write` is what fixes it.
        try unwrap(await store.write(Data(#"{"v":1,"data":{"unexpected":1}}"#.utf8), forKey: "wrong-shape"))
        guard case .corruptPayload = try expectFailure(await objects.read(key: "wrong-shape")) else {
            return XCTFail("expected .corruptPayload for a payload of the wrong shape")
        }

        // Missing key stays `notFound`, not `.io` — the distinction hosts branch on.
        guard case .notFound = try expectFailure(await objects.read(key: "absent")) else {
            return XCTFail("expected .notFound")
        }
    }

    func testEncodingUsesTheInjectedEncoder() async throws {
        struct CamelModel: Codable, Equatable { var displayName: String }
        let store = makeStore()
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let objects = ObjectStore<CamelModel>(store: store, encoder: encoder, decoder: decoder, schemaVersion: 1)

        try unwrap(await objects.write(CamelModel(displayName: "t"), forKey: "note"))
        let raw = String(decoding: try unwrap(await store.read(key: "note")), as: UTF8.self)
        XCTAssertTrue(raw.contains("display_name"), "the injected encoder must be the one that produced the bytes")
        await assertValue(await objects.read(key: "note"), equals: CamelModel(displayName: "t"))
    }
}
