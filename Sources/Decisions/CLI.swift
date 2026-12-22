import Darwin
import Foundation
import Synchronization

let productVersion = "0.1.0"

public enum ComputerDecisions {
    public static func main() async {
        let success = await CLI().run(Array(CommandLine.arguments.dropFirst()))
        if !success { exit(EXIT_FAILURE) }
    }
}

struct CLI: Sendable {
    enum Stream: Sendable { case stdout, stderr }
    typealias Writer = @Sendable (Stream, Data) throws -> Void
    typealias Emit = @Sendable ([String: JSON]) -> Void

    var write: Writer = { stream, data in
        let handle = stream == .stdout ? FileHandle.standardOutput : FileHandle.standardError
        try handle.write(contentsOf: data)
    }
    var execute: @Sendable (Options, @escaping Emit) async throws -> Bool = Application.execute
    var serve: @Sendable () async throws -> Void = MCPHost.serve
    var login: @Sendable (String) throws -> Void = { try Credentials.store(Credentials.readSecret(), for: $0) }
    var logout: @Sendable (String) throws -> Void = Credentials.remove
    var configured: @Sendable (String) throws -> Bool = { try Credentials.resolve($0) != nil }

    func run(_ argv: [String]) async -> Bool {
        let index = Options.commandIndex(argv)
        let explicit = argv.indices.contains(index) && ["run", "inspect", "doctor", "auth", "mcp"].contains(argv[index])
        let command = explicit ? argv[index] : "run"
        // Syntax errors also need the requested stream format. After --, even --json is data.
        let flags = argv.prefix { $0 != "--" }
        let output = CommandOutput(command: command, json: flags.contains("--json"), write: write)
        let help = flags.contains("--help") || flags.contains("-h")
        let version = flags.contains("--version")
        do {
            var operands: [String] = []
            if command == "mcp" || command == "auth" { operands = try serviceOperands(argv, index: index) } else if help || version { try Options.validateSyntax(argv) }
            if help {
                let text = Help.text(for: explicit ? command : nil)
                return output.reply("help", ["help": .string(text)], text: text)
            }
            if version { return output.reply("version", ["version": .string(productVersion)], text: "computer-decisions \(productVersion)") }
            switch command {
            case "mcp":
                guard !output.json else { throw usage("Omit --json: mcp uses JSON-RPC over stdio.") }
                try await serve()
                return true
            case "auth": return try auth(operands, output: output)
            default:
                let options = try Options.parse(argv)
                let success = try await execute(options, output.emit)
                return success && output.writable
            }
        } catch {
            // Only DecisionError carries user-facing text. Parser and transport errors may quote inputs.
            let issue = error as? DecisionError ?? DecisionError("run_error", "The command could not be completed.")
            let fields: [String: JSON] = ["code": .string(issue.code), "message": .string(issue.message), "hint": .string(issue.hint)]
            return output.reply("error", fields, text: "\(issue.message)\n\(issue.hint)", failed: true)
        }
    }

    private func usage(_ message: String) -> DecisionError { DecisionError("invalid_arguments", message, "Check the command and options with --help.") }

    // These commands have no target, config or run options. Validate the entire invocation
    // before reading stdin, touching Keychain, or handing standard I/O to the MCP server.
    private func serviceOperands(_ argv: [String], index: Int) throws -> [String] {
        var flags: Set<String> = []
        var operands: [String] = []
        var positional = false
        for (i, arg) in argv.enumerated() where i != index {
            if !positional && arg == "--" {
                positional = true
            } else if !positional && arg.hasPrefix("-") {
                let flag = arg == "-h" ? "--help" : arg
                guard ["--help", "--version", "--json"].contains(flag) else { throw usage("Invalid arguments. See --help.") }
                guard flags.insert(flag).inserted else { throw usage("Specify \(flag) only once") }
            } else {
                guard argv[index] == "auth" else { throw usage("mcp does not accept positional arguments") }
                guard operands.count < 2 else { throw usage("Use auth (login | logout | status) (jev | gemini). Never pass an API key as an argument.") }
                operands.append(arg)
            }
        }
        return operands
    }

    private func auth(_ operands: [String], output: CommandOutput) throws -> Bool {
        let invalid = usage("Use auth (login | logout | status) (jev | gemini). Never pass an API key as an argument.")
        guard operands.count == 2 else { throw invalid }
        let action = operands[0]
        let provider = operands[1]
        let key: String
        switch provider {
        case "jev": key = "TYPESAFE_API_KEY"
        case "gemini": key = "GEMINI_API_KEY"
        default: throw invalid
        }
        var fields: [String: JSON] = ["action": .string(action), "provider": .string(provider), "keyEnv": .string(key)]
        let message: String
        var ok = true
        switch action {
        case "login":
            try login(key)
            message = "Saved \(key) in Keychain."
        case "logout":
            try logout(key)
            message = "Removed \(key) from Keychain. Environment variables are unchanged."
        case "status":
            ok = try configured(key)
            fields["configured"] = .bool(ok)
            message = ok ? "\(key) is configured." : "\(key) is unset. Use computer-decisions auth login \(provider)."
        default: throw invalid
        }
        fields["ok"] = .bool(ok)
        return output.reply("auth", fields, text: message, failed: !ok)
    }
}

private final class CommandOutput: Sendable {
    let command: String
    let json: Bool
    private let write: CLI.Writer
    private let available = Mutex(true)
    var writable: Bool { available.withLock { $0 } }

    init(command: String, json: Bool, write: @escaping CLI.Writer) {
        self.command = command
        self.json = json
        self.write = write
    }

    func reply(_ type: String, _ fields: [String: JSON], text: String, failed: Bool = false) -> Bool {
        line(failed ? .stderr : .stdout) {
            if json { return try JSON.object(Output.event(command, type, fields)).encoded() }
            return Data(text.utf8)
        }
        return !failed && writable
    }

    // Application emits a projected public event for each turn and each benchmark result.
    // A failed turn is still progress. In legacy mode refusals and limits stay on stdout.
    func emit(_ event: [String: JSON]) {
        let stream: CLI.Stream
        switch event["type"]?.string {
        case "error": stream = .stderr
        case "doctor": stream = event["ok"] == .bool(true) ? .stdout : .stderr
        case "result" where json:
            let stop = event["stop"]
            stream = stop == .string("done") || stop == .string("preview") ? .stdout : .stderr
        default: stream = .stdout
        }
        line(stream) { try JSON.object(event).encoded() }
    }

    private func line(_ stream: CLI.Stream, encode: () throws -> Data) {
        available.withLock { writable in
            guard writable else { return }
            do {
                var data = try encode()
                data.append(0x0a)
                try write(stream, data)
            } catch {
                // The event callback cannot throw. Stop emitting and fail the command after cleanup.
                writable = false
            }
        }
    }
}
