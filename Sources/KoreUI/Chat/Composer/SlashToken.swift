struct SlashToken: Equatable {
    let range: Range<String.Index>
    let sigil: Character
    let query: String

    init?(in text: String, caret: String.Index, skills: Bool, mentions: Bool = false) {
        guard let caret = String.Index(caret, within: text) else { return nil }
        var start = caret
        while start > text.startIndex, !text[text.index(before: start)].isWhitespace {
            start = text.index(before: start)
        }
        guard start < caret else { return nil }
        let sigil = text[start]
        guard sigil == "/" || (skills && sigil == "$") || (mentions && sigil == "@") else { return nil }
        let typed = text[text.index(after: start)..<caret]
        guard sigil == "@" ? !typed.contains("@") : !typed.contains(where: { $0 == "/" || $0 == "$" }) else { return nil }
        range = start..<caret
        self.sigil = sigil
        query = typed.lowercased()
    }

    func replacing(in text: String, with insertion: String) -> (text: String, caret: Int) {
        let before = text[..<range.lowerBound]
        var after = text[range.upperBound...]
        let spaced = before.isEmpty || before.last?.isWhitespace == true || insertion.last == " "
        if spaced, after.first == " " { after = after.dropFirst() }
        let head = before + insertion
        return (String(head + after), head.count)
    }

    func removal(in text: String) -> Range<String.Index> {
        let start = range.lowerBound
        guard start == text.startIndex || text[text.index(before: start)].isWhitespace,
            range.upperBound < text.endIndex, text[range.upperBound] == " "
        else { return range }
        return start..<text.index(after: range.upperBound)
    }
}
