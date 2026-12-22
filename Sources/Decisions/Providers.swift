import Foundation
import Synchronization

protocol DecisionClient: Sendable {
    func request(_ payload: JSON, image: Data?, risk: Bool) async throws -> JSON
    func metrics() async -> [String: JSON]
}

protocol ProviderTransport: Sendable { func send(_ request: URLRequest) async throws -> (status: Int, body: Data) }

final class ProviderHTTP: NSObject, URLSessionTaskDelegate, ProviderTransport {
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    deinit { session.invalidateAndCancel() }

    // Even a same-origin redirect must not replay an API key or screenshot.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }

    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else { return (http.statusCode, Data()) }
        // A decision contains small probability tables, never files. Bound even compressed or chunked responses.
        let limit = 4 * 1024 * 1024
        guard response.expectedContentLength <= limit else { throw URLError(.cannotDecodeContentData) }
        var body = Data()
        if response.expectedContentLength > 0 { body.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in bytes {
            guard body.count < limit else { throw URLError(.cannotDecodeContentData) }
            body.append(byte)
        }
        return (http.statusCode, body)
    }
}

private struct Provider: Sendable {
    let id: String
    private let key: String
    private let gemini: Bool

    init(_ model: ModelSpec, resolve: (String) throws -> String?) throws {
        guard ModelSpec.isPinned(model.id) else { throw DecisionError("unsupported", "Unsupported decision model") }
        id = model.id
        gemini = id.hasPrefix("gemini-")
        let credential = gemini ? "GEMINI_API_KEY" : "TYPESAFE_API_KEY"
        guard Credentials.isValidKey(model.keyEnv), model.keyEnv == credential || model.keyEnv.hasSuffix("_" + credential) else {
            throw DecisionError("config_error", "Invalid API key environment name for the selected provider.")
        }
        guard let key = try resolve(model.keyEnv) else { throw DecisionError("missing_credential", "\(model.keyEnv) unset", "Set the named environment variable before starting the command.") }
        self.key = key
    }

    func reportedModel(_ response: JSON) -> String {
        let reported = response["model"] == .null ? response["modelVersion"] : response["model"]
        guard let name = reported.string, ModelSpec.isPinned(name), name.hasPrefix("gemini-") == gemini else { return id }
        return name
    }

    func makeRequest(_ payload: JSON, image: Data?) throws -> URLRequest {
        let endpoint = gemini ? "https://generativelanguage.googleapis.com/v1beta/decisions" : "https://api.typesafe.ai/v1/systemone"
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: JSON] = ["model": .string(id)]
        if gemini {
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            let state = try Self.text(payload["state"])
            if let image {
                body["input"] = .array([
                    .object(["type": .string("text"), "text": state]), .object(["type": .string("image"), "mime_type": .string("image/png"), "data": .string(image.base64EncodedString())]),
                ])
            } else {
                body["input"] = state
            }
            guard let questions = payload["questions"].object else { throw Self.invalidFormat }
            body["questions"] = .object(try questions.mapValues(Self.geminiQuestion))
        } else {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            body["questions"] = payload["questions"]
            body["state"] = payload["state"]
            if let image {
                try Images.validateJev(image)
                guard var state = payload["state"].object else { throw Self.invalidFormat }
                // Jev expands references anywhere in goal or accessibility text, so never reuse a predictable name.
                let ref = UUID().uuidString.lowercased()
                state["screenshot"] = .string(ref)
                body["state"] = .object(state)
                body["assets"] = .object([ref: .object(["type": .string("image"), "format": .string("png"), "data_base64": .string(image.base64EncodedString())])])
                request.setValue("true", forHTTPHeaderField: "TypeSafe-Danger-Zone-Images")
            }
        }
        request.httpBody = try JSON.object(body).encoded()
        return request
    }

    static let invalidFormat = DecisionError("provider_error", "The provider failed to return a usable decision.", "Check model access, provider status and quota before retrying.")

    private static func text(_ value: JSON) throws -> JSON {
        if case .string = value { return value }
        return .string(String(decoding: try value.encoded(), as: UTF8.self))
    }

    private static func geminiQuestion(_ question: JSON) throws -> JSON {
        var mapped: [String: JSON] = ["type": question["type"], "instructions": try text(question["instructions"])]
        if let criteria = question["criteria"].object {
            var options = try criteria.mapValues(text)
            // Gemini needs two alternatives. The local validator will never execute an abstention.
            if question["type"] == .string("choice"), options.count == 1 { options["abstain"] = .string("No suitable target") }
            mapped["criteria"] = .object(options)
        }
        return .object(mapped)
    }
}

// Only a classified transport or HTTP failure can authorize an alternate; never inspect error text or model answers.
private struct Unavailable: Error { let reason: DecisionError }

actor NativeClient: DecisionClient {
    private let primary: Provider
    private let fallback: Provider?
    private let budget: Budget
    private let transport: any ProviderTransport
    private var selected: Provider
    private var usage: [JSON] = []
    private var fallbacks = 0
    private var visualRequests = 0
    // The synchronous turn emitter reads just this field while the runner owns the sequential decision/risk pair.
    private nonisolated let effectiveModel: Mutex<String>
    nonisolated var actualModel: String { effectiveModel.withLock { $0 } }

    init(model: ModelSpec, fallback: ModelSpec?, budget: Budget) throws {
        try self.init(model: model, fallback: fallback, budget: budget, transport: ProviderHTTP(), resolve: { try Credentials.resolve($0) })
    }

    init(model: ModelSpec, fallback: ModelSpec?, budget: Budget, transport: any ProviderTransport, resolve: (String) throws -> String?) throws {
        self.fallback = try fallback.map { try Provider($0, resolve: resolve) }
        primary = try Provider(model, resolve: resolve)
        selected = primary
        effectiveModel = Mutex(model.id)
        self.budget = budget
        self.transport = transport
    }

    func metrics() -> [String: JSON] {
        ["model": .string(primary.id), "actualModel": .string(actualModel), "usage": .array(usage), "fallbacks": .int(fallbacks), "visualRequests": .int(visualRequests)]
    }

    func request(_ payload: JSON, image: Data?, risk: Bool) async throws -> JSON {
        let questions = payload["questions"]
        let decision = !risk && questions["operation"]["type"] == .string("choice") && questions.object?["destructive"] == nil
        var provider = decision ? primary : selected
        var failover = false
        while true {
            do { return try await attempt(provider, payload: payload, image: image, failover: failover) } catch let failure as Unavailable {
                guard decision, !failover, let fallback else { throw failure.reason }
                provider = fallback
                failover = true
            }
        }
    }

    private func attempt(_ provider: Provider, payload: JSON, image: Data?, failover: Bool) async throws -> JSON {
        try Task.checkCancellation()
        let ticket = try await budget.reserve(model: provider.id, payload: payload, image: image)
        if failover { fallbacks += 1 }
        if image != nil { visualRequests += 1 }
        effectiveModel.withLock { $0 = provider.id }
        let index = usage.count
        usage.append(.null)
        let result: JSON
        do {
            var request = try provider.makeRequest(payload, image: image)
            let timeout = min(30_000, try await budget.remainingMs())
            request.timeoutInterval = Double(timeout) / 1000
            result = try await send(request, timeoutMs: timeout)
        } catch {
            await budget.settle(ticket, usage: nil)
            try await budget.check()
            try Task.checkCancellation()
            if error is EncodingError { throw Provider.invalidFormat }
            throw error
        }
        let raw = result["usage"] == .null ? result["usageMetadata"] : result["usage"]
        let counts = Self.tokenUsage(raw)
        usage[index] = counts
        let reported = provider.reportedModel(result)
        effectiveModel.withLock { $0 = reported }
        await budget.settle(ticket, usage: raw)
        try await budget.check()
        try Task.checkCancellation()
        selected = provider
        return .object(["answers": result["answers"], "model": .string(reported), "usage": counts])
    }

    private func send(_ request: URLRequest, timeoutMs: Int) async throws -> JSON {
        let response: (status: Int, body: Data)
        do {
            // URLRequest's idle timeout resets as data arrives. Bound the entire transfer as well.
            response = try await withThrowingTaskGroup(of: (status: Int, body: Data).self) { [transport] group in
                defer { group.cancelAll() }
                group.addTask { try await transport.send(request) }
                group.addTask {
                    try await Task.sleep(for: .milliseconds(timeoutMs))
                    throw URLError(.timedOut)
                }
                guard let first = try await group.next() else { throw CancellationError() }
                return first
            }
        } catch {
            try Task.checkCancellation()
            let failure = DecisionError("transport_error", "Could not complete the provider request.", "Check network access and the provider's availability.")
            switch (error as? URLError)?.code {
            case .timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed: throw Unavailable(reason: failure)
            default: throw failure
            }
        }
        switch response.status {
        case 200..<300: break
        case 401, 403: throw DecisionError("provider_error", "The provider refused authorization.", "Check the selected model's API key and account permissions.")
        case 408, 429, 500..<600: throw Unavailable(reason: Provider.invalidFormat)
        default: throw Provider.invalidFormat
        }
        guard let result = try? JSON(data: response.body), result["answers"].object != nil else { throw Provider.invalidFormat }
        return result
    }

    private static let tokenFields = [
        "input_tokens", "output_tokens", "total_tokens", "prompt_tokens", "completion_tokens", "inputTokens", "outputTokens", "totalTokens", "inputTokenCount", "outputTokenCount", "promptTokenCount",
        "candidatesTokenCount", "totalTokenCount",
    ]

    private static func tokenUsage(_ usage: JSON) -> JSON {
        guard let fields = usage.object else { return .null }
        var counts: [String: JSON] = [:]
        for field in tokenFields { if let value = fields[field]?.int, (0...9_007_199_254_740_991).contains(value) { counts[field] = .int(value) } }
        return counts.isEmpty ? .null : .object(counts)
    }
}
