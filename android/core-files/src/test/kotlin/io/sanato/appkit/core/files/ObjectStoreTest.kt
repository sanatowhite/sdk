package io.sanato.appkit.core.files

import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class ObjectStoreTest {
    @get:Rule
    val temp = TemporaryFolder()

    private lateinit var root: File
    private lateinit var store: FileStore

    @Before
    fun setUp() {
        root = File(temp.newFolder(), "store")
        store = FileStore(FileStoreConfig(root))
    }

    @Test
    fun `round trip through the versioned envelope`() =
        runTest {
            val objects = ObjectStore.create<List<String>>(store, schemaVersion = 2)

            objects.write("settings/tags.json", listOf("a", "b")).valueOrFail()

            assertEquals(listOf("a", "b"), objects.read("settings/tags.json").valueOrFail())
            // The envelope is what makes old payloads distinguishable from corrupt ones.
            val raw = String(store.read("settings/tags.json").valueOrFail())
            assertEquals("""{"v":2,"data":["a","b"]}""", raw)
        }

    @Test
    fun `a missing key reads as null rather than an error`() =
        runTest {
            val objects = ObjectStore.create<List<String>>(store)

            assertNull(objects.read("missing.json").valueOrFail())

            // A missing key is the only failure that becomes null; anything else must still reach the caller.
            store.write("junk.json", "{".toByteArray()).valueOrFail()
            assertTrue(objects.read("junk.json").errorOrFail() is FileStoreError.Corrupt)
        }

    @Test
    fun `an older version without a migration hook is a SchemaMismatch`() =
        runTest {
            ObjectStore
                .create<List<String>>(store, schemaVersion = 1)
                .write("k.json", listOf("a"))
                .valueOrFail()

            val result = ObjectStore.create<List<String>>(store, schemaVersion = 2).read("k.json")

            val error = result.errorOrFail()
            assertTrue("expected SchemaMismatch but was $error", error is FileStoreError.SchemaMismatch)
            error as FileStoreError.SchemaMismatch
            assertEquals(1, error.found)
            assertEquals(2, error.expected)
            // The old payload must survive the refusal untouched.
            assertEquals("""{"v":1,"data":["a"]}""", String(store.read("k.json").valueOrFail()))
        }

    @Test
    fun `the migration hook lifts an older payload`() =
        runTest {
            ObjectStore
                .create<List<String>>(store, schemaVersion = 1)
                .write("k.json", listOf("a"))
                .valueOrFail()
            val seen = mutableListOf<Pair<Int, String>>()

            val objects =
                ObjectStore.create<List<String>>(store, schemaVersion = 2) { fromVersion, data ->
                    seen += fromVersion to data
                    """["a","b"]"""
                }

            assertEquals(listOf("a", "b"), objects.read("k.json").valueOrFail())
            assertEquals(listOf(1 to """["a"]"""), seen)
            // Reading migrates in memory only; the payload on disk keeps its old envelope until the next write.
            assertEquals("""{"v":1,"data":["a"]}""", String(store.read("k.json").valueOrFail()))
        }

    @Test
    fun `a migration hook that refuses a version is a SchemaMismatch`() =
        runTest {
            ObjectStore.create<List<String>>(store, schemaVersion = 1).write("k.json", listOf("a")).valueOrFail()

            val result = ObjectStore.create<List<String>>(store, schemaVersion = 3) { _, _ -> null }.read("k.json")

            val error = result.errorOrFail()
            assertTrue("expected SchemaMismatch but was $error", error is FileStoreError.SchemaMismatch)
            assertEquals(1, (error as FileStoreError.SchemaMismatch).found)
            assertEquals(3, error.expected)
        }

    @Test
    fun `a newer schema is refused and never decoded`() =
        runTest {
            ObjectStore.create<List<String>>(store, schemaVersion = 3).write("k.json", listOf("a")).valueOrFail()
            var hookCalled = false

            val result =
                ObjectStore
                    .create<List<String>>(store, schemaVersion = 2) { _, _ ->
                        hookCalled = true
                        "[]"
                    }.read("k.json")

            val error = result.errorOrFail()
            assertTrue("expected NewerSchema but was $error", error is FileStoreError.NewerSchema)
            error as FileStoreError.NewerSchema
            assertEquals(3, error.found)
            assertEquals(2, error.supported)
            assertFalse("a migration hook must never see a newer payload", hookCalled)
            assertEquals("""{"v":3,"data":["a"]}""", String(store.read("k.json").valueOrFail()))
        }

    @Test
    fun `a corrupt payload is a typed failure not an exception`() =
        runTest {
            val objects = ObjectStore.create<List<String>>(store, schemaVersion = 2)

            store.write("junk.json", "{not json".toByteArray()).valueOrFail()
            store.write("shape.json", """{"v":2,"data":"a string"}""".toByteArray()).valueOrFail()
            store.write("no-version.json", """{"data":[]}""".toByteArray()).valueOrFail()
            store.write("quoted-version.json", """{"v":"2","data":[]}""".toByteArray()).valueOrFail()
            store.write("not-an-object.json", "[]".toByteArray()).valueOrFail()

            listOf("junk.json", "shape.json", "no-version.json", "quoted-version.json", "not-an-object.json")
                .forEach { key ->
                    val error = objects.read(key).errorOrFail()
                    assertTrue("'$key' expected Corrupt but was $error", error is FileStoreError.Corrupt)
                    assertEquals(key, (error as FileStoreError.Corrupt).key)
                }
        }

    @Test
    fun `write and delete delegate to the file store`() =
        runTest {
            val objects = ObjectStore.create<Map<String, Int>>(store, json = Json { prettyPrint = false })

            objects.write("a/b.json", mapOf("one" to 1)).valueOrFail()

            assertEquals(mapOf("one" to 1), objects.read("a/b.json").valueOrFail())
            objects.delete("a/b.json").valueOrFail()
            objects.delete("a/b.json").valueOrFail()
            assertNull(objects.read("a/b.json").valueOrFail())
        }

    @Test
    fun `an illegal key is refused before encoding`() =
        runTest {
            val objects = ObjectStore.create<List<String>>(store)

            val error = objects.write("../escape.json", listOf("a")).errorOrFail()

            assertTrue("expected InvalidKey but was $error", error is FileStoreError.InvalidKey)
            assertTrue(filesUnder(temp.root).isEmpty())
        }
}
