// Runner adapted from vercel-labs/agent-desktop, scripts/jev/run.mjs (Apache-2.0).
// Modified for Swift, execution limits and preview runs. See THIRD-PARTY-NOTICES.txt.

import Foundation

enum Runner {
    static func run(_ options: Options, backend: any Backend, client: any DecisionClient, budget: Budget, initial: Observation, initialImage: Data?, emit: @escaping @Sendable ([String: JSON]) -> Void)
        async throws -> [String: JSON]
    {
        try await budget.check()
        guard (0...3).contains(options.maxRecoveries), (0.7...1).contains(options.minConfidence), (1...40).contains(options.maxSteps), ["off", "auto", "always"].contains(options.visual) else {
            throw DecisionError("invalid_arguments", "Invalid run limits or visual mode.")
        }
        guard options.text.isEmpty || options.visual == "off" else { throw DecisionError("invalid_arguments", "Text input requires --visual off.") }
        let receipts = options.expectSteps + [options.expectText].compactMap { $0 }
        guard !receipts.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
            options.expectSteps.isEmpty || (options.expectText == nil && (options.windowID != nil || options.url != nil))
        else { throw DecisionError("invalid_arguments", "Invalid or unpinned verification expectations.") }

        let privateText = receipts + options.text
        var loop = Loop(
            options: options, backend: backend, client: client, budget: budget, emit: emit, app: options.app ?? options.backend,
            windowID: options.windowID ?? (options.url == nil ? nil : initial.windowID), privateText: privateText, mask: CandidateRedactor(privateText), seen: initial, approval: options.confirmAction)
        return try await loop.run(initialImage: initialImage)
    }
}

private typealias Fields = [String: JSON]

// A run owns its decision history, input queue and one-use approval. Only the provider
// budget and the initial observation can be shared by the two benchmark previews.
private struct Loop {
    let options: Options
    let backend: any Backend
    let client: any DecisionClient
    let budget: Budget
    let emit: @Sendable (Fields) -> Void
    let app: String
    let windowID: String?
    let privateText: [String]
    let mask: CandidateRedactor
    var seen: Observation
    var approval: String?
    var history: [JSON] = []
    var progress = ProgressGuard()
    var goalBaseline: Observation?
    var verifiedSteps = 0
    var textIndex = 0
    var recoveries = 0

    var preview: Bool { options.dryRun || options.benchmark }
    var ordered: Bool { !options.expectSteps.isEmpty }

    mutating func run(initialImage: Data?) async throws -> Fields {
        var image = initialImage
        do {
            while true {
                try await budget.check()
                if let result = try await turn(initialImage: image) { return result }
                image = nil
            }
        } catch let error as DecisionError {
            guard let stop = windowStop(error) else { throw error }
            return result(stop, verified: false)
        }
    }

    mutating func turn(initialImage: Data?) async throws -> Fields? {
        if ordered && !Safety.hasEvidence(seen, app: app, windowID: windowID ?? "") { return result("step_unverified", verified: false) }
        guard seen.app == app, windowID == nil || seen.windowID == windowID else { return result("surface_outside_window", verified: false) }
        if let baseline = goalBaseline, let expected = options.expectText {
            guard comparable(to: baseline, after: seen) else { return result("goal_unverified", verified: false) }
            if Safety.transition(baseline, seen, expected: expected) { return result("done", verified: true) }
        }
        let candidates = Candidates(seen, goal: options.goal, hasText: textIndex < options.text.count, rooted: seen.root != nil, privateText: privateText)
        if candidates.isEmpty {
            if try await recover() { return nil }
            return result("nothing on this screen can be acted on")
        }

        let selection: Selection
        let image: Data?
        switch try await select(candidates, initialImage: initialImage) {
        case .accepted(let choice, let png):
            selection = choice
            image = png
        case .weak(let reason, let response):
            if try await recover() { return nil }
            var refusal = result(reason)
            if let choice = candidates.refusal(response, minimum: options.minConfidence) {
                if choice.control == nil {
                    refusal["operation"] = .string(choice.operation)
                    refusal["confidence"] = .double(choice.confidence)
                } else {
                    refusal["candidate"] = candidate(choice)
                }
            }
            return refusal
        }
        if selection.operation == "BLOCKED" || selection.confidence < options.minConfidence { if try await recover() { return nil } }
        if selection.operation == "DONE" || selection.operation == "BLOCKED" {
            var terminal = try await finish(selection.operation)
            terminal["confidence"] = .double(selection.confidence)
            return terminal
        }
        guard let operation = Operation(rawValue: selection.operation) else { throw DecisionError("invalid_decision", "The model did not select an offered operation.") }
        let value = operation == .typeText && textIndex < options.text.count ? options.text[textIndex] : nil
        let action = Action(operation: operation, control: selection.control, text: value, observationID: seen.id, budget: budget)
        guard !progress.stalled, !progress.repeated(seen, action: action) else { return result("stalled") }
        if let refusal = try await authorize(selection, candidates: candidates, image: image) { return refusal }
        if preview { return ["stop": .string("preview"), "operation": .string(selection.operation), "target": redact(selection.control?.ref), "confidence": .double(selection.confidence)] }
        if operation == .typeText {
            guard let value, validText(value) else { return result("no value was supplied for \(selection.criterion)") }
            textIndex += 1
        }
        return try await perform(action, selection: selection, truncated: candidates.truncated)
    }

    // Recovery always rebuilds the table from a new read. In particular, no risk or
    // delivery failure can return here and cause the action to be retried.
    mutating func recover() async throws -> Bool {
        guard !preview, recoveries < options.maxRecoveries else { return false }
        recoveries += 1
        seen = try await observe(root: seen.root, expected: nil)
        return true
    }

    private enum Proposal {
        case accepted(Selection, Data?)
        case weak(String, JSON)
    }

    private func select(_ candidates: Candidates, initialImage: Data?) async throws -> Proposal {
        let request = candidates.request(history: history)
        var image = options.visual == "always" ? try await capture(initialImage) : nil
        while true {
            try await budget.checkRequest()
            let response = try await client.request(request, image: image, risk: false)
            try await budget.check()
            let retryWithImage = options.visual == "auto" && image == nil
            do {
                let selection = try candidates.decide(response, minimum: options.minConfidence)
                if !retryWithImage || (selection.operation != "BLOCKED" && selection.confidence >= options.minConfidence) { return .accepted(selection, image) }
            } catch let error as DecisionError where error.code == "low_confidence" { if !retryWithImage { return .weak(error.message, response) } }
            image = try await capture(initialImage)
        }
    }

    func capture(_ initialImage: Data?) async throws -> Data {
        guard !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !seen.windowID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecisionError("safety_stop", "Visual assistance requires a bound window.")
        }
        try await budget.checkRequest()
        let data: Data
        if let initialImage { data = initialImage } else { data = try await backend.capture(seen) }
        guard !data.isEmpty else { throw DecisionError("backend_error", "Window capture returned no image.") }
        return data
    }

    func candidate(_ selection: Selection) -> JSON { .object(["operation": .string(selection.operation), "target": .string(selection.criterion), "confidence": .double(selection.confidence)]) }

    mutating func authorize(_ selection: Selection, candidates: Candidates, image: Data?) async throws -> Fields? {
        if let control = selection.control {
            try await budget.checkRequest()
            let response = try await client.request(candidates.risk(selection), image: image, risk: true)
            try await budget.check()
            let answer = response["answers"]["destructive"].object
            guard answer?["type"] == nil || answer?["type"] == .string("noul"), let rating = answer?["noul"]?.double, (0...1).contains(rating) else {
                return result("risk_unverified", verified: false)
            }

            let risk = selection.operation != "DRILL" && Safety.destructive(control) ? 1 : rating
            if risk >= 0.5 {
                let code = Safety.approval(options, observation: seen, selection: selection, history: history)
                if !preview, let code, code == approval {
                    approval = nil
                    return nil
                }
                if !options.confirmOnly {
                    let score = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), risk)
                    var refusal = result("confirm: hard to undo (destructive \(score))")
                    refusal["confirmationCode"] = code.map(JSON.string)
                    refusal["candidate"] = candidate(selection)
                    return refusal
                }
            }
        }
        // A resume may not substitute a benign target, WAIT or WIDEN for the reviewed action.
        return options.confirmOnly ? result("confirmation_mismatch", verified: false) : nil
    }

    func finish(_ operation: String) async throws -> Fields {
        if operation == "BLOCKED" { return result("blocked") }
        if options.confirmOnly { return result("confirmation_mismatch", verified: false) }
        if preview {
            var fields = result("preview")
            fields["operation"] = .string(operation)
            return fields
        }
        guard !ordered, goalBaseline == nil else { return result("goal_unverified", verified: false) }
        guard let expected = options.expectText else { return result("model_done", verified: false) }
        // DONE is only a request for verification. Re-read after model latency.
        let after = try await observe(root: seen.root, expected: expected)
        let verified = goalPresent(expected, after: after)
        return result(verified ? "done" : "goal_unverified", verified: verified, screen: after)
    }

    mutating func perform(_ action: Action, selection: Selection, truncated: Bool) async throws -> Fields? {
        let operation = action.operation
        let mutation = operation != .wait && operation != .drill && operation != .widen
        let verifyStep = ordered && mutation
        let expected = verifyStep ? options.expectSteps[verifiedSteps] : options.expectText
        if mutation, let expected {
            guard Safety.hasEvidence(seen, app: app, windowID: windowID ?? seen.windowID), Safety.presence(of: expected, in: seen) == false else {
                return result(verifyStep ? "step_unverified" : "goal_unverified", verified: false)
            }
            if !ordered { goalBaseline = seen }
        }

        try await budget.check()
        let delivery = try await backend.execute(action)
        // Cua click delivery is resolved by independent evidence. On a write, toggle
        // or scroll, the same wire disposition means the driver's readback failed.
        let failedReadback = options.backend == "cua" && operation != .click && delivery == .unverified
        let ok = delivery == .verified || (delivery == .unverified && !failedReadback)
        var turn: Fields = [
            "step": .int(history.count + 1), "operation": .string(selection.operation), "target": selection.control == nil ? .null : .string(selection.label), "ref": redact(selection.control?.ref),
            "confidence": .double(selection.confidence), "ok": .bool(ok), "delivery": .string(delivery.rawValue), "route": .null, "truncated": .bool(truncated), "changed": .null,
        ]
        if verifyStep { turn["verified"] = .bool(false) }
        guard ok else {
            try await publish(turn)
            return result(delivery == .uncertain ? "delivery_uncertain" : "action_failed", verified: false)
        }
        if !mutation { turn["delivery"] = .string(operation == .wait ? "waited" : "looked") }
        let root: String? =
            switch operation {
            case .drill: action.control?.ref
            case .widen: nil
            default: seen.root
            }
        let uncertain = mutation && delivery == .unverified
        let atLimit = history.count + 1 >= options.maxSteps
        let after: Observation
        do { after = try await observe(root: root, expected: verifyStep || goalBaseline != nil || atLimit ? expected : nil) } catch {
            let reason = windowStop(error)
            if reason != nil { turn["changed"] = .bool(true) }
            try await publish(turn)
            if let reason { return result(reason, verified: false) }
            if error is CancellationError || (error as? DecisionError)?.code == "time_limit" { throw error }
            if verifyStep { return result("step_unverified", verified: false) }
            if uncertain { return result("delivery_uncertain", verified: false) }
            if goalBaseline != nil { return result("goal_unverified", verified: false) }
            throw error
        }
        let observedAt = ContinuousClock.now
        let receipt: Bool
        if let expected, let before = verifyStep ? seen : goalBaseline { receipt = Safety.transition(before, after, expected: expected) } else { receipt = false }
        let advanced = receipt || (mutation && !ordered && Safety.progress(seen, after, action: action))
        let controlVerified = delivery == .verified && (operation == .typeText || operation == .choose || operation == .scroll)
        let changed = operation == .drill || operation == .widen || advanced || controlVerified || Safety.fingerprint(seen) != Safety.fingerprint(after)
        turn["changed"] = .bool(changed)
        if verifyStep || uncertain || advanced { turn["verified"] = .bool(advanced) }
        try await publish(turn)

        if verifyStep {
            guard receipt else { return result("step_unverified", verified: false, screen: after) }
            verifiedSteps += 1
            // A new ordered receipt starts a new progress epoch, even if the controls
            // are unchanged and the next step intentionally uses the same button.
            progress = ProgressGuard()
        }
        if receipt && (!ordered || verifiedSteps == options.expectSteps.count) { return result("done", verified: true, screen: after) }
        if uncertain && !advanced { return result("delivery_uncertain", verified: false, screen: after) }
        if options.confirmOnly || (goalBaseline != nil && !comparable(to: seen, after: after)) { return result("goal_unverified", verified: false, screen: after) }
        if atLimit, goalBaseline == nil, let goal = options.expectText, goalPresent(goal, after: after) { return result("done", verified: true, screen: after) }
        if !verifyStep { progress.record(seen, action: action, after: after, verified: advanced || controlVerified) }
        if progress.stalled { return result("stalled") }
        if atLimit { return result("step_limit", verified: false) }
        // A consumer may block in emit. Do not reuse observation-local refs across a pause.
        seen = after
        if observedAt.duration(to: .now) > .milliseconds(50) { seen = try await observe(root: after.root, expected: nil) }
        return nil
    }

    func observe(root: String?, expected: String?) async throws -> Observation {
        try await budget.check()
        let observation = try await backend.observe(root: root, expected: expected)
        try await budget.check()
        return observation
    }

    mutating func publish(_ turn: Fields) async throws {
        history.append(.object(turn))
        emit(["turn": .object(turn), "screen": screen(seen)])
        try await budget.check()
    }

    func goalPresent(_ expected: String, after: Observation) -> Bool {
        // Both explicit and automatic Cua filters can prove exact presence on a
        // read-only run. Mutations use transition(), which requires complete reads.
        after.root == seen.root && after.surface == seen.surface && Safety.bound(after, app: app, windowID: seen.windowID) && (!after.truncated || options.backend == "cua")
            && Safety.presence(of: expected, in: after) == true
    }

    func comparable(to before: Observation, after: Observation) -> Bool { Safety.hasEvidence(after, app: app, windowID: before.windowID) && after.surface == before.surface }

    func validText(_ text: String) -> Bool {
        if text.isEmpty { return options.backend != "agent-desktop" }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        return options.backend == "agent-desktop" || !text.utf8.contains(where: { $0 < 32 || $0 == 127 })
    }

    func windowStop(_ error: any Error) -> String? {
        guard windowID != nil, let error = error as? DecisionError else { return nil }
        switch error.code {
        case "window_closed", "surface_outside_window", "root_outside_window": return error.code
        default: return nil
        }
    }

    func redact(_ value: String?) -> JSON {
        guard let value else { return .null }
        return .string(mask(value))
    }

    func screen(_ observation: Observation) -> JSON {
        .object([
            "app": redact(observation.app), "window": redact(observation.window), "window_id": redact(observation.windowID), "surface": .string(observation.surface), "root": redact(observation.root),
        ])
    }

    func result(_ stop: String, verified: Bool? = nil, screen observation: Observation? = nil) -> Fields {
        var fields: Fields = ["stop": .string(stop), "screen": screen(observation ?? seen)]
        fields["verified"] = verified.map(JSON.bool)
        return fields
    }
}
