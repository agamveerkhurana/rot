import AppKit
import RotBrain
import RotCore
import RotPlatform
import RotRuntime
import RotVoice
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let showNotification = Notification.Name("io.github.agamveerkhurana.rot.show")

    private let logger = DiagnosticLogger(category: "app")
    private let paths = StoragePaths.resolved()
    private var lock: SingleInstanceLock?
    private var runtime: RotRuntime?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let started = ContinuousClock.now
        // Not when macOS starts it at login, or after an update has replaced it.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == kAEOpenApplication && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        let opensWindows = !atLogin && !CommandLine.arguments.contains("--quiet")
        do {
            try paths.ensureDirectories()
            guard let acquired = try SingleInstanceLock.acquire(at: paths.lockFileURL) else {
                logger.info("instance.already_running")
                DistributedNotificationCenter.default().postNotificationName(
                    Self.showNotification, object: nil, userInfo: nil, deliverImmediately: true
                )
                NSApp.terminate(nil)
                return
            }
            lock = acquired
            let runtime = try RotRuntime(RuntimeDependencies(
                paths: paths,
                liveModel: LiveModelSession.isInstalled ? { @Sendable () -> any LiveModelStreaming in LiveModelSession() } : nil,
                modelBuilder: { @Sendable () -> any ModelBuilding in ModelBuilderSession() },
                stt: ParakeetSTTEngine(folder: paths.rootDirectory.appendingPathComponent("Models/parakeet-redux")) ?? AppleNativeSTTEngine(),
                tts: NaturalTTSEngine(folder: paths.rootDirectory.appendingPathComponent("Models/supertonic-3")) ?? AppleEnhancedTTSEngine(),
                skillDirectories: [Bundle.main.resourceURL?.appendingPathComponent("Skills", isDirectory: true)].compactMap(\.self),
                localModel: .bundled()
            ))
            self.runtime = runtime
            installMenu()
            Task {
                while !(await runtime.start()) {
                    guard recoveryAlert("Unable to verify local storage and the privacy blocklist. Sharing and capture are paused.") else {
                        NSApp.terminate(nil)
                        return
                    }
                }
                logger.info("startup.ready", detail: "elapsed=\(started.duration(to: .now))")
                if opensWindows { runtime.showApp() }
            }
        } catch {
            logger.error("startup.failed", detail: error.localizedDescription)
            if recoveryAlert((error as? AppError)?.userMessage ?? "The data folder could not be opened.") {
                lock = nil
                Task { self.applicationDidFinishLaunching(notification) }
            } else {
                NSApp.terminate(nil)
            }
            return
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showFromSecondLaunch), name: Self.showNotification, object: nil
        )
    }

    /// NSApplication is bootstrapped without a storyboard, so supply the
    /// responder-chain commands used by AppKit field editors and SwiftUI.
    private func installMenu() {
        let menu = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let sub = NSMenu(title: title)
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = sub
            return sub
        }
        let app = submenu("Rot")
        app.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Rot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z").keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = submenu("Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = menu
    }

    @objc private func openSettings() { runtime?.ui.settings.showSettings() }

    private func recoveryAlert(_ reason: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Rot couldn't start"
        alert.informativeText = reason
        alert.addButton(withTitle: "Retry")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        runtime?.showApp()
        return false
    }

    /// Waits for the local model worker and the input tap to close before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let runtime else { return .terminateNow }
        self.runtime = nil
        Task {
            await runtime.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        lock?.release()
        lock = nil
    }

    @objc private func showFromSecondLaunch() {
        runtime?.showApp()
    }
}

@main
enum RotMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        #if DEBUG
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--smoke-headless") {
            app.setActivationPolicy(.accessory)
            let output = arguments.indices.contains(flag + 1) ? arguments[flag + 1] : NSTemporaryDirectory()
            let part = arguments.indices.contains(flag + 2) ? arguments[flag + 2] : nil
            Task { exit(await SmokeTest(output: output, part: part).run() ? 0 : 1) }
            app.run()
            return
        }
        #endif
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
