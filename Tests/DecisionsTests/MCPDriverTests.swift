import Foundation
import Testing

@testable import Decisions

struct MCPDriverTests {
    // A private PATH per test exercises the real process, stdio framing, and SDK
    // handshake without starting a desktop or browser driver. Only macOS tools run.
    private func connect(
        _ driver: String = "cua", version: String = "2025-06-18", capabilities: String = #"{"tools":{}}"#, timeout: Duration = .seconds(5), initialize: Bool = true, home: URL? = nil,
        script: String = ""
    ) async throws -> MCPDriver {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent(driver == "yab" ? "yab" : "cua-driver")
        let flags = driver == "yab" ? "mcp" : "mcp --direct --legacy-mcp"
        let handshake = #"""
            reply "$hello" '{"protocolVersion":"\#(version)","capabilities":\#(capabilities),"serverInfo":{"name":"fixture","version":"1"}}'
            IFS= read -r initialized
            [ "$(field "$initialized" method)" = notifications/initialized ]
            """#
        let source = #"""
            #!/bin/sh
            set -eu
            [ "$*" = "\#(flags)" ]
            [ "$USER" = fixture ]
            [ -z "${TYPESAFE_API_KEY+x}${YAB_TOKEN+x}${AGENT_DESKTOP_SESSION+x}${NODE_OPTIONS+x}" ]
            field() { printf '%s' "$1" | /usr/bin/plutil -extract "$2" raw -o - -; }
            reply() { printf '{"jsonrpc":"2.0","id":"%s","result":%s}\n' "$(field "$1" id)" "$2"; }
            IFS= read -r hello
            [ "$(field "$hello" jsonrpc)" = 2.0 ]
            [ "$(field "$hello" method)" = initialize ]
            [ "$(field "$hello" params.clientInfo.name)" = computer-decisions ]
            case "$(field "$hello" params.protocolVersion)" in 2025-*) ;; *) exit 1 ;; esac
            \#(initialize ? handshake : "")
            \#(script)
            while IFS= read -r ignored; do :; done
            """#
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return try await MCPDriver.connect(
            driver,
            environment: [
                "PATH": directory.path, "HOME": (home ?? directory).path, "USER": "fixture", "AGENT_DESKTOP_SESSION": "private", "TYPESAFE_API_KEY": "private", "YAB_TOKEN": "private",
                "NODE_OPTIONS": "private",
            ], timeout: timeout)
    }

    @Test func correlatesInterleavedCallsAndKeepsCompleteResults() async throws {
        let session = try await connect(
            script: #"""
                IFS= read -r first
                IFS= read -r second
                [ "$(field "$first" id)" != "$(field "$second" id)" ]
                printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}'
                answer() {
                    [ "$(field "$1" method)" = tools/call ]
                    reply "$1" "$(printf '{"content":[{"type":"image","mimeType":"image/png","data":"AA=="}],"structuredContent":{"request":%s},"_meta":{"capture":1}}' "$1")"
                }
                answer "$second"
                answer "$first"
                """#)
        let args: [String: JSON] = ["text": .string("line\nbreak"), "submit": .bool(false)]
        async let type = session.call("type", args)
        async let observe = session.call("observe")
        let (typed, snapshot) = try await (type, observe)
        #expect(typed["structuredContent"]["request"]["params"] == .object(["name": .string("type"), "arguments": .object(args)]))
        #expect(snapshot["structuredContent"]["request"]["params"] == .object(["name": .string("observe"), "arguments": .object([:])]))
        #expect(snapshot["content"] == .array([.object(["type": .string("image"), "data": .string("AA=="), "mimeType": .string("image/png")])]))
        #expect(snapshot["_meta"]["capture"] == .int(1))
        await session.close()
        let closed = await #expect(throws: DecisionError.self) { try await session.call("observe") }
        #expect(closed?.message.contains("closed") == true)
    }

    @Test func transportAcceptsBase64ForASixteenMiBCapture() async throws {
        let session = try await connect(
            script: #"""
                IFS= read -r request
                printf '{"jsonrpc":"2.0","id":"%s","result":{"content":[{"type":"image","mimeType":"image/png","data":"' "$(field "$request" id)"
                /usr/bin/head -c 16777216 /dev/zero | /usr/bin/base64 | /usr/bin/tr -d '\r\n'
                printf '"}]}}\n'
                """#)
        let response = try await session.call("screenshot")
        await session.close()
        let length = response["content"].array?.first?["data"].string?.utf8.count
        #expect(length == 22_369_624)
    }

    @Test func yabStopsAreRedactedOnBothFailureAndSuccessReplies() async throws {
        let session = try await connect(
            "yab", version: "2025-11-25",
            script: #"""
                IFS= read -r request
                [ "$(field "$request" params.name)" = open ]
                reply "$request" '{"content":[{"type":"text","text":"tab: t1 · Test · https://example.test/\n  STATUS: needs_user\nprivate"}]}'
                IFS= read -r request
                reply "$request" '{"content":[{"type":"text","text":"private"}],"structuredContent":{"status":"blocked"}}'
                IFS= read -r request
                reply "$request" '{"isError":true,"content":[{"type":"text","text":"private\nNeeds: approval"}]}'
                IFS= read -r request
                reply "$request" '{"isError":true,"structuredContent":{"status":"needs_user"},"content":[{"type":"text","text":"private\nneeds: a password, call sign_in (Yab fills a saved one after the user\u0027s yes), or handoff if it has none; never type it yourself"}]}'
                IFS= read -r request
                reply "$request" '{"isError":true,"content":[{"type":"text","text":"Denied: private"}]}'
                IFS= read -r request
                reply "$request" '{"content":[{"type":"text","text":"Status: failed\nprivate"}]}'
                """#)
        let opened = try await session.openYab("https://example.test/")
        #expect(opened["content"].array?.first?["text"].string?.hasPrefix("tab: t1 ") == true)
        let stop = #expect(throws: DecisionError.self) { try MCPDriver.checkYabStatus(opened) }
        #expect(stop?.code == "permission_denied")
        for expected in ["safety_stop", "permission_denied", "authentication_required", "safety_stop", "backend_error"] {
            let error = await #expect(throws: DecisionError.self) { try await session.call("click") }
            #expect(error?.code == expected)
            #expect(error?.message.contains("private") == false)
            #expect(error?.hint.contains("private") == false)
            if expected == "authentication_required" {
                #expect(error?.hint.contains("sign_in") == true)
                #expect(error?.hint.contains("handoff") == true)
                #expect(error?.message.contains("approval") == false)
            }
        }
        await session.close()
    }

    @Test func toolFailuresStayLocalButRPCFailuresEndTheSession() async throws {
        let session = try await connect(
            script: #"""
                printf 'private diagnostic\n' >&2
                IFS= read -r request
                reply "$request" '{"content":[],"structuredContent":[]}'
                IFS= read -r request
                reply "$request" '{"content":[],"isError":null}'
                IFS= read -r request
                reply "$request" '{"content":[{"type":"text","text":"private"}],"isError":true}'
                IFS= read -r request
                printf '{"jsonrpc":"2.0","id":"%s","error":{"code":-32602,"message":"private"}}\n' "$(field "$request" id)"
                """#)
        for expected in ["backend_error", "backend_error", "backend_error", "transport_error"] {
            let error = await #expect(throws: DecisionError.self) { try await session.call("observe") }
            #expect(error?.code == expected)
            #expect(error?.message.contains("private") == false)
            #expect(error?.hint.contains("private") == false)
        }
        let closed = await #expect(throws: DecisionError.self) { try await session.call("observe") }
        #expect(closed?.message.contains("closed") == true)
        await session.close()
    }

    @Test func rejectsUnsupportedDriverAndMissingTools() async {
        let invalid = await #expect(throws: DecisionError.self) { try await MCPDriver.connect("/private/path") }
        #expect(invalid?.code == "unsupported")
        #expect(invalid?.message.contains("private") == false)
        let missing = await #expect(throws: DecisionError.self) { try await connect(capabilities: "{}") }
        #expect(missing?.code == "unsupported")
        let old = await #expect(throws: DecisionError.self) { try await connect(version: "2024-11-05") }
        #expect(old?.code == "unsupported")
    }

    @Test func boundsInitializationAndUnansweredCalls() async throws {
        let failure = await #expect(throws: DecisionError.self) { try await connect(timeout: .milliseconds(500), initialize: false) }
        #expect(failure?.message.contains("initialize timed out") == true)
        let session = try await connect(timeout: .seconds(1))
        let timeout = await #expect(throws: DecisionError.self) { try await session.call("observe") }
        #expect(timeout?.message.contains("tools/call timed out") == true)
        let closed = await #expect(throws: DecisionError.self) { try await session.call("observe") }
        #expect(closed?.message.contains("closed") == true)
    }

    @Test func failedOpenClosesOnlyTheTabInTheLeadingHeader() async throws {
        let fixture = try CLIProcess()
        let session = try await connect(
            "yab", home: fixture.directory,
            script: #"""
                IFS= read -r request
                reply "$request" '{"isError":true,"content":[{"type":"text","text":"tab: newly-opened · Test · https://example.test/\nstatus: blocked\nprivate"}]}'
                IFS= read -r request
                [ "$(field "$request" params.name)" = close ]
                printf '%s\n' "$(field "$request" params.arguments.tab)" >> "$HOME/closed"
                reply "$request" '{"content":[]}'
                """#)
        var options = Options()
        options.backend = "yab"
        options.allowYab = true
        options.url = "https://example.test/"
        let error = await #expect(throws: DecisionError.self) { try await YabBackend.open(options) { session } }
        #expect(error?.code == "safety_stop")
        #expect(try fixture.lines("closed") == ["newly-opened"])
    }

    @Test func unansweredTabCloseUsesABoundedCleanupDeadlineAndDisconnects() async throws {
        let session = try await connect(
            "yab",
            script: #"""
                IFS= read -r request
                reply "$request" '{"content":[{"type":"text","text":"tab: owned-1 · Test · https://example.test/"}]}'
                IFS= read -r request
                [ "$(field "$request" params.name)" = close ]
                [ "$(field "$request" params.arguments.tab)" = owned-1 ]
                """#)
        var options = Options()
        options.backend = "yab"
        options.allowYab = true
        options.url = "https://example.test/"
        let backend = try await YabBackend.open(options) { session }
        let timeout = await #expect(throws: DecisionError.self) { try await backend.finish() }
        #expect(timeout?.code == "transport_error")
        #expect(timeout?.message.contains("tab close timed out") == true)
        let closed = await #expect(throws: DecisionError.self) { try await session.call("snapshot") }
        #expect(closed?.message.contains("closed") == true)
    }

    @Test func cancellingYabInspectionClosesTheOwnedTabBeforeDisconnecting() async throws {
        let fixture = try CLIProcess()
        try fixture.write("closed", "")
        let session = try await connect(
            "yab", home: fixture.directory,
            script: #"""
                IFS= read -r request
                [ "$(field "$request" params.name)" = open ]
                reply "$request" '{"content":[{"type":"text","text":"tab: owned-1 · Test · https://example.test/"}]}'
                IFS= read -r request
                [ "$(field "$request" params.name)" = snapshot ]
                [ "$(field "$request" params.arguments.tab)" = owned-1 ]
                : > "$HOME/snapshot"
                while IFS= read -r request; do
                    [ "$(field "$request" method)" = tools/call ] || continue
                    [ "$(field "$request" params.name)" = close ]
                    printf '%s\n' "$(field "$request" params.arguments.tab)" >> "$HOME/closed"
                    reply "$request" '{"content":[]}'
                done
                """#)
        let pending = Task {
            var options = Options()
            options.command = "inspect"
            options.backend = "yab"
            options.allowYab = true
            options.url = "https://example.test/"
            return try await Application.execute(
                options, open: { try await YabBackend.open($0) { session } }, makeClient: { _, _, _ in throw DecisionError("missing_credential", "Unexpected credential lookup.") },
                output: Output(options, environment: [:], emit: { _ in Issue.record("Cancelled inspection emitted a report") }))
        }
        defer { pending.cancel() }
        // Hold the snapshot reply until cancellation; the server can still receive cleanup.
        let snapshot = fixture.directory.appending(path: "snapshot")
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: snapshot.path) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(FileManager.default.fileExists(atPath: snapshot.path))
        pending.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(try fixture.lines("closed") == ["owned-1"])
    }

    @Test func cancellationTearsDownAnInFlightRequest() async throws {
        let session = try await connect(
            script: #"""
                IFS= read -r first
                IFS= read -r second
                if [ "$(field "$first" params.name)" = ready ]; then
                    reply "$first" '{"content":[]}'
                else
                    reply "$second" '{"content":[]}'
                fi
                """#)
        let pending = Task { try await session.call("observe") }
        _ = try await session.call("ready")
        pending.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        let closed = await #expect(throws: DecisionError.self) { try await session.call("observe") }
        #expect(closed?.message.contains("closed") == true)
    }
}
