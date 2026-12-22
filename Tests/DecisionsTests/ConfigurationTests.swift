import Foundation
import Testing

@testable import Decisions

struct ConfigurationTests {
    private func withDirectory<T>(_ body: (URL) throws -> T) throws -> T {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try body(directory)
    }

    private func load(_ source: String, app: String? = nil) throws -> Configuration {
        try withDirectory { directory in
            let file = directory.appending(path: "explicit.toml")
            try source.write(to: file, atomically: false, encoding: .utf8)
            return try Configuration.load(path: file.path, disabled: false, app: app) { _ in
                Issue.record("An explicit config should not require any environment lookups")
                return nil
            }
        }
    }

    private func reject(_ problem: String, _ body: () throws -> Configuration) throws {
        let error = try #require(throws: DecisionError.self) { try body() }
        #expect(error.code == "config_error")
        #expect(error.message.contains(problem))
        #expect(!String(describing: error).contains("private-marker"))
    }

    @Test func onlyMissingImplicitFilesAreOptional() throws {
        try withDirectory { home in
            let missing = home.appending(path: "private-marker.toml").path
            let empty = try Configuration.load(path: nil, disabled: false, app: nil) { $0 == "HOME" ? home.path : nil }
            #expect(empty.defaults.isEmpty)
            #expect(empty.minConfidence == 0.7)
            try reject("not found") { try Configuration.load(path: missing, disabled: false, app: nil) }
            try reject("--config") { try Configuration.load(path: "  ", disabled: false, app: nil) }
            try reject("regular TOML file") { try Configuration.load(path: home.path, disabled: false, app: nil) }
            try reject("--no-config") { try Configuration.load(path: missing, disabled: true, app: nil) }
            try reject("absolute HOME") { try Configuration.load(path: nil, disabled: false, app: nil) { _ in "." } }
        }
    }

    @Test func absoluteXDGReplacesHomeUntilExplicitlyOverriddenOrDisabled() throws {
        try withDirectory { home in
            let xdg = home.appending(path: "xdg")
            let homeFile = home.appending(path: ".config/computer-decisions/config.toml")
            let xdgFile = xdg.appending(path: "computer-decisions/config.toml")
            func discover(_ base: String?, path: String? = nil, disabled: Bool = false) throws -> Configuration {
                try Configuration.load(path: path, disabled: disabled, app: nil) { name in
                    switch name {
                    case "HOME": return home.path
                    case "XDG_CONFIG_HOME": return base
                    default:
                        Issue.record("Unexpected environment lookup")
                        return nil
                    }
                }
            }
            try FileManager.default.createDirectory(at: homeFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "defaults.model = 'jev'".write(to: homeFile, atomically: false, encoding: .utf8)
            #expect(try discover(nil).defaults["model"] == "jev")
            #expect(try discover(".").defaults["model"] == "jev")
            #expect(try discover(xdg.path).defaults.isEmpty)
            try FileManager.default.createDirectory(at: xdgFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "defaults.model = 'gemini'".write(to: xdgFile, atomically: false, encoding: .utf8)
            #expect(try discover(xdg.path).defaults["model"] == "gemini")
            try "[private-marker".write(to: xdgFile, atomically: false, encoding: .utf8)
            try reject("malformed") { try discover(xdg.path) }
            #expect(try discover(xdg.path, path: homeFile.path).defaults["model"] == "jev")
            #expect(try discover(xdg.path, disabled: true).defaults.isEmpty)
        }
    }

    @Test func fileSizeAndUTF8AreEnforcedEvenInComments() throws {
        try withDirectory { home in
            let file = home.appending(path: "private-marker.toml")
            func parse(_ bytes: Data) throws -> Configuration {
                try bytes.write(to: file)
                return try Configuration.load(path: file.path, disabled: false, app: nil)
            }
            try reject("UTF-8") { try parse(Data([35, 255])) }
            var source = Data("defaults.max_calls = 4\n#".utf8)
            source.append(Data(repeating: 97, count: 65_536 - source.count))
            #expect(try parse(source).defaults["max-calls"] == "4")
            source.append(97)
            try reject("64 KiB") { try parse(source) }
        }
    }

    @Test func appOverridesMergeByExactNameRegardlessOfTableOrder() throws {
        let source = """
            [apps."Finder"]
            backend = "cua"
            model = "work"
            max_steps = 1
            max_recoveries = 0

            [defaults]
            browser_backend = "yab"
            backend = "agent-desktop"
            model = "gemini"
            max_steps = 40
            max_calls = 80
            timeout_ms = 2_147_483_647
            max_recoveries = 3
            max_usd = 0.0000001
            visual = "auto"

            [safety]
            background_only = true
            verify_actions = true
            confirm_destructive = true
            min_confidence = 0.88

            [models.work]
            provider = "typesafe"
            model = "jev-1.16.0"
            api_key_env = "WORK_TYPESAFE_API_KEY"
            """
        let finder = try load(source, app: "Finder")
        #expect(finder.minConfidence == 0.88)
        #expect(try finder.resolve("work") == ModelSpec(id: "jev-1.16.0", keyEnv: "WORK_TYPESAFE_API_KEY"))
        #expect(
            finder.defaults == [
                "backend": "cua", "browser-backend": "yab", "model": "work", "max-steps": "1", "max-recoveries": "0", "max-calls": "80", "timeout-ms": "2147483647", "max-usd": "0.0000001",
                "visual": "auto",
            ])
        let other = try load(source, app: "finder")
        #expect(other.defaults["model"] == "gemini")
        #expect(other.defaults["backend"] == "agent-desktop")
        #expect(other.defaults["max-steps"] == "40")
        #expect(other.defaults["max-recoveries"] == "3")
        #expect(try load(source).defaults == other.defaults)
    }

    @Test func browserAndDesktopDefaultsRemainIndependent() throws {
        #expect(try load("defaults.backend = 'agent-desktop'").defaults == ["backend": "agent-desktop"])
        #expect(try load("defaults.browser_backend = 'agent-browser'", app: "toString").defaults == ["browser-backend": "agent-browser"])
    }

    @Test func recursionGuardIgnoresCommentsAndQuotedPunctuation() throws {
        let settings = try load(
            """
            # [[[[[ {a={b={c={d={e={ 
            [apps.'Example.....[[[[[']
            max_calls = 2
            [safety]
            min_confidence = 1
            """, app: "Example.....[[[[[")
        #expect(settings.defaults["max-calls"] == "2")
        #expect(settings.minConfidence == 1)
        try reject("nesting") { try load("defaults = " + String(repeating: "[", count: 1_000)) }
        try reject("nesting") { try load(String(repeating: "key.", count: 1_000) + "key = true") }
        try reject("nesting") { try load(String(repeating: "key={", count: 1_000)) }
    }

    @Test(arguments: [
        ("[private-marker]", "unknown key"), ("[[defaults]]", "[defaults] must be a table"), ("safety = 2026-01-01", "[safety] must be a table"),
        ("private = 'private-marker'\n[defaults", "TOML at line 2"), ("defaults.max_steps = 2\ndefaults.max_steps = 1", "TOML at line 2"), ("[apps.__proto__]", "unsafe TOML"),
        ("defaults = { constructor = 1 }", "unsafe TOML"), ("[apps.' ']", "app name"), ("[apps.' Finder']", "app name"), ("[apps.\"Ab\\ncd\"]", "app name"),
        ("apps.Other = false", "[apps.NAME] must be a table"), ("defaults.browser_backend = 'cua'", "browser_backend"), ("apps.Other.backend = 'yab'", "backend"),
        ("apps.Other.browser_backend = 'yab'", "browser_backend"), ("defaults.allow_yab = true", "unknown setting"), ("apps.Other.fallback_model = 'gemini'", "unknown setting"),
        ("apps.Other.model = 'private-marker'", "model"), ("defaults.model = 'toString'", "model"), ("defaults.visual = false", "visual"), ("defaults.max_steps = '1'", "max_steps"),
        ("defaults.max_steps = 1.0", "max_steps"), ("defaults.max_steps = 41", "max_steps"), ("apps.Other.max_calls = 81", "max_calls"), ("defaults.max_calls = 0", "max_calls"),
        ("defaults.max_recoveries = 4", "max_recoveries"), ("defaults.max_recoveries = -1", "max_recoveries"), ("defaults.timeout_ms = 2147483648", "timeout_ms"), ("defaults.max_usd = 0", "max_usd"),
        ("defaults.max_usd = inf", "max_usd"), ("safety.min_confidence = 0.69", "min_confidence"), ("safety.min_confidence = 1.1", "min_confidence"), ("safety.min_confidence = nan", "min_confidence"),
        ("safety.background_only = false", "background_only"), ("safety.confirm_destructive = false", "confirm_destructive"), ("safety.verify_actions = false", "verify_actions"),
        ("safety.verify_actions = 'true'", "verify_actions"), ("safety.unknown = true", "unknown key"),
    ]) func invalidSettingsFailBeforeUseWithoutReflectingSource(_ source: String, _ problem: String) throws { try reject(problem) { try load(source, app: "Finder") } }

    @Test func aliasCredentialsAreScopedToTheExactName() throws {
        let config = try load(
            """
            [models.jev]
            provider = 'typesafe'
            model = 'jev-latest'
            api_key_env = 'WORK_TYPESAFE_API_KEY'
            [models.'research.v2']
            provider = 'google'
            model = 'gemini'
            api_key_env = 'LAB2_3_GEMINI_API_KEY'
            """)
        #expect(try config.resolve("jev") == ModelSpec(id: "jev-latest", keyEnv: "WORK_TYPESAFE_API_KEY"))
        #expect(try config.resolve("jev-latest") == ModelSpec(id: "jev-latest", keyEnv: "TYPESAFE_API_KEY"))
        #expect(try config.resolve("research.v2") == ModelSpec(id: "gemini-decision-2", keyEnv: "LAB2_3_GEMINI_API_KEY"))
        #expect(try config.resolve("gemini") == ModelSpec(id: "gemini-decision-2", keyEnv: "GEMINI_API_KEY"))
        #expect(try Configuration().resolve("jev") == ModelSpec(id: "jev-1.16.0", keyEnv: "TYPESAFE_API_KEY"))
        #expect(try config.resolve("jev-2.0.5") == ModelSpec(id: "jev-2.0.5", keyEnv: "TYPESAFE_API_KEY"))
        #expect(try config.resolve("gemini-decision-3") == ModelSpec(id: "gemini-decision-3", keyEnv: "GEMINI_API_KEY"))
    }

    @Test(arguments: ["private-marker", "jev-", "jev-2.", "jev-1..2", "jev-１２", "gemini-decision-3.0", "gemini-decision-2\n", "toString"]) func unsupportedModelsAreNotReflected(_ name: String) throws
    {
        let error = try #require(throws: DecisionError.self) { try Configuration().resolve(name) }
        #expect(error.code == "unsupported")
        #expect(error.message == "Unsupported decision model")
        #expect(!error.hint.contains(name))
    }

    @Test(arguments: [
        ("jev", "google", "gemini"), ("gemini", "typesafe", "jev"), ("jev-1.16.0", "typesafe", "jev-latest"), ("gemini-decision-3", "google", "gemini"), ("work", "typesafe", "gemini-decision-2"),
        ("work", "google", "jev"), ("work", "typesafe", "https://private-marker.invalid"), ("work", "private-marker", "jev"), ("bad name", "typesafe", "jev"), ("toString", "typesafe", "jev"),
        ("2work", "typesafe", "jev"),
    ]) func unusedAliasesCannotRedirectNativeModels(_ name: String, _ provider: String, _ id: String) throws {
        let key = provider == "google" ? "GEMINI_API_KEY" : "TYPESAFE_API_KEY"
        try reject("model") { try load("[models.'\(name)']\nprovider = '\(provider)'\nmodel = '\(id)'\napi_key_env = '\(key)'") }
    }

    @Test func aliasesCannotChainStoreSecretsOrRedirectEndpoints() throws {
        let work = "[models.work]\nprovider = 'typesafe'\nmodel = 'jev'\napi_key_env = 'WORK_TYPESAFE_API_KEY'\n"
        try reject("unsupported native decision model") { try load(work + "[models.chain]\nprovider = 'typesafe'\nmodel = 'work'\napi_key_env = 'TYPESAFE_API_KEY'") }
        try reject("api_key_env") { try load(work + "api_key = 'private-marker'") }
        try reject("unknown key") { try load(work + "endpoint = 'https://private-marker.invalid'") }
    }

    @Test(arguments: [
        "GEMINI_API_KEY", "LAB_GEMINI_API_KEY", "TYPESAFE_BASE_URL", "GITHUB_TOKEN", "PATH", "__proto__", "private-marker", "WORK-TYPESAFE_API_KEY", "WORK__TYPESAFE_API_KEY", "OTHERTYPESAFE_API_KEY",
        "3LAB_TYPESAFE_API_KEY", "TYPESAFE_API_\u{212A}EY",
    ]) func aliasAccountMustBeValidForItsOwnProvider(_ account: String) throws {
        try reject("api_key_env") { try load("[models.work]\nprovider = 'typesafe'\nmodel = 'jev'\napi_key_env = '\(account)'") }
    }

    @Test func googleAliasCannotUseScopedJevKey() throws { try reject("api_key_env") { try load("[models.work]\nprovider = 'google'\nmodel = 'gemini'\napi_key_env = 'WORK_TYPESAFE_API_KEY'") } }
}
