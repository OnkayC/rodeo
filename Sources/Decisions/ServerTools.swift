import Foundation
import MCP

enum ToolCall: Sendable {
    case run(Options)
    case inspect(Options)
    case resume(String)
    case cancel(String)
}

enum ServerTools {
    // Discovery and dispatch share this allowlist. Never derive a flag from a client-supplied key.
    private typealias Argument = (flag: String, field: Field)
    private static let target: [String: Argument] = [
        "app": ("--app", .app), "url": ("--url", .url), "backend": ("--backend", .choice(["cua", "agent-desktop", "agent-browser", "yab"])), "windowId": ("--window-id", .window),
        "query": ("--query", .line(1024)), "select": ("--select", .list), "allowYab": ("--allow-yab", .flag("Set true only with explicit consent to open a signed-in Yab tab.")),
    ]
    private static let run: [String: Argument] = target.merging([
        "goal": ("--", .line(8192)), "model": ("--model", .model), "fallbackModel": ("--fallback-model", .model), "visual": ("--visual", .choice(["off", "auto", "always"])),
        "dryRun": ("--dry-run", .flag(nil)), "expectText": ("--expect-text", .line(1024)), "expectStep": ("--expect-step", .list), "maxSteps": ("--max-steps", .integer(1...Configuration.maxSteps)),
        "maxCalls": ("--max-calls", .integer(1...Configuration.maxCalls)), "maxRecoveries": ("--max-recoveries", .integer(0...Configuration.maxRecoveries)),
        "timeoutMs": ("--timeout-ms", .integer(1...Configuration.maxTimeoutMs)), "maxUsd": ("--max-usd", .amount),
    ]) { current, _ in current }
    private static let taskID = Field.line(128)

    static let tools: [MCP.Tool] = {
        let task: Value = ["type": "object", "additionalProperties": false, "properties": ["taskId": taskID.schema], "required": ["taskId"]]
        let targets: Value = [
            ["required": ["app"], "properties": ["url": false, "select": false, "allowYab": false, "backend": ["const": "cua"], "windowId": ["pattern": #"^(?:w-)?\d+$"#]]],
            ["required": ["app", "backend"], "properties": ["url": false, "select": false, "allowYab": false, "backend": ["const": "agent-desktop"], "query": false]],
            ["required": ["url"], "properties": ["app": false, "windowId": false, "query": false, "backend": ["const": "agent-browser"], "allowYab": ["const": false]]],
            ["required": ["url", "backend", "allowYab"], "properties": ["app": false, "windowId": false, "query": false, "backend": ["const": "yab"], "allowYab": ["const": true]]],
        ]
        let inspect: Value = ["type": "object", "additionalProperties": false, "oneOf": targets, "properties": .object(target.mapValues { $0.field.schema })]
        let action: Value = [
            "type": "object", "additionalProperties": false, "oneOf": targets, "properties": .object(run.mapValues { $0.field.schema }), "required": ["goal"],
            "not": ["required": ["expectText", "expectStep"]], "if": ["required": ["app", "expectStep"]], "then": ["required": ["windowId"]],
        ]
        return [
            MCP.Tool(
                name: "desktop_run",
                description:
                    "Act on a goal in one app or URL. Use dryRun to preview. Obtain consent for providers and screenshots; never send secrets. Use expectText or ordered expectStep messages for verification.",
                inputSchema: action), MCP.Tool(name: "desktop_inspect", description: "List controls without a model or screenshot. A URL opens a page. Never send secrets.", inputSchema: inspect),
            MCP.Tool(name: "desktop_resume", description: "Request host approval for one pending action on a pinned desktop run. Supply the original run request ID as a string.", inputSchema: task),
            MCP.Tool(name: "desktop_cancel", description: "Cancel an active task or discard a pending action by original request ID as a string.", inputSchema: task),
        ]
    }()

    static func validTaskID(_ value: String) -> Bool { taskID.accepts(.string(value)) }

    static func parse(_ name: String, arguments: [String: JSON]) throws -> ToolCall { try parse(name, arguments: arguments, options: Options.parse) }

    static func parse(_ name: String, arguments: [String: JSON], options: ([String]) throws -> Options) throws -> ToolCall {
        if name == "desktop_resume" || name == "desktop_cancel" {
            guard arguments.count == 1, let id = arguments["taskId"]?.string, validTaskID(id) else { throw invalid("Supply only the original request ID as taskId") }
            return name == "desktop_resume" ? .resume(id) : .cancel(id)
        }
        guard name == "desktop_run" || name == "desktop_inspect" else { throw invalid("Unknown tool") }
        let acting = name == "desktop_run"
        let fields = acting ? run : target
        var argv = [acting ? "run" : "inspect", "--json"]
        for (key, value) in arguments {
            guard let (flag, field) = fields[key] else { throw invalid("Unsupported tool argument") }
            guard field.accepts(value) else { throw invalid("Invalid \(key)") }
            // Attach values even if they begin with --. The goal goes after the option terminator.
            switch value {
            case .string(let text) where key != "goal": argv.append("\(flag)=\(text)")
            case .bool(true): argv.append(flag)
            case .array(let items): for case .string(let item) in items { argv.append("\(flag)=\(item)") }
            case .int(let number): argv.append("\(flag)=\(number)")
            case .double(let number):
                let text = key == "maxUsd" ? decimal(number) : String(Int(number))
                argv.append("\(flag)=\(text)")
            default: break
            }
        }
        try validateTarget(arguments)
        guard acting else { return .inspect(try options(argv)) }
        guard let goal = arguments["goal"]?.string else { throw invalid("A goal is required") }
        if arguments["expectStep"] != nil && (arguments["expectText"] != nil || (arguments["app"] != nil && arguments["windowId"] == nil)) {
            throw invalid("expectStep excludes expectText and requires windowId on desktop")
        }
        if let model = arguments["model"], model == arguments["fallbackModel"] { throw invalid("Select a different fallbackModel") }
        argv += ["--", goal]
        return .run(try options(argv))
    }

    private static func validateTarget(_ args: [String: JSON]) throws {
        guard (args["app"] == nil) != (args["url"] == nil) else { throw invalid("Specify exactly one of app or url") }
        let backend = args["backend"]?.string
        if let url = args["url"]?.string {
            try validateURL(url)
            if args["windowId"] != nil || args["query"] != nil || backend == "cua" || backend == "agent-desktop" { throw invalid("Invalid browser target options") }
            guard (backend == "yab") == (args["allowYab"] == .bool(true)) else { throw invalid("Yab requires both backend yab and explicit allowYab consent") }
        } else {
            if args["select"] != nil || args["allowYab"] != nil || backend == "agent-browser" || backend == "yab" { throw invalid("Invalid desktop target options") }
            if backend == "agent-desktop" {
                if args["query"] != nil { throw invalid("query requires Cua") }
            } else if let id = args["windowId"]?.string, id.wholeMatch(of: /(?:w-)?[0-9]+/) == nil {
                throw invalid("Cua requires a numeric windowId or w-N")
            }
        }
    }

    private static func validateURL(_ url: String) throws {
        guard !url.contains(/%(?![0-9A-Fa-f]{2})/), let parts = URLComponents(string: url), parts.host?.isEmpty == false, (parts.port ?? 0) <= 65_535 else {
            throw invalid("Expected an absolute HTTP(S) URL without credentials")
        }
        // Form query keys use + for spaces. Check decoded names, never echo names or values.
        func decoded(_ raw: Substring) throws -> String {
            guard let text = raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding else { throw invalid("Invalid url") }
            return text
        }
        if let query = parts.percentEncodedQuery {
            for pair in query.split(separator: "&") {
                let key = try decoded(pair.prefix { $0 != "=" })
                if Candidates.sensitiveField(key) { throw invalid("Do not send credentials in URLs") }
            }
        }
        if let raw = parts.percentEncodedFragment {
            let fragment = try decoded(raw[...])
            if fragment.contains("=") && Candidates.sensitiveField(fragment) { throw invalid("Do not send credentials in URLs") }
        }
    }

    private static func invalid(_ message: String) -> DecisionError { DecisionError("invalid_arguments", message, "Use tools/list to check the supported tool arguments.") }

    // Expand Swift's shortest round-tripping representation. The CLI accepts plain decimals only;
    // truncating to a fixed number of fraction digits would silently change small spending limits.
    private static func decimal(_ value: Double) -> String {
        let text = String(value)
        guard let e = text.firstIndex(of: "e"), let exponent = Int(text[text.index(after: e)...]) else { return text }
        let digits = text[..<e].replacingOccurrences(of: ".", with: "")
        let point = exponent + 1
        if point <= 0 { return "0." + String(repeating: "0", count: -point) + digits }
        if point >= digits.count { return digits + String(repeating: "0", count: point - digits.count) }
        return "\(digits.prefix(point)).\(digits.dropFirst(point))"
    }

    private enum Field: Sendable {
        case app
        case url
        case window
        case model
        case line(Int)
        case list
        case choice([String])
        case flag(String?)
        case integer(ClosedRange<Int>)
        case amount

        var schema: Value {
            func text(_ limit: Int, _ pattern: String = #"^(?=.*\S)[^\x00-\x1f\x7f-\x9f\u2028\u2029]+$"#) -> [String: Value] {
                ["type": "string", "minLength": 1, "maxLength": .int(limit), "pattern": .string(pattern)]
            }
            switch self {
            case .app: return .object(text(256, #"^(?![\s-])(?!.*\s$)[^\x00-\x1f\x7f-\x9f\u2028\u2029]+$"#))
            case .url:
                var fields = text(8192, #"^[Hh][Tt][Tt][Pp][Ss]?:\/\/[^/@?#\\\s]+(?:[/?#][^\\\s]*)?$"#)
                fields["format"] = "uri"
                return .object(fields)
            case .window: return .object(text(128, #"^\w[\w-]*$"#))
            case .model: return .object(text(128, #"^(?:jev(?:-(?:latest|\d+(?:\.\d+)*))?|gemini(?:-decision-\d+)?)$"#))
            case .line(let limit): return .object(text(limit))
            case .list: return ["type": "array", "items": .object(text(1024)), "minItems": 1, "maxItems": .int(Configuration.maxSteps)]
            case .choice(let names): return ["type": "string", "enum": .array(names.map(Value.string))]
            case .flag(let description):
                if let description { return ["type": "boolean", "description": .string(description)] }
                return ["type": "boolean"]
            case .integer(let range): return ["type": "integer", "minimum": .int(range.lowerBound), "maximum": .int(range.upperBound)]
            case .amount: return ["type": "number", "exclusiveMinimum": 0]
            }
        }

        func accepts(_ value: JSON) -> Bool {
            switch self {
            case .flag: return value.bool != nil
            case .choice(let names): return value.string.map(names.contains) ?? false
            case .integer(let range):
                guard let n = value.double, let i = Int(exactly: n) else { return false }
                return range.contains(i)
            case .amount:
                guard let n = value.double else { return false }
                return n.isFinite && n > 0
            case .list:
                guard let items = value.array, (1...Configuration.maxSteps).contains(items.count) else { return false }
                return items.allSatisfy(Field.line(1024).accepts)
            case .window:
                guard let id = value.string, id.utf16.count <= 128 else { return false }
                return id.wholeMatch(of: /[a-zA-Z0-9_][a-zA-Z0-9_-]*/) != nil
            case .model:
                guard let name = value.string, name.utf16.count <= 128 else { return false }
                return name == "jev" || name == "gemini" || ModelSpec.isPinned(name)
            case .app:
                guard let app = value.string, Self.singleLine(app, limit: 256), let first = app.unicodeScalars.first, let last = app.unicodeScalars.last else { return false }
                return first != "-" && !Self.space(first) && !Self.space(last)
            case .url:
                guard let url = value.string, Self.singleLine(url, limit: 8192), !url.unicodeScalars.contains(where: Self.space) else { return false }
                return url.wholeMatch(of: #/[Hh][Tt][Tt][Pp][Ss]?://[^/@?#\\]+(?:[/?#][^\\]*)?/#.matchingSemantics(.unicodeScalar)) != nil
            case .line(let limit):
                guard let text = value.string else { return false }
                return Self.singleLine(text, limit: limit)
            }
        }

        private static func space(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isWhitespace || scalar == "\u{FEFF}" }

        private static func singleLine(_ text: String, limit: Int) -> Bool {
            guard text.utf16.count <= limit else { return false }
            var nonblank = false
            for scalar in text.unicodeScalars {
                switch scalar.value {
                case 0...31, 127...159, 0x2028, 0x2029: return false
                default: if !space(scalar) { nonblank = true }
                }
            }
            return nonblank
        }
    }
}
