package io.sanato.appkit.integrity

/**
 * One observation that contributed to an [IntegrityReport].
 *
 * [id] is a **stable, closed-vocabulary** identifier (`su_binary`, `maps_frida`, …), not a
 * per-occurrence string: it is what goes into telemetry, and an id that changes shape per device
 * would blow up the cardinality of the dashboard it feeds. The variable part (which path, which
 * property value) lives in [detail], which is for humans and for logs — never for grouping.
 *
 * The full vocabulary is documented in `integritykit/README.md`; [RootDetector] is the only
 * producer of the root ids, [Integrity] adds `signature_*` and `probe_incomplete`.
 */
public data class IntegritySignal(
    val id: String,
    val detail: String,
)
