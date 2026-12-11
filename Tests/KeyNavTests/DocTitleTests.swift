import XCTest
@testable import KeyNav

final class DocTitleTests: XCTestCase {
    func testCleanStripsThinkBlockQuotesLabelAndPeriod() {
        XCTAssertEqual(DocTitle.clean("<think>\n\n</think>\n\n\"Quarterly budget plan.\""), "Quarterly budget plan")
        XCTAssertEqual(DocTitle.clean("Title: Release notes for KeyNav\nExtra line"), "Release notes for KeyNav")
        XCTAssertEqual(DocTitle.clean("标题：《周末计划》。"), "周末计划")
    }

    func testCleanCapsLength() {
        XCTAssertEqual(DocTitle.clean(String(repeating: "a", count: 100)).count, 60)
    }

    func testFallbackUsesFirstLine() {
        XCTAssertEqual(DocTitle.fallback("  Hello team\nsecond line"), "Hello team")
        XCTAssertEqual(DocTitle.fallback(String(repeating: "b", count: 50)), String(repeating: "b", count: 40) + "…")
        XCTAssertEqual(DocTitle.fallback(""), "Writing Pad note")
    }
}
