import Foundation
import Testing

@testable import Decisions

// Speak newline-delimited JSON-RPC directly: sharing the server's SDK client
// would hide protocol drift and unwanted output on stdout.
private struct StdioClient {
    let input: FileHandle
    let output: FileHandle

    func send(_ method: String, id: JSON? = nil, params: [String: JSON]? = nil) throws {
        var message: [String: JSON] = ["jsonrpc": .string("2.0"), "method": .string(method)]
        message["id"] = id
        message["params"] = params.map(JSON.object)
        var bytes = try JSON.object(message).encoded()
        bytes.append(10)
        try input.write(contentsOf: bytes)
    }

    func receive(_ id: JSON) throws -> JSON {
        var line = Data()
        // Only one request is outstanding. A second frame here is unsolicited.
        repeat {
            let chunk = output.availableData
            try #require(!chunk.isEmpty, "Server closed before replying to \(id)")
            line.append(chunk)
            try #require(line.count <= 1 << 20)
        } while !line.contains(10)
        try #require(line.firstIndex(of: 10) == line.count - 1)
        #expect(!String(decoding: line, as: UTF8.self).contains("private-marker"))
        let message = try JSON(data: line)
        #expect(message["jsonrpc"] == .string("2.0"))
        #expect(message.object?["id"] == id)
        #expect((message.object?["result"] != nil) != (message.object?["error"] != nil))
        return message
    }

    func initialize(_ version: String) throws {
        try send(
            "initialize", id: .int(0), params: ["protocolVersion": .string(version), "capabilities": .object([:]), "clientInfo": .object(["name": .string("offline-test"), "version": .string("1")])])
        let result = try receive(.int(0))["result"]
        #expect(result["protocolVersion"] == .string(version))
        #expect(result["capabilities"]["tools"].object != nil)
        #expect(result["serverInfo"]["name"] == .string("computer-decisions"))
        #expect(result["serverInfo"]["version"] == .string(productVersion))
        try send("notifications/initialized")
    }

    func call(_ name: String, id: JSON, arguments: [String: JSON], failed: Bool) throws -> JSON {
        try send("tools/call", id: id, params: ["name": .string(name), "arguments": .object(arguments)])
        let result = try receive(id)["result"]
        #expect((result["isError"].bool ?? false) == failed)
        let parts = try #require(result["content"].array)
        try #require(parts.count == 1)
        #expect(parts[0]["type"] == .string("text"))
        let text = try #require(parts[0]["text"].string)
        #expect(!text.contains("private-marker"))
        let data = try JSON(data: Data(text.utf8))
        #expect(data["taskId"].string == (id.string ?? id.int.map(String.init)))
        return data
    }
}

struct ProtocolTests {
    private func session(_ version: String, _ body: (CLIProcess, StdioClient) throws -> Void) throws {
        let cli = try CLIProcess()
        let result = try cli.run(["mcp"]) { input, output in
            let client = StdioClient(input: input, output: output)
            try client.initialize(version)
            try body(cli, client)
        }
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
    }

    @Test func juneHandshakeDiscoversDesktopTools() throws {
        try session("2025-06-18") { _, client in
            try client.send("tools/list", id: .string("discover"))
            let response = try client.receive(.string("discover"))
            let tools = try #require(response["result"]["tools"].array)
            #expect(tools.compactMap { $0["name"].string }.sorted() == ["desktop_cancel", "desktop_inspect", "desktop_resume", "desktop_run"])
            for tool in tools {
                #expect(tool["description"].string?.isEmpty == false)
                #expect(tool["inputSchema"]["type"] == .string("object"))
                #expect(tool["inputSchema"]["additionalProperties"] == .bool(false))
            }
        }
    }

    @Test func malformedRequestsStayLocalAndNotificationsHaveNoReply() throws {
        try session("2025-11-25") { _, client in
            try client.input.write(contentsOf: Data("{\"private-marker\":\n".utf8))
            let parse = try client.receive(.null)
            #expect(parse["error"]["code"] == .int(-32700))
            try client.input.write(contentsOf: Data("null\n".utf8))
            let invalid = try client.receive(.null)
            #expect(invalid["error"]["code"] == .int(-32600))
            try client.send("unknown/private-marker", id: .int(1))
            let unknown = try client.receive(.int(1))
            #expect(unknown["error"]["code"] == .int(-32601))
            try client.send("notifications/cancelled", params: ["requestId": .int(1)])
            try client.send("notifications/unknown")
            try client.send("ping", id: .string("alive"))
            let pong = try client.receive(.string("alive"))
            #expect(pong["result"] == .object([:]))
        }
    }

    @Test func failedRunsReleaseTheSessionForScopedInspection() throws {
        try session("2025-11-25") { cli, client in
            let target: [String: JSON] = ["app": .string("Demo Editor"), "backend": .string("agent-desktop"), "windowId": .string("w-17")]
            try cli.write("calls", "")
            try cli.write(
                "agent-desktop",
                #"""
                #!/bin/sh
                set -eu
                printf '%s\n' "$1" >> "$HOME/calls"
                [ -z "${TYPESAFE_API_KEY+x}${GEMINI_API_KEY+x}" ]
                [ "$2" = --app ] && [ "$3" = 'Demo Editor' ] || exit 2
                [ "$4" = --window-id ] && [ "$5" = w-17 ] || exit 2
                case "$1" in
                  list-surfaces) printf '%s\n' '{"ok":true,"data":{"surfaces":[]}}' ;;
                  snapshot) printf '%s\n' '{"ok":true,"data":{"window":{"id":"w-17","title":"private-marker"},"complete":true,"tree":{"role":"window","children":[{"role":"button","name":"Open","ref_id":"@s1:e1","available_actions":["Click"]},{"role":"statictext","name":"private-marker"}]}}}' ;;
                  *) exit 2 ;;
                esac
                """#, executable: true)

            for (id, model) in [(JSON.int(1), "gemini"), (.string("offline"), "jev")] {
                var args = target
                args["goal"] = .string("Open private-marker")
                args["model"] = .string(model)
                args["maxCalls"] = .int(1)
                let failed = try client.call("desktop_run", id: id, arguments: args, failed: true)
                let events = try #require(failed["events"].array)
                try #require(events.count == 1)
                #expect(events[0]["schemaVersion"] == .int(1))
                #expect(events[0]["command"] == .string("run"))
                #expect(events[0]["type"] == .string("error"))
                #expect(events[0]["code"] == .string("invalid_credential"))
                #expect(events[0]["message"].string?.contains("API key") == true)
                #expect(failed["resumable"] == .bool(false))
            }
            #expect(try cli.lines("calls").isEmpty)
            let inspected = try client.call("desktop_inspect", id: .string("read"), arguments: target, failed: false)
            let events = try #require(inspected["events"].array)
            try #require(events.count == 1)
            let event = events[0]
            #expect(event["schemaVersion"] == .int(1))
            #expect(event["command"] == .string("inspect"))
            #expect(event["type"] == .string("inspect"))
            #expect(event["backend"] == .string("agent-desktop"))
            #expect(event["windowId"] == .string("w-17"))
            #expect(event["controls"] == .array([.object(["role": .string("button"), "name": .string("Open"), "actions": .array([.string("CLICK")])])]))
            #expect(try cli.lines("calls") == ["list-surfaces", "snapshot"])
        }
    }
}
