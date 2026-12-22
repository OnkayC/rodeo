import Foundation

// One ledger and one monotonic deadline for every provider attempt in a command.
actor Budget {
    private struct Reservation {
        let rate: Int128
        let nanos: Int128
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private let deadline: ContinuousClock.Instant
    private let maxCalls: Int
    private let maxUSD: Double?
    private var calls = 0
    // Up to 80 provider-reported safe integer counts at 100 nanodollars/token can exceed Int64.
    private var nanos: Int128 = 0
    private var unpriced = false
    private var pending: [Int: Reservation] = [:]

    init(_ options: Options, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        deadline = now() + .milliseconds(options.timeoutMs)
        maxCalls = options.maxCalls
        maxUSD = options.maxUSD
    }

    func check() throws { _ = try remaining() }

    func remainingMs() throws -> Int {
        let duration = try remaining()
        // A positive sub-millisecond timeout must not become an unlimited timeout.
        return Int((duration / Duration.milliseconds(1)).rounded(.up))
    }

    private func remaining() throws -> Duration {
        try Task.checkCancellation()
        let duration = now().duration(to: deadline)
        guard duration > .zero else { throw DecisionError("time_limit", "Run reached --timeout-ms.", "Check the target state and review the deadline before retrying.") }
        try checkSpend(nanos)
        return duration
    }

    private static let spendLimit = DecisionError("spend_limit", "Cannot proceed within --max-usd.", "Use a model with known pricing and review the estimated spend.")

    private func checkSpend(_ total: Int128) throws { if let maxUSD, Self.usd(total) > maxUSD { throw Self.spendLimit } }

    private static func usd(_ nanos: Int128) -> Double { Double(nanos) / 1_000_000_000 }

    private static func rate(_ model: String) -> Int128? {
        // Nanodollars per input token. Moving aliases have no guaranteed price.
        switch model {
        case "jev-1.16", "jev-1.16.0": 42
        case "gemini-decision-2": 100
        default: nil
        }
    }

    func checkRequest() throws {
        try check()
        // Exhausting the call count must not prevent acting on the last valid reply.
        guard calls < maxCalls else { throw DecisionError("call_limit", "Run reached --max-calls.", "Narrow the goal. Risk checks and visual retries also count.") }
    }

    func reserve(model: String, payload: JSON, image: Data?) throws -> Int {
        try checkRequest()
        let ticket = calls + 1
        if let rate = Self.rate(model) {
            // One token per UTF-8 byte plus framing and a fixed allowance independent of PNG compression.
            let tokens = try payload.encoded().count + 512 + (image == nil ? 0 : 32_768)
            let estimate = rate * Int128(tokens)
            try checkSpend(nanos + estimate)
            pending[ticket] = Reservation(rate: rate, nanos: estimate)
            nanos += estimate
        } else {
            guard maxUSD == nil else { throw Self.spendLimit }
            unpriced = true
        }
        calls = ticket
        return ticket
    }

    // Settle once, even on a late reply. The caller checks the deadline and spend before using it.
    func settle(_ ticket: Int, usage: JSON?) {
        guard let reservation = pending.removeValue(forKey: ticket), let usage, let tokens = Self.inputTokens(usage) else { return }
        nanos += reservation.rate * tokens - reservation.nanos
    }

    private static func inputTokens(_ usage: JSON) -> Int128? {
        for field in ["input_tokens", "inputTokens", "promptTokenCount", "inputTokenCount", "prompt_tokens"] {
            let count = usage[field]
            if count == .null { continue }
            guard let value = count.double, value > 0, value <= 9_007_199_254_740_991 else { return nil }
            return Int128(exactly: value)
        }
        return nil
    }

    func summary() -> [String: JSON] { ["calls": .int(calls), "estimatedUsd": unpriced ? .null : .double(Self.usd(nanos))] }
}
