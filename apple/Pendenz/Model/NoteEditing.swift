import Foundation

// One change to the text of a note: what is replaced, by what, and where the selection is
// afterwards. Every change the editor makes by itself is one of these, so it is one step for
// undo, and it only ever touches the lines it is about.
nonisolated struct NoteEdit: Equatable {
    // In the text before the change.
    var range: NSRange
    var text: String
    // In the text after the change.
    var selection: NSRange
}

// The format commands of the note editor, as in Apple's Notes.
nonisolated enum NoteFormat: String, CaseIterable, Sendable {
    case checklist, bullets, numbers, checked
    case title, heading, subheading, body
    case bold, italic, strikethrough, code
    case indent, outdent
}

// What Return, Backspace, Tab, a tap on a box and the format commands do to the markdown of a
// note. Pure functions over the text and the selection, in UTF-16 units.
nonisolated enum NoteEditing {
    // Two spaces for one level, which every markdown reader takes for a nested list.
    static let indentUnit = "  "

    // MARK: Keys

    // Return in a list continues it: a new box (never ticked), bullet, number or quote mark in
    // front of the new line. Return on an empty row ends the list, or moves the row out by one
    // level first. Nil leaves Return to the text view.
    static func newline(in text: NSString, selection: NSRange) -> NoteEdit? {
        guard selection.length == 0 else { return nil }
        let caret = selection.location
        let line = NoteMarkdown.editingLine(at: caret, in: text)
        guard caret >= line.content, let next = continuation(of: line, in: text) else { return nil }
        let rest = text.substring(with: NSRange(location: line.content, length: line.range.upperBound - line.content))
        if isEmptyRow(rest, kind: line.kind), caret == line.range.upperBound {
            if line.level > 0 { return outdent(line, in: text, caret: caret) }
            return NoteEdit(range: line.range, text: "", selection: NSRange(location: line.range.location, length: 0))
        }
        let inserted = "\n" + text.substring(with: line.indent) + next
        return NoteEdit(
            range: NSRange(location: caret, length: 0),
            text: inserted,
            selection: NSRange(location: caret + (inserted as NSString).length, length: 0),
        )
    }

    // Backspace right after a box, a bullet or a quote mark takes the mark away and leaves the
    // text as a plain line, as Notes does.
    static func deleteBackward(in text: NSString, selection: NSRange) -> NoteEdit? {
        guard selection.length == 0, selection.location > 0 else { return nil }
        let caret = selection.location
        let line = NoteMarkdown.editingLine(at: caret, in: text)
        guard caret == line.content, caret > line.range.location else { return nil }
        let mark: NSRange
        switch line.kind {
        case let .task(_, marker, _): mark = marker
        case let .bullet(marker): mark = marker
        case .quote: mark = line.marks.first ?? NSRange(location: line.indent.upperBound, length: 0)
        default: return nil
        }
        guard mark.length > 0 else { return nil }
        return NoteEdit(range: mark, text: "", selection: NSRange(location: mark.location, length: 0))
    }

    // Tab and Shift-Tab move list rows in and out. Nil for a line that is no list row, where
    // Tab stays a tab.
    static func tab(in text: NSString, selection: NSRange, outdent: Bool) -> NoteEdit? {
        let lines = lines(in: text, around: selection)
        guard lines.contains(where: isListRow), lines.allSatisfy({ isListRow($0) || isBlankLine($0) }) else {
            return nil
        }
        return apply(outdent ? .outdent : .indent, to: text, selection: selection)
    }

    // The box at `box` ticked or unticked. Nil when the text there is no box any more, so a
    // tap meant for a text that changed in between does nothing.
    static func toggleBox(in text: NSString, box: NSRange) -> NoteEdit? {
        guard box.upperBound <= text.length else { return nil }
        let line = NoteMarkdown.editingLine(at: box.location, in: text)
        guard case let .task(checked, _, found) = line.kind, found == box else { return nil }
        let mark = NSRange(location: box.location + 1, length: 1)
        return NoteEdit(range: mark, text: checked ? " " : "x", selection: NSRange(location: NSNotFound, length: 0))
    }

    // Where the caret may rest: never inside the folded marks at the start of a row (its
    // indent, bullet or box), where it would be invisible. Moving back past them goes to the
    // end of the line before.
    static func caret(_ location: Int, in text: NSString, previous: Int) -> Int {
        guard location <= text.length else { return location }
        let line = NoteMarkdown.editingLine(at: location, in: text)
        let folded = foldedPrefix(of: line)
        guard folded.length > 0, location >= folded.location, location < folded.upperBound else { return location }
        if location < previous, folded.location > 0 {
            guard folded.location == line.range.location else { return folded.location }
            // The end of the line before, in front of its `\n` or `\r\n`.
            var end = folded.location - 1
            if end > 0, text.character(at: end) == NoteMarkdown.newline,
               text.character(at: end - 1) == NoteMarkdown.carriageReturn { end -= 1 }
            return end
        }
        return folded.upperBound
    }

    // The part at the start of a row that the editor folds away: the indent, and the bullet or
    // the box in front of the text. A numbered row keeps its number visible.
    static func foldedPrefix(of line: NoteMarkdown.Line) -> NSRange {
        switch line.kind {
        case let .task(_, marker, _):
            if marker.location == line.indent.upperBound {
                return NSRange(location: line.range.location, length: line.content - line.range.location)
            }
            return marker
        case .bullet:
            return NSRange(location: line.range.location, length: line.content - line.range.location)
        case .code, .fence:
            return NSRange(location: line.range.location, length: 0)
        default:
            return line.indent
        }
    }

    // MARK: Format commands

    static func apply(_ format: NoteFormat, to text: NSString, selection: NSRange) -> NoteEdit? {
        switch format {
        case .bold: inline("**", to: text, selection: selection)
        case .italic: inline("*", to: text, selection: selection)
        case .strikethrough: inline("~~", to: text, selection: selection)
        case .code: inline("`", to: text, selection: selection)
        default: lineFormat(format, to: text, selection: selection)
        }
    }

    private static func lineFormat(_ format: NoteFormat, to text: NSString, selection: NSRange) -> NoteEdit? {
        let lines = lines(in: text, around: selection)
        guard let first = lines.first, let last = lines.last, !lines.contains(where: isCode) else { return nil }
        let filled = lines.filter { !isBlankLine($0) }
        let isSingle = lines.count == 1
        var replaced: [String]
        switch format {
        case .checklist:
            let isOn = !filled.isEmpty && filled.allSatisfy { if case .task = $0.kind { true } else { false } }
            replaced = lines.map { line in
                if isBlankLine(line), !isSingle { return string(line, in: text) }
                return isOn ? withoutBox(line, in: text) : asTask(line, in: text)
            }
        case .bullets:
            let isOn = !filled.isEmpty && filled.allSatisfy { if case .bullet = $0.kind { true } else { false } }
            replaced = lines.map { line in
                if isBlankLine(line), !isSingle { return string(line, in: text) }
                return text.substring(with: line.indent) + (isOn ? "" : "- ") + body(line, in: text)
            }
        case .numbers:
            let isOn = !filled.isEmpty && filled.allSatisfy { if case .numbered = $0.kind { true } else { false } }
            var number = 0
            replaced = lines.map { line in
                if isBlankLine(line), !isSingle { return string(line, in: text) }
                number += 1
                return text.substring(with: line.indent) + (isOn ? "" : "\(number). ") + body(line, in: text)
            }
        case .checked:
            let tasks = lines.compactMap { line -> Bool? in
                if case let .task(checked, _, _) = line.kind { return checked }
                return nil
            }
            guard !tasks.isEmpty else { return nil }
            let tick = tasks.contains(false)
            replaced = lines.map { line in
                guard case let .task(_, _, box) = line.kind else { return string(line, in: text) }
                let local = NSRange(location: box.location + 1 - line.range.location, length: 1)
                return (string(line, in: text) as NSString).replacingCharacters(in: local, with: tick ? "x" : " ")
            }
        case .title, .heading, .subheading:
            let marks = format == .title ? "# " : format == .heading ? "## " : "### "
            replaced = lines.map { line in
                if isBlankLine(line), !isSingle { return string(line, in: text) }
                return marks + body(line, in: text)
            }
        case .body:
            replaced = lines.map { line in
                switch line.kind {
                case .heading, .title: text.substring(with: line.indent) + body(line, in: text)
                default: string(line, in: text)
                }
            }
        case .indent:
            replaced = lines.map { isBlankLine($0) && !isSingle ? string($0, in: text) : indentUnit + string(
                $0,
                in: text,
            ) }
        case .outdent:
            replaced = lines.map { outdented($0, in: text) }
        default:
            return nil
        }
        let range = NSRange(location: first.range.location, length: last.range.upperBound - first.range.location)
        // The lines keep the line ends they had, `\r\n` included.
        var joined = ""
        for (index, line) in replaced.enumerated() {
            joined += line
            if index + 1 < lines.count {
                let gap = NSRange(
                    location: lines[index].range.upperBound,
                    length: lines[index + 1].range.location - lines[index].range.upperBound,
                )
                joined += text.substring(with: gap)
            }
        }
        guard joined != text.substring(with: range) else { return nil }
        // One line keeps the caret where it was in its text; several lines stay selected.
        let selectionAfter: NSRange
        if isSingle {
            let after = NoteMarkdown.plainLine(at: 0, in: joined as NSString)
            let offset = max(0, selection.location - first.content)
            let start = range.location + min(after.content + offset, (joined as NSString).length)
            selectionAfter = NSRange(
                location: start,
                length: min(selection.length, range.location + (joined as NSString).length - start),
            )
        } else {
            selectionAfter = NSRange(location: range.location, length: (joined as NSString).length)
        }
        return NoteEdit(range: range, text: joined, selection: selectionAfter)
    }

    // `**`, `*`, `~~` or a backtick around the selection or the word at the caret, or taken
    // away where they already are.
    private static func inline(_ mark: String, to text: NSString, selection: NSRange) -> NoteEdit? {
        let length = (mark as NSString).length
        let line = NoteMarkdown.editingLine(at: selection.location, in: text)
        // Only within one line: markdown does not carry these over a line end. A code block
        // shows its marks as typed, so a format there would only add characters.
        guard selection.upperBound <= line.range.upperBound, !isCode(line) else { return nil }
        let chosen = trimmed(selection, in: text)
        if let span = line.spans.first(where: { span in
            guard matches(span.style, mark) else { return false }
            let inside = span.range.location <= selection.location && selection.upperBound <= span.range.upperBound
            let around = chosen.location == span.range.location - length && chosen.upperBound == span.range
                .upperBound + length
            return inside || around
        }) {
            // Taken away: the marks right around the span's text, as many as this style has.
            let before = NSRange(location: span.range.location - length, length: length)
            let inner = text.substring(with: span.range)
            return NoteEdit(
                range: NSRange(location: before.location, length: span.range.length + 2 * length),
                text: inner,
                selection: selection.length == 0
                    ? NSRange(location: selection.location - length, length: 0)
                    : NSRange(location: before.location, length: span.range.length),
            )
        }
        var target = selection
        if target.length == 0 {
            target = word(at: selection.location, in: text, within: line)
        } else {
            target = trimmed(target, in: text)
        }
        if target.length == 0 {
            return NoteEdit(
                range: NSRange(location: selection.location, length: 0),
                text: mark + mark,
                selection: NSRange(location: selection.location + length, length: 0),
            )
        }
        let inner = text.substring(with: target)
        let caretAfter = selection.length == 0
            ? NSRange(location: selection.location + length, length: 0)
            : NSRange(location: target.location + length, length: target.length)
        return NoteEdit(range: target, text: mark + inner + mark, selection: caretAfter)
    }

    private static func matches(_ style: NoteMarkdown.Span.Style, _ mark: String) -> Bool {
        switch (style, mark) {
        case (.bold, "**"), (.italic, "*"), (.strike, "~~"), (.code, "`"), (.boldItalic, "**"), (.boldItalic, "*"):
            true
        default:
            false
        }
    }

    private static func word(at location: Int, in text: NSString, within line: NoteMarkdown.Line) -> NSRange {
        let isWord: (unichar) -> Bool = { unit in
            guard let scalar = Unicode.Scalar(unit) else { return true }
            return CharacterSet.alphanumerics.contains(scalar) || unit == 39 || unit == 0x2019
        }
        var start = location
        while start > line.content, isWord(text.character(at: start - 1)) {
            start -= 1
        }
        var end = location
        while end < line.range.upperBound, isWord(text.character(at: end)) {
            end += 1
        }
        return NSRange(location: start, length: end - start)
    }

    private static func trimmed(_ range: NSRange, in text: NSString) -> NSRange {
        var start = range.location
        var end = range.upperBound
        while start < end, NoteMarkdown.isSpace(text.character(at: start)) {
            start += 1
        }
        while end > start, NoteMarkdown.isSpace(text.character(at: end - 1)) {
            end -= 1
        }
        return NSRange(location: start, length: end - start)
    }

    // MARK: Lines

    // The lines the selection touches. A selection that ends right after a line end does not
    // take the next line.
    static func lines(in text: NSString, around selection: NSRange) -> [NoteMarkdown.Line] {
        var end = selection.upperBound
        if selection.length > 0, end > 0, end <= text.length {
            let unit = text.character(at: end - 1)
            if unit == NoteMarkdown.newline || unit == NoteMarkdown.carriageReturn { end -= 1 }
        }
        var lines: [NoteMarkdown.Line] = []
        var start = NoteMarkdown.lineStart(in: text, at: selection.location)
        // The lines before are read once, for the first line; each line hands on to the next.
        var state = NoteMarkdown.State(fence: NoteMarkdown.fence(before: start, in: text), hasTitle: true)
        while true {
            let range = NSRange(location: start, length: NoteMarkdown.lineEnd(in: text, from: start) - start)
            let line = NoteMarkdown.parse(text, range, state: &state)
            lines.append(line)
            let next = NoteMarkdown.nextLineStart(in: text, after: line.range.upperBound)
            if next > end || next > text.length { return lines }
            start = next
        }
    }

    private static func string(_ line: NoteMarkdown.Line, in text: NSString) -> String {
        text.substring(with: line.range)
    }

    // The text of a line after all of its marks at the start.
    private static func body(_ line: NoteMarkdown.Line, in text: NSString) -> String {
        text.substring(with: NSRange(location: line.content, length: line.range.upperBound - line.content))
    }

    private static func isCode(_ line: NoteMarkdown.Line) -> Bool {
        switch line.kind {
        case .code, .fence: true
        default: false
        }
    }

    private static func isBlankLine(_ line: NoteMarkdown.Line) -> Bool {
        line.content == line.range.upperBound && line.indent.upperBound == line.range.upperBound
    }

    private static func isListRow(_ line: NoteMarkdown.Line) -> Bool {
        switch line.kind {
        case .task, .bullet, .numbered: true
        default: false
        }
    }

    // A line made a row with a box. A bullet keeps its mark and a numbered row its number.
    private static func asTask(_ line: NoteMarkdown.Line, in text: NSString) -> String {
        let indent = text.substring(with: line.indent)
        switch line.kind {
        case let .bullet(marker):
            return indent + text.substring(with: NSRange(location: marker.location, length: 1)) + " [ ] " + body(
                line,
                in: text,
            )
        case let .numbered(marker, _, _):
            return indent + text.substring(with: marker) + "[ ] " + body(line, in: text)
        case .task:
            return string(line, in: text)
        default:
            return indent + "- [ ] " + body(line, in: text)
        }
    }

    // A row with a box made a plain line. A numbered row keeps its number.
    private static func withoutBox(_ line: NoteMarkdown.Line, in text: NSString) -> String {
        guard case let .task(_, marker, _) = line.kind else { return string(line, in: text) }
        let before = text.substring(with: NSRange(
            location: line.range.location,
            length: marker.location - line.range.location,
        ))
        return before + body(line, in: text)
    }

    private static func outdented(_ line: NoteMarkdown.Line, in text: NSString) -> String {
        let string = string(line, in: text)
        if string.hasPrefix("\t") { return String(string.dropFirst()) }
        if string.hasPrefix(indentUnit) { return String(string.dropFirst(2)) }
        if string.hasPrefix(" ") { return String(string.dropFirst()) }
        return string
    }

    private static func outdent(_ line: NoteMarkdown.Line, in text: NSString, caret: Int) -> NoteEdit {
        let new = outdented(line, in: text)
        let removed = line.range.length - (new as NSString).length
        return NoteEdit(range: line.range, text: new, selection: NSRange(location: caret - removed, length: 0))
    }

    // The marks that start the next row of a list, or nil for a line that is no list row.
    private static func continuation(of line: NoteMarkdown.Line, in text: NSString) -> String? {
        switch line.kind {
        case let .task(_, marker, box):
            // In `1. [ ] ` the number in front of the box goes up.
            if marker.location > line.indent.upperBound,
               let number = leadingNumber(in: text, from: line.indent.upperBound, to: marker.location)
            {
                return "\(number.value + 1)\(number.delimiter) [ ] "
            }
            var next = text.substring(with: NSRange(location: marker.location, length: box.location - marker.location))
                + "[ ] "
            // "[x] 1. Justice League": the number at the start of the text goes up.
            if let number = leadingNumber(in: text, from: line.content, to: line.range.upperBound) {
                next += "\(number.value + 1)\(number.delimiter) "
            }
            return next
        case let .bullet(marker):
            return text.substring(with: marker)
        case let .numbered(_, number, delimiter):
            return "\(number + 1)" + String(utf16CodeUnits: [delimiter], count: 1) + " "
        case .quote:
            return "> "
        default:
            return nil
        }
    }

    private static func leadingNumber(
        in text: NSString,
        from start: Int,
        to end: Int,
    ) -> (value: Int, delimiter: String)? {
        var index = start
        while index < end, index - start < 9, (48 ... 57).contains(text.character(at: index)) {
            index += 1
        }
        guard index > start, index + 1 <= end else { return nil }
        let delimiter = text.character(at: index)
        guard delimiter == NoteMarkdown.dot || delimiter == NoteMarkdown.closeParen,
              index + 1 == end || NoteMarkdown.isSpace(text.character(at: index + 1)) else { return nil }
        let value = Int(text.substring(with: NSRange(location: start, length: index - start))) ?? 0
        return (value, String(utf16CodeUnits: [delimiter], count: 1))
    }

    // A row with nothing typed after its marks. "[ ] 4. " counts as empty: its number came
    // from Return, not from the owner.
    private static func isEmptyRow(_ rest: String, kind: NoteMarkdown.Kind) -> Bool {
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return true }
        guard case .task = kind else { return false }
        return trimmed.wholeMatch(of: /\d{1,9}[.)]/) != nil
    }
}
