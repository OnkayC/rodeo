import Foundation
import Synchronization
import Testing

@testable import Decisions

extension CLIProcess {
    fileprivate func event(_ arguments: [String], status: Int32 = 0, environment: [String: String] = [:], stdin: String? = nil) throws -> JSON {
        let result = try run(arguments + ["--json"], status: status, environment: environment) { input, _ in if let stdin { try input.write(contentsOf: Data(stdin.utf8)) } }
        #expect((status == 0 ? result.stderr : result.stdout).isEmpty)
        let line = status == 0 ? result.stdout : result.stderr
        try #require(line.last == "\n" && !line.dropLast().contains("\n"))
        let event = try JSON(data: Data(line.utf8))
        #expect(event["schemaVersion"] == .int(1))
        #expect(event["command"] == .string(arguments.first?.hasPrefix("-") == false ? arguments[0] : "run"))
        return event
    }

    // Record the driver's actual tool arguments separately from the public CLI events.
    fileprivate func installMCP(_ program: String, replies: String) throws {
        try write("calls", "")
        try write(
            program,
            #"""
            #!/bin/sh
            set -eu
            printf '"%s"\n' "$1" >> "$HOME/calls"
            [ -z "${TYPESAFE_API_KEY+x}${GEMINI_API_KEY+x}" ]
            field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - -; }
            while IFS= read -r line; do
              case "$(field method)" in
                initialize) result='{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"fixture","version":"1"}}' ;;
                notifications/initialized) continue ;;
                tools/call)
                  printf '%s\n' "$line" >> "$HOME/calls"
                  case "$(field params.name)" in
                    \#(replies)
                    *) exit 2 ;;
                  esac ;;
                *) exit 2 ;;
              esac
              printf '{"jsonrpc":"2.0","id":"%s","result":%s}\n' "$(field id)" "$result"
            done
            """#, executable: true)
    }

    fileprivate func toolCalls(_ names: [String]) throws -> [JSON] {
        let records = try lines("calls").map { try JSON(data: Data($0.utf8)) }
        #expect(records.first == .string("mcp"))
        let calls = records.dropFirst().map { $0["params"] }
        try #require(calls.map { $0["name"].string } == names.map(Optional.some))
        return calls.map { $0["arguments"] }
    }
}

struct CommandTests {
    @Test func compiledMetadataWorksOutsideProjectWithoutConfigOrDrivers() throws {
        let cli = try CLIProcess()
        let help = try cli.run(["--help"])
        #expect(help.stderr.isEmpty)
        #expect(help.stdout.split(separator: "\n").count { $0.hasPrefix("computer-decisions ") } == 1)
        #expect(help.stdout.contains("--help"))
        #expect(!help.stdout.contains("run.mjs"))
        let version = try cli.run(["--version"])
        #expect(version.stderr.isEmpty)
        #expect(version.stdout == "computer-decisions \(productVersion)\n")
        let metadata = try cli.event(["--version"])
        #expect(metadata["type"] == .string("version"))
        #expect(metadata["version"] == .string(productVersion))
        let inspect = try cli.event(["inspect", "--config", "absent.toml", "--help"])
        #expect(inspect["type"] == .string("help"))
        #expect(inspect["help"].string?.contains("--query") == true)
    }

    @Test func inspectionPinsCuaScopesItsQueryAndNeverRequestsConfiguredScreenshots() throws {
        let cli = try CLIProcess()
        try cli.write("test.toml", "[defaults]\nvisual = \"always\"")
        try cli.installMCP(
            "cua-driver",
            replies: #"""
                list_windows) result='{"content":[],"structuredContent":{"windows":[{"app_name":"Demo","pid":4,"window_id":9},{"app_name":"Demo","pid":4,"window_id":7,"bounds":{"x":0,"y":0,"w":100,"h":100}}]}}' ;;
                get_window_state) result='{"content":[],"structuredContent":{"app_name":"Demo","pid":4,"window_id":7,"snapshot_id":"private-marker","truncated":false,"returned_element_count":1,"filtered_element_count":1,"total_element_count":10,"elements":[{"role":"AXButton","label":"Downloads","element_token":"private-marker:1","actions":["AXPress"],"enabled":true,"frame":{"x":2,"y":2,"w":20,"h":10}}]}}' ;;
                """#)
        let event = try cli.event(["inspect", "--app", "Demo", "--window-id", "7", "--query", "Down", "--config", "test.toml"])
        #expect(event["type"] == .string("inspect"))
        #expect(event["backend"] == .string("cua"))
        #expect(event["windowId"] == .string("w-7"))
        #expect(event["truncated"] == .bool(true))
        #expect(event["controls"] == .array([.object(["role": .string("button"), "name": .string("[redacted]loads"), "actions": .array([.string("CLICK")])])]))
        let args = try cli.toolCalls(["list_windows", "get_window_state"])
        #expect(args[0]["app"] == .string("Demo"))
        #expect(args[1]["window_id"] == .int(7))
        #expect(args[1]["query"] == .string("Down"))
        #expect(args[1]["include_screenshot"] == .bool(false))
    }

    @Test func configuredYabRequiresConsentAndClosesItsTabEvenOnFailedObservation() throws {
        let cli = try CLIProcess()
        try cli.write("test.toml", "[defaults]\nbrowser_backend = \"yab\"")
        let url = "https://example.test/private-marker"
        let args = ["inspect", "--url", url, "--config", "test.toml"]
        for failed in [false, true] {
            try cli.installMCP(
                "yab",
                replies: #"""
                    open) result='{"content":[{"type":"text","text":"tab: owned · private-marker · https://example.test/private-marker"}]}' ;;
                    snapshot) result='{"isError":\#(failed),"content":[{"type":"text","text":"tab: owned · private-marker · https://example.test/private-marker\ne1 button \"Next page\""}]}' ;;
                    close) result='{"content":[{"type":"text","text":"Closed"}]}' ;;
                    """#)
            if !failed {
                let refusal = try cli.event(args, status: 1)
                #expect(refusal["code"] == .string("invalid_arguments"))
                #expect(refusal["message"].string?.contains("--allow-yab") == true)
                #expect(try cli.lines("calls").isEmpty)
            }
            let event = try cli.event(args + ["--allow-yab"], status: failed ? 1 : 0)
            if failed {
                #expect(event["type"] == .string("error"))
                #expect(event["code"] == .string("backend_error"))
            } else {
                #expect(event["type"] == .string("inspect"))
                #expect(event["backend"] == .string("yab"))
                #expect(event["controls"].array?.first?["name"] == .string("Next page"))
            }
            let calls = try cli.toolCalls(["open", "snapshot", "close"])
            #expect(calls[0]["url"] == .string(url))
            #expect(calls[1]["tab"] == .string("owned"))
            #expect(calls[2]["tab"] == .string("owned"))
        }
    }

    @Test func doctorChecksOnlySelectedCredentialAndRoutesFailureToStderr() throws {
        let cli = try CLIProcess()
        try cli.write(
            "agent-desktop",
            #"""
            #!/bin/sh
            set -eu
            printf '%s\n' "$*" >> "$HOME/calls"
            [ -z "${TYPESAFE_API_KEY+x}${GEMINI_API_KEY+x}${WORK_TYPESAFE_API_KEY+x}" ]
            printf '%s\n' '{"ok":true,"data":{"version":"1.4.1","state_root_privacy":{"ok":true},"permissions":{"accessibility":{"state":"granted"},"screen_recording":{"state":"granted"}},"path":"private-marker"}}'
            """#, executable: true)
        try FileManager.default.createDirectory(at: cli.directory.appendingPathComponent("computer-decisions"), withIntermediateDirectories: false)
        try cli.write("computer-decisions/config.toml", "[defaults]\nmodel = \"gemini\"")
        let args = ["doctor", "--backend", "agent-desktop"]
        for (flags, model, ok) in [([], "gemini", true), ([], "jev-latest", false), (["--model", "gemini"], "jev-latest", true)] as [([String], String, Bool)] {
            var environment = ["GEMINI_API_KEY": "private-marker-google", "WORK_TYPESAFE_API_KEY": "private-marker-work"]
            if model != "gemini" { environment["COMPUTER_DECISIONS_MODEL"] = model }
            let event = try cli.event(args + flags, status: ok ? 0 : 1, environment: environment)
            #expect(event["type"] == .string("doctor"))
            #expect(event["ok"] == .bool(ok))
            let checks = try #require(event["checks"].array)
            try #require(checks.count == 2)
            #expect(checks[0]["backend"] == .string("agent-desktop"))
            #expect(checks[0]["ok"] == .bool(true))
            #expect(checks[1]["keyEnv"] == .string(ok ? "GEMINI_API_KEY" : "TYPESAFE_API_KEY"))
            #expect(checks[1]["ok"] == .bool(ok))
        }
        #expect(try cli.lines("calls") == ["status", "status", "status"])
    }

    @Test func invalidCommandsAndBadConfigStopBeforeDriverLaunch() throws {
        let cli = try CLIProcess()
        try cli.write("calls", "")
        try cli.write("cua-driver", "#!/bin/sh\necho started >> \"$HOME/calls\"\nexit 2\n", executable: true)
        for args in [
            ["doctor", "--app", "private-marker"], ["inspect", "--app", "Demo", "--text", "private-marker"], ["inspect", "--app", "Demo", "private-marker"],
            ["inspect", "--app", "Demo", "--app=private-marker"], ["run", "--app", "Demo", "--unknown=private-marker", "Save"], ["--url", "https://private-marker@example.test", "Save"],
        ] {
            let error = try cli.event(args, status: 1)
            #expect(error["type"] == .string("error"))
            #expect(error["code"] == .string("invalid_arguments"))
            #expect(error["message"].string?.isEmpty == false)
            #expect(error["hint"].string?.isEmpty == false)
        }
        let inspect = ["inspect", "--app", "Demo", "--config", "test.toml"]
        for reason in ["read", "invalid"] {
            if reason == "invalid" { try cli.write("test.toml", "[defaults]\nmodel = \"private-marker") }
            let failure = try cli.event(inspect, status: 1)
            #expect(failure["type"] == .string("error"))
            #expect(failure["code"] == .string("config_error"))
            #expect(failure["message"].string?.lowercased().contains(reason) == true)
        }
        let legacy = try cli.run(["--app", "Demo", "--query", "Desk", "--text-stdin", "Save"], status: 1)
        #expect(legacy.stdout.isEmpty)
        #expect(legacy.stderr.contains("cannot be combined"))
        let multiline = try cli.event(["--app", "Demo", "--text-stdin", "Save"], status: 1, stdin: "private-marker\n\n")
        #expect(multiline["message"].string?.contains("single-line") == true)
        #expect(try cli.lines("calls").isEmpty)
    }
}

// Successful runs keep the parser, real adapters, native provider request builder
// and decision loop. Substitute only the external I/O, never a live HTTP endpoint.
private actor OfflineHTTP: ProviderTransport {
    enum Mode { case click, type, choose, confirm, reject }
    let mode: Mode
    private(set) var requests: [String] = []

    init(_ mode: Mode = .click) { self.mode = mode }

    func send(_ request: URLRequest) throws -> (status: Int, body: Data) {
        let body = try #require(request.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        #expect(!text.contains("private-marker"))
        #expect(!text.contains("Password"))
        if mode == .choose { #expect(!text.contains("Maple")) }
        let payload = try JSON(data: body)
        let model = try #require(payload["model"].string)
        let authorization = try #require(request.value(forHTTPHeaderField: "Authorization") ?? request.value(forHTTPHeaderField: "x-goog-api-key"))
        requests.append("\(model) \(authorization)")
        if mode == .reject { throw NSError(domain: "private-marker: \(authorization)", code: 403) }

        func pick(_ value: String) -> JSON { .object(["type": .string("choice"), "choice": .string(value), "confidence": .int(1), "probabilities": .object([value: .int(1)])]) }
        let questions = payload["questions"]
        let answers: [String: JSON]
        if questions["destructive"] != .null {
            answers = ["destructive": .object(["type": .string("noul"), "noul": .int(mode == .confirm ? 1 : 0)])]
        } else if mode == .choose {
            let criteria = try #require(questions["choose_target"]["criteria"].object)
            #expect(criteria.count == 2)
            #expect(criteria.values.contains { $0.string?.contains("Oak") == true })
            let pine = try #require(criteria.first { $0.value.string?.contains("Pine") == true })
            answers = ["operation": pick("CHOOSE"), "choose_target": pick(pine.key)]
        } else {
            let key = mode == .type ? "type_text_target" : "click_target"
            let criteria = try #require(questions[key]["criteria"].object)
            let target = try #require(
                criteria.first { _, value in
                    guard let name = value.string else { return false }
                    return name.contains("Save") || name.contains("Desk")
                })
            answers = ["operation": pick(mode == .type ? "TYPE_TEXT" : "CLICK"), key: pick(target.key)]
        }
        return (200, try JSON.object(["answers": .object(answers)]).encoded())
    }
}

private actor OfflineDesktop {
    private(set) var clicks = 0

    nonisolated var open: Application.Open {
        { @Sendable options in
            #expect(options.backend == "agent-desktop")
            return try await DesktopBackend(options) { @Sendable arguments, input in try await self.invoke(arguments, input: input) }
        }
    }

    func invoke(_ arguments: [String], input: Data?) throws -> ProcessResult {
        #expect(input == nil)
        let data: String
        switch arguments.first {
        case "list-surfaces": data = #"{"surfaces":[]}"#
        case "snapshot":
            let child = clicks == 0 ? #"{"role":"button","name":"Save","ref_id":"@s1:e1","available_actions":["Click"]}"# : #"{"role":"statictext","name":"Saved"}"#
            data = #"{"window":{"id":"w-7"},"complete":true,"truncated":false,"tree":{"role":"window","children":[\#(child)]}}"#
        case "click":
            try #require(arguments == ["click", "--", "@s1:e1"])
            clicks += 1
            data = #"{"disposition":{"delivery":"delivered_verified"}}"#
        default:
            Issue.record("Unexpected desktop operation: \(arguments)")
            throw DecisionError("backend_error", "Unexpected desktop operation.")
        }
        return ProcessResult(stdout: Data(#"{"ok":true,"data":\#(data)}"#.utf8), status: 0)
    }
}

private actor OfflinePage: PageDriver {
    nonisolated let id = "opaque-tab"
    let url: String
    let mode: OfflineHTTP.Mode
    private var selected = "Maple"
    private(set) var saved = false
    private(set) var closed = false

    init(url: String, mode: OfflineHTTP.Mode) {
        self.url = url
        self.mode = mode
    }

    func snapshot() -> Page {
        let controls: [PageControl]
        switch mode {
        case .type:
            controls = [
                PageControl(ref: "secret", role: "textbox", name: "Password", operation: .typeText, current: ""),
                PageControl(ref: "query", role: "textbox", name: "Desk", operation: .typeText, current: saved ? "private-marker " : ""),
            ]
        case .choose: controls = ["Oak", "Maple", "Pine"].map { option in PageControl(ref: "wood", role: "combobox", name: "Material", operation: .choose, option: option, current: selected) }
        default: controls = saved ? [] : ["Save", "Cancel"].enumerated().map { index, name in PageControl(ref: "e\(index)", role: "button", name: name, operation: .click) }
        }
        return Page(url: url, controls: controls, evidence: saved ? ["Saved"] : [])
    }

    func act(_ operation: Decisions.Operation, ref: String, value: String?) {
        #expect(!saved)
        switch mode {
        case .type: saved = operation == .typeText && ref == "query" && value == "private-marker "
        case .choose:
            #expect(operation == .choose)
            #expect(ref == "wood")
            #expect(value == "Pine")
            if let value { selected = value }
            saved = selected == "Pine"
        default: saved = operation == .click && ref == "e0" && value == nil
        }
        #expect(saved)
    }

    func capture() throws -> Data {
        Issue.record("A nonvisual command requested a screenshot")
        throw DecisionError("backend_error", "Capture unavailable.")
    }

    func close() { closed = true }
}

private final class CommandEvents: Sendable {
    private let values = Mutex<[JSON]>([])
    func emit(_ event: [String: JSON]) { values.withLock { $0.append(.object(event)) } }
    var all: [JSON] { values.withLock { $0 } }
}

struct RunCommandTests {
    private let config = """
        [defaults]
        backend = "agent-desktop"
        model = "gemini"
        [apps.Finder]
        model = "work"
        [models.work]
        provider = "typesafe"
        model = "jev-1.16.0"
        api_key_env = "WORK_TYPESAFE_API_KEY"
        """

    private func run(_ options: Options, http: OfflineHTTP, success: Bool, open: @escaping Application.Open) async throws -> [JSON] {
        let keys = ["WORK_TYPESAFE_API_KEY": "private-marker-work", "TYPESAFE_API_KEY": "private-marker-personal", "GEMINI_API_KEY": "private-marker-google"]
        let events = CommandEvents()
        let result = try await Application.execute(
            options, open: open, makeClient: { model, fallback, budget in try NativeClient(model: model, fallback: fallback, budget: budget, transport: http) { keys[$0] } },
            output: Output(options, environment: keys, emit: events.emit))
        #expect(result == success)
        let records = events.all
        for event in records {
            #expect(event["schemaVersion"] == .int(1))
            #expect(event["command"] == .string("run"))
            let text = String(decoding: try event.encoded(), as: UTF8.self)
            #expect(!text.contains("private-marker"))
            #expect(!text.contains("Password"))
            #expect(!text.contains("Oak"))
            #expect(!text.contains("Pine"))
        }
        return records
    }

    @Test func scopedAccountIsUsedForDecisionAndRiskBeforeOneVerifiedClick() async throws {
        let cli = try CLIProcess()
        try cli.write("config.toml", config)
        let args = ["run", "--app", "Finder", "--window-id", "w-7", "--expect-step", "Saved", "--config", cli.directory.appendingPathComponent("config.toml").path, "--json", "Save changes"]
        let options = try Options.parse(args, environmentModel: nil) { Data() }
        let desktop = OfflineDesktop()
        let http = OfflineHTTP()
        let events: [JSON] = try await run(options, http: http, success: true, open: desktop.open)
        #expect(await http.requests == Array(repeating: "jev-1.16.0 Bearer private-marker-work", count: 2))
        #expect(await desktop.clicks == 1)
        #expect(events.map { $0["type"].string } == ["turn", "result"])
        #expect(events.first?["turn"]["operation"] == .string("CLICK"))
        #expect(events.first?["turn"]["verified"] == .bool(true))
        #expect(events.last?["stop"] == .string("done"))
        #expect(events.last?["verified"] == .bool(true))
        #expect(events.last?["calls"] == .int(2))
    }

    @Test func implicitPreviewHonorsModelPrecedenceAtTheProviderBoundary() async throws {
        let cli = try CLIProcess()
        try cli.write("config.toml", config)
        let file = ["--config", cli.directory.appendingPathComponent("config.toml").path]
        let personal = "Bearer " + "private-marker-personal"
        let cases: [(String, [String], String?, String, String)] = [
            ("Notes", file, nil, "gemini-decision-2", "private-marker-google"), ("Finder", file, "jev-latest", "jev-latest", personal),
            ("Finder", file + ["--model", "gemini"], "jev-latest", "gemini-decision-2", "private-marker-google"),
            ("Finder", ["--no-config", "--backend", "agent-desktop"], nil, "jev-1.16.0", personal),
        ]
        for (app, flags, environment, model, credential) in cases {
            let args = ["--app", app, "--dry-run"] + flags + ["--json", "Save changes"]
            let options = try Options.parse(args, environmentModel: environment) { Data() }
            let desktop = OfflineDesktop()
            let http = OfflineHTTP()
            let events: [JSON] = try await run(options, http: http, success: true, open: desktop.open)
            #expect(await http.requests == Array(repeating: "\(model) \(credential)", count: 2))
            #expect(await desktop.clicks == 0)
            #expect(events.map { $0["type"].string } == ["result"])
            #expect(events.first?["stop"] == .string("preview"))
            #expect(events.first?["model"] == .string(model))
        }
    }

    @Test func providerFailureProducesOneSanitizedErrorWithoutDispatch() async throws {
        let cli = try CLIProcess()
        try cli.write("config.toml", config)
        let args = ["--app", "Finder", "--dry-run", "--config", cli.directory.appendingPathComponent("config.toml").path, "--json", "Save changes"]
        let options = try Options.parse(args, environmentModel: nil) { Data() }
        let http = OfflineHTTP(.reject)
        let desktop = OfflineDesktop()
        let events: [JSON] = try await run(options, http: http, success: false, open: desktop.open)
        #expect(await http.requests == ["jev-1.16.0 Bearer private-marker-work"])
        #expect(await desktop.clicks == 0)
        #expect(events.map { $0["type"].string } == ["error"])
        #expect(events.first?["stop"] == .string("run_error"))
        #expect(events.first?["verified"] == .bool(false))
        #expect(events.first?["hint"].string?.isEmpty == false)
    }

    private func browser(_ mode: OfflineHTTP.Mode, path: String = "catalog", approval: String? = nil, success: Bool = true) async throws -> JSON {
        let url = "https://example.test/\(path)"
        var args = ["--no-config", "--json", "--url", url, "--expect-step", "Saved", "Save a desk"]
        if mode == .choose { args += ["--select", "Oak", "--select", "Pine"] }
        if let approval { args += ["--confirm-action", approval] }
        if mode == .type { args.append("--text-stdin") }
        if mode == .click { args += ["--text", "private-marker"] }
        let options = try Options.parse(args, environmentModel: nil) { Data("private-marker \r\n".utf8) }
        let page = OfflinePage(url: url, mode: mode)
        let events = try await run(options, http: OfflineHTTP(mode), success: success) { options in try BrowserBackend(options, driver: page) }
        #expect(await page.closed)
        #expect(await page.saved == success)
        #expect(events.map { $0["type"].string } == (success ? ["turn", "result"] : ["result"]))
        let result = try #require(events.last)
        #expect(result["screen"]["app"] == .string("agent-browser"))
        #expect(result["screen"]["window_id"] == .string("opaque-tab"))
        if success {
            if mode == .choose { #expect(events.first?["turn"]["operation"] == .string("CHOOSE")) }
            #expect(result["stop"] == .string("done"))
            #expect(result["verified"] == .bool(true))
        } else {
            #expect(result["code"] == .string("safety_stop"))
            #expect(result["candidate"]["operation"] == .string("CLICK"))
            #expect(result["candidate"]["target"].string?.contains("Save") == true)
        }
        return result
    }

    @Test func browserVerifiesFreshReceiptsAndKeepsExactStdinLocal() async throws {
        _ = try await browser(.click)
        _ = try await browser(.type)
    }

    @Test func browserOffersOnlyPermittedOptionsAndSelectsTheProvidersChoice() async throws { _ = try await browser(.choose) }

    @Test func approvalCannotFollowAnIdenticalButtonToAnotherPathOnTheSameOrigin() async throws {
        let refused = try await browser(.confirm, success: false)
        let code = try #require(refused["confirmationCode"].string)
        #expect(code.wholeMatch(of: /[0-9a-f]{64}/) != nil)
        let other = try await browser(.confirm, path: "other", approval: code, success: false)
        let renewed = try #require(other["confirmationCode"].string)
        #expect(renewed.wholeMatch(of: /[0-9a-f]{64}/) != nil)
        #expect(renewed != code)
        _ = try await browser(.confirm, approval: code)
    }
}
