import Foundation

enum Application {
    typealias Open = @Sendable (Options) async throws -> any Backend
    typealias MakeClient = @Sendable (ModelSpec, ModelSpec?, Budget) throws -> NativeClient

    static func execute(_ options: Options, emit: @escaping @Sendable ([String: JSON]) -> Void) async throws -> Bool {
        try await execute(options, open: open, makeClient: { try NativeClient(model: $0, fallback: $1, budget: $2) }, output: Output(options, emit: emit))
    }

    static func execute(_ options: Options, open: Open, makeClient: MakeClient, output: Output) async throws -> Bool {
        try Task.checkCancellation()
        do {
            switch options.command {
            case "doctor":
                let report = try await Diagnostics.doctor(options)
                output.send("doctor", report)
                return report["ok"] == .bool(true)
            case "inspect":
                var inspection = options
                inspection.visual = "off"
                let (observation, cleanupIssue) = try await withBackend(inspection, open: open) { backend in try await observe(inspection, backend: backend) }
                if let cleanupIssue { throw cleanupIssue }
                var report = Diagnostics.inspect(observation)
                report["backend"] = .string(options.backend)
                output.send("inspect", report)
                return true
            case "run": return try await run(options, open: open, makeClient: makeClient, output: output)
            default: throw DecisionError("invalid_arguments", "Invalid command.", "Check the command and options with --help.")
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw Output.diagnostic(error, backend: options.backend, reason: options.command == "inspect" ? "backend_error" : "run_error")
        }
    }

    private static func open(_ options: Options) async throws -> any Backend {
        switch options.backend {
        case "cua": return try await CuaBackend(options)
        case "agent-desktop": return try await DesktopBackend(options)
        case "agent-browser": return try await ChromiumBackend.open(options)
        case "yab": return try await YabBackend.open(options)
        default: throw DecisionError("invalid_arguments", "Invalid --backend: use cua, agent-desktop, agent-browser or yab")
        }
    }

    private static func withBackend<T: Sendable>(_ options: Options, open: Open, body: (any Backend) async throws -> T) async throws -> (T, DecisionError?) {
        try Task.checkCancellation()
        let driver = try await open(options)
        let backend: any Backend = options.benchmark ? BenchmarkBackend(driver) : driver
        let result: Result<T, any Error>
        do {
            try Task.checkCancellation()
            result = .success(try await body(backend))
        } catch { result = .failure(error) }
        // Closing a tab or restoring the clipboard must not inherit cancellation.
        let cleanup = await Task { try await backend.finish() }.result
        try Task.checkCancellation()
        let value = try result.get()
        if case .failure = cleanup { return (value, DecisionError("backend_error", "Backend cleanup failed.", "Check the target and close any remaining session before retrying.")) }
        return (value, nil)
    }

    private static func observe(_ options: Options, backend: any Backend) async throws -> Observation {
        let seen = try await backend.observe(root: nil, expected: nil)
        try Task.checkCancellation()
        var pin = options.windowID
        if options.backend == "cua", let id = pin, !id.hasPrefix("w-") { pin = "w-" + id }
        guard seen.app == (options.app ?? options.backend), pin == nil || pin == seen.windowID else { throw DecisionError("surface_outside_window", "Observation outside the requested window.") }
        return seen
    }

    private static let budgetStops: Set<String> = ["time_limit", "call_limit", "spend_limit"]

    private static func run(_ options: Options, open: Open, makeClient: MakeClient, output: Output) async throws -> Bool {
        let models = try (options.benchmark ? ["jev", "gemini"] : [options.model]).map(options.config.resolve)
        let fallback = try options.fallbackModel.map(options.config.resolve)
        let started = ContinuousClock.now
        let budget = Budget(options)
        // Resolve credentials for *all* selected providers before opening a target.
        let clients = try models.map { model in Run(model: model.id, client: try makeClient(model, fallback, budget), budget: budget, output: output, backend: options.backend) }
        do {
            try await budget.check()
            typealias Completion = (run: Run, fields: [String: JSON], started: ContinuousClock.Instant, success: Bool)
            let (completion, cleanupIssue) = try await withBackend(options, open: open) { backend -> Completion? in
                try await budget.check()
                let initial = try await observe(options, backend: backend)
                try await budget.check()
                var success = true
                for (index, run) in clients.enumerated() {
                    try Task.checkCancellation()
                    var current = options
                    current.app = initial.app
                    if options.backend != "agent-desktop" { current.windowID = initial.windowID }
                    current.model = run.model
                    current.dryRun = options.dryRun || options.benchmark
                    let start = options.benchmark ? ContinuousClock.now : started
                    let stop: String
                    do {
                        var result = try await Runner.run(current, backend: backend, client: run.client, budget: budget, initial: initial, initialImage: nil, emit: run.turn)
                        try Task.checkCancellation()
                        if result["stop"] == .string("done") && result["verified"] != .bool(true) { result["stop"] = .string("model_done") }
                        guard let reason = result["stop"]?.string else { throw DecisionError("run_error", "The run did not report a result.") }
                        stop = reason
                        let failed = reason != "done" && reason != "preview"
                        // Keep the last success pending so a cleanup error replaces it, never follows it.
                        if !failed && index == clients.count - 1 { return (run, result, start, success) }
                        let issue = failed && options.json ? Output.diagnostic(backend: options.backend, reason: reason) : nil
                        await run.finish("result", fields: result, started: start, issue: issue)
                        if failed { success = false }
                    } catch {
                        stop = try await run.failure(error, started: start, reason: "run_error")
                        success = false
                    }
                    if budgetStops.contains(stop) { break }
                }
                return nil
            }
            // A failed final model or a shared limit already emitted its primary diagnostic.
            guard let completion else { return false }
            if let cleanupIssue {
                _ = try await completion.run.failure(cleanupIssue, started: completion.started, reason: "backend_error")
                return false
            }
            await completion.run.finish("result", fields: completion.fields, started: completion.started, issue: nil)
            return completion.success
        } catch {
            _ = try await clients[0].failure(error, started: started, reason: "backend_error")
            return false
        }
    }

    private struct Run: Sendable {
        let model: String
        let client: NativeClient
        let budget: Budget
        let output: Output
        let backend: String

        func turn(_ fields: [String: JSON]) {
            var record = fields
            record["model"] = .string(model)
            record["actualModel"] = .string(client.actualModel)
            output.send("turn", record)
        }

        func failure(_ error: any Error, started: ContinuousClock.Instant, reason: String) async throws -> String {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            let issue = Output.diagnostic(error, backend: backend, reason: reason)
            let limited = budgetStops.contains(issue.code)
            let stop = limited ? issue.code : reason
            await finish(limited ? "result" : "error", fields: ["stop": .string(stop), "verified": .bool(false)], started: started, issue: issue)
            return stop
        }

        func finish(_ type: String, fields: [String: JSON], started: ContinuousClock.Instant, issue: DecisionError?) async {
            let elapsed = started.duration(to: .now).components
            var record = fields
            record.merge(await client.metrics()) { _, metric in metric }
            record.merge(await budget.summary()) { _, metric in metric }
            record["elapsedMs"] = .int(Int(elapsed.seconds * 1_000 + (elapsed.attoseconds + 500_000_000_000_000) / 1_000_000_000_000_000))
            record["model"] = .string(model)
            record["actualModel"] = .string(client.actualModel)
            if let issue {
                record["code"] = .string(issue.code)
                record["message"] = .string(issue.message)
                record["hint"] = .string(issue.hint)
            }
            output.send(type, record)
        }
    }
}

/// Benchmark runs are sequential and read-only. Cache the capture outcome, not
/// a decision to use it: each provider must independently opt in to an auto retry.
private actor BenchmarkBackend: Backend {
    private let backend: any Backend
    private var initial: Observation?
    private var image: Result<Data, any Error>?

    init(_ backend: any Backend) { self.backend = backend }

    func observe(root: String?, expected: String?) async throws -> Observation {
        guard root == nil, expected == nil else { throw DecisionError("safety_stop", "Benchmark requires the original snapshot.") }
        if let initial { return initial }
        let seen = try await backend.observe(root: nil, expected: nil)
        initial = seen
        return seen
    }

    func execute(_ action: Action) throws -> Delivery { throw DecisionError("safety_stop", "A benchmark cannot execute actions.") }

    func capture(_ observation: Observation) async throws -> Data {
        guard observation.id == initial?.id else { throw DecisionError("safety_stop", "Benchmark requires the original snapshot.") }
        if let image { return try image.get() }
        do {
            let data = try await backend.capture(observation)
            image = .success(data)
            return data
        } catch {
            image = .failure(error)
            throw error
        }
    }

    func close() async { await backend.close() }
    func finish() async throws { try await backend.finish() }
}
