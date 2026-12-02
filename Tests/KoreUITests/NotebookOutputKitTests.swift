import Foundation
import Testing

@testable import KoreUI
@testable import src

/// The readings behind a notebook's outputs (design §2): which MIME type shows, terminal text as
/// a terminal leaves it, traceback colours, a DataFrame's HTML as rows, LaTeX as styled runs.
@Suite("Notebook outputs: what each shows")
struct NotebookOutputKitTests {
    // MARK: MIME

    @Test func theRichestTypeShowsInJupytersOrder() {
        let png = Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()
        func pick(_ items: [String: String]) -> NotebookRich { NotebookRich.pick { items[$0] } }
        #expect(pick(["image/png": png, "text/plain": "<Figure>"]) == .image(Data([0x89, 0x50, 0x4E, 0x47])))
        #expect(pick(["image/svg+xml": "<svg/>", "text/plain": "x"]) == .svg("<svg/>"))
        #expect(pick(["text/markdown": "**b**", "text/plain": "b"]) == .markdown("**b**"))
        #expect(pick(["text/latex": "$x^2$", "text/plain": "x"]) == .latex("$x^2$"))
        #expect(pick(["text/plain": "np.float64(1284302.5)\n"]) == .text("np.float64(1284302.5)"))
        #expect(pick([:]) == .nothing)
        // HTML that isn't a table falls back to its plain text.
        #expect(pick(["text/html": "<b>hi</b>", "text/plain": "hi there"]) == .html("<b>hi</b>", plain: "hi there"))
        #expect(pick(["text/html": "<b>hi</b>"]) == .html("<b>hi</b>", plain: "hi"))
    }

    // MARK: Terminal text

    @Test(arguments: [
        ("a\rb", "b"),
        ("Backtest:  10%\rBacktest:  62%", "Backtest:  62%"),
        ("abc\u{8}d", "abd"),
        ("one\ntwo\rTWO", "one\nTWO"),
        ("long line\rshort", "shortline"),
        ("plain", "plain"),
    ])
    func carriageReturnsRedrawTheLine(_ raw: String, _ shown: String) {
        #expect(NotebookTerminal.settled(raw) == shown)
    }

    @Test func aLongOutputShowsItsFirstLinesAndTheCount() {
        let text = (1...100).map(String.init).joined(separator: "\n")
        let head = NotebookTerminal.head(text, lines: 30)
        #expect(head?.total == 100)
        #expect(head?.shown.split(separator: "\n").count == 30)
        #expect(head?.shown.hasSuffix("30") == true)
        #expect(NotebookTerminal.head("a\nb", lines: 30) == nil)
        #expect(NotebookTerminal.head((1...30).map(String.init).joined(separator: "\n"), lines: 30) == nil)
    }

    // MARK: ANSI

    @Test func tracebackColoursBecomeKoresTones() {
        let runs = NotebookANSI.runs("\u{1B}[0;31mKeyError\u{1B}[0m Traceback\n\u{1B}[0;32mCell In[8], line 1\u{1B}[0m\n\u{1B}[1;33m----> 1\u{1B}[39m x")
        #expect(runs.first == .init(text: "KeyError", tone: .red, bold: false))
        #expect(runs.contains(.init(text: "Cell In[8], line 1", tone: .green, bold: false)))
        #expect(runs.contains { $0.text == "----> 1" && $0.tone == .yellow && $0.bold })
        #expect(NotebookANSI.stripped("\u{1B}[36mcyan\u{1B}[0m and \u{1B}[38;5;9mred\u{1B}[0m") == "cyan and red")
        #expect(NotebookANSI.runs("\u{1B}[38;5;12mblue").first?.tone == .blue)
        #expect(NotebookANSI.runs("\u{1B}[38;2;250;80;80mrgb").first?.tone == .red)
        // Escapes that aren't colours go.
        #expect(NotebookANSI.stripped("a\u{1B}[2Kb") == "ab")
    }

    // MARK: Tables

    static let describe = """
    <div><style scoped>.dataframe tbody tr th { vertical-align: top; }</style>
    <table border="1" class="dataframe">
      <thead>
        <tr style="text-align: right;"><th></th><th>units</th><th>price</th></tr>
      </thead>
      <tbody>
        <tr><th>count</th><td>8,412</td><td>8,412</td></tr>
        <tr><th>mean</th><td>3.18</td><td>48.02</td></tr>
      </tbody>
    </table>
    <p>2 rows &times; 2 columns</p></div>
    """

    @Test func aDataFramesHTMLReadsAsRows() throws {
        let table = try #require(NotebookTable.parse(Self.describe))
        #expect(table.head.map { $0.map(\.text) } == [["", "units", "price"]])
        #expect(table.rows.map { $0.map(\.text) } == [["count", "8,412", "8,412"], ["mean", "3.18", "48.02"]])
        #expect(table.rows[0][0].header && !table.rows[0][1].header)
        #expect(table.note == "2 rows × 2 columns")
        #expect(table.tsv == "\tunits\tprice\ncount\t8,412\t8,412\nmean\t3.18\t48.02")
        #expect(table.csv == ",units,price\ncount,\"8,412\",\"8,412\"\nmean,3.18,48.02\n")
    }

    @Test func pandasTwoHeaderRowsFoldIntoOneForTheGrid() throws {
        let html = """
        <table><thead><tr><th></th><th>revenue</th></tr><tr><th>date</th><th></th></tr></thead>
        <tbody><tr><th>2026-01-04</th><td>21,340.50</td></tr></tbody></table>
        """
        let table = try #require(NotebookTable.parse(html))
        #expect(table.head.count == 2)
        #expect(table.csv.hasPrefix("date,revenue\n"))
    }

    @Test func aStyledReportOrNestedTablesIsntAFrame() {
        #expect(NotebookTable.parse("<h1>Report</h1><p>" + String(repeating: "words ", count: 30) + "</p><table><tr><td>1</td></tr></table>") == nil)
        #expect(NotebookTable.parse("<table><tr><td><table><tr><td>1</td></tr></table></td></tr></table>") == nil)
        #expect(NotebookTable.parse("<b>no table</b>") == nil)
    }

    @Test func colspanKeepsColumnsInLine() throws {
        let table = try #require(NotebookTable.parse("<table><tr><th colspan=\"2\">a</th><th>b</th></tr><tr><td>1</td><td>2</td><td>3</td></tr></table>"))
        #expect(table.head[0].count == 3)
        #expect(table.rows[0].count == 3)
    }

    @Test func entitiesDecode() {
        #expect(NotebookTable.decode("a &lt; b &amp;&amp; c &#8805; d&nbsp;e") == "a < b && c ≥ d e")
    }

    // MARK: LaTeX

    @Test func aFormulaReadsAsStyledRuns() {
        let runs = NotebookLaTeX.runs(#"$\hat{y}_t = \alpha y_t + (1-\alpha)\hat{y}_{t-1}$"#)
        let text = runs.map(\.text).joined()
        #expect(text == "y\u{302}t = αyt + (1\u{2212}α)y\u{302}t\u{2212}1")
        #expect(runs.first == .init(text: "y\u{302}", italic: true, shift: .none))
        #expect(runs.contains(.init(text: "t", italic: true, shift: .down)))
        #expect(runs.contains { $0.shift == .down && $0.text.contains("\u{2212}1") })
    }

    @Test func fractionsRootsTextAndPowers() {
        #expect(NotebookLaTeX.runs(#"\frac{a+b}{2}"#).map(\.text).joined() == "(a + b)/2")
        #expect(NotebookLaTeX.runs(#"\sqrt{x}"#).map(\.text).joined() == "√(x)")
        #expect(NotebookLaTeX.runs(#"x^2"#).last == .init(text: "2", italic: false, shift: .up))
        let text = NotebookLaTeX.runs(#"\text{MAPE} \leq 5\%"#)
        #expect(text.first?.text.hasPrefix("MAPE") == true && text.first?.italic == false)
        #expect(text.map(\.text).joined() == "MAPE ≤ 5%")
        #expect(NotebookLaTeX.runs(#"\mathbb{R}"#).map(\.text).joined() == "ℝ")
    }
}
