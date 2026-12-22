import AppKit

// A throwaway window for testing Rot's mouse and keyboard control on something harmless.
// It writes what really happened to the file named by its first argument.
final class Target: NSObject, NSApplicationDelegate {
    let field = NSTextField(), shown = NSTextField(labelWithString: "Nothing yet")
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 300), styleMask: [.titled], backing: .buffered, defer: false)

    func applicationDidFinishLaunching(_: Notification) {
        field.setAccessibilityLabel("Name")
        field.placeholderString = "Name"
        let greet = NSButton(title: "Greet", target: self, action: #selector(greet))
        let send = NSButton(title: "Send", target: self, action: #selector(send))
        let stack = NSStackView(views: [NSTextField(labelWithString: "Rot practice window"), field, greet, send, shown])
        stack.orientation = .vertical
        stack.spacing = 18
        field.widthAnchor.constraint(equalToConstant: 260).isActive = true
        window.contentView = stack
        window.title = "Rot Practice"
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func note(_ line: String) {
        shown.stringValue = line
        guard let data = (line + "\n").data(using: .utf8), let file = FileHandle(forWritingAtPath: CommandLine.arguments[1]) else { return }
        file.seekToEndOfFile()
        file.write(data)
    }
    @objc private func greet() { note("Hello \(field.stringValue)") }
    @objc private func send() { note("SENT") }
}

let target = Target()
NSApplication.shared.delegate = target
NSApplication.shared.setActivationPolicy(.regular)
NSApplication.shared.run()
