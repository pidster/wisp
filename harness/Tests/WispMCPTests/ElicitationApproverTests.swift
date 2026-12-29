import Foundation
import MCP
import Synchronization
import Testing
import WispCore

@testable import WispMCP

/// Drives `ElicitationApprover` through a real in-process MCP client and server.
@Suite struct ElicitationApproverTests {
    private let request = ApprovalRequest(
        command: "touch x", pattern: "touch *", workingDirectory: "/tmp",
        assessment: RiskAssessment(level: .moderate, reasons: ["modifies files"], sources: ["rules"]))

    /// A connected client whose elicitation handler answers with `answer`, and the server it talks to.
    private func connectedPair(
        tracker: ElicitationTracker? = nil, cancelled: CancelledIDs = .init(),
        answering answer: @escaping @Sendable () async throws -> CreateElicitation.Result
    )
        async throws -> (client: Client, server: Server, flags: ClientCapabilityFlags)
    {
        let transports = await InMemoryTransport.createConnectedPair()
        let server = Server(name: "t", version: "0", capabilities: .init(tools: .init(listChanged: false)))
        let flags = ClientCapabilityFlags()
        // With a tracker, the server's side goes through the transport that learns the dialogs' ids, as in wisp mcp.
        let transport: any Transport =
            tracker.map { CompatibilityTransport(transports.server, tracker: $0) } ?? transports.server
        try await server.start(transport: transport) { _, capabilities in
            flags.elicitation.withLock { $0 = capabilities.elicitation != nil }
        }
        let client = Client(
            name: "test-client", version: "0", capabilities: .init(elicitation: .init(form: .init())))
        _ = await client.withElicitationHandler { _ in try await answer() }
        await client.onNotification(CancelledNotification.self) { message in
            if let id = message.params.requestId { cancelled.ids.withLock { $0.append(id) } }
        }
        _ = try await client.connect(transport: transports.client)
        return (client, server, flags)
    }

    @Test func clientWithoutElicitationIsDeniedWithGuidance() async {
        let server = Server(name: "t", version: "0")
        let approver = ElicitationApprover(server: server, client: ClientCapabilityFlags(), timeout: .seconds(1))
        let decision = await approver.decide(request)
        guard case .denied(let reason) = decision else { Issue.record("expected denial, got \(decision)"); return }
        #expect(reason.contains("does not support elicitation"))
        #expect(reason.contains("touch x") == false)
        #expect(reason.contains("modifies files"))
    }

    @Test(arguments: [
        (CreateElicitation.Result.Action.accept, ApprovalDecision.approved(.once)),
        (CreateElicitation.Result.Action.decline, ApprovalDecision.denied("declined by the user")),
        (
            CreateElicitation.Result.Action.cancel,
            ApprovalDecision.denied("the client's dialog was cancelled without an answer")
        ),
    ])
    func mapsTheClientsAnswer(action: CreateElicitation.Result.Action, expected: ApprovalDecision) async throws {
        let pair = try await connectedPair { CreateElicitation.Result(action: action, content: nil) }
        #expect(pair.flags.elicitation.withLock { $0 })
        let approver = ElicitationApprover(server: pair.server, client: pair.flags, timeout: .seconds(5))
        #expect(await approver.decide(request) == expected)
        await pair.client.disconnect()
        await pair.server.stop()
    }

    /// Decline is the person's no; Cancel is nobody's, so beside another way of asking it is a way that failed.
    @Test(arguments: [
        (CreateElicitation.Result.Action.decline, OutOfBandApprover.Leg.answered(.denied("declined by the user"))),
        (.cancel, .failed("the client's dialog was cancelled without an answer")),
    ])
    func aCancelledDialogIsAFailedWayNotAnAnswer(
        action: CreateElicitation.Result.Action, expected: OutOfBandApprover.Leg
    ) async throws {
        let pair = try await connectedPair { CreateElicitation.Result(action: action, content: nil) }
        let approver = ElicitationApprover(server: pair.server, client: pair.flags, timeout: .seconds(5))
        let ask = try #require(approver.ask)
        #expect(await ask(request) == expected)
        await pair.client.disconnect()
        await pair.server.stop()
    }

    @Test func silenceIsUnanswered() async throws {
        let pair = try await connectedPair {
            try await Task.sleep(for: .seconds(2))
            return CreateElicitation.Result(action: .accept, content: nil)
        }
        let approver = ElicitationApprover(server: pair.server, client: pair.flags, timeout: .milliseconds(300))
        #expect(await approver.decide(request) == .unanswered(.milliseconds(300)))
        await pair.client.disconnect()
        await pair.server.stop()
    }

    @Test func aDialogWhoseWaitLapsesIsWithdrawnFromTheClient() async throws {
        let tracker = ElicitationTracker()
        let cancelled = CancelledIDs()
        let pair = try await connectedPair(tracker: tracker, cancelled: cancelled) {
            try await Task.sleep(for: .seconds(2))
            return CreateElicitation.Result(action: .accept, content: nil)
        }
        let approver = ElicitationApprover(
            server: pair.server, client: pair.flags, timeout: .milliseconds(300), tracker: tracker)
        #expect(await approver.decide(request) == .unanswered(.milliseconds(300)))
        for _ in 0..<200 where cancelled.ids.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(cancelled.ids.withLock { $0.count } == 1)
        #expect(tracker.counts == (0, 0, 0))
        await pair.client.disconnect()
        await pair.server.stop()
    }

    @Test func anAnsweredDialogLeavesNothingTracked() async throws {
        let tracker = ElicitationTracker()
        let pair = try await connectedPair(tracker: tracker) {
            CreateElicitation.Result(action: .decline, content: nil)
        }
        let approver = ElicitationApprover(
            server: pair.server, client: pair.flags, timeout: .seconds(5), tracker: tracker)
        #expect(await approver.decide(request) == .denied("declined by the user"))
        #expect(tracker.counts == (0, 0, 0))
        await pair.client.disconnect()
        await pair.server.stop()
    }

    @Test func aDialogWithdrawnBeforeItIsSentIsCancelledAsItGoesOut() throws {
        let tracker = ElicitationTracker()
        let outgoing = Data(
            #"{"jsonrpc":"2.0","id":7,"method":"elicitation/create","params":{"_meta":{"wisp/approval":"k"}}}"#.utf8)
        tracker.begin("k")
        #expect(tracker.cancel("k") == nil)  // not sent yet: remembered
        #expect(tracker.observe(outgoing) == .number(7))  // so the transport cancels it straight after sending
        #expect(tracker.counts.cancelled == 0 && tracker.counts.ids == 0)
        tracker.end("k")
        #expect(tracker.counts == (0, 0, 0))
        // Sent first, then withdrawn: the id is handed back once.
        tracker.begin("m")
        let sent = Data(
            #"{"jsonrpc":"2.0","id":8,"method":"elicitation/create","params":{"_meta":{"wisp/approval":"m"}}}"#.utf8)
        #expect(tracker.observe(sent) == nil)
        #expect(tracker.cancel("m") == .number(8))
        #expect(tracker.cancel("m") == nil)
        tracker.end("m")
        // A dialog whose wait has ended is not tracked when its request goes out late.
        #expect(tracker.observe(sent) == nil && tracker.counts == (0, 0, 0))
        let notice = try #require(ElicitationTracker.cancellation(.number(8), reason: "r"))
        #expect(String(decoding: notice, as: UTF8.self).contains("notifications/cancelled"))
    }

    /// The model chooses the command, so control characters in it are shown escaped in the client's dialog, as in the
    /// terminal's: an escape sequence cannot redraw the dialog to hide what runs (the 2026-10-09 review).
    @Test func theDialogShowsControlCharactersEscaped() async throws {
        let transports = await InMemoryTransport.createConnectedPair()
        let server = Server(name: "t", version: "0", capabilities: .init(tools: .init(listChanged: false)))
        let flags = ClientCapabilityFlags()
        try await server.start(transport: transports.server) { _, capabilities in
            flags.elicitation.withLock { $0 = capabilities.elicitation != nil }
        }
        let seen = SeenMessages()
        let client = Client(
            name: "test-client", version: "0", capabilities: .init(elicitation: .init(form: .init())))
        _ = await client.withElicitationHandler { parameters in
            if case .form(let form) = parameters { seen.messages.withLock { $0.append(form.message) } }
            return CreateElicitation.Result(action: .decline, content: nil)
        }
        _ = try await client.connect(transport: transports.client)
        let hidden = ApprovalRequest(
            command: "rm -rf ~/x\u{1B}[2K\rls", pattern: "rm -rf ~/x\u{1B}[2K\rls", workingDirectory: "/tmp",
            assessment: RiskAssessment(level: .dangerous, reasons: ["deletes"], sources: ["rules"]))
        let approver = ElicitationApprover(server: server, client: flags, timeout: .seconds(5))
        _ = await approver.decide(hidden)
        let message = try #require(seen.messages.withLock { $0.first })
        #expect(message.contains("\u{1B}") == false)
        #expect(message.contains("\r") == false)
        #expect(message.contains(ApprovalRequest.visible(hidden.command)))
        await client.disconnect()
        await server.stop()
    }

    @Test func aRunOutsideTheSandboxSaysSoAndOffersNoScope() async throws {
        let transports = await InMemoryTransport.createConnectedPair()
        let server = Server(name: "t", version: "0", capabilities: .init(tools: .init(listChanged: false)))
        let flags = ClientCapabilityFlags()
        try await server.start(transport: transports.server) { _, capabilities in
            flags.elicitation.withLock { $0 = capabilities.elicitation != nil }
        }
        let seen = SeenMessages()
        let client = Client(
            name: "test-client", version: "0", capabilities: .init(elicitation: .init(form: .init())))
        _ = await client.withElicitationHandler { parameters in
            if case .form(let form) = parameters {
                seen.messages.withLock { $0.append(form.message) }
                seen.schemas.withLock { $0.append(form.requestedSchema) }
            }
            // A client that sends a scope anyway is answered once: the gate narrows it.
            return CreateElicitation.Result(action: .accept, content: ["scope": "always"])
        }
        _ = try await client.connect(transport: transports.client)
        let outside = ApprovalRequest(
            command: "brew upgrade", pattern: "brew upgrade", workingDirectory: "/tmp",
            assessment: RiskAssessment(
                level: .moderate, reasons: [ApprovalRequest.outsideSandboxReason], sources: ["outside-sandbox"]),
            kind: .outsideSandbox)
        let approver = ElicitationApprover(server: server, client: flags, timeout: .seconds(5))
        #expect(await approver.decide(outside) == .approved(.always))
        let message = try #require(seen.messages.withLock { $0.first })
        let schema = try #require(seen.schemas.withLock { $0.first })
        #expect(message.hasPrefix("Command to run OUTSIDE the sandbox, this once:\nbrew upgrade"), "\(message)")
        #expect(message.contains("Never remembered: this run only.") && !message.contains("Remembered as"))
        #expect(message.contains(ApprovalRequest.outsideSandboxReason))
        #expect(schema.title == "wisp: run OUTSIDE the sandbox? (moderate risk)")
        #expect(schema.properties.isEmpty)
        await client.disconnect()
        await server.stop()
    }

    @Test func theChoiceSaysHowLongOnlyAndTheTextNamesTheProject() async throws {
        let transports = await InMemoryTransport.createConnectedPair()
        let server = Server(name: "t", version: "0", capabilities: .init(tools: .init(listChanged: false)))
        let flags = ClientCapabilityFlags()
        try await server.start(transport: transports.server) { _, capabilities in
            flags.elicitation.withLock { $0 = capabilities.elicitation != nil }
        }
        let seen = SeenMessages()
        let client = Client(
            name: "test-client", version: "0", capabilities: .init(elicitation: .init(form: .init())))
        _ = await client.withElicitationHandler { parameters in
            if case .form(let form) = parameters {
                seen.messages.withLock { $0.append(form.message) }
                seen.schemas.withLock { $0.append(form.requestedSchema) }
            }
            return CreateElicitation.Result(action: .accept, content: ["scope": "project"])
        }
        _ = try await client.connect(transport: transports.client)
        let repo = FileManager.default.temporaryDirectory.appending(path: "wisp-dialog-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo.appending(path: ".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        let asked = ApprovalRequest(
            command: "git push origin main", pattern: "git push *", workingDirectory: repo.appending(path: "docs").path,
            assessment: RiskAssessment(level: .moderate, reasons: ["reaches the network"], sources: ["rules"]),
            days: 7)
        let approver = ElicitationApprover(server: server, client: flags, timeout: .seconds(5))
        #expect(await approver.decide(asked) == .approved(.project))
        let message = try #require(seen.messages.withLock { $0.first })
        let schema = try #require(seen.schemas.withLock { $0.first })
        #expect(message.contains("Remembered as: git push *, in this project, \(repo.path)"), "\(message)")
        guard case .object(let scope) = try #require(schema.properties["scope"]) else {
            Issue.record("no scope field")
            return
        }
        #expect(scope["title"] == .string("Remember this approval for"))
        #expect(scope["enumNames"] == .array(["This turn", "This session", "7 days", "Always"]))
        #expect(scope["enum"] == .array(["once", "session", "project", "always"]))
        await client.disconnect()
        await server.stop()
    }

    @Test func aLabelSentBackIsReadAsItsScope() {
        let read = { (text: String) in ElicitationApprover.scope(from: .string(text)) }
        #expect(read("This turn") == .once && read("This session") == .session && read("7 days") == .project)
        #expect(read("1 day") == .project && read("Always") == .always && read("project") == .project)
        // The labels before ADR 0085 still read as they did.
        #expect(read("This project (30 days, this directory)") == .project)
        #expect(read("Always (30 days, any directory)") == .always)
        #expect(ElicitationApprover.scope(from: nil) == .once)
    }

    @Test func aClientWithoutElicitationIsToldARunOutsideTheSandboxIsThePersons() async {
        let approver = ElicitationApprover(
            server: Server(name: "t", version: "0"), client: ClientCapabilityFlags(), timeout: .seconds(1))
        var outside = request
        outside.kind = .outsideSandbox
        guard case .denied(let reason) = await approver.decide(outside) else {
            Issue.record("expected a denial")
            return
        }
        #expect(reason.contains("asked of the person every time"), "\(reason)")
        #expect(!reason.contains("--yes"))
    }
}

/// The messages a test client's dialogs showed.
private final class SeenMessages: Sendable {
    /// Each dialog's message, in order.
    let messages = Mutex<[String]>([])
    /// Each dialog's schema, in order.
    let schemas = Mutex<[Elicitation.RequestSchema]>([])
}
