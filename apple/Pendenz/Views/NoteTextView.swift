import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// The handle through which the format controls and the menu commands reach the open note's
// editor. Missing from the scene while no note text is on screen.
@MainActor
@Observable
final class NoteEditorController {
    // True while the text view has the keyboard: the format commands work on its selection.
    fileprivate(set) var isEditing = false
    @ObservationIgnored fileprivate weak var coordinator: NoteTextCoordinator?

    func perform(_ format: NoteFormat) {
        coordinator?.perform(format)
    }
}

extension FocusedValues {
    @Entry var noteEditor: NoteEditorController?
}

// The text of a note as Apple's Notes shows it: boxes to tick, headings, bold, lists, while the
// characters stay the markdown as typed. A `UITextView` or `NSTextView` on TextKit 2: SwiftUI's
// `TextEditor` can neither draw a box nor take Return or a tap on a box (see docs/design.md).
//
// `text` is written only from the text view's own changes, typed or made by a command, and the
// text view takes `text` only when it differs from what it last reported. `session` changes
// when another note is opened: the text view then starts over with its selection and undo,
// also when the two notes hold the same text.
struct NoteTextView {
    @Binding var text: String
    let session: Int
    let isEditable: Bool
    @Binding var isFocused: Bool
    @Binding var selectedText: String?
    let controller: NoteEditorController
    // The format bar over the keyboard, on the iPhone layout.
    var showsKeyboardBar = false

    func makeCoordinator() -> NoteTextCoordinator {
        NoteTextCoordinator(self)
    }
}

// MARK: - The work both platforms share

@MainActor
final class NoteTextCoordinator: NSObject {
    var parent: NoteTextView
    weak var textView: NativeNoteTextView?
    private var session: Int?
    // What the text view holds, as last reported to `text` or taken from it.
    private var known = ""
    fileprivate var style: NoteTextStyle?
    // The lines the selection is on while the text view has the keyboard. Their marks show.
    private var activeLines: NSRange?
    private var previousCaret = 0
    // What changed since the text was last styled, in the text as it is now.
    private var pending: NSRange?
    private var fences: [Bool] = []
    // Counts the texts loaded from outside. A box drawn for one of them does nothing in another.
    private(set) var generation = 0
    // The selected text this editor last handed to Turn Selection into Item.
    private var published: String?
    // True while the coordinator changes the text view itself: its callbacks are not news.
    private var isUpdating = false
    // True while an edit made here goes into the text view, which asks its delegate about it.
    private var isApplying = false
    fileprivate var rows: [Int: NoteRowView] = [:]

    init(_ parent: NoteTextView) {
        self.parent = parent
    }

    var storage: NSTextStorage? {
        textView?.textStorage
    }

    // MARK: From SwiftUI

    func update(from parent: NoteTextView) {
        self.parent = parent
        parent.controller.coordinator = self
        guard let textView else { return }
        textView.isEditable = parent.isEditable
        textView.showKeyboardBar(parent.showsKeyboardBar, editor: parent.controller)
        if session != parent.session {
            session = parent.session
            load(parent.text, keepingSelection: false)
        } else if parent.text != known {
            // Another device, or the first sync: the text was set from outside.
            load(parent.text, keepingSelection: true)
        }
        textView.focus(parent.isFocused)
    }

    private func load(_ text: String, keepingSelection: Bool) {
        guard let textView, let storage else { return }
        isUpdating = true
        defer { isUpdating = false }
        let selection = textView.selection
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
        storage.endEditing()
        known = text
        pending = nil
        generation += 1
        textView.undoManager?.removeAllActions()
        let length = (text as NSString).length
        textView.selection = keepingSelection
            ? NSRange(location: min(selection.location, length), length: 0)
            : NSRange(location: 0, length: 0)
        previousCaret = textView.selection.location
        restyle(nil)
        textView.setNeedsRowLayout()
        // The selection is gone with the old text, without a callback: so is what Turn
        // Selection into Item would take. Not within SwiftUI's update.
        Task { @MainActor [weak self] in self?.publishSelection() }
    }

    // MARK: Changes

    // From the text storage: which characters changed, to style them again once the change is
    // complete.
    func storageEdited(_ range: NSRange, delta: Int) {
        guard !isUpdating else { return }
        if pending == nil {
            pending = range
        } else {
            // Two changes before one was styled: rare, so all of it.
            pending = NSRange(location: 0, length: storage?.length ?? 0)
        }
        _ = delta
    }

    // After every change of the text, typed or made here.
    func textChanged() {
        guard let textView, let storage else { return }
        let current = storage.string
        // While a character is composed (a dead key, a Japanese input) its line keeps its look:
        // changing the attributes under it would end the composition.
        // Nor is the text handed on before the composition ends: a pause could save a
        // character that was never chosen. The end of the composition is a change too.
        if textView.isComposing {
            textView.setNeedsRowLayout()
            return
        }
        restyle(pending)
        pending = nil
        if current != known {
            known = current
            parent.text = current
        }
        updateTyping()
        textView.setNeedsRowLayout()
    }

    func selectionChanged() {
        guard let textView, !isUpdating, !textView.isComposing else { return }
        // A composition that ended without a change of its own.
        if storage?.string != known { textChanged() }
        var selection = textView.selection
        if selection.length == 0, let storage {
            let caret = NoteEditing.caret(selection.location, in: storage.string as NSString, previous: previousCaret)
            if caret != selection.location {
                selection = NSRange(location: caret, length: 0)
                isUpdating = true
                textView.selection = selection
                isUpdating = false
            }
        }
        previousCaret = selection.location
        updateActiveLines()
        updateTyping()
        publishSelection()
    }

    // The editor goes away (a lock that closes): its selection with it.
    func clearSelection() {
        guard published != nil else { return }
        let selectedText = parent.$selectedText
        let count = Self.publications
        // Only when no editor has handed on a selection since: a new one may have its own.
        Task { @MainActor in
            if Self.publications == count, selectedText.wrappedValue != nil { selectedText.wrappedValue = nil }
        }
    }

    // Counts the selections handed on by every editor.
    private static var publications = 0

    // What Turn Selection into Item takes: the selected text, or nothing.
    private func publishSelection() {
        var selected: String?
        if let textView, let storage, textView.selection.length > 0,
           textView.selection.upperBound <= storage.length
        {
            let picked = (storage.string as NSString).substring(with: textView.selection)
            if !picked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { selected = picked }
        }
        published = selected
        if parent.selectedText != selected {
            parent.selectedText = selected
            Self.publications += 1
        }
    }

    func editingChanged(_ isEditing: Bool) {
        if let textView, !textView.isComposing, storage?.string != known { textChanged() }
        parent.controller.isEditing = isEditing
        if parent.isFocused != isEditing { parent.isFocused = isEditing }
        updateActiveLines()
    }

    // The marks of the lines with the selection show while the text view has the keyboard.
    private func updateActiveLines() {
        guard let textView, let storage else { return }
        var active: NSRange?
        if textView.isEditingText {
            let text = storage.string as NSString
            let selection = textView.selection
            let start = NoteMarkdown.lineStart(in: text, at: selection.location)
            let end = NoteMarkdown.lineEnd(in: text, from: NoteMarkdown.lineStart(in: text, at: selection.upperBound))
            active = NSRange(location: start, length: end - start)
        }
        guard active != activeLines else { return }
        let old = activeLines
        activeLines = active
        for range in [old, active].compactMap(\.self) where range.upperBound <= storage.length {
            restyle(range, alone: true)
        }
        textView.setNeedsRowLayout()
    }

    // What the next typed character looks like: the line's own look, never that of a folded
    // mark in front of the caret.
    private func updateTyping() {
        guard let textView, let storage, let style else { return }
        let text = storage.string as NSString
        let line = NoteMarkdown.line(at: textView.selection.location, in: text)
        textView.typingAttributes = style.typingAttributes(for: line)
    }

    // MARK: Style

    // Styles the lines that `range` touches, or every line. A change can make another line the
    // title or open a code block, so those cases read on.
    func restyle(_ range: NSRange?, alone: Bool = false) {
        guard let storage, let style else { return }
        let text = storage.string as NSString
        let fences = NoteMarkdown.fenceSignature(in: text)
        var lines: [NoteMarkdown.Line] = []
        if let range, alone || fences == self.fences {
            var start = NoteMarkdown.lineStart(in: text, at: min(range.location, text.length))
            var state = NoteMarkdown.state(before: start, in: text)
            // A change at or before the title also styles the lines up to the second one with
            // text, which may have been the title until now.
            var end = range.upperBound
            if !alone, !state.hasTitle { end = max(end, secondLineWithText(in: text)) }
            var count = 0
            while start <= text.length {
                let lineEnd = NoteMarkdown.lineEnd(in: text, from: start)
                let line = NoteMarkdown.parse(text, NSRange(location: start, length: lineEnd - start), state: &state)
                lines.append(line)
                count += 1
                // One line past the change as well: a line joined or split moves its look.
                if line.range.location > end || (alone && line.range.upperBound >= end) { break }
                start = NoteMarkdown.nextLineStart(in: text, after: lineEnd)
            }
        } else {
            lines = NoteMarkdown.lines(of: text)
        }
        self.fences = fences
        let wasUpdating = isUpdating
        isUpdating = true
        storage.beginEditing()
        for line in lines {
            style.apply(line, to: storage, isActive: isActive(line))
        }
        storage.endEditing()
        isUpdating = wasUpdating
    }

    private func isActive(_ line: NoteMarkdown.Line) -> Bool {
        guard let active = activeLines else { return false }
        return line.range.location <= active.upperBound && line.range.upperBound >= active.location
    }

    private func secondLineWithText(in text: NSString) -> Int {
        var found = 0
        var start = 0
        while start <= text.length {
            let end = NoteMarkdown.lineEnd(in: text, from: start)
            if (start ..< end).contains(where: { !NoteMarkdown.isSpace(text.character(at: $0)) }) {
                found += 1
                if found == 2 { return end }
            }
            start = NoteMarkdown.nextLineStart(in: text, after: end)
        }
        return text.length
    }

    func styleChanged(_ new: NoteTextStyle) {
        style = new
        restyle(nil)
        textView?.setNeedsRowLayout()
    }

    // MARK: Edits made here

    // Applies one change as the text view's own, so it is one step for undo.
    func apply(_ edit: NoteEdit) {
        guard let textView else { return }
        isApplying = true
        textView.replace(edit.range, with: edit.text)
        isApplying = false
        if edit.selection.location != NSNotFound {
            textView.selection = edit.selection
            previousCaret = edit.selection.location
        }
        textChanged()
        selectionChanged()
    }

    func perform(_ format: NoteFormat) {
        guard let textView, let storage, parent.isEditable, !textView.isComposing else { return }
        if !textView.isEditingText { textView.focus(true) }
        let text = storage.string as NSString
        if let edit = NoteEditing.apply(format, to: text, selection: textView.selection) { apply(edit) }
    }

    // A tap on a box. `line` is the text of its row when the box was drawn, `generation` the
    // text it was drawn for: a tap meant for a row that changed since, or for another note,
    // does nothing.
    func toggle(box: NSRange, line: String, generation: Int) {
        guard let storage, let textView, parent.isEditable, !textView.isComposing,
              generation == self.generation else { return }
        let text = storage.string as NSString
        guard box.upperBound <= text.length else { return }
        let start = NoteMarkdown.lineStart(in: text, at: box.location)
        let current = text.substring(with: NSRange(
            location: start,
            length: NoteMarkdown.lineEnd(in: text, from: start) - start,
        ))
        // Unit by unit: `==` on strings would take a composed and a decomposed accent as equal.
        guard current.utf16.elementsEqual(line.utf16),
              let edit = NoteEditing.toggleBox(in: text, box: box) else { return }
        let selection = textView.selection
        apply(edit)
        textView.selection = selection
    }

    // Return, Backspace and Tab, before the text view handles them. True when handled here.
    func handleKey(_ key: NoteKey) -> Bool {
        guard let textView, let storage, !textView.isComposing, !isApplying else { return false }
        let text = storage.string as NSString
        let selection = textView.selection
        let edit: NoteEdit? = switch key {
        case .newline: NoteEditing.newline(in: text, selection: selection)
        case .deleteBackward: NoteEditing.deleteBackward(in: text, selection: selection)
        case .tab: NoteEditing.tab(in: text, selection: selection, outdent: false)
        case .backtab: NoteEditing.tab(in: text, selection: selection, outdent: true)
        }
        guard let edit else { return false }
        apply(edit)
        return true
    }

    // MARK: Rows

    // The boxes and bullets of the rows on screen, from where TextKit laid out their marks.
    func rowPlaces() -> [NoteRowPlace] {
        guard let textView, let storage, let style,
              let layout = textView.textLayoutManager, let content = layout.textContentManager else { return [] }
        let text = storage.string as NSString
        let origin = textView.textOrigin
        let documentStart = content.documentRange.location
        // What is on screen, in the text container's terms, and a screen above and below. Not
        // TextKit's viewport, which can lag behind a scroll by one layout pass.
        let visible = textView.visibleTextRect
        let area = visible.offsetBy(dx: -origin.x, dy: -origin.y).insetBy(dx: 0, dy: -max(visible.height, 200))
        layout.ensureLayout(for: area)
        let first = layout.textLayoutFragment(for: CGPoint(x: 0, y: max(0, area.minY)))
        var places: [NoteRowPlace] = []
        layout.enumerateTextLayoutFragments(
            from: first?.rangeInElement.location ?? documentStart,
            options: [.ensuresLayout],
        ) { fragment in
            if fragment.layoutFragmentFrame.minY > area.maxY { return false }
            let range = fragment.rangeInElement
            let start = content.offset(from: documentStart, to: range.location)
            let length = content.offset(from: range.location, to: range.endLocation)
            let paragraph = NSIntersectionRange(
                NSRange(location: start, length: length),
                NSRange(location: 0, length: text.length),
            )
            guard paragraph.length > 0, let first = fragment.textLineFragments.first else { return true }
            var found: (location: Int, mark: NoteRowMark)?
            storage.enumerateAttribute(.noteRow, in: paragraph) { value, range, stop in
                if let raw = value as? Int, let mark = NoteRowMark(rawValue: raw) {
                    found = (range.location, mark)
                    stop.pointee = true
                }
            }
            guard let found else { return true }
            let frame = fragment.layoutFragmentFrame
            let bounds = first.typographicBounds
            let x = frame.minX + bounds.minX + first.locationForCharacter(at: found.location - start).x
            let lineFrame = CGRect(
                x: origin.x + x,
                y: origin.y + frame.minY + bounds.minY,
                width: found.mark == .bullet ? style.bulletWidth : style.boxWidth,
                height: bounds.height,
            )
            let line = NoteMarkdown.plainLine(at: found.location, in: text)
            var box = NSRange(location: NSNotFound, length: 0)
            if case let .task(_, _, found) = line.kind { box = found }
            places.append(NoteRowPlace(
                generation: generation,
                mark: found.mark,
                frame: lineFrame,
                box: box,
                line: text.substring(with: line.range),
                label: NoteMarkdown.plain(text.substring(with: line.range)),
            ))
            return true
        }
        return places
    }
}

enum NoteKey {
    case newline, deleteBackward, tab, backtab
}

// Where a box or a bullet goes, and what it stands for.
struct NoteRowPlace {
    var generation: Int
    var mark: NoteRowMark
    var frame: CGRect
    var box: NSRange
    var line: String
    var label: String
}

// MARK: - iOS

#if os(iOS)
extension NoteTextView: UIViewRepresentable {
    func makeUIView(context: Context) -> NoteTextContainer {
        let container = NoteTextContainer()
        let textView = context.coordinator.makeTextView()
        container.install(textView)
        context.coordinator.update(from: self)
        return container
    }

    func updateUIView(_: NoteTextContainer, context: Context) {
        context.coordinator.update(from: self)
    }

    static func dismantleUIView(_: NoteTextContainer, coordinator: NoteTextCoordinator) {
        coordinator.dismantle()
    }
}

typealias NativeNoteTextView = NoteUITextView

// Holds the text view. VoiceOver finds the boxes as the text view's own children.
final class NoteTextContainer: UIView {
    private(set) var textView: NoteUITextView?

    func install(_ textView: NoteUITextView) {
        self.textView = textView
        textView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textView)
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: trailingAnchor),
            textView.topAnchor.constraint(equalTo: topAnchor),
            textView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

final class NoteUITextView: UITextView {
    weak var coordinator: NoteTextCoordinator?

    var selection: NSRange {
        get { selectedRange }
        set { selectedRange = newValue }
    }

    var isComposing: Bool {
        markedTextRange != nil
    }

    var isEditingText: Bool {
        isFirstResponder
    }

    var textOrigin: CGPoint {
        CGPoint(x: textContainerInset.left, y: textContainerInset.top)
    }

    var visibleTextRect: CGRect {
        bounds
    }

    private var lastSize = CGSize.zero

    func focus(_ isFocused: Bool) {
        guard isFocused != isFirstResponder, window != nil else { return }
        // Not within SwiftUI's update.
        Task { @MainActor in
            if isFocused { _ = self.becomeFirstResponder() } else { _ = self.resignFirstResponder() }
        }
    }

    func replace(_ range: NSRange, with text: String) {
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length),
              let textRange = textRange(from: start, to: end) else { return }
        replace(textRange, withText: text)
    }

    func setNeedsRowLayout() {
        setNeedsLayout()
    }

    func showKeyboardBar(_ isShown: Bool, editor: NoteEditorController) {
        guard isShown != (inputAccessoryView != nil) else { return }
        inputAccessoryView = isShown ? NoteKeyboardAccessory(editor: editor) { [weak self] in
            _ = self?.resignFirstResponder()
        } : nil
        if isFirstResponder { reloadInputViews() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The keyboard took room from the text: the row with the caret stays in sight.
        if bounds.size != lastSize {
            lastSize = bounds.size
            if isFirstResponder { scrollRangeToVisible(selectedRange) }
        }
        coordinator?.layoutRows()
    }

    override var keyCommands: [UIKeyCommand]? {
        let backtab = UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(backtab))
        backtab.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [backtab]
    }

    @objc private func backtab() {
        _ = coordinator?.handleKey(.backtab)
    }
}

extension NoteTextCoordinator: UITextViewDelegate, NSTextStorageDelegate {
    func makeTextView() -> NoteUITextView {
        let textView = NoteUITextView(usingTextLayoutManager: true)
        textView.coordinator = self
        textView.delegate = self
        textView.textStorage.delegate = self
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 16, bottom: 16, right: 16)
        textView.textContainer.lineFragmentPadding = 0
        textView.allowsEditingTextAttributes = false
        // `--` and `---` are markdown, not a dash.
        textView.smartDashesType = .no
        textView.showsHorizontalScrollIndicator = false
        textView.linkTextAttributes = [
            .foregroundColor: UIColor.label,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        textView.accessibilityLabel = String(localized: "Note text")
        textView.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { [weak self] (
            view: NoteUITextView,
            _,
        ) in
            self?.styleChanged(NoteTextStyle(traits: view.traitCollection))
        }
        self.textView = textView
        style = NoteTextStyle(traits: textView.traitCollection)
        return textView
    }

    func dismantle() {
        for row in rows.values {
            row.removeFromSuperview()
        }
        rows = [:]
        parent.controller.isEditing = false
        clearSelection()
        textView?.undoManager?.removeAllActions()
        textView?.coordinator = nil
        textView = nil
    }

    nonisolated func textStorage(
        _: NSTextStorage,
        didProcessEditing editedMask: NSTextStorage.EditActions,
        range editedRange: NSRange,
        changeInLength delta: Int,
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated { storageEdited(editedRange, delta: delta) }
    }

    func textView(_: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard let textView else { return true }
        // Only a key at the selection: a replacement elsewhere (a correction, dictation) is the
        // text view's own.
        let atSelection = range == textView.selection
        switch text {
        case "\n" where atSelection: return !handleKey(.newline)
        case "\t" where atSelection: return !handleKey(.tab)
        case "" where range.length == 1 && textView.selection == NSRange(location: range.upperBound, length: 0):
            return !handleKey(.deleteBackward)
        default: return true
        }
    }

    func textViewDidChange(_: UITextView) {
        textChanged()
    }

    func textViewDidChangeSelection(_: UITextView) {
        selectionChanged()
    }

    func textViewDidBeginEditing(_: UITextView) {
        editingChanged(true)
    }

    func textViewDidEndEditing(_: UITextView) {
        editingChanged(false)
    }

    // A link opens only for the schemes in `Links`; anything else stays text.
    func textView(_: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
        if case let .link(url) = textItem.content, !Links.opens(url) { return nil }
        return defaultAction
    }

    func layoutRows() {
        guard let textView else { return }
        let places = rowPlaces()
        var kept: [Int: NoteRowView] = [:]
        for place in places {
            let key = Int(place.frame.minY.rounded())
            let view = rows.removeValue(forKey: key) ?? NoteRowView(coordinator: self)
            view.show(place, style: style)
            if view.superview !== textView { textView.addSubview(view) }
            kept[key] = view
        }
        for view in rows.values {
            view.removeFromSuperview()
        }
        rows = kept
    }
}

// The view over the keyboard that holds `NoteKeyboardBar`.
final class NoteKeyboardAccessory: UIView {
    init(editor: NoteEditorController, dismiss: @escaping () -> Void) {
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 56))
        autoresizingMask = .flexibleWidth
        let host = UIHostingController(rootView: NoteKeyboardBar(editor: editor, dismiss: dismiss))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.view.topAnchor.constraint(equalTo: topAnchor),
            host.view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 56)
    }
}

// A box to tick or a bullet, over the folded marks of its row.
final class NoteRowView: UIButton {
    private weak var coordinator: NoteTextCoordinator?
    private var place: NoteRowPlace?
    private var pressed: NoteRowPlace?

    init(coordinator: NoteTextCoordinator) {
        self.coordinator = coordinator
        super.init(frame: .zero)
        // The row is the one under the finger when it came down: the button can be given
        // another row while it is held, after a sync or another note.
        addAction(UIAction { [weak self] _ in self?.pressed = self?.place }, for: .touchDown)
        addAction(UIAction { [weak self] _ in self?.pressed = nil }, for: [.touchCancel, .touchUpOutside])
        addAction(UIAction { [weak self] _ in self?.tapped() }, for: .primaryActionTriggered)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(_ place: NoteRowPlace, style: NoteTextStyle?) {
        self.place = place
        let size = (style?.body.pointSize ?? 17)
        // The box is as tall as a finger needs, centered on its row.
        let height = max(place.frame.height, 30)
        frame = CGRect(
            x: place.frame.minX - 8,
            y: place.frame.midY - height / 2,
            width: place.frame.width + 4,
            height: height,
        )
        switch place.mark {
        case .bullet:
            setImage(
                UIImage(
                    systemName: "circle.fill",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: size * 0.3),
                ),
                for: .normal,
            )
            tintColor = .label
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        case .open, .checked:
            let checked = place.mark == .checked
            let symbol = UIImage.SymbolConfiguration(pointSize: size * 1.05, weight: .regular)
            setImage(
                UIImage(systemName: checked ? "checkmark.circle.fill" : "circle", withConfiguration: symbol),
                for: .normal,
            )
            tintColor = checked ? .label : .secondaryLabel
            isUserInteractionEnabled = true
            isAccessibilityElement = true
            accessibilityLabel = place.label.isEmpty ? String(localized: "Empty row") : place.label
            accessibilityValue = checked ? String(localized: "Checked") : String(localized: "Unchecked")
            accessibilityTraits = [.button]
            accessibilityHint = checked ? String(localized: "Unchecks the row") : String(localized: "Checks the row")
        }
    }

    private func tapped() {
        // VoiceOver and the keyboard activate without a touch.
        let target = pressed ?? place
        pressed = nil
        guard let target, target.box.location != NSNotFound,
              target.generation == place?.generation, target.box == place?.box else { return }
        coordinator?.toggle(box: target.box, line: target.line, generation: target.generation)
    }
}

// MARK: - macOS

#else
extension NoteTextView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        let textView = context.coordinator.makeTextView()
        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(NoteTextCoordinator.scrolled),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
        )
        context.coordinator.update(from: self)
        return scrollView
    }

    func updateNSView(_: NSScrollView, context: Context) {
        context.coordinator.update(from: self)
    }

    static func dismantleNSView(_: NSScrollView, coordinator: NoteTextCoordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        coordinator.dismantle()
    }
}

typealias NativeNoteTextView = NoteNSTextView

final class NoteNSTextView: NSTextView {
    weak var coordinator: NoteTextCoordinator?

    var selection: NSRange {
        get { selectedRange() }
        set { setSelectedRange(newValue) }
    }

    var isComposing: Bool {
        hasMarkedText()
    }

    var isEditingText: Bool {
        window?.firstResponder === self
    }

    var textOrigin: CGPoint {
        textContainerOrigin
    }

    var visibleTextRect: CGRect {
        visibleRect
    }

    func focus(_ isFocused: Bool) {
        guard let window, isFocused != isEditingText else { return }
        Task { @MainActor in
            if isFocused { window.makeFirstResponder(self) }
            else if self.isEditingText { window.makeFirstResponder(nil) }
        }
    }

    func replace(_ range: NSRange, with text: String) {
        guard shouldChangeText(in: range, replacementString: text) else { return }
        textStorage?.replaceCharacters(in: range, with: text)
        didChangeText()
    }

    func setNeedsRowLayout() {
        Task { @MainActor [weak self] in self?.coordinator?.layoutRows() }
    }

    func showKeyboardBar(_: Bool, editor _: NoteEditorController) {}

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { coordinator?.editingChanged(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { coordinator?.editingChanged(false) }
        return resigned
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        setNeedsRowLayout()
    }

    // The boxes are views over the text; VoiceOver finds them after it.
    override func accessibilityChildren() -> [Any]? {
        let boxes = subviews.compactMap { $0 as? NoteRowView }.filter(\.isEnabled)
            .sorted { $0.frame.minY < $1.frame.minY }
        return (super.accessibilityChildren() ?? []) + boxes
    }
}

extension NoteTextCoordinator: NSTextViewDelegate, NSTextStorageDelegate {
    func makeTextView() -> NoteNSTextView {
        let textView = NoteNSTextView(usingTextLayoutManager: true)
        textView.coordinator = self
        textView.delegate = self
        textView.textStorage?.delegate = self
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = NSSize(width: 16, height: 8)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.linkTextAttributes = [
            .foregroundColor: NSColor.labelColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        textView.setAccessibilityLabel(String(localized: "Note text"))
        self.textView = textView
        style = NoteTextStyle()
        return textView
    }

    func dismantle() {
        for row in rows.values {
            row.removeFromSuperview()
        }
        rows = [:]
        parent.controller.isEditing = false
        clearSelection()
        textView?.undoManager?.removeAllActions(withTarget: textView?.textStorage as Any)
        textView?.coordinator = nil
        textView = nil
    }

    @objc func scrolled() {
        layoutRows()
    }

    nonisolated func textStorage(
        _: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int,
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated { storageEdited(editedRange, delta: delta) }
    }

    func textDidChange(_: Notification) {
        textChanged()
    }

    func textViewDidChangeSelection(_: Notification) {
        selectionChanged()
    }

    func textView(_: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): handleKey(.newline)
        case #selector(NSResponder.deleteBackward(_:)): handleKey(.deleteBackward)
        case #selector(NSResponder.insertTab(_:)): handleKey(.tab)
        case #selector(NSResponder.insertBacktab(_:)): handleKey(.backtab)
        default: false
        }
    }

    // A link opens only for the schemes in `Links`.
    func textView(_: NSTextView, clickedOnLink link: Any, at _: Int) -> Bool {
        guard let url = link as? URL else { return true }
        return !Links.opens(url)
    }

    func layoutRows() {
        guard let textView else { return }
        let places = rowPlaces()
        var kept: [Int: NoteRowView] = [:]
        for place in places {
            let key = Int(place.frame.minY.rounded())
            let view = rows.removeValue(forKey: key) ?? NoteRowView(coordinator: self)
            view.show(place, style: style)
            if view.superview !== textView { textView.addSubview(view) }
            kept[key] = view
        }
        for view in rows.values {
            view.removeFromSuperview()
        }
        rows = kept
    }
}

// A box to tick or a bullet, over the folded marks of its row.
final class NoteRowView: NSButton {
    private weak var coordinator: NoteTextCoordinator?
    private var place: NoteRowPlace?
    private var pressed: NoteRowPlace?

    init(coordinator: NoteTextCoordinator) {
        self.coordinator = coordinator
        super.init(frame: .zero)
        isBordered = false
        imagePosition = .imageOnly
        title = ""
        target = self
        action = #selector(tapped)
        setButtonType(.momentaryChange)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(_ place: NoteRowPlace, style: NoteTextStyle?) {
        self.place = place
        let size = style?.body.pointSize ?? 13
        frame = CGRect(
            x: place.frame.minX - 4,
            y: place.frame.minY,
            width: place.frame.width,
            height: place.frame.height,
        )
        switch place.mark {
        case .bullet:
            image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size * 0.3, weight: .regular))
            contentTintColor = .labelColor
            isEnabled = false
            setAccessibilityElement(false)
        case .open, .checked:
            let checked = place.mark == .checked
            image = NSImage(
                systemSymbolName: checked ? "checkmark.circle.fill" : "circle",
                accessibilityDescription: nil,
            )?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size * 1.1, weight: .regular))
            contentTintColor = checked ? .labelColor : .secondaryLabelColor
            isEnabled = true
            setAccessibilityElement(true)
            setAccessibilityRole(.checkBox)
            setAccessibilityLabel(place.label.isEmpty ? String(localized: "Empty row") : place.label)
            setAccessibilityValue(NSNumber(value: checked ? 1 : 0))
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    // The row is the one under the pointer when it went down: the button can be given another
    // row while the mouse is held, after a sync or another note.
    override func mouseDown(with event: NSEvent) {
        pressed = place
        super.mouseDown(with: event)
        pressed = nil
    }

    @objc private func tapped() {
        // VoiceOver and the keyboard activate without a click.
        let target = pressed ?? place
        guard let target, let place, target.box.location != NSNotFound,
              target.generation == place.generation, target.box == place.box else { return }
        // The text takes the focus, so Command-Z undoes the click right away. Its selection
        // stays where it was.
        if let textView = coordinator?.textView, !textView.isEditingText { window?.makeFirstResponder(textView) }
        coordinator?.toggle(box: target.box, line: target.line, generation: target.generation)
    }
}
#endif
