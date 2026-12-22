import Foundation

/// Project the wire format here, not in the drivers. New fields on an internal
/// decision, screen or provider response must never become public by default.
struct Output: Sendable {
    private let command: String
    private let privateValues: [String]
    private let emit: @Sendable ([String: JSON]) -> Void

    init(_ options: Options, environment: [String: String] = ProcessInfo.processInfo.environment, emit: @escaping @Sendable ([String: JSON]) -> Void) {
        command = options.command
        self.emit = emit
        privateValues = Self.privateValues(options, environment: environment).sorted { $0.utf8.count > $1.utf8.count }
    }

    // Approval and presentation must agree about which targets a caller can review.
    static func privateValues(_ options: Options, environment: [String: String] = ProcessInfo.processInfo.environment) -> Set<String> {
        var values = Set(options.text)
        values.formUnion(options.select)
        values.formUnion(options.expectSteps)
        values.insert(options.goal)
        if let text = options.expectText { values.insert(text) }
        if let query = options.query { values.insert(query) }
        if let url = options.url { values.insert(url) }
        for (name, value) in environment where Credentials.isValidKey(name) { values.insert(value) }
        values.remove("")
        return values
    }

    func send(_ type: String, _ fields: [String: JSON]) { emit(Self.project(command, type, fields, redacting: privateValues)) }

    static func event(_ command: String, _ type: String, _ fields: [String: JSON]) -> [String: JSON] { project(command, type, fields, redacting: []) }

    private static let counts: Set<String> = [
        "input_tokens", "output_tokens", "total_tokens", "prompt_tokens", "completion_tokens", "inputTokens", "outputTokens", "totalTokens", "inputTokenCount", "outputTokenCount", "promptTokenCount",
        "candidatesTokenCount", "totalTokenCount",
    ]

    private static func usage(_ value: JSON) -> JSON {
        guard let fields = value.object else { return .null }
        return .object(
            fields.filter { key, value in
                guard counts.contains(key), let count = value.double else { return false }
                return count >= 0 && count <= 9_007_199_254_740_991 && count.rounded() == count
            })
    }

    private static func project(_ command: String, _ type: String, _ fields: [String: JSON], redacting privateValues: [String]) -> [String: JSON] {
        func scalars(_ source: [String: JSON], _ keys: [String]) -> [String: JSON] {
            var result: [String: JSON] = [:]
            for key in keys {
                guard let value = source[key] else { continue }
                switch value {
                case .array, .object: continue
                case .double(let number) where !number.isFinite: continue
                case .string(var text) where ["target", "ref", "route", "window", "window_id", "app", "root", "name"].contains(key) || (key == "stop" && text.contains(" ")):
                    for input in privateValues where text.contains(input) { text = text.replacingOccurrences(of: input, with: "[redacted]") }
                    result[key] = .string(text)
                default: result[key] = value
                }
            }
            return result
        }

        var out: [String: JSON] = ["schemaVersion": .int(1), "command": .string(command), "type": .string(type)]
        func include(_ keys: [String]) { out.merge(scalars(fields, keys)) { current, _ in current } }
        switch type {
        case "help", "version": include([type])
        case "auth": include(["action", "provider", "keyEnv", "ok", "configured"])
        case "inspect":
            include(["backend", "windowId", "truncated"])
            if let controls = fields["controls"]?.array {
                out["controls"] = .array(
                    controls.compactMap { control in
                        guard let item = control.object else { return nil }
                        var summary = scalars(item, ["role", "name", "ordinal"])
                        summary["actions"] = .array(item["actions"]?.array?.filter { $0.string != nil } ?? [])
                        return .object(summary)
                    })
            }
        case "doctor":
            include(["ok"])
            if let checks = fields["checks"]?.array {
                out["checks"] = .array(
                    checks.compactMap { check in
                        guard let item = check.object else { return nil }
                        return .object(
                            scalars(item, ["backend", "model", "keyEnv", "ok", "version", "hint", "accessibility", "screenRecording", "stateRootPrivacy", "running", "serving", "browserReady"]))
                    })
            }
        case "turn", "result", "error":
            include(["model", "actualModel"])
            if let screen = fields["screen"]?.object {
                out["screen"] = .object(scalars(screen, ["app", "window", "window_id", "surface", "root"]))
            } else if fields["screen"] == .null {
                out["screen"] = .null
            }
            if type == "turn" {
                if let turn = fields["turn"]?.object {
                    out["turn"] = .object(scalars(turn, ["operation", "target", "confidence", "step", "ref", "ok", "delivery", "route", "truncated", "changed", "verified"]))
                }
            } else {
                include(["operation", "target", "confidence", "stop", "verified", "elapsedMs", "calls", "estimatedUsd", "visualRequests", "fallbacks"])
                if fields["code"]?.string != nil { include(["code", "message", "hint"]) }
                if let usage = fields["usage"]?.array { out["usage"] = .array(usage.map(Self.usage)) }
                if let candidate = fields["candidate"]?.object {
                    let summary = scalars(candidate, ["operation", "target", "confidence"])
                    out["candidate"] = .object(summary)
                    if let target = summary["target"]?.string, target == candidate["target"]?.string { include(["confirmationCode"]) }
                }
            }
        default: break
        }
        return out
    }

    static func diagnostic(_ error: (any Error)? = nil, backend: String, reason: String) -> DecisionError {
        let known = ["cua", "agent-desktop", "agent-browser", "yab"].contains(backend)
        let doctor = known ? "doctor --backend \(backend)" : "doctor"
        let problem = error as? DecisionError
        var code = problem?.code ?? reason
        if code.hasSuffix(" action budget") { code = "step_limit" }
        if code.hasSuffix(" model call budget") { code = "call_limit" }
        switch code {
        case "time_limit": return DecisionError(code, "Run reached --timeout-ms.", "Check the target state and review the deadline before retrying.")
        case "call_limit": return DecisionError(code, "Run reached --max-calls.", "Narrow the goal. Risk checks and visual retries also count.")
        case "step_limit": return DecisionError(code, "Run reached --max-steps.", "Check completed actions before planning the remaining steps.")
        case "spend_limit": return DecisionError(code, "Cannot proceed within --max-usd.", "Use a model with known pricing and review the estimated spend.")
        case "model_done", "goal_unverified", "step_unverified":
            return DecisionError(code, "Completion could not be verified.", "Inspect the target before retrying. Use --expect-text or ordered --expect-step receipts.")
        case "delivery_uncertain", "action_failed": return DecisionError(code, "Action delivery could not be confirmed.", "Check the target for changes before repeating the action.")
        case "risk_unverified", "blocked", "stalled", "window_closed", "surface_outside_window", "root_outside_window", "POLICY_DENIED", "confirmation_mismatch", "low_confidence", "safety_stop":
            return safetyStop
        case "invalid_decision": return DecisionError("provider_error", "The provider failed to return a usable decision.", "Check model access, provider status and quota before retrying.")
        case "driver_unavailable": return DecisionError("backend_error", "Could not start the selected backend.", "Check the executable on PATH with computer-decisions \(doctor).")
        case "driver_timeout", "driver_io_error":
            return DecisionError("transport_error", "Communication with the backend failed.", "Run computer-decisions \(doctor) to check the driver and connection.")
        case "driver_size_limit", "backend_error":
            if let problem, problem.code == "backend_error" { return problem }
            return DecisionError("backend_error", "The backend could not complete the request.", "Check the target and run computer-decisions \(doctor).")
        default: break
        }
        if code.hasPrefix("confirm: hard to undo") {
            return DecisionError("safety_stop", "The proposed action may be hard to undo.", "Review the target and action. Use --confirm-action only if a code was issued and you approve that action.")
        }
        if ["confirm:", "abstain:", "nothing on this screen", "stopped after "].contains(where: code.hasPrefix) { return safetyStop }
        if code.hasPrefix("no value was supplied") { return DecisionError("invalid_arguments", "Missing text for the selected control.", "Provide a nonsecret --text value or use --text-stdin.") }
        // Only DecisionError carries CLI-owned diagnostic text. Never use an
        // underlying error's description, localized text or attached details.
        return problem ?? DecisionError("run_error", "The command could not be completed.")
    }

    private static let safetyStop = DecisionError("safety_stop", "The next action could not be taken safely.", "Inspect the target and narrow the goal before retrying.")
}
