import AppKitCommon
import AppKitUI
import SwiftUI

/// `AppKitUI`'s state views, laid out so a screenshot proves all four render.
struct StatesDemo: View {
    private let theme = AppTheme()

    var body: some View {
        ScrollView {
            VStack(spacing: AppSpacing.l.value) {
                StateContent(
                    state: UiState<String>(isLoading: true),
                    emptyTitle: "Nothing yet"
                ) {
                    Text("unreachable while loading")
                }
                .frame(height: 120)

                StateContent(
                    state: UiState<String>(data: "loaded payload"),
                    emptyTitle: "Nothing yet"
                ) {
                    Label("Content rendered", systemImage: "checkmark.seal")
                }
                .frame(height: 120)

                StateContent(
                    state: UiState<String>(),
                    emptyTitle: "No documents",
                    emptyMessage: "Scan a document to see it here."
                ) {
                    EmptyView()
                }
                .frame(height: 120)

                StateContent(
                    state: UiState<String>(data: "stale", error: DemoError.offline),
                    emptyTitle: "No documents",
                    onRetry: {}
                ) {
                    Text("stale content")
                }
                .frame(height: 120)

                VStack(alignment: .leading, spacing: 6) {
                    Text("AppResult").font(.headline)
                    Text(describe(AppResult<Int>.success(21).map { "mapped → \($0 * 2)" }))
                    Text(describe(AppResult<Int>.failure(DemoError.offline).map { "\($0)" }))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(theme.surface, in: RoundedRectangle(cornerRadius: theme.cornerRadius))
            }
            .padding()
        }
        .navigationTitle("Core UI")
    }

    private func describe(_ result: AppResult<String>) -> String {
        switch result {
        case let .success(value): return "success: \(value)"
        case let .failure(error): return "failure: \(error)"
        }
    }
}

private enum DemoError: Error, CustomStringConvertible {
    case offline

    var description: String { "offline (demo)" }
}
