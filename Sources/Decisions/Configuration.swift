import Darwin
import Foundation
import TOMLDecoder

struct ModelSpec: Sendable, Equatable {
    let id: String
    let keyEnv: String

    static func isPinned(_ id: String) -> Bool { id.wholeMatch(of: /(?:jev-(?:latest|[0-9]+(?:\.[0-9]+)*)|gemini-decision-[0-9]+)/) != nil }

    fileprivate static func native(_ name: String) -> ModelSpec? {
        let id: String
        switch name {
        case "jev": id = "jev-1.16.0"
        case "gemini": id = "gemini-decision-2"
        default:
            guard isPinned(name) else { return nil }
            id = name
        }
        return ModelSpec(id: id, keyEnv: id.hasPrefix("gemini-") ? "GEMINI_API_KEY" : "TYPESAFE_API_KEY")
    }

    fileprivate static func alias(_ name: String, fields: TOMLTable) throws -> ModelSpec {
        guard !reservedNames.contains(name), name.utf8.allSatisfy({ $0 < 128 }), name.wholeMatch(of: /[A-Za-z][A-Za-z0-9._-]*/) != nil else { throw invalid("invalid model alias name") }
        try fields.allowOnly(["provider", "model", "api_key_env"], in: "[models.NAME]")
        guard let value = try? fields.string(forKey: "model"), let model = native(value) else { throw invalid("unsupported native decision model") }
        guard let provider = try? fields.string(forKey: "provider"), provider == "typesafe" || provider == "google" else { throw invalid("model provider must be typesafe or google") }
        guard (provider == "google") == model.id.hasPrefix("gemini-") else { throw invalid("model does not match its provider") }
        // A short name may select another version, but a pinned ID must still mean that ID.
        if let builtin = native(name), builtin.keyEnv != model.keyEnv || (name == builtin.id && model.id != name) { throw invalid("alias conflicts with a built-in model") }
        let key = model.keyEnv
        guard let account = try? fields.string(forKey: "api_key_env"), Credentials.isValidKey(account), account == key || account.hasSuffix("_" + key) else {
            throw invalid("api_key_env must be \(key) or a scoped name such as WORK_\(key)")
        }
        return ModelSpec(id: model.id, keyEnv: account)
    }
}

struct Configuration: Sendable {
    static let maxSteps = 40
    static let maxCalls = 80
    static let maxRecoveries = 3
    static let maxTimeoutMs = 2_147_483_647

    private(set) var defaults: [String: String] = [:]
    private(set) var minConfidence = 0.7
    private var aliases: [String: ModelSpec] = [:]

    init() {}

    func resolve(_ name: String) throws -> ModelSpec {
        guard let model = aliases[name] ?? ModelSpec.native(name) else {
            throw DecisionError("unsupported", "Unsupported decision model", "Use --model jev, --model gemini or a configured model alias.")
        }
        return model
    }

    static func load(path: String?, disabled: Bool, app: String?, environment: (String) -> String? = { getenv($0).map { String(cString: $0) } }) throws -> Configuration {
        if disabled {
            guard path == nil else { throw invalid("cannot combine --config with --no-config") }
            return Configuration()
        }
        let file: String
        if let path {
            guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !path.utf8.contains(0) else { throw invalid("--config requires a file path") }
            file = path
        } else {
            let base: String
            if let xdg = environment("XDG_CONFIG_HOME"), xdg.hasPrefix("/") {
                base = xdg
            } else {
                let home = environment("HOME") ?? ""
                base = (home.isEmpty ? NSHomeDirectory() : home) + "/.config"
                guard base.hasPrefix("/") else { throw invalid("use an absolute HOME or XDG_CONFIG_HOME") }
            }
            file = base + "/computer-decisions/config.toml"
        }
        guard let root = try read(file, optional: path == nil) else { return Configuration() }
        var result = Configuration()
        try root.allowOnly(["defaults", "apps", "models", "safety"], in: "config")
        if let safety = try root.section("safety") {
            let required = ["background_only", "confirm_destructive", "verify_actions"]
            try safety.allowOnly(required + ["min_confidence"], in: "[safety]")
            for key in required where safety.contains(key: key) { guard (try? safety.bool(forKey: key)) == true else { throw invalid("safety.\(key) must be true") } }
            if safety.contains(key: "min_confidence") {
                let threshold = try safety.number("min_confidence")
                guard (result.minConfidence...1).contains(threshold) else { throw invalid("safety.min_confidence must be a number from 0.70 to 1") }
                result.minConfidence = threshold
            }
        }
        if let models = try root.section("models") { for name in models.keys { result.aliases[name] = try ModelSpec.alias(name, fields: models.entry(name, in: "[models.NAME]")) } }
        // Validate every entry, even if a flag, another backend or an app override wins.
        if let defaults = try root.section("defaults") { try result.apply(defaults, for: nil, selected: app) }
        if let apps = try root.section("apps") {
            for name in apps.keys {
                guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines), !reservedNames.contains(name),
                    !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
                else { throw invalid("[apps] requires a valid single-line app name") }
                try result.apply(apps.entry(name, in: "[apps.NAME]"), for: name, selected: app)
            }
        }
        return result
    }

    private mutating func apply(_ settings: TOMLTable, for app: String?, selected: String?) throws {
        for key in settings.keys {
            let value: String
            switch key {
            case "model":
                guard let model = try? settings.string(forKey: key), aliases[model] != nil || ModelSpec.native(model) != nil else {
                    throw invalid("model must be a supported ID or a configured alias")
                }
                value = model
            case "backend": value = try settings.choice(key, ["cua", "agent-desktop"])
            case "browser_backend":
                guard app == nil else { throw invalid("browser_backend is only valid in [defaults]") }
                value = try settings.choice(key, ["agent-browser", "yab"])
            case "visual": value = try settings.choice(key, ["off", "auto", "always"])
            case "max_steps": value = try settings.integer(key, 1...Self.maxSteps)
            case "max_calls": value = try settings.integer(key, 1...Self.maxCalls)
            case "max_recoveries": value = try settings.integer(key, 0...Self.maxRecoveries)
            case "timeout_ms": value = try settings.integer(key, 1...Self.maxTimeoutMs)
            case "max_usd":
                let usd = try settings.number(key)
                guard usd > 0 else { throw invalid("max_usd must be a positive amount") }
                value = usd.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.significantDigits(1...17)))
            default: throw invalid("unknown setting in [defaults] or [apps]; only model, backend, visual and run limits are configurable")
            }
            if app == nil || app == selected { defaults[key.replacingOccurrences(of: "_", with: "-")] = value }
        }
    }

    private static func read(_ file: String, optional: Bool) throws -> TOMLTable? {
        let limit = 64 * 1024
        let fd = open(file, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT {
                if optional { return nil }
                throw configError("Cannot read config: --config file not found")
            }
            throw readFailure
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw readFailure }
        let sizeError = "expected a regular TOML file of at most 64 KiB"
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { throw invalid(sizeError) }
        // Bound the read independently of fstat: the file can grow while open.
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var bytes = Data()
        do { while bytes.count <= limit, let chunk = try handle.read(upToCount: limit + 1 - bytes.count), !chunk.isEmpty { bytes.append(chunk) } } catch { throw readFailure }
        guard bytes.count <= limit else { throw invalid(sizeError) }
        if bytes.starts(with: [0xef, 0xbb, 0xbf]) { bytes.removeFirst(3) }
        guard let text = String(validating: bytes, as: UTF8.self) else { throw invalid("expected valid UTF-8 TOML") }
        try checkNesting(text)
        do { return try TOMLTable(source: text) } catch {
            // TOMLError includes private keys and values. Only retain a numeric source location.
            let line = error.description.prefixMatch(of: /\(Line ([0-9]+)\)/).map { " at line \($0.1)" } ?? ""
            throw invalid("malformed or unsafe TOML" + line)
        }
    }

    // TOMLDecoder descends recursively into dotted keys, arrays and inline tables before
    // schema validation. Bound that recursion without counting punctuation in strings or comments.
    private static func checkNesting(_ text: String) throws {
        var input = text.unicodeScalars[...]
        var depth = 0
        var dots = 0
        while let c = input.popFirst() {
            switch c {
            case "#": input = input.drop(while: { $0 != "\n" })
            case "\"", "'":
                let multiline = input.first == c && input.dropFirst().first == c
                if multiline { input = input.dropFirst(2) }
                while let value = input.popFirst() {
                    if c == "\"", value == "\\" {
                        _ = input.popFirst()
                    } else if value == c {
                        if !multiline { break }
                        if input.first == c, input.dropFirst().first == c {
                            input = input.drop(while: { $0 == c })
                            break
                        }
                    }
                }
            case "[", "{":
                depth += 1
                dots = 0
            case "]", "}":
                depth -= 1
                dots = 0
            case "=", ",", "\n": dots = 0
            case ".": dots += 1
            default: continue
            }
            guard (0...4).contains(depth), dots <= 4 else { throw invalid("malformed or unsafe TOML: excessive nesting") }
        }
    }
}

private let reservedNames: Set<String> = [
    "__proto__", "prototype", "constructor", "toString", "toLocaleString", "valueOf", "hasOwnProperty", "isPrototypeOf", "propertyIsEnumerable", "__defineGetter__", "__defineSetter__",
    "__lookupGetter__", "__lookupSetter__",
]

private let readFailure = configError("Cannot read config: check the file path and permissions")

private func configError(_ message: String) -> DecisionError { DecisionError("config_error", message, "Check the TOML settings or use --no-config to ignore the file.") }

private func invalid(_ message: String) -> DecisionError { configError("Invalid config: " + message) }

extension TOMLTable {
    fileprivate func allowOnly(_ keys: [String], in section: String) throws {
        guard self.keys.allSatisfy(keys.contains) else { throw invalid("unknown key in \(section); supported keys: \(keys.joined(separator: ", "))") }
    }

    fileprivate func section(_ key: String) throws -> TOMLTable? {
        guard contains(key: key) else { return nil }
        return try entry(key, in: "[\(key)]")
    }

    fileprivate func entry(_ key: String, in section: String) throws -> TOMLTable {
        guard let table = try? table(forKey: key) else { throw invalid("\(section) must be a table") }
        if table.keys.contains(where: { $0 == "__proto__" || $0 == "constructor" || $0 == "prototype" }) { throw invalid("malformed or unsafe TOML") }
        return table
    }

    fileprivate func choice(_ key: String, _ choices: [String]) throws -> String {
        guard let value = try? string(forKey: key), choices.contains(value) else { throw invalid("\(key) must be one of: \(choices.joined(separator: ", "))") }
        return value
    }

    fileprivate func integer(_ key: String, _ range: ClosedRange<Int>) throws -> String {
        guard let value = try? integer(forKey: key), range.contains(Int(value)) else { throw invalid("\(key) must be an integer from \(range.lowerBound) to \(range.upperBound)") }
        return String(value)
    }

    fileprivate func number(_ key: String) throws -> Double {
        if let value = try? integer(forKey: key) { return Double(value) }
        guard let value = try? float(forKey: key) else { throw invalid("\(key) must be a number") }
        guard value.isFinite else { throw invalid("\(key) must be finite") }
        return value
    }
}
