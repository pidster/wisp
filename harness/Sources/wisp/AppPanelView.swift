import AppKit
import SwiftUI
import WispCore

/// One pane of `Wisp.app`'s window ([ADR 0091](../../../docs/decisions/0091-wisp-app-window.md)), shown under its tab
/// in the window's toolbar, laid out as Apple's own settings panes are: Install as a status row with the app's icon;
/// Updates as Software Update, a headline with one primary action, then what is new; Models as a searchable, sortable
/// table with the selected model's actions beneath it. `AppPanel` does the work.
struct AppPanelView: View {
    /// The window's panes, one per tab.
    enum Pane: String, CaseIterable {
        /// Whether wisp is on `PATH`, and the offer to link or unlink it.
        case install = "Install"
        /// The version, the daily check, what is new, and the recent releases.
        case updates = "Updates"
        /// The models, adding one, and what the actions said.
        case models = "Models"

        /// The tab's SF Symbol.
        var symbol: String {
            switch self {
            case .install: "terminal"
            case .updates: "arrow.triangle.2.circlepath"
            case .models: "cpu"
            }
        }

        /// The pane's size: each tab sizes the window to its content, as a settings window does.
        var size: CGSize {
            switch self {
            case .install: CGSize(width: 620, height: 300)
            case .updates: CGSize(width: 620, height: 600)
            case .models: CGSize(width: 720, height: 720)
            }
        }
    }

    /// What the window shows and does.
    let panel: AppPanel
    /// The pane this view shows.
    let pane: Pane

    /// The pane.
    var body: some View {
        Group {
            switch pane {
            case .install: InstallPane(panel: panel)
            case .updates: UpdatesPane(panel: panel)
            case .models: ModelsPane(panel: panel)
            }
        }
        .frame(width: pane.size.width, height: pane.size.height)
    }
}

/// The app's icon, as Apple's settings panes show an item's.
private struct AppIcon: View {
    /// The icon's side, in points.
    let size: CGFloat

    /// The icon.
    var body: some View {
        Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A status line: a coloured SF Symbol and text, as System Settings marks a state.
private struct StatusLabel: View {
    /// The text.
    let text: String
    /// Whether all is well: a green check, else an orange warning.
    let good: Bool

    /// The line.
    var body: some View {
        Label {
            Text(text).foregroundStyle(.secondary)
        } icon: {
            Image(systemName: good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(good ? .green : .orange)
        }
        .font(.callout)
    }
}

// MARK: - Install

/// Whether the command-line tool is installed, and Install or Uninstall.
private struct InstallPane: View {
    /// What the window shows and does.
    let panel: AppPanel

    /// The pane.
    var body: some View {
        Form {
            Section {
                HStack(alignment: .center, spacing: 12) {
                    AppIcon(size: 48)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Command-Line Tool").font(.headline)
                        if let folder = panel.installStatus.linkedIn {
                            StatusLabel(text: "Installed in \(folder)", good: true)
                        } else {
                            StatusLabel(text: "Not installed", good: false)
                        }
                    }
                    Spacer()
                    if panel.welcome.offersInstall {
                        Button("Install Command-Line Tool") { panel.install() }.keyboardShortcut(.defaultAction)
                    } else if panel.welcome.replaces != nil {
                        Button("Install Command-Line Tool…") { Task { await panel.replaceLinks() } }.keyboardShortcut(
                            .defaultAction)
                    } else if let folder = panel.welcome.blockedIn {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                    } else if panel.installStatus.removable {
                        Button("Uninstall…") { Task { await panel.unlink() } }
                    }
                }
                .padding(.vertical, 4)
            } footer: {
                Text(panel.welcome.text).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let note = panel.installNote {
                Section {
                    Text(note).font(.callout.monospaced()).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        // Seen again each time the tab is shown, so something moved away in the Finder is noticed.
        .onAppear { panel.refreshInstall() }
    }
}

// MARK: - Updates

/// Software Update for wisp: the headline and one action, the daily check, what is new, and the recent releases.
private struct UpdatesPane: View {
    /// What the window shows and does.
    let panel: AppPanel

    /// The pane.
    var body: some View {
        Form {
            Section {
                HStack(alignment: .center, spacing: 14) {
                    AppIcon(size: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(panel.updateHeadline.title).font(.title3.weight(.semibold))
                        Text(panel.updateHeadline.detail).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    action
                }
                .padding(.vertical, 4)
                Toggle(
                    "Check for updates daily",
                    isOn: Binding(
                        get: { panel.settings.dailyCheck }, set: { on in Task { await panel.setDailyCheck(on) } }))
            } footer: {
                Text(
                    "A check sends one request to GitHub, with nothing about you or this Mac. Only the newest release "
                        + "can be installed; it is checked as signed and notarised before it replaces this app."
                )
                .font(.footnote).foregroundStyle(.secondary)
            }
            if let notes = panel.notes {
                Section {
                    NotesView(text: notes.text)
                } header: {
                    Text("What’s New in Wisp \(notes.version)")
                } footer: {
                    HStack(spacing: 16) {
                        if let page = AppUpdate.page(for: notes.version) {
                            Link("Release Notes on GitHub", destination: page)
                        }
                        if let all = AppUpdate.allReleases { Link("All Releases", destination: all) }
                    }
                    .font(.footnote)
                }
            }
            if case .listed(let releases, _, _) = panel.update, !releases.isEmpty {
                Section("Recent Releases") {
                    ForEach(releases, id: \.release.version) { published in release(published) }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The one primary action: Update Now when the newest can be installed, a progress spinner while busy, else
    /// Check Now.
    @ViewBuilder private var action: some View {
        switch panel.update {
        case .checking, .updating:
            ProgressView().controlSize(.small)
        case .listed(_, _, .some):
            Button("Update Now") { Task { await panel.installUpdate() } }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        default:
            Button("Check Now") { Task { await panel.checkForUpdates() } }
        }
    }

    /// One release, its notes folded away.
    ///
    /// - Parameter published: The release.
    /// - Returns: The row.
    private func release(_ published: AppUpdate.Published) -> some View {
        let installed = AppUpdate.Version(panel.version).map { "\($0)" } == published.release.version
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                NotesView(text: published.notes)
                if let page = published.release.page { Link("Release Notes on GitHub", destination: page) }
            }
            .padding(.vertical, 4)
        } label: {
            LabeledContent {
                Text([published.day, installed ? "Installed" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
            } label: {
                Text("Wisp \(published.release.version)")
            }
        }
    }
}

/// A release's notes rendered as Apple's apps show them: headings, bullets, and paragraphs, with inline Markdown.
private struct NotesView: View {
    /// The notes, in Markdown.
    let text: String

    /// The notes.
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(AppUpdate.blocks(of: text).enumerated()), id: \.offset) { item in
                switch item.element {
                case .heading(let heading):
                    Text(heading).font(.subheadline.weight(.semibold)).padding(.top, item.offset == 0 ? 0 : 4)
                case .bullet(let body):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(.secondary)
                        Self.inline(body)
                    }
                case .paragraph(let body):
                    Self.inline(body)
                }
            }
        }
        .font(.callout)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Inline Markdown (code, bold, links) as styled text; the text as written when it does not parse.
    ///
    /// - Parameter markdown: The text.
    /// - Returns: The view.
    static func inline(_ markdown: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return Text((try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown))
    }
}

// MARK: - Models

/// The models as a searchable, sortable table, the selected one's actions beneath it, then adding a model.
private struct ModelsPane: View {
    /// What the window shows and does.
    let panel: AppPanel
    /// What the search field holds.
    @State private var query = ""
    /// The selected model.
    @State private var selection: AppPanel.ModelRow.ID?
    /// How the table is sorted.
    @State private var order = [KeyPathComparator(\AppPanel.ModelRow.name)]
    /// The repository typed for a pull.
    @State private var repository = ""

    /// The models shown: those the search matches, in the table's order.
    private var rows: [AppPanel.ModelRow] {
        AppPanel.filter(panel.models, query).sorted(using: order)
    }

    /// The selected model's row.
    private var selected: AppPanel.ModelRow? {
        panel.models.first { $0.id == selection }
    }

    /// The pane.
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Search", text: $query, prompt: Text("Search Models"))
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                if panel.listing { ProgressView().controlSize(.small) }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await panel.refreshModels() } }
                    .labelStyle(.iconOnly).disabled(panel.busy != nil).help("List the models again")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            table
            actionBar
            Divider()
            Form {
                server
                if !panel.found.isEmpty { found }
                addModel
                if !panel.log.isEmpty { activity }
            }
            .formStyle(.grouped)
            .frame(height: 330)
        }
    }

    /// The table: the name (the default marked), runtime, size, context, whether it is available, and its switch.
    private var table: some View {
        Table(rows, selection: $selection, sortOrder: $order) {
            TableColumn("Model", value: \.name) { row in
                HStack(spacing: 6) {
                    Text(row.name).foregroundStyle(row.available ? .primary : .secondary).lineLimit(1)
                        .truncationMode(.middle).help(row.name)
                    if row.name == panel.settings.defaultModel {
                        Text("Default").font(.caption2.weight(.medium)).padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.tint.opacity(0.15), in: Capsule()).foregroundStyle(.tint).fixedSize()
                    }
                }
            }
            .width(min: 200, ideal: 280)
            TableColumn("Runtime", value: \.runtime).width(min: 70, ideal: 90)
            TableColumn("Size", value: \.bytes) { row in Text(row.size).monospacedDigit() }
                .width(min: 60, ideal: 72)
            TableColumn("Status") { row in
                if row.usable {
                    Text("Ready").foregroundStyle(.secondary)
                } else {
                    Label(row.available ? "Not usable" : "Not available", systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor).foregroundStyle(.secondary)
                }
            }
            .width(min: 100, ideal: 120)
            TableColumn("On") { row in
                Toggle("Enabled", isOn: Binding(get: { row.enabled }, set: { _ in Task { await panel.toggle(row) } }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                    .accessibilityLabel("\(row.name) enabled").disabled(panel.busy != nil)
            }
            .width(44)
        }
        .contextMenu(forSelectionType: AppPanel.ModelRow.ID.self) { ids in
            if let id = ids.first, let row = panel.models.first(where: { $0.id == id }) { actions(row) }
        }
    }

    /// Beneath the table: the selected model's detail or reason, and its actions; or the runtimes that did not answer.
    private var actionBar: some View {
        HStack(alignment: .center, spacing: 10) {
            if let row = selected {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.detail.isEmpty ? row.name : row.detail).font(.callout)
                    if let problem = row.problem {
                        Text(row.available ? problem : "Not available: \(problem)").font(.caption)
                            .foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                    }
                }
                Spacer()
                if row.usable && row.enabled && row.name != panel.settings.defaultModel {
                    Button("Use as Default") { Task { await panel.makeDefault(row) } }
                }
                Menu("More") { actions(row) }.fixedSize()
            } else if !panel.unreachable.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(panel.unreachable, id: \.self) { note in
                        Label(note, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            .help(note)
                    }
                }
                Spacer()
            } else {
                Text("Select a model to see what it can do.").font(.callout).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .disabled(panel.busy != nil)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .frame(minHeight: 52)
    }

    /// A model's actions, for its context menu and the More menu.
    ///
    /// - Parameter row: The model.
    /// - Returns: The menu's items.
    @ViewBuilder private func actions(_ row: AppPanel.ModelRow) -> some View {
        if row.available {
            Button("Use as Default") { Task { await panel.makeDefault(row) } }
                .disabled(!row.usable || !row.enabled || row.name == panel.settings.defaultModel)
            Button(row.enabled ? "Turn Off" : "Turn On") { Task { await panel.toggle(row) } }
            Button("Check Capabilities") { Task { await panel.check(row) } }
            if row.removable {
                Divider()
                Button("Uninstall…", role: .destructive) { Task { await panel.uninstall(row) } }
            }
        } else {
            Button("Forget…") { Task { await panel.forget(row) } }
        }
    }

    /// Wisp's own llama.cpp server: whether it is on, the `llama-server` it runs, its Login Item, and Turn On or Off
    /// (ADR 0093, decision 4).
    private var server: some View {
        Section {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Wisp’s llama.cpp Server")
                    if panel.server.isOn {
                        StatusLabel(
                            text: panel.server.agent.isEmpty ? "On" : "On · \(panel.server.agent)", good: true)
                    } else {
                        Text(
                            panel.server.mode == LlamaCppServer.llamaApp.rawValue
                                ? "Off · wisp uses Llama.app’s server" : "Off"
                        )
                        .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if panel.server.isOn {
                    Button("Turn Off…") { Task { await panel.turnOffServer() } }
                } else {
                    Button("Turn On…") { Task { await panel.turnOnServer() } }
                }
            }
            .disabled(panel.busy != nil)
            if let binary = panel.server.binary {
                LabeledContent("llama-server", value: binary).font(.callout).textSelection(.enabled)
            }
        } header: {
            Text("llama.cpp Server")
        } footer: {
            Text(
                "Wisp runs llama-server, which you install with Homebrew, as a router over the GGUF models you add; a "
                    + "Login Item keeps it running."
            )
            .font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// The GGUF models already on this Mac, in the Hugging Face cache, LM Studio's, and Ollama's, not yet added
    /// (ADR 0093, decisions 1 and 3).
    private var found: some View {
        Section {
            ForEach(panel.found) { model in
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.name)
                        Text("\(model.source.rawValue) · \(model.size)").font(.caption).foregroundStyle(.secondary)
                        if let note = model.note {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                        if case .nameTaken = model.state {
                            Text("The name is taken; add it in a terminal with another --name.").font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Add") { Task { await panel.add(model) } }
                        .disabled(panel.busy != nil || model.state != .new)
                }
                .help(model.path.path)
            }
        } header: {
            Text("Found on This Mac")
        } footer: {
            Text("Adding links the file for wisp’s llama.cpp server; it is never copied or moved.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// Pull from Hugging Face, or add a GGUF file, with a pull's progress.
    private var addModel: some View {
        Section {
            HStack {
                TextField("Hugging Face", text: $repository, prompt: Text("mlx-community/Qwen3-4B-4bit"))
                    .onSubmit { pull() }
                Button("Pull…") { pull() }
                    .disabled(panel.busy != nil || repository.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            LabeledContent("GGUF File") {
                Button("Choose…") { Task { await panel.add() } }.disabled(panel.busy != nil)
            }
            if let progress = panel.progress {
                HStack {
                    ProgressView(value: Double(progress.fetched), total: Double(max(progress.total, 1))) {
                        Text("Downloading \(progress.file)").font(.callout)
                    } currentValueLabel: {
                        Text("File \(progress.index) of \(progress.files)").font(.caption)
                    }
                    if panel.canStop { Button("Stop") { panel.stopPull() } }
                }
            } else if let busy = panel.busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(busy).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Add a Model")
        } footer: {
            Text(
                "Pull downloads an MLX model after asking about its publisher and its size. A GGUF file stays where "
                    + "it is; wisp links it for its llama.cpp server."
            )
            .font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// Starts a pull of the typed repository.
    private func pull() {
        guard panel.busy == nil else { return }
        let text = repository
        Task { await panel.pull(text) }
    }

    /// What the model actions said, latest last.
    private var activity: some View {
        Section {
            DisclosureGroup("Activity") {
                ScrollView {
                    Text(panel.log.suffix(80).joined(separator: "\n")).font(.caption.monospaced())
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
            }
        }
    }
}
