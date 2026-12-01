import AppKitCommon
import Foundation

/// Typed JSON objects on top of a `FileStore`.
///
/// The envelope is `{"v":<schemaVersion>,"data":<payload>}`. Three properties matter, and each of
/// them is the reason the envelope exists at all:
///
/// 1. **The version travels with the payload.** A bare JSON blob cannot say "I was written by an
///    older schema"; reading it back with a newer `Codable` silently produces defaulted fields and
///    the next write destroys whatever the old version had that the new one does not know about.
/// 2. **A newer payload is refused, never decoded.** `newerSchema` is a hard stop: this code cannot
///    round-trip a field it has never heard of, so writing it back is data loss.
/// 3. **Migration is a pure function of the old bytes.** `migrate` receives the *payload* (not the
///    envelope) and returns the new payload, or `nil` to decline. `read` never rewrites the object —
///    the migrated value reaches disk only when the host writes it again.
///
/// A `struct` on purpose: it holds no state of its own, so a host can copy it around (one per stored
/// type) without thinking about sharing.
public struct ObjectStore<Value: Codable> {
    public let store: FileStore
    /// Schema version this code writes and understands.
    public let schemaVersion: Int
    /// Hook that upgrades an older payload: `(foundVersion, oldPayloadJSON) -> newPayloadJSON?`.
    /// Returning `nil` reports `schemaMismatch` instead of guessing.
    public let migrate: ((Int, Data) -> Data?)?

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        store: FileStore,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder(),
        schemaVersion: Int,
        migrate: ((Int, Data) -> Data?)? = nil
    ) {
        self.store = store
        self.encoder = encoder
        self.decoder = decoder
        self.schemaVersion = schemaVersion
        self.migrate = migrate
    }

    /// Encodes `value` into the envelope and writes it through `store` (so it is atomic).
    public func write(_ value: Value, forKey key: String) async -> AppResult<Void> {
        let payload: Data
        do {
            payload = try encoder.encode(value)
        } catch {
            return .failure(FileStoreError.io(underlying: error))
        }
        var envelope = Data("{\"v\":".utf8)
        envelope.append(Data(String(schemaVersion).utf8))
        envelope.append(Data(",\"data\":".utf8))
        envelope.append(payload)
        envelope.append(Data("}".utf8))
        return await store.write(envelope, forKey: key)
    }

    /// Reads `key`, applying `migrate` when the stored version is older and refusing it when newer.
    public func read(key: String) async -> AppResult<Value> {
        let bytes: Data
        switch await store.read(key: key) {
        case let .success(data): bytes = data
        case let .failure(error): return .failure(error)
        }

        // Read the version first, without touching the payload: the payload can only be decoded once
        // we know which schema it belongs to.
        let found: Int
        do {
            found = try decoder.decode(EnvelopeProbe.self, from: bytes).v
        } catch {
            // Not even the version probe parsed: the bytes are not the envelope this store wrote.
            return .failure(FileStoreError.corruptPayload(key: key, underlying: error))
        }

        if found > schemaVersion {
            return .failure(FileStoreError.newerSchema(found: found, supported: schemaVersion))
        }

        if found == schemaVersion {
            do {
                return .success(try decoder.decode(Envelope<Value>.self, from: bytes).data)
            } catch {
                return .failure(FileStoreError.corruptPayload(key: key, underlying: error))
            }
        }

        // Older payload: hand the raw payload JSON to the host's hook.
        guard let migrate else {
            return .failure(FileStoreError.schemaMismatch(found: found, expected: schemaVersion))
        }
        let payload: Data
        do {
            guard
                let root = try JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed]) as? [String: Any],
                let rawPayload = root["data"]
            else {
                return .failure(FileStoreError.corruptPayload(key: key, underlying: CocoaError(.propertyListReadCorrupt)))
            }
            payload = try JSONSerialization.data(withJSONObject: rawPayload, options: [.fragmentsAllowed])
        } catch {
            return .failure(FileStoreError.corruptPayload(key: key, underlying: error))
        }
        guard let migrated = migrate(found, payload) else {
            return .failure(FileStoreError.schemaMismatch(found: found, expected: schemaVersion))
        }
        do {
            return .success(try decoder.decode(Value.self, from: migrated))
        } catch {
            return .failure(FileStoreError.corruptPayload(key: key, underlying: error))
        }
    }

    public func delete(key: String) async -> AppResult<Void> {
        await store.delete(key: key)
    }
}

/// Reads only `v` — decoding it must not depend on the payload, which may belong to a schema this
/// code cannot decode yet (that is exactly the older/newer case).
private struct EnvelopeProbe: Decodable {
    let v: Int
}

private struct Envelope<Payload: Decodable>: Decodable {
    let v: Int
    let data: Payload
}
