import SwiftUI

/// A `text/latex` output, typeset as VS Code shows it (`MathTypeset`): one formula as a block
/// (`$$…$$`, `\[…\]`, an environment, or bare LaTeX in display style; `$…$` in text style), or
/// words with formulas in them as Markdown.
struct NotebookMath: View {
    let tex: String

    var body: some View {
        Group {
            if let formula = MathTypeset.formula(tex) {
                MathBlock(tex: formula.tex, size: TextStyle.Notebook.mathSize, display: formula.display, color: Theme.Notebook.math)
            } else {
                MarkdownView(text: tex, math: true)
            }
        }
        .padding(.horizontal, Size.Notebook.outputInset.leading)
        .padding(.vertical, Space.sm)
    }
}
