import Foundation
import Synchronization
import Testing

@testable import Decisions

struct BudgetTests {
    private let jev = "jev-1.16.0"
    private let gemini = "gemini-decision-2"
    private let empty = JSON.object([:])
    private let longGoal = JSON.object(["goal": .string(String(repeating: "x", count: 1_000))])

    private func capped(_ amount: Double) -> Budget {
        var options = Options()
        options.maxUSD = amount
        return Budget(options)
    }

    @Test func failureAndFallbackUseBothCallsButLastReplyIsUsable() async throws {
        var options = Options()
        options.maxCalls = 2
        let budget = Budget(options)
        let failed = try await budget.reserve(model: jev, payload: empty, image: nil)
        await budget.settle(failed, usage: nil)
        let fallback = try await budget.reserve(model: gemini, payload: empty, image: nil)
        await budget.settle(fallback, usage: .object(["inputTokens": .int(1_000_000)]))
        try await budget.check()
        let preflight = try await #require(throws: DecisionError.self) { try await budget.checkRequest() }
        #expect(preflight.code == "call_limit")
        let stop = try await #require(throws: DecisionError.self) { try await budget.reserve(model: gemini, payload: empty, image: nil) }
        #expect(stop.code == "call_limit")
        #expect(await budget.summary() == ["calls": .int(2), "estimatedUsd": .double(0.100021588)])
    }

    @Test func benchmarkModelsCanSettleExactlyAtSharedLimit() async throws {
        let budget = capped(0.142)
        let first = try await budget.reserve(model: jev, payload: empty, image: nil)
        await budget.settle(first, usage: .object(["input_tokens": .int(1_000_000), "output_tokens": .int(100)]))
        #expect(await budget.summary()["estimatedUsd"] == .double(0.042))
        let second = try await budget.reserve(model: gemini, payload: empty, image: nil)
        await budget.settle(second, usage: .object(["promptTokenCount": .int(1_000_000)]))
        try await budget.check()
        let stop = try await #require(throws: DecisionError.self) { try await budget.reserve(model: jev, payload: empty, image: nil) }
        #expect(stop.code == "spend_limit")
        #expect(await budget.summary() == ["calls": .int(2), "estimatedUsd": .double(0.142)])
    }

    @Test func pendingSpendBlocksAnotherAttemptUntilUsageReleasesIt() async throws {
        let budget = capped(0.0002)
        let ticket = try await budget.reserve(model: gemini, payload: longGoal, image: nil)
        let stop = try await #require(throws: DecisionError.self) { try await budget.reserve(model: gemini, payload: longGoal, image: nil) }
        #expect(stop.code == "spend_limit")
        await budget.settle(ticket, usage: .object(["inputTokenCount": .int(10)]))
        let next = try await budget.reserve(model: gemini, payload: longGoal, image: nil)
        await budget.settle(next, usage: .object(["input_tokens": .null, "prompt_tokens": .int(20)]))
        #expect(await budget.summary() == ["calls": .int(2), "estimatedUsd": .double(0.000003)])
    }

    @Test func missingOrInvalidUsageCannotBeReplacedByALaterRefund() async throws {
        let invalid: [JSON?] = [
            nil, .object(["output_tokens": .int(1)]), .object(["input_tokens": .int(-1)]), .object(["input_tokens": .int(0), "inputTokens": .int(1)]), .object(["input_tokens": .string("1")]),
            .object(["input_tokens": .double(1.5)]), .object(["input_tokens": .int(9_007_199_254_740_992)]),
        ]
        for usage in invalid {
            let budget = capped(0.0002)
            let ticket = try await budget.reserve(model: gemini, payload: longGoal, image: nil)
            await budget.settle(ticket, usage: usage)
            await budget.settle(ticket, usage: .object(["input_tokens": .int(1)]))
            let stop = try await #require(throws: DecisionError.self) { try await budget.reserve(model: gemini, payload: longGoal, image: nil) }
            #expect(stop.code == "spend_limit")
            #expect(await budget.summary() == ["calls": .int(1), "estimatedUsd": .double(0.0001523)])
        }
    }

    @Test func actualOverspendStopsTheCurrentActionAndRemainsAccountedFor() async throws {
        let budget = capped(0.001)
        let ticket = try await budget.reserve(model: "jev-1.16", payload: empty, image: nil)
        await budget.settle(ticket, usage: .object(["input_tokens": .int(1_000_000)]))
        let stop = try await #require(throws: DecisionError.self) { try await budget.check() }
        #expect(stop.code == "spend_limit")
        #expect(await budget.summary() == ["calls": .int(1), "estimatedUsd": .double(0.042)])
    }

    @Test func preflightCountsUTF8AndScreenshotsWithoutChargingRefusals() async throws {
        let budget = capped(0.001)
        let wide = JSON.object(["goal": .string(String(repeating: "界", count: 4_000))])
        let textStop = try await #require(throws: DecisionError.self) { try await budget.reserve(model: gemini, payload: wide, image: nil) }
        #expect(textStop.code == "spend_limit")
        let imageStop = try await #require(throws: DecisionError.self) { try await budget.reserve(model: gemini, payload: empty, image: Data([0x89, 0x50, 0x4e, 0x47])) }
        #expect(imageStop.code == "spend_limit")
        #expect(await budget.summary() == ["calls": .int(0), "estimatedUsd": .double(0)])
        let ascii = JSON.object(["goal": .string(String(repeating: "x", count: 4_000))])
        let ticket = try await budget.reserve(model: gemini, payload: ascii, image: nil)
        await budget.settle(ticket, usage: .object(["inputTokens": .int(100)]))
        #expect(await budget.summary()["estimatedUsd"] == .double(0.00001))
    }

    @Test func movingAliasesCannotMeetACapOrReportFreeCalls() async throws {
        let limited = capped(1)
        let stop = try await #require(throws: DecisionError.self) { try await limited.reserve(model: "jev-latest", payload: empty, image: nil) }
        #expect(stop.code == "spend_limit")
        #expect(await limited.summary() == ["calls": .int(0), "estimatedUsd": .double(0)])
        let budget = Budget(Options())
        for model in ["jev-latest", jev] {
            let ticket = try await budget.reserve(model: model, payload: empty, image: nil)
            await budget.settle(ticket, usage: .object(["input_tokens": .int(10)]))
        }
        #expect(await budget.summary() == ["calls": .int(2), "estimatedUsd": .null])
    }

    @Test func largeValidUsageCannotOverflowTheLedger() async throws {
        let budget = Budget(Options())
        for _ in 0..<80 {
            let ticket = try await budget.reserve(model: gemini, payload: empty, image: nil)
            await budget.settle(ticket, usage: .object(["input_tokens": .int(9_007_199_254_740_991)]))
        }
        let summary = await budget.summary()
        let cost = try #require(summary["estimatedUsd"]?.double)
        #expect((72_057_594_037.0..<72_057_594_038.0).contains(cost))
    }

    private final class Clock: Sendable {
        private let instant = Mutex(ContinuousClock.now)
        var now: ContinuousClock.Instant { instant.withLock { $0 } }
        func advance(_ amount: Duration) { instant.withLock { $0 += amount } }
    }

    @Test func lateReplyIsChargedButCannotBeUsedAtTheDeadline() async throws {
        let clock = Clock()
        var options = Options()
        options.timeoutMs = 10_000
        let budget = Budget(options, now: { clock.now })
        clock.advance(.milliseconds(500))
        let ticket = try await budget.reserve(model: jev, payload: empty, image: nil)
        #expect(try await budget.remainingMs() == 9_500)
        clock.advance(.microseconds(9_499_999))
        #expect(try await budget.remainingMs() == 1)
        clock.advance(.microseconds(1))
        await budget.settle(ticket, usage: .object(["input_tokens": .int(1_000_000)]))
        let stop = try await #require(throws: DecisionError.self) { try await budget.check() }
        #expect(stop.code == "time_limit")
        let retry = try await #require(throws: DecisionError.self) { try await budget.reserve(model: gemini, payload: empty, image: nil) }
        #expect(retry.code == "time_limit")
        #expect(await budget.summary() == ["calls": .int(1), "estimatedUsd": .double(0.042)])
    }
}
