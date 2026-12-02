package io.sanato.appkit.feature.feedback

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * The `FileProvider` declaration is a *grant*, not a config detail: `<cache-path path="."/>`
 * hands every mail client (and anything else the chooser lists) read access to the app's whole
 * cache directory, not just the two files the feedback flow writes. Only the paths this module
 * actually produces may appear here.
 *
 * Read from disk rather than through `R.xml` on purpose — this is a plain JVM test, and the
 * resource id would tell us nothing about the `path` attribute.
 */
class FeedbackFileProviderPathsTest {
    private fun pathsFile(): File {
        val candidates =
            listOf(
                File("src/main/res/xml/appkit_feedback_file_paths.xml"),
                File("feature-feedback/android/src/main/res/xml/appkit_feedback_file_paths.xml"),
            )
        return candidates.firstOrNull(File::isFile)
            ?: error("could not locate appkit_feedback_file_paths.xml from ${File(".").absolutePath}")
    }

    private fun pathElements(): List<Element> {
        val document =
            DocumentBuilderFactory
                .newInstance()
                .apply { isNamespaceAware = false }
                .newDocumentBuilder()
                .parse(pathsFile())
        val nodes = document.getElementsByTagName("*")
        return (0 until nodes.length)
            .map { nodes.item(it) as Element }
            .filter { it.tagName.endsWith("-path") }
    }

    @Test
    fun `every exposed cache path is narrowed to the feedback subdirectory`() {
        val elements = pathElements()
        assertTrue("no <…-path> declared at all", elements.isNotEmpty())

        elements.forEach { element ->
            assertEquals(
                "declared ${element.tagName} path=\"${element.getAttribute("path")}\"",
                FeedbackAttachments.DIRECTORY_NAME + "/",
                element.getAttribute("path"),
            )
        }
    }

    @Test
    fun `the declaration exposes no root or external path`() {
        val elements = pathElements()
        assertTrue(
            "root-path/external-path would expose more than the feedback directory",
            elements.none { it.tagName == "root-path" || it.tagName == "external-path" || it.tagName == "cache-path'" },
        )
    }
}
