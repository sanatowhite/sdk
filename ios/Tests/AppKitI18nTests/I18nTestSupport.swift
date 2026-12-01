import AppKitCommon
import AppKitI18n
import XCTest

/// The domain error a fake applier fails with. A real host would use its own type — the module only
/// promises to pass it through unchanged.
enum I18nTestError: Error, Equatable {
    case applyFailed
}

/// A known-good tag, for fixtures. Failing loudly beats a `!` that silently changes what a test
/// asserts when the parser's rules change.
func tag(_ raw: String, file: StaticString = #filePath, line: UInt = #line) -> LanguageTag {
    guard let parsed = LanguageTag(raw: raw) else {
        XCTFail("\"\(raw)\" must parse as a language tag", file: file, line: line)
        return LanguageTag(raw: "und")!
    }
    return parsed
}

/// A store that remembers **every** write, so "nothing was persisted" can be asserted instead of
/// assumed.
final class RecordingLanguageStore: LanguageStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    private var written: [String?] = []
    private var readCount = 0

    init(_ stored: String? = nil) {
        self.stored = stored
    }

    var snapshot: String? {
        lock.locked { stored }
    }

    /// Every value passed to `writeOverride`, in call order (`nil` elements included on purpose).
    var allWrites: [String?] {
        lock.locked { written }
    }

    var reads: Int {
        lock.locked { readCount }
    }

    func readOverride() async -> String? {
        lock.locked {
            readCount += 1
            return stored
        }
    }

    func writeOverride(_ tag: String?) async {
        lock.locked {
            written.append(tag)
            stored = tag
        }
    }
}

/// An applier whose answer is scripted. The last answer repeats forever.
final class RecordingLanguageApplier: LanguageApplier, @unchecked Sendable {
    private let lock = NSLock()
    private var applied: [String?] = []
    private var answers: [AppResult<Void>]

    init(_ answers: [AppResult<Void>] = [.success(())]) {
        self.answers = answers
    }

    var calls: [String?] {
        lock.locked { applied }
    }

    func apply(_ tag: String?) async -> AppResult<Void> {
        lock.locked {
            applied.append(tag)
            if answers.count > 1 { return answers.removeFirst() }
            return answers[0]
        }
    }
}

/// `lock()`/`unlock()` around a non-async body.
///
/// Hand-rolled because `NSLock.lock()` is `NS_SWIFT_UNAVAILABLE_FROM_ASYNC`: calling it directly
/// inside an `async` test double is a warning today and an error in Swift 6.
extension NSLock {
    func locked<R>(_ body: () -> R) -> R {
        lock()
        defer { unlock() }
        return body()
    }
}

/// A persistent subscription for multi-emission assertions.
///
/// A one-shot first element cannot answer "did this **not** emit?", and re-reading `current` would
/// open a fresh stream whose first element is always the current value — a vacuous assertion.
final class StreamProbe<T: Sendable>: @unchecked Sendable {
    private var iterator: AsyncStream<T>.AsyncIterator

    init(_ stream: AsyncStream<T>) {
        iterator = stream.makeAsyncIterator()
    }

    /// Next element, or `nil` when the stream finished **or** the deadline passed.
    func next(timeoutMillis: UInt64 = 3_000) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { [self] in await iterator.next() }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutMillis * 1_000_000)
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? nil
        }
    }
}

/// The first element of a stream, with a deadline: a regression that makes subscribers wait for
/// `load()` must fail the suite, not hang it.
func firstElement<T: Sendable>(
    of stream: AsyncStream<T>,
    timeoutMillis: UInt64 = 3_000
) async -> T? {
    await StreamProbe(stream).next(timeoutMillis: timeoutMillis)
}


/// The system preference list used by the facade tests. Never the real OS list.
func systemPreferences(_ tags: String...) -> @Sendable () -> [String] {
    { tags }
}
