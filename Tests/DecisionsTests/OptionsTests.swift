import Foundation
import Testing

@testable import Decisions

struct OptionsTests {
    private let app = ["--app", "Fixture"]
    private let page = ["--url", "https://example.test/catalog"]
    private let approval = ["--confirm-action", String(repeating: "a", count: 64)]

    private func parse(_ args: [String], model: String? = nil, stdin: String? = nil) throws -> Options {
        try Options.parse(args, environmentModel: model) {
            guard let stdin else {
                Issue.record("Read stdin before validating the command")
                return Data()
            }
            return Data(stdin.utf8)
        }
    }

    private func reject(_ args: [String], _ reason: String, code: String = "invalid_arguments", stdin: String? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws {
        do {
            _ = try parse(args, stdin: stdin)
            Issue.record("Expected rejection: \(reason)", sourceLocation: sourceLocation)
        } catch let error as DecisionError {
            #expect(error.code == code, sourceLocation: sourceLocation)
            #expect(error.message.contains(reason), sourceLocation: sourceLocation)
            #expect(!error.hint.isEmpty, sourceLocation: sourceLocation)
            #expect(!(error.message + error.hint).contains("private-marker"), sourceLocation: sourceLocation)
        }
    }

    private func rejectRun(_ args: [String], _ reason: String, code: String = "invalid_arguments", sourceLocation: SourceLocation = #_sourceLocation) throws {
        try reject(["--no-config"] + args + ["Find a desk"], reason, code: code, sourceLocation: sourceLocation)
    }

    @Test func commandNamesRemainDataAfterTargetingStarts() throws {
        for word in ["inspect", "doctor", "run", "auth", "mcp"] {
            let options = try parse(["--no-config", "--app", "Finder", word, "--json"])
            #expect(options.command == "run")
            #expect(options.goal == word)
            #expect(options.json)
        }
        let explicit = try parse(["--json", "--no-config", "run", "  Find", "--app=Fixture", "a", "--dry-run", "desk  "])
        #expect(explicit.goal == "Find a desk")
        #expect(explicit.dryRun && explicit.json)
        #expect(explicit.app == "Fixture")
        try reject(["--no-config", "private-marker", "--app", "Finder"], "Unknown command")
        try reject(["run", "--no-config", "--app=Fixture", "  "], "goal is required")
    }

    @Test func terminatorAndInlineValuesCannotSetFlags() throws {
        let options = try parse(["run", "--no-config", "--app=Fixture", "--text=--allow-yab", "Go", "--text=", "--", "--json", "--text-stdin", "--app=Other", "--help", "--", "--json"])
        #expect(options.goal == "Go --json --text-stdin --app=Other --help -- --json")
        #expect(options.app == "Fixture")
        #expect(!options.json && !options.allowYab)
        #expect(options.text == ["--allow-yab", ""])
        let empty = try parse(["--no-config", "--app=Fixture", "--text=", "Clear", "--text==", "--", "--text="])
        #expect(empty.goal == "Clear --text=")
        #expect(empty.text == ["", "="])
        try rejectRun(page + ["--backend=yab", "--allow-yab="], "Invalid arguments")
        try reject(["--no-config", "inspect", "--app=Fixture", "--", "--json"], "does not accept positional")
    }

    @Test func syntaxCheckingSkipsConfigAndStdinButEnforcesCommandVocabulary() throws {
        try Options.validateSyntax(["--config", "private-marker", "inspect", "--help"])
        try Options.validateSyntax(["run", "-h", "--text-stdin", "--json"])
        try Options.validateSyntax(["doctor", "--version"])
        #expect(throws: DecisionError.self) { try Options.validateSyntax(["inspect", "--help", "--visual", "auto"]) }
        #expect(throws: DecisionError.self) { try Options.validateSyntax(["--help", "-h"]) }
        try reject(["--no-config", "doctor", "--app", "private-marker"], "Invalid arguments")
        try reject(["--no-config", "inspect", "--app=Fixture", "--text", "private-marker"], "Invalid arguments")
        try reject(["--no-config", "inspect", "--app=Fixture", "private-marker"], "does not accept positional")
        try reject(["--no-config", "inspect", "--app=Fixture", "--app", "private-marker"], "only once")
        try reject(["--no-config", "run", "--app=Fixture", "--private-marker=hidden", "Save"], "Invalid arguments")
        try reject(["--no-config", "doctor", "--backend=private-marker"], "Invalid --backend")
        try reject(["--no-config", "--config=private-marker", "doctor"], "Cannot combine")
        try reject(["doctor", "--config="], "requires a path")
        try reject(["--no-config", "--json", "doctor", "--json"], "only once")
    }

    @Test func exclusiveTargetsAndBackendConstraints() throws {
        try rejectRun([], "exactly one")
        try rejectRun(app + page, "exactly one")
        try rejectRun(["--app", "  "], "requires a name")
        try rejectRun(app + ["--backend", "agent-browser"], "Invalid --backend for --app")
        try rejectRun(app + ["--backend=yab", "--allow-yab"], "Invalid --backend for --app")
        try rejectRun(page + ["--backend=cua"], "Invalid --backend for --url")
        try rejectRun(page + ["--backend=agent-desktop"], "Invalid --backend for --url")
        try rejectRun(page + ["--window-id", "w-42"], "--window-id")
        try rejectRun(app + ["--window-id= "], "nonblank ID")
        try rejectRun(app + ["--window-id=w-private-marker"], "Invalid Cua")
        try rejectRun(app + ["--select", "Desk"], "--select requires --url")
        try rejectRun(page + ["--select", "Desk", "--select", " "], "--select requires nonblank")
        try rejectRun(page + ["--select=Oak\r\nPine"], "--select requires nonblank")
        try rejectRun(page + ["--query=Desk"], "--query requires --backend cua")
        try rejectRun(app + ["--backend=agent-desktop", "--query=Desk"], "--query requires --backend cua")
        try rejectRun(app + ["--query=Desk\tShelf"], "--query requires nonblank")
        let scoped = try parse(["--no-config", "inspect"] + app + ["--window-id=w-42", "--query=Desk"])
        #expect(scoped.backend == "cua")
        #expect(scoped.windowID == "w-42")
        #expect(scoped.query == "Desk")
    }

    @Test func browserURLsAndConsentAreCheckedEvenForPreviews() throws {
        for url in ["file:///private-marker", "https://", "https:///private-marker", "https://\\private-marker", "https://example.test/\nprivate-marker"] { try rejectRun(["--url", url], "HTTP(S)") }
        for url in ["https://private-marker@example.test", "http://:private-marker@example.test", "https://@example.test"] { try rejectRun(["--url", url], "credentials") }
        try rejectRun(page + ["--allow-yab"], "requires --backend yab")
        try rejectRun(page + ["--backend=yab", "--dry-run"], "requires --allow-yab")
        try rejectRun(page + ["--backend=yab", "--benchmark"], "requires --allow-yab")
        for backend in ["agent-browser", "yab"] {
            let consent = backend == "yab" ? ["--backend=yab", "--allow-yab"] : []
            let target = ["--no-config"] + page + consent
            let options = try parse(target + ["--select=Oak", "Save", "--expect-step", "Saved", "--select", "Pine", "--expect-step=Sent"])
            #expect(options.backend == backend)
            #expect(options.select == ["Oak", "Pine"])
            #expect(options.expectSteps == ["Saved", "Sent"])
            #expect(options.windowID == nil)
        }
    }

    @Test func strictBoundedLimitsAndCuaConfirmation() throws {
        for flag in [
            "--max-steps=0", "--max-steps=41", "--max-steps=1e1", "--max-calls=0", "--max-calls=81", "--max-calls=1.5", "--timeout-ms=0", "--timeout-ms=2147483648", "--max-recoveries= ",
            "--max-recoveries=4", "--max-usd=0", "--max-usd=Infinity", "--max-usd=0x1", "--max-usd=1e-3", "--max-usd=1.",
        ] { try rejectRun(page + [flag], "Invalid " + flag.prefix(while: { $0 != "=" })) }
        try rejectRun(page + ["--max-calls", "1", "--max-calls=2"], "only once")
        let options = try parse(["--no-config"] + app + approval + ["Save", "--max-calls=1", "--max-recoveries=0", "--timeout-ms=2147483647", "--max-usd=.01", "--max-steps=40", "--confirm-only"])
        #expect(options.confirmOnly)
        #expect(options.confirmAction == approval[1])
        #expect(options.windowID == nil)
        #expect(options.maxCalls == 1)
        #expect(options.maxSteps == 40)
        #expect(options.maxRecoveries == 0)
        #expect(options.timeoutMs == 2_147_483_647)
        #expect(options.maxUSD == 0.01)
    }

    @Test func approvalAndVerificationRequireAppropriateScopes() throws {
        try rejectRun(page + ["--confirm-only"], "requires --confirm-action")
        try rejectRun(page + ["--confirm-action=private-marker"], "Invalid --confirm-action")
        try rejectRun(page + approval + ["--dry-run"], "cannot be used in previews")
        try rejectRun(page + approval + ["--benchmark"], "cannot be used in previews")
        try rejectRun(app + ["--backend=agent-desktop"] + approval, "requires --window-id")
        try rejectRun(app + ["--expect-step=Saved"], "requires --window-id")
        try rejectRun(page + ["--expect-step=Saved", "--expect-text=Done"], "Cannot combine")
        try rejectRun(page + ["--expect-step=Saved", "--expect-step= "], "--expect-step requires nonblank")
        try rejectRun(page + ["--expect-text="], "--expect-text requires nonblank")
    }

    @Test func modelSelectionAndPreviewConflicts() throws {
        try rejectRun(page + ["--visual=private-marker"], "Invalid --visual")
        try rejectRun(page + ["--benchmark", "--dry-run"], "Cannot combine")
        try rejectRun(page + ["--benchmark", "--model=jev"], "omit --model")
        try rejectRun(page + ["--benchmark", "--fallback-model=gemini"], "Cannot combine")
        try rejectRun(page + ["--fallback-model=jev-1.16.0"], "must differ")
        try rejectRun(page + ["--fallback-model=private-marker"], "Unsupported", code: "unsupported")
        let preview = try parse(["--no-config"] + page + ["Save", "--benchmark"], model: "ignored-during-benchmark")
        #expect(preview.benchmark)
        let doctor = try parse(["--no-config", "doctor", "--backend=agent-desktop", "--model=gemini", "--visual=auto"])
        #expect(doctor.explicitBackend && doctor.backend == "agent-desktop")
        #expect(doctor.model == "gemini" && doctor.visual == "auto")
    }

    @Test func inputModesAreValidatedBeforeStdinIsConsumed() throws {
        try rejectRun(page + ["--text-stdin", "--text=private-marker"], "Cannot combine")
        try rejectRun(page + ["--text-stdin", "--visual=auto"], "requires --visual off")
        try rejectRun(page + ["--text=private-marker", "--visual=always"], "requires --visual off")
        try rejectRun(app + ["--backend=agent-desktop", "--text=private-marker", "--visual=auto"], "requires --visual off")
        let desktop = ["--backend=agent-desktop", "--text-stdin"]
        for scope in ["--help", "bad\tprivate-marker"] {
            try rejectRun(desktop + ["--app=\(scope)"], "--app")
            try rejectRun(desktop + app + ["--window-id=\(scope)"], "--window-id")
        }
        try rejectRun(app + ["--query=Desk", "--text-stdin"], "cannot be combined")
        try rejectRun(app + ["--query=Desk", "--text="], "cannot be combined")
        try rejectRun(app + ["--text-stdin", "--model=private-marker"], "Unsupported", code: "unsupported")
        try rejectRun(page + ["--text= "], "single-line")
        try rejectRun(app + ["--text=private-marker\t"], "single-line")
    }

    @Test func stdinIsOneExactValueWithOneOptionalLineEnding() throws {
        let args = ["--no-config", "--text-stdin", "Type"]
        let browser = try parse(args + page, stdin: "private-marker \r\n")
        #expect(browser.text == ["private-marker "])
        let clear = try parse(args + app, stdin: "\n")
        #expect(clear.text == [""])
        let desktop = try parse(args + app + ["--backend=agent-desktop"], stdin: "a\nb\n\n")
        #expect(desktop.text == ["a\nb\n"])
        try reject(args + app, "requires a value", stdin: "")
        try reject(args + page, "single-line", stdin: "private-marker\n\n")
        try reject(args + app, "single-line", stdin: "private-marker\r")
    }

    @Test func tomlModelBackendAndLimitPrecedence() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".toml")
        let toml = """
            [defaults]
            backend = "agent-desktop"
            browser_backend = "yab"
            visual = "always"
            model = "gemini"
            max_steps = 12
            max_calls = 30
            timeout_ms = 4567
            max_usd = 0.0000001
            [apps.Fixture]
            backend = "cua"
            model = "work"
            max_steps = 1
            max_recoveries = 0
            [models.work]
            provider = "typesafe"
            model = "jev-1.16.0"
            api_key_env = "WORK_TYPESAFE_API_KEY"
            [safety]
            min_confidence = 0.88
            """
        try toml.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let config = ["--json", "--config", url.path]
        let run = config + ["run", "Save"] + app
        let scoped = try parse(run)
        #expect(scoped.model == "work" && scoped.backend == "cua")
        #expect(scoped.visual == "always")
        #expect(scoped.maxSteps == 1 && scoped.maxRecoveries == 0)
        #expect(scoped.maxCalls == 30 && scoped.timeoutMs == 4567)
        #expect(scoped.maxUSD == 0.0000001)
        #expect(scoped.minConfidence == 0.88)
        try reject(run + ["--fallback-model=jev"], "must differ")
        try reject(run + ["--text-stdin"], "requires --visual off")
        let environment = try parse(run, model: "gemini")
        #expect(environment.model == "gemini")
        let flags = try parse(run + ["--model=jev", "--backend=agent-desktop", "--visual=off", "--max-steps=3", "--max-usd=.05", "--text=ok"], model: "gemini")
        #expect(flags.model == "jev" && flags.backend == "agent-desktop")
        #expect(flags.maxSteps == 3 && flags.maxUSD == 0.05)
        #expect(flags.text == ["ok"])
        let inspect = ["--config=\(url.path)", "inspect"] + page
        try reject(inspect, "requires --allow-yab")
        let admitted = try parse(inspect + ["--allow-yab"], model: "private-marker")
        #expect(admitted.backend == "yab" && admitted.allowYab)
        #expect(admitted.visual == "off")
        let doctor = try parse(config + ["doctor"])
        #expect(!doctor.explicitBackend)
        #expect(doctor.model == "gemini" && doctor.visual == "always")
    }
}
