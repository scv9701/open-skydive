import XCTest
@testable import SkydiveKit

final class ElementBudgetTests: XCTestCase {
    typealias C = ElementBudget.Candidate

    func testUnderBudgetKeepsEverything() {
        let c = [C(inWeb: false), C(inWeb: true)]
        XCTAssertEqual(ElementBudget.select(c, max: 5), [0, 1])
    }

    func testPageGetsTheBudgetOverBrowserChrome() {
        // 100 toolbar/tab elements first, then 300 page elements (the naver.com case).
        let c = Array(repeating: C(inWeb: false), count: 100) + Array(repeating: C(inWeb: true), count: 300)
        let kept = ElementBudget.select(c, max: 200, chromeShare: 40)
        XCTAssertEqual(kept.count, 200)
        XCTAssertEqual(kept.filter { $0 < 100 }.count, 40)          // browser UI capped
        XCTAssertEqual(kept.filter { $0 >= 100 }.first, 100)        // page from its top
        XCTAssertEqual(kept, kept.sorted())                         // tree order kept
    }

    func testShortPageLeavesRoomForChrome() {
        let c = Array(repeating: C(inWeb: false), count: 100) + Array(repeating: C(inWeb: true), count: 10)
        let kept = ElementBudget.select(c, max: 60, chromeShare: 20)
        XCTAssertEqual(kept.count, 60)
        XCTAssertEqual(kept.filter { $0 >= 100 }.count, 10)
    }

    func testNoWebContentIsPlainPrefix() {
        let c = Array(repeating: C(inWeb: false), count: 10)
        XCTAssertEqual(ElementBudget.select(c, max: 3), [0, 1, 2])
    }

    func testDerivedLabel() {
        XCTAssertEqual(ElementBudget.derivedLabel(fromTexts: [" 뉴스 ", "", "\n"]), "뉴스")
        XCTAssertEqual(ElementBudget.derivedLabel(fromTexts: ["a", "b"]), "a b")
        XCTAssertEqual(ElementBudget.derivedLabel(fromTexts: [String(repeating: "x", count: 100)]).count, 81)
    }

    func testOnScreen() {
        let window: [Double] = [0, 0, 1000, 800]
        XCTAssertTrue(ElementBudget.isOnScreen([10, 10, 50, 20], visible: window))
        XCTAssertFalse(ElementBudget.isOnScreen([10, 2000, 50, 20], visible: window)) // scrolled below
        XCTAssertTrue(ElementBudget.isOnScreen([10, 2000, 0, 0], visible: window))    // zero-size group
        XCTAssertTrue(ElementBudget.isOnScreen(nil, visible: window))
        XCTAssertTrue(ElementBudget.isOnScreen([990, 790, 50, 50], visible: window))  // partly visible
    }
}
