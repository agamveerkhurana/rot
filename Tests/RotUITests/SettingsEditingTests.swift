import AppKit
import RotPlatform
@testable import RotUI
import SwiftUI
import Testing

@MainActor
@Suite(.serialized)
struct SettingsEditingTests {
    @Test func keyFeedbackAndFailuresStayInTheirPane() async throws {
        let store = InMemorySecretStore()
        let model = SettingsViewModel(secretStore: store)
        model.problems[.screenPrivacy] = "Fixture"
        await model.saveKey(account: "", secret: "fixture")
        #expect(model.problems[.models] != nil)
        #expect(model.keySaveMessage.isEmpty)
        let account = try #require(SettingsViewModel.keyAccounts.first)
        await model.saveKey(account: account, secret: " fixture ")
        #expect(try await store.get(account: account) == "fixture")
        #expect(model.keySaveMessage.contains("Local Only"))
        #expect(model.problems[.models] == nil)
        #expect(model.problems[.screenPrivacy] == "Fixture")
        #expect(model.configuredKeys.contains(account))
        await model.deleteKey(account: account)
        #expect(!model.configuredKeys.contains(account))
        #expect(model.pendingKeys.isEmpty)
    }

    // Use the real secure field editor without activating the app or reading the user's pasteboard.
    @Test func secureFieldAcceptsPrivatePasteboard() throws {
        let model = SettingsViewModel(secretStore: InMemorySecretStore())
        model.selectedPane = .models
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 840, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SettingsView(model: model))
        window.contentView = host
        defer { window.makeFirstResponder(nil); window.contentView = nil }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        let field = try #require(descendants(host).compactMap { $0 as? NSSecureTextField }.first)
        try #require(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let fake = "fake-value-for-editor"
        board.clearContents()
        try #require(board.setString(fake, forType: .string))
        #expect(editor.readSelection(from: board, type: .string))
        #expect(editor.string == fake)
        editor.selectAll(nil)
        #expect(editor.selectedRange() == NSRange(location: 0, length: fake.utf16.count))

        // Verify undo in a normal model field. Secure text must never be copied into undo history.
        window.makeFirstResponder(nil)
        let regular = try #require(descendants(host).compactMap { $0 as? NSTextField }
            .first { $0.isEditable && !($0 is NSSecureTextField) && $0.stringValue == model.geminiModel })
        try #require(window.makeFirstResponder(regular))
        let regularEditor = try #require(regular.currentEditor() as? NSTextView)
        let before = regularEditor.string
        regularEditor.selectAll(nil)
        regularEditor.insertText("test-model", replacementRange: regularEditor.selectedRange())
        #expect(regularEditor.string == "test-model")
        regularEditor.breakUndoCoalescing()
        let manager = try #require(regularEditor.undoManager)
        try #require(manager.canUndo)
        manager.undo()
        #expect(regularEditor.string == before)
    }
}
