import SwiftUI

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
