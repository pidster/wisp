import Foundation
import FoundationModels

extension ModelActions {
    /// Why a model was not made the default.
    public enum DefaultRefusal: Error, CustomStringConvertible, Equatable {
        /// The model is turned off (`models.disabled`).
        case turnedOff(String)
        /// The model cannot serve a conversation now, with the listing's reason.
        case notUsable(String, String)

        /// Human-readable explanation.
        public var description: String {
            switch self {
            case .turnedOff(let model):
                "\(model) is turned off, so it cannot be the default; turn it on first with: wisp models enable \(model)"
            case .notUsable(let model, let reason):
                "\(model) cannot be the default: \(reason)"
            }
        }
    }

    /// Makes `name` the default model, `model` in `config.json`, as `Wisp.app`'s Use as Default does
    /// ([ADR 0091](../../../../docs/decisions/0091-wisp-app-window.md)): only a model the listing judges usable for a
    /// conversation with `tools`, and turned on. The person's alone; the edit is recorded as `config.change` with the
    /// face as its source, and applies from the next session.
    ///
    /// - Parameters:
    ///   - name: The model, under any spelling `--model` takes.
    ///   - tools: The tools a conversation would have, which the model must be able to use.
    /// - Returns: A line for the person.
    /// - Throws: `Failure.notForTheModel` from the tool, `ModelSelection.Failure` for a name that does not parse,
    ///   `Failure.unknownModel` for one not listed, `DefaultRefusal` for one that is off or not usable,
    ///   `ConfigEdit.Failure` or `ConfigEdit.Unreadable` when `config.json` cannot be edited, or the file system's
    ///   error.
    public func makeDefault(_ name: String, tools: [any Tool]) async throws -> String {
        guard face != .tool else { throw Failure.notForTheModel("default") }
        let entry = try await show(name, tools: tools)
        let model = entry.selection.description
        guard entry.enabled else { throw DefaultRefusal.turnedOff(model) }
        guard entry.available, entry.usable else {
            throw DefaultRefusal.notUsable(model, entry.problem ?? "it is not linked; enable it first")
        }
        if entry.selection == session.config.model { return "\(model) is the default model already" }
        let url = session.home.configFile
        let outcome = try ConfigEdit.set("model", to: model, in: try ConfigEdit.existing(at: url))
        if outcome.old == outcome.new { return "\(model) is the default model already" }
        try ConfigEdit.write(outcome, to: url)
        audit.record(.configChange, details: AuditEvent.Details.configChange(outcome, source: face.rawValue))
        let old = outcome.old.map(ChatLoop.shown) ?? "(default)"
        return "model: \(old) → \(model); the default from the next session on"
    }
}
