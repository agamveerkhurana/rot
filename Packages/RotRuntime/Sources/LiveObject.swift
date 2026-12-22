import RotCore
import RotPlatform
import RotUI
import CoreGraphics
import Foundation

/// The 3D object on screen and the model that designs it. It is built in the background, so the conversation goes on meanwhile,
/// and it stays after the session closes until the user closes it.
@MainActor
final class LiveObject {
    let stage = ModelStageController()
    private let makeBuilder: () -> (any ModelBuilding)?
    private var builder: (any ModelBuilding)?
    private var building: Task<Void, Never>?
    private var ending: Task<Void, Never>?
    private var isEmpty = true
    private let logger = DiagnosticLogger(category: "object")

    /// Something the user should read: why it could not be built.
    var onProblem: ((String) -> Void)?

    init(makeBuilder: @escaping () -> (any ModelBuilding)?) {
        self.makeBuilder = makeBuilder
        stage.onClosed = { [weak self] in self?.close() }
    }

    var isBuilding: Bool { building != nil }

    func build(_ request: String, jpeg: Data?) {
        guard let builder = builder ?? makeBuilder() else { return }
        self.builder = builder
        building?.cancel()
        stage.beginBuilding(stage.isVisible ? stage.title : "3D model")
        let began = ContinuousClock.now
        building = Task { [weak self, ending] in
            await ending?.value
            var problem: String?, parts = 0
            do {
                for try await command in await builder.build(request, jpeg: jpeg) {
                    guard let self, !Task.isCancelled else { return }
                    switch command {
                    case .problem(let text): problem = text
                    case .start: self.isEmpty = true
                    case .part:
                        self.isEmpty = false
                        parts += 1
                        if parts == 1 { self.logger.info("object.first_part", detail: "ms=\(Int(began.duration(to: .now) / .milliseconds(1)))") }
                    default: break
                    }
                    self.stage.apply(command)
                }
            } catch {
                problem = (error as? AppError)?.userMessage ?? "The 3D model could not be finished."
            }
            guard let self, !Task.isCancelled else { return }
            self.building = nil
            self.logger.info("object.finished", detail: "ms=\(Int(began.duration(to: .now) / .milliseconds(1))) parts=\(parts) ok=\(problem == nil)")
            if problem == nil, self.isEmpty { problem = "I couldn't work out how to build that. Try describing it differently." }
            guard let problem else { return self.stage.finishBuilding() }
            // An empty stage has nothing to say it on.
            if self.isEmpty { self.stage.close() } else { self.stage.fail(problem) }
            self.onProblem?(problem)
        }
    }

    /// Leaves what is built so far.
    func stopBuilding() {
        guard let building else { return }
        building.cancel()
        self.building = nil
        isEmpty ? stage.close() : stage.finishBuilding()
        Task { [builder] in await builder?.interrupt() }
    }

    func show(_ view: ModelView) {
        if view == .close { close() } else { stage.show(view) }
    }

    /// "Next" and "back" during a tour need no model.
    func answers(_ words: String) -> Bool {
        guard stage.isVisible, !stage.steps.isEmpty else { return false }
        switch LivePrompt.plain(words) {
        case "next", "next step", "next one", "go on", "continue": stage.show(.nextStep)
        case "back", "go back", "previous", "previous step", "last step": stage.show(.previousStep)
        default: return false
        }
        return true
    }

    func close() {
        building?.cancel()
        building = nil
        isEmpty = true
        if stage.isVisible { stage.close() }
        guard let builder else { return }
        self.builder = nil
        ending = Task { [ending] in
            await ending?.value
            await builder.end()
        }
    }

    func finishClosing() async { await ending?.value }

    /// One line for the live conversation, so questions about the object get true answers.
    var summary: String? {
        guard stage.isVisible else { return nil }
        var text = "3D object on screen: \"\(stage.title)\", \(stage.isBuilding ? "still being built" : "finished")."
        if !stage.partNames.isEmpty { text += " Parts: \(stage.partNames.prefix(80).joined(separator: ", "))." }
        if !stage.steps.isEmpty {
            text += " Tour: " + stage.steps.enumerated().map { "\($0.offset + 1) \($0.element.title)" }.joined(separator: "; ") + "."
            text += stage.currentStep.map { " Now at step \($0 + 1)." } ?? " Not started."
        }
        return text
    }

    /// Only a request about something they are looking at needs their screen.
    static func needsScreen(_ words: [String]) -> Bool {
        let hints: Set<Substring> = ["this", "these", "screen", "picture", "photo", "image", "drawing", "sketch"]
        return words.contains { !hints.isDisjoint(with: LivePrompt.plain($0).split(separator: " ")) }
    }
}
