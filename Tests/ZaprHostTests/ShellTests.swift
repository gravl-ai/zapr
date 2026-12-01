import XCTest
@testable import ZaprHost

final class ShellTests: XCTestCase {
    func testSplitKeepsEscapedSpaces() {
        XCTAssertEqual(Shell.split(#"swift-frontend -c Compiling\ A.swift "two words" 'it''s' plain"#),
                       ["swift-frontend", "-c", "Compiling A.swift", "two words", "its", "plain"])
    }

    func testSplitKeepsEmptyQuotedWord() {
        XCTAssertEqual(Shell.split(#"a "" b"#), ["a", "", "b"])
    }

    func testDurationFormat() {
        XCTAssertEqual(0.0421.asDuration, "42ms")
        XCTAssertEqual(1.239.asDuration, "1.24s")
    }
}
