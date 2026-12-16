import Foundation

/// Which UI elements make it into an observation when there are more than the budget.
///
/// Browsers put their own UI (tabs, toolbar, bookmarks) first in the accessibility tree, so a
/// plain "first N" cut fills the budget with browser chrome and drops the page itself (seen live
/// with naver.com and a 200-element cap). Here page content gets the budget and the browser UI
/// keeps a small share; within each group the tree (visual) order is kept.
public enum ElementBudget {
    /// One element found while walking the tree.
    public struct Candidate: Equatable, Sendable {
        /// Inside a web page (below an `AXWebArea`).
        public var inWeb: Bool
        public init(inWeb: Bool) { self.inWeb = inWeb }
    }

    /// Indices of `candidates` to keep, ascending (tree order).
    /// - Parameters:
    ///   - max: total budget.
    ///   - chromeShare: elements kept outside the page while there is page content to show.
    public static func select(_ candidates: [Candidate], max: Int, chromeShare: Int = 40) -> [Int] {
        guard candidates.count > max else { return Array(candidates.indices) }
        let web = candidates.indices.filter { candidates[$0].inWeb }
        let other = candidates.indices.filter { !candidates[$0].inWeb }
        guard !web.isEmpty else { return Array(other.prefix(max)) }
        var keepOther = Swift.min(other.count, chromeShare, max)
        let keepWeb = Swift.min(web.count, max - keepOther)
        keepOther = Swift.min(other.count, max - keepWeb) // page shorter than its share: give it back
        return (Array(other.prefix(keepOther)) + Array(web.prefix(keepWeb))).sorted()
    }

    /// A label for a link/button that has none of its own: the text inside it, as browsers
    /// expose a link's words as child static texts. Blank parts are dropped, at most 80 chars.
    public static func derivedLabel(fromTexts texts: [String]) -> String {
        let joined = texts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return joined.count <= 80 ? joined : String(joined.prefix(80)) + "…"
    }

    /// False when `frame` is entirely outside `visible` (scrolled out of view). Elements with no
    /// size (layout groups) count as visible, since their children may still be on screen.
    public static func isOnScreen(_ frame: [Double]?, visible: [Double]?) -> Bool {
        guard let f = frame, let v = visible, f.count == 4, v.count == 4, f[2] > 0, f[3] > 0 else { return true }
        return f[0] < v[0] + v[2] && f[0] + f[2] > v[0] && f[1] < v[1] + v[3] && f[1] + f[3] > v[1]
    }
}
