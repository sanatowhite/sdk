import AppKitUI
import SwiftUI

/// One rendered line of a legal document.
///
/// The parser is pure and separate from the view because a privacy policy that silently drops its
/// headings (or renders `**bold**` as literal asterisks) is a compliance problem, not a cosmetic one,
/// and it is invisible to a screenshot test that only checks "some text appeared". Android's
/// `MarkdownDocument` makes the same cut with the same two-level subset — no tables, no images, no
/// code blocks, so no WebView or full markdown dependency is pulled in for a legal page.
public enum MarkdownBlock: Equatable, Sendable {
    case heading1(String)
    case heading2(String)
    case paragraph(String)
}

public enum MarkdownParser {
    /// `# ` → heading1, `## ` → heading2, blank lines are dropped, everything else is a paragraph.
    ///
    /// Inline `**bold**` is *not* parsed here: `AttributedString(markdown:)` at render time already
    /// handles inline syntax, and duplicating it in the parser would give two answers to "what does
    /// this line look like".
    public static func blocks(from markdown: String) -> [MarkdownBlock] {
        markdown
            .components(separatedBy: .newlines)
            .compactMap { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { return nil }
                if trimmed.hasPrefix("## ") {
                    return .heading2(String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces))
                }
                if trimmed.hasPrefix("# ") {
                    return .heading1(String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
                }
                return .paragraph(trimmed)
            }
    }
}

/// Renders `MarkdownParser`'s blocks. Stateless: the markdown comes in as a string.
public struct MarkdownDocument: View {
    @Environment(\.appTheme) private var theme

    private let markdown: String

    public init(markdown: String) {
        self.markdown = markdown
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.s.value) {
                ForEach(Array(MarkdownParser.blocks(from: markdown).enumerated()), id: \.offset) { _, block in
                    switch block {
                    case let .heading1(text):
                        Text(text).font(.title2.weight(.semibold))
                    case let .heading2(text):
                        Text(text).font(.title3.weight(.semibold))
                    case let .paragraph(text):
                        Text(Self.inline(text))
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(AppSpacing.m.value)
        }
    }

    /// Inline markdown (bold, code spans) via `AttributedString`; a malformed document falls back to
    /// the raw line rather than rendering nothing.
    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
    }
}

/// A legal document page (privacy policy, terms of service).
///
/// `markdown: nil` renders a state that says the host has not supplied the document. That is
/// deliberate — showing placeholder legalese would be worse than showing nothing, because it looks
/// like a real policy.
public struct LegalDocumentScreen: View {
    private let title: String
    private let markdown: String?
    private let onNavigateBack: () -> Void

    public init(title: String, markdown: String?, onNavigateBack: @escaping () -> Void = {}) {
        self.title = title
        self.markdown = markdown
        self.onNavigateBack = onNavigateBack
    }

    public var body: some View {
        Group {
            if let markdown, !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownDocument(markdown: markdown)
            } else {
                EmptyStateView(
                    title: "Document not provided",
                    message: "This build hasn't been given the \(title.lowercased()) text. See SettingsTexts."
                )
            }
        }
        .navigationTitle(title)
    }
}
