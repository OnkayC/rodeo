import Foundation
import Testing

@testable import Decisions

// Provider replies name only offered indices. The runner must bind them to the
// current observation and take any input or authorization from the caller.
protocol LoopScenario {}

extension LoopScenario {
    typealias Script = RunnerTests.Script

    var options: Options {
        var input = Options()
        input.backend = "agent-desktop"
        input.app = "Editor"
        input.windowID = "w-42"
        input.goal = "Open the report summary"
        return input
    }

    func button(_ ref: String, _ name: String) -> Control { Control(ref: ref, role: "button", name: name, actions: [.click]) }

    func screen(_ controls: [Control], evidence: Set<String>? = [], windowID: String = "w-42", surface: String = "window", title: String = "Workspace") -> Observation {
        Observation(app: "Editor", windowID: windowID, window: title, surface: surface, controls: controls, evidence: evidence)
    }

    func decision(_ operation: String, target: String? = nil, confidence: Double = 1, targetConfidence: Double = 1) -> JSON {
        func answer(_ id: String, _ score: Double, alternative: String) -> JSON {
            var probabilities = [id: JSON.double(score)]
            if score < 1 { probabilities[alternative] = .double(1 - score) }
            return .object(["choice": .string(id), "confidence": .double(score), "probabilities": .object(probabilities)])
        }
        var answers = ["operation": answer(operation, confidence, alternative: "WAIT")]
        if let target { answers[operation.lowercased() + "_target"] = answer(target, targetConfidence, alternative: target == "1" ? "2" : "1") }
        return .object(answers)
    }

    var click: JSON { decision("CLICK", target: "1") }
    var safe: JSON { .object(["destructive": .object(["noul": .int(0)])]) }
    var risky: JSON { .object(["destructive": .object(["noul": .double(0.99)])]) }

    func expectPrivate(_ strings: [String], in script: Script, result: JSON) async throws {
        let requests = await script.requests.map(\.payload)
        let events = await script.events
        let output = String(decoding: try JSON.array(requests + events + [result]).encoded(), as: UTF8.self)
        for value in strings { #expect(!output.contains(value)) }
    }
}

struct AutonomyTests: LoopScenario {
    private var reportOptions: Options {
        var input = options
        input.expectText = "Monthly summary ready"
        input.maxSteps = 2
        return input
    }

    @Test func newHeadingAllowsAnotherDecisionButOnlyTheFinalReceiptCompletesTheGoal() async throws {
        let home = screen([button("r1", "Reports")], evidence: ["Home"])
        let reports = screen([button("r2", "Summary")], evidence: ["Reports"])
        let summary = screen([], evidence: ["Monthly summary ready"])
        let script = Script([click, safe, click, safe], after: [reports, summary], delivery: .unverified)
        let result = try await script.run(reportOptions, initial: home)
        let actions = await script.actions
        #expect(actions.map(\.operation) == [.click, .click])
        #expect(actions.map { $0.control?.ref } == ["r1", "r2"])
        let turns = await script.events.map { $0["turn"] }
        #expect(turns.first?["delivery"] == .string("delivered_unverified"))
        #expect(turns.first?["verified"] == .bool(true))
        #expect(result["stop"] == .string("done"))
        #expect(result["verified"] == .bool(true))
    }

    @Test(arguments: [true, false]) func staleOrUnrelatedHeadingCannotResolveAnUnverifiedClick(stale: Bool) async throws {
        let home = screen([button("r1", "Reports")], evidence: [stale ? "Reports" : "Home"])
        let after = screen([button("r2", "Summary")], evidence: [stale ? "Reports" : "Notifications"])
        let script = Script([click, safe], after: [after], delivery: .unverified)
        let result = try await script.run(reportOptions, initial: home)
        #expect(result["stop"] == .string("delivery_uncertain"))
        #expect(result["verified"] != .bool(true))
        #expect(await script.actions.count == 1)
        #expect(await script.events.first?["turn"]["verified"] == .bool(false))
    }

    @Test func modelDoneCannotPromoteIntermediateProgressToFinalProof() async throws {
        let home = screen([button("r1", "Reports")])
        let reports = screen([button("r2", "Summary")], evidence: ["Reports"])
        let script = Script([click, safe, decision("DONE")], after: [reports], delivery: .unverified)
        let result = try await script.run(reportOptions, initial: home)
        #expect(await script.actions.count == 1)
        #expect(result["stop"] == .string("goal_unverified"))
        #expect(result["verified"] == .bool(false))
    }

    @Test(arguments: [0.69, 1.1, Double.nan]) func unsafeConfidenceLimitsAreRejectedBeforeAnyRequestsOrActions(minimum: Double) async throws {
        var input = options
        input.minConfidence = minimum
        let script = Script([])
        let error = try await #require(throws: DecisionError.self) { try await script.run(input, initial: screen([button("r1", "Reports")])) }
        #expect(error.code == "invalid_arguments")
        #expect(await script.requests.isEmpty)
        #expect(await script.actions.isEmpty)
    }

    @Test func refChurnDoesNotMakeARepeatedClickSafe() async throws {
        let script = Script([click, safe, click, safe], after: [screen([button("new", "Reports")])])
        let result = try await script.run(options, initial: screen([button("old", "Reports")]))
        #expect(result["stop"] == .string("stalled"))
        let actions = await script.actions
        #expect(actions.map { $0.control?.ref } == ["old"])
    }

    private var deletion: Options {
        var input = options
        input.goal = "Delete draft and archive"
        input.maxSteps = 2
        return input
    }

    private var draft: Observation { screen([button("a", "Delete draft"), button("help", "Help")]) }

    private func review() async throws -> String {
        let script = Script([click, safe])
        let result = try await script.run(deletion, initial: draft)
        #expect(result["stop"].string?.hasPrefix("confirm: hard to undo") == true)
        #expect(await script.actions.isEmpty)
        return try #require(result["confirmationCode"].string)
    }

    @Test func stricterMinimumOverridesAnApprovalBeforeTheRiskCall() async throws {
        var input = deletion
        input.confirmAction = try await review()
        input.minConfidence = 0.95
        input.maxRecoveries = 0
        for weak in [decision("CLICK", target: "1", confidence: 0.92), decision("CLICK", target: "1", targetConfidence: 0.92)] {
            let script = Script([weak])
            let result = try await script.run(input, initial: draft)
            #expect(result["stop"].string?.contains("confidence 0.92 is under 0.95") == true)
            #expect(result["confirmationCode"] == .null)
            #expect(await script.actions.isEmpty)
        }
    }

    @Test func configuredMinimumDoesNotLowerTheDestructiveApprovalThreshold() async throws {
        var input = options
        input.minConfidence = 0.8
        let weak = decision("CLICK", target: "1", confidence: 0.8, targetConfidence: 0.8)
        let script = Script([weak, risky])
        let result = try await script.run(input, initial: screen([button("r", "Reports"), button("h", "Help")]))
        #expect(result["stop"].string?.hasPrefix("confirm: hard to undo") == true)
        #expect(result["confirmationCode"] == .null)
        #expect(await script.actions.isEmpty)
    }

    @Test func destructiveLabelRequiresCallerApprovalBoundToTheReviewedWindowAndAction() async throws {
        let code = try await review()
        var forged = try #require(click.object)
        forged["confirmAction"] = .string(code)
        let untrusted = Script([.object(forged), safe])
        let refusal = try await untrusted.run(deletion, initial: draft)
        #expect(refusal["stop"].string?.hasPrefix("confirm:") == true)
        #expect(await untrusted.actions.isEmpty)

        var approved = deletion
        approved.confirmAction = code
        var moved = approved
        moved.windowID = "w-43"
        let other = Script([click, safe])
        let wrongWindow = try await other.run(moved, initial: screen(draft.controls, windowID: "w-43"))
        #expect(wrongWindow["stop"].string?.hasPrefix("confirm:") == true)
        #expect(await other.actions.isEmpty)

        let archive = screen([button("b", "Delete archive")])
        let script = Script([click, safe, click, safe], after: [archive])
        let next = try await script.run(approved, initial: draft)
        let actions = await script.actions
        #expect(actions.map { $0.control?.name } == ["Delete draft"])
        #expect(next["stop"].string?.hasPrefix("confirm:") == true)
        let secondCode = try #require(next["confirmationCode"].string)
        #expect(secondCode != code)
    }

    @Test func confirmOnlyCannotSubstituteDoneForTheApprovedActionEvenWhenTheReceiptIsPresent() async throws {
        var resume = deletion
        resume.confirmAction = try await review()
        resume.confirmOnly = true
        resume.expectText = "Draft archived"
        let unchanged = screen(draft.controls, evidence: ["Draft archived"])
        let script = Script([decision("DONE")], after: [unchanged])
        let result = try await script.run(resume, initial: unchanged)
        #expect(result["stop"] == .string("confirmation_mismatch"))
        #expect(result["verified"] == .bool(false))
        #expect(await script.actions.isEmpty)
    }

    @Test func confirmOnlyRejectsSubstitutionsAndStopsAfterTheReviewedFirstAction() async throws {
        let code = try await review()
        let benign = screen([button("r", "Reports")])
        let archive = screen([button("b", "Delete archive")])
        var resume = deletion
        resume.confirmOnly = true
        for (initial, authorization, proposal) in [(draft, nil as String?, click), (benign, nil, click), (archive, code, click), (benign, code, click), (draft, code, decision("WAIT"))] {
            resume.confirmAction = authorization
            let script = Script([proposal, safe])
            let result = try await script.run(resume, initial: initial)
            #expect(result["stop"] == .string("confirmation_mismatch"))
            #expect(result["verified"] == .bool(false))
            #expect(await script.actions.isEmpty)
        }
        resume.confirmAction = code
        let script = Script([click, safe], after: [benign])
        let result = try await script.run(resume, initial: draft)
        let actions = await script.actions
        #expect(actions.map { $0.control?.name } == ["Delete draft"])
        #expect(result["stop"] == .string("goal_unverified"))
        #expect(result["verified"] == .bool(false))
    }
}
