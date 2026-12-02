package io.sanato.appkit.core.files

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeFalse
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class FileStoreTest {
    @get:Rule
    val temp = TemporaryFolder()

    private lateinit var root: File
    private lateinit var store: FileStore

    @Before
    fun setUp() {
        // Nested one level down so that `..` traversal cases have somewhere real to escape *to*.
        root = File(temp.newFolder(), "store")
        store = FileStore(FileStoreConfig(root))
    }

    @Test
    fun `write then read returns the exact bytes`() =
        runTest {
            val payload = byteArrayOf(0, 1, 2, 3, 127, -1)

            store.write("objects/blob.bin", payload).valueOrFail()

            assertArrayEquals(payload, store.read("objects/blob.bin").valueOrFail())
            assertTrue(store.exists("objects/blob.bin"))
        }

    @Test
    fun `overwrite replaces the previous value`() =
        runTest {
            store.write("k.txt", "first".toByteArray()).valueOrFail()
            store.write("k.txt", "second".toByteArray()).valueOrFail()

            assertEquals("second", String(store.read("k.txt").valueOrFail()))
        }

    @Test
    fun `a completed write leaves no temporary file behind`() =
        runTest {
            store.write("k.txt", "value".toByteArray()).valueOrFail()

            assertEquals(listOf("k.txt"), filesUnder(root))
            assertEquals(0, store.purgeStaleTemporaries().valueOrFail())
        }

    @Test
    fun `a reader never observes a partially written value`() =
        runTest {
            val first = ByteArray(64 * 1024) { 'a'.code.toByte() }
            val second = ByteArray(32 * 1024) { 'b'.code.toByte() }
            store.write("k.bin", first).valueOrFail()

            // A reader racing a writer must only ever see a complete previous or complete next value: the write goes
            // to a temporary file and is renamed over the destination, it is never truncated in place.
            val writer =
                launch(Dispatchers.IO) {
                    repeat(50) { index ->
                        store.write("k.bin", if (index % 2 == 0) second else first).valueOrFail()
                    }
                }
            val reader =
                launch(Dispatchers.IO) {
                    repeat(200) {
                        val bytes = store.read("k.bin").valueOrFail()
                        assertTrue(
                            "reader observed ${bytes.size} bytes, which is neither value",
                            bytes.contentEquals(first) || bytes.contentEquals(second),
                        )
                    }
                }
            writer.join()
            reader.join()

            assertEquals(listOf("k.bin"), filesUnder(root))
        }

    @Test
    fun `a failed write keeps the previous value readable and reports failure`() =
        runTest {
            store.write("dir/k.txt", "previous".toByteArray()).valueOrFail()
            val directory = File(root, "dir")
            assumeTrue("could not make the directory read-only", directory.setWritable(false))
            assumeFalse("directory is still writable (filesystem ignores chmod?)", directory.canWrite())
            try {
                val result = store.write("dir/k.txt", "next".toByteArray())

                assertTrue("expected Io but was $result", result.errorOrFail() is FileStoreError.Io)
                assertEquals("previous", String(store.read("dir/k.txt").valueOrFail()))
                assertEquals(listOf("dir/k.txt"), filesUnder(root))
            } finally {
                directory.setWritable(true)
            }
        }

    @Test
    fun `a write above maxObjectBytes is refused before any byte is written`() =
        runTest {
            val limited = FileStore(FileStoreConfig(root, maxObjectBytes = 4))
            limited.write("k.txt", "1234".toByteArray()).valueOrFail()

            val tooLarge = limited.write("k.txt", "12345".toByteArray()).errorOrFail()

            assertTrue("expected TooLarge but was $tooLarge", tooLarge is FileStoreError.TooLarge)
            tooLarge as FileStoreError.TooLarge
            assertEquals("k.txt", tooLarge.key)
            assertEquals(4L, tooLarge.limit)
            assertEquals(5L, tooLarge.actual)
            // Neither the previous value nor a temporary file was touched.
            assertEquals(listOf("k.txt"), filesUnder(root))
            assertEquals("1234", String(limited.read("k.txt").valueOrFail()))
        }

    @Test
    fun `delete is idempotent and a missing key reads as NotFound`() =
        runTest {
            store.write("k.txt", "value".toByteArray()).valueOrFail()

            store.delete("k.txt").valueOrFail()
            store.delete("k.txt").valueOrFail()
            store.delete("never/existed.txt").valueOrFail()

            assertFalse(store.exists("k.txt"))
            val missing = store.read("k.txt").errorOrFail()
            assertTrue("expected NotFound but was $missing", missing is FileStoreError.NotFound)
            assertEquals("k.txt", (missing as FileStoreError.NotFound).key)
        }

    @Test
    fun `traversal keys are rejected and create nothing outside the root`() =
        runTest {
            val illegal = listOf("../escape.txt", "/abs", "a/../../b", "a\\b", "", "a//b", ".")

            illegal.forEach { key ->
                val write = store.write(key, "x".toByteArray())
                assertTrue("'$key' was not rejected: $write", write.errorOrFail() is FileStoreError.InvalidKey)
            }

            assertNull("the store root must not have been created", root.listFiles())
            assertFalse(File(temp.root, "escape.txt").exists())
            assertFalse(File(temp.root.parentFile, "escape.txt").exists())
            assertFalse(File(temp.root, "b").exists())
            assertFalse(File(temp.root.parentFile, "b").exists())
            assertFalse(File("/abs").exists())
            // `a\b` would be one legal filename on a POSIX filesystem, so it has to be refused, not escaped.
            assertFalse(File(root, "a\\b").exists())
        }

    @Test
    fun `list filters by prefix sorts by key and hides temporaries`() =
        runTest {
            store.write("b/z.txt", "z".toByteArray()).valueOrFail()
            store.write("a/y.txt", "yy".toByteArray()).valueOrFail()
            store.write("b/c/x.json", "{}".toByteArray()).valueOrFail()
            File(root, "orphan.tmp").writeText("stale")
            File(root, "a/crashed.tmp").writeText("stale")
            File(root, DirectoryMigrator.VERSION_FILE_NAME).writeText("3")

            assertEquals(
                listOf("a/y.txt", "b/c/x.json", "b/z.txt"),
                store.list().valueOrFail().map { it.key },
            )
            assertEquals(listOf("b/c/x.json", "b/z.txt"), store.list("b/").valueOrFail().map { it.key })

            val described = store.list("a/y").valueOrFail().single()
            assertEquals("a/y.txt", described.key)
            assertEquals(2L, described.sizeBytes)
            assertTrue(described.modifiedAtMillis > 0L)
        }

    @Test
    fun `list of a store that was never written is empty`() =
        runTest {
            assertEquals(emptyList<StoredObject>(), store.list().valueOrFail())
            assertFalse(root.exists())
        }

    @Test
    fun `purgeStaleTemporaries removes only temporaries`() =
        runTest {
            store.write("keep/a.txt", "a".toByteArray()).valueOrFail()
            store.write("keep/b.txt", "b".toByteArray()).valueOrFail()
            File(root, "orphan.tmp").writeText("stale")
            File(root, "keep/nested.tmp").writeText("stale")

            val removed = store.purgeStaleTemporaries().valueOrFail()

            assertEquals(2, removed)
            assertEquals(listOf("keep/a.txt", "keep/b.txt"), filesUnder(root))
        }

    @Test
    fun `unicode keys round trip`() =
        runTest {
            listOf("目录/文件名.json", "emoji-🙂/数据.bin", "naïve/données.txt").forEach { key ->
                store.write(key, key.toByteArray()).valueOrFail()
                assertEquals(key, String(store.read(key).valueOrFail()))
            }

            assertEquals(
                listOf("emoji-🙂/数据.bin", "naïve/données.txt", "目录/文件名.json"),
                store.list().valueOrFail().map { it.key },
            )
        }

    @Test
    fun `move renames an object and refuses a missing source`() =
        runTest {
            store.write("old/k.txt", "value".toByteArray()).valueOrFail()

            store.move("old/k.txt", "new/places/k.txt").valueOrFail()

            assertFalse(store.exists("old/k.txt"))
            assertEquals("value", String(store.read("new/places/k.txt").valueOrFail()))
            val missing = store.move("old/k.txt", "somewhere").errorOrFail()
            assertTrue("expected NotFound but was $missing", missing is FileStoreError.NotFound)
            assertFalse(store.exists("somewhere"))
        }

    @Test
    fun `a custom temporary suffix is used and hidden`() =
        runTest {
            val custom = FileStore(FileStoreConfig(root, temporarySuffix = ".partial"))
            custom.write("k.txt", "value".toByteArray()).valueOrFail()
            File(root, "leftover.partial").writeText("stale")
            File(root, "not-a-temp.tmp").writeText("kept")

            assertEquals(listOf("k.txt", "not-a-temp.tmp"), custom.list().valueOrFail().map { it.key })
            assertEquals(1, custom.purgeStaleTemporaries().valueOrFail())
            assertFalse(File(root, "leftover.partial").exists())
            assertTrue(File(root, "not-a-temp.tmp").exists())
        }

    private fun assertArrayEquals(
        expected: ByteArray,
        actual: ByteArray,
    ) {
        assertTrue("expected $expected but was $actual", expected.contentEquals(actual))
    }
}
