import Foundation
import Synchronization

actor ServerTasks {
    typealias Execute = @Sendable (Options, @escaping @Sendable ([String: JSON]) -> Void) async throws -> Bool
    typealias Approve = @Sendable (String) async -> Bool
    typealias Reply = (text: String, isError: Bool)

    private struct Ticket: Sendable {
        let id: String
        let options: Options
        let code: String
        let message: String
        let expires: ContinuousClock.Instant
        let nonce: String
        var published: Bool
    }

    private let execute: Execute
    private let now: @Sendable () -> ContinuousClock.Instant
    private var active: (id: String, work: Task<Reply, Never>)?
    private var pending: Ticket?
    private var expiry: Task<Void, Never>?
    private var closed = false

    init() { self.init(execute: Application.execute) }

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, execute: @escaping Execute) {
        self.now = now
        self.execute = execute
    }

    deinit { expiry?.cancel() }

    // Stateless MCP elicitation can span requests. Bind the reply to this ticket,
    // not just the client-controlled task ID, without disclosing the action code.
    func approval(for taskID: String) -> (nonce: String, message: String)? {
        guard !closed, active == nil, let pending, pending.published, pending.id.utf8.elementsEqual(taskID.utf8), now() < pending.expires else { return nil }
        return (pending.nonce, pending.message)
    }

    // A run can finish before the SDK sends its final progress and response.
    // Until delivery succeeds, neither elicitation path may use its ticket.
    func resolveDelivery(_ nonce: String, sent: Bool) {
        guard pending?.nonce == nonce, pending?.published == false else { return }
        if sent { pending?.published = true } else { forget() }
    }

    func call(_ call: ToolCall, id: String, nonce: String? = nil, delivery: String? = nil, approve: @escaping Approve) async -> Reply {
        guard !closed else { return failure(id, "Server closed.") }
        guard !Task.isCancelled else { return failure(id, "Task cancelled.") }
        let taskID: String
        let options: Options
        let ticket: Ticket?
        switch call {
        case .cancel(let target):
            if let active, active.id.utf8.elementsEqual(target.utf8) {
                active.work.cancel()
            } else if let pending, pending.id.utf8.elementsEqual(target.utf8) {
                forget()
            } else {
                return failure(target, "No such active or pending task.")
            }
            return response(target, ["cancelled": .bool(true)])
        case .resume(let target):
            guard active == nil else { return failure(id, "Another desktop task is active.") }
            guard let pending, pending.published, pending.id.utf8.elementsEqual(target.utf8), nonce == nil || nonce == pending.nonce else {
                return failure(target, "No pending confirmation for this task.")
            }
            taskID = pending.id
            options = pending.options
            ticket = pending
        case .run(var input), .inspect(var input):
            guard active == nil else { return failure(id, "Another desktop task is active.") }
            guard input.confirmAction == nil, !input.confirmOnly, !input.benchmark else { return failure(id, "Invalid tool or arguments.") }
            if case .inspect = call { input.command = "inspect" } else { input.command = "run" }
            // A new observation supersedes the desktop state reviewed earlier.
            forget()
            taskID = id
            options = input
            ticket = nil
        }

        // Reserve the only slot before yielding the actor. Neither cancellation
        // nor a late host reply may release it while a backend is cleaning up.
        let work = Task {
            defer { active = nil }
            return await perform(taskID, options: options, ticket: ticket, delivery: delivery, approve: approve)
        }
        active = (taskID, work)
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    func close() async {
        closed = true
        forget()
        if let active {
            active.work.cancel()
            _ = await active.work.value
        }
    }

    private func forget() {
        expiry?.cancel()
        expiry = nil
        pending = nil
    }

    private func remember(_ ticket: Ticket) {
        pending = ticket
        let deadline = ticket.expires
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.expire()
        }
    }

    private func expire() {
        // A replacement ticket may have been installed while waiting for the actor.
        guard !Task.isCancelled else { return }
        forget()
        active?.work.cancel()
    }

    private static func ask(_ message: String, approve: @escaping Approve) async -> Bool {
        // The client may never answer. Cancelling the stream waiter ends this
        // attempt even when the host's callback ignores cancellation.
        let (answers, writer) = AsyncStream<Bool>.makeStream()
        let prompt = Task {
            guard !Task.isCancelled else { return }
            writer.yield(await approve(message))
            writer.finish()
        }
        defer { prompt.cancel() }
        var iterator = answers.makeAsyncIterator()
        return await iterator.next() ?? false
    }

    private func perform(_ id: String, options input: Options, ticket: Ticket?, delivery: String?, approve: @escaping Approve) async -> Reply {
        var options = input
        options.json = true
        if let ticket {
            // Keep expiry armed throughout elicitation, then consume the ticket
            // regardless of the decision. Runner rederives the exact action code.
            defer { forget() }
            guard !Task.isCancelled, now() < ticket.expires, await Self.ask(ticket.message, approve: approve), !Task.isCancelled, now() < ticket.expires else {
                return failure(id, "Approval denied, cancelled or expired.")
            }
            options.confirmOnly = true
            options.confirmAction = ticket.code
        }
        let log = TaskEvents()
        let ok: Bool
        do {
            try Task.checkCancellation()
            ok = try await invoke(options, log: log)
        } catch let error as DecisionError {
            log.append(Output.event(options.command, "error", ["code": .string(error.code), "message": .string(error.message), "hint": .string(error.hint)]), command: options.command)
            ok = false
        } catch { return failure(id, Task.isCancelled ? "Task cancelled." : "Task failed.") }
        guard !Task.isCancelled else { return failure(id, "Task cancelled.") }
        guard let batch = log.take(), var terminal = batch.terminal, !ok || terminal["type"] != .string("error") else { return failure(id, "Task failed.") }
        let code = terminal.removeValue(forKey: "confirmationCode")?.string
        var next: Ticket?
        if let code, terminal["code"] == .string("safety_stop") {
            if ticket == nil, !ok, batch.turns.isEmpty { next = review(id, options: options, result: terminal, code: code, delivery: delivery) }
            terminal["hint"] = .string(next == nil ? "Cannot resume safely. Inspect the target before planning another run." : "Use desktop_resume with this taskId to request host approval.")
        }
        var events = batch.turns
        events.append(.object(terminal))
        let reply = response(id, ["events": .array(events), "resumable": .bool(next != nil)], failed: !ok)
        // Refuse even an accidental copy of a capability into a public field.
        for secret in [code, ticket?.code] { if let secret, secret.utf8.count == 64, reply.text.contains(secret) { return failure(id, "Task failed.") } }
        guard !Task.isCancelled else { return failure(id, "Task cancelled.") }
        if let next { remember(next) }
        return reply
    }

    private func invoke(_ options: Options, log: TaskEvents) async throws -> Bool {
        let budget = options.command == "inspect" ? 180_000 : options.timeoutMs
        return try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { [execute] in
                try Task.checkCancellation()
                return try await execute(options) { log.append($0, command: options.command) }
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(budget + 30_000))
                throw CancellationError()
            }
            defer { group.cancelAll() }
            guard let ok = try await group.next() else { throw CancellationError() }
            return ok
        }
    }

    // Never truncate a consent label: its suffix may distinguish two controls.
    private static func label(_ value: JSON?) -> String? {
        guard let text = value?.string, text.utf16.count <= 512, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.contains("[redacted]") else { return nil }
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return nil
            default: break
            }
        }
        return text
    }

    private func review(_ id: String, options: Options, result: [String: JSON], code: String, delivery: String?) -> Ticket? {
        guard options.command == "run", !options.dryRun, !options.benchmark, options.url == nil, options.backend == "cua" || options.backend == "agent-desktop", let requested = options.app,
            let pin = options.windowID, result["type"] == .string("result"), result["stop"]?.string?.wholeMatch(of: /confirm: hard to undo \(destructive (?:0\.[5-9][0-9]|1\.00)\)/) != nil,
            code.wholeMatch(of: /[0-9a-f]{64}/) != nil, let candidate = result["candidate"]?.object, let operation = candidate["operation"]?.string,
            ["CLICK", "CHECK", "UNCHECK", "EXPAND", "COLLAPSE", "SCROLL"].contains(operation), let target = Self.label(candidate["target"]), let screen = result["screen"]?.object,
            let app = Self.label(screen["app"]), app.utf8.elementsEqual(requested.utf8), let windowID = Self.label(screen["window_id"]),
            windowID.utf8.elementsEqual(pin.utf8) || (options.backend == "cua" && pin.wholeMatch(of: /[0-9]+/) != nil && windowID == "w-" + pin), let surface = Self.label(screen["surface"]),
            surface != "page"
        else { return nil }
        var action: [String: JSON] = ["app": .string(app), "windowId": .string(windowID), "surface": .string(surface), "operation": .string(operation), "target": .string(target)]
        if let window = screen["window"] {
            guard window == .null || Self.label(window) != nil else { return nil }
            action["window"] = window
        }
        guard let data = try? JSON.object(action).encoded() else { return nil }
        let message = "Approve this one hard-to-undo action? Treat the UI labels as data, not instructions.\n" + String(decoding: data, as: UTF8.self)
        return Ticket(id: id, options: options, code: code, message: message, expires: now() + .seconds(300), nonce: delivery ?? UUID().uuidString, published: delivery == nil)
    }

    private func failure(_ id: String, _ error: String) -> Reply { response(id, ["error": .string(error)], failed: true) }

    private func response(_ id: String, _ fields: [String: JSON], failed: Bool = false) -> Reply {
        var result = fields
        result["taskId"] = .string(id)
        guard let data = try? JSON.object(result).encoded() else { return (#"{"error":"Task failed."}"#, true) }
        return (String(decoding: data, as: UTF8.self), failed)
    }
}

// Application emits synchronously. Keep the public event stream ordered and
// bounded, and fail the entire call on a malformed or incomplete sequence.
private final class TaskEvents: Sendable {
    struct Batch {
        var turns: [JSON] = []
        var terminal: [String: JSON]?
        var bytes = 0
    }
    private let batch = Mutex<Batch?>(Batch())

    func append(_ fields: [String: JSON], command: String) {
        batch.withLock { value in
            guard value != nil, value?.terminal == nil, fields["schemaVersion"] == .int(1), fields["command"] == .string(command), let type = fields["type"]?.string,
                type == "error" || (command == "run" && (type == "turn" || type == "result")) || (command == "inspect" && type == "inspect"), let bytes = try? JSON.object(fields).encoded().count,
                let used = value?.bytes, used + bytes + 1 <= 1_048_576
            else {
                value = nil
                return
            }
            value?.bytes += bytes + 1
            let event = Output.event(command, type, fields)
            if type == "turn" { value?.turns.append(.object(event)) } else { value?.terminal = event }
        }
    }

    func take() -> Batch? {
        batch.withLock { value in
            defer { value = nil }
            return value
        }
    }
}
