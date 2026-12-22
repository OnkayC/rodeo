import Foundation
import Synchronization
import Testing

@testable import Decisions

struct RunnerTests {
    actor Script: Backend, DecisionClient {
        struct Request: Sendable {
            let payload: JSON
            let image: Data?
            let risk: Bool
        }
        let observations: [Observation]
        let answers: [JSON]
        let delivery: Delivery
        let readFailure: DecisionError
        let images: [UUID: Data]
        let onRisk: (@Sendable () -> Void)?
        var requests: [Request] = []
        var roots: [String?] = []
        var expectations: [String?] = []
        var captures: [UUID] = []
        var actions: [Action] = []
        var events: [JSON] = []

        init(
            _ answers: [JSON], after: [Observation] = [], delivery: Delivery = .verified, readFailure: DecisionError = DecisionError("unexpected_read", "No further observation."),
            images: [UUID: Data] = [:], onRisk: (@Sendable () -> Void)? = nil
        ) {
            self.answers = answers
            observations = after
            self.delivery = delivery
            self.readFailure = readFailure
            self.images = images
            self.onRisk = onRisk
        }

        func observe(root: String?, expected: String?) throws -> Observation {
            let next = roots.count
            roots.append(root)
            expectations.append(expected)
            guard observations.indices.contains(next) else { throw readFailure }
            return observations[next]
        }

        func execute(_ action: Action) -> Delivery {
            actions.append(action)
            return delivery
        }

        func capture(_ observation: Observation) -> Data {
            captures.append(observation.id)
            return images[observation.id] ?? Data([0xCA, 0xFE])
        }

        func request(_ payload: JSON, image: Data?, risk: Bool) throws -> JSON {
            let index = requests.count
            requests.append(Request(payload: payload, image: image, risk: risk))
            guard answers.indices.contains(index) else { throw DecisionError("unexpected_request", "No further answer.") }
            if risk { onRisk?() }
            return .object(["answers": answers[index]])
        }

        func metrics() -> [String: JSON] { ["calls": .int(requests.count)] }
        func close() { Issue.record("Runner does not own the shared backend.") }

        func run(_ options: Options, initial: Observation, image: Data? = nil, budget: Budget? = nil) async throws -> JSON {
            let stream = Mutex<[JSON]>([])
            defer { events = stream.withLock { $0 } }
            let fields = try await Runner.run(options, backend: self, client: self, budget: budget ?? Budget(options), initial: initial, initialImage: image) { fields in
                stream.withLock { $0.append(.object(fields)) }
            }
            return .object(fields)
        }
    }

    private var options: Options {
        var options = Options()
        options.backend = "agent-desktop"
        options.app = "Editor"
        options.windowID = "w-42"
        options.goal = "Open the report"
        return options
    }

    private func screen(_ controls: [Control], evidence: Set<String>? = [], root: String? = nil) -> Observation {
        Observation(app: "Editor", windowID: "w-42", window: "Draft", surface: "window", controls: controls, evidence: evidence, root: root)
    }

    private func button(_ ref: String) -> Control { Control(ref: ref, role: "button", name: "Next", actions: [.click]) }

    private func decision(_ operation: String, target: String? = nil) -> JSON {
        func choice(_ id: String) -> JSON { .object(["choice": .string(id), "confidence": .double(1), "probabilities": .object([id: .int(1)])]) }
        var answers = ["operation": choice(operation)]
        if let target { answers[operation.lowercased() + "_target"] = choice(target) }
        return .object(answers)
    }

    private var click: JSON { decision("CLICK", target: "1") }
    private var safe: JSON { .object(["destructive": .object(["type": .string("noul"), "noul": .int(0)])]) }

    @Test func viewChangesDoNotConsumeAnOrderedReceipt() async throws {
        let group = Control(ref: "@s1:e2", role: "group", name: "Contents", actions: [.drill])
        let overview = screen([group])
        let detail = screen([], root: group.ref)
        let widened = screen([button("@s3:e4")])
        let driver = Script([decision("DRILL", target: "1"), safe, decision("WIDEN"), click, safe], after: [detail, widened, screen([], evidence: ["Report open"])])
        var input = options
        input.maxSteps = 3
        input.expectSteps = ["Report open"]
        let result = try await driver.run(input, initial: overview)
        #expect(result["stop"] == .string("done"))
        #expect(result["verified"] == .bool(true))
        #expect(await driver.roots == [group.ref, nil, nil])
        #expect(await driver.expectations == [nil, nil, "Report open"])
        let actions = await driver.actions
        #expect(actions.map(\.operation) == [.drill, .widen, .click])
        #expect(actions.map(\.observationID) == [overview.id, detail.id, widened.id])
        let turns = await driver.events.map { $0["turn"] }
        #expect(turns.map { $0["delivery"] } == [.string("looked"), .string("looked"), .string("delivered_verified")])
        #expect(turns.map { $0["verified"] } == [.null, .null, .bool(true)])
    }

    @Test func independentReceiptsPermitTheSameSemanticActionOnConsecutiveSteps() async throws {
        var input = options
        input.expectSteps = ["Section one", "Section two"]
        let initial = screen([button("old")])
        let fresh = screen([button("fresh")], evidence: ["Section one"])
        let driver = Script([click, safe, click, safe], after: [fresh, screen([], evidence: ["Section two"])], delivery: .unverified)
        let result = try await driver.run(input, initial: initial)
        #expect(result["stop"] == .string("done"))
        #expect(result["verified"] == .bool(true))
        let actions = await driver.actions
        #expect(actions.map { $0.control?.ref } == ["old", "fresh"])
        #expect(actions.map(\.observationID) == [initial.id, fresh.id])
        #expect(await driver.expectations == input.expectSteps.map(Optional.some))
    }

    @Test(arguments: [
        JSON.null, .object([:]), .object(["type": .null, "noul": .int(0)]), .object(["type": .string("choice"), "noul": .int(0)]), .object(["noul": .string("0")]), .object(["noul": .bool(false)]),
        .object(["noul": .double(-0.01)]), .object(["noul": .double(1.01)]),
    ]) func malformedRiskNeverTriggersCaptureRecoveryOrApproval(_ answer: JSON) async throws {
        var input = options
        input.visual = "auto"
        let driver = Script([click, .object(["destructive": answer])])
        let control = Control(ref: "r1", role: "button", name: "Delete", actions: [.click])
        let result = try await driver.run(input, initial: screen([control]))
        #expect(result["stop"] == .string("risk_unverified"))
        #expect(result["confirmationCode"] == .null)
        #expect(await driver.actions.isEmpty)
        #expect(await driver.captures.isEmpty)
        #expect(await driver.roots.isEmpty)
    }

    @Test func expiredRiskResponseCannotAuthorizeAClick() async throws {
        let now = Mutex(ContinuousClock.now)
        var input = options
        input.timeoutMs = 100
        let budget = Budget(input, now: { now.withLock { $0 } })
        let driver = Script([click, safe], onRisk: { now.withLock { $0 = $0.advanced(by: .milliseconds(100)) } })
        let error = try await #require(throws: DecisionError.self) { try await driver.run(input, initial: screen([button("r1")]), budget: budget) }
        #expect(error.code == "time_limit")
        #expect(await driver.actions.isEmpty)
    }

    @Test func cachedImageIsNeverReusedAcrossObservations() async throws {
        var input = options
        input.visual = "always"
        input.maxSteps = 1
        let fresh = screen([button("new")])
        let cached = Data([0xAB])
        let driver = Script([decision("BLOCKED"), click, safe], after: [fresh, screen([])])
        let result = try await driver.run(input, initial: screen([button("old")]), image: cached)
        #expect(result["stop"] == .string("step_limit"))
        #expect(await driver.captures == [fresh.id])
        let requests = await driver.requests
        let rebound = Data([0xCA, 0xFE])
        #expect(requests.map(\.image) == [cached, rebound, rebound])
        #expect(await driver.actions.first?.observationID == fresh.id)
    }

    @Test func eachExecutedTurnSharesOnlyItsOwnCaptureWithRisk() async throws {
        var input = options
        input.visual = "always"
        input.maxSteps = 2
        input.expectText = "Report open"
        let first = screen([button("next")])
        let second = screen([Control(ref: "open", role: "button", name: "Open", actions: [.click])])
        let firstImage = Data([0x01])
        let secondImage = Data([0x02])
        let driver = Script([click, safe, click, safe], after: [second, screen([], evidence: ["Report open"])], images: [first.id: firstImage, second.id: secondImage])
        let result = try await driver.run(input, initial: first)
        #expect(result["stop"] == .string("done"))
        #expect(await driver.actions.map(\.observationID) == [first.id, second.id])
        #expect(await driver.captures == [first.id, second.id])
        let requests = await driver.requests
        #expect(requests.map(\.risk) == [false, true, false, true])
        #expect(requests.map(\.image) == [firstImage, firstImage, secondImage, secondImage])
    }

    @Test func exhaustedSharedBudgetPreventsEvenAnAlwaysCapture() async throws {
        var input = options
        input.maxCalls = 1
        input.visual = "always"
        let budget = Budget(input)
        let previous = try await budget.reserve(model: "jev-1.16.0", payload: .object([:]), image: nil)
        await budget.settle(previous, usage: nil)
        let driver = Script([click, safe])
        let error = try await #require(throws: DecisionError.self) { try await driver.run(input, initial: screen([button("r1")]), budget: budget) }
        #expect(error.code == "call_limit")
        #expect(await driver.captures.isEmpty)
        #expect(await driver.requests.isEmpty)
    }

    @Test func stepLimitCannotPromoteOnlyTheFirstOfTwoReceipts() async throws {
        var input = options
        input.expectSteps = ["First receipt", "Final receipt"]
        input.maxSteps = 1
        let driver = Script([click, safe], after: [screen([], evidence: ["First receipt"])])
        let result = try await driver.run(input, initial: screen([button("r1")]))
        #expect(result["stop"] == .string("step_limit"))
        #expect(result["verified"] == .bool(false))
        let events = await driver.events
        #expect(events.first?["turn"]["verified"] == .bool(true))
    }

    @Test func failedCuaReadbackStopsEvenWhenAnExpectedLabelWouldAppear() async throws {
        var input = options
        input.backend = "cua"
        input.expectText = "Ready"
        let toggle = Control(ref: "r1", role: "checkbox", name: "Enable", actions: [.check], states: ["unchecked"])
        let driver = Script([decision("CHECK", target: "1"), safe], after: [screen([], evidence: ["Ready"])], delivery: .unverified)
        let result = try await driver.run(input, initial: screen([toggle]))
        #expect(result["stop"] == .string("action_failed"))
        #expect(await driver.actions.count == 1)
        #expect(await driver.roots.isEmpty)
    }

    @Test(arguments: ["report", nil]) func filteredCuaCanProvePresenceButNotTheAbsenceRequiredToMutate(_ query: String?) async throws {
        var input = options
        input.backend = "cua"
        input.query = query
        input.expectText = "Ready"
        let filtered = screen([button("r1")], evidence: nil)
        let present = Observation(app: "Editor", windowID: "w-42", window: "Draft", surface: "window", controls: [], evidence: ["Ready"], truncated: true)
        let reader = Script([decision("DONE")], after: [present])
        let result = try await reader.run(input, initial: filtered)
        #expect(result["stop"] == .string("done"))
        #expect(result["verified"] == .bool(true))
        #expect(await reader.expectations == ["Ready"])
        #expect(await reader.actions.isEmpty)
        let writer = Script([click, safe], after: [present])
        let refused = try await writer.run(input, initial: filtered)
        #expect(refused["stop"] == .string("goal_unverified"))
        #expect(await writer.actions.isEmpty)
    }

    @Test func automaticQueryReadbackCannotVerifyAClickFromACompleteBaseline() async throws {
        var input = options
        input.backend = "cua"
        input.expectText = "Ready"
        let filtered = Observation(app: "Editor", windowID: "w-42", window: "Draft", surface: "window", controls: [], evidence: ["Ready"], truncated: true)
        let writer = Script([click, safe], after: [filtered])
        let result = try await writer.run(input, initial: screen([button("r1")]))
        #expect(await writer.actions.count == 1)
        #expect(await writer.expectations == ["Ready"])
        #expect(result["stop"] == .string("goal_unverified"))
        #expect(result["verified"] == .bool(false))
    }

    @Test func unknownDeliveryIsNotPromotedByAnUnrelatedLaterReceipt() async throws {
        var input = options
        input.expectText = "Ready"
        let driver = Script([click, safe], after: [screen([], evidence: ["Ready"])], delivery: .uncertain)
        let result = try await driver.run(input, initial: screen([button("r1")]))
        #expect(result["stop"] == .string("delivery_uncertain"))
        #expect(await driver.actions.count == 1)
        #expect(await driver.roots.isEmpty)
        let events = await driver.events
        #expect(events.first?["turn"]["delivery"] == .string("unknown"))
        #expect(events.first?["turn"]["ok"] == .bool(false))
    }
}
