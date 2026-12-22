import Foundation
import Testing

@testable import Decisions

struct VisualLoopTests: LoopScenario {
    private var initial: Observation { screen([button("@s1:e1", "Cancel"), button("@s1:e2", "Continue")]) }

    private var preview: Options {
        var input = options
        input.dryRun = true
        input.goal = "Continue to the report"
        return input
    }

    private var weakOperation: JSON { decision("CLICK", target: "1", confidence: 0.6) }
    private var weakTarget: JSON { decision("CLICK", target: "1", targetConfidence: 0.6) }
    private var revised: JSON { decision("CLICK", target: "2", targetConfidence: 0.8) }

    @Test func uncertainTargetStaysTextOnlyByDefault() async throws {
        let script = Script([weakTarget])
        let result = try await script.run(preview, initial: initial)
        #expect(result["stop"].string?.hasPrefix("confirm: confidence") == true)
        #expect(await script.captures.isEmpty)
        let requests = await script.requests
        #expect(requests.map(\.image) == [nil])
        #expect(await script.actions.isEmpty)
    }

    @Test func alwaysSharesOneBoundImageWithRiskWithoutSerializingItAsText() async throws {
        var input = preview
        input.visual = "always"
        let observed = initial
        let script = Script([decision("CLICK", target: "2"), risky])
        let result = try await script.run(input, initial: observed)
        #expect(result["stop"].string?.hasPrefix("confirm: hard to undo") == true)
        #expect(await script.captures == [observed.id])
        let requests = await script.requests
        let image = try #require(requests.first?.image)
        #expect(!image.isEmpty)
        #expect(requests.map(\.image) == [image, image])
        #expect(requests.map(\.risk) == [false, true])
        #expect(requests.last?.payload["questions"]["destructive"]["type"] == .string("noul"))
        try await expectPrivate([image.base64EncodedString()], in: script, result: result)
        #expect(await script.events.isEmpty)
        #expect(await script.actions.isEmpty)
    }

    enum RetryTrigger: CaseIterable, Sendable { case blocked, weakOperation, weakTarget }

    @Test(arguments: RetryTrigger.allCases) func autoRetriesOnlyTheDecisionAndRatesTheRevisedSelection(trigger: RetryTrigger) async throws {
        var input = preview
        input.visual = "auto"
        let observed = initial
        let first: JSON =
            switch trigger {
            case .blocked: decision("BLOCKED")
            case .weakOperation: weakOperation
            case .weakTarget: weakTarget
            }
        let image = Data([0x01, 0x23, 0x45, 0x67])
        let script = Script([first, revised, safe], images: [observed.id: image])
        let result = try await script.run(input, initial: observed)
        #expect(result["stop"] == .string("preview"))
        #expect(result["target"] == .string("@s1:e2"))
        #expect(result["confidence"] == .double(0.8))
        #expect(await script.captures == [observed.id])
        let requests = await script.requests
        #expect(requests.map(\.risk) == [false, false, true])
        #expect(requests.first?.payload == requests.dropFirst().first?.payload)
        #expect(requests.map(\.image) == [nil, image, image])
        #expect(requests.last?.payload["state"]["step"]["element"].string?.contains("Continue") == true)
        try await expectPrivate([image.base64EncodedString()], in: script, result: result)
        #expect(await script.actions.isEmpty)
        #expect(await script.events.isEmpty)
    }

    @Test func riskIsNotDecisionUncertainty() async throws {
        var input = preview
        input.visual = "auto"
        let script = Script([revised, risky])
        let result = try await script.run(input, initial: initial)
        #expect(result["stop"].string?.hasPrefix("confirm: hard to undo") == true)
        let requests = await script.requests
        #expect(requests.map(\.image) == [nil, nil])
        #expect(await script.captures.isEmpty)
        #expect(await script.actions.isEmpty)
    }

    @Test func aDifferentUncertaintyCannotStartAnotherVisualRetry() async throws {
        var input = preview
        input.visual = "auto"
        let observed = initial
        let script = Script([weakOperation, weakTarget])
        let result = try await script.run(input, initial: observed)
        #expect(result["stop"].string?.hasPrefix("confirm: confidence") == true)
        #expect(await script.captures == [observed.id])
        let requests = await script.requests
        #expect(requests.map { $0.image != nil } == [false, true])
        #expect(await script.actions.isEmpty)
    }

    @Test func visualRetryCannotInventAnAccessibilityTarget() async throws {
        var input = preview
        input.visual = "auto"
        let script = Script([decision("BLOCKED"), decision("CLICK", target: "3")])
        let error = try await #require(throws: DecisionError.self) { try await script.run(input, initial: initial) }
        #expect(error.code == "invalid_decision")
        let requests = await script.requests
        #expect(requests.map { $0.image != nil } == [false, true])
        #expect(await script.actions.isEmpty)
    }

    @Test(arguments: ["always", "auto"]) func suppliedTextProhibitsVisualAssistanceEvenInPreview(mode: String) async throws {
        var input = preview
        input.visual = mode
        input.text = ["Example value"]
        let script = Script([])
        let error = try await #require(throws: DecisionError.self) { try await script.run(input, initial: initial) }
        #expect(error.code == "invalid_arguments")
        #expect(await script.captures.isEmpty)
        #expect(await script.requests.isEmpty)
    }
}
