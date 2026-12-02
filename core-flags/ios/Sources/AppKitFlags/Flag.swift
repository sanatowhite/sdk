import Foundation

/// The untyped value a flag layer carries.
///
/// Deliberately three cases and no more: a feature-flag backend speaks booleans, integers and
/// strings, and **every other shape is the host's problem**. Enums are transported as their
/// `String` raw value (see `Flag.enumFlag`), which is what makes an unknown raw value a
/// *value-level* mismatch rather than a decoding failure — the layer is well-formed, this build
/// simply does not know that case yet.
///
/// Do not add `.json` / `.double` / `.array` "just in case": every layer (source, cache, override)
/// and every platform would have to agree on their encoding, and the Android side only promises
/// these three. A host that needs a structured value puts JSON in `.string`.
public enum FlagValue: Equatable, Hashable, Sendable {
    case bool(Bool)
    case int(Int)
    case string(String)

    /// The payload type's name, used in diagnostics only (`FlagDiagnostic.expected`).
    public var typeName: String {
        switch self {
        case .bool: return "Bool"
        case .int: return "Int"
        case .string: return "String"
        }
    }
}

/// What one layer's raw value meant for one typed flag.
///
/// Three outcomes rather than `T?` because "the layer spoke the wrong language" and "the layer
/// spoke the right language but said something this build does not understand" have **different
/// fall-through rules**:
///
/// - `wrongType` → keep looking at the next layer (see `Flags.value(_:)`);
/// - `unmatchedValue` → stop and use the flag's default (an unknown enum case must not be
///   replaced by a stale cached value from an older build).
///
/// Collapsing them into `nil` would silently pick one of those two policies for both cases.
enum FlagDecoding<T> {
    case value(T)
    case wrongType
    case unmatchedValue
}

/// A declared feature flag: an id, a default, and the typed decoder that turns a layer's
/// `FlagValue` into `T`.
///
/// Flags are **values the host declares**, not entries in a global mutable registry:
///
/// ```swift
/// enum AppFlags {
///     static let newOnboarding = boolFlag("new_onboarding", defaultValue: false, description: "…")
/// }
/// ```
///
/// This is the whole reason `Flags` holds no `Flag` objects — only ids and raw values. There is no
/// `Flags.register(_:)` and there must never be one: a registry makes flag lifetime equal process
/// lifetime, and a flag that outlives the code reading it is how "the flag was removed but still
/// resolves to the old remote value" happens.
///
/// `description` is the flag's **human label** ("What this flag controls"), which is why this type
/// does not and must not conform to `CustomStringConvertible`: that protocol's requirement has the
/// same name, and conforming would make string interpolation print the label instead of the id.
public struct Flag<T> {
    /// The key every layer is looked up by. Stable forever — renaming it orphans the remote value
    /// and every cached entry. Use `snake_case` like the backend does.
    public let id: String

    /// The value used when no layer has a usable entry. **Never** `nil`: a flag with no floor is a
    /// flag whose read can fail, and `Flags.value(_:)` is deliberately infallible.
    public let defaultValue: T

    /// Human-readable intent of the flag, for a debug screen. Not part of the key.
    public let description: String

    /// Human-readable type, used in `FlagDiagnostic.expected` ("Bool" / "Int" / "String" / the
    /// enum type's name).
    let typeName: String

    /// Pure, total, never-throwing decoder. Total because a lookup must never trap on input the
    /// server controls.
    let decode: (FlagValue) -> FlagDecoding<T>

    init(
        id: String,
        defaultValue: T,
        description: String,
        typeName: String,
        decode: @escaping (FlagValue) -> FlagDecoding<T>
    ) {
        self.id = id
        self.defaultValue = defaultValue
        self.description = description
        self.typeName = typeName
        self.decode = decode
    }
}

// The typed factories are top-level functions, not `static` members of `Flag`, for two reasons:
// a `static` member of a generic type cannot be called without already knowing `T` (so
// `Flag.bool(…)` does not type-check — only `Flag<Bool>.bool(…)` does, which is noise the caller
// should never write), and the names then match Android's factory surface literally:
// `boolFlag(…)` / `intFlag(…)` / `stringFlag(…)` / `enumFlag(…)`.
//
// The initializer above stays `internal` on purpose: a factory is the only way to build a `Flag`,
// which is what guarantees `decode` always matches `T`. A public memberwise init would let a host
// pair `Flag<Bool>` with a string decoder and silently break precedence.

/// A boolean flag. A layer holding `.int` / `.string` for this id is a **type mismatch**
/// (diagnosed, then ignored) — it is never coerced (`"true"` is not `true`, `1` is not `true`).
public func boolFlag(
    _ id: String,
    defaultValue: Bool = false,
    description: String
) -> Flag<Bool> {
    Flag<Bool>(
        id: id,
        defaultValue: defaultValue,
        description: description,
        typeName: "Bool"
    ) { raw in
        if case let .bool(value) = raw { return .value(value) }
        return .wrongType
    }
}

/// An integer flag. There is no `.double`: send the integral value, or use a string flag.
public func intFlag(
    _ id: String,
    defaultValue: Int = 0,
    description: String
) -> Flag<Int> {
    Flag<Int>(
        id: id,
        defaultValue: defaultValue,
        description: description,
        typeName: "Int"
    ) { raw in
        if case let .int(value) = raw { return .value(value) }
        return .wrongType
    }
}

/// A string flag. Any string is valid — an empty string is a value, not "absent".
public func stringFlag(
    _ id: String,
    defaultValue: String = "",
    description: String
) -> Flag<String> {
    Flag<String>(
        id: id,
        defaultValue: defaultValue,
        description: description,
        typeName: "String"
    ) { raw in
        if case let .string(value) = raw { return .value(value) }
        return .wrongType
    }
}

/// A flag whose payload is an enum encoded as its `String` raw value.
///
/// Two invariants, both tested:
///
/// 1. **An unknown raw value falls back to `defaultValue`** — it never throws, never traps and
///    never produces `nil`. A server that ships a case this build has not heard of (an older app, a
///    rolled-back release) is a normal Tuesday, not a crash.
/// 2. An unknown raw value does **not** continue to the next layer: the id is known and the layer
///    answered on purpose, so the app-version-correct answer is the default rather than a cached
///    value from a different build.
///
/// A payload of the wrong `FlagValue` case (e.g. `.int`) *is* a type mismatch and does fall through
/// — see `Flags.value(_:)`.
///
/// The enum must be `RawRepresentable` with a `String` raw value; `Int`-raw enums are not supported
/// on purpose (positional raw values are not stable enough to be a wire format).
public func enumFlag<E: RawRepresentable>(
    _ id: String,
    defaultValue: E,
    description: String
) -> Flag<E> where E.RawValue == String {
    Flag<E>(
        id: id,
        defaultValue: defaultValue,
        description: description,
        typeName: String(describing: E.self)
    ) { raw in
        guard case let .string(value) = raw else { return .wrongType }
        guard let decoded = E(rawValue: value) else { return .unmatchedValue }
        return .value(decoded)
    }
}
