package io.sanato.apptemplate.demo.ui.capabilities

import android.app.Application
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dagger.hilt.android.lifecycle.HiltViewModel
import io.sanato.apptemplate.demo.CapabilityMatrix
import io.sanato.apptemplate.demo.CapabilityMatrixWriter
import io.sanato.apptemplate.demo.CapabilityRow
import io.sanato.apptemplate.demo.CapabilityStatus
import io.sanato.apptemplate.demo.DemoDeps
import io.sanato.apptemplate.demo.runCapabilityProbes
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.time.Instant
import javax.inject.Inject

/** Everything the `Capabilities` tab draws. The screen itself is a pure function of this value. */
data class CapabilitiesUiState(
    val rows: List<CapabilityRow> = emptyList(),
    val running: Boolean = false,
    val expanded: Set<String> = emptySet(),
    val generatedAt: String? = null,
    val matrixPath: String? = null,
) {
    val passCount: Int get() = rows.count { it.status == CapabilityStatus.PASS.label }
    val failCount: Int get() = rows.count { it.status == CapabilityStatus.FAIL.label }
    val skippedCount: Int get() = rows.count { it.status == CapabilityStatus.SKIPPED.label }
    val hasRun: Boolean get() = rows.isNotEmpty()
}

/**
 * Owns the matrix: runs every probe, writes `capability-matrix.json`, and exposes the rows. The
 * screen never touches a module — it renders [state] and calls [runAll] / [toggleRow].
 */
@HiltViewModel
class CapabilitiesViewModel
    @Inject
    constructor(
        private val deps: DemoDeps,
        private val application: Application,
    ) : ViewModel() {
        private val writer =
            CapabilityMatrixWriter(
                filesDir = application.filesDir,
                externalFilesDir = application.getExternalFilesDir(null),
            )

        private val mutableState = MutableStateFlow(CapabilitiesUiState())
        val state: StateFlow<CapabilitiesUiState> = mutableState.asStateFlow()

        fun runAll() {
            if (mutableState.value.running) return
            mutableState.update { it.copy(running = true) }
            viewModelScope.launch {
                val rows = withContext(Dispatchers.Default) { runCapabilityProbes(deps) }
                val generatedAt = Instant.now().toString()
                val matrix = CapabilityMatrix(generatedAt = generatedAt, rows = rows)
                val written = withContext(Dispatchers.IO) { writer.write(matrix) }
                mutableState.update {
                    it.copy(
                        rows = rows,
                        running = false,
                        generatedAt = generatedAt,
                        matrixPath =
                            written
                                .firstOrNull { file ->
                                    file.parentFile == application.getExternalFilesDir(null)
                                }?.absolutePath ?: written.firstOrNull()?.absolutePath,
                    )
                }
            }
        }

        fun toggleRow(id: String) {
            mutableState.update {
                it.copy(expanded = if (id in it.expanded) it.expanded - id else it.expanded + id)
            }
        }
    }
