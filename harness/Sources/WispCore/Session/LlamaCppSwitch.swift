import Foundation

/// Turning wisp's own llama.cpp server on and off as one step, for `Wisp.app`'s Models tab and `wisp models server`
/// alike ([ADR 0093](../../../../docs/decisions/0093-find-gguf-models-and-start-the-server-from-the-app.md), decision
/// 4): what the server's state is, which `llama-server` to approve (the one approved already, else Homebrew's), and the
/// two edits `wisp config set llamacpp.serverPath` and `wisp config set llamacpp.server` make, each audited with the
/// face as its source, the Login Item following.
public enum LlamaCppSwitch {
    /// Where `llama-server` is looked for when none is approved: Homebrew's `bin` on Apple silicon, then on Intel.
    public static let candidates = ["/opt/homebrew/bin/llama-server", "/usr/local/bin/llama-server"]

    /// The server as the window and `wisp models server` show it: the setting, the approved binary, and the Login Item.
    ///
    /// - Parameters:
    ///   - config: The effective configuration, or nil when it would not load.
    ///   - home: wisp's home.
    ///   - control: The Login Item's control.
    /// - Returns: The status.
    public static func status(
        config: Config.Resolved?, home: Home, control: @autoclosure () -> any LlamaCppAgentControl
    ) -> AppPanel.ServerStatus {
        guard let config else { return AppPanel.ServerStatus(mode: "off", binary: nil, agent: "") }
        let mode = config.llamacpp.server
        let binary = try? LlamaCppServerBinary(home: home).check(config.llamacpp.serverPath)
        return AppPanel.ServerStatus(
            mode: mode.rawValue, binary: binary?.executable.path, agent: mode == .wisp ? control().state().text : "")
    }

    /// The `llama-server` to approve: the file named; else the one approved already, if it still checks; else the
    /// first of `candidates` that is an executable; nil when none is.
    ///
    /// - Parameters:
    ///   - chosen: The path the person named, as typed, or nil.
    ///   - configured: `llamacpp.serverPath`.
    ///   - home: wisp's home, which holds the approval.
    ///   - workingDirectory: Where a relative path starts.
    ///   - candidates: Where to look when nothing is named or approved.
    /// - Returns: The binary, with its digest.
    /// - Throws: `LlamaCppServerBinary.Failure` for a named file that is not an executable.
    public static func binary(
        chosen: String?, configured: String?, home: Home, workingDirectory: URL, candidates: [String] = candidates
    ) throws -> AppPanel.ServerBinary? {
        if let chosen {
            let inspected = try LlamaCppServerBinary.inspect(
                LlamaCppServerBinary.absolute(chosen, workingDirectory: workingDirectory))
            return AppPanel.ServerBinary(path: inspected.path, sha256: inspected.sha256)
        }
        if let approved = try? LlamaCppServerBinary(home: home).check(configured) {
            return AppPanel.ServerBinary(path: configured ?? approved.executable.path, sha256: approved.sha256)
        }
        for path in candidates {
            if let inspected = try? LlamaCppServerBinary.inspect(path) {
                return AppPanel.ServerBinary(path: inspected.path, sha256: inspected.sha256)
            }
        }
        return nil
    }

    /// What turning the server on with `binary` asks the person, in lines: the path, its digest, and what follows.
    ///
    /// - Parameter binary: The binary.
    /// - Returns: The lines.
    public static func onQuestion(_ binary: AppPanel.ServerBinary) -> [String] {
        [
            "Wisp approves and runs \(binary.path)", "SHA-256 \(binary.sha256)",
            "It serves the models you add, and a Login Item keeps it running; you can turn that off in System "
                + "Settings or with wisp models server off.",
        ]
    }

    /// Whether turning the server off has nothing left to do: `llamacpp.server` is `off` and no Login Item is left to
    /// unregister. A Login Item that failed to unregister after the setting was written is still there, so `off` tries
    /// it again rather than saying the server is off.
    ///
    /// - Parameters:
    ///   - status: The server's status.
    ///   - agent: The Login Item's state now.
    /// - Returns: True when it is off and nothing is registered.
    public static func isOff(_ status: AppPanel.ServerStatus, agent: LlamaCppAgent.State) -> Bool {
        status.mode == LlamaCppServer.off.rawValue && !agent.isPresent
    }

    /// What turning the server off says first.
    public static let offQuestion =
        "The server stops and its Login Item is removed. The models you added stay linked for when you turn it on again."

    /// Approves `binary` and turns wisp's own server on, or with nil turns it off: `llamacpp.serverPath` set (and the
    /// approval recorded) and `llamacpp.server` set to `wisp`, or only `llamacpp.server` set to `off`, each edit
    /// audited with `source`, then the Login Item registered or unregistered (`LlamaCppAgent.follow`).
    ///
    /// - Parameters:
    ///   - binary: The binary to approve, or nil to turn the server off.
    ///   - home: wisp's home.
    ///   - workingDirectory: Where a relative path starts.
    ///   - control: The Login Item's control.
    ///   - audit: Where the changes are recorded.
    ///   - source: Who changed it (`cli`, `finder`).
    /// - Returns: The lines to show, and whether the Login Item followed; false when it did not, which a line says.
    /// - Throws: The approval's or the edit's failure; nothing after it is changed.
    public static func set(
        _ binary: AppPanel.ServerBinary?, home: Home, workingDirectory: URL, control: any LlamaCppAgentControl,
        audit: AuditLog?, source: String
    ) throws -> (lines: [String], followed: Bool) {
        var lines: [String] = []
        let url = home.configFile
        if let binary {
            let change = try LlamaCppServerBinary(home: home).change(
                binary.path, configFile: url, workingDirectory: workingDirectory, audit: audit, source: source)
            lines += change.lines
        }
        let mode: LlamaCppServer = binary == nil ? .off : .wisp
        let outcome = try ConfigEdit.set("llamacpp.server", to: mode.rawValue, in: try ConfigEdit.existing(at: url))
        try ConfigEdit.write(outcome, to: url)
        audit?.record(.configChange, details: AuditEvent.Details.configChange(outcome, source: source))
        lines.append("llamacpp.server: \(outcome.old.map(ChatLoop.shown) ?? "(default)") → \(mode.rawValue)")
        let followed = LlamaCppAgent.follow(
            .server, server: mode, control: control, audit: audit, source: source, say: { lines.append($0) })
        return (lines, followed)
    }

    /// `wisp models server`: whether the server is on, the `llama-server` it runs, its Login Item, and, while it is on,
    /// how many GGUF models on this Mac are not added yet; then what to run next.
    ///
    /// - Parameters:
    ///   - status: The server's status.
    ///   - notAdded: How many GGUF models found on this Mac are not added yet.
    /// - Returns: The lines.
    public static func lines(_ status: AppPanel.ServerStatus, notAdded: Int) -> [String] {
        var lines: [String] = []
        if status.isOn {
            lines.append("wisp's llama.cpp server: on" + (status.agent.isEmpty ? "" : " (\(status.agent))"))
        } else if status.mode == LlamaCppServer.llamaApp.rawValue {
            lines.append("wisp's llama.cpp server: off; wisp uses Llama.app's server")
        } else {
            lines.append("wisp's llama.cpp server: off")
        }
        lines.append("llama-server: \(status.binary ?? "none approved")")
        if status.isOn {
            if notAdded > 0 {
                lines.append(
                    "\(notAdded) GGUF model\(notAdded == 1 ? "" : "s") on this Mac not added yet; "
                        + "wisp models add --list shows how to add each")
            }
            lines.append("turn it off with: wisp models server off")
        } else {
            lines.append("turn it on with: wisp models server on [PATH]")
        }
        return lines
    }
}
