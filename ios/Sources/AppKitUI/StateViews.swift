import AppKitCommon
import SwiftUI

/// Which of the four standard presentations a `UiState` maps to.
///
/// Kept as a pure function on purpose: choosing between "spinner / empty / error / content"
/// is the one piece of a state screen that is worth unit-testing, and it cannot be tested
/// through SwiftUI view introspection. Mirrors Android `:core-ui`'s state components, which
/// make the same decision inline in Compose and therefore have to be tested with screenshot
/// tests instead.
public enum StatePresentation: Equatable {
    /// First load, nothing to show yet.
    case loading
    /// Loaded, nothing there.
    case empty
    /// Failed with nothing to fall back to.
    case error
    /// Show the data. `isRefreshing` tells the view to overlay a small indicator instead of
    /// replacing the content with a spinner.
    case content(isRefreshing: Bool)

    public static func mode<Data>(for state: UiState<Data>) -> StatePresentation {
        if state.isLoading && state.data == nil { return .loading }
        if state.error != nil && state.data == nil { return .error }
        if state.data == nil { return .empty }
        return .content(isRefreshing: state.isLoading)
    }
}

// MARK: - Standard state views

public struct LoadingStateView: View {
    private let message: String?

    public init(message: String? = nil) {
        self.message = message
    }

    public var body: some View {
        VStack(spacing: AppSpacing.m.value) {
            ProgressView()
            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(AppSpacing.l.value)
    }
}

public struct EmptyStateView: View {
    private let title: String
    private let message: String?

    public init(title: String, message: String? = nil) {
        self.title = title
        self.message = message
    }

    public var body: some View {
        VStack(spacing: AppSpacing.s.value) {
            Text(title)
                .font(.headline)
            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(AppSpacing.l.value)
    }
}

public struct ErrorStateView: View {
    @Environment(\.appTheme) private var theme

    private let message: String
    private let retry: (() -> Void)?

    public init(message: String, retry: (() -> Void)? = nil) {
        self.message = message
        self.retry = retry
    }

    public var body: some View {
        VStack(spacing: AppSpacing.m.value) {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(theme.danger)
                .multilineTextAlignment(.center)
            if let retry {
                Button("Retry", action: retry)
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(AppSpacing.l.value)
    }
}

/// Renders the right standard view for a `UiState`, or `content` when there is data.
///
/// `Data` is intentionally *not* passed to `content` as a non-optional: the caller already
/// owns the state and reads `state.data` itself, which keeps this generic over anything
/// (a value, an array, a view model) without an extra closure signature.
public struct StateContent<Content: View>: View {
    // Flattened to primitives instead of storing a `UiState<Any>`: boxing the payload would
    // allocate on every render for no benefit, since this view never reads the value — the
    // caller does.
    private let state: UiState<Bool>
    private let emptyTitle: String
    private let emptyMessage: String?
    private let onRetry: (() -> Void)?
    private let content: () -> Content

    public init<Data>(
        state: UiState<Data>,
        emptyTitle: String = "Nothing here yet",
        emptyMessage: String? = nil,
        onRetry: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.state = UiState<Bool>(
            data: state.data.map { _ in true },
            isLoading: state.isLoading,
            error: state.error
        )
        self.emptyTitle = emptyTitle
        self.emptyMessage = emptyMessage
        self.onRetry = onRetry
        self.content = content
    }

    public var body: some View {
        switch StatePresentation.mode(for: state) {
        case .loading:
            LoadingStateView()
        case .empty:
            EmptyStateView(title: emptyTitle, message: emptyMessage)
        case .error:
            ErrorStateView(
                message: state.error?.localizedDescription ?? "Something went wrong",
                retry: onRetry
            )
        case let .content(isRefreshing):
            content()
                .overlay(alignment: .top) {
                    if isRefreshing {
                        ProgressView().padding(AppSpacing.s.value)
                    }
                }
        }
    }
}
