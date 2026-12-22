import ArgumentParser
import Foundation

struct Options: Sendable {
    var command = "run"
    var app: String?
    var url: String?
    var windowID: String?
    var backend = "cua"
    var query: String?
    var goal = ""
    var model = "jev"
    var fallbackModel: String?
    var visual = "off"
    var select: [String] = []
    var text: [String] = []
    var allowYab = false
    var dryRun = false
    var benchmark = false
    var confirmOnly = false
    var json = false
    var confirmAction: String?
    var expectText: String?
    var expectSteps: [String] = []
    var maxSteps = 10
    var maxCalls = Configuration.maxCalls
    var maxRecoveries = 1
    var timeoutMs = 120_000
    var maxUSD: Double?
    var minConfidence = 0.7
    var config = Configuration()
    var explicitBackend = false

    // Only global options can precede a command. In `--app Finder inspect`, inspect is the goal.
    static func commandIndex(_ argv: [String]) -> Int {
        var index = 0
        while index < argv.count {
            let token = argv[index]
            if token == "--config" { index += 2 } else if token == "--json" || token == "--no-config" || token.hasPrefix("--config=") { index += 1 } else { break }
        }
        return index
    }

    static func validateSyntax(_ argv: [String]) throws { _ = try Arguments.parse(argv) }

    static func parse(_ argv: [String]) throws -> Options {
        try parse(argv, environmentModel: ProcessInfo.processInfo.environment["COMPUTER_DECISIONS_MODEL"]) { try FileHandle.standardInput.readToEnd() ?? Data() }
    }

    static func parse(_ argv: [String], environmentModel: String?, readStdin: () throws -> Data) throws -> Options {
        let input = try Arguments.parse(argv)
        let flags = input.common
        if flags.config != nil && flags.noConfig { throw usage("Cannot combine --config with --no-config") }
        if let path = flags.config, blank(path) { throw usage("--config requires a path") }

        var options = Options()
        options.command = input.command
        options.json = flags.json
        options.explicitBackend = flags.backend != nil
        if input.command == "run" {
            options.goal = flags.positionals.joined(separator: " ").trimmingCharacters(in: whitespace)
            if options.goal.isEmpty { throw usage("A run goal is required.") }
        }
        let config = try Configuration.load(path: flags.config, disabled: flags.noConfig, app: input.target?.app)
        options.config = config
        options.minConfidence = config.minConfidence
        if let inference = input.inference {
            options.visual = inference.visual ?? config.defaults["visual"] ?? options.visual
            guard ["off", "auto", "always"].contains(options.visual) else { throw usage("Invalid --visual: use off, auto or always") }
            options.model = inference.model ?? environmentModel ?? config.defaults["model"] ?? options.model
        }
        if let target = input.target {
            try options.route(target, backend: flags.backend)
        } else {
            // Doctor checks every backend unless narrowed on this invocation, never by a file setting.
            if let backend = flags.backend {
                guard ["cua", "agent-desktop", "agent-browser", "yab"].contains(backend) else { throw usage("Invalid --backend: use cua, agent-desktop, agent-browser or yab") }
                options.backend = backend
            }
            _ = try config.resolve(options.model)
        }
        if let run = input.run { try options.configureRun(run, explicitModel: input.inference?.model != nil, readStdin: readStdin) }
        return options
    }

    private mutating func route(_ target: Target, backend requested: String?) throws {
        app = target.app
        url = target.url
        windowID = target.windowID
        select = target.select
        query = target.query
        allowYab = target.allowYab
        guard (app == nil) != (url == nil) else { throw usage("Specify exactly one of --app or --url") }
        if let url {
            backend = requested ?? config.defaults["browser-backend"] ?? "agent-browser"
            guard backend == "agent-browser" || backend == "yab" else { throw usage("Invalid --backend for --url: use agent-browser or yab") }
            if windowID != nil { throw usage("--window-id is only valid with --app") }
            guard url.firstMatch(of: #/^(?i:https?)://[^/\\\s]/#) != nil, !hasControl(url) else { throw usage("--url requires an absolute HTTP(S) URL") }
            if url.firstMatch(of: #/^(?i:https?)://[^/?#]*@/#) != nil { throw usage("--url cannot contain credentials") }
            guard (try? BrowserBackend.origin(url)) != nil else { throw usage("Browser requires an HTTP(S) URL without credentials") }
            if !select.allSatisfy(singleLine) { throw usage("--select requires nonblank single-line text") }
            if backend == "yab" && !allowYab { throw usage("--backend yab requires --allow-yab to open a signed-in browser tab") }
        } else if let app {
            if blank(app) { throw usage("--app requires a name") }
            backend = requested ?? config.defaults["backend"] ?? backend
            guard backend == "cua" || backend == "agent-desktop" else { throw usage("Invalid --backend for --app: use cua or agent-desktop") }
            if !select.isEmpty { throw usage("--select requires --url") }
            if backend == "agent-desktop" && !DesktopSnapshot.validScope(app) { throw usage("Invalid agent-desktop --app") }
            if let windowID {
                if blank(windowID) { throw usage("--window-id requires a nonblank ID") }
                if backend == "cua" && windowID.wholeMatch(of: /(?:w-)?[0-9]+/) == nil { throw usage("Invalid Cua --window-id: use 123 or w-123") }
                if backend == "agent-desktop" && !DesktopSnapshot.validScope(windowID) { throw usage("Invalid agent-desktop --window-id") }
            }
        }
        if allowYab && backend != "yab" { throw usage("--allow-yab requires --backend yab") }
        if let query {
            if backend != "cua" { throw usage("--query requires --backend cua") }
            if !singleLine(query) { throw usage("--query requires nonblank single-line text") }
        }
    }

    private mutating func configureRun(_ run: RunFlags, explicitModel: Bool, readStdin: () throws -> Data) throws {
        let hasText = run.textStdin || !run.text.isEmpty
        if query != nil && hasText { throw usage("Cua --text or --text-stdin cannot be combined with --query") }
        try configureLimits(run)
        dryRun = run.dryRun
        benchmark = run.benchmark
        fallbackModel = run.fallbackModel
        if benchmark && dryRun { throw usage("Cannot combine --benchmark with --dry-run") }
        if benchmark && explicitModel { throw usage("--benchmark selects both models; omit --model") }
        if benchmark && fallbackModel != nil { throw usage("Cannot combine --benchmark with --fallback-model") }

        confirmOnly = run.confirmOnly
        confirmAction = run.confirmAction
        if confirmOnly && confirmAction == nil { throw usage("--confirm-only requires --confirm-action") }
        if let confirmAction {
            if dryRun || benchmark { throw usage("--confirm-action cannot be used in previews") }
            if backend == "agent-desktop" && windowID == nil { throw usage("--confirm-action requires --window-id") }
            if confirmAction.wholeMatch(of: /[0-9a-f]{64}/) == nil { throw usage("Invalid --confirm-action code") }
        }
        expectText = run.expectText
        expectSteps = run.expectStep
        if !expectSteps.isEmpty {
            if expectText != nil { throw usage("Cannot combine --expect-step with --expect-text") }
            if app != nil && windowID == nil { throw usage("--expect-step requires --window-id") }
            if expectSteps.contains(where: blank) { throw usage("--expect-step requires nonblank text") }
        }
        if let expectText, blank(expectText) { throw usage("--expect-text requires nonblank text") }

        if benchmark {
            _ = try config.resolve("jev")
            _ = try config.resolve("gemini")
        } else {
            let primary = try config.resolve(model)
            if let fallbackModel, try config.resolve(fallbackModel).id == primary.id { throw usage("--fallback-model must differ from the primary model") }
        }
        if run.textStdin && !run.text.isEmpty { throw usage("Cannot combine --text-stdin with --text") }
        if hasText && visual != "off" { throw usage("Text input requires --visual off") }
        text = run.text
        if run.textStdin {
            var data: Data
            do { data = try readStdin() } catch { throw usage("Could not read --text-stdin") }
            if data.isEmpty { throw usage("--text-stdin requires a value") }
            if data.last == 10 {
                data.removeLast()
                if data.last == 13 { data.removeLast() }
            }
            text = [String(decoding: data, as: UTF8.self)]
        }
        if backend != "agent-desktop" && text.contains(where: { hasControl($0) || (!$0.isEmpty && blank($0)) }) { throw usage("Use single-line --text or an empty string to clear") }
    }

    private mutating func configureLimits(_ run: RunFlags) throws {
        let defaults = config.defaults
        func integer(_ key: String, _ flag: String?, _ fallback: Int, _ range: ClosedRange<Int>) throws -> Int {
            guard let raw = flag ?? defaults[key] else { return fallback }
            guard raw.wholeMatch(of: /[0-9]+/) != nil, let value = Int(raw), range.contains(value) else {
                throw usage("Invalid --\(key): use an integer from \(range.lowerBound) to \(range.upperBound)")
            }
            return value
        }
        maxSteps = try integer("max-steps", run.maxSteps, maxSteps, 1...Configuration.maxSteps)
        maxCalls = try integer("max-calls", run.maxCalls, maxCalls, 1...Configuration.maxCalls)
        timeoutMs = try integer("timeout-ms", run.timeoutMs, timeoutMs, 1...Configuration.maxTimeoutMs)
        maxRecoveries = try integer("max-recoveries", run.maxRecoveries, maxRecoveries, 0...Configuration.maxRecoveries)
        if let raw = run.maxUSD ?? defaults["max-usd"] {
            // TOML accepts exponents; command-line amounts must be plain decimals.
            guard run.maxUSD == nil || raw.wholeMatch(of: /(?:[0-9]+|[0-9]*\.[0-9]+)/) != nil, let amount = Double(raw), amount.isFinite, amount > 0 else {
                throw usage("Invalid --max-usd: use a positive decimal amount")
            }
            maxUSD = amount
        }
    }
}

private let whitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
private func blank(_ value: String) -> Bool { value.trimmingCharacters(in: whitespace).isEmpty }
private func singleLine(_ value: String) -> Bool { !blank(value) && !value.utf8.contains { $0 == 9 || $0 == 10 || $0 == 13 } }
private func hasControl(_ value: String) -> Bool { value.utf8.contains { $0 < 32 || $0 == 127 } }
private func usage(_ message: String) -> DecisionError { DecisionError("invalid_arguments", message, "Check the command and options with --help.") }

private struct Common: ParsableArguments {
    @Flag(name: [.short, .long]) var help = false
    @Flag var version = false
    @Flag var json = false
    @Option var config: String?
    @Flag var noConfig = false
    @Option var backend: String?
    @Argument var positionals: [String] = []
}

private struct Target: ParsableArguments {
    @Option var app: String?
    @Option var url: String?
    @Flag var allowYab = false
    @Option var select: [String] = []
    @Option(name: .customLong("window-id")) var windowID: String?
    @Option var query: String?
}

private struct Inference: ParsableArguments {
    @Option var model: String?
    @Option var visual: String?
}

private struct RunFlags: ParsableArguments {
    @Option var fallbackModel: String?
    @Option var maxSteps: String?
    @Option var maxCalls: String?
    @Option var timeoutMs: String?
    @Option(name: .customLong("max-usd")) var maxUSD: String?
    @Option var maxRecoveries: String?
    @Option var confirmAction: String?
    @Flag var confirmOnly = false
    @Option var text: [String] = []
    @Flag var textStdin = false
    @Option var expectText: String?
    @Option var expectStep: [String] = []
    @Flag var dryRun = false
    @Flag var benchmark = false
}

private struct RunArguments: ParsableArguments {
    @OptionGroup var common: Common
    @OptionGroup var target: Target
    @OptionGroup var inference: Inference
    @OptionGroup var run: RunFlags
}

private struct InspectArguments: ParsableArguments {
    @OptionGroup var common: Common
    @OptionGroup var target: Target
}

private struct DoctorArguments: ParsableArguments {
    @OptionGroup var common: Common
    @OptionGroup var inference: Inference
}

private struct Arguments {
    let command: String
    let common: Common
    var target: Target?
    var inference: Inference?
    var run: RunFlags?

    static func parse(_ argv: [String]) throws -> Arguments {
        let index = Options.commandIndex(argv)
        let first = index < argv.count ? argv[index] : nil
        let explicit = first == "run" || first == "inspect" || first == "doctor"
        var args: [String] = []
        args.reserveCapacity(argv.count)
        var seen: Set<Substring> = []
        for (offset, token) in argv.enumerated() {
            if offset == index && explicit { continue }
            if token == "--" {
                args.append(contentsOf: argv[offset...])
                break
            }
            if token.hasPrefix("-") && token != "-" {
                guard token.hasPrefix("--") || token == "-h" else { throw usage("Invalid arguments. See --help.") }
                let name: Substring = token == "-h" ? "--help" : token.prefix(while: { $0 != "=" })
                if name != "--text" && name != "--select" && name != "--expect-step" && !seen.insert(name).inserted { throw usage("Specify each non-repeatable option only once") }
                // ArgumentParser treats --name= as --name. Preserve an explicit empty value
                // without consuming the next token or turning --allow-yab= into consent.
                if token.last == "=", token.dropLast() == name {
                    switch name {
                    case "--", "--help", "--version", "--json", "--no-config", "--allow-yab", "--confirm-only", "--text-stdin", "--dry-run", "--benchmark":
                        throw usage("Invalid arguments. See --help.")
                    default:
                        args.append(String(name))
                        args.append("")
                        continue
                    }
                }
            }
            args.append(token)
        }

        let result: Arguments
        do {
            switch first {
            case "inspect":
                let flags = try InspectArguments.parse(args)
                result = Arguments(command: "inspect", common: flags.common, target: flags.target)
            case "doctor":
                let flags = try DoctorArguments.parse(args)
                result = Arguments(command: "doctor", common: flags.common, inference: flags.inference)
            default:
                let flags = try RunArguments.parse(args)
                result = Arguments(command: "run", common: flags.common, target: flags.target, inference: flags.inference, run: flags.run)
            }
        } catch {
            // Parser diagnostics can quote arbitrary option names, input values and positionals.
            throw usage("Invalid arguments. See --help.")
        }
        if result.command != "run" && !result.common.positionals.isEmpty { throw usage("\(result.command) does not accept positional arguments") }
        if result.command == "run", let first, first != "run", !first.isEmpty, !first.hasPrefix("-") {
            if result.target?.app == nil && result.target?.url == nil { throw usage("Specify exactly one of --app or --url") }
            throw usage("Unknown command. Use run, inspect, doctor, auth or mcp.")
        }
        return result
    }
}
