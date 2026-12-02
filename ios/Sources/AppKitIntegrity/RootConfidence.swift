import Foundation

/// How many independent jailbreak indicators were found.
///
/// Deliberately *not* a boolean: on iOS every jailbreak check is a heuristic (Dopamine/palera1n
/// class jailbreaks hide paths and rewrite `_dyld` on demand), so the honest output is a grade, and
/// the grade decides how much the host should care. The mapping lives in `JailbreakEvaluator`.
public enum RootConfidence: String, CaseIterable, Sendable {
    /// No indicator fired. **Not** "the device is clean" — it means "nothing I look at was visible".
    case none
    /// Something is off, but it is the kind of evidence a benign environment can also produce.
    case suspicious
    /// Evidence that cannot exist in an unmodified sandbox: injected code in this process, a
    /// successful `fork()`, or a writable system directory.
    case strong
}
