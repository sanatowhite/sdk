package io.sanato.appkit.core.files

import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class DirectoryMigratorTest {
    @get:Rule
    val temp = TemporaryFolder()

    private lateinit var root: File

    @Before
    fun setUp() {
        root = File(temp.newFolder(), "store")
    }

    @Test
    fun `a fresh directory runs every step once and records the last version`() =
        runTest {
            val ran = mutableListOf<Int>()
            val migrator = DirectoryMigrator(root, steps(ran))

            assertEquals(3, migrator.run().valueOrFail())

            assertEquals(listOf(1, 2, 3), ran)
            assertEquals("3", versionFile().readText())
        }

    @Test
    fun `a second run executes no step`() =
        runTest {
            val ran = mutableListOf<Int>()
            val migrator = DirectoryMigrator(root, steps(ran))
            migrator.run().valueOrFail()

            assertEquals(3, migrator.run().valueOrFail())

            assertEquals(listOf(1, 2, 3), ran)
            assertEquals("3", versionFile().readText())
        }

    @Test
    fun `steps run in ascending order whatever order they were registered in`() =
        runTest {
            val ran = mutableListOf<Int>()
            val migrated = steps(ran).reversed()

            DirectoryMigrator(root, migrated).run().valueOrFail()

            assertEquals(listOf(1, 2, 3), ran)
        }

    @Test
    fun `a failing step keeps the version at the previous step and is retried next run`() =
        runTest {
            val ran = mutableListOf<Int>()
            var failStepTwo = true
            val migrator =
                DirectoryMigrator(
                    root,
                    listOf(
                        Migration(0, 1) { ran += 1 },
                        Migration(1, 2) {
                            if (failStepTwo) error("disk full")
                            ran += 2
                        },
                        Migration(2, 3) { ran += 3 },
                    ),
                )

            val failure = migrator.run().errorOrFail()

            assertTrue("expected MigrationFailed but was $failure", failure is FileStoreError.MigrationFailed)
            assertEquals(2, (failure as FileStoreError.MigrationFailed).step)
            assertEquals(listOf(1), ran)
            assertEquals("1", versionFile().readText())

            failStepTwo = false
            assertEquals(3, migrator.run().valueOrFail())

            assertEquals(listOf(1, 2, 3), ran)
            assertEquals("3", versionFile().readText())
        }

    @Test
    fun `a directory version newer than any known step is refused untouched`() =
        runTest {
            root.mkdirs()
            versionFile().writeText("7")
            val ran = mutableListOf<Int>()

            val failure = DirectoryMigrator(root, steps(ran)).run().errorOrFail()

            assertTrue("expected NewerSchema but was $failure", failure is FileStoreError.NewerSchema)
            failure as FileStoreError.NewerSchema
            assertEquals(7, failure.found)
            assertEquals(3, failure.supported)
            assertEquals(emptyList<Int>(), ran)
            // A downgraded build must leave the version alone so the newer build still recognises its own data.
            assertEquals("7", versionFile().readText())
        }

    @Test
    fun `a fresh directory with no steps stays at version 0`() =
        runTest {
            val result = DirectoryMigrator(root, emptyList()).run().valueOrFail()

            assertEquals(0, result)
            assertFalse(versionFile().exists())
        }

    @Test
    fun `a directory already at version 1 only runs the remaining steps`() =
        runTest {
            root.mkdirs()
            versionFile().writeText("1")
            val ran = mutableListOf<Int>()

            val version = DirectoryMigrator(root, steps(ran)).run().valueOrFail()

            assertEquals(3, version)
            assertEquals(listOf(2, 3), ran)
        }

    @Test
    fun `an unreadable version file is a typed failure`() =
        runTest {
            root.mkdirs()
            versionFile().writeText("not a number")

            val failure = DirectoryMigrator(root, steps(mutableListOf())).run().errorOrFail()

            assertTrue("expected Corrupt but was $failure", failure is FileStoreError.Corrupt)
            assertEquals(DirectoryMigrator.VERSION_FILE_NAME, (failure as FileStoreError.Corrupt).key)
        }

    @Test
    fun `the version file is never listed as an object`() =
        runTest {
            DirectoryMigrator(root, steps(mutableListOf())).run().valueOrFail()
            root.mkdirs()
            versionFile().writeText("3")

            assertEquals(emptyList<StoredObject>(), FileStore(FileStoreConfig(root)).list().valueOrFail())
        }

    @Test(expected = IllegalArgumentException::class)
    fun `a step that does not advance the version is rejected at construction`() {
        Migration(2, 2) {}
    }

    private fun steps(ran: MutableList<Int>): List<Migration> =
        listOf(
            Migration(0, 1) { ran += 1 },
            Migration(1, 2) { ran += 2 },
            Migration(2, 3) { ran += 3 },
        )

    private fun versionFile(): File = File(root, DirectoryMigrator.VERSION_FILE_NAME)
}
