import AppKit
import RotCore

public enum MenuBarStatus: Equatable, Sendable {
    case idle
    case listening
    case thinking
    case drive
    case offline
}

/// Fixed-width SF Symbol menu bar controller — NEVER mutates `bar.button?.title` (zero icon jumping!).
@MainActor
public final class StatusItemController: NSObject {
    public let statusItem: NSStatusItem
    public var onToggleNotch: (() -> Void)?
    public var onDictate: (() -> Void)?
    public var onClearOverlay: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onSelectPrivacyMode: ((PrivacyMode) -> Void)?

    private var privacy = PrivacyMode.localOnly
    public private(set) var currentStatus: MenuBarStatus = .idle

    public override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: 24)
        super.init()
        configureButton()
    }

    public func update(status: MenuBarStatus, privacyMode: PrivacyMode) {
        currentStatus = status
        privacy = privacyMode
        guard let button = statusItem.button else { return }
        button.title = "" // Fixed width: strictly never append status words!
        let symbolName: String
        let tint: NSColor?
        switch status {
        case .idle:
            symbolName = "cursorarrow.rays"
            tint = nil
        case .listening:
            symbolName = "waveform.circle.fill"
            tint = .systemRed
        case .thinking:
            symbolName = "ellipsis.circle.fill"
            tint = .systemBlue
        case .drive:
            symbolName = "cursorarrow.motionlines"
            tint = .systemOrange
        case .offline:
            symbolName = "wifi.slash"
            tint = .secondaryLabelColor
        }
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Rot")?.withSymbolConfiguration(config)
        image?.isTemplate = (tint == nil)
        button.image = image
        button.contentTintColor = tint
        button.toolTip = "Rot · \(privacyMode.rawValue)"
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.title = ""
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(handleClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        update(status: .idle, privacyMode: .localOnly)
    }

    @objc private func handleClick(_ sender: Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
        } else {
            onToggleNotch?()
        }
    }

    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let ask = NSMenuItem(title: "Ask Rot", action: #selector(triggerToggle), keyEquivalent: "")
        ask.target = self
        menu.addItem(ask)

        let dictate = NSMenuItem(title: "Dictate", action: #selector(triggerDictate), keyEquivalent: "")
        dictate.target = self
        menu.addItem(dictate)

        let clear = NSMenuItem(title: "Clear Overlay", action: #selector(triggerClear), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)

        menu.addItem(.separator())

        let privacySub = NSMenu()
        for mode in PrivacyMode.allCases {
            let label = switch mode {
            case .localOnly: "Local Only"
            case .perTurnConfirm: "Per-Turn Confirm"
            case .cloudFast: "Cloud Fast"
            }
            let item = NSMenuItem(title: label, action: #selector(triggerPrivacy(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = mode == privacy ? .on : .off
            privacySub.addItem(item)
        }
        let privacyRoot = NSMenuItem(title: "Privacy Mode", action: nil, keyEquivalent: "")
        privacyRoot.submenu = privacySub
        menu.addItem(privacyRoot)

        menu.addItem(.separator())

        let settings = NSMenuItem(title: "Settings…", action: #selector(triggerSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let quit = NSMenuItem(title: "Quit Rot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        return menu
    }

    private func showContextMenu() {
        statusItem.menu = contextMenu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func triggerToggle() { onToggleNotch?() }
    @objc private func triggerDictate() { onDictate?() }
    @objc private func triggerClear() { onClearOverlay?() }
    @objc private func triggerSettings() { onOpenSettings?() }
    @objc private func triggerPrivacy(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let mode = PrivacyMode(rawValue: raw) {
            onSelectPrivacyMode?(mode)
        }
    }
}
