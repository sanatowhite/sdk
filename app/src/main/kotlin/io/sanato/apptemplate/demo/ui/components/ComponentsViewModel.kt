package io.sanato.apptemplate.demo.ui.components

import androidx.lifecycle.ViewModel
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import javax.inject.Inject

/** `:core-ui`'s surface: which theme the demo is drawing, and whether dark/light was toggled. */
data class ComponentsUiState(
    val darkTheme: Boolean = false,
    val toggles: Int = 0,
    val stateViews: List<String> = listOf("loading", "empty", "error", "content"),
)

@HiltViewModel
class ComponentsViewModel
    @Inject
    constructor() : ViewModel() {
        private val mutableState = MutableStateFlow(ComponentsUiState())
        val state: StateFlow<ComponentsUiState> = mutableState.asStateFlow()

        private var adoptedSystemTheme = false

        /**
         * The demo opens in whatever the device is using, but only once: after the first toggle the
         * user's choice wins, which is what makes "toggle dark/light" observable in a screenshot.
         */
        fun adoptSystemTheme(systemDark: Boolean) {
            if (adoptedSystemTheme) return
            adoptedSystemTheme = true
            mutableState.update { it.copy(darkTheme = systemDark) }
        }

        fun toggleTheme() {
            mutableState.update { it.copy(darkTheme = !it.darkTheme, toggles = it.toggles + 1) }
        }
    }
