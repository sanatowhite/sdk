package io.sanato.appkit.integrity

/**
 * How much the collected signals say about root.
 *
 * Three values, no "unknown" — deliberately, and it is not a contradiction of the module's
 * "unknown is not trust" rule. [None] means **no signal fired**, it does not mean "verified
 * unrooted": there is no API on Android that could certify that, and a device running Shamiko
 * looks exactly like a stock device from inside an app. What keeps the "could not probe" case from
 * masquerading as a clean one is that an unreadable prober produces a signal of its own
 * (`probe_incomplete`, see [IntegritySignal]) — an unreadable source is never silently dropped.
 */
public enum class RootConfidence {
    /** No signal fired. Not a certificate of cleanliness — see this enum's own documentation. */
    None,

    /** Something a rooted device would produce, with a benign explanation left open, or hideable. */
    Suspicious,

    /** Something a stock retail device cannot show, or foreign code inside our own process. */
    Strong,
}
