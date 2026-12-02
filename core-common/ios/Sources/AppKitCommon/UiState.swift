import Foundation

/// The combined "screen state" of a piece of data plus its loading/error flags.
///
/// **Struct with optional fields, not a sealed enum** — same trade Android's `:core-common`
/// `UiState<T>` made. "Refreshing while showing stale data" is a legitimate combination;
/// modelling it as an enum forces an extra intermediate case, and the state count grows
/// exponentially with each additional flag.
public struct UiState<Data> {
    public var data: Data?
    public var isLoading: Bool
    public var error: (any Error)?

    public init(
        data: Data? = nil,
        isLoading: Bool = false,
        error: (any Error)? = nil
    ) {
        self.data = data
        self.isLoading = isLoading
        self.error = error
    }

    /// Nothing to show, nothing loading, no error — the state that should render the
    /// module's empty view.
    public var isEmpty: Bool {
        !isLoading && error == nil && data == nil
    }

    /// True while a first load is in flight (nothing to show yet).
    public var isInitialLoading: Bool {
        isLoading && data == nil
    }

    /// Loading, but with previous data still on screen — render it as a refresh indicator,
    /// not as a full-screen spinner.
    public var isRefreshing: Bool {
        isLoading && data != nil
    }
}

extension UiState {
    /// Starts (or restarts) a load, optionally keeping the previous value visible.
    public static func loading(previous: Data? = nil) -> UiState<Data> {
        UiState(data: previous, isLoading: true)
    }

    public static func success(_ data: Data) -> UiState<Data> {
        UiState(data: data)
    }

    public static func failure(
        _ error: any Error,
        previous: Data? = nil
    ) -> UiState<Data> {
        UiState(data: previous, error: error)
    }
}

extension UiState: Equatable where Data: Equatable {
    public static func == (lhs: UiState<Data>, rhs: UiState<Data>) -> Bool {
        // Errors are deliberately compared by presence, not by value: `any Error` is not
        // `Equatable`, and "same error or not" is never what a UI test wants to assert.
        lhs.data == rhs.data
            && lhs.isLoading == rhs.isLoading
            && (lhs.error == nil) == (rhs.error == nil)
    }
}
