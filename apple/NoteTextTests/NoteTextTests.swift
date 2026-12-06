import Foundation

// Tests of how the note editor reads markdown and what its keys and commands write, without
// the app: `apple/notetext-test.sh` compiles them with the two files they test. Above all they
// hold the round trip: reading never changes a character, and every edit changes only what it
// is about.

@main
enum NoteTextTests {
    nonisolated(unsafe) static var failures = 0
    nonisolated(unsafe) static var checks = 0

    static func main() {
        readsLeosNote()
        readsBoxes()
        readsBlocks()
        readsInlineStyles()
        leavesAgentMarkdownAlone()
        writesPlainText()
        continuesLists()
        removesMarks()
        togglesBoxes()
        keepsTheCaretOutOfFoldedMarks()
        appliesFormats()
        if failures > 0 {
            print("\(failures) of \(checks) checks failed")
            exit(1)
        }
        print("All \(checks) checks passed")
    }

    // MARK: Reading

    static func readsLeosNote() {
        let text = """
        DC Animated Movie Universe

        ## Watch order

        [x] 1. Justice League: The Flashpoint Paradox (2013)
        [ ] 2. Justice League: War (2014)
        """ as NSString
        let lines = NoteMarkdown.lines(of: text)
        check(lines.count, 6, "six lines")
        check(lines[0].kind, .title, "the first line is the title")
        check(lines[1].kind, .plain, "an empty line")
        check(lines[2].kind, .heading(2), "## is a heading")
        check(lines[2].marks, [NSRange(location: 28, length: 3)], "its marks are ## and the space")
        guard case let .task(checked, marker, box) = lines[4].kind else { return fail("[x] 1. is a box") }
        check(checked, true, "ticked")
        check(text.substring(with: marker), "[x] ", "the marker is the box and its space")
        check(text.substring(with: box), "[x]", "the box")
        check(text.substring(from: lines[4].content).hasPrefix("1. Justice"), true, "the number is text")
        guard case let .task(open, _, _) = lines[5].kind else { return fail("[ ] 2. is a box") }
        check(open, false, "not ticked")
    }

    static func readsBoxes() {
        let cases: [(String, Bool?, String)] = [
            ("- [ ] milk", false, "- [ ] "),
            ("* [x] milk", true, "* [x] "),
            ("+ [X] milk", true, "+ [X] "),
            ("1. [ ] milk", false, "[ ] "),
            ("2) [x] milk", true, "[x] "),
            ("[ ] milk", false, "[ ] "),
            ("- [ ]", false, "- [ ]"),
            ("[ ]link", nil, ""),
            ("[y] milk", nil, ""),
            ("-[ ] milk", nil, ""),
        ]
        for (line, checked, marker) in cases {
            let text = "Title\n\(line)" as NSString
            let parsed = NoteMarkdown.lines(of: text)[1]
            if case let .task(isChecked, found, _) = parsed.kind {
                check(isChecked, checked, "box in \(line)")
                check(text.substring(with: found), marker, "marker of \(line)")
            } else {
                check(nil, checked, "no box in \(line)")
            }
        }
        let nested = NoteMarkdown.lines(of: "T\n    - [ ] deep" as NSString)[1]
        check(nested.level, 2, "four spaces are two levels")
    }

    static func readsBlocks() {
        let text = """
        Title
        # One
        ###### Six
        ####### seven
        - bullet
        * star
        12. twelve
        3) three
        > quote
        ---
        * * *
        ```swift
        # not a heading
        - not a bullet
        ```
        after
        """ as NSString
        let kinds = NoteMarkdown.lines(of: text).map(\.kind)
        check(kinds[1], .heading(1), "#")
        check(kinds[2], .heading(6), "######")
        check(kinds[3], .plain, "seven # are text")
        check(isBullet(kinds[4]), true, "- bullet")
        check(isBullet(kinds[5]), true, "* bullet")
        if case let .numbered(_, number, _) = kinds[6] { check(number, 12, "12.") } else { fail("12. is numbered") }
        if case let .numbered(_, number, _) = kinds[7] { check(number, 3, "3)") } else { fail("3) is numbered") }
        check(kinds[8], .quote, "> quote")
        check(kinds[9], .rule, "---")
        check(kinds[10], .rule, "* * *")
        check(kinds[11], .fence, "``` opens")
        check(kinds[12], .code, "# inside code")
        check(kinds[13], .code, "- inside code")
        check(kinds[14], .fence, "``` closes")
        check(kinds[15], .plain, "after the code")
        // A fence that is never closed takes the rest of the note.
        let open = NoteMarkdown.lines(of: "T\n~~~\n# a\n```\n# b" as NSString).map(\.kind)
        check(open, [.title, .fence, .code, .code, .code], "~~~ ends only with ~~~")
        // The state before a line is what the lines before it say.
        let text2 = "T\n```\n# a\n```\n# b" as NSString
        check(NoteMarkdown.line(at: 7, in: text2).kind, .code, "line(at:) knows it is in code")
        check(NoteMarkdown.line(at: 15, in: text2).kind, .heading(1), "and after it")
    }

    static func readsInlineStyles() {
        check(spans("a **b** c"), [.bold: "b"], "bold")
        check(spans("a __b__ c"), [.bold: "b"], "bold with _")
        check(spans("an *it* here"), [.italic: "it"], "italic")
        check(spans("an _it_ here"), [.italic: "it"], "italic with _")
        check(spans("***both***"), [.boldItalic: "both"], "bold italic")
        check(spans("~~gone~~"), [.strike: "gone"], "strike")
        check(spans("run `ls -la` now"), [.code: "ls -la"], "code")
        check(spans("``a ` b``"), [.code: "a ` b"], "code with a backtick inside")
        check(spans("snake_case_name"), [:], "_ inside a word")
        check(spans("2 * 3 * 4"), [:], "lone stars")
        check(spans("\\*not\\*"), [:], "escaped")
        let between = String(repeating: "_a ", count: 100)
        check(spans("*start \(between)end*"), [.italic: "start \(between)end"], "many runs of another kind between")
        check(spans("**a _b** c_"), [.bold: "a _b"], "runs between a pair stay text")
        check(spans("**é😀**"), [.bold: "é😀"], "UTF-16 ranges")
        check(spans("`**no**`"), [.code: "**no**"], "no bold in code")
        let wiki = spans("see https://en.wikipedia.org/wiki/DC_Animated_Movie_Universe ok")
        check(wiki.count, 1, "an address is one link, no italic in it")
        check(spans("[Pendenz](https://example.com/a_(b))").count, 1, "a label link with parentheses")
        check(spans("[call](tel:123)"), [:], "a link that does not open stays text")
        check(spans("![image](https://example.com/a.png)").count, 1, "an image is text, its address a link")
        let text = "x [label](https://example.com) y" as NSString
        var marks: [NSRange] = []
        let found = NoteMarkdown.inline(text, from: 0, to: text.length, marks: &marks)
        check(found.count, 1, "one link")
        check(found.first.map { text.substring(with: $0.range) }, "label", "the label is the link")
        check(marks.map { text.substring(with: $0) }, ["[", "](https://example.com)"], "its marks")
    }

    // What agents write survives reading: the lines cover the text exactly and every range
    // lies inside it.
    static func leavesAgentMarkdownAlone() {
        let samples = [
            "",
            "\n",
            "only a title",
            "Title\r\n- a\r\n- b\r\n",
            "| a | b |\n|---|---|\n| 1 | 2 |",
            "<b>html</b> &amp; <br>",
            "Title\n\n\n\n   \n\t- [ ] tab\n",
            "x" + String(repeating: "*_~`[](", count: 500),
            "😀👨‍👩‍👧 **ü** [a](https://b.ch) ~~~",
            "* [ ]\n- [x]\n1. [ ]\n[ ]",
            "Title\n```\nunclosed **code**",
        ]
        for sample in samples {
            let text = sample as NSString
            let lines = NoteMarkdown.lines(of: text)
            var rebuilt = ""
            for (index, line) in lines.enumerated() {
                rebuilt += text.substring(with: line.range)
                let next = index + 1 < lines.count ? lines[index + 1].range.location : text.length
                rebuilt += text.substring(with: NSRange(
                    location: line.range.upperBound,
                    length: next - line.range.upperBound,
                ))
                for range in line.marks + line.spans.map(\.range) {
                    if range.location < line.range.location || range.upperBound > line.range.upperBound {
                        fail("a range outside its line in \(sample.prefix(30))")
                    }
                }
            }
            check(rebuilt, sample, "lines cover \(sample.prefix(30).debugDescription)")
        }
        // A long agent line is read in time.
        let long = String(repeating: "[a](b *c _d `e ", count: 7000) as NSString
        let start = Date()
        _ = NoteMarkdown.lines(of: long)
        check(Date().timeIntervalSince(start) < 2, true, "a 100,000 character line in under two seconds")
        // Many openers that nothing closes, then many closers of another kind.
        let runs = (String(repeating: "*a ", count: 30000) + String(repeating: "b_ ", count: 30000)) as NSString
        let runsStart = Date()
        _ = NoteMarkdown.lines(of: runs)
        check(Date().timeIntervalSince(runsStart) < 0.2, true, "unmatched runs stay linear")
        // Which lines open and close a block, whatever else changes.
        let fenced = NoteMarkdown.fenceSignature(in: "```swift\na\n```\n- [ ] b" as NSString)
        check(fenced, [true, true], "a block that opens and closes")
        check(
            NoteMarkdown.fenceSignature(in: "~~~swift\na\n```\n- [ ] b" as NSString) == fenced,
            false,
            "~~~ is not closed by ```: the blocks changed",
        )
        check(
            NoteMarkdown.fenceSignature(in: "```swift\nab\n```\n- [ ] bc" as NSString),
            fenced,
            "typing between fences keeps them",
        )
    }

    static func writesPlainText() {
        check(NoteMarkdown.plain("[x] 1. Justice League"), "1. Justice League", "bare box")
        check(NoteMarkdown.plain("- [ ] **milk**"), "milk", "box and bold")
        check(NoteMarkdown.plain("## Watch order"), "Watch order", "heading")
        check(NoteMarkdown.plain("1. [ ] a"), "1. a", "numbered box keeps its number")
        check(NoteMarkdown.plain("see [label](https://x.ch)"), "see label", "link label")
        check(NoteMarkdown.plain("> quoted"), "quoted", "quote")
        check(NoteMarkdown.plain("---"), "", "rule")
        check(NoteMarkdown.plain("snake_case"), "snake_case", "no marks")
    }

    // MARK: Editing

    static func continuesLists() {
        check(newline("- [ ] milk|"), "- [ ] milk\n- [ ] |", "a box continues")
        check(newline("- [x] milk|"), "- [x] milk\n- [ ] |", "unticked")
        check(newline("[x] 1. Justice League|"), "[x] 1. Justice League\n[ ] 2. |", "the number in the text goes up")
        check(newline("3. [x] c|"), "3. [x] c\n4. [ ] |", "a numbered box")
        check(newline("- a|"), "- a\n- |", "a bullet")
        check(newline("9) a|"), "9) a\n10) |", "a number")
        check(newline("  - a|"), "  - a\n  - |", "the indent stays")
        check(newline("> a|"), "> a\n> |", "a quote")
        check(newline("- [ ] mi|lk"), "- [ ] mi\n- [ ] |lk", "a row split in two")
        check(newline("- [ ] |"), "|", "an empty box ends the list")
        check(newline("[ ] 4. |"), "|", "a box with only its number ends too")
        check(newline("  - |"), "- |", "an empty nested row moves out first")
        check(newline("plain|"), nil, "plain text is left to the text view")
        check(newline("- [ ] milk|\n- [ ] eggs"), "- [ ] milk\n- [ ] |\n- [ ] eggs", "in the middle of a list")
        check(newline("```\n- a|\n```"), nil, "a list in a code block is code")
        check(newline("~~~\n- a|"), nil, "also when the block is never closed")
        check(format(.bullets, "```\n[a]\n```"), nil, "no format in a code block")
        check(format(.bold, "```\n[a]\n```"), nil, "nor inline")
        check(format(.bullets, "```\nx\n```\n[a\nb]"), "```\nx\n```\n[- a\n- b]", "after the block formats again")
        check(newline("```\nx\n```\n- a|"), "```\nx\n```\n- a\n- |", "after the block a list again")
    }

    static func removesMarks() {
        check(edit("- [ ] |milk", NoteEditing.deleteBackward), "|milk", "the box goes")
        check(edit("1. [ ] |milk", NoteEditing.deleteBackward), "1. |milk", "only the box of a numbered row")
        check(edit("- |milk", NoteEditing.deleteBackward), "|milk", "the bullet goes")
        check(edit("> |a", NoteEditing.deleteBackward), "|a", "the quote mark goes")
        check(edit("- [ ] m|ilk", NoteEditing.deleteBackward), nil, "inside the text Backspace is the text view's")
        check(edit("1. |a", NoteEditing.deleteBackward), nil, "a number is text")
        check(edit("```\n[ ] |a", NoteEditing.deleteBackward), nil, "in a code block a box is text")
    }

    static func togglesBoxes() {
        let text = "Movies\n[x] 1. Justice League\n- [ ] milk" as NSString
        let first = NSRange(location: 7, length: 3)
        guard let untick = NoteEditing.toggleBox(in: text, box: first) else { return fail("the box toggles") }
        let after = text.replacingCharacters(in: untick.range, with: untick.text)
        check(after, "Movies\n[ ] 1. Justice League\n- [ ] milk", "one character changes")
        check(untick.range.length, 1, "only the mark inside the box")
        let last = NSRange(location: 31, length: 3)
        let tick = NoteEditing.toggleBox(in: text, box: last)
            .map { text.replacingCharacters(in: $0.range, with: $0.text) }
        check(tick, "Movies\n[x] 1. Justice League\n- [x] milk", "an open box is ticked with x")
        check(NoteEditing.toggleBox(in: text, box: NSRange(location: 8, length: 3)), nil, "no box there")
        check(NoteEditing.toggleBox(in: "short" as NSString, box: first), nil, "the text changed in between")
    }

    static func keepsTheCaretOutOfFoldedMarks() {
        let text = "a\n- [ ] milk" as NSString
        check(NoteEditing.caret(3, in: text, previous: 2), 8, "forward past the box")
        check(NoteEditing.caret(7, in: text, previous: 8), 1, "back to the line before")
        check(NoteEditing.caret(2, in: text, previous: 1), 8, "the start of the row is folded too")
        check(NoteEditing.caret(9, in: text, previous: 8), 9, "inside the text it stays")
        let numbered = "1. [ ] a" as NSString
        check(NoteEditing.caret(4, in: numbered, previous: 3), 7, "a numbered box")
        check(NoteEditing.caret(4, in: numbered, previous: 7), 3, "back before the box, after the number")
        let crlf = "Title\r\n- item" as NSString
        check(NoteEditing.caret(7, in: crlf, previous: 9), 5, "back in front of a \\r\\n, not between")
    }

    static func appliesFormats() {
        check(
            format(.bullets, "[a\r\nb]"),
            "[- a\r\n- b]",
            "the lines keep their \\r\\n",
        )
        check(format(.checklist, "|milk"), "- [ ] |milk", "a line gets a box")
        check(format(.checklist, "- [ ] |milk"), "|milk", "and loses it")
        check(format(.checklist, "- |milk"), "- [ ] |milk", "a bullet keeps its mark")
        check(format(.checklist, "1. |a"), "1. [ ] |a", "a number stays")
        check(format(.checklist, "[a\nb]"), "[- [ ] a\n- [ ] b]", "several lines")
        check(format(.checklist, "[a\n\nb]"), "[- [ ] a\n\n- [ ] b]", "empty lines between stay empty")
        check(format(.checked, "[- [ ] a\n- [x] b]"), "[- [x] a\n- [x] b]", "Mark as Checked ticks all")
        check(format(.checked, "[- [x] a\n- [x] b]"), "[- [ ] a\n- [ ] b]", "and unticks all")
        check(format(.bullets, "|a"), "- |a", "a bullet")
        check(format(.bullets, "- |a"), "|a", "no bullet")
        check(format(.numbers, "[a\nb]"), "[1. a\n2. b]", "numbers")
        check(format(.heading, "|Watch order"), "## |Watch order", "heading")
        check(format(.subheading, "## |Watch"), "### |Watch", "subheading")
        check(format(.body, "## |Watch"), "|Watch", "body")
        check(format(.title, "- [ ] |a"), "# |a", "a heading drops the box")
        check(format(.indent, "- |a"), "  - |a", "indent")
        check(format(.outdent, "  - |a"), "- |a", "outdent")
        check(format(.bold, "a wo|rd here"), "a **wo|rd** here", "bold on the word at the caret")
        check(format(.bold, "a **wo|rd** here"), "a wo|rd here", "and off again")
        check(format(.bold, "a [word] here"), "a **[word]** here", "bold on a selection")
        check(format(.bold, "a [**word**] here"), "a [word] here", "off on a selection with its marks")
        check(format(.italic, "a [ word ] b"), "a  *[word]*  b", "spaces stay outside")
        check(format(.italic, "x |"), "x *|*", "an empty pair at a space")
        check(format(.strikethrough, "[a]"), "~~[a]~~", "strikethrough")
        check(format(.code, "[ls]"), "`[ls]`", "code")
        check(format(.italic, "***wo|rd***"), "**wo|rd**", "italic off a bold italic word")
        check(format(.bold, "[a\nb]"), nil, "inline marks stay on one line")
        check(tab("- [ ] |a", outdent: false), "  - [ ] |a", "Tab moves a row in")
        check(tab("  - [ ] |a", outdent: true), "- [ ] |a", "Shift-Tab out")
        check(tab("pla|in", outdent: false), nil, "Tab in plain text is a tab")
    }

    // MARK: Helpers

    static func isBullet(_ kind: NoteMarkdown.Kind) -> Bool {
        if case .bullet = kind { return true }
        return false
    }

    enum Style: Hashable {
        case bold, italic, boldItalic, strike, code, link
    }

    // The styled spans of one line after a title, by style.
    static func spans(_ line: String) -> [Style: String] {
        let text = "Title\n\(line)" as NSString
        let parsed = NoteMarkdown.lines(of: text)[1]
        var out: [Style: String] = [:]
        for span in parsed.spans {
            let style: Style = switch span.style {
            case .bold: .bold
            case .italic: .italic
            case .boldItalic: .boldItalic
            case .strike: .strike
            case .code: .code
            case .link: .link
            }
            out[style] = text.substring(with: span.range)
        }
        return out
    }

    // A text with the caret as `|` or the selection in `[` and `]`, and back.
    static func marked(_ string: String) -> (NSString, NSRange) {
        var text = string
        if let caret = text.firstIndex(of: "|") {
            let location = (String(text[..<caret]) as NSString).length
            text.remove(at: caret)
            return (text as NSString, NSRange(location: location, length: 0))
        }
        guard let open = text.firstIndex(of: "["), let close = text.lastIndex(of: "]") else {
            return (text as NSString, NSRange(location: (text as NSString).length, length: 0))
        }
        let start = (String(text[..<open]) as NSString).length
        let end = (String(text[..<close]) as NSString).length - 1
        text.remove(at: close)
        text.remove(at: open)
        return (text as NSString, NSRange(location: start, length: end - start))
    }

    static func shown(_ text: NSString, _ selection: NSRange) -> String {
        let string = NSMutableString(string: text)
        if selection.length == 0 {
            string.insert("|", at: selection.location)
        } else {
            string.insert("]", at: selection.upperBound)
            string.insert("[", at: selection.location)
        }
        return string as String
    }

    static func applied(_ edit: NoteEdit?, to text: NSString) -> String? {
        guard let edit else { return nil }
        let after = text.replacingCharacters(in: edit.range, with: edit.text) as NSString
        return shown(after, edit.selection)
    }

    static func edit(_ marked: String, _ action: (NSString, NSRange) -> NoteEdit?) -> String? {
        let (text, selection) = Self.marked(marked)
        return applied(action(text, selection), to: text)
    }

    static func newline(_ marked: String) -> String? {
        edit(marked, NoteEditing.newline)
    }

    static func format(_ format: NoteFormat, _ marked: String) -> String? {
        edit(marked) { NoteEditing.apply(format, to: $0, selection: $1) }
    }

    static func tab(_ marked: String, outdent: Bool) -> String? {
        edit(marked) { NoteEditing.tab(in: $0, selection: $1, outdent: outdent) }
    }

    static func check<T: Equatable>(_ actual: T, _ expected: T, _ what: String, line: Int = #line) {
        checks += 1
        if actual != expected {
            failures += 1
            print("FAIL line \(line): \(what)\n  expected: \(expected)\n  actual:   \(actual)")
        }
    }

    static func fail(_ what: String, line: Int = #line) {
        checks += 1
        failures += 1
        print("FAIL line \(line): \(what)")
    }
}
