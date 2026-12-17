import XCTest
@testable import Minis

final class KeywordSnippetUnicodeTests: XCTestCase {
    private func check(_ text: String, _ keywords: [String], _ length: Int, _ expected: String,
                       line: UInt = #line) {
        let result = ChatStore.keywordSnippet(from: text, keywords: keywords, maxLength: length)
        // String equality alone would accept a change in accent normalization.
        XCTAssertEqual(Array(result.utf8), Array(expected.utf8), "Got \(result)", line: line)
    }

    func testCaseExpansionBeforeMatch() {
        // Lowercasing İ adds a combining dot. The old match offset could exceed the original end.
        let prefix = String(repeating: "İ", count: 1_024)
        check(prefix + "X", ["x"], 600, "…" + String(repeating: "İ", count: 300) + "X")
        check("前İabGoXYZ", ["go"], 5, "…abGoX…")
    }

    func testAccentAndEmojiBoundaries() {
        check("xxe\u{301}👩🏽‍💻🇨🇦yy", ["É"], 3, "…xe\u{301}👩🏽‍💻…")
        check("xxe\u{301}👩🏽‍💻🇨🇦yy", ["👩🏽‍💻"], 3, "…e\u{301}👩🏽‍💻🇨🇦…")
        check("xx👩🏽‍💻yy", ["💻"], 1, "…👩🏽‍💻…")
        check("aaébbEcc", ["e"], 3, "…bEc…")
    }

    func testEarliestMatchAndEdges() {
        check("012Ab45abZ", ["z", "", "ab"], 4, "…12Ab…")
        check("Abcdef", ["f", "a"], 3, "Abc…")
        check("abcdeF", ["f"], 3, "…eF")
        check("甲乙丙", ["乙"], 3, "甲乙丙")
    }

    func testFallbackAndEmptyInputs() {
        check("🇨🇦e\u{301}xyz", ["missing"], 2, "🇨🇦e\u{301}")
        check("abc", [], 2, "ab")
        check("abc", [""], 2, "ab")
        check("", ["a"], 3, "")
        check("abc", ["b"], 0, "")
        check("abc", [], -1, "")
    }
}
