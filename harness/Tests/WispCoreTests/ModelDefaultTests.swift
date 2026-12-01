import Foundation
import Testing
import WispTestSupport

@testable import WispCore

/// What `wisp models list QUERY --sort` and `wisp models default` do, as `Wisp.app`'s Models tab does with its search
/// field, its columns, and Use as Default (ADR 0091): the same matching, the same orders, and only a usable model that
/// is turned on made the default, audited.
@Suite struct ModelDefaultTests {
    /// The scratch root.
    private let root = FileManager.default.temporaryDirectory.appending(path: "wisp-model-default-\(UUID().uuidString)")

    /// A listing of four: usable, turned off, not usable, and no longer served.
    private static let listing = ModelListing.Listing(
        entries: [
            .init(
                selection: .ollama("granite4.2:8b"), parameters: "8.2B", bytes: 5_350_000_000, format: "granite Q4_K_M",
                capabilities: ["toolCalling"]),
            .init(
                selection: .ollama("qwen3.8:27b"), bytes: 17_700_000_000, capabilities: ["toolCalling"], enabled: false),
            .init(
                selection: .local(backend: "mlx", name: "Tiny-4bit"), bytes: 900_000_000, problem: "it calls no tools"),
            {
                var gone = ModelListing.Entry(selection: .ollama("llama3.2:3b"), problem: "Ollama is not running")
                gone.available = false
                return gone
            }(),
        ],
        unreachable: ["ollama: no Ollama server at http://127.0.0.1:11434"])

    @Test func searchMatchesEveryWordIgnoringCaseAndSortOrdersAsTheColumnsDo() {
        let names = { (listing: ModelListing.Listing) in listing.entries.map(\.selection.description) }
        #expect(names(Self.listing.arranged(matching: "")) == names(Self.listing))
        #expect(names(Self.listing.arranged(matching: "OLLAMA granite")) == ["ollama:granite4.2:8b"])
        // The facts are searched too: the format, the runtime's name, and the capabilities.
        #expect(names(Self.listing.arranged(matching: "q4_k_m")) == ["ollama:granite4.2:8b"])
        #expect(names(Self.listing.arranged(matching: "mlx")) == ["mlx:Tiny-4bit"])
        #expect(Self.listing.arranged(matching: "nothing-like-it").entries.isEmpty)
        // A missing model keeps its reason.
        #expect(Self.listing.arranged(matching: "nothing-like-it").unreachable == Self.listing.unreachable)

        #expect(
            names(Self.listing.arranged(matching: "", order: .size)) == [
                "ollama:qwen3.8:27b", "ollama:granite4.2:8b", "mlx:Tiny-4bit", "ollama:llama3.2:3b",
            ])
        #expect(
            names(Self.listing.arranged(matching: "", order: .name)) == [
                "mlx:Tiny-4bit", "ollama:granite4.2:8b", "ollama:llama3.2:3b", "ollama:qwen3.8:27b",
            ])
        // Equal runtimes keep the listing's order.
        #expect(
            names(Self.listing.arranged(matching: "", order: .runtime)) == [
                "mlx:Tiny-4bit", "ollama:granite4.2:8b", "ollama:qwen3.8:27b", "ollama:llama3.2:3b",
            ])
        #expect(ModelListing.Order.allCases.map(\.rawValue) == ["name", "runtime", "size"])
        // The window's search field matches as the command line does.
        #expect(ModelListing.matches("ollama:granite4.2:8b Ollama 8.2B", query: "  Granite  8.2b "))
        #expect(!ModelListing.matches("ollama:granite4.2:8b", query: "granite qwen"))
    }

    @Test func onlyAUsableModelThatIsOnBecomesTheDefaultAndItIsAudited() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let home = Home(root: root.appending(path: "home"))
        try home.ensure()
        try Data(OfflineBackends.file("{}").utf8).write(to: home.configFile)
        let sink = MemoryAuditSink()
        let session = try Session.begin(
            .init(entryPoint: .models, model: .system), home: home, dependencies: .testing(sink: sink))
        defer { session.end() }
        var actions = ModelActions(session: session, face: .cli)
        actions.listing = { _ in Self.listing }

        await #expect(throws: ModelActions.DefaultRefusal.turnedOff("ollama:qwen3.8:27b")) {
            try await actions.makeDefault("ollama:qwen3.8:27b", tools: [])
        }
        await #expect(throws: ModelActions.DefaultRefusal.notUsable("mlx:Tiny-4bit", "it calls no tools")) {
            try await actions.makeDefault("mlx:Tiny-4bit", tools: [])
        }
        await #expect(throws: ModelActions.DefaultRefusal.notUsable("ollama:llama3.2:3b", "Ollama is not running")) {
            try await actions.makeDefault("ollama:llama3.2:3b", tools: [])
        }
        await #expect(throws: ModelActions.Failure.unknownModel("ollama:nothing")) {
            try await actions.makeDefault("ollama:nothing", tools: [])
        }
        let tool = ModelActions(session: session, face: .tool)
        await #expect(throws: ModelActions.Failure.notForTheModel("default")) {
            try await tool.makeDefault("ollama:granite4.2:8b", tools: [])
        }
        #expect(sink.events.filter { $0.kind == .configChange }.isEmpty)

        let line = try await actions.makeDefault("ollama:granite4.2:8b", tools: [])
        #expect(line == "model: (default) → ollama:granite4.2:8b; the default from the next session on")
        #expect(try Session.loadConfig(home: home).model == .ollama("granite4.2:8b"))
        let event = try #require(sink.events.last { $0.kind == .configChange })
        #expect(event.details["source"] == "cli")
        #expect("\(ModelActions.DefaultRefusal.turnedOff("m"))".hasSuffix("wisp models enable m"))
    }
}
