import Foundation

/// The GGUF models already on this Mac that wisp's own llama.cpp server could serve once linked
/// ([ADR 0093](../../../../docs/decisions/0093-find-gguf-models-and-start-the-server-from-the-app.md), decision 1): in
/// the Hugging Face cache, LM Studio's models folder, and Ollama's models. Looking only reads: it lists folders, reads
/// Ollama's JSON manifests, and takes file sizes; nothing is copied, moved, or written. Adding one links it as
/// `wisp models add` does (`LlamaCppModels.add`).
public enum GGUFDiscovery {
    /// Where a model was found.
    public enum Source: String, Sendable, CaseIterable {
        /// The Hugging Face cache, where `huggingface-cli` and llama.cpp's `-hf` download.
        case huggingFace = "Hugging Face"
        /// LM Studio's models folder.
        case lmStudio = "LM Studio"
        /// Ollama's models, whose weights are GGUF files named by their digest.
        case ollama = "Ollama"
    }

    /// A model found on this Mac.
    public struct Found: Equatable, Sendable, Identifiable {
        /// Whether it is linked for wisp's server.
        public enum State: Equatable, Sendable {
            /// Not linked: adding it links it under `name`.
            case new
            /// Linked already, under this name.
            case added(String)
            /// Its name links another file, this one; adding it needs another name.
            case nameTaken(String)
        }

        /// The name it would be served as, `llamacpp:<name>`.
        public var name: String
        /// The file, its real path.
        public var path: URL
        /// Where it was found.
        public var source: Source
        /// Its size in bytes.
        public var bytes: Int
        /// What is lost by serving only the file, such as an Ollama model's vision projector; nil when nothing is.
        public var note: String?
        /// Whether it is linked.
        public var state: State

        /// The file's path, which is what tells two found models apart.
        public var id: String { path.path }

        /// Its size for people.
        public var size: String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }

        /// The command that adds it, as `wisp models add --list` shows it: with `--name` when the file's own name would
        /// not give `name`.
        public var command: String {
            let file = path.lastPathComponent
            let given = file.lowercased().hasSuffix(".gguf") ? String(file.dropLast(5)) : nil
            return "wisp models add \(path.path)" + (given == name ? "" : " --name \(name)")
        }
    }

    /// Where the three sources keep their models.
    public struct Places: Equatable, Sendable {
        /// The Hugging Face hub cache.
        public var huggingFace: URL
        /// LM Studio's models folder.
        public var lmStudio: URL
        /// Ollama's models folder, holding `manifests` and `blobs`.
        public var ollama: URL

        /// Creates the places.
        public init(huggingFace: URL, lmStudio: URL, ollama: URL) {
            self.huggingFace = huggingFace
            self.lmStudio = lmStudio
            self.ollama = ollama
        }

        /// Where each source keeps its models by default, its own environment variable first: `HF_HUB_CACHE`, else
        /// `HF_HOME/hub`; `OLLAMA_MODELS`.
        ///
        /// - Parameters:
        ///   - environment: The environment.
        ///   - home: The home directory.
        /// - Returns: The places.
        public static func standard(environment: [String: String], home: URL) -> Places {
            let hub =
                environment["HF_HUB_CACHE"].map { URL(filePath: $0) }
                ?? environment["HF_HOME"].map { URL(filePath: $0).appending(path: "hub") }
                ?? home.appending(path: ".cache/huggingface/hub")
            return Places(
                huggingFace: hub, lmStudio: home.appending(path: ".lmstudio/models"),
                ollama: environment["OLLAMA_MODELS"].map { URL(filePath: $0) }
                    ?? home.appending(path: ".ollama/models"))
        }
    }

    /// Every model the three sources hold, by source and then name, each marked as linked or not against `linked`.
    ///
    /// - Parameters:
    ///   - places: Where to look.
    ///   - linked: The links in wisp's llama.cpp models folder.
    /// - Returns: The models found.
    public static func find(in places: Places, linked: [LlamaCppModels.Link]) -> [Found] {
        let candidates =
            huggingFace(places.huggingFace) + lmStudio(places.lmStudio) + ollama(places.ollama)
        var seen: Set<String> = []
        return candidates.compactMap { candidate -> Found? in
            let real = CommandPolicy.canonical(candidate.path.path)
            guard seen.insert(real).inserted else { return nil }
            let state: Found.State
            if let link = linked.first(where: { CommandPolicy.canonical($0.target.path) == real }) {
                state = .added(link.name)
            } else if let link = linked.first(where: { $0.name == candidate.name }) {
                state = .nameTaken(link.target.path)
            } else {
                state = .new
            }
            let bytes = (try? URL(filePath: real).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return Found(
                name: candidate.name, path: URL(filePath: real), source: candidate.source, bytes: bytes,
                note: candidate.note, state: state)
        }
    }

    /// A model a source holds, before it is checked against the links.
    struct Candidate {
        /// The name it would be served as.
        var name: String
        /// The file as the source names it.
        var path: URL
        /// Where it was found.
        var source: Source
        /// What is lost by serving only the file.
        var note: String?
    }

    /// Whether a `.gguf` file is a model to offer: not a vision projector (`mmproj…`), and, of a split model's parts
    /// (`…-00002-of-00003.gguf`), only the first, which llama-server loads the rest from.
    ///
    /// - Parameter file: The file's name.
    /// - Returns: True to offer it.
    static func offers(_ file: String) -> Bool {
        let lower = file.lowercased()
        guard lower.hasSuffix(".gguf"), !lower.hasPrefix("mmproj") else { return false }
        if let range = lower.range(of: #"-(\d{5})-of-\d{5}\.gguf$"#, options: .regularExpression) {
            return lower[range].hasPrefix("-00001-")
        }
        return true
    }

    /// The name a file gives, its name without `.gguf`, or nil when that cannot name a model.
    ///
    /// - Parameter file: The file's name.
    /// - Returns: The name.
    static func name(of file: String) -> String? {
        let name = String(file.dropLast(5))
        return SafeName.isValid(name) && !name.hasPrefix(".") ? name : nil
    }

    /// The Hugging Face cache's GGUF files: each repository's snapshots, `models--<org>--<name>/snapshots/<revision>/`.
    static func huggingFace(_ hub: URL) -> [Candidate] {
        let manager = FileManager.default
        let repositories = ((try? manager.contentsOfDirectory(atPath: hub.path)) ?? []).filter {
            $0.hasPrefix("models--")
        }
        return repositories.sorted().flatMap { repository -> [Candidate] in
            let snapshots = hub.appending(path: "\(repository)/snapshots")
            let revisions = (try? manager.contentsOfDirectory(atPath: snapshots.path)) ?? []
            return revisions.sorted().flatMap { revision -> [Candidate] in
                let folder = snapshots.appending(path: revision)
                return files(in: folder, depth: 2).compactMap { file in
                    name(of: file.lastPathComponent).map { Candidate(name: $0, path: file, source: .huggingFace) }
                }
            }
        }
    }

    /// LM Studio's GGUF files, `<publisher>/<repository>/<file>.gguf`, up to three folders down.
    static func lmStudio(_ root: URL) -> [Candidate] {
        files(in: root, depth: 3).compactMap { file in
            name(of: file.lastPathComponent).map { Candidate(name: $0, path: file, source: .lmStudio) }
        }
    }

    /// The `.gguf` files under `folder`, `depth` folders down at most, that `offers` accepts, by path.
    static func files(in folder: URL, depth: Int) -> [URL] {
        let manager = FileManager.default
        guard depth >= 0, let names = try? manager.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.sorted().flatMap { name -> [URL] in
            let url = folder.appending(path: name)
            var isFolder: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isFolder) else { return [] }
            if isFolder.boolValue { return files(in: url, depth: depth - 1) }
            return offers(name) ? [url] : []
        }
    }

    /// Ollama's models: each manifest under `manifests/<registry>/<namespace>/<name>/<tag>`, whose model layer names a
    /// blob, `blobs/sha256-<hex>`, offered as `ollamaName`; noted when it has a projector or a draft layer, which the
    /// router does not use.
    static func ollama(_ root: URL) -> [Candidate] {
        let manager = FileManager.default
        let manifests = root.appending(path: "manifests")
        guard let enumerator = manager.enumerator(at: manifests, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return []
        }
        var found: [Candidate] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                let data = try? Data(contentsOf: url),
                let manifest = try? JSONDecoder().decode(OllamaManifest.self, from: data),
                let model = manifest.layers.first(where: { $0.mediaType.hasSuffix(".model") }),
                model.digest.hasPrefix("sha256:")
            else { continue }
            let parts = url.path.dropFirst(manifests.path.count + 1).split(separator: "/").map(String.init)
            guard parts.count >= 3,
                let name = ollamaName(
                    namespace: parts[parts.count - 3], model: parts[parts.count - 2], tag: parts[parts.count - 1])
            else { continue }
            let blob = root.appending(path: "blobs/sha256-\(model.digest.dropFirst("sha256:".count))")
            guard manager.fileExists(atPath: blob.path) else { continue }
            let extra = manifest.layers.compactMap { layer -> String? in
                if layer.mediaType.hasSuffix(".projector") { return "vision" }
                if layer.mediaType.hasSuffix(".draft") { return "drafting" }
                return nil
            }
            found.append(
                Candidate(
                    name: name, path: blob, source: .ollama,
                    note: extra.isEmpty
                        ? nil
                        : "only its weights are served: \(extra.joined(separator: " and ")) "
                            + (extra.count == 1 ? "is" : "are") + " lost"))
        }
        return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The name an Ollama model is offered as: `<name>-<tag>` for Ollama's own library (`granite4.2-8b`), else
    /// `<namespace>-<name>-<tag>`, any character a model name cannot hold made `-`; nil when it is still not a name.
    static func ollamaName(namespace: String, model: String, tag: String) -> String? {
        let raw = (namespace == "library" ? [model, tag] : [namespace, model, tag]).joined(separator: "-")
        let name = String(
            raw.map { $0.isLetter && $0.isASCII || $0.isNumber && $0.isASCII || "._-".contains($0) ? $0 : "-" })
        return SafeName.isValid(name) && !name.hasPrefix(".") ? name : nil
    }

    /// The parts of an Ollama manifest wisp reads.
    struct OllamaManifest: Decodable {
        /// One layer.
        struct Layer: Decodable {
            /// Its kind, `application/vnd.ollama.image.model` for the weights.
            let mediaType: String
            /// Its blob's digest, `sha256:<hex>`.
            let digest: String
        }

        /// The layers.
        let layers: [Layer]
    }

    /// The terminal's listing (`wisp models add --list`): each model found, with its source, size, any note, and the
    /// command that adds it; those linked already after, by the name they have.
    ///
    /// - Parameter found: The models found.
    /// - Returns: The lines.
    public static func lines(_ found: [Found]) -> [String] {
        guard !found.isEmpty else {
            return ["no GGUF models found in the Hugging Face cache, LM Studio's models, or Ollama's models"]
        }
        var lines: [String] = []
        for model in found {
            switch model.state {
            case .new:
                lines.append("\(model.name)  \(model.source.rawValue)  \(model.size)")
                if let note = model.note { lines.append("    \(note)") }
                lines.append("    \(model.command)")
            case .nameTaken(let other):
                lines.append("\(model.name)  \(model.source.rawValue)  \(model.size)")
                lines.append("    the name links \(other) already; add it with --name and another name")
                lines.append("    wisp models add \(model.path.path) --name NAME")
            case .added(let name):
                lines.append("\(model.name)  \(model.source.rawValue)  \(model.size)  added as llamacpp:\(name)")
            }
        }
        return lines
    }
}
