import Foundation
import Synchronization
import Testing

@testable import Decisions

private final class Events: Sendable {
    private let records = Mutex<[JSON]>([])
    var all: [JSON] { records.withLock { $0 } }
    func append(_ fields: [String: JSON]) { records.withLock { $0.append(.object(fields)) } }
}

private actor Window: Backend {
    enum Scenario { case normal, failedRead, cancelled, failedCapture }
    private let scenario: Scenario
    private let failFinish: Bool
    private(set) var reads = 0
    private(set) var captures = 0
    private(set) var actions: [Action] = []
    private(set) var closes = 0
    private(set) var closedWhileCancelled = false

    init(_ scenario: Scenario = .normal, failFinish: Bool = false) {
        self.scenario = scenario
        self.failFinish = failFinish
    }

    func observe(root: String?, expected: String?) throws -> Observation {
        reads += 1
        switch scenario {
        case .failedRead: throw NSError(domain: "private-marker", code: 911, userInfo: [NSLocalizedDescriptionKey: "private-marker"])
        case .cancelled:
            withUnsafeCurrentTask { $0?.cancel() }
            throw CancellationError()
        default: break
        }
        let save = Control(ref: "@s1:e1", role: "button", name: "Save", actions: [.click])
        return Observation(app: "Editor", windowID: "w-7", window: "Draft", surface: "window", controls: actions.isEmpty ? [save] : [], evidence: actions.isEmpty ? [] : ["Saved"])
    }

    func execute(_ action: Action) -> Delivery {
        actions.append(action)
        return .verified
    }

    func capture(_ observation: Observation) throws -> Data {
        captures += 1
        if scenario == .failedCapture { throw DecisionError("permission_denied", "Cannot capture this window.") }
        return try #require(
            Data(
                base64Encoded:
                    "iVBORw0KGgoAAAANSUhEUgAAARgAAAYgAQAAAACCe29vAAAATUlEQVR4nO3BAQ0AAADCoPdPbQ8HFAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHRj3IAAAdDSHXYAAAAASUVORK5CYII="
            ))
    }

    func close() {
        closes += 1
        closedWhileCancelled = Task.isCancelled
    }

    func finish() async throws {
        close()
        if failFinish { throw DecisionError("backend_error", "private-cleanup-message", "private-cleanup-hint") }
    }
}

private actor DecisionsHTTP: ProviderTransport {
    enum Scenario { case confident, jevNeedsImage, geminiNeedsImage, bothNeedImage, unavailable, done }
    private let scenario: Scenario
    private(set) var models: [String] = []
    private(set) var images: [String?] = []

    init(_ scenario: Scenario = .confident) { self.scenario = scenario }

    func send(_ request: URLRequest) throws -> (status: Int, body: Data) {
        let payload = try JSON(data: #require(request.httpBody))
        let model = try #require(payload["model"].string)
        let image = payload["assets"].object?.values.first?["data_base64"].string ?? payload["input"].array?.last?["data"].string
        models.append(model)
        images.append(image)
        let jev = model.hasPrefix("jev-")
        if scenario == .unavailable && jev { return (503, Data("private-marker".utf8)) }
        func pick(_ choice: String) -> JSON { .object(["type": .string("choice"), "choice": .string(choice), "confidence": .int(1), "probabilities": .object([choice: .int(1)])]) }
        let questions = payload["questions"]
        let answers: [String: JSON]
        if questions["destructive"] != .null {
            answers = ["destructive": .object(["type": .string("noul"), "noul": .int(0)])]
        } else if scenario == .done {
            answers = ["operation": pick("DONE")]
        } else if image == nil && (scenario == .bothNeedImage || scenario == (jev ? .jevNeedsImage : .geminiNeedsImage)) {
            answers = ["operation": pick("BLOCKED")]
        } else {
            // Gemini adds an abstention alongside the single offered control.
            let id = try #require(questions["click_target"]["criteria"].object?.keys.first(where: { $0 != "abstain" }))
            answers = ["operation": pick("CLICK"), "click_target": pick(id)]
        }
        return (200, try JSON.object(["answers": .object(answers), "usage": .object(["input_tokens": .int(100), "raw": .string("private-marker")])]).encoded())
    }
}

struct ApplicationTests {
    private var options: Options {
        var options = Options()
        options.app = "Editor"
        options.windowID = "7"
        options.goal = "Save changes"
        options.json = true
        return options
    }

    private func invoke(_ options: Options, _ driver: Window, _ http: DecisionsHTTP = DecisionsHTTP()) async throws -> (Bool, [JSON]) {
        let events = Events()
        let result = try await Application.execute(
            options, open: { _ in driver }, makeClient: { model, fallback, budget in try NativeClient(model: model, fallback: fallback, budget: budget, transport: http) { _ in "fixture-key" } },
            output: Output(options, environment: [:], emit: events.append))
        return (result, events.all)
    }

    @Test func benchmarkStopsAtSharedLimitWithoutExecutingOrRecapturing() async throws {
        var opts = options
        opts.benchmark = true
        opts.visual = "always"
        opts.maxCalls = 3
        let driver = Window()
        let http = DecisionsHTTP()
        let (success, events) = try await invoke(opts, driver, http)
        #expect(!success)
        #expect(events.map { $0["type"].string } == ["result", "result"])
        #expect(events.map { $0["model"].string } == ["jev-1.16.0", "gemini-decision-2"])
        #expect(events.map { $0["stop"].string } == ["preview", "call_limit"])
        #expect(events.map { $0["visualRequests"].int } == [2, 1])
        #expect(events.map { $0["calls"].int } == [2, 3])
        let first = try #require(events.first)
        let last = try #require(events.last)
        #expect(first["usage"] == .array(Array(repeating: .object(["input_tokens": .int(100)]), count: 2)))
        #expect(last["verified"] == .bool(false))
        #expect(last["code"] == .string("call_limit"))
        #expect(last["hint"].string?.contains("Risk checks") == true)
        let prior = try #require(first["estimatedUsd"].double)
        let total = try #require(last["estimatedUsd"].double)
        #expect(total > prior)
        #expect(await driver.reads == 1)
        #expect(await driver.captures == 1)
        #expect(await driver.actions.isEmpty)
        #expect(await driver.closes == 1)
        let images = await http.images
        #expect(images.count == 3)
        #expect(Set(images).count == 1)
        #expect(!images.contains(nil))
    }

    @Test func automaticRetryIsIndependentForEachModel() async throws {
        var opts = options
        opts.benchmark = true
        opts.visual = "auto"
        for scenario in [DecisionsHTTP.Scenario.confident, .jevNeedsImage, .geminiNeedsImage, .bothNeedImage] {
            let http = DecisionsHTTP(scenario)
            let driver = Window()
            let (success, events) = try await invoke(opts, driver, http)
            #expect(success)
            #expect(events.map { $0["stop"].string } == ["preview", "preview"])
            let requests = await http.images.map { $0 != nil }
            switch scenario {
            case .confident: #expect(requests == [false, false, false, false])
            case .jevNeedsImage: #expect(requests == [false, true, true, false, false])
            case .geminiNeedsImage:
                #expect(requests == [false, false, false, true, true])
                #expect(await http.models == ["jev-1.16.0", "jev-1.16.0", "gemini-decision-2", "gemini-decision-2", "gemini-decision-2"])
                #expect(events.map { $0["visualRequests"].int } == [0, 2])
            case .bothNeedImage: #expect(requests == [false, true, true, false, true, true])
            default: Issue.record("Unexpected scenario")
            }
            #expect(await driver.captures == (scenario == .confident ? 0 : 1))
            #expect(await driver.reads == 1)
            #expect(await driver.actions.isEmpty)
        }
    }

    @Test func screenshotFailureIsSharedAndNeverTriggersASecondCapture() async throws {
        var opts = options
        opts.benchmark = true
        opts.visual = "always"
        let driver = Window(.failedCapture)
        let http = DecisionsHTTP()
        let (success, events) = try await invoke(opts, driver, http)
        #expect(!success)
        #expect(events.map { $0["code"].string } == ["permission_denied", "permission_denied"])
        #expect(await driver.captures == 1)
        #expect(await http.models.isEmpty)
        #expect(await driver.closes == 1)
    }

    @Test func benchmarkPreflightsBothCredentialsBeforeOpeningTheTarget() async throws {
        var opts = options
        opts.benchmark = true
        let http = DecisionsHTTP()
        let events = Events()
        let error = try await #require(throws: DecisionError.self) {
            try await Application.execute(
                opts,
                open: { _ in
                    Issue.record("Opened the target without all selected credentials")
                    return Window()
                },
                makeClient: { model, fallback, budget in try NativeClient(model: model, fallback: fallback, budget: budget, transport: http) { key in key == "TYPESAFE_API_KEY" ? "fixture-key" : nil }
                }, output: Output(opts, environment: [:], emit: events.append))
        }
        #expect(error.code == "missing_credential")
        #expect(error.message.contains("GEMINI_API_KEY"))
        #expect(events.all.isEmpty)
        #expect(await http.models.isEmpty)
    }

    @Test func rejectedReservationStopsTheWholeBenchmarkBeforeDispatch() async throws {
        var opts = options
        opts.benchmark = true
        opts.maxUSD = 0.000000001
        let http = DecisionsHTTP()
        let driver = Window()
        let (success, events) = try await invoke(opts, driver, http)
        #expect(!success)
        #expect(events.map { $0["stop"].string } == ["spend_limit"])
        #expect(events.first?["type"] == .string("result"))
        #expect(events.first?["calls"] == .int(0))
        #expect(events.first?["estimatedUsd"].double == 0)
        #expect(events.first?["hint"].string?.contains("pricing") == true)
        #expect(await http.models.isEmpty)
        #expect(await driver.closes == 1)
    }

    @Test func explicitFallbackLabelsTurnAndVerifiedReceipt() async throws {
        var opts = options
        opts.expectSteps = ["Saved"]
        opts.fallbackModel = "gemini"
        let driver = Window()
        let http = DecisionsHTTP(.unavailable)
        let (success, events) = try await invoke(opts, driver, http)
        #expect(success)
        #expect(await http.models == ["jev-1.16.0", "gemini-decision-2", "gemini-decision-2"])
        #expect(events.map { $0["type"].string } == ["turn", "result"])
        for event in events {
            #expect(event["schemaVersion"] == .int(1))
            #expect(event["command"] == .string("run"))
            #expect(event["model"] == .string("jev-1.16.0"))
            #expect(event["actualModel"] == .string("gemini-decision-2"))
        }
        let turn = try #require(events.first)
        #expect(turn["turn"]["operation"] == .string("CLICK"))
        #expect(turn["turn"]["verified"] == .bool(true))
        let result = try #require(events.last)
        #expect(result["stop"] == .string("done"))
        #expect(result["verified"] == .bool(true))
        #expect(result["fallbacks"] == .int(1))
        #expect(result["calls"] == .int(3))
        let actions = await driver.actions
        #expect(actions.map(\.operation) == [.click])
        #expect(await driver.closes == 1)
    }

    @Test func modelDoneWithoutEvidenceFailsAndNeverDispatches() async throws {
        let driver = Window()
        let (success, events) = try await invoke(options, driver, DecisionsHTTP(.done))
        #expect(!success)
        #expect(events.map { $0["stop"].string } == ["model_done"])
        #expect(events.first?["code"] == .string("model_done"))
        #expect(events.first?["hint"].string?.contains("--expect-text") == true)
        #expect(await driver.actions.isEmpty)
    }

    @Test func failedModelOnlyUsesTheSelectedProvider() async throws {
        let http = DecisionsHTTP(.unavailable)
        let driver = Window()
        let (success, events) = try await invoke(options, driver, http)
        #expect(!success)
        #expect(await http.models == ["jev-1.16.0"])
        #expect(events.map { $0["type"].string } == ["error"])
        #expect(events.first?["stop"] == .string("run_error"))
        #expect(events.first?["verified"] == .bool(false))
        #expect(events.first?["fallbacks"] == .int(0))
        let encoded = try JSON.array(events).encoded()
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private-marker"))
        #expect(await driver.closes == 1)
    }

    @Test func failedCleanupReplacesOnlyTheFinalSuccessAndHidesDriverDetails() async throws {
        for benchmark in [false, true] {
            var opts = options
            opts.benchmark = benchmark
            if !benchmark { opts.expectSteps = ["Saved"] }
            let driver = Window(failFinish: true)
            let (success, events) = try await invoke(opts, driver)
            #expect(!success)
            #expect(events.map { $0["type"].string } == (benchmark ? ["result", "error"] : ["turn", "error"]))
            let terminal = try #require(events.last)
            #expect(terminal["model"] == .string(benchmark ? "gemini-decision-2" : "jev-1.16.0"))
            #expect(terminal["calls"] == .int(benchmark ? 4 : 2))
            #expect(terminal["stop"] == .string("backend_error"))
            #expect(terminal["code"] == .string("backend_error"))
            #expect(terminal["verified"] == .bool(false))
            let encoded = try JSON.array(events).encoded()
            #expect(!String(decoding: encoded, as: UTF8.self).contains("private-"))
            #expect(await driver.closes == 1)
        }
    }

    @Test func failedCleanupNeverPublishesInspectionOrReplacesPrimaryFailure() async throws {
        var opts = options
        opts.command = "inspect"
        for pin in ["7", "w-9"] {
            opts.windowID = pin
            let driver = Window(failFinish: true)
            let events = Events()
            let error = try await #require(throws: DecisionError.self) {
                try await Application.execute(
                    opts, open: { _ in driver }, makeClient: { _, _, _ in throw DecisionError("missing_credential", "Unexpected credential lookup.") },
                    output: Output(opts, environment: [:], emit: events.append))
            }
            #expect(error.code == (pin == "7" ? "backend_error" : "safety_stop"))
            #expect(!error.message.contains("private-"))
            #expect(!error.hint.contains("private-"))
            #expect(events.all.isEmpty)
            #expect(await driver.closes == 1)
        }

        let driver = Window(failFinish: true)
        let (success, events) = try await invoke(options, driver, DecisionsHTTP(.done))
        #expect(!success)
        #expect(events.map { $0["stop"].string } == ["model_done"])
        #expect(await driver.closes == 1)
    }

    @Test func failedObservationAndCancellationBothAwaitCleanup() async throws {
        let driver = Window(.failedRead)
        let (success, events) = try await invoke(options, driver)
        #expect(!success)
        #expect(events.map { $0["code"].string } == ["backend_error"])
        #expect(events.first?["calls"] == .int(0))
        let encoded = try JSON.array(events).encoded()
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private-marker"))
        #expect(await driver.closes == 1)

        let cancelled = Window(.cancelled, failFinish: true)
        let child = Task { try await invoke(options, cancelled) }
        await #expect(throws: CancellationError.self) { try await child.value }
        #expect(await cancelled.closes == 1)
        let closedWhileCancelled = await cancelled.closedWhileCancelled
        #expect(!closedWhileCancelled)
    }

    @Test func inspectionNeverLoadsProvidersAndRejectsMismatchedPins() async throws {
        var opts = options
        opts.command = "inspect"
        opts.query = "Sav"
        opts.visual = "always"
        let events = Events()
        let makeClient: Application.MakeClient = { _, _, _ in
            Issue.record("Inspection attempted to load a provider")
            throw DecisionError("missing_credential", "Unexpected credential lookup.")
        }
        for pin in ["7", "w-9"] {
            let driver = Window()
            opts.windowID = pin
            let output = Output(opts, environment: [:], emit: events.append)
            do {
                let ok = try await Application.execute(
                    opts,
                    open: { options in
                        #expect(options.visual == "off")
                        return driver
                    }, makeClient: makeClient, output: output)
                #expect(ok && pin == "7")
            } catch let error as DecisionError {
                #expect(pin == "w-9")
                #expect(error.code == "safety_stop")
            }
            #expect(await driver.closes == 1)
            #expect(await driver.captures == 0)
        }
        #expect(events.all.map { $0["type"].string } == ["inspect"])
        let event = try #require(events.all.first)
        #expect(event["windowId"] == .string("w-7"))
        #expect(event["controls"].array?.first?["name"] == .string("[redacted]e"))
    }

    @Test func projectionKeepsApprovalButDropsProviderAndDriverInternals() {
        let code = String(repeating: "b", count: 64)
        let usage: JSON = .object(["promptTokenCount": .int(17), "raw": .string("private-marker"), "input_tokens": .int(-1), "output_tokens": .double(1.5), "totalTokens": .int(.max)])
        let candidate: JSON = .object(["operation": .string("CLICK"), "target": .string("Remove"), "confidence": .double(0.99), "original": .string("private-marker")])
        let result = Output.event(
            "run", "result",
            [
                "command": .string("doctor"), "type": .string("help"), "schemaVersion": .int(42), "candidate": candidate, "confirmationCode": .string(code), "usage": .array([.null, usage]),
                "history": .string("private-marker"), "rawResponse": .string("private-marker"), "estimatedUsd": .null,
            ])
        #expect(
            result == [
                "command": .string("run"), "type": .string("result"), "schemaVersion": .int(1), "confirmationCode": .string(code), "estimatedUsd": .null,
                "usage": .array([.null, .object(["promptTokenCount": .int(17)])]), "candidate": .object(["operation": .string("CLICK"), "target": .string("Remove"), "confidence": .double(0.99)]),
            ])
        let check: JSON = .object(["model": .string("jev-1.16.0"), "ok": .bool(true), "key": .string("private-marker"), "stderr": .string("private-marker")])
        let doctor = Output.event("doctor", "doctor", ["ok": .bool(true), "checks": .array([check])])
        #expect(doctor["checks"] == .array([.object(["model": .string("jev-1.16.0"), "ok": .bool(true)])]))
    }

    @Test func redactionPreservesProtocolFieldsAndExcludesCommandTrace() throws {
        var opts = options
        opts.text = ["T", "private-marker"]
        opts.expectSteps = ["private-marker-long"]
        opts.select = ["Oak"]
        let events = Events()
        let output = Output(opts, environment: ["WORK_TYPESAFE_API_KEY": "work-key"], emit: events.append)
        output.send(
            "turn",
            [
                "turn": .object([
                    "operation": .string("TYPE_TEXT"), "delivery": .string("not_delivered"), "ok": .bool(false), "target": .string("Oak private-marker-long"),
                    "route": .object(["trace": .string("native")]), "steps": .string("native"), "error": .string("native"),
                ]), "screen": .object(["app": .string("Editor"), "window": .string("work-key Save changes"), "evidence": .string("native")]),
            ])
        let event = try #require(events.all.first)
        #expect(event["turn"] == .object(["operation": .string("TYPE_TEXT"), "delivery": .string("not_delivered"), "ok": .bool(false), "target": .string("[redacted] [redacted]")]))
        #expect(event["screen"] == .object(["app": .string("Editor"), "window": .string("[redacted] [redacted]")]))
    }
}
