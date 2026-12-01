import ArgumentParser
import Foundation
import WispCore

/// `wisp update`: replaces `Wisp.app` with the latest release, checked first (`AppUpdate`,
/// [ADR 0074](../../../docs/decisions/0074-wisp-update.md)). Run by the person; the default policy refuses it to the
/// model.
struct UpdateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update",
        abstract:
            "Update Wisp.app to the latest release, (--check) say whether there is one, or (--releases) list the "
            + "recent ones.",
        discussion:
            "Asks GitHub for the latest release. When it is newer, downloads Wisp-X.Y.Z.dmg and its sha256 to "
            + "~/Downloads, checks the checksum, that the app inside is signed by wisp's team and notarised, and "
            + "replaces Wisp.app whole, keeping the old one until the new one is in place, then registers the new app with Launch "
            + "Services and, when wisp's llama.cpp server's Login Item is registered, registers it again. When macOS will not let "
            + "it replace the app, it leaves the app as it was and opens the disk image for you to drag the new one. "
            + "A Homebrew install is told to run brew upgrade pidster/tap/wisp. updates.check (off by default) checks "
            + "once a day and shows a newer version in wisp doctor and the chat's status line. --releases lists the "
            + "last five releases with their day and notes, as Wisp.app's window does; only the newest is installed. --notes shows this version's own notes, "
            + "carried in wisp, without asking GitHub. --daily-check on or off sets updates.check, as Wisp.app's "
            + "\"Check for updates daily\" does.")

    /// On or off, for `--daily-check`.
    enum Switch: String, CaseIterable, ExpressibleByArgument {
        /// Turned on.
        case on
        /// Turned off.
        case off
    }

    @Flag(help: "Only say whether a newer release is out; download nothing.")
    var check = false

    @Flag(help: "List the recent releases with their notes; download nothing.")
    var releases = false

    @Flag(help: "Show this version's release notes, which it carries; asks nothing of GitHub.")
    var notes = false

    @Option(help: "Check for a newer release once a day (on) or not (off): sets updates.check; downloads nothing.")
    var dailyCheck: Switch?

    func validate() throws {
        if [check, releases, notes, dailyCheck != nil].filter({ $0 }).count > 1 {
            throw ValidationError("--check, --releases, --notes, and --daily-check are four ways to ask; give one")
        }
    }

    func run() async throws {
        if let dailyCheck {
            try ConfigCommand.apply("updates.check") {
                try ConfigEdit.set("updates.check", to: dailyCheck == .on ? "true" : "false", in: $0)
            }
            print(
                dailyCheck == .on
                    ? "wisp asks GitHub once a day for a newer release, and wisp doctor and the chat's status line say "
                        + "when one is out"
                    : "wisp no longer asks GitHub by itself; wisp update --check asks when you run it")
            return
        }
        if notes {
            for line in AppUpdate.notesLines(AppUpdate.shipped) { print(line) }
            return
        }
        if releases { return try await list() }
        let source = AppInstall.source(of: PackageLayout.current)
        var app: URL?
        if !check {
            do {
                app = try AppUpdate.app(of: source)
            } catch {
                throw Self.failure("\(error)")
            }
        }
        let session = try Wisp.begin(.init(entryPoint: .update))
        defer { session.end() }
        let current = WispVersion.current
        let result = await AppUpdate.check(home: Wisp.home, source: "cli", audit: session.audit)
        if let failure = result.failure { throw Self.failure("\(failure)") }
        guard let release = result.release, let newer = result.state.newer(than: current) else {
            print("wisp \(current) is the latest release")
            return
        }
        guard let app else {
            print("wisp \(newer) is available (this is \(current))")
            do {
                _ = try AppUpdate.app(of: source)
                print("update with: wisp update")
            } catch {
                print("\(error)")
            }
            return
        }
        let downloads =
            FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads")
        let outcome: AppUpdate.Outcome
        do {
            outcome = try await AppUpdate.update(
                app, to: release, downloads: downloads, audit: session.audit, source: "cli", note: { print($0) })
        } catch {
            throw Self.failure("\(error); \(app.path) is unchanged")
        }
        switch outcome {
        case .replaced(let app, let from, let to):
            print("updated \(app.path) from \(from) to \(to)")
            print("wisp processes already running, such as MCP servers, keep \(from) until they are started again")
            // Launch Services and the router's Login Item learn of the new app; nothing here fails the update.
            LlamaCppAgent.afterUpdate(app: app, home: Wisp.home, audit: session.audit, say: { print($0) })
        case .blocked(let reason, let image):
            print("\(app.path) is unchanged: \(reason)")
            _ = AppUpdate.run("/usr/bin/open", [image.path])
            print("opened \(image.path); drag Wisp.app onto Applications there to replace the old one")
            throw ExitCode.failure
        }
    }

    /// Lists the recent releases, the running one marked, and says what can be done about the newest.
    private func list() async throws {
        let session = try Wisp.begin(.init(entryPoint: .update))
        defer { session.end() }
        let result = await AppUpdate.checkListing(home: Wisp.home, source: "cli", audit: session.audit)
        if let failure = result.failure { throw Self.failure("\(failure)") }
        let source = AppInstall.source(of: PackageLayout.current)
        for line in AppUpdate.listing(result.releases, current: WispVersion.current, source: source) { print(line) }
    }

    /// Says why on standard error, and returns the exit status 1 to throw.
    private static func failure(_ message: String) -> ExitCode {
        FileHandle.standardError.write(Data("Error: \(message)\n".utf8))
        return .failure
    }
}
