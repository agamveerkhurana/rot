import AppKit
import RotCore
import RotPlatform
import Foundation

/// Top-level `@MainActor` UI facade tying all RotUI controllers cleanly to `RotCore` protocols.
@MainActor
public final class RotUICoordinator {
    public let notch: NotchPanelController
    public let overlay: OverlayCoordinator
    public let statusItem: StatusItemController
    public let settings: SettingsWindowController

    private let eventSubscriber: (any EventSubscribing)?
    private var eventTask: Task<Void, Never>?

    public init(
        eventSubscriber: (any EventSubscribing)? = nil,
        inputInterceptor: (any InputIntercepting)? = nil,
        secretStore: any SecretStoring = KeychainVault()
    ) {
        self.eventSubscriber = eventSubscriber
        let notchVM = NotchViewModel()
        let settingsVM = SettingsViewModel(secretStore: secretStore)
        self.notch = NotchPanelController(viewModel: notchVM, inputInterceptor: inputInterceptor)
        self.overlay = OverlayCoordinator()
        self.statusItem = StatusItemController()
        self.settings = SettingsWindowController(model: settingsVM)

        wireCallbacks()
    }

    public func start(sessionId: String? = nil) {
        guard let eventSubscriber else { return }
        eventTask?.cancel()
        eventTask = Task { @MainActor [weak self] in
            let stream = await eventSubscriber.subscribe(sessionId: sessionId)
            for await envelope in stream {
                guard !Task.isCancelled, let self else { return }
                self.handle(envelope)
            }
        }
    }

    public func stop() {
        eventTask?.cancel()
        eventTask = nil
        notch.teardown()
        overlay.hideAll()
    }

    public func handle(_ envelope: EventEnvelope) {
        notch.viewModel.apply(envelope)
        switch envelope.event {
        case .drawMark(let mark):
            overlay.addMark(mark)
        case .turnStart:
            statusItem.update(status: .thinking, privacyMode: notch.viewModel.privacyMode)
            overlay.setAmbientState(.thinking)
        case .turnEnd, .turnCancelled, .turnError:
            statusItem.update(status: .idle, privacyMode: notch.viewModel.privacyMode)
            overlay.setAmbientState(.idle)
        default:
            break
        }
    }

    private func wireCallbacks() {
        notch.onExclusionRectChanged = { [weak self] rect in
            self?.overlay.setExclusionRect(rect, for: "notch")
        }
        notch.viewModel.onOpenSettings = { [weak self] in
            self?.settings.showSettings()
        }
        notch.viewModel.onClearOverlay = { [weak self] in
            self?.overlay.fadeOutAndClearAll()
        }
        statusItem.onToggleNotch = { [weak self] in
            self?.notch.toggle()
        }
        statusItem.onClearOverlay = { [weak self] in
            self?.overlay.fadeOutAndClearAll()
        }
        statusItem.onOpenSettings = { [weak self] in
            self?.settings.showSettings()
        }
        statusItem.onSelectPrivacyMode = { [weak self] mode in
            self?.notch.viewModel.privacyMode = mode
            self?.settings.model.privacyMode = mode
            self?.statusItem.update(status: self?.statusItem.currentStatus ?? .idle, privacyMode: mode)
        }
        settings.model.onSettingsChanged = { [weak self] in
            guard let self else { return }
            self.notch.viewModel.privacyMode = self.settings.model.privacyMode
            self.notch.viewModel.displayStyle = self.settings.model.displayStyle
            self.notch.viewModel.appearance = self.settings.model.appearance
            self.notch.applyGeometry(animated: true)
        }
    }
}
