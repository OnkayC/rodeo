// Input privacy test adapted from vercel-labs/agent-desktop, scripts/jev/run.integration.test.mjs
// (Apache-2.0). Modified for Swift Testing. See THIRD-PARTY-NOTICES.txt.

import Synchronization
import Testing

@testable import Decisions

struct RecoveryTests: LoopScenario {
    @Test func blockedOrWeakDecisionsRebuildTheOffersBeforeActing() async throws {
        let old = screen([button("old", "Home"), button("other", "Help")])
        let fresh = screen([button("new", "Reports"), button("other", "Help")])
        for (first, minimum) in [
            (decision("BLOCKED"), 0.7), (decision("CLICK", target: "1", confidence: 0.6), 0.7), (decision("CLICK", target: "1", targetConfidence: 0.6), 0.7),
            (decision("CLICK", target: "1", targetConfidence: 0.82), 0.9),
        ] {
            var input = options
            input.maxSteps = 1
            input.minConfidence = minimum
            let script = Script([first, click, safe], after: [fresh, screen([])])
            let result = try await script.run(input, initial: old)
            #expect(result["stop"] == .string("step_limit"))
            let requests = await script.requests
            let offers = requests.compactMap { $0.payload["questions"]["click_target"]["criteria"]["1"].string }
            #expect(offers.first?.contains("Home") == true)
            #expect(offers.last?.contains("Reports") == true)
            #expect(requests.map(\.risk) == [false, false, true])
            let actions = await script.actions
            #expect(actions.map { $0.control?.ref } == ["new"])
            #expect(actions.map(\.observationID) == [fresh.id])
        }
    }

    @Test func persistentBlockedExhaustsOneRecoveryWithoutMutating() async throws {
        let initial = screen([button("r1", "Reports")])
        let script = Script([decision("BLOCKED"), decision("BLOCKED")], after: [screen([button("r2", "Reports")])])
        let result = try await script.run(options, initial: initial)
        #expect(result["stop"] == .string("blocked"))
        #expect(await script.requests.count == 2)
        #expect(await script.actions.isEmpty)
    }

    private var ordered: Options {
        var input = options
        input.goal = "Complete the transfer"
        input.maxSteps = 2
        input.expectSteps = ["Private receipt A", "Private receipt B"]
        return input
    }

    private var start: Observation { screen([button("@s1:e1", "Begin")], evidence: ["Pending"]) }
    private var finish: Observation { screen([button("@s2:e1", "Finish")], evidence: ["Private receipt A"], title: "Status: Private receipt A") }

    @Test func orderedReceiptsRemainLocalAndTheNextDecisionReusesThePostActionRead() async throws {
        let final = screen([], evidence: ["Private receipt B"], title: "Status: Private receipt B")
        let script = Script([click, safe, click, safe], after: [finish, final], delivery: .unverified)
        let result = try await script.run(ordered, initial: start)
        #expect(result["stop"] == .string("done"))
        #expect(result["verified"] == .bool(true))
        #expect(result["screen"]["window_id"] == .string("w-42"))
        #expect(await script.expectations == ["Private receipt A", "Private receipt B"])
        let actions = await script.actions
        #expect(actions.map { $0.control?.ref } == ["@s1:e1", "@s2:e1"])
        let turns = await script.events.map { $0["turn"] }
        #expect(turns.map { $0["delivery"] } == [.string("delivered_unverified"), .string("delivered_unverified")])
        #expect(turns.map { $0["verified"] } == [.bool(true), .bool(true)])
        try await expectPrivate(["Private receipt"], in: script, result: result)
    }

    @Test func invalidStepEvidenceNeverPermitsARetryOrAnotherDecision() async throws {
        let wrong = screen(finish.controls, evidence: ["Private receipt A pending"])
        let sheet = screen(finish.controls, evidence: ["Private receipt A"], surface: "sheet")
        let cases: [(Observation, Delivery)] = [
            (wrong, .unverified), (wrong, .verified), (sheet, .unverified), (screen(finish.controls, evidence: nil), .unverified),
            (screen(finish.controls, evidence: ["Private receipt B"]), .verified),
        ]
        for (after, delivery) in cases {
            let script = Script([click, safe], after: [after], delivery: delivery)
            let result = try await script.run(ordered, initial: start)
            #expect(result["stop"] == .string("step_unverified"))
            #expect(result["verified"] == .bool(false))
            #expect(await script.actions.count == 1)
            #expect(await script.expectations == ["Private receipt A"])
            #expect(await script.events.first?["turn"]["verified"] == .bool(false))
        }
    }

    @Test func aReceiptAlreadyPresentOrMissingBaselineEvidencePreventsTheClick() async throws {
        for before in [screen(start.controls, evidence: ["Private receipt A"]), screen(start.controls, evidence: nil)] {
            let script = Script([click, safe])
            let result = try await script.run(ordered, initial: before)
            #expect(result["stop"] == .string("step_unverified"))
            #expect(result["verified"] == .bool(false))
            #expect(await script.actions.isEmpty)
        }
    }

    @Test func modelDoneCannotWaiveTheRemainingReceipt() async throws {
        let script = Script([click, safe, decision("DONE")], after: [finish], delivery: .unverified)
        let result = try await script.run(ordered, initial: start)
        #expect(result["stop"] == .string("goal_unverified"))
        #expect(result["verified"] == .bool(false))
        #expect(await script.actions.count == 1)
        #expect(await script.expectations == ["Private receipt A"])
    }

    @Test func losingThePinnedWindowTakesPrecedenceOverMissingStepEvidence() async throws {
        let failure = DecisionError("surface_outside_window", "The surface belongs to another window.")
        let script = Script([click, safe], delivery: .unverified, readFailure: failure)
        let result = try await script.run(ordered, initial: start)
        #expect(result["stop"] == .string("surface_outside_window"))
        #expect(result["verified"] == .bool(false))
        #expect(await script.actions.count == 1)
        #expect(await script.expectations == ["Private receipt A"])
    }
}

struct RunIntegrationTests: LoopScenario {
    @Test func destructiveChoiceCannotBeApprovedWhenOutputHidesWhichOptionWasSelected() async throws {
        var input = Options()
        input.backend = "agent-browser"
        input.url = "https://example.test/catalog"
        input.goal = "Change material"
        input.select = ["Oak", "Birch"]
        let controls = [Control(ref: "1", role: "combobox", name: "Material: Oak", actions: [.choose]), Control(ref: "2", role: "combobox", name: "Material: Birch", actions: [.choose])]
        let page = Observation(app: input.backend, windowID: "tab-1", window: "https://example.test", surface: "page", controls: controls, evidence: [], pageIdentity: "catalog")
        let script = Script([decision("CHOOSE", target: "2"), risky])
        let refusal = try await script.run(input, initial: page)
        let projected = Mutex<JSON>(.null)
        let output = Output(input, environment: [:]) { fields in projected.withLock { $0 = .object(fields) } }
        output.send("result", try #require(refusal.object))
        let result = projected.withLock { $0 }
        #expect(result["stop"].string?.hasPrefix("confirm: hard to undo") == true)
        #expect(result["candidate"]["operation"] == .string("CHOOSE"))
        let target = try #require(result["candidate"]["target"].string)
        #expect(target.contains("[redacted]"))
        #expect(!target.contains("Birch"))
        #expect(result["confirmationCode"] == .null)
        #expect(await script.actions.isEmpty)
    }

    @Test func suppliedValuesAreConsumedInOrderAndNeverEchoedEvenBeforeEntry() async throws {
        let first = "PRIVATE-RUN-INPUT-7391"
        let second = "PRIVATE-RUN-INPUT-7392"
        var input = options
        input.goal = "試験を完了する"
        input.text = [first, second]
        func form(_ n: Int, _ label: String, title: String = "試験") -> Observation {
            let field = Control(ref: "@s\(n):e2", role: "textfield", name: "試験欄", actions: [.typeText])
            return screen([button("@s\(n):e1", label), field], title: title)
        }
        let type = decision("TYPE_TEXT", target: "2")
        let script = Script(
            [type, safe, click, safe, type, safe, click, safe, decision("DONE")],
            after: [form(2, "Continue \(second)", title: first), form(3, "Next"), form(4, "Finish \(first)"), form(5, "Close", title: second)])
        let result = try await script.run(input, initial: form(1, "Continue"))
        #expect(result["stop"] == .string("model_done"))
        #expect(result["verified"] == .bool(false))
        let actions = await script.actions
        #expect(actions.map(\.operation) == [.typeText, .click, .typeText, .click])
        #expect(actions.map(\.text) == [first, nil, second, nil])
        #expect(await script.roots.count == 4)
        let turns = await script.events.map { $0["turn"] }
        #expect(turns.map { $0["operation"] } == [.string("TYPE_TEXT"), .string("CLICK"), .string("TYPE_TEXT"), .string("CLICK")])
        #expect(turns.allSatisfy { $0.object?["text"] == nil })
        let requests = await script.requests
        #expect(requests.first?.payload["state"]["goal"] == .string("試験を完了する"))
        let last = try #require(requests.last?.payload)
        #expect(last["questions"]["type_text_target"] == .null)
        let history = try #require(last["state"]["recent_actions"].array)
        #expect(history.map { $0["operation"] } == turns.map { $0["operation"] })
        try await expectPrivate([first, second], in: script, result: result)
    }

    @Test func waitTurnsCanContinueWhileTheScreenIsChanging() async throws {
        let wait = decision("WAIT")
        let updates = ["Loading", "Opening", "Ready"].map { screen([button("status", $0)]) }
        let script = Script([wait, wait, wait, decision("DONE")], after: updates)
        let result = try await script.run(options, initial: screen([button("status", "Starting")]))
        #expect(result["stop"] == .string("model_done"))
        #expect(result["verified"] == .bool(false))
        let turns = await script.events.map { $0["turn"] }
        #expect(turns.map { $0["operation"] } == [.string("WAIT"), .string("WAIT"), .string("WAIT")])
        #expect(turns.allSatisfy { $0["delivery"] == .string("waited") })
    }

    @Test func failedDeliveryIsReportedOnceAndNeverRetried() async throws {
        let script = Script([click, safe], delivery: .notDelivered)
        let result = try await script.run(options, initial: screen([button("r1", "Reports")]))
        #expect(result["stop"] == .string("action_failed"))
        #expect(await script.actions.count == 1)
        let turns = await script.events.map { $0["turn"] }
        #expect(turns.map { $0["ok"] } == [.bool(false)])
        #expect(turns.first?["delivery"] == .string("not_delivered"))
    }

    @Test(arguments: ["CLICK", "DRILL"]) func windowClosureAfterDeliveryPreservesTheTurnAndOriginalPin(operation: String) async throws {
        let control = Control(ref: "@s1:e1", role: "group", name: "Report", actions: [.click, .drill])
        let script = Script([decision(operation, target: "1"), safe], readFailure: DecisionError("window_closed", "The pinned window closed."))
        let result = try await script.run(options, initial: screen([control]))
        #expect(result["stop"] == .string("window_closed"))
        #expect(result["screen"]["window_id"] == .string("w-42"))
        #expect(await script.roots == [operation == "DRILL" ? "@s1:e1" : nil])
        let turns = await script.events.map { $0["turn"] }
        #expect(turns.map { $0["operation"] } == [.string(operation)])
        #expect(turns.first?["ok"] == .bool(true))
    }
}
