import Foundation

/// Whether a language renders right-to-left.
///
/// Deliberately **not** a Unicode-property lookup (`CharacterSet`/`ucd` `Bidi_Class` query) and
/// deliberately not CLDR data: for the handful of scripts that matter here, a closed, reviewed list
/// is smaller, cheaper, and — the point — *testable*. A heuristic that consults a property table
/// changes behaviour when the OS ships a new ICU, silently, with no test to notice.
public enum RightToLeft {
    /// Scripts whose default direction is right-to-left.
    ///
    /// An **explicit** script subtag always decides, in both directions: `az-Arab` is RTL and
    /// `fa-Latn` is not, because the tag itself says which script is being written. That is the
    /// only defensible reading — `az` and `fa` are languages, and a language does not have a
    /// direction, a script does.
    private static let rightToLeftScripts: Set<String> = [
        "Arab", // Arabic
        "Hebr", // Hebrew
        "Thaa", // Thaana (Dhivehi)
        "Nkoo", // N'Ko
        "Adlm", // Adlam (Fula)
    ]

    /// Languages whose *default* script is right-to-left.
    ///
    /// Only languages whose modern default script is unambiguously RTL belong here. `az` (Latin
    /// since 1991), `ku` (Latin for Kurmanji) and `pa` (Gurmukhi) are excluded on purpose: they
    /// become RTL only through an explicit `-Arab` script. Adding a language here is a behaviour
    /// change and needs a test case next to the existing ones.
    private static let rightToLeftLanguages: Set<String> = [
        "ar",   // Arabic
        "arc",  // Aramaic
        "ckb",  // Central Kurdish (Sorani)
        "dv",   // Dhivehi
        "fa",   // Persian
        "he",   // Hebrew
        "iw",   // Hebrew, pre-1989 code — still in the wild in stale configs
        "ji",   // Yiddish, pre-1989 code
        "ks",   // Kashmiri
        "nqo",  // N'Ko
        "ps",   // Pashto
        "sd",   // Sindhi
        "syr",  // Syriac
        "ug",   // Uyghur
        "ur",   // Urdu
        "yi",   // Yiddish
    ]

    /// Whether `tag` renders right-to-left.
    ///
    /// - an explicit script decides (`az-Arab` → true, `ar-Latn` → false);
    /// - otherwise the language's default script decides (`ar`, `ar-EG`, `he`, `ur` → true).
    ///
    /// Region never matters.
    public static func isRightToLeft(_ tag: LanguageTag) -> Bool {
        if let script = tag.script {
            return rightToLeftScripts.contains(script)
        }
        return rightToLeftLanguages.contains(tag.language)
    }
}
