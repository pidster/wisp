import Foundation
import Synchronization
import Testing
import WispTestSupport

@testable import WispCore

/// What the chat says when a command is refused or fails, or when the person leaves a picker without choosing: a note,
/// nothing changed, and the chat still running.
@Suite struct ChatRefusalsTests {
    /// A directory of its own for one test.
    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "wisp-refusals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// An agent on a scripted model.
    private func scripted() -> Agent {
        Agent(instructions: "x", tools: [], model: ResolvedModel(selection: .system, custom: ScriptedModel()))
    }

    @Test func aBareThinkOffersTheLevelsAndSavesTheOneChosen() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "config.json")
        var context = ChatLoopTests.context
        context.configFile = file
        // No answer, or the setting as it is: nothing is saved. A level: saved and applied, as `/think high` does.
        for answer in [nil, "default", "high"] {
            let agent = Agent(
                instructions: "x", tools: [],
                model: ResolvedModel(
                    selection: .ollama("q"), custom: OllamaModel(name: "q", reported: ["completion", "thinking"])))
            let asked = Mutex<[ChatChoice]>([])
            let capture = ChatLoopTests.Capture(lines: ["/think"])
            var io = capture.io
            io.choose = { choice in
                asked.withLock { $0.append(choice) }
                return answer
            }
            var loop = ChatLoop(agent: agent, context: context, io: io)
            try await loop.run()
            let choice = try #require(asked.withLock { $0.first })
            #expect(choice.title == "Thinking for ollama:q?" && choice.current == "default")
            #expect(choice.options.map(\.value) == ["on", "off", "low", "medium", "high", "max"])
            if answer == "high" {
                #expect(loop.agent.thinking == .level("high"))
                #expect(try Config.load(from: file).resolved.ollama.configuredThink(for: "q") == .level("high"))
            } else {
                #expect(capture.noted.contains("thinking unchanged") && loop.agent.thinking == nil)
                #expect(!FileManager.default.fileExists(atPath: file.path))
            }
        }
    }

    /// The settings of wisp's own llama.cpp server are changed from a terminal only (ADR 0082).
    @Test func theLlamaCppServersSettingsAreNotChangedFromChat() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "config.json")
        var context = ChatLoopTests.context
        context.configFile = file
        let capture = ChatLoopTests.Capture(lines: [
            "/config set llamacpp.serverPath /opt/llama-server", "/config set llamacpp.server wisp",
        ])
        var loop = ChatLoop(agent: scripted(), context: context, io: capture.io)
        try await loop.run()
        #expect(
            capture.noted.contains { $0.contains("llamacpp.serverPath approves the llama-server wisp's own server") })
        #expect(capture.noted.contains { $0.contains("llamacpp.server changes wisp's own llama.cpp server") })
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aRefusedModelsCommandIsTold() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sink = MemoryAuditSink()
        let actions = try ChatLoopTests.actions(
            dir, listing: .init(entries: [.init(selection: .system, capabilities: ["toolCalling"])]), sink: sink)
        let context = ChatLoop.Context(directory: "/r", approval: "--yes", models: actions)
        let capture = ChatLoopTests.Capture(lines: [
            "/models add nowhere.gguf", "/models forget system", "/models trust not/a/publisher",
        ])
        var loop = ChatLoop(agent: scripted(), context: context, io: capture.io)
        try await loop.run()
        let notServed = LlamaCppModels.Failure.notWispsServer(actions.session.config.llamacpp.server)
        #expect(capture.noted.contains("error: \(notServed)"))
        #expect(capture.noted.contains("error: \(ModelActions.Failure.stillServed("system"))"))
        #expect(capture.noted.contains("error: \(ModelActions.Failure.notAPublisher("not/a/publisher"))"))
        let add = try #require(sink.events.last { $0.kind == .modelAdd })
        #expect(add.details["outcome"] == "refused")
        #expect(!sink.events.contains { $0.kind == .modelForget || $0.kind == .configChange })
    }

    @Test func aTaskIsRefusedWhereNoFactsAreKept() async throws {
        let agent = scripted()
        agent.facts = nil
        let capture = ChatLoopTests.Capture(lines: ["/task ship it"])
        var loop = ChatLoop(agent: agent, context: ChatLoopTests.context, io: capture.io)
        try await loop.run()
        #expect(capture.noted.contains("error: \(FactFailure.off)"))
    }

    /// The note under a typed command says what the sandbox check found (ADR 0054), and nothing when it found nothing.
    @Test func aTypedCommandsNoteSaysWhatTheSandboxCheckFound() {
        func note(_ details: [String: JSONValue]) -> String? { ChatEvents.typed(details, style: .plain) }
        let paths = JSONValue.array(["/a", "/b", "/c", "/d", "/e"])
        #expect(
            note(["sandboxRefusal": "refused", "sandboxPaths": paths])?
                .contains("refused writing to /a, /b, /c and 2 more, as it would for the model") == true)
        #expect(
            note(["sandboxRefusal": "not-the-sandbox", "sandboxPaths": ["/a"]])
                == "  · not the sandbox: /a is inside wisp's writable roots")
        #expect(note(["sandboxRefusal": "guess"])?.contains("may have refused it (no path to check)") == true)
        // An event from before the verdicts carries only whether it was refused.
        #expect(note(["sandboxRefused": true])?.contains("the sandbox refused it, as it would the model's") == true)
        #expect(note(["failure": "no shell"]) == "  · could not run it: no shell")
        #expect(note(["sandboxRefused": false]) == nil)
    }
}
