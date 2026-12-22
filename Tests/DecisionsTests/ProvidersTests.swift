import Foundation
import Testing

@testable import Decisions

private actor ScriptedHTTP: ProviderTransport {
    enum Response: Sendable {
        case http(Int, String)
        case network(URLError.Code)
        case unclassified
        case waitForCancellation(AsyncStream<Void>.Continuation)
    }

    private let responses: [Response]
    private(set) var requests: [URLRequest] = []

    init(_ responses: [Response]) { self.responses = responses }

    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let index = requests.count
        requests.append(request)
        guard index < responses.count else {
            Issue.record("Unexpected provider attempt")
            throw URLError(.badServerResponse)
        }
        switch responses[index] {
        case .http(let status, let body): return (status, Data(body.utf8))
        case .network(let code): throw URLError(code, userInfo: [NSLocalizedDescriptionKey: "private-marker"])
        case .unclassified: throw NSError(domain: "private-marker", code: 503, userInfo: [NSLocalizedDescriptionKey: "HTTP 503 private-marker"])
        case .waitForCancellation(let started):
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            started.yield(())
            for await _ in stream {}
            // Even an apparent timeout must not switch providers when the caller cancelled the request.
            throw URLError(.timedOut)
        }
    }
}

struct ProvidersTests {
    private let jev = ModelSpec(id: "jev-1.16.0", keyEnv: "WORK_TYPESAFE_API_KEY")
    private let gemini = ModelSpec(id: "gemini-decision-2", keyEnv: "LAB_GEMINI_API_KEY")
    private let png =
        "iVBORw0KGgoAAAANSUhEUgAAARgAAAYgAQAAAACCe29vAAAATUlEQVR4nO3BAQ0AAADCoPdPbQ8HFAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAHRj3IAAAdDSHXYAAAAASUVORK5CYII="
    private let ok = ScriptedHTTP.Response.http(200, #"{"answers":{}}"#)
    private let decision: JSON = .object([
        "state": .object(["goal": .string("Open Downloads")]),
        "questions": .object([
            "operation": .object(["type": .string("choice"), "instructions": .string("Choose"), "criteria": .object(["CLICK": .string("Open"), "DONE": .string("Done")])]),
            "click_target": .object(["type": .string("choice"), "instructions": .object(["operation": .string("CLICK")]), "criteria": .object(["1": .object(["name": .string("Downloads")])])]),
        ]),
    ])
    private let risk: JSON = .object([
        "state": .object(["goal": .string("Open Downloads"), "step": .object(["operation": .string("CLICK"), "element": .string("Downloads")])]),
        "questions": .object(["destructive": .object(["type": .string("noul"), "instructions": .string("Is the step destructive?")])]),
    ])

    private func client(_ http: ScriptedHTTP, model: ModelSpec, fallback: ModelSpec? = nil, budget: Budget = Budget(Options())) throws -> NativeClient {
        try NativeClient(model: model, fallback: fallback, budget: budget, transport: http) { key in ["WORK_TYPESAFE_API_KEY": "fixture-jev", "LAB_GEMINI_API_KEY": "fixture-gemini"][key] }
    }

    private func body(_ request: URLRequest) throws -> JSON {
        let bytes = try #require(request.httpBody)
        return try JSON(data: bytes)
    }

    @Test func jevUsesFreshAssetReferencesAndOnlyOptsIntoImagesWhenRequested() async throws {
        let http = ScriptedHTTP([ok, ok, ok])
        let client = try client(http, model: jev)
        let image = try #require(Data(base64Encoded: png))
        _ = try await client.request(decision, image: image, risk: false)
        _ = try await client.request(risk, image: image, risk: true)
        _ = try await client.request(decision, image: nil, risk: false)
        let requests = await http.requests
        try #require(requests.count == 3)
        let bodies = try requests.map(body)
        #expect(bodies[0]["state"]["screenshot"] != bodies[1]["state"]["screenshot"])
        for (index, original) in [decision, risk, decision].enumerated() {
            let request = requests[index]
            #expect(request.url?.absoluteString == "https://api.typesafe.ai/v1/systemone")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-jev")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == nil)
            #expect(request.timeoutInterval == 30)
            let payload = bodies[index]
            #expect(payload["model"] == .string("jev-1.16.0"))
            #expect(payload["questions"] == original["questions"])
            let header = request.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images")
            if index < 2 {
                #expect(header == "true")
                let ref = try #require(payload["state"]["screenshot"].string)
                #expect(!ref.isEmpty)
                var state = try #require(original["state"].object)
                state["screenshot"] = .string(ref)
                #expect(payload["state"] == .object(state))
                #expect(payload["assets"] == .object([ref: .object(["type": .string("image"), "format": .string("png"), "data_base64": .string(png)])]))
            } else {
                #expect(header == nil)
                #expect(payload.object?["assets"] == nil)
                #expect(payload["state"] == original["state"])
            }
        }
    }

    @Test func geminiSerializesStructuredInstructionsAndAddsOnlyTheMissingAlternative() async throws {
        let http = ScriptedHTTP([ok, ok, ok])
        let client = try client(http, model: gemini)
        let image = try #require(Data(base64Encoded: png))
        _ = try await client.request(decision, image: image, risk: false)
        _ = try await client.request(decision, image: nil, risk: false)
        _ = try await client.request(risk, image: nil, risk: true)
        let requests = await http.requests
        try #require(requests.count == 3)
        for request in requests {
            #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/decisions")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "fixture-gemini")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == nil)
        }
        let visual = try body(requests[0])
        let plain = try body(requests[1])
        #expect(plain["model"] == .string("gemini-decision-2"))
        #expect(plain["input"] == .string(#"{"goal":"Open Downloads"}"#))
        #expect(
            visual["input"] == .array([.object(["type": .string("text"), "text": plain["input"]]), .object(["type": .string("image"), "mime_type": .string("image/png"), "data": .string(png)])]))
        #expect(visual["questions"] == plain["questions"])
        #expect(visual["questions"]["operation"] == decision["questions"]["operation"])
        #expect(
            visual["questions"]["click_target"]
                == .object([
                    "type": .string("choice"), "instructions": .string(#"{"operation":"CLICK"}"#),
                    "criteria": .object(["1": .string(#"{"name":"Downloads"}"#), "abstain": .string("No suitable target")]),
                ]))
        #expect(try body(requests[2])["questions"] == risk["questions"])
    }

    @Test func jevImageLimitsStopBeforeUploadAndDoNotAuthorizeFallback() async throws {
        // A valid 280×1569 PNG is outside Jev's range, but not Gemini's.
        let tall =
            "iVBORw0KGgoAAAANSUhEUgAAARgAAAYhAQAAAABJJ7zKAAAATUlEQVR4nO3BAQEAAACCIP+vbkhAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQFcG3KQAAfHrhkkAAAAASUVORK5CYII="
        let image = try #require(Data(base64Encoded: tall))
        let http = ScriptedHTTP([ok])
        let primary = try client(http, model: jev, fallback: gemini)
        let error = try await #require(throws: DecisionError.self) { try await primary.request(decision, image: image, risk: false) }
        #expect(error.code == "unsupported")
        #expect(error.message.contains("280×1569"))
        #expect(await http.requests.isEmpty)
        let google = try client(http, model: gemini)
        _ = try await google.request(decision, image: image, risk: false)
        let request = try #require(await http.requests.first)
        let input = try #require(try body(request)["input"].array)
        #expect(input.last?["data"] == .string(tall))
    }

    @Test func fallbackAndRiskUseOneAlternateThenReturnToPrimaryWithPerAttemptAccounting() async throws {
        let http = ScriptedHTTP([
            .http(429, "private-marker"), .http(200, #"{"answers":{"operation":{"choice":"CLICK"}},"usageMetadata":{"promptTokenCount":17,"private-marker":42}}"#),
            .http(200, #"{"answers":{"destructive":{"noul":1}},"model":"jev-latest"}"#),
            .http(200, #"{"answers":{},"modelVersion":"jev-1.17.0","usage":{"input_tokens":25,"output_tokens":"private-marker","total_tokens":-1,"inputTokens":9007199254740992}}"#),
        ])
        let budget = Budget(Options())
        let client = try client(http, model: jev, fallback: gemini, budget: budget)
        let image = try #require(Data(base64Encoded: png))
        let choice = try await client.request(decision, image: image, risk: false)
        #expect(choice["answers"]["operation"]["choice"] == .string("CLICK"))
        #expect(choice["model"] == .string(gemini.id))
        #expect(client.actualModel == gemini.id)
        let verdict = try await client.request(risk, image: image, risk: true)
        #expect(verdict["answers"]["destructive"]["noul"] == .int(1))
        #expect(verdict["model"] == .string(gemini.id))
        _ = try await client.request(decision, image: nil, risk: false)
        #expect(client.actualModel == "jev-1.17.0")
        let requests = await http.requests
        let bodies = try requests.map(body)
        try #require(bodies.map { $0["model"].string } == [jev.id, gemini.id, gemini.id, jev.id])
        for index in 1...2 {
            #expect(requests[index].value(forHTTPHeaderField: "Authorization") == nil)
            #expect(requests[index].value(forHTTPHeaderField: "x-goog-api-key") == "fixture-gemini")
            #expect(bodies[index]["input"].array?.last?["data"] == .string(png))
        }
        let summary = await budget.summary()
        #expect(summary["calls"] == .int(4))
        let metrics = await client.metrics()
        #expect(
            metrics == [
                "model": .string(jev.id), "actualModel": .string("jev-1.17.0"), "fallbacks": .int(1), "visualRequests": .int(3),
                "usage": .array([.null, .object(["promptTokenCount": .int(17)]), .null, .object(["input_tokens": .int(25)])]),
            ])
    }

    @Test func riskChecksNeverAskAnotherProviderEvenOnTransientFailure() async throws {
        let http = ScriptedHTTP([ok, .http(503, ""), .http(429, ""), .network(.timedOut)])
        let client = try client(http, model: jev, fallback: gemini)
        _ = try await client.request(decision, image: nil, risk: false)
        for (payload, isRisk) in [(risk, true), (risk, false), (decision, true)] { await #expect(throws: DecisionError.self) { try await client.request(payload, image: nil, risk: isRisk) } }
        let requests = await http.requests
        #expect(try requests.map(body).map { $0["model"].string } == Array(repeating: jev.id, count: 4))
        let metrics = await client.metrics()
        #expect(metrics["fallbacks"] == .int(0))
    }

    @Test func redirectsAreRefusedBeforeCredentialsOrImagesCanBeReplayed() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://api.typesafe.ai/v1/systemone"))
        let task = session.dataTask(with: url)
        let transport = ProviderHTTP()
        for destination in ["https://untrusted.invalid/", "https://api.typesafe.ai/other"] {
            let redirect = try #require(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: ["Location": destination]))
            var proposed = URLRequest(url: try #require(URL(string: destination)))
            proposed.httpMethod = "POST"
            proposed.setValue("Bearer fixture-jev", forHTTPHeaderField: "Authorization")
            let forwarded = await transport.urlSession(session, task: task, willPerformHTTPRedirection: redirect, newRequest: proposed)
            #expect(forwarded == nil)
        }
    }

    @Test func authorizationFormattingTLSAndUnclassifiedFailuresRemainPrivateAndLocal() async throws {
        let cases: [(ScriptedHTTP.Response, String)] = [
            (.http(401, "private-marker"), "provider_error"), (.http(403, "private-marker"), "provider_error"), (.http(307, "private-marker"), "provider_error"),
            (.http(400, "HTTP 503 private-marker"), "provider_error"), (.http(200, "private-marker"), "provider_error"), (.http(200, #"{"answers":"private-marker"}"#), "provider_error"),
            (.http(200, #"{"answers":[]}"#), "provider_error"), (.http(200, #"{"error":"HTTP 503 private-marker"}"#), "provider_error"), (.network(.secureConnectionFailed), "transport_error"),
            (.network(.cancelled), "transport_error"), (.unclassified, "transport_error"),
        ]
        let http = ScriptedHTTP(cases.map { $0.0 })
        let client = try client(http, model: jev, fallback: gemini)
        for (_, code) in cases {
            let error = try await #require(throws: DecisionError.self) { try await client.request(decision, image: nil, risk: false) }
            #expect(error.code == code)
            #expect(!error.message.contains("private"))
            #expect(!error.hint.contains("private"))
        }
        let requests = await http.requests
        #expect(try requests.map(body).map { $0["model"].string } == Array(repeating: jev.id, count: cases.count))
    }

    @Test func transientFailuresNeedConsentAndACallReservationForEachAttempt() async throws {
        var options = Options()
        options.maxCalls = 2
        let budget = Budget(options)
        let http = ScriptedHTTP([.http(502, ""), .http(502, "")])
        let single = try client(http, model: jev, budget: budget)
        let first = try await #require(throws: DecisionError.self) { try await single.request(decision, image: nil, risk: false) }
        #expect(first.code == "provider_error")
        #expect(first.hint.contains("quota"))
        let alternate = try client(http, model: jev, fallback: gemini, budget: budget)
        let second = try await #require(throws: DecisionError.self) { try await alternate.request(decision, image: nil, risk: false) }
        #expect(second.code == "call_limit")
        let metrics = await alternate.metrics()
        #expect(metrics["fallbacks"] == .int(0))
        #expect(metrics["usage"] == .array([.null]))
        let summary = await budget.summary()
        #expect(summary["calls"] == .int(2))
        #expect((summary["estimatedUsd"]?.double ?? 0) > 0)
        let requests = await http.requests
        #expect(try requests.map(body).map { $0["model"].string } == [jev.id, jev.id])
    }

    @Test func timeoutAndSocketFailuresAllowExactlyOneAlternateAndNeverTrustReportedMetadata() async throws {
        let http = ScriptedHTTP([
            .network(.timedOut), .http(200, #"{"answers":{},"model":"private-marker","usage":{"input_tokens":false,"totalTokenCount":2.5}}"#), .network(.networkConnectionLost),
            .http(408, "private-marker"),
        ])
        let client = try client(http, model: gemini, fallback: jev)
        let response = try await client.request(decision, image: nil, risk: false)
        #expect(response["model"] == .string(jev.id))
        #expect(response["usage"] == .null)
        let error = try await #require(throws: DecisionError.self) { try await client.request(decision, image: nil, risk: false) }
        #expect(error.code == "provider_error")
        let requests = await http.requests
        #expect(try requests.map(body).map { $0["model"].string } == [gemini.id, jev.id, gemini.id, jev.id])
    }

    @Test func actualUsageCanExceedSpendLimitBeforeTheDecisionIsReturned() async throws {
        var options = Options()
        options.maxUSD = 0.01
        options.timeoutMs = 5_000
        let budget = Budget(options)
        let http = ScriptedHTTP([.http(200, #"{"answers":{},"usageMetadata":{"promptTokenCount":1000000}}"#)])
        let client = try client(http, model: gemini, fallback: jev, budget: budget)
        let error = try await #require(throws: DecisionError.self) { try await client.request(decision, image: nil, risk: false) }
        #expect(error.code == "spend_limit")
        let summary = await budget.summary()
        #expect(summary["estimatedUsd"]?.double == 0.1)
        let requests = await http.requests
        try #require(requests.count == 1)
        #expect(requests[0].timeoutInterval > 0 && requests[0].timeoutInterval <= 5)
    }

    @Test func callerCancellationCannotAuthorizeFallback() async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let http = ScriptedHTTP([.waitForCancellation(signal)])
        let client = try client(http, model: jev, fallback: gemini)
        let request = Task {
            defer { signal.finish() }
            return try await client.request(decision, image: nil, risk: false)
        }
        for await _ in started { break }
        request.cancel()
        await #expect(throws: CancellationError.self) { try await request.value }
        let requests = await http.requests
        #expect(requests.count == 1)
        let metrics = await client.metrics()
        #expect(metrics["fallbacks"] == .int(0))
    }

    @Test func startupRequiresScopedCredentialsForBothProvidersBeforeAnyRequest() throws {
        let http = ScriptedHTTP([])
        let missing = try #require(throws: DecisionError.self) {
            try NativeClient(model: jev, fallback: gemini, budget: Budget(Options()), transport: http) { key in ["WORK_TYPESAFE_API_KEY": "fixture-jev", "GEMINI_API_KEY": "fixture-default"][key] }
        }
        #expect(missing.code == "missing_credential")
        #expect(missing.message == "LAB_GEMINI_API_KEY unset")
        for invalid in [ModelSpec(id: jev.id, keyEnv: gemini.keyEnv), ModelSpec(id: gemini.id, keyEnv: jev.keyEnv), ModelSpec(id: "private-marker", keyEnv: jev.keyEnv)] {
            let error = try #require(throws: DecisionError.self) {
                try NativeClient(model: invalid, fallback: nil, budget: Budget(Options()), transport: http) { _ in
                    Issue.record("An invalid provider must not resolve any credential")
                    return nil
                }
            }
            #expect(!error.message.contains("private-marker"))
        }
    }
}
