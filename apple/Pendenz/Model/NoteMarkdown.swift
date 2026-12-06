import Foundation

// What the markdown of a note means for the editor: per line its kind, the marks it shows only
// while the line is edited, and the bold, italic, struck, code and linked spans. The editor
// formats the text with this and never changes a character itself, so what is saved is always
// what was typed.
//
// Everything is counted in UTF-16 units of `NSString`, the unit of the text views, never in
// Swift characters. One line is read at a time, plus whether it is inside a code block.
//
// What is read, the first match wins:
// - inside a code block (``` or ~~~ to the same fence) every line is code;
// - a fence of three or more ` or ~, with up to three spaces before it;
// - a heading: one to six `#` and a space, with up to three spaces before them;
// - the first line with text is the title, also without a `#`;
// - a box to tick: `- [ ] `, `* [ ] `, `+ [ ] `, `1. [ ] `, `1) [ ] ` or a bare `[ ] ` at the
//   start of a line, with `x` or `X` for a ticked box; a box at the end of a line needs no
//   space after it;
// - a rule: three or more `-`, `*` or `_` and nothing else but spaces;
// - a bullet: `-`, `*` or `+` and a space; a numbered row: up to nine digits, `.` or `)`, a
//   space;
// - a quote: `>`.
// Leading spaces and tabs are the indent of a line, two spaces or one tab per level.
// In the text of a line: a `\` before a mark keeps the mark as text; `code` between equal runs
// of backticks; [label](address) for an address that opens (see `Links`); `***`, `**`, `__`,
// `*`, `_` and `~~` around text that does not start or end with a space. `_` inside a word, an
// address written out and the inside of code stay as typed.
nonisolated enum NoteMarkdown {
    struct Line: Equatable {
        // The line without its line end.
        var range: NSRange
        // The spaces and tabs in front of it.
        var indent: NSRange
        var level: Int
        var kind: Kind
        // Where the text of the line begins, after its marks.
        var content: Int
        // Marks shown only while the line is edited, folded away on every other line.
        var marks: [NSRange] = []
        var spans: [Span] = []
    }

    enum Kind: Equatable {
        case plain
        case title
        case heading(Int)
        // `marker` is the part folded into the box: the bullet, the box and the space after it.
        // In a numbered row it is the box alone, and the number stays text. `box` is the three
        // characters `[ ]` or `[x]`.
        case task(checked: Bool, marker: NSRange, box: NSRange)
        case bullet(marker: NSRange)
        case numbered(marker: NSRange, number: Int, delimiter: unichar)
        case quote
        case rule
        case fence
        case code
    }

    struct Span: Equatable {
        enum Style: Equatable {
            case bold, italic, boldItalic, strike, code
            case link(URL)
        }

        var style: Style
        var range: NSRange
    }

    // MARK: Reading a text

    // Every line of the text, in order.
    static func lines(of text: NSString) -> [Line] {
        var lines: [Line] = []
        var state = State()
        var start = 0
        while true {
            let end = lineEnd(in: text, from: start)
            lines.append(parse(text, NSRange(location: start, length: end - start), state: &state))
            let next = nextLineStart(in: text, after: end)
            if next > text.length { return lines }
            start = next
        }
    }

    // What carries from one line to the next: an open code block, and whether the title has
    // been found.
    struct State: Equatable {
        var fence: (mark: unichar, count: Int)?
        var hasTitle = false

        static func == (lhs: State, rhs: State) -> Bool {
            lhs.fence?.mark == rhs.fence?.mark && lhs.fence?.count == rhs.fence?.count && lhs.hasTitle == rhs.hasTitle
        }
    }

    // The state at the start of the line that begins at `offset`, read from the lines before.
    static func state(before offset: Int, in text: NSString) -> State {
        var state = State()
        var start = 0
        while start < offset {
            let end = lineEnd(in: text, from: start)
            _ = parse(text, NSRange(location: start, length: end - start), state: &state, inline: false)
            start = nextLineStart(in: text, after: end)
        }
        return state
    }

    // The line around `offset`, read with what the lines before it say.
    static func line(at offset: Int, in text: NSString) -> Line {
        let start = lineStart(in: text, at: offset)
        var state = state(before: start, in: text)
        return parse(text, NSRange(location: start, length: lineEnd(in: text, from: start) - start), state: &state)
    }

    // The line around `offset` with nothing but its own text, for the boxes that the style has
    // already found, where the lines before do not matter.
    static func plainLine(at offset: Int, in text: NSString) -> Line {
        let start = lineStart(in: text, at: offset)
        var state = State(fence: nil, hasTitle: true)
        return parse(text, NSRange(location: start, length: lineEnd(in: text, from: start) - start), state: &state)
    }

    // The line around `offset` as Return, Backspace, Tab and the format commands see it: inside
    // a code block it is code, and the title counts as any other line.
    static func editingLine(at offset: Int, in text: NSString) -> Line {
        let start = lineStart(in: text, at: offset)
        var state = State(fence: fence(before: start, in: text), hasTitle: true)
        return parse(text, NSRange(location: start, length: lineEnd(in: text, from: start) - start), state: &state)
    }

    // The code block open at the start of the line that begins at `offset`. Only lines that
    // start with ``` or ~~~ can open or close one, so only those are read.
    static func fence(before offset: Int, in text: NSString) -> (mark: unichar, count: Int)? {
        var state = State(fence: nil, hasTitle: true)
        var start = 0
        while start < offset {
            let end = lineEnd(in: text, from: start)
            if isFenceCandidate(text, from: start, to: end) {
                _ = parse(text, NSRange(location: start, length: end - start), state: &state, inline: false)
            }
            start = nextLineStart(in: text, after: end)
        }
        return state.fence
    }

    private static func isFenceCandidate(_ text: NSString, from start: Int, to end: Int) -> Bool {
        var index = start
        while index < end, index - start < 4, text.character(at: index) == space || text.character(at: index) == tab {
            index += 1
        }
        guard index + 3 <= end else { return false }
        let mark = text.character(at: index)
        return (mark == backtick || mark == tilde) && run(of: mark, in: text, at: index, end: end) >= 3
    }

    // The start of the line that holds `offset`. Only `\n` and `\r` end a line, as in
    // `lineEnd`, not the other separators that `NSString.paragraphRange` knows.
    static func lineStart(in text: NSString, at offset: Int) -> Int {
        var index = min(offset, text.length)
        while index > 0 {
            let unit = text.character(at: index - 1)
            if unit == newline || unit == carriageReturn { break }
            index -= 1
        }
        return index
    }

    static func lineEnd(in text: NSString, from start: Int) -> Int {
        var index = start
        while index < text.length {
            let unit = text.character(at: index)
            if unit == newline || unit == carriageReturn { break }
            index += 1
        }
        return index
    }

    // The start of the next line after a line that ends at `end`; past the text when it was
    // the last line.
    static func nextLineStart(in text: NSString, after end: Int) -> Int {
        guard end < text.length else { return text.length + 1 }
        if text.character(at: end) == carriageReturn, end + 1 < text.length, text.character(at: end + 1) == newline {
            return end + 2
        }
        return end + 1
    }

    // MARK: One line

    // `inline` false reads only the kind of the line, which is all the lines before another
    // one need to give.
    static func parse(_ text: NSString, _ range: NSRange, state: inout State, inline: Bool = true) -> Line {
        let start = range.location
        let end = range.upperBound
        var index = start
        var width = 0
        while index < end {
            let unit = text.character(at: index)
            if unit == space { width += 1 } else if unit == tab { width += 4 } else { break }
            index += 1
        }
        let indent = NSRange(location: start, length: index - start)
        var line = Line(range: range, indent: indent, level: min(width / 2, 8), kind: .plain, content: index)
        let blank = index == end

        // Inside a code block nothing but its own end counts.
        if let fence = state.fence {
            line.level = 0
            line.indent = NSRange(location: start, length: 0)
            line.content = start
            let count = run(of: fence.mark, in: text, at: index, end: end)
            if width <= 3, count >= fence.count, isBlank(text, from: index + count, to: end) {
                line.kind = .fence
                state.fence = nil
            } else {
                line.kind = .code
            }
            return line
        }
        if width <= 3, index < end {
            let mark = text.character(at: index)
            if mark == backtick || mark == tilde {
                let count = run(of: mark, in: text, at: index, end: end)
                // A ``` fence may name a language, but no backtick may follow on its line.
                if count >= 3, mark == tilde || !contains(backtick, in: text, from: index + count, to: end) {
                    line.kind = .fence
                    line.level = 0
                    state.fence = (mark, count)
                    return line
                }
            }
        }
        if blank { return line }
        // The first line with text is the title, whatever it holds.
        let isFirst = !state.hasTitle
        state.hasTitle = true

        if width <= 3, let heading = heading(in: text, at: index, end: end) {
            line.kind = isFirst ? .title : .heading(heading.level)
            line.level = 0
            line.marks.append(NSRange(location: start, length: heading.content - start))
            line.content = heading.content
            if inline { line.spans = Self.inline(text, from: heading.content, to: end, marks: &line.marks) }
            return line
        }
        if let task = task(in: text, at: index, end: end) {
            line.kind = .task(checked: task.checked, marker: task.marker, box: task.box)
            line.content = task.content
            if inline { line.spans = Self.inline(text, from: task.content, to: end, marks: &line.marks) }
            return line
        }
        if isFirst {
            line.kind = .title
            line.level = 0
            if inline { line.spans = Self.inline(text, from: index, to: end, marks: &line.marks) }
            return line
        }
        if isRule(text, from: index, to: end) {
            line.kind = .rule
            return line
        }
        if let bullet = bullet(in: text, at: index, end: end) {
            line.kind = .bullet(marker: NSRange(location: index, length: bullet - index))
            line.content = bullet
        } else if let numbered = numbered(in: text, at: index, end: end) {
            line.kind = .numbered(
                marker: NSRange(location: index, length: numbered.content - index),
                number: numbered.number,
                delimiter: numbered.delimiter,
            )
            line.content = numbered.content
        } else if text.character(at: index) == greater {
            line.kind = .quote
            var content = index + 1
            if content < end, text.character(at: content) == space { content += 1 }
            line.marks.append(NSRange(location: index, length: content - index))
            line.content = content
        }
        if inline { line.spans = Self.inline(text, from: line.content, to: end, marks: &line.marks) }
        return line
    }

    private static func heading(in text: NSString, at index: Int, end: Int) -> (level: Int, content: Int)? {
        let count = run(of: hash, in: text, at: index, end: end)
        guard (1 ... 6).contains(count) else { return nil }
        var content = index + count
        guard content == end || isSpace(text.character(at: content)) else { return nil }
        while content < end, isSpace(text.character(at: content)) {
            content += 1
        }
        return (count, content)
    }

    private struct Task {
        var checked: Bool
        var marker: NSRange
        var box: NSRange
        var content: Int
    }

    private static func task(in text: NSString, at index: Int, end: Int) -> Task? {
        var boxStart = index
        var markerStart = index
        if let bullet = bullet(in: text, at: index, end: end) {
            boxStart = bullet
        } else if let numbered = numbered(in: text, at: index, end: end) {
            boxStart = numbered.content
            markerStart = numbered.content
        }
        guard boxStart + 3 <= end, text.character(at: boxStart) == openBracket,
              text.character(at: boxStart + 2) == closeBracket else { return nil }
        let mark = text.character(at: boxStart + 1)
        guard mark == space || mark == lowerX || mark == upperX else { return nil }
        var content = boxStart + 3
        // `[ ]link` is no box; `- [ ]` at the end of a line is an empty one.
        guard content == end || isSpace(text.character(at: content)) else { return nil }
        if content < end { content += 1 }
        return Task(
            checked: mark != space,
            marker: NSRange(location: markerStart, length: content - markerStart),
            box: NSRange(location: boxStart, length: 3),
            content: content,
        )
    }

    // Where the text after a bullet begins.
    private static func bullet(in text: NSString, at index: Int, end: Int) -> Int? {
        let mark = text.character(at: index)
        guard mark == dash || mark == star || mark == plus, index + 1 < end,
              isSpace(text.character(at: index + 1)) else { return nil }
        return index + 2
    }

    private static func numbered(in text: NSString, at index: Int, end: Int)
        -> (number: Int, delimiter: unichar, content: Int)?
    {
        var digits = index
        while digits < end, digits - index < 9, isDigit(text.character(at: digits)) {
            digits += 1
        }
        guard digits > index, digits + 1 < end else { return nil }
        let delimiter = text.character(at: digits)
        guard delimiter == dot || delimiter == closeParen, isSpace(text.character(at: digits + 1)) else { return nil }
        let number = Int(text.substring(with: NSRange(location: index, length: digits - index))) ?? 1
        return (number, delimiter, digits + 2)
    }

    private static func isRule(_ text: NSString, from start: Int, to end: Int) -> Bool {
        var mark: unichar?
        var count = 0
        for index in start ..< end {
            let unit = text.character(at: index)
            if isSpace(unit) { continue }
            guard unit == dash || unit == star || unit == underscore, mark == nil || mark == unit else { return false }
            mark = unit
            count += 1
        }
        return count >= 3
    }

    // MARK: The text of a line

    private enum Mark: Hashable, CaseIterable {
        case star, underscore, tilde
    }

    private struct Delimiter {
        var mark: Mark
        var start: Int
        var left: Int
        var canOpen: Bool
        var canClose: Bool
    }

    // The styled spans between `start` and `end`, with their marks added to `marks`.
    static func inline(_ text: NSString, from start: Int, to end: Int, marks: inout [NSRange]) -> [Span] {
        guard start < end else { return [] }
        var spans: [Span] = []
        // Characters that belong to code, a link's address or an address written out: no
        // emphasis is read in them.
        var taken = IndexSet()
        let addresses = Links.addresses(in: text, range: NSRange(location: start, length: end - start))
        for (range, _) in addresses {
            taken.insert(integersIn: range.location ..< range.upperBound)
        }
        var delimiters: [Delimiter] = []
        var index = start
        while index < end {
            let unit = text.character(at: index)
            if unit == backslash, index + 1 < end, isPunctuation(text.character(at: index + 1)) {
                index += 2
                continue
            }
            if taken.contains(index) {
                index += 1
                continue
            }
            if unit == backtick {
                let count = run(of: backtick, in: text, at: index, end: end)
                if let close = closingRun(of: count, in: text, from: index + count, to: end) {
                    marks.append(NSRange(location: index, length: count))
                    marks.append(NSRange(location: close, length: count))
                    if close > index + count {
                        spans.append(Span(
                            style: .code,
                            range: NSRange(location: index + count, length: close - index - count),
                        ))
                    }
                    taken.insert(integersIn: index ..< close + count)
                    index = close + count
                } else {
                    index += count
                }
                continue
            }
            if unit == openBracket, let link = link(in: text, at: index, end: end) {
                marks.append(NSRange(location: index, length: 1))
                marks.append(NSRange(location: link.label.upperBound, length: link.end - link.label.upperBound))
                spans.append(Span(style: .link(link.url), range: link.label))
                taken.insert(integersIn: link.label.upperBound ..< link.end)
                // The label itself may still be bold or italic.
                index += 1
                continue
            }
            if unit == star || unit == underscore || unit == tilde {
                let count = run(of: unit, in: text, at: index, end: end)
                let before = index > start ? text.character(at: index - 1) : space
                let after = index + count < end ? text.character(at: index + count) : space
                let leftFlanking = !isWhitespace(after)
                let rightFlanking = !isWhitespace(before)
                var canOpen = leftFlanking
                var canClose = rightFlanking
                if unit == underscore {
                    canOpen = leftFlanking && !isWordCharacter(before)
                    canClose = rightFlanking && !isWordCharacter(after)
                }
                let mark: Mark = unit == star ? .star : unit == underscore ? .underscore : .tilde
                if mark != .tilde || count == 2 {
                    delimiters.append(Delimiter(
                        mark: mark,
                        start: index,
                        left: count,
                        canOpen: canOpen,
                        canClose: canClose,
                    ))
                }
                index += count
                continue
            }
            index += 1
        }
        spans += emphasis(&delimiters, marks: &marks)
        // An address written out is a link, unless it is code or the address of a [label].
        let written = addresses.filter { address in
            !marks.contains { NSIntersectionRange($0, address.range).length > 0 }
                && !spans.contains { $0.style == .code && NSIntersectionRange($0.range, address.range).length > 0 }
        }
        spans += written.map { Span(style: .link($0.url), range: $0.range) }
        return spans.sorted { $0.range.location < $1.range.location }
    }

    // Pairs the runs of `*`, `_` and `~~`, nearest first, as markdown does in the common cases.
    // Each kind keeps its own stack of runs that can still open, so a closer finds its opener
    // at once, however many runs of another kind lie between.
    private static func emphasis(_ delimiters: inout [Delimiter], marks: inout [NSRange]) -> [Span] {
        var spans: [Span] = []
        var openers: [Mark: [Int]] = [:]
        for closer in delimiters.indices {
            let mark = delimiters[closer].mark
            if delimiters[closer].canClose {
                while delimiters[closer].left > 0, let opener = openers[mark]?.last {
                    let isTilde = mark == .tilde
                    let both = min(delimiters[opener].left, delimiters[closer].left)
                    let used = isTilde ? 2 : both >= 3 ? 3 : both >= 2 ? 2 : 1
                    let openStart = delimiters[opener].start + delimiters[opener].left - used
                    let closeStart = delimiters[closer].start
                    let inside = NSRange(location: openStart + used, length: closeStart - openStart - used)
                    guard inside.length > 0 else { break }
                    let style: Span.Style = isTilde ? .strike : used == 3 ? .boldItalic : used == 2 ? .bold : .italic
                    spans.append(Span(style: style, range: inside))
                    marks.append(NSRange(location: openStart, length: used))
                    marks.append(NSRange(location: closeStart, length: used))
                    delimiters[opener].left -= used
                    delimiters[closer].left -= used
                    delimiters[closer].start += used
                    // The runs of any kind between the two stay text.
                    // A fixed list, not `openers.keys`: iterating the keys would hold on to the
                    // stacks and copy each one that is shortened here.
                    for kind in Mark.allCases {
                        while let last = openers[kind]?.last, last > opener {
                            openers[kind]?.removeLast()
                        }
                    }
                    if delimiters[opener].left == 0 { openers[mark]?.removeLast() }
                }
            }
            if delimiters[closer].canOpen, delimiters[closer].left > 0 { openers[mark, default: []].append(closer) }
        }
        return spans
    }

    private static func closingRun(of count: Int, in text: NSString, from start: Int, to end: Int) -> Int? {
        var index = start
        while index < end {
            if text.character(at: index) == backtick {
                let found = run(of: backtick, in: text, at: index, end: end)
                if found == count { return index }
                index += found
            } else {
                index += 1
            }
        }
        return nil
    }

    // `[label](address)` on one line, for an address that opens. The address may hold
    // parentheses in pairs, as Wikipedia's do, but no space.
    private static func link(in text: NSString, at index: Int, end: Int) -> (label: NSRange, url: URL, end: Int)? {
        if index > 0, text.character(at: index - 1) == bang { return nil }
        var close = index + 1
        while close < end, text.character(at: close) != closeBracket {
            if text.character(at: close) == openBracket { return nil }
            close += 1
        }
        guard close < end, close > index + 1, close + 1 < end, text.character(at: close + 1) == openParen else {
            return nil
        }
        var depth = 0
        var cursor = close + 2
        while cursor < end {
            let unit = text.character(at: cursor)
            if isWhitespace(unit) { return nil }
            if unit == openParen { depth += 1 }
            if unit == closeParen {
                if depth == 0 { break }
                depth -= 1
            }
            cursor += 1
        }
        guard cursor < end, cursor > close + 2 else { return nil }
        let address = text.substring(with: NSRange(location: close + 2, length: cursor - close - 2))
        guard let url = URL(string: address), Links.opens(url) else { return nil }
        return (NSRange(location: index + 1, length: close - index - 1), url, cursor + 1)
    }

    // MARK: Plain text

    // A line as the list of notes shows it: without the marks of its markdown.
    static func plain(_ line: String) -> String {
        let text = line as NSString
        var state = State(fence: nil, hasTitle: true)
        let parsed = parse(text, NSRange(location: 0, length: text.length), state: &state)
        switch parsed.kind {
        case .rule, .fence: return ""
        default: break
        }
        var hidden = IndexSet(integersIn: 0 ..< parsed.content)
        if case .numbered = parsed.kind { hidden = IndexSet(integersIn: 0 ..< parsed.indent.upperBound) }
        if case let .task(_, marker, _) = parsed.kind, marker.location > parsed.indent.upperBound {
            // A numbered box keeps its number.
            hidden = IndexSet(integersIn: 0 ..< parsed.indent.upperBound)
            hidden.insert(integersIn: marker.location ..< marker.upperBound)
        }
        for mark in parsed.marks {
            hidden.insert(integersIn: mark.location ..< mark.upperBound)
        }
        var out = ""
        var start = 0
        for range in hidden.rangeView {
            if range.lowerBound > start {
                out += text.substring(with: NSRange(location: start, length: range.lowerBound - start))
            }
            start = range.upperBound
        }
        if start < text.length { out += text.substring(from: start) }
        return out.trimmingCharacters(in: .whitespaces)
    }

    // How many lines could open or close a code block. The editor reads the whole text again
    // when this changes, since such a line changes how every line after it reads.
    // Which lines open or close a code block, in order: for each line that starts with ``` or
    // ~~~, whether it does. Two texts with the same answer have the same blocks, whatever was
    // typed between them, so an edit that changes it has to style every line again.
    static func fenceSignature(in text: NSString) -> [Bool] {
        var state = State(fence: nil, hasTitle: true)
        var signature: [Bool] = []
        var start = 0
        while start <= text.length {
            let end = lineEnd(in: text, from: start)
            if isFenceCandidate(text, from: start, to: end) {
                let before = state.fence != nil
                _ = parse(text, NSRange(location: start, length: end - start), state: &state, inline: false)
                signature.append(before != (state.fence != nil))
            }
            start = nextLineStart(in: text, after: end)
        }
        return signature
    }

    // A whole text as the editor shows it, line by line, without its marks.
    static func plainText(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { plain(String($0)) }.joined(separator: "\n")
    }

    // MARK: Characters

    static let newline: unichar = 10
    static let carriageReturn: unichar = 13
    static let space: unichar = 32
    static let tab: unichar = 9
    static let hash: unichar = 35
    static let dash: unichar = 45
    static let star: unichar = 42
    static let plus: unichar = 43
    static let dot: unichar = 46
    static let openBracket: unichar = 91
    static let closeBracket: unichar = 93
    static let openParen: unichar = 40
    static let closeParen: unichar = 41
    static let lowerX: unichar = 120
    static let upperX: unichar = 88
    static let greater: unichar = 62
    static let backtick: unichar = 96
    static let tilde: unichar = 126
    static let underscore: unichar = 95
    static let backslash: unichar = 92
    static let bang: unichar = 33

    static func isSpace(_ unit: unichar) -> Bool {
        unit == space || unit == tab
    }

    private static func isWhitespace(_ unit: unichar) -> Bool {
        unit == space || unit == tab || unit == newline || unit == carriageReturn || unit == 0xA0
    }

    private static func isDigit(_ unit: unichar) -> Bool {
        (48 ... 57).contains(unit)
    }

    private static func isPunctuation(_ unit: unichar) -> Bool {
        (33 ... 47).contains(unit) || (58 ... 64).contains(unit) || (91 ... 96).contains(unit)
            || (123 ... 126).contains(unit)
    }

    // A letter or a digit, also beyond ASCII: `_` between two of them is text.
    private static func isWordCharacter(_ unit: unichar) -> Bool {
        if unit < 128 {
            return isDigit(unit) || (65 ... 90).contains(unit) || (97 ... 122).contains(unit)
        }
        guard let scalar = Unicode.Scalar(unit) else { return true }
        return CharacterSet.alphanumerics.contains(scalar)
    }

    private static func run(of mark: unichar, in text: NSString, at index: Int, end: Int) -> Int {
        var count = 0
        while index + count < end, text.character(at: index + count) == mark {
            count += 1
        }
        return count
    }

    private static func contains(_ mark: unichar, in text: NSString, from start: Int, to end: Int) -> Bool {
        guard start < end else { return false }
        return (start ..< end).contains { text.character(at: $0) == mark }
    }

    private static func isBlank(_ text: NSString, from start: Int, to end: Int) -> Bool {
        guard start < end else { return true }
        return (start ..< end).allSatisfy { isSpace(text.character(at: $0)) }
    }
}
