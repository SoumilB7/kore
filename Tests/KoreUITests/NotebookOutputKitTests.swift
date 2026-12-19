import AppKit
import CoreGraphics
import Foundation
import Testing
import UniformTypeIdentifiers

@testable import KoreUI
@testable import src

@Suite("Notebook outputs: what each shows")
struct NotebookOutputKitTests {
    @Test func theRichestTypeShowsInJupytersOrder() {
        let png = Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()
        func pick(_ items: [String: String]) -> NotebookRich { NotebookRich.pick { items[$0] } }
        #expect(pick(["image/png": png, "text/plain": "<Figure>"]) == .image(Data([0x89, 0x50, 0x4E, 0x47])))
        #expect(pick(["image/svg+xml": "<svg/>", "text/plain": "x"]) == .svg("<svg/>"))
        #expect(pick(["text/markdown": "**b**", "text/plain": "b"]) == .markdown("**b**"))
        #expect(pick(["text/latex": "$x^2$", "text/plain": "x"]) == .latex("$x^2$"))
        #expect(pick(["text/plain": "np.float64(1284302.5)\n"]) == .text("np.float64(1284302.5)"))
        #expect(pick([:]) == .nothing)
        #expect(pick(["text/html": "<b>hi</b>", "text/plain": "hi there"]) == .html("<b>hi</b>", plain: "hi there"))
        #expect(pick(["text/html": "<b>hi</b>"]) == .html("<b>hi</b>", plain: "hi"))
    }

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

    @Test func anOutputWithOnlyJSONVegaLiteOrPDFStillShowsSomething() throws {
        let json = MimeBundle(["application/json": .object(["a": .int(1)])])
        guard case .text(let shown) = NotebookRich.pick(json) else { Issue.record("JSON showed nothing"); return }
        #expect(shown.contains("\"a\"") && shown.contains("1"))
        let vega = MimeBundle(["application/vnd.vegalite.v5+json": .object(["mark": .string("bar")])])
        guard case .text(let spec) = NotebookRich.pick(vega) else { Issue.record("Vega-Lite showed nothing"); return }
        #expect(spec.contains("\"mark\"") && spec.contains("\"bar\""))
        let page = try #require(Self.pdf())
        #expect(NotebookRich.pick(MimeBundle(["application/pdf": .string(page.base64EncodedString())])) == .image(page))
        #expect(NotebookPicture.decode(page, side: 64) != nil)
        #expect(NotebookRich.pick(MimeBundle(["application/x-odd": .string("?")])) == .text(NotebookRich.noRenderer + "application/x-odd"))
        #expect(NotebookRich.pick(MimeBundle(["text/plain": .string("plain"), "application/json": .object([:])])) == .text("plain"))
        #expect(NotebookRich.pick(MimeBundle([:])) == .nothing)
    }

    @Test func aPictureOutputIsSavedAndCopiedAsItsOwnType() throws {
        let page = try #require(Self.pdf())
        #expect(NotebookScratch.type(page) == .pdf && NotebookScratch.ext(page) == "pdf")
        let png = try #require(Self.bitmap(.png))
        #expect(NotebookScratch.type(png) == .png && NotebookScratch.ext(png) == "png")
        let jpeg = try #require(Self.bitmap(.jpeg))
        #expect(NotebookScratch.type(jpeg) == .jpeg && NotebookScratch.ext(jpeg) == "jpeg")
        #expect(NotebookScratch.type(Data("not a picture".utf8)) == nil)
    }

    static func bitmap(_ type: NSBitmapImageRep.FileType) -> Data? {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        return rep?.representation(using: type, properties: [:])
    }

    static func pdf() -> Data? {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 72, height: 72)
        guard let consumer = CGDataConsumer(data: data as CFMutableData), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(box)
        context.endPDFPage()
        context.closePDF()
        return data as Data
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

    @Test func tracebackColoursBecomeKoresTones() {
        let runs = NotebookANSI.runs("\u{1B}[0;31mKeyError\u{1B}[0m Traceback\n\u{1B}[0;32mCell In[8], line 1\u{1B}[0m\n\u{1B}[1;33m----> 1\u{1B}[39m x")
        #expect(runs.first == .init(text: "KeyError", tone: .red, bold: false))
        #expect(runs.contains(.init(text: "Cell In[8], line 1", tone: .green, bold: false)))
        #expect(runs.contains { $0.text == "----> 1" && $0.tone == .yellow && $0.bold })
        #expect(NotebookANSI.stripped("\u{1B}[36mcyan\u{1B}[0m and \u{1B}[38;5;9mred\u{1B}[0m") == "cyan and red")
        #expect(NotebookANSI.runs("\u{1B}[38;5;12mblue").first?.tone == .blue)
        #expect(NotebookANSI.runs("\u{1B}[38;2;250;80;80mrgb").first?.tone == .red)
        #expect(NotebookANSI.stripped("a\u{1B}[2Kb") == "ab")
    }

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
}
