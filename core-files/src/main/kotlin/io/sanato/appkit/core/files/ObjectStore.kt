package io.sanato.appkit.core.files

import io.sanato.appkit.core.common.AppResult
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.put
import kotlinx.serialization.serializer

/**
 * Lifts a payload written at [fromVersion] to the current schema and returns the migrated JSON text of the payload,
 * or `null` when it cannot migrate this version. Only the `data` member is passed in and expected back — the version
 * envelope is [ObjectStore]'s.
 */
typealias ObjectMigration = (fromVersion: Int, data: String) -> String?

/**
 * Typed, versioned JSON objects on top of a [FileStore].
 *
 * Each object is stored as the envelope `{"v":N,"data":...}`, so a payload written by an older build is
 * distinguishable from a corrupt one without guessing. Reading rules, in order:
 * 1. `v` greater than [schemaVersion] is [FileStoreError.NewerSchema] — the bytes are *not* decoded and *not*
 *    rewritten; an old build must never corrupt data a newer build wrote.
 * 2. `v` equal to [schemaVersion] is decoded directly.
 * 3. `v` lower is handed to `migrate`; without it, or if it returns `null`, the read fails with
 *    [FileStoreError.SchemaMismatch]. A successful migration is applied in memory only — nothing is written back
 *    until the caller's next [write].
 * 4. Anything that does not parse as that envelope is [FileStoreError.Corrupt], never an exception escaping to the
 *    caller.
 */
class ObjectStore<T>(
    private val store: FileStore,
    private val serializer: KSerializer<T>,
    private val json: Json = Json,
    private val schemaVersion: Int = 1,
    private val migrate: ObjectMigration? = null,
) {
    init {
        require(schemaVersion >= 0) { "schemaVersion must not be negative" }
    }

    /**
     * Returns the stored value, or `null` when nothing is stored under [key] — a missing object is a normal outcome
     * for a settings read, so it is not an error. Every other failure is reported as `AppResult.Failure`.
     */
    suspend fun read(key: String): AppResult<T?> =
        when (val stored = store.read(key)) {
            is AppResult.Success -> {
                val value =
                    try {
                        decode(key, stored.data)
                    } catch (error: FileStoreError) {
                        return AppResult.Failure(error)
                    }
                AppResult.Success<T?>(value)
            }

            is AppResult.Failure -> {
                if (stored.error is FileStoreError.NotFound) {
                    AppResult.Success<T?>(null)
                } else {
                    stored
                }
            }
        }

    /**
     * Atomically writes [value] under [key] at [schemaVersion]. A value that cannot be encoded is reported as
     * [FileStoreError.Corrupt] and no bytes are written; key validation and the size ceiling are the [FileStore]'s.
     */
    suspend fun write(
        key: String,
        value: T,
    ): AppResult<Unit> {
        val text =
            try {
                buildJsonObject {
                    put(VERSION_FIELD, schemaVersion)
                    put(DATA_FIELD, json.encodeToJsonElement(serializer, value))
                }.toString()
            } catch (error: SerializationException) {
                return AppResult.Failure(FileStoreError.Corrupt(key, error))
            }
        return store.write(key, text.toByteArray(Charsets.UTF_8))
    }

    /** Idempotent, inherited from [FileStore.delete]: removing an object that was never written is a success. */
    suspend fun delete(key: String): AppResult<Unit> = store.delete(key)

    private fun decode(
        key: String,
        bytes: ByteArray,
    ): T {
        val envelope = parseEnvelope(key, String(bytes, Charsets.UTF_8))
        val found = versionOf(envelope) ?: throw FileStoreError.Corrupt(key)
        if (found > schemaVersion) throw FileStoreError.NewerSchema(found, schemaVersion)
        val payload = envelope[DATA_FIELD] ?: throw FileStoreError.Corrupt(key)
        val current =
            if (found == schemaVersion) {
                payload
            } else {
                val hook = migrate ?: throw FileStoreError.SchemaMismatch(found, schemaVersion)
                val migrated =
                    hook(found, payload.toString()) ?: throw FileStoreError.SchemaMismatch(found, schemaVersion)
                try {
                    json.parseToJsonElement(migrated)
                } catch (error: SerializationException) {
                    throw FileStoreError.Corrupt(key, error)
                }
            }
        return try {
            json.decodeFromJsonElement(serializer, current)
        } catch (error: SerializationException) {
            throw FileStoreError.Corrupt(key, error)
        }
    }

    private fun parseEnvelope(
        key: String,
        text: String,
    ): JsonObject {
        val element =
            try {
                json.parseToJsonElement(text)
            } catch (error: SerializationException) {
                throw FileStoreError.Corrupt(key, error)
            }
        return element as? JsonObject ?: throw FileStoreError.Corrupt(key)
    }

    /** `"v"` must be a JSON number; a quoted or missing version is a corrupt envelope, not a version 0 payload. */
    private fun versionOf(envelope: JsonObject): Int? {
        val primitive = envelope[VERSION_FIELD] as? JsonPrimitive ?: return null
        if (primitive.isString) return null
        return primitive.content.toIntOrNull()
    }

    companion object {
        // Plain private values rather than top-level `const val`: a file-level const would surface as a public static
        // field on the generated `ObjectStoreKt` facade and freeze an envelope detail into the API snapshot.
        private const val VERSION_FIELD = "v"
        private const val DATA_FIELD = "data"

        /**
         * Reified entry point: resolves `T`'s built-in or generated serializer so a host never has to name a
         * `KSerializer` by hand for the common case.
         */
        inline fun <reified T> create(
            store: FileStore,
            json: Json = Json,
            schemaVersion: Int = 1,
            noinline migrate: ObjectMigration? = null,
        ): ObjectStore<T> = ObjectStore(store, serializer(), json, schemaVersion, migrate)
    }
}
