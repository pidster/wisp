import Foundation
import MCP
import Synchronization
import WispCore

/// What the connected client advertised at initialize, shared between the server and its approver.
final class ClientCapabilityFlags: Sendable {
    /// Whether the client supports form elicitation.
    let elicitation = Mutex(false)
    /// The client's name, from its `clientInfo`.
    let name = Mutex<String?>(nil)
}

/// The JSON-RPC ids of the approval dialogs in flight, so one can be withdrawn with `notifications/cancelled`
/// when the person answers another way first, or its wait lapses (ADR 0046). The SDK does not return a
/// request's id, so each dialog carries a key in its `_meta` (`wisp/approval`) and `CompatibilityTransport`
/// records the id of the outgoing `elicitation/create` that carries it. A dialog withdrawn before it was sent
/// is remembered, and the transport cancels it as soon as it goes out. A key is forgotten when its dialog's
/// wait ends, so the tracker holds only the dialogs in flight.
final class ElicitationTracker: Sendable {
    /// The `_meta` field that carries the key.
    static let metaKey = "wisp/approval"
    /// How many dialogs withdrawn before they were sent are remembered.
    static let cancelledLimit = 64

    /// What the tracker holds.
    private struct State {
        /// Keys of the dialogs whose wait has begun and not ended.
        var live: Set<String> = []
        /// Request ids by key, once sent and until withdrawn.
        var ids: [String: ID] = [:]
        /// Keys whose dialog was sent, withdrawn or not.
        var sent: Set<String> = []
        /// Keys withdrawn before their dialog was sent, oldest first.
        var cancelled: [String] = []
    }

    /// The state.
    private let state = Mutex(State())

    /// Creates an empty tracker.
    init() {}

    /// The keys tracked now, for tests: live dialogs, sent ones, and ones withdrawn before they were sent.
    var counts: (live: Int, ids: Int, cancelled: Int) {
        state.withLock { ($0.live.count, $0.ids.count, $0.cancelled.count) }
    }

    /// Notes that the dialog tagged `key` is about to be asked.
    func begin(_ key: String) {
        _ = state.withLock { $0.live.insert(key) }
    }

    /// Forgets the dialog tagged `key`: its wait ended, answered, failed, or lapsed.
    func end(_ key: String) {
        state.withLock { state in
            state.live.remove(key)
            state.ids[key] = nil
            state.sent.remove(key)
        }
    }

    /// Records the id of an outgoing message if it is an `elicitation/create` carrying a key.
    ///
    /// - Parameter data: One outgoing JSON-RPC message.
    /// - Returns: The id to cancel straight after sending, when the dialog was withdrawn before it went out.
    func observe(_ data: Data) -> ID? {
        guard data.count < 65_536, let text = String(data: data, encoding: .utf8), text.contains("elicitation/create"),
            let message = try? JSONDecoder().decode(Outgoing.self, from: data), message.method == "elicitation/create",
            let key = message.params?.meta?[Self.metaKey]
        else { return nil }
        return state.withLock { state in
            if let index = state.cancelled.firstIndex(of: key) {
                state.cancelled.remove(at: index)
                return message.id
            }
            guard state.live.contains(key) else { return nil }  // its wait already ended; nothing to withdraw
            state.ids[key] = message.id
            state.sent.insert(key)
            return nil
        }
    }

    /// The id of the dialog tagged `key`, to cancel it, forgetting it; nil when it has not been sent yet, in
    /// which case it is cancelled as it goes out (`observe`), or when its wait already ended.
    func cancel(_ key: String) -> ID? {
        state.withLock { state in
            if let id = state.ids.removeValue(forKey: key) { return id }
            guard state.live.contains(key), !state.sent.contains(key), !state.cancelled.contains(key) else {
                return nil
            }
            state.cancelled.append(key)
            if state.cancelled.count > Self.cancelledLimit {
                state.cancelled.removeFirst(state.cancelled.count - Self.cancelledLimit)
            }
            return nil
        }
    }

    /// A `notifications/cancelled` message for `id`, as the transport sends it for a dialog withdrawn early.
    static func cancellation(_ id: ID, reason: String) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try? encoder.encode(CancelledNotification.message(.init(requestId: id, reason: reason)))
    }

    /// The parts of an outgoing request the tracker reads.
    private struct Outgoing: Decodable {
        /// The request's `params`, as far as `_meta` goes.
        struct Params: Decodable {
            /// String fields of `_meta`.
            var meta: [String: String]?

            /// The JSON key.
            enum CodingKeys: String, CodingKey { case meta = "_meta" }

            /// Decodes `_meta`'s string fields, ignoring any other kind of value.
            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                let raw = try container.decodeIfPresent([String: Value].self, forKey: .meta)
                meta = raw?.compactMapValues(\.stringValue)
            }
        }

        /// The method.
        var method: String?
        /// The id.
        var id: ID
        /// The params.
        var params: Params?
    }
}

/// Asks the MCP client's user through elicitation.
///
/// When the client did not advertise elicitation support, denies with a
/// message that tells the calling harness how to proceed, so an unattended
/// caller never runs a risky command by accident.
struct ElicitationApprover: Approver {
    /// The running server, which owns the connection to the client.
    let server: Server
    /// What the client advertised during initialize.
    let client: ClientCapabilityFlags
    /// How long to wait for an answer before treating silence as a denial; nil waits forever.
    let timeout: Duration?
    /// The dialogs in flight, for withdrawing one.
    let tracker: ElicitationTracker

    /// Creates an approver over `server`; support is learned from the initialize hook.
    init(server: Server, client: ClientCapabilityFlags, timeout: Duration?, tracker: ElicitationTracker = .init()) {
        self.server = server
        self.client = client
        self.timeout = timeout
        self.tracker = tracker
    }

    /// The dialog as one way of asking among others (ADR 0046), or nil when the client has none. A dialog that
    /// cannot be sent, or that the client cancels, is a failure, not a refusal, so another way can still answer;
    /// cancelling the task that awaits it withdraws the dialog with `notifications/cancelled`.
    var ask: OutOfBandApprover.Ask? {
        guard client.elicitation.withLock({ $0 }) else { return nil }
        let approver = self
        return { request in await approver.leg(request) }
    }

    /// Sends the dialog and maps the answer to a leg of the race.
    func leg(_ request: ApprovalRequest) async -> OutOfBandApprover.Leg {
        let key = UUID().uuidString
        let server = server
        let tracker = tracker
        return await withTaskCancellationHandler {
            switch await elicit(request, key: key) {
            case .success(let decision): .answered(decision)
            case .failure(let failure): .failed(failure.description)
            }
        } onCancel: {
            guard let id = tracker.cancel(key) else { return }
            Task { try? await server.cancelRequest(id, reason: "answered another way") }
        }
    }

    /// Why a dialog brought no answer.
    struct Failure: Error, CustomStringConvertible, Equatable {
        /// What went wrong.
        let description: String

        /// The client cancelled the dialog: dismissed, or never shown, as when Claude Code runs over Remote Control
        /// and cancels it at once. Nobody chose, so it is not the person's no.
        static let cancelled = Failure(description: "the client's dialog was cancelled without an answer")
    }

    /// Sends an elicitation with the command and reasons. Accept runs it with the chosen scope
    /// (once by default); Decline, Cancel, or silence refuses, since here nothing else asks.
    func decide(_ request: ApprovalRequest) async -> ApprovalDecision {
        guard client.elicitation.withLock({ $0 }) else {
            if request.outsideSandbox {
                return .denied(
                    "running outside the sandbox is asked of the person every time, and this client does not support "
                        + "elicitation; run it without outsideSandbox, or run it from the calling harness")
            }
            return .denied(
                "approval required (\(request.assessment.level.rawValue): "
                    + "\(request.assessment.reasons.joined(separator: "; "))) and this client does not support "
                    + "elicitation; run the command from the calling harness, or start wisp mcp with --yes to "
                    + "auto-approve, or lower approval.threshold in config.json")
        }
        switch await elicit(request, key: UUID().uuidString) {
        case .success(let decision): return decision
        case .failure(.cancelled): return .denied(Failure.cancelled.description)
        case .failure(let failure): return .denied("approval request failed: \(failure)")
        }
    }

    /// Sends the dialog, tagged with `key` so it can be withdrawn, and waits for the answer within `timeout`.
    /// A request to run outside the sandbox (ADR 0064) says so in the title and first line and offers no scope to
    /// remember, since it is approved for that one run alone.
    private func elicit(_ request: ApprovalRequest, key: String) async -> Result<ApprovalDecision, Failure> {
        // Clients render different parts of an elicitation, so the command appears in the title, the
        // message, and the description, and the scope picker's labels say exactly what each choice keeps.
        let level = request.assessment.level.rawValue
        // The model chose the command: control characters are shown escaped, so it cannot redraw the dialog.
        let shown = ApprovalRequest.visible
        let reasons = request.assessment.reasons.map { "- \(shown($0))" }.joined(separator: "\n")
        let context = request.line == request.command ? "" : "\nPart of: \(shown(request.line))"
        let outside = request.outsideSandbox
        let heading = outside ? "Command to run OUTSIDE the sandbox, this once:" : "Command:"
        let remembered =
            outside
            ? "Never remembered: this run only."
            : "Remembered as: \(shown(request.pattern)), in this project, \(shown(request.project))"
        let text = """
            \(heading)
            \(shown(request.command))\(context)

            Directory: \(shown(request.workingDirectory))
            Risk: \(level)
            \(reasons)
            \(remembered)

            Accept runs it. Decline refuses.\(timeout.map { " No answer within \($0) counts as Decline." } ?? "")
            """
        let scopes = ApprovalScope.allCases
        let schema = Elicitation.RequestSchema(
            title: outside
                ? "wisp: run OUTSIDE the sandbox? (\(level) risk)" : "wisp: approve command? (\(level) risk)",
            description: text,
            properties: outside
                ? [:]
                : [
                    "scope": .object([
                        "type": .string("string"),
                        "title": .string("Remember this approval for"),
                        "description": .string(
                            "How long to keep approving \(shown(request.pattern)) in \(shown(request.project))"),
                        "enum": .array(scopes.map { .string($0.rawValue) }),
                        "enumNames": .array(scopes.map { .string($0.label(days: request.days)) }),
                        "default": .string("once"),
                    ])
                ],
            required: []
        )
        let server = server
        let meta = Metadata(additionalFields: [ElicitationTracker.metaKey: .string(key)])
        tracker.begin(key)
        defer { tracker.end(key) }
        do {
            let result = try await Timeout.run(timeout) {
                try await server.requestElicitation(message: text, requestedSchema: schema, _meta: meta)
            }
            switch result.action {
            case .accept: return .success(.approved(Self.scope(from: result.content?["scope"])))
            case .decline: return .success(.denied("declined by the user"))
            case .cancel: return .failure(.cancelled)
            }
        } catch Timeout.Failure.elapsed(let waited) {
            Diagnostics.mcp.info("approval unanswered: \(waited)")
            // The client's dialog would otherwise stay up, taking an answer nobody reads.
            if let id = tracker.cancel(key) { try? await server.cancelRequest(id, reason: "no answer in time") }
            return .success(.unanswered(waited))
        } catch {
            Diagnostics.mcp.error("elicitation failed: \(error)")
            return .failure(Failure(description: "\(error)"))
        }
    }

    /// Reads the optional `scope` field leniently: raw values, labels (`ApprovalScope.label(days:)`, and the
    /// ones before ADR 0085), or nothing, which means once.
    ///
    /// - Parameter value: The field.
    /// - Returns: The scope.
    static func scope(from value: Value?) -> ApprovalScope {
        guard let text = value?.stringValue?.lowercased() else { return .once }
        if let scope = ApprovalScope(rawValue: text) { return scope }
        if text.hasPrefix("this session") { return .session }
        if text.hasPrefix("this project") || text.hasSuffix(" days") || text.hasSuffix(" day") { return .project }
        if text.hasPrefix("always") { return .always }
        return .once
    }
}
