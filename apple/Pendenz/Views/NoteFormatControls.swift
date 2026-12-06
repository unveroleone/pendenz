import SwiftUI

// The format commands of a note, as buttons and menus: the bar above the keyboard on the
// iPhone, the toolbar of the note on iPad and Mac, and the Format menu of the menu bar.

extension NoteFormat {
    var title: LocalizedStringKey {
        switch self {
        case .checklist: "Checklist"
        case .bullets: "Bulleted List"
        case .numbers: "Numbered List"
        case .checked: "Mark as Checked"
        case .title: "Title"
        case .heading: "Heading"
        case .subheading: "Subheading"
        case .body: "Body"
        case .bold: "Bold"
        case .italic: "Italic"
        case .strikethrough: "Strikethrough"
        case .code: "Code"
        case .indent: "Indent"
        case .outdent: "Outdent"
        }
    }

    var systemImage: String {
        switch self {
        case .checklist: "checklist"
        case .bullets: "list.bullet"
        case .numbers: "list.number"
        case .checked: "checkmark.circle"
        case .title: "textformat.size.larger"
        case .heading: "textformat.size"
        case .subheading: "textformat.size.smaller"
        case .body: "textformat"
        case .bold: "bold"
        case .italic: "italic"
        case .strikethrough: "strikethrough"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .indent: "increase.indent"
        case .outdent: "decrease.indent"
        }
    }

    // Apple's Notes uses the same keys. Title has none here: Shift-Command-T is Due Today.
    var shortcut: KeyboardShortcut? {
        switch self {
        case .checklist: KeyboardShortcut("l", modifiers: [.command, .shift])
        case .checked: KeyboardShortcut("u", modifiers: [.command, .shift])
        case .bullets: KeyboardShortcut("7", modifiers: [.command, .shift])
        case .numbers: KeyboardShortcut("9", modifiers: [.command, .shift])
        case .heading: KeyboardShortcut("h", modifiers: [.command, .shift])
        case .subheading: KeyboardShortcut("j", modifiers: [.command, .shift])
        case .body: KeyboardShortcut("b", modifiers: [.command, .shift])
        case .bold: KeyboardShortcut("b", modifiers: .command)
        case .italic: KeyboardShortcut("i", modifiers: .command)
        case .indent: KeyboardShortcut("]", modifiers: .command)
        case .outdent: KeyboardShortcut("[", modifiers: .command)
        default: nil
        }
    }

    static let styles: [NoteFormat] = [.title, .heading, .subheading, .body]
    static let marks: [NoteFormat] = [.bold, .italic, .strikethrough, .code]
    static let lists: [NoteFormat] = [.checklist, .checked, .bullets, .numbers]
}

// The menu behind "Aa": the styles of a line and of the selected text.
struct NoteFormatMenu: View {
    let editor: NoteEditorController

    var body: some View {
        Menu("Format", systemImage: "textformat") {
            Section {
                ForEach(NoteFormat.styles, id: \.self, content: button)
            }
            Section {
                ForEach(NoteFormat.marks, id: \.self, content: button)
            }
            Section {
                ForEach([NoteFormat.bullets, .numbers, .checked], id: \.self, content: button)
            }
            Section {
                ForEach([NoteFormat.indent, .outdent], id: \.self, content: button)
            }
        }
        .menuActionDismissBehavior(.enabled)
    }

    private func button(_ format: NoteFormat) -> some View {
        Button(format.title, systemImage: format.systemImage) { editor.perform(format) }
    }
}

// The Format menu of the menu bar, on the Mac and on an iPad with a keyboard. Its commands
// work only while the text of a note has the keyboard, so Command-B in another field stays
// that field's.
struct NoteFormatCommands: Commands {
    @FocusedValue(\.noteEditor) private var editor

    var body: some Commands {
        CommandGroup(replacing: .textFormatting) {
            Group {
                ForEach(NoteFormat.styles, id: \.self, content: item)
                Divider()
                ForEach(NoteFormat.marks, id: \.self, content: item)
                Divider()
                ForEach(NoteFormat.lists, id: \.self, content: item)
                Divider()
                ForEach([NoteFormat.indent, .outdent], id: \.self, content: item)
            }
            .disabled(editor?.isEditing != true)
        }
    }

    @ViewBuilder
    private func item(_ format: NoteFormat) -> some View {
        let button = Button(format.title) { editor?.perform(format) }
        if let shortcut = format.shortcut {
            button.keyboardShortcut(shortcut)
        } else {
            button
        }
    }
}

#if os(iOS)
// Over the keyboard on the iPhone: the lists, the format menu and the indent, as in Notes.
struct NoteKeyboardBar: View {
    let editor: NoteEditorController
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            control(.checklist)
            control(.bullets)
            NoteFormatMenu(editor: editor)
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
            control(.outdent)
            control(.indent)
            Spacer(minLength: 0)
            Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down", action: dismiss)
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
        }
        .font(.body)
        .tint(.primary)
        .padding(.horizontal, 8)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func control(_ format: NoteFormat) -> some View {
        Button(format.title, systemImage: format.systemImage) { editor.perform(format) }
            .labelStyle(.iconOnly)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}
#endif
