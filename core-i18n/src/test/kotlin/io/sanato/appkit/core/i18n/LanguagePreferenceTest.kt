package io.sanato.appkit.core.i18n

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Guards the facade's write path: validate → persist → publish → apply, and in particular
 * what each failure is allowed to change. "Nothing changes" means no store write, no
 * applier call and no emission on `current`.
 */
class LanguagePreferenceTest {
    private val resolver = LanguageResolver(supported = listOf("en", "de", "pt-BR"), defaultTag = "en")

    private fun preference(
        store: LanguageStore = RecordingLanguageStore(),
        applier: LanguageApplier = RecordingLanguageApplier(),
        systemPreferences: () -> List<String> = { listOf("en") },
    ) = LanguagePreference(
        resolver = resolver,
        store = store,
        applier = applier,
        observeSystemPreferences = systemPreferences,
    )

    @Test
    fun currentStartsAtTheAppDefaultBeforeAnythingIsLoaded() {
        val preference = preference()
        assertEquals(
            "en",
            preference.current.value.tag
                .toString(),
        )
        assertEquals(ResolvedLanguage.Source.AppDefault, preference.current.value.source)
    }

    @Test
    fun anUnsupportedOverrideFailsAndChangesNothing() =
        runTest {
            val store = RecordingLanguageStore()
            val applier = RecordingLanguageApplier()
            val preference = preference(store, applier)

            val error = preference.setOverride("ja").requireFailure()
            assertTrue("expected UnsupportedLanguage, got $error", error is LanguageError.UnsupportedLanguage)
            assertEquals("ja", (error as LanguageError.UnsupportedLanguage).raw)

            assertTrue("nothing may be persisted", store.writes.isEmpty())
            assertNull(store.stored)
            assertTrue("the platform must not be touched", applier.applied.isEmpty())
            assertEquals(
                "en",
                preference.current.value.tag
                    .toString(),
            )
        }

    @Test
    fun anInvalidOverrideFailsAndChangesNothing() =
        runTest {
            val store = RecordingLanguageStore()
            val applier = RecordingLanguageApplier()
            val preference = preference(store, applier)

            val error = preference.setOverride("en--US").requireFailure()
            assertTrue("expected InvalidTag, got $error", error is LanguageError.InvalidTag)
            assertTrue(store.writes.isEmpty())
            assertTrue(applier.applied.isEmpty())
            assertEquals(
                "en",
                preference.current.value.tag
                    .toString(),
            )
        }

    @Test
    fun aSupportedOverridePersistsAppliesAndEmits() =
        runTest {
            val store = RecordingLanguageStore()
            val applier = RecordingLanguageApplier()
            val preference = preference(store, applier)

            preference.setOverride("pt-br").requireSuccess()

            // Canonical form is what reaches persistence — the raw user input never does.
            assertEquals(listOf<String?>("pt-BR"), store.writes)
            assertEquals("pt-BR", store.stored)
            assertEquals(listOf(tag("pt-BR")), applier.applied)
            assertEquals(
                "pt-BR",
                preference.current.value.tag
                    .toString(),
            )
            assertEquals(ResolvedLanguage.Source.UserOverride, preference.current.value.source)
        }

    @Test
    fun clearingTheOverrideGoesBackToTheSystemAndTheStoreSeesNull() =
        runTest {
            val store = RecordingLanguageStore()
            val applier = RecordingLanguageApplier()
            val preference = preference(store, applier) { listOf("de-DE") }

            preference.setOverride("pt-BR").requireSuccess()
            preference.setOverride(null).requireSuccess()

            assertEquals(listOf<String?>("pt-BR", null), store.writes)
            assertNull(store.stored)
            // `null` reaches the applier too: "follow system" has to be *applied*, not skipped.
            assertEquals(listOf(tag("pt-BR"), null), applier.applied)
            assertEquals(
                "de",
                preference.current.value.tag
                    .toString(),
            )
            assertEquals(ResolvedLanguage.Source.SystemDegraded, preference.current.value.source)
        }

    @Test
    fun anApplierFailureIsReportedButDoesNotRollBackTheStoredPreference() =
        runTest {
            val store = RecordingLanguageStore()
            val applier = RecordingLanguageApplier(result = AppResult.Failure(LanguageApplierError.UnsupportedApi(33)))
            val preference = preference(store, applier)

            val error = preference.setOverride("de").requireFailure()
            assertTrue("expected UnsupportedApi, got $error", error is LanguageApplierError.UnsupportedApi)

            // The store is the truth: what was persisted survives, and `current` agrees with it,
            // because next launch will resolve from exactly that stored value.
            assertEquals("de", store.stored)
            assertEquals(
                "de",
                preference.current.value.tag
                    .toString(),
            )

            // And a reload proves the two agree rather than merely both being wrong.
            assertEquals("de", preference.load().tag.toString())
        }

    @Test
    fun aStoreThatFailsToWriteChangesNothing() =
        runTest {
            val store = RecordingLanguageStore(failOnWrite = true)
            val applier = RecordingLanguageApplier()
            val preference = preference(store, applier)

            val error = preference.setOverride("de").requireFailure()
            assertTrue("expected StoreWriteFailed, got $error", error is LanguageError.StoreWriteFailed)
            assertNull(store.stored)
            assertTrue("a failed write must not reach the platform", applier.applied.isEmpty())
            assertEquals(
                "en",
                preference.current.value.tag
                    .toString(),
            )
        }

    @Test
    fun loadResolvesTheStoredOverrideAgainstTheInjectedSystemPreferences() =
        runTest {
            val store = RecordingLanguageStore(stored = "DE")
            val preference = preference(store) { listOf("pt-BR") }

            val loaded = preference.load()
            assertEquals("de", loaded.tag.toString())
            assertEquals(ResolvedLanguage.Source.UserOverride, loaded.source)
            assertEquals(loaded, preference.current.value)
        }

    @Test
    fun loadFollowsTheSystemWhenNoOverrideIsStored() =
        runTest {
            val preference = preference(RecordingLanguageStore(stored = null)) { listOf("ja-JP", "pt-BR") }

            val loaded = preference.load()
            assertEquals("pt-BR", loaded.tag.toString())
            assertEquals(ResolvedLanguage.Source.SystemExact, loaded.source)
        }

    @Test
    fun aStoredTagThisBuildNoLongerSupportsIsIgnoredOnLoad() =
        runTest {
            // Left over from a release that shipped Japanese and then dropped it.
            val preference = preference(RecordingLanguageStore(stored = "ja")) { listOf("de") }

            val loaded = preference.load()
            assertEquals("de", loaded.tag.toString())
            assertEquals(ResolvedLanguage.Source.SystemExact, loaded.source)
        }

    @Test
    fun aThrowingStoreReadsAsNoOverrideAndAThrowingCallbackAsNoSystemPreference() =
        runTest {
            val brokenStore = preference(RecordingLanguageStore(stored = "de", failOnRead = true)) { listOf("de") }
            assertEquals("de", brokenStore.load().tag.toString())
            assertEquals(ResolvedLanguage.Source.SystemExact, brokenStore.load().source)

            val brokenCallback =
                preference(RecordingLanguageStore()) {
                    throw IllegalStateException("the host read the OS from a dead Context")
                }
            assertEquals("en", brokenCallback.load().tag.toString())
            assertEquals(ResolvedLanguage.Source.AppDefault, brokenCallback.load().source)
        }

    @Test
    fun theSystemPreferencesCallbackIsConsultedOnEveryResolution() =
        runTest {
            var preferences = listOf("de")
            val preference = preference(RecordingLanguageStore()) { preferences }

            assertEquals("de", preference.load().tag.toString())

            // The user changed the device language; the next resolution must see it without a
            // new preference object (this is what makes "follow the system" observable).
            preferences = listOf("pt-BR")
            assertEquals("pt-BR", preference.load().tag.toString())
            assertEquals(
                "pt-BR",
                preference.current.value.tag
                    .toString(),
            )
        }
}
