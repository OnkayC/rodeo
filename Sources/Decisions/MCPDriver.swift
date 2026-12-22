import Darwin
import Foundation
import MCP
import System

// Decode directly into the backend's JSON model. This preserves driver extensions and
// avoids encoding and decoding a screenshot again after the SDK dispatches the reply.
private enum DriverToolCall: MCP.Method {
    static let name = CallTool.name
    struct Parameters: Codable, Hashable, Sendable {
        let name: String
        let arguments: [String: JSON]
    }
    typealias Result = JSON
}

actor MCPDriver {
    private let connection: Connection
    private var closing: Task<Void, Never>?

    private init(_ connection: Connection) { self.connection = connection }

    deinit { if closing == nil { Task { [connection] in await connection.stop() } } }

    static func connect(_ driver: String) async throws -> MCPDriver { try await connect(driver, environment: ProcessInfo.processInfo.environment) }

    static func connect(_ driver: String, environment: [String: String], timeout: Duration? = nil) async throws -> MCPDriver {
        try Task.checkCancellation()
        let connection = try Connection(driver, environment: environment, timeout: timeout)
        let session = MCPDriver(connection)
        let info: Client.ConnectionInfo
        do { info = try await connection.client.connect(transport: connection.transport) } catch {
            await session.close()
            throw connection.failure(error, method: "initialize")
        }
        guard info.protocolVersion == Version.v2025_06_18 || info.protocolVersion == Version.v2025_11_25, info.capabilities.tools != nil else {
            await session.close()
            throw DecisionError("unsupported", "Incompatible \(connection.bin) MCP protocol or tool capabilities.")
        }
        return session
    }

    func close() async {
        if let closing { return await closing.value }
        // Share cleanup between callers, even when the initiating task was cancelled.
        let task = Task { [connection] in await connection.stop() }
        closing = task
        await task.value
    }

    func call(_ name: String, _ arguments: [String: JSON] = [:]) async throws -> JSON {
        let result = try await request(name, arguments)
        if connection.bin == "yab" { try Self.checkYabStatus(result) } else if result["isError"].bool == true { throw DecisionError("backend_error", "\(connection.bin) tool failed.") }
        return result
    }

    /// Record ownership only from a leading tab header, then call `checkYabStatus`
    /// before using this reply. Even a refused navigation can leave a new tab to close.
    func openYab(_ url: String) async throws -> JSON {
        guard connection.bin == "yab" else { throw DecisionError("unsupported", "Not a Yab session.") }
        return try await request("open", ["url": .string(url)])
    }

    private func request(_ name: String, _ arguments: [String: JSON]) async throws -> JSON {
        let bin = connection.bin
        guard closing == nil else { throw DecisionError("transport_error", "\(bin) connection closed.") }
        let result: JSON
        do {
            result = try await connection.client.perform(DriverToolCall.request(.init(name: name, arguments: arguments)))
            // A completed open must hand its tab header to the owner before checking cancellation.
            if bin != "yab" || name != "open" { try Task.checkCancellation() }
        } catch {
            // The SDK cancels the individual request. Yab still needs this connection
            // to close its owned tab, even if a request failed or timed out.
            if bin != "yab" { await close() }
            throw connection.failure(error, method: DriverToolCall.name)
        }
        guard let fields = result.object, result["content"].array != nil, fields["structuredContent"] == nil || result["structuredContent"].object != nil,
            fields["isError"] == nil || result["isError"].bool != nil
        else { throw DecisionError("backend_error", "Invalid \(bin) tool response.") }
        return result
    }

    // Yab reports stops both in normal responses and in tool errors. Never
    // include the explanation: it can contain private text from the user's page.
    static func checkYabStatus(_ result: JSON) throws {
        // A needs_user status can accompany a more specific reason in another part.
        let refusal = DecisionError("safety_stop", "Yab refused the request.")
        let failure = DecisionError("backend_error", "Yab tool failed.")
        let status = result["structuredContent"]["status"].string
        if status == "refused" || status == "denied" || status == "blocked" { throw refusal }
        var needsUser = status == "needs_user"
        var needsInput = false
        var needsApproval = false
        var needsAuthentication = false
        var failed = result["isError"].bool == true || status == "failed" || status == "error"
        for part in result["content"].array ?? [] where part["type"].string == "text" {
            guard let text = part["text"].string else { continue }
            if text.range(of: #"(?im)^[ \t]*(?:status:\s*)?(?:refused|denied|blocked)\b"#, options: .regularExpression) != nil { throw refusal }
            if text.range(of: #"(?im)^[ \t]*needs:"#, options: .regularExpression) != nil {
                needsInput = true
                if text.range(of: #"(?im)^[ \t]*needs:[ \t]*(?:(?:a[ \t]+)?password\b|[^\r\n]*\bsign_in\b)"#, options: .regularExpression) != nil { needsAuthentication = true }
                if text.range(of: #"(?im)^[ \t]*needs:[ \t]*(?:user[ \t]+)?(?:approval|permission|consent)\b"#, options: .regularExpression) != nil { needsApproval = true }
            }
            if text.range(of: #"(?im)^[ \t]*status:\s*needs_user\b"#, options: .regularExpression) != nil { needsUser = true }
            if text.range(of: #"(?im)^[ \t]*(?:error:|status:\s*(?:error|failed)\b)"#, options: .regularExpression) != nil { failed = true }
        }
        if needsAuthentication { throw DecisionError("authentication_required", "Yab requires sign-in.", "Use Yab’s sign_in with user consent or handoff to the user. Never type a password.") }
        if needsApproval { throw DecisionError("permission_denied", "Yab requires user approval.", "Review the browser access request in Yab.") }
        if needsInput { throw DecisionError("safety_stop", "Yab requires user input.") }
        if needsUser { throw DecisionError("permission_denied", "Yab requires user intervention.", "Check Yab before continuing.") }
        if failed { throw failure }
    }

    private struct Connection: Sendable {
        let bin: String
        let client: Client
        let transport: StdioTransport
        private let process: Process
        private let input: FileHandle
        private let output: FileHandle
        private let exit: AsyncStream<Void>

        init(_ driver: String, environment: [String: String], timeout: Duration?) throws {
            let arguments: [String]
            switch driver {
            case "cua":
                bin = "cua-driver"
                arguments = ["mcp", "--direct", "--legacy-mcp"]
            case "yab":
                bin = "yab"
                arguments = ["mcp"]
            default: throw DecisionError("unsupported", "Unsupported MCP driver.")
            }
            // Yab may wait for the user to approve browser access. Do not discover
            // stateless protocols or automatically repeat a desktop action.
            let deadline = timeout ?? .seconds(driver == "yab" ? 180 : 30)
            client = Client(
                name: "computer-decisions", version: "0.1.0",
                configuration: .init(isStrict: true, protocolMode: .handshake, multiRoundTrip: .init(isEnabled: false), connectTimeout: deadline, requestTimeout: RequestTimeout(deadline)))
            let env = DriverProcess.environment(environment)
            let stdin = Pipe()
            let stdout = Pipe()
            input = stdout.fileHandleForReading
            output = stdin.fileHandleForWriting
            // A 16 MiB capture takes 21⅓ MiB in base64, plus the JSON-RPC envelope.
            transport = StdioTransport(input: FileDescriptor(rawValue: input.fileDescriptor), output: FileDescriptor(rawValue: output.fileDescriptor), maximumMessageLength: 24 << 20)
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            exit = stream
            process = Process()
            process.arguments = arguments
            process.environment = env
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { _ in continuation.finish() }
            do {
                process.executableURL = try DriverProcess.executable(bin, environment: env)
                try process.run()
            } catch { throw DecisionError("backend_error", "\(bin) could not start.", "Check that \(bin) is on PATH.") }
        }

        func failure(_ error: any Error, method: String) -> any Error {
            if error is CancellationError || Task.isCancelled { return CancellationError() }
            if error is RequestTimeoutError { return DecisionError("transport_error", "\(bin) \(method) timed out.") }
            return DecisionError("transport_error", "\(bin) MCP transport failed.", "Run computer-decisions doctor to check the driver.")
        }

        func stop() async {
            await client.disconnect()
            // The SDK borrows the descriptors. Wait for its dispatch sources to stop
            // even if an EOF concurrently detached the transport from the client.
            await transport.disconnect()
            try? output.close()
            try? input.close()
            guard process.isRunning else { return }
            process.terminate()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await _ in exit {} }
                group.addTask {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
                await group.next()
                group.cancelAll()
            }
        }
    }
}
