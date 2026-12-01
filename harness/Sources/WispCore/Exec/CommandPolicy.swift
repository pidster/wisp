import Foundation

/// What `run_command` may execute and how it is confined.
///
/// ``CommandRunner`` applies the policy to every command before anything else, then consults ``ApprovalGate``
/// for the model's commands; `edit_file` takes the same
/// ``writableRoots(writableRoot:temporaryDirectory:userCacheDirectory:home:)``, so it is confined to exactly
/// the directories a command may write. The policy is the operator's
/// (`commandPolicy` in `config.json`, validated when the configuration loads or is edited); no tool changes it
/// ([ADR 0009](../../../../docs/decisions/0009-command-policy-and-sandbox.md), `docs/tools/run_command.md`).
///
/// Two layers, both configurable from `config.json`:
///
/// 1. **Patterns.** `deny` regexes reject a command line outright; if `allow` is
///    non-empty, the command must also match at least one of them. Deny wins.
///    Patterns are cheap and auditable but only see the command text.
/// 2. **Sandbox.** When enabled, the command runs under `sandbox-exec` with a
///    Seatbelt profile that denies file writes outside a set of directories and,
///    optionally, all network access. This is enforced by the kernel regardless
///    of what the command line says. Reads are not confined: ADR 0009 confined writes and the network, which
///    is what was asked for.
public struct CommandPolicy: Codable, Equatable, Sendable {
    /// Seatbelt confinement settings, `commandPolicy.sandbox` in `config.json`.
    ///
    /// Network is allowed by default because builds fetch dependencies; turning it off is one field
    /// ([ADR 0009](../../../../docs/decisions/0009-command-policy-and-sandbox.md)).
    public struct Sandbox: Codable, Equatable, Sendable {
        /// Whether to run commands under `sandbox-exec` at all.
        public var enabled: Bool
        /// Whether the sandboxed command may use the network.
        public var allowNetwork: Bool
        /// Directories writable in addition to the working directory and the temporary directory.
        /// `~` is expanded; symlinks are resolved because Seatbelt matches canonical paths.
        public var writablePaths: [String]
        /// Whether the model may ask to run one command outside the sandbox (`run_command`'s `outsideSandbox`), which
        /// the person must approve each time ([ADR 0064](../../../../docs/decisions/0064-an-approved-run-outside-the-sandbox.md));
        /// false refuses every such request, and a line the person types after `!!` (amended 2026-10-14). The operator's: no
        /// tool changes it.
        public var allowOutsideSandbox: Bool

        /// Creates sandbox settings.
        ///
        /// - Parameters:
        ///   - enabled: Whether commands run under `sandbox-exec`.
        ///   - allowNetwork: Whether the sandboxed command may use the network.
        ///   - writablePaths: Extra writable directories; `~` is expanded when the profile is built.
        ///   - allowOutsideSandbox: Whether the model may ask for a run outside the sandbox (ADR 0064).
        public init(
            enabled: Bool = true, allowNetwork: Bool = true, writablePaths: [String] = Sandbox.defaultWritablePaths,
            allowOutsideSandbox: Bool = true
        ) {
            self.enabled = enabled
            self.allowNetwork = allowNetwork
            self.writablePaths = writablePaths
            self.allowOutsideSandbox = allowOutsideSandbox
        }

        /// Caches that build tools expect to write: SwiftPM's (under `~/Library/Caches`) and Cargo's registry and
        /// git checkouts, so a build that fetches dependencies works inside the sandbox.
        public static let defaultWritablePaths = ["~/Library/Caches", "~/.cargo/registry", "~/.cargo/git"]

        /// The JSON field names, the same as the properties'.
        private enum CodingKeys: String, CodingKey { case enabled, allowNetwork, writablePaths, allowOutsideSandbox }

        /// Decodes a partial object; missing fields take their defaults, so an operator writes only what changes.
        ///
        /// - Parameter decoder: The decoder reading `commandPolicy.sandbox`.
        /// - Throws: `DecodingError` when a present field has the wrong type.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            allowNetwork = try container.decodeIfPresent(Bool.self, forKey: .allowNetwork) ?? true
            writablePaths =
                try container.decodeIfPresent([String].self, forKey: .writablePaths) ?? Sandbox.defaultWritablePaths
            allowOutsideSandbox = try container.decodeIfPresent(Bool.self, forKey: .allowOutsideSandbox) ?? true
        }
    }

    /// The outcome of checking a command line against the patterns.
    ///
    /// A denial reaches the model as tool output rather than an error, so the model can adapt instead of the
    /// whole response failing (ADR 0009).
    public enum Verdict: Equatable, Sendable {
        /// The command may run.
        case allowed
        /// The command must not run, with the reason to report.
        case denied(String)
    }

    /// Regexes; a match rejects the command. Checked before `allow`.
    public var deny: [String]
    /// Regexes; when non-empty, the command must match one of them.
    public var allow: [String]
    /// Confinement settings.
    public var sandbox: Sandbox

    /// Creates a policy.
    ///
    /// - Parameters:
    ///   - deny: Regexes that reject a command line; the built-in list by default.
    ///   - allow: Regexes of which a command line must match one; empty allows any line not denied.
    ///   - sandbox: The Seatbelt settings.
    public init(deny: [String] = CommandPolicy.defaultDeny, allow: [String] = [], sandbox: Sandbox = Sandbox()) {
        self.deny = deny
        self.allow = allow
        self.sandbox = sandbox
    }

    /// The default: sandbox on with network allowed, no allow list, and a deny list of
    /// obviously destructive or privilege-escalating shapes.
    public static let `default` = CommandPolicy()

    /// The JSON field names, the same as the properties'.
    private enum CodingKeys: String, CodingKey { case deny, allow, sandbox }

    /// Decodes a partial object; missing fields take their defaults, so `{"sandbox":{"allowNetwork":false}}`
    /// is a complete policy. A `deny` list that is present replaces the built-in one rather than adding to it.
    ///
    /// - Parameter decoder: The decoder reading `commandPolicy`.
    /// - Throws: `DecodingError` when a present field has the wrong type.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deny = try container.decodeIfPresent([String].self, forKey: .deny) ?? CommandPolicy.defaultDeny
        allow = try container.decodeIfPresent([String].self, forKey: .allow) ?? []
        sandbox = try container.decodeIfPresent(Sandbox.self, forKey: .sandbox) ?? Sandbox()
    }

    /// No patterns and no sandbox. What `--unsafe` selects on `respond`, `chat`, and `mcp`, with a warning on
    /// stderr. Only the policy changes: the approval gate is configured separately.
    public static let unrestricted = CommandPolicy(deny: [], allow: [], sandbox: Sandbox(enabled: false))

    /// Shapes rejected by default. Illustrative, not exhaustive; the sandbox is the real barrier.
    ///
    /// Besides the destructive shapes of ADR 0009 (`sudo`, `rm -rf /`, a pipe into a shell, making a filesystem,
    /// `dd` to a device), most entries keep the person's own decisions away from the model: answering an approval,
    /// a fact, or a question, handing over or deleting a thread, installing or updating wisp, fetching, adding, or
    /// removing a model, starting a nested wisp. Each names its ADR below. ``check(_:)`` reads these against the
    /// line with the data of printing and searching programs masked, which a pattern the configuration adds does
    /// not get.
    public static let defaultDeny: [String] = [
        #"(^|[\s;&|(])sudo(\s|$)"#,
        #"(^|[\s;&|(])rm\s+(-[A-Za-z]*r[A-Za-z]*f|-[A-Za-z]*f[A-Za-z]*r)\S*\s+/+\*?(\s|$)"#,
        RuleRiskClassifier.pipeIntoShell,
        #"(^|[\s;&|(])(mkfs|diskutil\s+erase|newfs_)"#,
        #"(^|[\s;&|(])dd\s.*\bof=/dev/"#,
        // Answering a pending approval is the person's alone (ADR 0046); the model never answers its own. Quotes
        // and a backslash around or inside the words do not hide it.
        #"(^|[\s;&|(/"'\\{`])wisp["']?\s+["']?approvals["']?\s+["']?(approve|deny)\b"#,
        // Nor does it keep or drop a permanent fact a caller asked for (ADR 0048): admitting one is the person's.
        #"(^|[\s;&|(/"'\\{`])wisp["']?\s+["']?facts["']?\s+["']?(keep|drop)\b"#,
        // Nor does it answer its own question (ADR 0062): the person answers, from a terminal or wisp-tui.
        #"(^|[\s;&|(/"'\\{`])wisp["']?\s+["']?questions["']?\s+["']?(answer|decline)\b"#,
        // Nor does it delete a saved thread or hand one to another client (ADR 0066, phase 3): either changes what an
        // agent may open, so no agent takes another's thread through run_command.
        #"(^|[\s;&|(/"'\\{`])wisp["']?\s+["']?threads["']?\s+["']?(delete|hand)\b"#,
        // Nor does it change a thread's plan as the person (ADR 0079, decision 22): the person's changes outrank the
        // model's checks, and an agent's would pass for the person's.
        #"(^|[\s;&|(/"'\\{`])wisp["']?\s+["']?threads["']?\s+["']?plan["']?\s+\S+\s+["']?(done|skip|reopen|add)\b"#,
        // Nor does it start a wisp of its own (ADR 0054): `wisp respond`, `wisp chat`, `wisp mcp`, or the bare
        // `wisp "prompt"`, which is `respond`, is a nested agent with its own model, tools, and approvals, and under
        // the sandbox it fails anyway, unable to write wisp's home. Matched where wisp is the program a simple
        // command runs (each segment of a line is checked alone), so its other subcommands stay allowed.
        nestedWisp,
        // Nor does it fetch a model: the download is the person's to approve (ADR 0052).
        #"(^|[\s;&|(/])wisp\s+models\s+pull\b"#,
        // Nor does it remove one (ADR 0075), add a GGUF file for wisp's llama.cpp server (ADR 0082), forget one wisp
        // remembers (ADR 0092), choose the default, or turn wisp's llama.cpp server on or off (ADR 0091, ADR 0093):
        // each is the person's alone.
        #"(^|[\s;&|(/"'\\{`])wisp["']?\s+["']?models["']?\s+["']?(uninstall|add|forget|default|server)\b"#,
        // Nor does it approve the llama-server wisp's own server runs, or take the approval away, or turn that server on
        // or off or change what it runs with (ADR 0082): what wisp runs outside its sandbox, kept running by a
        // LaunchAgent, is the person's to name. Every `llamacpp.server…` setting.
        #"(^|[\s;&|(/"'\\{`])wisp["']?\s+["']?config["']?\s+["']?(set|unset)["']?\s+["']?llamacpp\.server"#,
        // Nor does it put wisp on PATH or take it off (ADR 0073): what a shell runs as wisp is the person's choice.
        #"(^|[\s;&|(/"'\\{`])wisp["']?\s+["']?(un)?install\b"#,
        // Nor does it replace wisp with a newer release (ADR 0074): an update is the person's to make. Asking
        // whether one is out, or reading the notes, `wisp update --check`, `--releases`, or `--notes` alone before the
        // line's end, an operator, or a redirection, is allowed (ADR 0074, amended 2026-11-17; ADR 0091).
        #"(^|[\s;&|(/"'\\{`])wisp["']?\s+["']?update\b(?!["']?\s+["']?--(check|releases|notes)["']?\s*($|[;&|)]|\d*[<>]))"#,
    ]

    /// The deny pattern for a nested wisp agent (ADR 0054): `wisp`, quoted or not, by any path, after any of `env`
    /// and its options, `exec`, `nohup`, `nice`, `time`, `command`, `builtin`, `caffeinate`, `xargs`, `timeout N`,
    /// `VAR=value`, `{`, `then`, `do`, `else`, or `!`, followed by options and then `respond`, `chat`, `mcp`, or a
    /// quoted prompt (the bare `wisp "prompt"`). Kept short: the configuration view that lists the deny patterns is
    /// bounded.
    public static let nestedWisp =
        #"^\s*(?>(env|exec|nohup|nice|time|command|builtin|caffeinate|xargs|timeout|\{|then|do|else|!|-\S*|\d\S*|\S*=\S*)\s+)*["']?(\S*/)?wisp["']?(\s+-\S*(\s+[^-\s]\S*)?)*\s+["']?(respond|chat|mcp|["'])"#

    /// Checks that every pattern compiles, so a bad pattern fails when the configuration loads or is edited rather
    /// than at run time, where ``matches(_:_:)`` would treat it as matching nothing.
    ///
    /// - Throws: `Failure.invalidPattern` naming the first bad pattern.
    public func validate() throws {
        for pattern in deny + allow {
            do { _ = try RegexCache.regex(pattern) } catch { throw Failure.invalidPattern(pattern) }
        }
    }

    /// Applies the deny and allow patterns to a command line. The deny patterns also run over the line's
    /// normalised spelling (`RuleRiskClassifier.normalisedForms`), so a quote or escape inside a word
    /// (`w''isp approvals approve`, `\sudo`) or `$IFS` between words hides nothing from them; the allow
    /// patterns run over the line as written. The built-in deny patterns (`defaultDeny`) are shapes of what runs, so
    /// they read the line with the data of printing and searching programs written `''`
    /// (`RuleRiskClassifier.Spellings`): a pattern (`grep -vE "grep|bash -c"`) or a message is not refused as a pipe
    /// into a shell. A pattern the configuration adds reads the whole text, data included.
    ///
    /// - Parameter command: The whole command line, as the model or the person wrote it.
    /// - Returns: `.allowed`, or `.denied` naming the first deny pattern that matched, or saying that no allow
    ///   pattern did.
    public func check(_ command: String) -> Verdict {
        let spellings = RuleRiskClassifier.spellings(of: command)
        let text = [command] + [spellings.normalised].filter { $0 != command }
        let commands = [spellings.maskedRaw] + [spellings.maskedNormalised].filter { $0 != spellings.maskedRaw }
        let builtIn = Set(Self.defaultDeny)
        for pattern in deny
        where (builtIn.contains(pattern) ? commands : text).contains(where: { Self.matches(pattern, $0) }) {
            return .denied("command matches deny pattern \(pattern)")
        }
        if !allow.isEmpty, !allow.contains(where: { Self.matches($0, command) }) {
            return .denied("command matches no allow pattern")
        }
        return .allowed
    }

    /// The Seatbelt profile with `writableRoot` as the writable project directory.
    ///
    /// Everything is allowed except writes outside the writable set and, when `allowNetwork` is false, all
    /// networking. Paths are canonicalised, because Seatbelt matches real paths and `/tmp` and `/var` are
    /// symlinks. The root is fixed by the harness (the launch directory), never by a per-command working
    /// directory, so the model cannot widen the writable set by choosing where a command runs (ADR 0009, amended
    /// 2026-09-19). `/dev/null`, the terminal, and `/dev/fd/` stay writable for the shell's redirections.
    ///
    /// - Parameters:
    ///   - writableRoot: The project directory commands may write under.
    ///   - temporaryDirectory: The process's `$TMPDIR`.
    ///   - userCacheDirectory: The per-user cache directory (`DARWIN_USER_CACHE_DIR`), where Clang keeps
    ///     its module cache; without it a build that compiles a C module inside the sandbox fails. Nil
    ///     omits it.
    ///   - home: The user's home, for expanding `~` in the configured paths.
    ///   - protected: Directories never writable, whatever the writable set holds: wisp's own home, whose
    ///     approvals, facts, configuration, and pending answers a command must not change. Denied after the
    ///     allow rule, so the denial wins (Seatbelt applies the last matching rule); a protected directory
    ///     inside the writable set is noted in a comment in the profile.
    /// - Returns: The profile text for `sandbox-exec -p`.
    public func seatbeltProfile(
        writableRoot: String, temporaryDirectory: String, userCacheDirectory: String? = nil, home: String,
        protected: [String] = []
    ) -> String {
        let writable = writableRoots(
            writableRoot: writableRoot, temporaryDirectory: temporaryDirectory,
            userCacheDirectory: userCacheDirectory, home: home)
        let subpaths = writable.map { "(subpath \(Self.quote($0)))" }
        var lines = [
            "(version 1)",
            "(allow default)",
            "(deny file-write*)",
            "(allow file-write* \(subpaths.joined(separator: " ")) (literal \"/dev/null\") (regex #\"^/dev/(tty|fd/)\"))",
        ]
        let denied = protected.map(Self.canonical)
        for path in Self.inside(denied, writable) {
            lines.append("; note: \(path) is inside the writable set; writes to it stay denied")
        }
        lines += denied.map { "(deny file-write* (subpath \(Self.quote($0))))" }
        if !sandbox.allowNetwork {
            lines.append("(deny network*)")
        }
        return lines.joined(separator: "\n")
    }

    /// The canonical directories the sandbox lets commands write under: the same list the profile is
    /// built from, so `edit_file` is confined exactly as `run_command`'s writes are.
    ///
    /// - Parameters:
    ///   - writableRoot: The project directory commands may write under.
    ///   - temporaryDirectory: The process's `$TMPDIR`.
    ///   - userCacheDirectory: The per-user cache directory; nil omits it.
    ///   - home: The user's home, for expanding `~` in the configured paths.
    /// - Returns: Canonical paths without trailing slashes.
    public func writableRoots(
        writableRoot: String, temporaryDirectory: String, userCacheDirectory: String? = nil, home: String
    ) -> [String] {
        var writable = [temporaryDirectory, "/private/tmp"]
        if let project = Self.projectRoot(writableRoot, home: home) { writable.insert(project, at: 0) }
        if let userCacheDirectory { writable.append(userCacheDirectory) }
        writable += sandbox.writablePaths.map { $0.hasPrefix("~") ? home + $0.dropFirst() : $0 }
        return writable.map { Self.canonical($0) }
    }

    /// The directory wisp was started in (`$PWD`), as the project commands may write in, or nil when it is a
    /// privileged folder (`privilegedFolder`): commands then write only to the temporary folders and the configured
    /// paths ([ADR 0077](../../../../docs/decisions/0077-no-project-folder-in-privileged-folders.md)). A path in
    /// `commandPolicy.sandbox.writablePaths` makes such a folder writable for someone who wants it.
    ///
    /// - Parameters:
    ///   - root: The launch directory.
    ///   - home: The home directory.
    /// - Returns: The root, canonical, or nil.
    public static func projectRoot(_ root: String, home: String) -> String? {
        privilegedFolder(root, home: home) == nil ? canonical(root) : nil
    }

    /// The system folders whose contents are never a project: macOS's own, the applications, the Unix tree, and the
    /// volumes' mount point. `/private` holds `/etc` and `/var`; its temporary folders are writable anyway.
    static let systemFolders = [
        "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/opt", "/private", "/dev", "/cores",
    ]

    /// Why `root` is a privileged folder that gives no project folder, as the note and the doctor say it: the home
    /// folder or above it (`/`, `/Users`, which would make the whole home writable), the home's `Library` (app data
    /// and keychains), the volumes' mount point, or a system folder; nil for any other folder.
    ///
    /// - Parameters:
    ///   - root: The launch directory.
    ///   - home: The home directory.
    /// - Returns: The reason, or nil.
    public static func privilegedFolder(_ root: String, home: String) -> String? {
        let project = canonical(root)
        let home = canonical(home)
        if project == home { return "your home folder" }
        if contains(project, home) { return "\(project), above your home folder" }
        if contains(home + "/Library", project) { return "\(project), in your Library folder" }
        if project == "/Volumes" { return "/Volumes, where every disk is mounted" }
        for temporary in ["/private/tmp", "/private/var/folders"] where contains(temporary, project) { return nil }
        if systemFolders.contains(where: { contains($0, project) }) { return "\(project), a system folder" }
        return nil
    }

    /// The canonical `paths` that lie under one of the canonical `roots` (or are one).
    ///
    /// Used to note in the profile a protected directory that the writable set would otherwise cover.
    ///
    /// - Parameters:
    ///   - paths: Canonical paths.
    ///   - roots: Canonical directories.
    /// - Returns: The paths inside, in order.
    public static func inside(_ paths: [String], _ roots: [String]) -> [String] {
        paths.filter { path in roots.contains { Self.contains($0, path) } }
    }

    /// Whether the canonical `path` is the canonical `root` or lies under it.
    ///
    /// A component-wise prefix test: `/a/bc` is not under `/a/b`. Both paths must already be canonical.
    ///
    /// - Parameters:
    ///   - root: A canonical directory.
    ///   - path: A canonical path.
    /// - Returns: True when `path` is `root` or a descendant.
    static func contains(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Why a policy is unusable.
    public enum Failure: Error, CustomStringConvertible, Equatable {
        /// A deny or allow pattern is not a valid regular expression.
        case invalidPattern(String)

        /// Human-readable explanation.
        public var description: String {
            switch self {
            case .invalidPattern(let pattern): "invalid command policy pattern: \(pattern)"
            }
        }
    }

    /// Whether `pattern` matches anywhere in `command`, compiled once through ``RegexCache``.
    ///
    /// An uncompilable pattern matches nothing here; ``validate()`` is what reports it.
    ///
    /// - Parameters:
    ///   - pattern: A regular expression.
    ///   - command: The text to search.
    /// - Returns: True on a match.
    private static func matches(_ pattern: String, _ command: String) -> Bool {
        guard let regex = try? RegexCache.regex(pattern) else { return false }
        return regex.matches(anywhereIn: command)
    }

    /// Resolves symlinks with `realpath(3)` (for example `/var` to `/private/var`) and strips a
    /// trailing slash. For a path that does not exist yet, the longest existing prefix is resolved
    /// and the remainder appended unchanged, so a writable directory a build has not made yet still gets the real
    /// path Seatbelt will see once it exists.
    ///
    /// - Parameter path: An absolute path.
    /// - Returns: The resolved path without a trailing slash (`/` stays `/`).
    public static func canonical(_ path: String) -> String {
        var existing = path
        var remainder: [String] = []
        var resolved = existing
        while true {
            if let real = realpath(existing, nil) {
                resolved = String(cString: real)
                free(real)
                break
            }
            guard existing.count > 1 else { break }
            let url = URL(fileURLWithPath: existing)
            remainder.insert(url.lastPathComponent, at: 0)
            existing = url.deletingLastPathComponent().path
        }
        for component in remainder {
            resolved += resolved.hasSuffix("/") ? component : "/" + component
        }
        while resolved.count > 1, resolved.hasSuffix("/") { resolved.removeLast() }
        return resolved
    }

    /// Quotes a path for a Seatbelt string literal, escaping backslashes and double quotes so a directory's name
    /// cannot end the literal and add rules of its own.
    ///
    /// - Parameter path: The path to quote.
    /// - Returns: The quoted literal.
    static func quote(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
