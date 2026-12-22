import Darwin
import Dispatch
import Foundation
import MCP

enum MCPHost {
    private static let approvalLimit: Duration = .seconds(120)
    private static let schema = Elicitation.RequestedSchema(properties: ["approve": ["type": "boolean", "title": "Approve this action"]], requiredProperties: ["approve"])

    static func serve() async throws {
        let transport = StdioTransport()
        // Scope signal handling to the stdio command. Closing the transport wakes the
        // SDK even when stdin is idle or stdout is blocked on a disconnected host.
        let signals = [SIGINT, SIGTERM]
            .map { number in
                let previous = signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                source.setEventHandler { Task { await transport.disconnect() } }
                source.resume()
                return (number, previous, source)
            }
        defer {
            for (number, previous, source) in signals {
                source.cancel()
                signal(number, previous)
            }
        }
        let session = try await start(transport: transport, tasks: ServerTasks())
        try await session.wait()
    }

    struct Session: Sendable {
        let server: Server
        let tasks: ServerTasks

        func wait() async throws {
            do {
                try await withTaskCancellationHandler {
                    try await server.waitUntilFinished()
                } onCancel: {
                    Task { await server.stop() }
                }
            } catch {
                await close()
                throw DecisionError("transport_error", "The MCP connection failed.")
            }
            await close()
            try Task.checkCancellation()
        }

        func close() async {
            await server.stop()
            await tasks.close()
        }
    }

    static func start(transport: any Transport, tasks: ServerTasks) async throws -> Session {
        let server = Server(
            name: "computer-decisions", version: productVersion, capabilities: .init(tools: .init()), configuration: .strict, requestStateProtection: .ephemeral(timeToLive: approvalLimit))
        let session = Session(server: server, tasks: tasks)
        let host = HostTransport(transport, tasks: tasks)
        await server.setHandler(for: ListTools.self) { _, _ in .init(tools: ServerTools.tools) }
        await server.setHandler(for: CallTool.self) { params, context in try await call(params, context: context, host: host) }
        do {
            try await server.start(transport: host)
            return session
        } catch {
            await session.close()
            throw DecisionError("transport_error", "Could not start the MCP server.")
        }
    }

    private static func call(_ params: CallTool.Parameters, context: Server.HandlerContext, host: HostTransport) async throws -> CallTool.Result {
        let tasks = host.tasks
        guard ServerTools.tools.contains(where: { $0.name == params.name }) else { throw MCPError.invalidParams(nil) }
        let id = context.requestID.description
        let tool: ToolCall
        do { tool = try ServerTools.parse(params.name, arguments: params.arguments?.mapValues(json) ?? [:]) } catch {
            let failure = JSON.object(["taskId": .string(id), "error": .string("Invalid tool or arguments.")])
            return .error(String(decoding: try failure.encoded(), as: UTF8.self))
        }

        let forms = supportsForms(context)
        if context.isStateless {
            // The SDK verifies and opens requestState, binding it to the tool name
            // and arguments. ServerTasks also checks the nonce against the current
            // ticket, so reusing a task ID cannot revive a previous approval.
            if context.requestState != nil || context.inputResponses != nil {
                guard case .resume = tool, forms, context.requestState != nil else { throw MCPError.invalidParams(nil) }
            } else if case .resume(let taskID) = tool, forms, let review = await tasks.approval(for: taskID) {
                return .inputRequired(.requests(["approval": prompt(review.message, includeMode: true)], requestState: review.nonce))
            }
        }

        try await context.reportProgress(0, total: 1)
        let delivery: String?
        if case .run = tool { delivery = try await host.beginRun(context.requestID) } else { delivery = nil }
        let result = await tasks.call(tool, id: id, nonce: context.requestState, delivery: delivery) { message in
            guard forms, !Task.isCancelled else { return false }
            if context.isStateless {
                guard context.requestState != nil else { return false }
                return approved(context.inputResponses)
            }
            return await elicit(message, context: context)
        }
        do {
            try await context.reportProgress(1, total: 1)
            try Task.checkCancellation()
        } catch {
            if let delivery { await tasks.resolveDelivery(delivery, sent: false) }
            throw error
        }
        return .text(result.text, isError: result.isError)
    }

    private static func supportsForms(_ context: Server.HandlerContext) -> Bool {
        guard context.clientCapabilities?.elicitation?.form != nil else { return false }
        if context.isStateless {
            // The SDK also decodes non-object and unknown-only declarations as
            // form support. Only the original {} or an explicit form object counts.
            guard let raw = context.meta?[MetaKey.clientCapabilities]?.objectValue?["elicitation"]?.objectValue else { return false }
            return raw.isEmpty || raw["form"]?.objectValue != nil
        }
        return context.protocolVersion == Version.v2025_06_18 || context.protocolVersion == Version.v2025_11_25
    }

    private static func prompt(_ message: String, includeMode: Bool) -> InputRequest { .elicitation(.form(message: message, includesMode: includeMode, requestedSchema: schema)) }

    private static func approved(_ replies: [String: InputResponse]?) -> Bool {
        guard let reply = replies?["approval"]?.elicitation, reply.action == .accept else { return false }
        return reply.content?["approve"] == .bool(true)
    }

    private static func elicit(_ message: String, context: Server.HandlerContext) async -> Bool {
        let request = prompt(message, includeMode: context.protocolVersion == Version.v2025_11_25)
        return await withTaskGroup(of: Bool.self) { group in
            // Cancelling the SDK's requestInput also withdraws the outstanding
            // elicitation on the wire, including on timeout and desktop_cancel.
            group.addTask { approved(try? await context.requestInput(["approval": request])) }
            group.addTask {
                try? await Task.sleep(for: approvalLimit)
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }

    private static func json(_ value: MCP.Value) -> JSON {
        switch value {
        case .null: .null
        case .bool(let value): .bool(value)
        case .int(let value): .int(value)
        case .double(let value): .double(value)
        case .string(let value): .string(value)
        case .array(let values): .array(values.map(json))
        case .object(let values): .object(values.mapValues(json))
        }
    }
}

// The SDK owns dispatch, version negotiation, pending requests and cancellation.
// Apply the CLI's stricter wire policy at the transport boundary, before any
// method can execute or diagnostic can quote caller-controlled data.
private actor HostTransport: TransportWrapper {
    nonisolated let wrapped: any Transport
    nonisolated let tasks: ServerTasks
    private let messages = AsyncThrowingStream<Data, any Error>.makeStream()
    private var reader: Task<Void, Never>?
    // Only small, locally encoded rejections and shutdown acknowledgements use
    // this FIFO. Never let a full stdout pipe suspend the sole input reader.
    private let replies = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(256))
    private let drained = AsyncStream<Void>.makeStream()
    private var writer: Task<Void, Never>?
    private var gracefulEnd = false
    private struct Call {
        let id: ID
        var delivery: String?
    }
    private var calls: [ID: Call] = [:]

    init(_ transport: any Transport, tasks: ServerTasks) {
        wrapped = transport
        self.tasks = tasks
    }

    func beginRun(_ id: ID) throws -> String {
        let key = id.taskKey
        guard !Task.isCancelled, calls[key]?.id == id else { throw CancellationError() }
        let nonce = UUID().uuidString
        calls[key]?.delivery = nonce
        return nonce
    }

    func connect() async throws {
        try await wrapped.connect()
        writer = Task {
            defer { drained.continuation.finish() }
            do {
                for await reply in replies.stream {
                    try Task.checkCancellation()
                    try await wrapped.send(reply)
                }
            } catch {
                guard !Task.isCancelled else { return }
                messages.continuation.finish(throwing: error)
                reader?.cancel()
            }
        }
        reader = Task {
            do {
                for try await data in await wrapped.receive() { guard !Task.isCancelled, try await accept(data) else { break } }
                gracefulEnd = !Task.isCancelled
                replies.continuation.finish()
                messages.continuation.finish()
            } catch { messages.continuation.finish(throwing: error) }
        }
    }

    func disconnect() async {
        reader?.cancel()
        replies.continuation.finish()
        if gracefulEnd {
            // Let half-closed clients receive queued errors and the shutdown
            // reply. A partial stdio write may require disconnect, not cancel.
            let timeout = Task {
                try await Task.sleep(for: .milliseconds(250))
                drained.continuation.finish()
            }
            var iterator = drained.stream.makeAsyncIterator()
            _ = await iterator.next()
            timeout.cancel()
        }
        writer?.cancel()
        await wrapped.disconnect()
        await reader?.value
        reader = nil
        writer = nil
        messages.continuation.finish()
    }

    func receive() async -> AsyncThrowingStream<Data, any Error> { messages.stream }

    private func enqueue(_ reply: Data) throws {
        // A peer that exhausts the queue must reconnect: don't silently lose
        // individual responses or allocate an unbounded backlog of tasks.
        guard case .enqueued = replies.continuation.yield(reply) else { throw MCPError.internalError("MCP reply queue exhausted") }
    }

    private func accept(_ data: Data) async throws -> Bool {
        // Enforce the tool's 1 MiB limit per frame without tearing down the
        // session. StdioTransport also bounds unfinished lines at 16 MiB.
        guard data.count <= 1 << 20 else {
            try enqueue(Self.failure(nil, .invalidRequest("Request too large")))
            return true
        }
        let frame: Frame
        do { frame = try JSONDecoder().decode(Frame.self, from: data) } catch {
            // Let the SDK distinguish parse errors from malformed messages.
            messages.continuation.yield(data)
            return true
        }
        switch frame {
        case .reject(let id, let error): try enqueue(Self.failure(id, error))
        case .shutdown(let id):
            if let id {
                let reply = JSON.object(["jsonrpc": .string("2.0"), "id": .init(mcpID: id), "result": .null])
                try enqueue(reply.encoded())
            }
            return false
        case .badReply(let id):
            // A mixed result/error must never be decoded as an approval.
            messages.continuation.yield(try Self.failure(id, .invalidRequest(nil)))
        case .forward(let method, let id):
            if let id, let method {
                let key = id.taskKey
                guard calls[key] == nil else {
                    try enqueue(Self.failure(id, .invalidRequest(nil)))
                    return true
                }
                if method == CallTool.name { calls[key] = Call(id: id) }
                if method == Initialize.name {
                    try initialize(data, id: id)
                    return true
                }
            }
            messages.continuation.yield(data)
        case .cancel(let id):
            let key = id.taskKey
            let call = calls[key]
            if call?.id == id { calls[key] = nil }
            messages.continuation.yield(data)
            if call?.id == id, let delivery = call?.delivery { await tasks.resolveDelivery(delivery, sent: false) }
        }
        return true
    }

    private func initialize(_ data: Data, id: ID) throws {
        guard var request = try? JSON(data: data).object, var params = request["params"]?.object, params["protocolVersion"]?.string != nil, var capabilities = params["capabilities"]?.object else {
            try enqueue(Self.failure(id, .invalidParams(nil)))
            return
        }
        if let declaration = capabilities["elicitation"], declaration.object?.isEmpty != true, declaration["form"].object == nil {
            // URL-only, malformed or unknown capabilities do not authorize a form.
            capabilities["elicitation"] = nil
            params["capabilities"] = .object(capabilities)
            request["params"] = .object(params)
            messages.continuation.yield(try JSON.object(request).encoded())
        } else {
            messages.continuation.yield(data)
        }
    }

    private struct Outgoing: Decodable {
        let id: ID?
        let method: String?
        let error: MCPError?
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        let frame = try JSONDecoder().decode(Outgoing.self, from: data)
        var delivery: String?
        if frame.method == nil, let id = frame.id, let call = calls[id.taskKey], call.id == id {
            delivery = call.delivery
            if delivery == nil { calls[id.taskKey] = nil }
        }
        let payload: Data
        if let error = frame.error {
            let safe: MCPError
            switch error {
            case .parseError: safe = .parseError(nil)
            case .invalidRequest("Server is not initialized"): safe = .serverError(code: -32002, message: "Not initialized")
            case .invalidRequest: safe = .invalidRequest(nil)
            case .methodNotFound: safe = .methodNotFound(nil)
            case .invalidParams: safe = .invalidParams(nil)
            case .unsupportedProtocolVersion(let supported, _): safe = .unsupportedProtocolVersion(supported: supported)
            default: safe = .serverError(code: error.code, message: "MCP request failed")
            }
            payload = try Self.failure(frame.id, safe)
        } else {
            payload = data
        }
        do {
            try await wrapped.send(payload, options: options)
            if let delivery, let id = frame.id, calls[id.taskKey]?.delivery == delivery {
                calls[id.taskKey] = nil
                await tasks.resolveDelivery(delivery, sent: frame.error == nil)
            }
        } catch {
            if let delivery { await tasks.resolveDelivery(delivery, sent: false) }
            if !Task.isCancelled { await wrapped.disconnect() }
            throw error
        }
    }

    private static func failure(_ id: ID?, _ error: MCPError) throws -> Data { try JSONEncoder().encode(Response<Ping>(id: id, error: error)) }

    // Inspect just envelope keys, not the tool payload, on the normal path.
    private enum Frame: Decodable {
        case forward(String?, ID?)
        case reject(ID?, MCPError)
        case badReply(ID)
        case shutdown(ID?)
        case cancel(ID)

        private enum Key: String, CodingKey { case jsonrpc, id, method, params, result, error, arguments, requestId }

        init(from decoder: any Decoder) throws {
            guard let fields = try? decoder.container(keyedBy: Key.self) else {
                self = .reject(nil, .invalidRequest(nil))
                return
            }
            let id = try? fields.decode(ID.self, forKey: .id)
            let version = try? fields.decode(String.self, forKey: .jsonrpc)
            if !fields.contains(.method), fields.contains(.result) || fields.contains(.error) {
                if let id, version != "2.0" || (fields.contains(.result) && fields.contains(.error)) { self = .badReply(id) } else { self = .forward(nil, id) }
                return
            }
            guard version == "2.0", let method = try? fields.decode(String.self, forKey: .method), !fields.contains(.result), !fields.contains(.error), !fields.contains(.id) || id?.validTaskID == true
            else {
                self = .reject(nil, .invalidRequest(nil))
                return
            }
            let params = try? fields.nestedContainer(keyedBy: Key.self, forKey: .params)
            if let id, fields.contains(.params) && params == nil {
                self = .reject(id, .invalidParams(nil))
            } else if method == "shutdown" || (method == "exit" && id == nil) {
                self = .shutdown(id)
            } else if method == CancelledNotification.name, id == nil, let params, let target = try? params.decode(ID.self, forKey: .requestId) {
                self = .cancel(target)
            } else if method == CallTool.name, let id, let params, params.contains(.arguments), (try? params.nestedContainer(keyedBy: Key.self, forKey: .arguments)) == nil {
                self = .reject(id, .invalidParams(nil))
            } else {
                self = .forward(method, id)
            }
        }
    }
}

extension ID {
    // MCP.ID compares exact UTF-8, unlike String. Only task lookup aliases
    // the numeric and string spellings; cancellation still checks the wire ID.
    fileprivate var taskKey: ID { .string(description) }

    fileprivate var validTaskID: Bool {
        switch self {
        case .string(let value): ServerTools.validTaskID(value)
        case .number(let value): (-9_007_199_254_740_991...9_007_199_254_740_991).contains(value)
        }
    }
}

extension JSON {
    fileprivate init(mcpID: ID) {
        switch mcpID {
        case .string(let value): self = .string(value)
        case .number(let value): self = .int(value)
        }
    }
}
