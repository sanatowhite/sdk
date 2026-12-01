import XCTest
@testable import FeatureSettings

/// Legal-document rendering. A privacy policy that silently drops headings, or renders `**bold**` as
/// literal asterisks, is a compliance problem a screenshot test cannot see.
final class MarkdownDocumentTests: XCTestCase {
    func testHeadingsAndParagraphsAreClassified() {
        let blocks = MarkdownParser.blocks(
            from: """
            # Privacy policy
            Last updated 2026-01-01.

            ## What we collect
            Nothing at all.
            """
        )
        XCTAssertEqual(blocks, [
            .heading1("Privacy policy"),
            .paragraph("Last updated 2026-01-01."),
            .heading2("What we collect"),
            .paragraph("Nothing at all."),
        ])
    }

    func testBlankLinesProduceNoBlocks() {
        XCTAssertEqual(MarkdownParser.blocks(from: "\n\n   \n\n"), [])
    }

    func testHeadingWithoutATrailingSpaceIsAParagraph() {
        // `#Privacy` is not a heading in markdown either; treating it as one would silently swallow
        // the leading character of a legitimate paragraph.
        XCTAssertEqual(MarkdownParser.blocks(from: "#Privacy"), [.paragraph("#Privacy")])
    }

    func testDeeperHeadingsKeepTheirExtraHashes() {
        // This module renders two levels only; `### ` stays visible as text rather than being
        // mistaken for a `## ` heading (which would strip one `#` and hide the rest).
        XCTAssertEqual(MarkdownParser.blocks(from: "### Deep"), [.paragraph("### Deep")])
    }

    func testInlineBoldIsRenderedByAttributedStringNotByTheParser() {
        let attributed = MarkdownDocument.inline("This is **important**.")
        XCTAssertEqual(String(attributed.characters), "This is important.")
        // The parser must leave the syntax intact — inline styling is the renderer's job.
        XCTAssertEqual(MarkdownParser.blocks(from: "This is **important**."), [.paragraph("This is **important**.")])
    }

    func testMalformedInlineMarkdownFallsBackToPlainText() {
        let attributed = MarkdownDocument.inline("**unterminated")
        XCTAssertFalse(String(attributed.characters).isEmpty, "a broken document must still render something")
    }

    func testLineEndingsOtherThanNewlineAreTolerated() {
        XCTAssertEqual(
            MarkdownParser.blocks(from: "# Title\r\nBody"),
            [.heading1("Title"), .paragraph("Body")]
        )
    }
}
