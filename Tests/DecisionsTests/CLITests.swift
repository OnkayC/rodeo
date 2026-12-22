import Foundation
import Synchronization
import Testing

@testable import Decisions

struct CLITests {
    private struct Failure: Error { let detail: String }

    private final class Transcript: Sendable {
        private let lines = Mutex<[(CLI.Stream, Data)]>([])

        func write(_ stream: CLI.Stream, _ bytes: Data) { lines.withLock { $0.append((stream, bytes)) } }

        var streams: [CLI.Stream] { lines.withLock { $0.map(\.0) } }
        var text: String { lines.withLock { $0.map { String(decoding: $0.1, as: UTF8.self) }.joined() } }

        func events() throws -> [JSON] {
            try lines.withLock { values in
                try values.map { _, data in
                    #expect(data.last == 10)
                    #expect(!data.dropLast().contains(10))
                    return try JSON(data: data)
                }
            }
        }
    }

    // Never let a routing regression start a real driver, read stdin or access the user's keys.
    private func isolated(_ transcript: Transcript) -> CLI {
        CLI(
            write: transcript.write, execute: { _, _ in throw Failure(detail: "unexpected run") }, serve: { throw Failure(detail: "unexpected server") },
            login: { _ in throw Failure(detail: "unexpected login") }, logout: { _ in throw Failure(detail: "unexpected logout") }, configured: { _ in throw Failure(detail: "unexpected lookup") })
    }

    @Test func rootHelpAndVersionAreAvailableWithoutSettings() async throws {
        let out = Transcript()
        let ok = await isolated(out).run(["--config", "absent.toml", "-h"])
        #expect(ok)
        #expect(out.streams == [.stdout])
        #expect(out.text.hasPrefix("computer-decisions [run]"))
        #expect(out.text.contains("COMMAND --help"))
        #expect(out.text.contains("--allow-yab"))

        let version = Transcript()
        let success = await isolated(version).run(["--version", "--json"])
        #expect(success)
        #expect(version.streams == [.stdout])
        #expect(try version.events() == [.object(["schemaVersion": .int(1), "command": .string("run"), "type": .string("version"), "version": .string("0.1.0")])])
    }

    @Test func commandHelpUsesOneJSONLineAndExplainsConsentAndLimits() async throws {
        let examples = [
            "inspect": ["--query", "--select", "--allow-yab", "--window-id", "without a model"],
            "run": ["--fallback-model", "--benchmark", "--visual", "unredacted", "--text-stdin", "--max-calls", "--max-usd", "--confirm-only", "--expect-step", "unverified"],
            "doctor": ["--backend", "--model", "--visual", "No model request"], "auth": ["Keychain", "stdin", "Never pass a key", "logout"],
            "mcp": ["desktop_resume", "explicit approval", "desktop_cancel"],
        ]
        for (command, details) in examples {
            let out = Transcript()
            let prefix = command == "inspect" ? ["--config", "absent.toml"] : []
            let success = await isolated(out).run(["--json"] + prefix + [command, "--help"])
            #expect(success)
            #expect(out.streams == [.stdout])
            let event = try #require(out.events().first)
            #expect(event["schemaVersion"] == .int(1))
            #expect(event["command"] == .string(command))
            #expect(event["type"] == .string("help"))
            let text = try #require(event["help"].string)
            for detail in details { #expect(text.contains(detail)) }
        }
    }

    @Test func commandSpecificSyntaxAndSecretOperandsFailWithoutEcho() async throws {
        let invalid = [
            ["doctor", "--app", "private-marker"], ["inspect", "--app", "Demo", "--text", "private-marker"], ["inspect", "--app", "Demo", "private-marker"],
            ["inspect", "--app", "Demo", "--app=private-marker"], ["run", "--app", "Demo", "--unknown=private-marker", "Save"], ["run", "--help", "--unknown=private-marker"],
            ["auth", "login", "jev", "private-marker"], ["auth", "login", "private-marker"], ["auth", "login", "gemini", "--key=private-marker"], ["auth", "logout", "jev", "--json"],
            ["mcp", "--backend", "private-marker"],
        ]
        for args in invalid {
            let out = Transcript()
            let success = await isolated(out).run(args + ["--json"])
            #expect(!success)
            #expect(out.streams == [.stderr])
            #expect(!out.text.contains("private-marker"))
            let event = try #require(out.events().first)
            #expect(event["schemaVersion"] == .int(1))
            #expect(event["command"].string == args.first)
            #expect(event["type"] == .string("error"))
            #expect(event["code"] == .string("invalid_arguments"))
            #expect(event["hint"].string?.isEmpty == false)
        }
    }

    @Test func implicitRunDoesNotTreatGoalsAsCommandsOrMetadata() async throws {
        for words in [["inspect"], ["--", "--help", "--version", "--json"]] {
            let out = Transcript()
            var cli = isolated(out)
            cli.execute = { options, emit in
                #expect(options.command == "run")
                #expect(options.goal == (words.count == 1 ? "inspect" : "--help --version --json"))
                emit(["type": .string("result"), "stop": .string("blocked")])
                return false
            }
            let success = await cli.run(["--no-config", "--app", "Finder", "--model", "jev"] + words)
            #expect(!success)
            #expect(out.streams == [.stdout])
            #expect(try out.events().first?["stop"] == .string("blocked"))
        }
    }

    @Test func failedTurnsAreProgressAndBenchmarkResultsRouteIndividually() async throws {
        let out = Transcript()
        var cli = isolated(out)
        cli.execute = { _, emit in
            emit(["type": .string("turn"), "turn": .object(["ok": .bool(false)])])
            emit(["type": .string("result"), "stop": .string("blocked")])
            emit(["type": .string("result"), "stop": .string("preview")])
            return false
        }
        let success = await cli.run(["--json", "--no-config", "run", "--app", "Finder", "--benchmark", "Find Downloads"])
        #expect(!success)
        #expect(out.streams == [.stdout, .stderr, .stdout])
        #expect(try out.events().map { $0["type"] } == [.string("turn"), .string("result"), .string("result")])
    }

    @Test func unhealthyDoctorIsAReportOnStderr() async throws {
        let out = Transcript()
        var cli = isolated(out)
        cli.execute = { _, emit in
            emit(["type": .string("doctor"), "ok": .bool(false)])
            return false
        }
        let success = await cli.run(["doctor", "--no-config", "--model", "gemini", "--json"])
        #expect(!success)
        #expect(out.streams == [.stderr])
        #expect(try out.events().first?["type"] == .string("doctor"))
    }

    @Test func untrustedErrorsAreNeverPrintedAndSafeErrorsKeepTheirHints() async throws {
        let out = Transcript()
        var cli = isolated(out)
        cli.execute = { _, _ in throw Failure(detail: "private-marker") }
        let args = ["--no-config", "inspect", "--app", "Finder"]
        let success = await cli.run(args + ["--json"])
        #expect(!success)
        #expect(out.streams == [.stderr])
        #expect(!out.text.contains("private-marker"))
        #expect(try out.events().first?["code"] == .string("run_error"))

        let plain = Transcript()
        cli.write = plain.write
        cli.execute = { _, _ in throw DecisionError("backend_error", "Window not found.", "Check --window-id.") }
        let found = await cli.run(args)
        #expect(!found)
        #expect(plain.streams == [.stderr])
        #expect(plain.text == "Window not found.\nCheck --window-id.\n")
    }

    @Test func authReportsOnlyTheSelectedAccountAndItsAvailability() async throws {
        let out = Transcript()
        var cli = isolated(out)
        final class Accounts: Sendable { let keys = Mutex<Set<String>>([]) }
        let accounts = Accounts()
        cli.login = { key in accounts.keys.withLock { _ = $0.insert(key) } }
        cli.configured = { key in accounts.keys.withLock { $0.contains(key) } }
        cli.logout = { key in accounts.keys.withLock { _ = $0.remove(key) } }
        let login = await cli.run(["auth", "login", "jev", "--json"])
        let jev = await cli.run(["auth", "status", "jev", "--json"])
        let gemini = await cli.run(["--json", "auth", "status", "gemini"])
        let logout = await cli.run(["auth", "logout", "jev", "--json"])
        let removed = await cli.run(["auth", "status", "jev", "--json"])
        #expect(login && jev && !gemini && logout && !removed)
        #expect(out.streams == [.stdout, .stdout, .stderr, .stdout, .stderr])
        let events = try out.events()
        #expect(events.map { $0["configured"] } == [.null, .bool(true), .bool(false), .null, .bool(false)])
        #expect(
            events.first
                == .object([
                    "schemaVersion": .int(1), "type": .string("auth"), "command": .string("auth"), "action": .string("login"), "provider": .string("jev"), "keyEnv": .string("TYPESAFE_API_KEY"),
                    "ok": .bool(true),
                ]))
        #expect(events.contains { $0["keyEnv"] == .string("GEMINI_API_KEY") && $0["ok"] == .bool(false) })
    }

    @Test func mcpReservesStandardOutputForJSONRPC() async throws {
        let out = Transcript()
        var cli = isolated(out)
        cli.serve = { out.write(.stdout, Data("{\"jsonrpc\":\"2.0\"}\n".utf8)) }
        let served = await cli.run(["mcp"])
        #expect(served)
        #expect(out.text == "{\"jsonrpc\":\"2.0\"}\n")

        let rejected = Transcript()
        let success = await isolated(rejected).run(["mcp", "--json"])
        #expect(!success)
        #expect(rejected.streams == [.stderr])
        #expect(try rejected.events().first?["message"].string?.contains("JSON-RPC") == true)
    }
}
