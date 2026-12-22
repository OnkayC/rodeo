import Foundation
import MCP
import System
import Testing

@testable import Decisions

struct MCPHostTests {
    // Suspend a particular frame before writing any bytes. A cancelled send
    // or a transport disconnect wakes it, just as with a full stdio pipe.
    private actor StalledWriter: TransportWrapper {
        nonisolated let wrapped: any Transport
        private let matches: @Sendable (JSON) -> Bool
        private let blocked = AsyncStream<Bool>.makeStream()
        private let disconnected = AsyncStream<Void>.makeStream()

        init(_ wrapped: any Transport, matches: @escaping @Sendable (JSON) -> Bool) {
            self.wrapped = wrapped
            self.matches = matches
        }

        func waitForStall() async throws {
            var iterator = blocked.stream.makeAsyncIterator()
            let started = await iterator.next()
            try #require(started == true)
        }

        func send(_ data: Data, options: TransportSendOptions) async throws {
            if matches(try JSON(data: data)) {
                blocked.continuation.yield(true)
                var iterator = disconnected.stream.makeAsyncIterator()
                _ = await iterator.next()
                throw CancellationError()
            }
            try await wrapped.send(data, options: options)
        }

        func disconnect() async {
            blocked.continuation.finish()
            disconnected.continuation.finish()
            await wrapped.disconnect()
        }
    }

    // Exercise the actual SDK server and stdio framing. The peer speaks raw JSON
    // so it can deliberately violate the protocol, including during approval.
    private struct Peer: Sendable {
        let transport: StdioTransport
        let meta: [String: JSON]
        let writer: StalledWriter?

        func send(_ fields: [String: JSON]) async throws {
            var message = fields
            message["jsonrpc"] = .string("2.0")
            try await transport.send(JSON.object(message).encoded())
        }

        func request(_ id: JSON, _ method: String, _ params: [String: JSON] = [:]) async throws {
            var fields = params
            if !meta.isEmpty { fields["_meta"] = .object(meta) }
            try await send(["id": id, "method": .string(method), "params": .object(fields)])
        }

        func next() async throws -> JSON {
            var iterator = await transport.receive().makeAsyncIterator()
            let bytes = try await iterator.next()
            let data = try #require(bytes)
            let wire = String(decoding: data, as: UTF8.self)
            #expect(!wire.contains("private-marker"))
            #expect(!wire.contains("confirmationCode"))
            #expect(!wire.contains(String(repeating: "a", count: 64)))
            let message = try JSON(data: data)
            #expect(message["jsonrpc"] == .string("2.0"))
            return message
        }

        func reply(_ id: JSON) async throws -> JSON {
            let message = try await next()
            try #require(message.object?["id"] == id)
            #expect((message.object?["result"] != nil) != (message.object?["error"] != nil))
            return message
        }

        func result(_ id: JSON, failed: Bool = false) async throws -> JSON {
            let response = try await reply(id)["result"]
            #expect((response["isError"].bool ?? false) == failed)
            let content = try #require(response["content"].array)
            try #require(content.count == 1)
            #expect(content[0]["type"] == .string("text"))
            let text = try #require(content[0]["text"].string)
            return try JSON(data: Data(text.utf8))
        }

        func initialize(_ revision: String = "2025-11-25", capabilities: [String: JSON] = [:]) async throws {
            try await request(
                .int(0), "initialize",
                ["protocolVersion": .string(revision), "capabilities": .object(capabilities), "clientInfo": .object(["name": .string("offline-test"), "version": .string("1")])])
            let hello = try await reply(.int(0))["result"]
            #expect(hello["protocolVersion"] == .string(revision))
            #expect(hello["serverInfo"]["name"] == .string("computer-decisions"))
            #expect(hello["serverInfo"]["version"] == .string(productVersion))
            #expect(hello["capabilities"]["tools"].object != nil)
            try await send(["method": .string("notifications/initialized")])
        }

        func review() async throws {
            let arguments: [String: JSON] = ["app": .string("Mail"), "windowId": .string("42"), "goal": .string("Send private-marker")]
            try await request(.int(17), "tools/call", ["name": .string("desktop_run"), "arguments": .object(arguments)])
            let refusal = try await result(.int(17), failed: true)
            try #require(refusal["resumable"] == .bool(true))
            #expect(refusal["taskId"] == .string("17"))
        }

        func resume(id: Int = 18, extra: [String: JSON] = [:]) async throws {
            var params = extra
            params["name"] = .string("desktop_resume")
            params["arguments"] = .object(["taskId": .string("17")])
            try await request(.int(id), "tools/call", params)
        }
    }

    private func withPeer(tasks: ServerTasks, stateless: Bool = false, stall: (@Sendable (JSON) -> Bool)? = nil, _ exercise: (Peer) async throws -> Void) async throws {
        let input = Pipe()
        let output = Pipe()
        defer { withExtendedLifetime((input, output)) {} }
        let client = StdioTransport(input: FileDescriptor(rawValue: output.fileHandleForReading.fileDescriptor), output: FileDescriptor(rawValue: input.fileHandleForWriting.fileDescriptor))
        let server = StdioTransport(input: FileDescriptor(rawValue: input.fileHandleForReading.fileDescriptor), output: FileDescriptor(rawValue: output.fileHandleForWriting.fileDescriptor))
        let writer = stall.map { StalledWriter(server, matches: $0) }
        let transport: any Transport = if let writer { writer } else { server }
        let session = try await MCPHost.start(transport: transport, tasks: tasks)
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            Issue.record("Timed out waiting for the MCP host")
            await client.disconnect()
            await writer?.disconnect()
            await session.close()
        }
        defer { timeout.cancel() }
        do {
            try await client.connect()
            let meta: [String: JSON] = [
                "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"), "io.modelcontextprotocol/clientCapabilities": .object(["elicitation": .object(["form": .object([:])])]),
            ]
            try await exercise(Peer(transport: client, meta: stateless ? meta : [:], writer: writer))
            await client.disconnect()
            try input.fileHandleForWriting.close()
            try await session.wait()
        } catch {
            await client.disconnect()
            await session.close()
            throw error
        }
    }

    private func reviewTasks() -> ServerTasks {
        ServerTasks(execute: { options, emit in
            let code = String(repeating: "a", count: 64)
            if options.confirmOnly {
                #expect(options.confirmAction == code)
                #expect(options.app == "Mail" && options.windowID == "42")
                emit(["schemaVersion": .int(1), "command": .string("run"), "type": .string("result"), "verified": .bool(true), "stop": .string("done")])
                return true
            }
            emit([
                "schemaVersion": .int(1), "command": .string("run"), "type": .string("result"), "code": .string("safety_stop"), "stop": .string("confirm: hard to undo (destructive 1.00)"),
                "confirmationCode": .string(code), "screen": .object(["app": .string("Mail"), "window": .string("Draft"), "window_id": .string("w-42"), "surface": .string("window")]),
                "candidate": .object(["operation": .string("CLICK"), "target": .string("Send"), "confidence": .double(0.99)]),
            ])
            return false
        })
    }

    @Test(arguments: ["2025-06-18", "2025-11-25"]) func handshakeAndDiscovery(revision: String) async throws {
        try await withPeer(tasks: reviewTasks()) { peer in
            try await peer.initialize(revision)
            try await peer.request(.string("discover"), "tools/list")
            let list = try await peer.reply(.string("discover"))
            let tools = try #require(list["result"]["tools"].array)
            #expect(Set(tools.compactMap { $0["name"].string }) == ["desktop_inspect", "desktop_run", "desktop_cancel", "desktop_resume"])
            for tool in tools {
                #expect(tool["description"].string?.isEmpty == false)
                #expect(tool["inputSchema"]["type"] == .string("object"))
            }
            try await peer.request(.int(9), "shutdown")
            let reply = try await peer.reply(.int(9))
            #expect(reply.object?["result"] == .null)
        }
    }

    @Test func malformedMessagesAreIsolatedAndRedacted() async throws {
        try await withPeer(tasks: reviewTasks()) { peer in
            try await peer.request(.int(4), "tools/list")
            let early = try await peer.reply(.int(4))
            #expect(early["error"]["code"] == .int(-32002))
            try await peer.initialize()
            for (raw, code) in [(#"{"private-marker":"#, -32700), ("null", -32600), ("[]", -32600)] {
                try await peer.transport.send(Data(raw.utf8))
                let response = try await peer.reply(.null)
                #expect(response["error"]["code"] == .int(code))
            }
            try await peer.transport.send(Data(repeating: 65, count: (1 << 20) + 1))
            let oversized = try await peer.reply(.null)
            #expect(oversized["error"]["code"] == .int(-32600))
            try await peer.request(.int(1), "unknown/private-marker")
            let unknown = try await peer.reply(.int(1))
            #expect(unknown["error"]["code"] == .int(-32601))
            try await peer.request(.string("private-marker\n"), "ping")
            let invalid = try await peer.reply(.null)
            #expect(invalid["error"]["code"] == .int(-32600))
            try await peer.request(.int(2), "tools/call", ["name": .string("desktop_run"), "arguments": .array([.string("private-marker")])])
            let malformed = try await peer.reply(.int(2))
            #expect(malformed["error"]["code"] == .int(-32602))
            try await peer.request(.int(3), "tools/call", ["name": .string("desktop_resume"), "arguments": .object(["taskId": .string("17"), "private-marker": .bool(true)])])
            let refused = try await peer.result(.int(3), failed: true)
            #expect(refused["taskId"] == .string("3"))
            try await peer.send(["method": .string("notifications/cancelled"), "params": .object(["requestId": .int(1)])])
            try await peer.send(["method": .string("notifications/unknown")])
            try await peer.request(.string("alive"), "ping")
            let ping = try await peer.reply(.string("alive"))
            #expect(ping["result"] == .object([:]))
        }
    }

    @Test func reportsTokenScopedProgressAndRecoversAfterToolFailure() async throws {
        let tasks = ServerTasks(execute: { options, emit in
            #expect(options.app == "Demo Editor" && options.backend == "agent-desktop" && options.windowID == "w-17")
            if options.command == "run" { throw DecisionError("missing_credential", "GEMINI_API_KEY unset") }
            emit(["schemaVersion": .int(1), "type": .string("inspect"), "command": .string("inspect"), "windowId": .string("w-17"), "controls": .array([.object(["name": .string("Open")])])])
            return true
        })
        try await withPeer(tasks: tasks) { peer in
            try await peer.initialize()
            var args: [String: JSON] = [
                "app": .string("Demo Editor"), "backend": .string("agent-desktop"), "windowId": .string("w-17"), "goal": .string("Open private-marker"), "model": .string("gemini"),
            ]
            try await peer.request(.int(1), "tools/call", ["name": .string("desktop_run"), "arguments": .object(args)])
            let failed = try await peer.result(.int(1), failed: true)
            #expect(failed["taskId"] == .string("1"))
            #expect(failed["events"].array?.first?["code"] == .string("missing_credential"))
            args["goal"] = nil
            args["model"] = nil
            try await peer.request(.string("read"), "tools/call", ["name": .string("desktop_inspect"), "arguments": .object(args), "_meta": .object(["progressToken": .int(94)])])
            for step in 0...1 {
                let progress = try await peer.next()
                #expect(progress["method"] == .string("notifications/progress"))
                #expect(progress["params"]["progressToken"] == .int(94))
                #expect(progress["params"]["progress"] == .int(step))
            }
            let inspected = try await peer.result(.string("read"))
            #expect(inspected["events"].array?.first?["controls"].array?.first?["name"] == .string("Open"))
        }
    }

    enum Stall: CaseIterable, Sendable { case none, rejection, shutdown }

    @Test(arguments: Stall.allCases) func eofCancelsAndDrainsActiveWork(stall: Stall) async throws {
        let (events, writer) = AsyncStream<String>.makeStream()
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            writer.finish()
        }
        defer { deadline.cancel() }
        let tasks = ServerTasks(execute: { _, _ in
            writer.yield("started")
            defer {
                writer.yield(Task.isCancelled ? "cancelled" : "completed")
                writer.finish()
            }
            try await Task.sleep(for: .seconds(10))
            return true
        })
        var iterator = events.makeAsyncIterator()
        let block: @Sendable (JSON) -> Bool = { frame in
            switch stall {
            case .none: false
            case .rejection: frame["error"]["code"] == .int(-32600)
            case .shutdown: frame["id"] == .int(8) && frame.object?["result"] == .null
            }
        }
        try await withPeer(tasks: tasks, stall: stall == .none ? nil : block) { peer in
            try await peer.initialize()
            try await peer.request(.int(7), "tools/call", ["name": .string("desktop_inspect"), "arguments": .object(["app": .string("Mail")])])
            // Wait until the task is running, then let the peer close stdin.
            let first = await iterator.next()
            try #require(first == "started")
            if stall != .none {
                if stall == .rejection { try await peer.request(.string("invalid\n"), "ping") } else { try await peer.request(.int(8), "shutdown") }
                let stalled = try #require(peer.writer)
                try await stalled.waitForStall()
            }
        }
        let last = await iterator.next()
        #expect(last == "cancelled")
    }

    @Test func cancellingDuringFinalProgressRevokesConfirmation() async throws {
        let tasks = reviewTasks()
        let finalProgress: @Sendable (JSON) -> Bool = { $0["method"] == .string("notifications/progress") && $0["params"]["progress"] == .int(1) }
        try await withPeer(tasks: tasks, stall: finalProgress) { peer in
            try await peer.initialize(capabilities: ["elicitation": .object([:])])
            let arguments: [String: JSON] = ["app": .string("Mail"), "windowId": .string("42"), "goal": .string("Send private-marker")]
            try await peer.request(.int(17), "tools/call", ["name": .string("desktop_run"), "arguments": .object(arguments), "_meta": .object(["progressToken": .int(94)])])
            let initial = try await peer.next()
            try #require(initial["params"]["progress"] == .int(0))
            let stalled = try #require(peer.writer)
            try await stalled.waitForStall()
            #expect(await tasks.approval(for: "17") == nil)
            try await peer.send(["method": .string("notifications/cancelled"), "params": .object(["requestId": .int(17)])])
            // A ping orders the cancellation on the wire, but the cancelled
            // handler can still be unwinding on another task.
            try await peer.request(.int(20), "ping")
            let ping = try await peer.reply(.int(20))
            try #require(ping["result"] == .object([:]))
            let deadline = ContinuousClock.now + .seconds(1)
            while await tasks.approval(for: "17") != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try await peer.resume()
            let response = try await peer.next()
            #expect(response["method"] != .string("elicitation/create"))
            #expect(response["id"] == .int(18))
            #expect(response["result"]["isError"] == .bool(true))
        }
    }

    @Test func canonicallyEquivalentRequestIDsRemainDistinctDuringApproval() async throws {
        try await withPeer(tasks: reviewTasks()) { peer in
            try await peer.initialize(capabilities: ["elicitation": .object([:])])
            try await peer.review()
            let composed = "Caf\u{e9}"
            let decomposed = "Cafe\u{301}"
            try await peer.request(.string(composed), "tools/call", ["name": .string("desktop_resume"), "arguments": .object(["taskId": .string("17")])])
            let prompt = try await peer.next()
            try #require(prompt["method"] == .string("elicitation/create"))
            try await peer.request(.string(decomposed), "ping")
            let ping = try await peer.reply(.string(decomposed))
            #expect(ping["id"].string?.utf8.elementsEqual(decomposed.utf8) == true)
            #expect(ping["result"] == .object([:]))
            try await peer.send(["id": prompt["id"], "result": .object(["action": .string("decline")])])
            let refusal = try await peer.result(.string(composed), failed: true)
            #expect(refusal["taskId"] == .string("17"))
        }
    }

    @Test(arguments: ["2025-06-18", "2025-11-25"]) func onlyExplicitBooleanApprovalResumes(revision: String) async throws {
        try await withPeer(tasks: reviewTasks()) { peer in
            let forms: JSON = revision == "2025-06-18" ? .object([:]) : .object(["form": .object([:])])
            try await peer.initialize(revision, capabilities: ["elicitation": forms])
            let attempts: [(String, JSON, Bool, Bool)] = [
                ("accept", .string("true"), false, false), ("accept", .int(1), false, false), ("decline", .bool(true), false, false), ("accept", .bool(true), true, false),
                ("accept", .bool(true), false, true),
            ]
            for (action, answer, mixed, accepted) in attempts {
                try await peer.review()
                try await peer.resume()
                let prompt = try await peer.next()
                try #require(prompt["method"] == .string("elicitation/create"))
                #expect(prompt["params"]["message"].string?.contains("Send") == true)
                #expect(prompt["params"].object?["mode"] == (revision == "2025-06-18" ? nil : JSON.string("form")))
                let schema = prompt["params"]["requestedSchema"]
                #expect(schema["properties"]["approve"]["type"] == .string("boolean"))
                #expect(schema["required"] == .array([.string("approve")]))
                var reply: [String: JSON] = ["id": prompt["id"], "result": .object(["action": .string(action), "content": .object(["approve": answer])])]
                if mixed { reply["error"] = .object(["code": .int(-32603), "message": .string("private-marker")]) }
                try await peer.send(reply)
                let result = try await peer.result(.int(18), failed: !accepted)
                #expect((result["events"].array?.first?["verified"] == .bool(true)) == accepted)
                try await peer.resume(id: 19)
                let replay = try await peer.result(.int(19), failed: true)
                #expect(replay["error"].string != nil)
            }
        }
    }

    @Test(arguments: [JSON.null, .object(["url": .object([:])]), .object(["unknown": .object([:])]), .bool(true)]) func noApprovalWithoutFormSupport(declaration: JSON) async throws {
        try await withPeer(tasks: reviewTasks()) { peer in
            try await peer.initialize(capabilities: declaration == .null ? [:] : ["elicitation": declaration])
            try await peer.review()
            try await peer.resume()
            let result = try await peer.result(.int(18), failed: true)
            #expect(result["taskId"] == .string("17"))
        }
    }

    @Test func desktopCancelAndTheCancelledCallEachGetTheirOwnReply() async throws {
        try await withPeer(tasks: reviewTasks()) { peer in
            try await peer.initialize(capabilities: ["elicitation": .object([:])])
            try await peer.review()
            try await peer.resume()
            let prompt = try await peer.next()
            try #require(prompt["method"] == .string("elicitation/create"))
            try await peer.request(.int(19), "tools/call", ["name": .string("desktop_cancel"), "arguments": .object(["taskId": .string("17")])])
            // The withdrawal and two independent tool replies can race.
            var replies = [Int: JSON]()
            for _ in 0..<3 {
                let frame = try await peer.next()
                if frame["method"] == .string("notifications/cancelled") {
                    #expect(frame["params"]["requestId"] == prompt["id"])
                } else {
                    let id = try #require(frame["id"].int)
                    replies[id] = frame["result"]
                }
            }
            #expect(replies[18]?["isError"] == .bool(true))
            let text = try #require(replies[19]?["content"].array?.first?["text"].string)
            #expect(try JSON(data: Data(text.utf8)) == .object(["taskId": .string("17"), "cancelled": .bool(true)]))
        }
    }

    @Test func cancellationWithdrawsOnlyTheMatchingElicitation() async throws {
        try await withPeer(tasks: reviewTasks()) { peer in
            try await peer.initialize(capabilities: ["elicitation": .object([:])])
            try await peer.review()
            try await peer.resume()
            let prompt = try await peer.next()
            try #require(prompt["method"] == .string("elicitation/create"))
            try await peer.send(["method": .string("notifications/cancelled"), "params": .object(["requestId": .string("18")])])
            try await peer.request(.string("18"), "ping")
            let duplicate = try await peer.reply(.string("18"))
            #expect(duplicate["error"]["code"] == .int(-32600))
            try await peer.send(["method": .string("notifications/cancelled"), "params": .object(["requestId": .int(18)])])
            let withdrawal = try await peer.next()
            #expect(withdrawal["method"] == .string("notifications/cancelled"))
            #expect(withdrawal["params"]["requestId"] == prompt["id"])
            try await peer.send(["id": prompt["id"], "result": .object(["action": .string("accept"), "content": .object(["approve": .bool(true)])])])
            try await peer.request(.int(21), "ping")
            let ping = try await peer.reply(.int(21))
            #expect(ping["result"] == .object([:]))
        }
    }

    @Test func statelessApprovalIsBoundToOneTicketEvenWhenTaskIDIsReused() async throws {
        try await withPeer(tasks: reviewTasks(), stateless: true) { peer in
            try await peer.request(.int(0), "server/discover")
            let discovery = try await peer.reply(.int(0))
            #expect(discovery["result"]["supportedVersions"].array?.contains(.string("2026-07-28")) == true)
            try await peer.review()
            let input: JSON = .object(["approval": .object(["action": .string("accept"), "content": .object(["approve": .bool(true)])])])
            try await peer.resume(id: 20, extra: ["inputResponses": input])
            let forged = try await peer.reply(.int(20))
            #expect(forged["error"]["code"] == .int(-32602))
            try await peer.resume()
            let prompt = try await peer.reply(.int(18))["result"]
            #expect(prompt["resultType"] == .string("input_required"))
            #expect(prompt["inputRequests"]["approval"]["method"] == .string("elicitation/create"))
            let state = try #require(prompt["requestState"].string)
            let retry: [String: JSON] = ["requestState": .string(state), "inputResponses": input]
            try await peer.resume(id: 22, extra: retry)
            let approved = try await peer.result(.int(22))
            #expect(approved["events"].array?.first?["verified"] == .bool(true))
            try await peer.review()
            try await peer.resume(id: 23, extra: retry)
            let replay = try await peer.result(.int(23), failed: true)
            #expect(replay["error"].string != nil)
        }
    }
}
