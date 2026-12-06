import SwiftUI
#if os(iOS)
import UIKit

typealias NativeFont = UIFont
typealias NativeColor = UIColor
#else
import AppKit

typealias NativeFont = NSFont
typealias NativeColor = NSColor
#endif

extension NSAttributedString.Key {
    // On the folded marks in front of a row: what the editor draws over them (`NoteRowMark`).
    static let noteRow = NSAttributedString.Key("PendenzNoteRow")
}

// What is drawn in front of a row instead of its marks.
enum NoteRowMark: Int {
    case bullet = 0
    case open = 1
    case checked = 2
}

// How the editor shows the markdown of a note: the attributes of each line, worked out from
// `NoteMarkdown`. Only attributes: the characters stay as typed. Marks are folded by giving
// them no color and taking their width back with kerning, so the caret keeps the height of the
// line, and the marks of the line being edited are shown dimmed instead.
@MainActor
struct NoteTextStyle {
    let body: NativeFont
    let title: NativeFont
    let headings: [NativeFont]
    let mono: NativeFont
    // The width the folded box takes, and the bullet.
    let boxWidth: CGFloat
    let bulletWidth: CGFloat
    let indentStep: CGFloat

    #if os(iOS)
    init(traits: UITraitCollection) {
        func font(_ style: UIFont.TextStyle, bold: Bool = false) -> UIFont {
            let base = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
            return bold ? Self.with(.traitBold, base) : base
        }
        body = font(.body)
        title = font(.title1, bold: true)
        headings = [font(.title2, bold: true), font(.title3, bold: true), font(.headline)]
        mono = UIFont.monospacedSystemFont(ofSize: body.pointSize * 0.92, weight: .regular)
        boxWidth = (body.lineHeight * 1.35).rounded()
        bulletWidth = (body.lineHeight * 1.0).rounded()
        indentStep = (body.lineHeight * 1.2).rounded()
    }
    #else
    init() {
        func font(_ style: NSFont.TextStyle, bold: Bool = false) -> NSFont {
            let base = NSFont.preferredFont(forTextStyle: style)
            return bold ? Self.with(.bold, base) : base
        }
        body = font(.body)
        title = font(.title1, bold: true)
        headings = [font(.title2, bold: true), font(.title3, bold: true), font(.headline)]
        mono = NSFont.monospacedSystemFont(ofSize: body.pointSize * 0.92, weight: .regular)
        let lineHeight = body.ascender - body.descender + body.leading
        boxWidth = (lineHeight * 1.35).rounded()
        bulletWidth = (lineHeight * 1.0).rounded()
        indentStep = (lineHeight * 1.2).rounded()
    }
    #endif

    // MARK: Colors

    #if os(iOS)
    static let text = UIColor.label
    static let secondary = UIColor.secondaryLabel
    static let marks = UIColor.tertiaryLabel
    static let codeGround = UIColor.tertiarySystemFill
    #else
    static let text = NSColor.labelColor
    static let secondary = NSColor.secondaryLabelColor
    static let marks = NSColor.tertiaryLabelColor
    static let codeGround = NSColor.quaternarySystemFill
    #endif

    // MARK: Lines

    func font(for kind: NoteMarkdown.Kind) -> NativeFont {
        switch kind {
        case .title: title
        case let .heading(level): headings[min(level, 3) - 1]
        case .code, .fence: mono
        default: body
        }
    }

    // What typing at the end of a line of this kind writes with: the line's own look, never
    // the folded marks before the caret.
    func typingAttributes(for line: NoteMarkdown.Line) -> [NSAttributedString.Key: Any] {
        [
            .font: font(for: line.kind),
            .foregroundColor: color(for: line.kind),
            .paragraphStyle: paragraph(for: line, in: nil),
        ]
    }

    private func color(for kind: NoteMarkdown.Kind) -> NativeColor {
        switch kind {
        case let .task(checked, _, _): checked ? Self.secondary : Self.text
        case .quote: Self.secondary
        case .rule, .fence: Self.marks
        default: Self.text
        }
    }

    // The indent of a row comes from its paragraph, not from its spaces, which are folded: a
    // wrapped row then lines up under its text, past its box, bullet or number.
    private func paragraph(for line: NoteMarkdown.Line, in text: NSString?) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        let start = CGFloat(line.level) * indentStep
        style.firstLineHeadIndent = start
        style.headIndent = start
        switch line.kind {
        case let .task(_, marker, _):
            var shown: CGFloat = 0
            if let text, marker.location > line.indent.upperBound {
                // The number of `1. [ ]` stays in front of the box.
                let number = text.substring(with: NSRange(
                    location: line.indent.upperBound,
                    length: marker.location - line.indent.upperBound,
                ))
                shown = width(of: number, in: body)
            }
            style.headIndent = start + shown + boxWidth
            style.paragraphSpacing = (body.pointSize * 0.3).rounded()
        case .bullet:
            style.headIndent = start + bulletWidth
        case let .numbered(marker, _, _):
            if let text { style.headIndent = start + width(of: text.substring(with: marker), in: body) }
        case .title, .heading:
            style.paragraphSpacingBefore = line.range.location == 0 ? 0 : (body.pointSize * 0.4).rounded()
            style.paragraphSpacing = (body.pointSize * 0.15).rounded()
        default:
            break
        }
        return style
    }

    // Writes the look of one line into the text, from its start to the start of the next line.
    // `isActive` is true for a line the selection is on: its marks show, dimmed.
    func apply(_ line: NoteMarkdown.Line, to storage: NSTextStorage, isActive: Bool) {
        let text = storage.string as NSString
        let end = NoteMarkdown.nextLineStart(in: text, after: line.range.upperBound)
        let whole = NSRange(location: line.range.location, length: min(end, text.length) - line.range.location)
        guard whole.length > 0 else { return }
        let lineFont = font(for: line.kind)
        storage.setAttributes([
            .font: lineFont,
            .foregroundColor: color(for: line.kind),
            .paragraphStyle: paragraph(for: line, in: text),
        ], range: whole)

        for span in line.spans {
            switch span.style {
            case .bold: storage.addAttribute(
                    .font,
                    value: Self.with(bold: true, italic: false, lineFont),
                    range: span.range,
                )
            case .italic: storage.addAttribute(
                    .font,
                    value: Self.with(bold: false, italic: true, lineFont),
                    range: span.range,
                )
            case .boldItalic: storage.addAttribute(
                    .font,
                    value: Self.with(bold: true, italic: true, lineFont),
                    range: span.range,
                )
            case .strike:
                storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.range)
            case .code:
                storage.addAttributes([.font: mono, .backgroundColor: Self.codeGround], range: span.range)
            case let .link(url):
                storage.addAttributes(
                    [.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue],
                    range: span.range,
                )
            }
        }

        switch line.kind {
        case let .task(checked, marker, _):
            fold(line.indent, in: storage, font: body)
            fold(marker, in: storage, font: body, to: boxWidth)
            storage.addAttribute(.noteRow, value: (checked ? NoteRowMark.checked : .open).rawValue, range: marker)
        case let .bullet(marker):
            fold(line.indent, in: storage, font: body)
            fold(marker, in: storage, font: body, to: bulletWidth)
            storage.addAttribute(.noteRow, value: NoteRowMark.bullet.rawValue, range: marker)
        case .code, .fence:
            break
        default:
            fold(line.indent, in: storage, font: lineFont)
        }
        for mark in line.marks {
            if isActive {
                storage.addAttributes([.foregroundColor: Self.marks], range: mark)
                storage.removeAttribute(.link, range: mark)
                storage.removeAttribute(.underlineStyle, range: mark)
            } else {
                fold(mark, in: storage, font: lineFont)
            }
        }
    }

    // Makes the characters in `range` invisible and `width` wide together, zero by default.
    private func fold(_ range: NSRange, in storage: NSTextStorage, font: NativeFont, to width: CGFloat = 0) {
        guard range.length > 0 else { return }
        let text = storage.string as NSString
        storage.addAttribute(.foregroundColor, value: NativeColor.clear, range: range)
        storage.removeAttribute(.link, range: range)
        storage.removeAttribute(.underlineStyle, range: range)
        storage.removeAttribute(.strikethroughStyle, range: range)
        storage.removeAttribute(.backgroundColor, range: range)
        var index = range.location
        while index < range.upperBound {
            let character = text.rangeOfComposedCharacterSequence(at: index)
            let piece = NSRange(
                location: character.location,
                length: min(character.upperBound, range.upperBound) - character.location,
            )
            let charFont = storage.attribute(.font, at: piece.location, effectiveRange: nil) as? NativeFont ?? font
            let advance = self.width(of: text.substring(with: piece), in: charFont)
            let isLast = piece.upperBound >= range.upperBound
            storage.addAttribute(.kern, value: (isLast ? width : 0) - advance, range: piece)
            index = piece.upperBound
        }
    }

    // MARK: Fonts

    private func width(of string: String, in font: NativeFont) -> CGFloat {
        (string as NSString).size(withAttributes: [.font: font]).width
    }

    #if os(iOS)
    private static func with(_ trait: UIFontDescriptor.SymbolicTraits, _ font: UIFont) -> UIFont {
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(trait))
        else { return font }
        return UIFont(descriptor: descriptor, size: 0)
    }

    static func with(bold: Bool, italic: Bool, _ font: UIFont) -> UIFont {
        var traits: UIFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        return with(traits, font)
    }
    #else
    private static func with(_ trait: NSFontDescriptor.SymbolicTraits, _ font: NSFont) -> NSFont {
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(trait))
        return NSFont(descriptor: descriptor, size: 0) ?? font
    }

    static func with(bold: Bool, italic: Bool, _ font: NSFont) -> NSFont {
        var traits: NSFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.bold) }
        if italic { traits.insert(.italic) }
        return with(traits, font)
    }
    #endif
}
