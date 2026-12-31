import AppKit

enum CommandPanelKeyCommand: Equatable {
    case showSettings
    case acceptSuggestion

    static func resolve(_ event: NSEvent) -> Self? {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.charactersIgnoringModifiers == ",", modifiers == .command {
            return .showSettings
        }
        if event.keyCode == 48, modifiers.isEmpty {
            return .acceptSuggestion
        }
        return nil
    }

    @MainActor
    static func handleTab(firstResponder: NSResponder?, complete: () -> Void) -> Bool {
        // The search field is the panel's only editable field. A selectable
        // clipboard preview must keep AppKit's normal focus traversal.
        guard let editor = firstResponder as? NSTextView,
              editor.isFieldEditor, editor.isEditable, !editor.hasMarkedText() else {
            return false
        }
        // Even with no completion, passing Tab on can reselect the whole query.
        complete()
        return true
    }
}
