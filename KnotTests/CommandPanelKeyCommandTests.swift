import AppKit
import XCTest

final class CommandPanelKeyCommandTests: XCTestCase {
    func testCommandCommaRoutesToSettings() throws {
        XCTAssertEqual(CommandPanelKeyCommand.resolve(try event(",", code: 43, flags: .command)), .showSettings)
        XCTAssertEqual(CommandPanelKeyCommand.resolve(try event(",", code: 43, flags: [.command, .capsLock])), .showSettings)
    }

    func testOtherCommaShortcutsAreNotConsumed() throws {
        for flags: NSEvent.ModifierFlags in [[], .option, [.command, .shift], [.command, .option]] {
            XCTAssertNil(CommandPanelKeyCommand.resolve(try event(",", code: 43, flags: flags)))
        }
    }

    func testOnlyUnmodifiedTabCompletesSuggestion() throws {
        XCTAssertEqual(CommandPanelKeyCommand.resolve(try event("\t", code: 48, flags: [])), .acceptSuggestion)
        for flags: NSEvent.ModifierFlags in [.shift, .command, .control, .option] {
            XCTAssertNil(CommandPanelKeyCommand.resolve(try event("\t", code: 48, flags: flags)))
        }
    }

    @MainActor
    func testTabWithoutSuggestionConsumesEventAndPreservesCaretAndSelection() {
        let editor = NSTextView(frame: .zero)
        editor.isFieldEditor = true
        editor.isEditable = true
        for (query, range) in [("", NSRange(location: 0, length: 0)),
                               ("hello", NSRange(location: 2, length: 0)),
                               ("中文搜索", NSRange(location: 1, length: 2))] {
            editor.string = query
            editor.setSelectedRange(range)
            XCTAssertTrue(CommandPanelKeyCommand.handleTab(firstResponder: editor) {})
            XCTAssertEqual(editor.string, query)
            XCTAssertEqual(editor.selectedRange(), range)
        }
    }

    @MainActor
    func testTabCompletesOnceAndLeavesMarkedTextAlone() {
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 32))
        editor.isFieldEditor = true
        editor.isEditable = true
        editor.string = "fil"
        var calls = 0
        XCTAssertTrue(CommandPanelKeyCommand.handleTab(firstResponder: editor) {
            calls += 1
            editor.string = FileSearchCommand.prefix
        })
        XCTAssertEqual(editor.string, "file ")
        editor.setMarkedText("拼音", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertFalse(CommandPanelKeyCommand.handleTab(firstResponder: editor) { calls += 1 })
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testTabPassesThroughForClipboardPreviewAndOtherResponders() {
        let preview = NSTextView(frame: .zero)
        preview.isSelectable = true
        preview.isEditable = false
        for responder: NSResponder? in [preview, NSView(frame: .zero), nil] {
            XCTAssertFalse(CommandPanelKeyCommand.handleTab(firstResponder: responder) {
                XCTFail("Only the search field can complete a suggestion")
            })
        }
    }

    private func event(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
    }
}
