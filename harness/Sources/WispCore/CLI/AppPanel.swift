import Foundation
import Observation

/// What `Wisp.app`'s window shows and does when it is opened from the Finder
/// ([ADR 0091](../../../../docs/decisions/0091-wisp-app-window.md)): whether wisp is on `PATH` and an offer to link it
/// (ADR 0073); the recent releases, the running one marked, with the newest installable (ADR 0074); and the models wisp
/// can run, with enable, disable, check, uninstall, pull, and add (`ModelActions`, as `wisp models` does them). The
/// window is a view of this; everything it does goes through `Services`, and every question to the person through
/// `Prompts`, so tests drive it without AppKit or the network.
@MainActor @Observable public final class AppPanel {
    /// What the panel does, as the executable wires it: the same calls `wisp install`, `wisp update`, and
    /// `wisp models` make.
    public struct Services {
        /// The install dialog's state for the running `wisp` (`AppInstall.welcome`).
        public var welcome: @MainActor () -> AppInstall.Welcome
        /// Links wisp onto `PATH`, returning the lines to show; with `true`, replacing links to another Wisp, as
        /// `wisp install --force` does (never a file).
        public var install: @MainActor (Bool) throws -> [String]
        /// Asks GitHub for the recent releases, kept and recorded as a check (`AppUpdate.checkListing`).
        public var releases: @MainActor () async -> (releases: [AppUpdate.Published], failure: String?)
        /// The last check's state, when `updates.check` is on and none is due; nil otherwise.
        public var lastCheck: @MainActor () -> AppUpdate.State?
        /// Whether a check is due now: `updates.check` is on and the last one is a day old.
        public var checkIsDue: @MainActor () -> Bool
        /// Replaces the app with a release, returning the headline and text to show.
        public var update: @MainActor (AppUpdate.Release) async -> (title: String, text: String)
        /// The install the running `wisp` came from, which decides what can be updated.
        public var source: AppInstall.Source
        /// The models every backend lists, and the backends that could not be asked, as `wisp models list` has them.
        public var models: @MainActor () async -> ModelListing.Listing
        /// Turns a model on or off, telling each line.
        public var setEnabled: @MainActor (String, Bool, @escaping @Sendable (String) -> Void) async throws -> Void
        /// Checks what a model can do, telling each line.
        public var check: @MainActor (String, @escaping @Sendable (String) -> Void) async throws -> Void
        /// Removes a model, through the dialog; true when it was removed.
        public var uninstall: @MainActor (String, ModelActions.UninstallDialog) async throws -> Bool
        /// Pulls a model from Hugging Face through the dialog.
        public var pull: @MainActor (String, PullDialog) async throws -> PullResult
        /// Links a GGUF file for wisp's llama.cpp server under a name, or the file's own, returning the lines to show.
        public var add: @MainActor (URL, String?) throws -> [String]
        /// Forgets a model wisp remembers that no runtime serves, returning the line to show (ADR 0092).
        public var forget: @MainActor (String) async throws -> String
        /// The settings the window shows, as `config.json` holds them now.
        public var settings: @MainActor () -> Settings
        /// Sets one setting as `wisp config set` does, returning the line to show (`model: system → …`).
        public var setSetting: @MainActor (String, String) throws -> String
        /// Where the command-line tool stands (`AppInstall.status`).
        public var installStatus: @MainActor () -> AppInstall.Status
        /// Removes the command-line tool's links as `wisp uninstall` does, returning the lines to show.
        public var unlink: @MainActor () throws -> [String]
        /// Whose llama.cpp server wisp uses, the approved `llama-server`, and its Login Item's state.
        public var server: @MainActor () -> ServerStatus = { ServerStatus(mode: "off", binary: nil, agent: "") }
        /// A `llama-server` to approve: the file chosen, or with nil the one approved already or found in Homebrew's
        /// `bin`; nil when none is found.
        public var serverBinary: @MainActor (URL?) throws -> ServerBinary? = { _ in nil }
        /// Approves a binary and turns wisp's server on, or with nil turns it off, as `wisp config set` does.
        public var setServer: @MainActor (ServerBinary?) throws -> [String] = { _ in [] }
        /// The GGUF models found on this Mac (`GGUFDiscovery`, ADR 0093).
        public var found: @MainActor () -> [GGUFDiscovery.Found] = { [] }

        /// Creates the services.
        public init(
            welcome: @escaping @MainActor () -> AppInstall.Welcome,
            install: @escaping @MainActor (Bool) throws -> [String],
            releases: @escaping @MainActor () async -> (releases: [AppUpdate.Published], failure: String?),
            lastCheck: @escaping @MainActor () -> AppUpdate.State?, checkIsDue: @escaping @MainActor () -> Bool,
            update: @escaping @MainActor (AppUpdate.Release) async -> (title: String, text: String),
            source: AppInstall.Source, models: @escaping @MainActor () async -> ModelListing.Listing,
            setEnabled: @escaping @MainActor (String, Bool, @escaping @Sendable (String) -> Void) async throws -> Void,
            check: @escaping @MainActor (String, @escaping @Sendable (String) -> Void) async throws -> Void,
            uninstall: @escaping @MainActor (String, ModelActions.UninstallDialog) async throws -> Bool,
            pull: @escaping @MainActor (String, PullDialog) async throws -> PullResult,
            add: @escaping @MainActor (URL, String?) throws -> [String],
            forget: @escaping @MainActor (String) async throws -> String,
            settings: @escaping @MainActor () -> Settings,
            setSetting: @escaping @MainActor (String, String) throws -> String,
            installStatus: @escaping @MainActor () -> AppInstall.Status,
            unlink: @escaping @MainActor () throws -> [String]
        ) {
            self.welcome = welcome
            self.install = install
            self.releases = releases
            self.lastCheck = lastCheck
            self.checkIsDue = checkIsDue
            self.update = update
            self.source = source
            self.models = models
            self.setEnabled = setEnabled
            self.check = check
            self.uninstall = uninstall
            self.pull = pull
            self.add = add
            self.forget = forget
            self.settings = settings
            self.setSetting = setSetting
            self.installStatus = installStatus
            self.unlink = unlink
        }
    }

    /// Wisp's own llama.cpp server as the window shows it.
    public struct ServerStatus: Equatable, Sendable {
        /// `llamacpp.server`: `off`, `llama-app`, or `wisp`.
        public var mode: String
        /// The approved `llama-server`, or nil when none is.
        public var binary: String?
        /// Its Login Item's state in words; empty unless the server is wisp's.
        public var agent: String

        /// Whether wisp runs its own server.
        public var isOn: Bool { mode == LlamaCppServer.wisp.rawValue }

        /// Creates a status.
        public init(mode: String, binary: String?, agent: String) {
            self.mode = mode
            self.binary = binary
            self.agent = agent
        }
    }

    /// A `llama-server` binary as the confirmation names it.
    public struct ServerBinary: Equatable, Sendable {
        /// Its path.
        public var path: String
        /// Its SHA-256, lower-case hex.
        public var sha256: String

        /// Creates a binary.
        public init(path: String, sha256: String) {
            self.path = path
            self.sha256 = sha256
        }
    }

    /// The settings the window changes: the default model (`model`) and the daily check (`updates.check`).
    public struct Settings: Equatable, Sendable {
        /// The default model, as `--model` spells it.
        public var defaultModel: String
        /// Whether wisp asks GitHub once a day for a newer release.
        public var dailyCheck: Bool

        /// Creates the settings.
        public init(defaultModel: String, dailyCheck: Bool) {
            self.defaultModel = defaultModel
            self.dailyCheck = dailyCheck
        }
    }

    /// How the panel asks the person: the window's sheets and panels.
    public struct Prompts {
        /// Asks a yes-or-no question with a headline, text, and the button that says yes; no is the default.
        public var confirm: @MainActor (String, String, String) async -> Bool
        /// Asks the person to type, with a headline and text; nil when they cancel.
        public var typed: @MainActor (String, String) async -> String?
        /// Puts the publisher question's lines; anything but once or trust refuses.
        public var publisher: @MainActor ([String]) async -> PublisherCheck.Answer
        /// Asks for a GGUF file; nil when they cancel.
        public var file: @MainActor () async -> URL?
        /// Tells the person something that needs no answer: a headline and text.
        public var tell: @MainActor (String, String) async -> Void
        /// Asks with a headline, text, and buttons, the first the default; the index chosen, or nil for Cancel.
        public var choose: @MainActor (String, String, [String]) async -> Int? = { _, _, _ in nil }
        /// Asks for a `llama-server` binary; nil when they cancel.
        public var binary: @MainActor () async -> URL? = { nil }

        /// Creates the prompts.
        public init(
            confirm: @escaping @MainActor (String, String, String) async -> Bool,
            typed: @escaping @MainActor (String, String) async -> String?,
            publisher: @escaping @MainActor ([String]) async -> PublisherCheck.Answer,
            file: @escaping @MainActor () async -> URL?, tell: @escaping @MainActor (String, String) async -> Void
        ) {
            self.confirm = confirm
            self.typed = typed
            self.publisher = publisher
            self.file = file
            self.tell = tell
        }
    }

    /// Where the update section stands.
    public enum UpdateState: Equatable, Sendable {
        /// Not asked yet this time; the text says how to ask, or what the last daily check found.
        case idle(String)
        /// Asking GitHub.
        case checking
        /// The recent releases, what can be done, and the release Update installs, if any.
        case listed([AppUpdate.Published], advice: String, installable: AppUpdate.Release?)
        /// The request failed.
        case failed(String)
        /// Downloading, checking, and replacing the app.
        case updating(String)
    }

    /// One model's row.
    public struct ModelRow: Equatable, Identifiable, Sendable {
        /// The model, as `--model` spells it.
        public var name: String
        /// Its size, format, and window, in a line.
        public var detail: String
        /// Whether it is turned on.
        public var enabled: Bool
        /// Why it cannot be used, or nil.
        public var problem: String?
        /// Whether wisp can remove it: a local runtime's model, not one of Apple's.
        public var removable: Bool
        /// Whether its runtime serves it now; false for a model wisp remembers whose runtime does not, which `problem`
        /// then explains, and which can be forgotten (ADR 0092).
        public var available: Bool
        /// The runtime, as the listing names it: `on-device`, `Ollama`, `MLX`, …
        public var runtime: String
        /// Bytes its weights take, or 0 when not known, so the table sorts by it.
        public var bytes: Int
        /// The context window wisp would use, or 0 when not known.
        public var contextSize: Int
        /// Whether it can serve a conversation: available, and no other problem.
        public var usable: Bool { available && problem == nil }

        /// Its size for people, or an empty string.
        public var size: String {
            bytes > 0 ? ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) : ""
        }

        /// The row's identity: its name.
        public var id: String { name }

        /// The row for a listing's entry.
        ///
        /// - Parameter entry: The entry.
        public init(_ entry: ModelListing.Entry) {
            name = entry.selection.description
            var parts: [String] = []
            if let parameters = entry.parameters { parts.append(parameters) }
            if let format = entry.format { parts.append(format) }
            if let bytes = entry.bytes {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
            }
            if parts.isEmpty, !entry.detail.isEmpty { parts.append(entry.detail) }
            if entry.capabilities.contains("toolCalling") { parts.append("Uses tools") }
            detail = parts.joined(separator: " · ")
            enabled = entry.enabled
            problem = entry.problem
            if case .local = entry.selection { removable = true } else { removable = false }
            available = entry.available
            runtime = entry.runtime
            bytes = entry.bytes ?? 0
            contextSize = entry.contextSize ?? 0
        }
    }

    /// The running version.
    public let version: String
    /// The notes this build shipped with, shown on the Updates tab without a request.
    public let notes: AppUpdate.Notes?
    /// The install section.
    public private(set) var welcome: AppInstall.Welcome
    /// What the last install or uninstall said, if one ran.
    public private(set) var installNote: String?
    /// Where the command-line tool stands.
    public private(set) var installStatus: AppInstall.Status
    /// The default model and the daily check, as `config.json` holds them.
    public private(set) var settings: Settings
    /// Wisp's own llama.cpp server.
    public private(set) var server = ServerStatus(mode: "off", binary: nil, agent: "")
    /// The GGUF models found on this Mac that are not linked yet, shown while wisp's server is on.
    public private(set) var found: [GGUFDiscovery.Found] = []
    /// The update section.
    public private(set) var update: UpdateState
    /// The models, as last listed.
    public private(set) var models: [ModelRow] = []
    /// One line per backend that could not be asked, so a model missing from the list has a reason beside it.
    public private(set) var unreachable: [String] = []
    /// Whether the models are being listed.
    public private(set) var listing = false
    /// What a model action is doing, while one runs; the model buttons wait for it.
    public private(set) var busy: String?
    /// How far a pull has got, while one runs.
    public private(set) var progress: PullProgress?
    /// What the model actions said, the latest last, at most `logLimit` lines.
    public private(set) var log: [String] = []
    /// How many lines `log` keeps.
    static let logLimit = 200

    /// What the panel does.
    private let services: Services
    /// How it asks.
    private let prompts: Prompts
    /// Stops the running pull.
    private var stop: CommandStop?

    /// A panel over `services`, asking through `prompts`.
    ///
    /// - Parameters:
    ///   - services: What it does.
    ///   - prompts: How it asks.
    ///   - version: The running version.
    ///   - notes: The notes this build shipped with.
    public init(
        services: Services, prompts: Prompts, version: String = WispVersion.current,
        notes: AppUpdate.Notes? = AppUpdate.shipped
    ) {
        self.services = services
        self.prompts = prompts
        self.version = version
        self.notes = notes
        welcome = services.welcome()
        installStatus = services.installStatus()
        settings = services.settings()
        update = .idle(Self.idleText(services.lastCheck(), current: version))
    }

    /// The models whose name, runtime, or detail holds `query`, ignoring case; every model for an empty query.
    ///
    /// - Parameters:
    ///   - rows: The models.
    ///   - query: What the search field holds.
    /// - Returns: The matching models, in their order.
    public static func filter(_ rows: [ModelRow], _ query: String) -> [ModelRow] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return rows }
        return rows.filter { row in
            let text = "\(row.name) \(row.runtime) \(row.detail)".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    /// The Updates tab's headline and the line under it, as Software Update puts them.
    public var updateHeadline: (title: String, detail: String) {
        switch update {
        case .idle(let text): ("Wisp \(version)", text)
        case .checking: ("Checking for Updates…", "Asking GitHub for the recent releases.")
        case .failed(let text): ("Could Not Check for Updates", text)
        case .updating(let text): ("Updating Wisp…", text)
        case .listed(_, let advice, let release?): ("Wisp \(release.version) Is Available", advice)
        case .listed(let releases, let advice, nil):
            AppUpdate.Version(version).map { "\($0)" } == releases.first?.release.version
                || releases.isEmpty
                ? ("Wisp Is Up to Date", "Wisp \(version) is the latest release.") : ("Wisp \(version)", advice)
        }
    }

    /// What the update section says before it is asked: what the daily check last found, or that it has not run.
    ///
    /// - Parameters:
    ///   - state: The last check's state, when `updates.check` is on.
    ///   - current: The running version.
    /// - Returns: The text.
    static func idleText(_ state: AppUpdate.State?, current: String) -> String {
        guard let state, state.failure == nil else { return "Not checked yet." }
        let day = state.checkedAt.formatted(.iso8601.year().month().day())
        if let newer = state.newer(than: current) { return "Last checked \(day): Wisp \(newer) is available." }
        return "Last checked \(day): up to date."
    }

    /// A backend that could not be asked, as the window says it: without the scheme the listing puts first, which the
    /// text names again, and starting with a capital, such as `No Ollama server at http://127.0.0.1:11434: …`.
    ///
    /// - Parameter line: The listing's line, `ollama: no Ollama server at …`.
    /// - Returns: The note.
    static func unreachableNote(_ line: String) -> String {
        var text = Substring(line)
        if let colon = text.firstIndex(of: ":"), !text[..<colon].contains(" ") {
            text = text[text.index(after: colon)...].drop { $0 == " " }
        }
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// What Update installs: the newest release, when it is newer than `current`, has a disk image, and this install
    /// can replace itself; nil otherwise. Only the newest is installed (ADR 0091, decision 2).
    ///
    /// - Parameters:
    ///   - releases: The releases, newest first.
    ///   - current: The running version.
    ///   - source: The install.
    /// - Returns: The release.
    static func installable(
        _ releases: [AppUpdate.Published], current: String, source: AppInstall.Source
    ) -> AppUpdate.Release? {
        guard let newest = releases.first?.release, newest.image != nil,
            let found = AppUpdate.Version(newest.version), let running = AppUpdate.Version(current), running < found,
            (try? AppUpdate.app(of: source)) != nil
        else { return nil }
        return newest
    }

    // MARK: - Opening

    /// What opening the window starts: the models listed, and, with `updates.check` on and a check due, the releases
    /// asked for, as the Finder dialog did before (ADR 0074, decision 6).
    public func start() async {
        if services.checkIsDue() { await checkForUpdates() }
        await refreshModels()
    }

    // MARK: - Install

    /// Links wisp onto `PATH`, and shows what was done.
    public func install() {
        do {
            installNote = try services.install(false).joined(separator: "\n")
        } catch {
            installNote = "Wisp could not be installed: \(error)"
        }
        welcome = services.welcome()
        installStatus = services.installStatus()
    }

    /// Points links to another Wisp at this app after the person confirms, as `wisp install --force` does: only links
    /// are replaced, never a file, and the other Wisp stays where it is.
    public func replaceLinks() async {
        guard let other = welcome.replaces else { return }
        let yes = await prompts.confirm(
            "Install the Command-Line Tool from This App?",
            "wisp and wisp-tui now run the Wisp at \(other). Their links are pointed at this app instead; the other "
                + "Wisp stays where it is.", "Install")
        guard yes else { return }
        do {
            installNote = try services.install(true).joined(separator: "\n")
        } catch {
            installNote = "The links could not be replaced: \(error)"
        }
        refreshInstall()
    }

    /// Reads where the command-line tool stands again, as the Install tab does each time it is shown, so something
    /// moved out of the way in the Finder is seen.
    public func refreshInstall() {
        welcome = services.welcome()
        installStatus = services.installStatus()
    }

    /// Removes the command-line tool's links after the person confirms, as `wisp uninstall` does: only links into
    /// this app, and wisp's own llama.cpp server's Login Item when it is registered. The app and `~/.wisp` stay.
    public func unlink() async {
        let yes = await prompts.confirm(
            "Remove the Command-Line Tool?",
            "This removes the wisp and wisp-tui links to this app\(installStatus.linkedIn.map { " from \($0)" } ?? ""), "
                + "and wisp's own llama.cpp server's Login Item if it is registered. Wisp.app and your settings stay.",
            "Remove")
        guard yes else { return }
        do {
            installNote = try services.unlink().joined(separator: "\n")
        } catch {
            installNote = "The links could not be removed: \(error)"
        }
        welcome = services.welcome()
        installStatus = services.installStatus()
    }

    // MARK: - Settings

    /// Makes `row` the default model (`model` in `config.json`), as `wisp config set model` does.
    ///
    /// - Parameter row: The model; one that is not usable, or is turned off, is not made the default.
    public func makeDefault(_ row: ModelRow) async {
        guard row.usable, row.enabled, row.name != settings.defaultModel else { return }
        await run("Making \(row.name) the default…") { say in say(try self.services.setSetting("model", row.name)) }
        settings = services.settings()
    }

    /// Turns the daily check for a newer release on or off (`updates.check`).
    ///
    /// - Parameter on: Whether wisp asks GitHub once a day.
    public func setDailyCheck(_ on: Bool) async {
        do {
            append(try services.setSetting("updates.check", on ? "true" : "false"))
        } catch {
            await prompts.tell("The Setting Could Not Be Changed", "\(error)")
        }
        settings = services.settings()
    }

    // MARK: - Update

    /// Asks GitHub for the recent releases and shows them, with what can be done.
    public func checkForUpdates() async {
        guard update != .checking, !isUpdating else { return }
        update = .checking
        let result = await services.releases()
        if let failure = result.failure {
            update = .failed("GitHub could not be asked: \(failure).")
            return
        }
        update = .listed(
            result.releases,
            advice: AppUpdate.advice(result.releases, current: version, source: services.source, command: "Update"),
            installable: Self.installable(result.releases, current: version, source: services.source))
    }

    /// Whether an update is running.
    public var isUpdating: Bool {
        if case .updating = update { true } else { false }
    }

    /// Installs the newest release, after the person confirms what it does.
    public func installUpdate() async {
        guard case .listed(let releases, let advice, let release?) = update else { return }
        let yes = await prompts.confirm(
            "Update to Wisp \(release.version)?",
            "This is \(version). Update downloads \(release.imageName) to your Downloads folder, checks that it is "
                + "signed by wisp's developer and notarised by Apple, and replaces this app with the one inside.",
            "Update")
        guard yes else { return }
        update = .updating("Downloading and checking Wisp \(release.version)…")
        let outcome = await services.update(release)
        update = .listed(releases, advice: advice, installable: release)
        await prompts.tell(outcome.title, outcome.text)
    }

    // MARK: - Models

    /// Lists the models again.
    public func refreshModels() async {
        listing = true
        defer { listing = false }
        let listing = await services.models()
        models = listing.shown(all: false).map(ModelRow.init)
        server = services.server()
        found = server.isOn ? services.found().filter { !Self.isAdded($0) } : []
        unreachable = listing.unreachable.map(Self.unreachableNote)
    }

    /// Turns a model on or off; turning one on checks what it can do when that is undeclared.
    ///
    /// - Parameter row: The model.
    public func toggle(_ row: ModelRow) async {
        await run(row.enabled ? "Turning \(row.name) off…" : "Turning \(row.name) on…") { say in
            try await self.services.setEnabled(row.name, !row.enabled, say)
        }
    }

    /// Checks what a model can do: it is loaded and asked three questions.
    ///
    /// - Parameter row: The model.
    public func check(_ row: ModelRow) async {
        await run("Checking \(row.name)…") { say in try await self.services.check(row.name, say) }
    }

    /// Removes a model after the person types its name, as `wisp models uninstall` asks (ADR 0075, decision 3).
    ///
    /// - Parameter row: The model.
    public func uninstall(_ row: ModelRow) async {
        await run("Uninstalling \(row.name)…") { say in
            var plan: [String] = []
            let dialog = ModelActions.UninstallDialog(
                interactive: true,
                show: { line in
                    plan.append(line)
                    say(line)
                },
                typed: { prompt in
                    await self.prompts.typed(
                        "Uninstall \(row.name)?", (plan + ["", prompt + "."]).joined(separator: "\n"))
                })
            _ = try await self.services.uninstall(row.name, dialog)
        }
    }

    /// Forgets a model wisp remembers that no runtime serves, after the person confirms, as `wisp models forget` does.
    ///
    /// - Parameter row: The model.
    public func forget(_ row: ModelRow) async {
        guard !row.available else { return }
        let yes = await prompts.confirm(
            "Forget \(row.name)?",
            "Wisp stops listing it. Nothing on disk or in config.json changes, and it is listed again if its runtime "
                + "serves it later.", "Forget")
        guard yes else { return }
        await run("Forgetting \(row.name)…") { say in say(try await self.services.forget(row.name)) }
    }

    /// Pulls a model from Hugging Face, after the questions `wisp models pull` asks (ADR 0052).
    ///
    /// - Parameter repository: The repository, as typed.
    public func pull(_ repository: String) async {
        let text = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let stop = CommandStop()
        self.stop = stop
        defer {
            self.stop = nil
            progress = nil
        }
        await run("Pulling \(text)…") { say in
            let dialog = PullDialog(
                interactive: true, show: { say($0) }, notice: say,
                publisher: { summary in await self.prompts.publisher(PublisherCheck.question(for: summary)) },
                confirm: { question in await self.prompts.confirm("Pull \(text)?", question, "Download") },
                progress: { step in Task { @MainActor in self.progress = step } }, stop: stop)
            let result = try await self.services.pull(text, dialog)
            if let closing = result.closing { say(closing) }
        }
    }

    /// Whether a pull is running that `stopPull` can stop.
    public var canStop: Bool { stop != nil }

    /// Stops the running pull; what arrived is kept for the next pull to resume.
    public func stopPull() {
        _ = stop?.request()
    }

    /// Links a GGUF file the person chooses for wisp's llama.cpp server.
    public func add() async {
        guard let file = await prompts.file() else { return }
        await run("Adding \(file.lastPathComponent)…") { say in
            for line in try self.services.add(file, nil) { say(line) }
        }
    }

    /// Whether a found model is linked already, under any name.
    ///
    /// - Parameter found: The model.
    /// - Returns: True when linked.
    static func isAdded(_ found: GGUFDiscovery.Found) -> Bool {
        if case .added = found.state { return true }
        return false
    }

    /// Links a model found on this Mac under its name, as `wisp models add PATH --name NAME` does (ADR 0093).
    ///
    /// - Parameter found: The model.
    public func add(_ found: GGUFDiscovery.Found) async {
        guard found.state == .new else { return }
        await run("Adding \(found.name)…") { say in
            for line in try self.services.add(found.path, found.name) { say(line) }
        }
    }

    // MARK: - wisp's llama.cpp server

    /// Turns wisp's own llama.cpp server on after the person confirms the `llama-server` it will run, named by path
    /// and digest, as `wisp config set llamacpp.serverPath` and `llamacpp.server wisp` do (ADR 0093, decision 4):
    /// the one approved already or found in Homebrew's `bin`, or one they choose.
    public func turnOnServer() async {
        var binary = try? services.serverBinary(nil)
        for _ in 0..<3 {
            guard let current = binary else {
                guard let chosen = await prompts.binary() else { return }
                do {
                    binary = try services.serverBinary(chosen)
                } catch {
                    await prompts.tell("Wisp Cannot Run This File", "\(error)")
                    return
                }
                continue
            }
            let answer = await prompts.choose(
                "Turn On Wisp’s llama.cpp Server?",
                "Wisp approves and runs \(current.path)\n\nSHA-256 \(current.sha256)\n\nIt serves the models you add, "
                    + "and a Login Item keeps it running; you can turn that off in System Settings or here.",
                ["Turn On", "Choose…"])
            switch answer {
            case 0:
                await run("Turning on wisp’s llama.cpp server…") { say in
                    for line in try self.services.setServer(current) { say(line) }
                }
                return
            case 1:
                binary = nil
            default:
                return
            }
        }
    }

    /// Turns wisp's own llama.cpp server off after the person confirms, as `wisp config set llamacpp.server off`
    /// does: its Login Item is unregistered; the approval and the linked models stay.
    public func turnOffServer() async {
        let yes = await prompts.confirm(
            "Turn Off Wisp’s llama.cpp Server?",
            "The server stops and its Login Item is removed. The models you added stay linked for when you turn it on "
                + "again.", "Turn Off")
        guard yes else { return }
        await run("Turning off wisp’s llama.cpp server…") { say in
            for line in try self.services.setServer(nil) { say(line) }
        }
    }

    /// Runs one model action at a time: says what it is doing, keeps what it says, shows a failure, and lists the
    /// models again afterwards.
    ///
    /// - Parameters:
    ///   - doing: What it is doing, for the person.
    ///   - body: The action, given how to say a line.
    private func run(_ doing: String, _ body: (@escaping @Sendable (String) -> Void) async throws -> Void) async {
        guard busy == nil else { return }
        busy = doing
        append(doing)
        let say: @Sendable (String) -> Void = { line in Task { @MainActor in self.append(line) } }
        do {
            try await body(say)
        } catch {
            await Task { @MainActor in }.value
            append("Error: \(error)")
            await prompts.tell("The Action Couldn’t Be Completed", "\(error)")
        }
        // The lines said from other tasks arrive before this one, which the main actor runs after them.
        await Task { @MainActor in }.value
        busy = nil
        await refreshModels()
    }

    /// Keeps a line of what the model actions said.
    ///
    /// - Parameter line: The line.
    private func append(_ line: String) {
        log.append(line)
        if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
    }
}
