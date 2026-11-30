import Foundation
import Testing

@testable import WispCore

/// Finding GGUF models in the Hugging Face cache, LM Studio's models, and Ollama's (ADR 0093), against scratch folders
/// laid out as each keeps them; and adding one under a name.
@Suite struct GGUFDiscoveryTests {
    /// A scratch root, removed by the test.
    private struct Scratch {
        let root = FileManager.default.temporaryDirectory.appending(path: "wisp-gguf-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        var places: GGUFDiscovery.Places {
            GGUFDiscovery.Places(
                huggingFace: root.appending(path: "hf/hub"), lmStudio: root.appending(path: "lmstudio/models"),
                ollama: root.appending(path: "ollama/models"))
        }

        /// Writes a file beginning with GGUF's magic bytes, `size` bytes in all.
        func gguf(_ path: String, size: Int = 8) throws {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (Data("GGUF".utf8) + Data(repeating: 0, count: max(0, size - 4))).write(to: url)
        }

        /// Writes an Ollama manifest whose model layer names `digest`, with other layers of the kinds given.
        func manifest(_ path: String, digest: String, extra: [String] = []) throws {
            let layers =
                [#"{"mediaType":"application/vnd.ollama.image.model","digest":"sha256:\#(digest)"}"#]
                + extra.map { #"{"mediaType":"application/vnd.ollama.image.\#($0)","digest":"sha256:00"}"# }
            let url = root.appending(path: "ollama/models/manifests/registry.ollama.ai/\(path)")
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"layers":[\#(layers.joined(separator: ","))]}"#.utf8).write(to: url)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func eachSourceIsFoundAndProjectorsAndLaterPartsAreSkipped() throws {
        let scratch = Scratch()
        defer { scratch.remove() }
        try scratch.gguf("hf/hub/models--org--Q/snapshots/abc/Qwen3-8B-Q4_K_M.gguf", size: 100)
        try scratch.gguf("hf/hub/models--org--Q/snapshots/abc/mmproj-Qwen3-8B.gguf")
        try scratch.gguf("hf/hub/models--org--Big/snapshots/r1/Big-00001-of-00002.gguf")
        try scratch.gguf("hf/hub/models--org--Big/snapshots/r1/Big-00002-of-00002.gguf")
        try scratch.gguf("lmstudio/models/pub/repo/Gemma-3-4B.gguf")
        try scratch.gguf("ollama/models/blobs/sha256-aa", size: 50)
        try scratch.gguf("ollama/models/blobs/sha256-bb")
        try scratch.manifest("library/granite4.2/8b", digest: "aa")
        try scratch.manifest("library/gemma4/12b", digest: "bb", extra: ["projector", "draft"])
        try scratch.manifest("library/missing/1b", digest: "cc")
        let found = GGUFDiscovery.find(in: scratch.places, linked: [])
        #expect(
            found.map(\.name) == ["Big-00001-of-00002", "Qwen3-8B-Q4_K_M", "Gemma-3-4B", "gemma4-12b", "granite4.2-8b"])
        #expect(found.map(\.source) == [.huggingFace, .huggingFace, .lmStudio, .ollama, .ollama])
        #expect(found.allSatisfy { $0.state == .new })
        let granite = try #require(found.first { $0.name == "granite4.2-8b" })
        #expect(granite.bytes == 50 && granite.note == nil && granite.path.lastPathComponent == "sha256-aa")
        #expect(granite.command == "wisp models add \(granite.path.path) --name granite4.2-8b")
        let gemma = try #require(found.first { $0.name == "gemma4-12b" })
        #expect(gemma.note == "only its weights are served: vision and drafting are lost")
        let qwen = try #require(found.first { $0.name == "Qwen3-8B-Q4_K_M" })
        #expect(qwen.command == "wisp models add \(qwen.path.path)", "its own name gives the model's")
    }

    @Test func aLinkedModelIsMarkedAndATakenNameIsSaid() throws {
        let scratch = Scratch()
        defer { scratch.remove() }
        try scratch.gguf("lmstudio/models/pub/repo/A.gguf")
        try scratch.gguf("lmstudio/models/pub/repo/B.gguf")
        let a = scratch.root.appending(path: "lmstudio/models/pub/repo/A.gguf")
        let linked = [
            LlamaCppModels.Link(name: "mine", link: scratch.root.appending(path: "x/mine.gguf"), target: a, bytes: 8),
            LlamaCppModels.Link(
                name: "B", link: scratch.root.appending(path: "x/B.gguf"), target: URL(filePath: "/elsewhere/B.gguf"),
                bytes: 8),
        ]
        let found = GGUFDiscovery.find(in: scratch.places, linked: linked)
        #expect(found.map(\.state) == [.added("mine"), .nameTaken("/elsewhere/B.gguf")])
        let lines = GGUFDiscovery.lines(found)
        #expect(lines.contains { $0.hasSuffix("added as llamacpp:mine") })
        #expect(lines.contains("    the name links /elsewhere/B.gguf already; add it with --name and another name"))
        #expect(GGUFDiscovery.lines([]).first?.hasPrefix("no GGUF models found") == true)
    }

    @Test func namesAndFilesAreJudgedAsTheRouterNeeds() {
        #expect(GGUFDiscovery.offers("Qwen3.gguf") && GGUFDiscovery.offers("X-00001-of-00003.GGUF"))
        #expect(!GGUFDiscovery.offers("X-00002-of-00003.gguf") && !GGUFDiscovery.offers("mmproj-x.gguf"))
        #expect(!GGUFDiscovery.offers("notes.txt"))
        #expect(GGUFDiscovery.ollamaName(namespace: "library", model: "qwen3", tag: "4b-q4_K_M") == "qwen3-4b-q4_K_M")
        #expect(GGUFDiscovery.ollamaName(namespace: "someone", model: "m", tag: "latest") == "someone-m-latest")
        #expect(GGUFDiscovery.ollamaName(namespace: "library", model: "a b", tag: "c:d") == "a-b-c-d")
        let home = URL(filePath: "/Users/someone")
        let standard = GGUFDiscovery.Places.standard(environment: [:], home: home)
        #expect(standard.huggingFace.path == "/Users/someone/.cache/huggingface/hub")
        #expect(standard.ollama.path == "/Users/someone/.ollama/models")
        let moved = GGUFDiscovery.Places.standard(
            environment: ["HF_HOME": "/hf", "OLLAMA_MODELS": "/o"], home: home)
        #expect(moved.huggingFace.path == "/hf/hub" && moved.ollama.path == "/o")
        #expect(
            GGUFDiscovery.Places.standard(environment: ["HF_HUB_CACHE": "/c", "HF_HOME": "/hf"], home: home)
                .huggingFace.path == "/c")
    }

    @Test func aFileNamedOtherwiseIsAddedUnderTheNameGiven() throws {
        let scratch = Scratch()
        defer { scratch.remove() }
        try scratch.gguf("blobs/sha256-aa")
        try Data("not gguf".utf8).write(to: scratch.root.appending(path: "blobs/sha256-bb"))
        let models = LlamaCppModels(folder: scratch.root.appending(path: "models"))
        let blob = scratch.root.appending(path: "blobs/sha256-aa").path
        #expect(throws: LlamaCppModels.Failure.self) { try models.add(blob, workingDirectory: scratch.root) }
        let added = try models.add(blob, name: "granite4.2-8b", workingDirectory: scratch.root)
        #expect(added.link.name == "granite4.2-8b" && !added.unchanged)
        #expect(
            models.link(named: "granite4.2-8b").map { CommandPolicy.canonical($0.target.path) }
                == CommandPolicy.canonical(blob))
        #expect(throws: LlamaCppModels.Failure.badName("bad name")) {
            try models.add(blob, name: "bad name", workingDirectory: scratch.root)
        }
        #expect(throws: LlamaCppModels.Failure.self) {
            try models.add(
                scratch.root.appending(path: "blobs/sha256-bb").path, name: "x", workingDirectory: scratch.root)
        }
    }
}
