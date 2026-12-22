import Foundation
import Synchronization
import Testing

@testable import Decisions

private typealias Fields = [String: JSON]
private let code = String(repeating: "a", count: 64)
private let unexpected: ServerTasks.Approve = { _ in
    Issue.record("An unavailable action must not be offered to the host")
    return false
}

private func mail(window: String? = "42", dryRun: Bool = false) -> Options {
    var options = Options()
    options.app = "Mail"
    options.windowID = window
    options.goal = "Send draft"
    options.maxCalls = 4
    options.dryRun = dryRun
    return options
}

private func refusal(operation: String = "CLICK", target: String = "[1] button \"Send\"", surface: String = "window", window: String = "Draft") -> Fields {
    [
        "schemaVersion": .int(1), "command": .string("run"), "type": .string("result"), "stop": .string("confirm: hard to undo (destructive 1.00)"), "code": .string("safety_stop"),
        "confirmationCode": .string(code), "screen": .object(["app": .string("Mail"), "window": .string(window), "window_id": .string("w-42"), "surface": .string(surface)]),
        "candidate": .object(["operation": .string(operation), "target": .string(target), "confidence": .double(0.99)]),
    ]
}

private let done: Fields = ["schemaVersion": .int(1), "command": .string("run"), "type": .string("result"), "stop": .string("done"), "verified": .bool(true)]

private func payload(_ reply: ServerTasks.Reply) throws -> JSON {
    #expect(!reply.text.contains(code))
    #expect(!reply.text.contains("confirmationCode"))
    return try JSON(data: Data(reply.text.utf8))
}

private actor Calls {
    private(set) var inputs: [Options] = []
    func refuse(_ options: Options, emit: @escaping @Sendable (Fields) -> Void) async -> Bool {
        inputs.append(options)
        emit(refusal())
        return false
    }
}

// A backend may finish cleanup, or a client may answer, after cancellation.
// This barrier deliberately waits for release even if its waiter is cancelled.
private actor Barrier {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !open else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        open = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

struct ServerTasksTests {
    @Test func onlyAnApprovedOriginalActionCanRunOnce() async throws {
        let calls = Calls()
        let tasks = ServerTasks { options, emit in
            #expect(options.json)
            if !options.confirmOnly { return await calls.refuse(options, emit: emit) }
            #expect(options.confirmAction == code)
            #expect(options.app == "Mail" && options.windowID == "42")
            #expect(options.goal == "Send draft" && options.maxCalls == 4)
            emit(done)
            return true
        }
        let first = await tasks.call(.run(mail()), id: "17", approve: unexpected)
        #expect(first.isError)
        let body = try payload(first)
        #expect(body["taskId"] == .string("17"))
        #expect(body["resumable"] == .bool(true))
        let event = try #require(body["events"].array?.first)
        #expect(event["candidate"] == refusal()["candidate"])
        #expect(event["hint"].string?.contains("desktop_resume") == true)
        let wrong = await tasks.call(.resume("wrong"), id: "18", approve: unexpected)
        #expect(wrong.isError)
        let resumed = await tasks.call(.resume("17"), id: "19") { message in
            #expect(!message.contains(code))
            #expect(!message.contains("Send draft"))
            let action = message.split(separator: "\n").last.flatMap { try? JSON(data: Data($0.utf8)) }
            #expect(
                action
                    == .object([
                        "app": .string("Mail"), "window": .string("Draft"), "windowId": .string("w-42"), "surface": .string("window"), "operation": .string("CLICK"),
                        "target": .string("[1] button \"Send\""),
                    ]))
            return true
        }
        #expect(!resumed.isError)
        #expect(try payload(resumed) == .object(["taskId": .string("17"), "events": .array([.object(done)]), "resumable": .bool(false)]))
        let replay = await tasks.call(.resume("17"), id: "20", approve: unexpected)
        #expect(replay.isError)
        let original = await calls.inputs
        #expect(original.count == 1)
        #expect(original.first?.confirmAction == nil)
    }

    @Test func ambiguousOrUnpinnedActionsCannotBeApproved() async throws {
        var browser = Options()
        browser.url = "https://example.org"
        browser.backend = "agent-browser"
        var unpinned = mail(window: nil)
        unpinned.goal = "--window-id=w-42"
        var other = mail()
        other.app = "Calendar"
        var desktop = mail()
        desktop.backend = "agent-desktop"
        let turn: Fields = [
            "schemaVersion": .int(1), "command": .string("run"), "type": .string("turn"), "turn": .object(["operation": .string("CLICK"), "ok": .bool(true), "confirmationCode": .string(code)]),
        ]
        var unverified = refusal()
        unverified["stop"] = .string("risk_unverified")
        var lowRisk = refusal()
        lowRisk["stop"] = .string("confirm: hard to undo (destructive 0.49)")
        var invalid = refusal()
        invalid["confirmationCode"] = .string("invalid")
        let cases: [(Options, [Fields])] = [
            (browser, [refusal()]), (unpinned, [refusal()]), (other, [refusal()]), (desktop, [refusal()]), (mail(dryRun: true), [refusal()]), (mail(window: "43"), [refusal()]),
            (mail(), [turn, refusal()]), (mail(), [unverified]), (mail(), [lowRisk]), (mail(), [invalid]), (mail(), [refusal(surface: "page")]), (mail(), [refusal(operation: "TYPE_TEXT")]),
            (mail(), [refusal(operation: "CHOOSE")]), (mail(), [refusal(target: "A\nApprove B")]), (mail(), [refusal(target: "[redacted]")]),
            (mail(), [refusal(target: String(repeating: "x", count: 513))]), (mail(), [refusal(window: "Draft\u{202E}A")]),
        ]
        for (input, events) in cases {
            let tasks = ServerTasks { _, emit in
                for event in events { emit(event) }
                return false
            }
            let result = await tasks.call(.run(input), id: "17", approve: unexpected)
            let body = try payload(result)
            #expect(body["resumable"] == .bool(false))
            #expect(body["events"].array?.map { $0["type"] } == events.compactMap { $0["type"] })
            #expect(body["events"].array?.last?["hint"].string?.contains("Cannot resume safely") == true)
            let refused = await tasks.call(.resume("17"), id: "18", approve: unexpected)
            #expect(refused.isError)
        }
    }

    @Test(arguments: [false, true]) func denialOrRepeatedRefusalConsumesTicket(accepted: Bool) async throws {
        let calls = Calls()
        let tasks = ServerTasks(execute: calls.refuse)
        _ = await tasks.call(.run(mail()), id: "17", approve: unexpected)
        let response = await tasks.call(.resume("17"), id: "18") { _ in accepted }
        #expect(response.isError)
        let body = try payload(response)
        if accepted { #expect(body["resumable"] == .bool(false)) } else { #expect(body["error"].string?.contains("denied") == true) }
        let again = await tasks.call(.resume("17"), id: "19", approve: unexpected)
        #expect(again.isError)
        #expect(await calls.inputs.count == (accepted ? 2 : 1))
    }

    @Test func staleStatelessApprovalCannotAuthorizeReusedTaskID() async throws {
        let calls = Calls()
        let tasks = ServerTasks(execute: calls.refuse)
        let id = "Caf\u{e9}"
        _ = await tasks.call(.run(mail()), id: id, approve: unexpected)
        let old = try #require(await tasks.approval(for: id))
        #expect(!old.message.contains(code))
        #expect(old.nonce != code)
        #expect(await tasks.approval(for: "Cafe\u{301}") == nil)
        let alias = await tasks.call(.cancel("Cafe\u{301}"), id: "18", approve: unexpected)
        #expect(alias.isError)
        _ = await tasks.call(.run(mail()), id: id, approve: unexpected)
        let current = try #require(await tasks.approval(for: id))
        #expect(current.nonce != old.nonce)
        let stale = await tasks.call(.resume(id), id: "19", nonce: old.nonce, approve: unexpected)
        #expect(stale.isError)
        _ = await tasks.call(.resume(id), id: "20", nonce: current.nonce) { _ in true }
        let inputs = await calls.inputs
        #expect(inputs.map(\.confirmOnly) == [false, false, true])
        #expect(await tasks.approval(for: id) == nil)
    }

    @Test func delayedDeliveryCannotPublishOrRevokeAReplacementTicket() async throws {
        let calls = Calls()
        let tasks = ServerTasks(execute: calls.refuse)
        _ = await tasks.call(.run(mail()), id: "17", delivery: "old", approve: unexpected)
        _ = await tasks.call(.run(mail()), id: "17", delivery: "new", approve: unexpected)
        await tasks.resolveDelivery("old", sent: true)
        #expect(await tasks.approval(for: "17") == nil)
        let premature = await tasks.call(.resume("17"), id: "18", approve: unexpected)
        #expect(try payload(premature)["error"] == .string("No pending confirmation for this task."))
        await tasks.resolveDelivery("old", sent: false)
        await tasks.resolveDelivery("new", sent: true)
        let review = try #require(await tasks.approval(for: "17"))
        _ = await tasks.call(.resume("17"), id: "19", nonce: review.nonce) { _ in true }
        #expect(await calls.inputs.map(\.confirmOnly) == [false, false, true])
    }

    @Test func approvalAtTheDeadlineCannotStartExecution() async throws {
        final class Time: Sendable { let value = Mutex(ContinuousClock.now) }
        let clock = Time()
        let calls = Calls()
        let tasks = ServerTasks(now: { clock.value.withLock { $0 } }, execute: calls.refuse)
        _ = await tasks.call(.run(mail()), id: "17", approve: unexpected)
        let response = await tasks.call(.resume("17"), id: "18") { _ in
            clock.value.withLock { $0 += .seconds(300) }
            return true
        }
        #expect(response.isError)
        #expect(try payload(response)["error"].string?.contains("expired") == true)
        #expect(await calls.inputs.count == 1)
        #expect(await tasks.approval(for: "17") == nil)
    }

    enum Cancellation: Sendable, CaseIterable { case tool, request, close }

    @Test(arguments: Cancellation.allCases) func cancellationWinsOverLateApproval(mode: Cancellation) async throws {
        let calls = Calls()
        let tasks = ServerTasks(execute: calls.refuse)
        _ = await tasks.call(.run(mail()), id: "17", approve: unexpected)
        let started = Barrier()
        let answer = Barrier()
        let finished = Barrier()
        let waiting = Task {
            await tasks.call(.resume("17"), id: "18") { _ in
                await started.release()
                await answer.wait()
                #expect(Task.isCancelled)
                await finished.release()
                return true
            }
        }
        await started.wait()
        let concurrent = await tasks.call(.resume("17"), id: "19", approve: unexpected)
        #expect(try payload(concurrent)["error"] == .string("Another desktop task is active."))
        switch mode {
        case .tool:
            let cancelled = await tasks.call(.cancel("17"), id: "20", approve: unexpected)
            #expect(try payload(cancelled) == .object(["taskId": .string("17"), "cancelled": .bool(true)]))
        case .request: waiting.cancel()
        case .close: await tasks.close()
        }
        let result = await waiting.value
        #expect(result.isError)
        await answer.release()
        await finished.wait()
        let again = await tasks.call(.resume("17"), id: "21", approve: unexpected)
        #expect(again.isError)
        #expect(await calls.inputs.count == 1)
    }

    @Test func cancelledBackendKeepsSlotThroughCleanupAndCannotIssueTicket() async throws {
        let started = Barrier()
        let exit = Barrier()
        let tasks = ServerTasks { _, emit in
            await started.release()
            await exit.wait()
            #expect(Task.isCancelled)
            emit(refusal())
            return false
        }
        let running = Task { await tasks.call(.run(mail()), id: "17", approve: unexpected) }
        await started.wait()
        let unrelated = await tasks.call(.cancel("other"), id: "18", approve: unexpected)
        #expect(unrelated.isError)
        let cancelled = await tasks.call(.cancel("17"), id: "19", approve: unexpected)
        #expect(!cancelled.isError)
        var inspection = mail()
        inspection.command = "inspect"
        let busy = await tasks.call(.inspect(inspection), id: "20", approve: unexpected)
        #expect(try payload(busy)["error"] == .string("Another desktop task is active."))
        await exit.release()
        let result = await running.value
        #expect(try payload(result)["error"] == .string("Task cancelled."))
        let retry = await tasks.call(.resume("17"), id: "21", approve: unexpected)
        #expect(retry.isError)
    }

    @Test func cancelInspectAndShutdownInvalidateThePendingState() async throws {
        let tasks = ServerTasks { options, emit in
            if options.command == "inspect" {
                emit([
                    "schemaVersion": .int(1), "command": .string("inspect"), "type": .string("inspect"),
                    "controls": .array([.object(["role": .string("button"), "name": .string("Café"), "actions": .array([.string("CLICK")]), "token": .string(code)])]), "private": .string(code),
                ])
                return true
            }
            emit(refusal())
            return false
        }
        _ = await tasks.call(.run(mail()), id: "17", approve: unexpected)
        let cancelled = await tasks.call(.cancel("17"), id: "18", approve: unexpected)
        #expect(try payload(cancelled)["cancelled"] == .bool(true))
        #expect(await tasks.call(.resume("17"), id: "19", approve: unexpected).isError)
        _ = await tasks.call(.run(mail()), id: "20", approve: unexpected)
        var inspect = mail()
        inspect.command = "inspect"
        let observation = await tasks.call(.inspect(inspect), id: "21", approve: unexpected)
        #expect(!observation.isError)
        let control = try payload(observation)["events"].array?.first?["controls"].array?.first
        #expect(control == .object(["role": .string("button"), "name": .string("Café"), "actions": .array([.string("CLICK")])]))
        #expect(await tasks.call(.resume("20"), id: "22", approve: unexpected).isError)
        _ = await tasks.call(.run(mail()), id: "23", approve: unexpected)
        await tasks.close()
        let closed = await tasks.call(.run(mail()), id: "24", approve: unexpected)
        #expect(try payload(closed)["error"] == .string("Server closed."))
        #expect(await tasks.approval(for: "23") == nil)
    }

    @Test func failedExecutionDoesNotRelayDiagnosticsOrPartialOutput() async throws {
        let partial: Fields = ["schemaVersion": .int(1), "command": .string("run"), "type": .string("turn"), "turn": .object(["step": .int(1)])]
        let invalid: Fields = ["schemaVersion": .int(1), "command": .string("inspect"), "type": .string("inspect")]
        let large: Fields = ["schemaVersion": .int(1), "command": .string("run"), "type": .string("result"), "target": .string(String(repeating: "é", count: 524_288))]
        for events in [[partial], [partial, invalid], [partial, large], [refusal(), done]] {
            let tasks = ServerTasks { _, emit in
                for event in events { emit(event) }
                return false
            }
            let rejected = await tasks.call(.run(mail()), id: "17", approve: unexpected)
            #expect(rejected.isError)
            #expect(try payload(rejected) == .object(["taskId": .string("17"), "error": .string("Task failed.")]))
        }
        let broken = ServerTasks { _, emit in
            emit(partial)
            throw NSError(domain: code, code: 1)
        }
        let failure = await broken.call(.run(mail()), id: "18", approve: unexpected)
        #expect(try payload(failure)["error"] == .string("Task failed."))
        let unavailable = ServerTasks { _, _ in throw DecisionError("backend_error", "Window unavailable.") }
        let diagnostic = await unavailable.call(.run(mail()), id: "19", approve: unexpected)
        #expect(diagnostic.isError)
        #expect(try payload(diagnostic)["events"].array?.first?["message"] == .string("Window unavailable."))
    }
}
