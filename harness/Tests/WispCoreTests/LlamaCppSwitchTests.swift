import Foundation
import Testing
import WispTestSupport

@testable import WispCore

/// Turning wisp's own llama.cpp server on and off in one step, as `Wisp.app`'s Models tab and `wisp models server` do
/// (ADR 0093, decision 4): which `llama-server` is offered, the two edits and their audit, the Login Item following,
/// and what `status` says. Every executable is a scratch file with Mach-O magic bytes.
@Suite(.serialized) struct LlamaCppSwitchTests {
    /// The scratch root: executables under `bin`, the home under `home`.
    private let root: URL

    init() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(
            path: "wisp-llamacpp-switch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch.appending(path: "bin"), withIntermediateDirectories: true)
        root = URL(filePath: CommandPolicy.canonical(scratch.path))
    }

    /// A fake executable under `bin`.
    @discardableResult
    private func executable(_ name: String, body: String = "one") throws -> URL {
        let file = root.appending(path: "bin/\(name)")
        var data = Data([0xCF, 0xFA, 0xED, 0xFE])
        data.append(Data(body.utf8))
        try data.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    /// A scratch home with an empty `config.json`.
    private func home() throws -> Home {
        let home = Home(root: root.appending(path: "home"))
        try home.ensure()
        try Data("{}".utf8).write(to: home.configFile)
        return home
    }

    @Test func theNamedFileComesFirstThenTheApprovedOneThenHomebrews() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try home()
        let brew = try executable("brew-llama-server")
        let named = try executable("mine", body: "two")
        let missing = root.appending(path: "bin/nothing").path
        // Nothing approved: the first candidate that is an executable.
        let found = try #require(
            try LlamaCppSwitch.binary(
                chosen: nil, configured: nil, home: home, workingDirectory: root, candidates: [missing, brew.path]))
        #expect(found.path == brew.path && found.sha256.count == 64)
        // None anywhere: nil, for the caller to say where it looked.
        #expect(
            try LlamaCppSwitch.binary(
                chosen: nil, configured: nil, home: home, workingDirectory: root, candidates: [missing]) == nil)
        // A named file, relative to the working directory, wins.
        let chosen = try #require(
            try LlamaCppSwitch.binary(
                chosen: "bin/mine", configured: nil, home: home, workingDirectory: root, candidates: [brew.path]))
        #expect(chosen.path == named.path && chosen.sha256 != found.sha256)
        // A named file that is not an executable is refused.
        #expect(throws: LlamaCppServerBinary.Failure.self) {
            try LlamaCppSwitch.binary(
                chosen: "bin/nothing", configured: nil, home: home, workingDirectory: root, candidates: [])
        }
        // Once one is approved, it is offered before Homebrew's.
        _ = try LlamaCppServerBinary(home: home).change(
            named.path, configFile: home.configFile, workingDirectory: root, audit: nil, source: "cli")
        let approved = try #require(
            try LlamaCppSwitch.binary(
                chosen: nil, configured: named.path, home: home, workingDirectory: root, candidates: [brew.path]))
        #expect(approved.path == named.path)
    }

    @Test func turningOnApprovesSetsTheServerAndRegistersTheLoginItemAndOffUndoesOnlyTheServer() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try home()
        let server = try executable("llama-server")
        let binary = try #require(
            try LlamaCppSwitch.binary(
                chosen: server.path, configured: nil, home: home, workingDirectory: root, candidates: []))
        let sink = MemoryAuditSink()
        let audit = AuditLog(session: "s", sink: sink)
        let agent = FakeAgent(state: .notRegistered)

        let on = try LlamaCppSwitch.set(
            binary, home: home, workingDirectory: root, control: agent, audit: audit, source: "cli")
        #expect(on.followed)
        #expect(on.lines.contains("llamacpp.server: (default) → wisp"))
        #expect(agent.calls == ["register"])
        let config = try Session.loadConfig(home: home)
        #expect(config.llamacpp.server == .wisp && config.llamacpp.serverPath == server.path)
        let changes = sink.events.filter { $0.kind == .configChange }
        #expect(changes.count == 2 && changes.allSatisfy { $0.details["source"] == "cli" })
        #expect(sink.events.contains { $0.kind == .llamaCppServerApprove && $0.details["source"] == "cli" })
        let status = LlamaCppSwitch.status(config: config, home: home, control: agent)
        #expect(status.isOn && status.binary == server.path && !status.agent.isEmpty)

        let off = try LlamaCppSwitch.set(
            nil, home: home, workingDirectory: root, control: agent, audit: audit, source: "cli")
        #expect(off.followed && off.lines.contains("llamacpp.server: wisp → off"))
        #expect(agent.calls == ["register", "unregister"])
        let after = try Session.loadConfig(home: home)
        // The approval stays, for turning it on again.
        #expect(after.llamacpp.server == .off && after.llamacpp.serverPath == server.path)
        #expect(!LlamaCppSwitch.status(config: after, home: home, control: agent).isOn)
    }

    @Test func aLoginItemThatFailedToUnregisterIsTriedAgainByOff() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try home()
        let failing = FakeAgent(state: .registered, failure: .loginItem("Operation not permitted"))
        // The setting is written before the Login Item follows, so a failed unregister leaves the setting off.
        let first = try LlamaCppSwitch.set(
            nil, home: home, workingDirectory: root, control: failing, audit: nil, source: "cli")
        #expect(!first.followed && failing.calls == ["unregister"])
        let status = LlamaCppSwitch.status(config: try Session.loadConfig(home: home), home: home, control: failing)
        #expect(status.mode == "off")
        // Off is not done while the Login Item is still registered, so a second off tries again.
        #expect(!LlamaCppSwitch.isOff(status, agent: failing.state()))
        let agent = FakeAgent(state: .registered)
        let again = try LlamaCppSwitch.set(
            nil, home: home, workingDirectory: root, control: agent, audit: nil, source: "cli")
        #expect(again.followed && agent.calls == ["unregister"])
        #expect(LlamaCppSwitch.isOff(status, agent: agent.state()))
        #expect(!LlamaCppSwitch.isOff(.init(mode: "wisp", binary: nil, agent: ""), agent: .notRegistered))
    }

    @Test func statusSaysWhereTheServerStandsAndWhatToRunNext() {
        let on = AppPanel.ServerStatus(mode: "wisp", binary: "/opt/homebrew/bin/llama-server", agent: "registered")
        #expect(
            LlamaCppSwitch.lines(on, notAdded: 2) == [
                "wisp's llama.cpp server: on (registered)", "llama-server: /opt/homebrew/bin/llama-server",
                "2 GGUF models on this Mac not added yet; wisp models add --list shows how to add each",
                "turn it off with: wisp models server off",
            ])
        #expect(LlamaCppSwitch.lines(on, notAdded: 0).count == 3)
        let app = AppPanel.ServerStatus(mode: "llama-app", binary: nil, agent: "")
        #expect(
            LlamaCppSwitch.lines(app, notAdded: 5) == [
                "wisp's llama.cpp server: off; wisp uses Llama.app's server", "llama-server: none approved",
                "turn it on with: wisp models server on [PATH]",
            ])
        let question = LlamaCppSwitch.onQuestion(.init(path: "/x/llama-server", sha256: "ab"))
        #expect(question[0] == "Wisp approves and runs /x/llama-server" && question[1] == "SHA-256 ab")
    }

    @Test func theModelCannotChooseTheDefaultOrTurnTheServerOnOrOff() {
        let policy = CommandPolicy()
        for line in [
            "wisp models default ollama:x", "wisp models server on", "wisp 'models' server off --yes",
            "wisp update --daily-check on",
        ] {
            #expect(policy.check(line) != .allowed, "\(line)")
        }
        #expect(policy.check("wisp models list granite --sort size") == .allowed)
    }
}
