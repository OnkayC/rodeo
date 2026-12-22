import Foundation
import Synchronization
import Testing

@testable import Decisions

struct ContractsTests {
    @Test func jsonPreservesWireTypes() throws {
        let data = Data(#"{"id":9007199254740993,"scores":[1,0.125],"result":{"ok":true,"text":"café\n","error":null}}"#.utf8)
        let value = try JSON(data: data)
        #expect(value["id"] == .int(9_007_199_254_740_993))
        #expect(value["scores"].array == [.int(1), .double(0.125)])
        #expect(value["result"].object == ["ok": .bool(true), "text": .string("café\n"), "error": .null])
        #expect(value["result"]["ok"].int == nil)
        #expect(value["result"]["missing"]["nested"] == .null)
        #expect(try JSON(data: value.encoded()) == value)
    }

    @Test func operationsRejectUnknownModelVerbs() { #expect(throws: DecodingError.self) { try JSONDecoder().decode(Operation.self, from: Data(#""RUN_SCRIPT""#.utf8)) } }

    @Test func repeatedScreenDoesNotReuseActionIdentity() {
        let button = Control(ref: "e1", role: "button", name: "Save", actions: [.click])
        func observe() -> Observation { Observation(app: "Editor", windowID: "7", window: "Draft", surface: "main", controls: [button]) }

        let first = observe()
        let action = Action(operation: .click, control: button, observationID: first.id)
        let refreshed = observe()
        #expect(action.observationID == first.id)
        #expect(action.observationID != refreshed.id)
    }

    @Test func dispatchRechecksTheSharedDeadlineAfterPreflight() async throws {
        let clock = Mutex(ContinuousClock.now)
        var options = Options()
        options.timeoutMs = 1_000
        let budget = Budget(options, now: { clock.withLock { $0 } })
        let button = Control(ref: "e1", role: "button", name: "Save", actions: [.click])
        let action = Action(operation: .click, control: button, observationID: UUID(), budget: budget)

        clock.withLock { $0 += .milliseconds(999) }
        try await action.checkDispatch()
        clock.withLock { $0 += .milliseconds(1) }
        let stop = try await #require(throws: DecisionError.self) { try await action.checkDispatch() }
        #expect(stop.code == "time_limit")
    }

    @Test func cancellationPreventsDispatchEvenWithoutABudget() async {
        let action = Action(operation: .scroll, control: nil, observationID: UUID())
        let dispatch = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await action.checkDispatch()
        }
        await #expect(throws: CancellationError.self) { try await dispatch.value }
    }

    @Test func cancellationDuringTheBudgetCheckPreventsDispatch() async {
        let instant = ContinuousClock.now
        let cancelOnRead = Mutex(false)
        let budget = Budget(Options()) {
            if cancelOnRead.withLock({ $0 }) { withUnsafeCurrentTask { $0?.cancel() } }
            return instant
        }
        let action = Action(operation: .scroll, control: nil, observationID: UUID(), budget: budget)
        cancelOnRead.withLock { $0 = true }
        let dispatch = Task { try await action.checkDispatch() }
        await #expect(throws: CancellationError.self) { try await dispatch.value }
    }
}
