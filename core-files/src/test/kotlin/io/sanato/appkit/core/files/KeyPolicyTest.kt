package io.sanato.appkit.core.files

import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * Guards the "a key names an object, never a path" rule. Each case here would otherwise create a file outside the
 * store root (or fail at the OS layer with a message no host can branch on).
 */
class KeyPolicyTest {
    @get:Rule
    val temp = TemporaryFolder()

    private lateinit var storeRoot: File

    @Before
    fun setUp() {
        storeRoot = File(temp.newFolder(), "store")
    }

    @After
    fun tearDown() {
        File("/abs").delete()
    }

    @Test
    fun `legal keys use slash nesting and any Unicode`() {
        listOf(
            "a.txt",
            "a/b/c.json",
            "with space.txt",
            ".hidden",
            "目录/文件名.json",
            "emoji-🙂.json",
            "a/b/c/d/e/f",
        ).forEach { key ->
            assertNull("expected '$key' to be legal: ${KeyPolicy.invalidReason(key)}", KeyPolicy.invalidReason(key))
            assertTrue(key, KeyPolicy.isValid(key))
        }
    }

    @Test
    fun `empty and structural edge cases are rejected`() {
        listOf("", "/abs", "a/", "a//b", ".", "..", "a/./b", "a/../b", "../escape.txt", "a/../../b").forEach { key ->
            assertFalse("'$key' must be illegal", KeyPolicy.isValid(key))
            assertTrue("'$key' must report a reason", !KeyPolicy.invalidReason(key).isNullOrBlank())
        }
    }

    @Test
    fun `backslash NUL and control characters are rejected`() {
        listOf("a\\b", "a\\b\\c", "a\u0000b", "a\nb", "tab\there", "del\u007Fchar").forEach { key ->
            assertFalse("'$key' must be illegal", KeyPolicy.isValid(key))
        }
    }

    @Test
    fun `temporary suffix is reserved`() {
        assertFalse(KeyPolicy.isValid("a.tmp"))
        assertFalse(KeyPolicy.isValid("nested/b.tmp"))
        // The suffix is configurable, and a host that picks a new one frees the old name back up for objects.
        assertFalse(KeyPolicy.isValid("a.partial", temporarySuffix = ".partial"))
        assertTrue(KeyPolicy.isValid("a.tmp", temporarySuffix = ".partial"))
    }

    @Test
    fun `the migration version file name is reserved`() {
        // `.version` is `DirectoryMigrator`'s progress marker. `list()` hides it, so an object written under that
        // name would be unreachable through the store's own enumeration and could reset a migration sequence.
        assertFalse(KeyPolicy.isValid(DirectoryMigrator.VERSION_FILE_NAME))
        assertFalse(KeyPolicy.isValid(".version"))
        // Only the root-level marker: a nested file with the same name is just an oddly named object.
        assertTrue(KeyPolicy.isValid("nested/.version"))
    }

    @Test
    fun `a very long segment is rejected by policy instead of by the filesystem`() {
        val atLimit = "a".repeat(KeyPolicy.MAX_SEGMENT_LENGTH)
        val overLimit = "a".repeat(KeyPolicy.MAX_SEGMENT_LENGTH + 1)

        assertTrue(KeyPolicy.isValid(atLimit))
        assertFalse(KeyPolicy.isValid(overLimit))

        // 100 CJK characters are only 100 characters but 300 UTF-8 bytes — the filesystem's real limit.
        val wideSegment = "文".repeat(100)
        assertEquals(100, wideSegment.length)
        assertEquals(300, wideSegment.toByteArray(Charsets.UTF_8).size)
        assertFalse(KeyPolicy.isValid(wideSegment))

        runBlocking {
            val store = FileStore(FileStoreConfig(storeRoot))
            val refused = store.write(overLimit, "x".toByteArray()).errorOrFail()
            assertTrue(refused is FileStoreError.InvalidKey)
            val wideRefused = store.write(wideSegment, "x".toByteArray()).errorOrFail()
            assertTrue(wideRefused is FileStoreError.InvalidKey)
        }
        assertFalse(storeRoot.exists())
    }

    @Test
    fun `an illegal key is reported as InvalidKey with the policy's reason`() {
        val store = FileStore(FileStoreConfig(storeRoot))

        val result = runBlocking { store.write("..", "x".toByteArray()) }

        val error = result.errorOrFail()
        assertTrue(error is FileStoreError.InvalidKey)
        error as FileStoreError.InvalidKey
        assertEquals("..", error.key)
        assertEquals(KeyPolicy.invalidReason(".."), error.reason)

        // Write is not the only door: read/delete/move must refuse the same key before touching the filesystem.
        listOf(
            runBlocking { store.read("..") }.errorOrFail(),
            runBlocking { store.delete("..") }.errorOrFail(),
            runBlocking { store.move("..", "x") }.errorOrFail(),
        ).forEach { assertTrue("expected InvalidKey but was $it", it is FileStoreError.InvalidKey) }
        assertFalse(runBlocking { store.exists("..") })
    }
}
