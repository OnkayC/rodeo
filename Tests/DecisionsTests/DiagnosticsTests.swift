import Foundation
import Testing

@testable import Decisions

struct DiagnosticsTests {
    private func button(_ name: String, ref: String = "snapshot:21", states: Set<String> = [], description: String? = nil) -> Control {
        Control(ref: ref, role: "button", name: name, actions: [.click], states: states, description: description, path: ["private document"])
    }

    private func inspect(_ controls: [Control], surface: String = "window", id: String = "w-42", evidence: Set<String>? = ["private receipt"], truncated: Bool = false) -> JSON {
        let observation = Observation(
            app: "Editor", windowID: id, window: "private title", surface: surface, controls: controls, evidence: evidence, truncated: truncated,
            pageIdentity: surface == "page" ? "private identity" : nil)
        return .object(Diagnostics.inspect(observation))
    }

    @Test func inspectionProjectsOnlyAvailableActionsAndPublicNamesInObservedOrder() {
        let report = inspect([
            button(" Open "), Control(ref: "field", role: "textbox", name: "Search", actions: [.typeText, .click]),
            Control(ref: "toggle", role: "checkbox", name: "Show details", actions: [.check, .uncheck], states: ["checked"]), button("Open", ref: "snapshot:22"),
            button("Disabled", states: ["disabled"]), button("Below", states: ["offscreen"]), button("Hidden", states: ["hidden"]), button("Protected", states: ["protected"]),
            Control(ref: "row", role: "row", name: "Inert", actions: []), Control(ref: "input", role: "textbox", name: "Account", actions: [.click], description: "Verification code"),
            button("Delete account"), button("Proceed", description: "Send payment"), button("", description: "private description"), button("Open", ref: "snapshot:23"),
        ])
        let expected: JSON = .object([
            "windowId": .string("w-42"), "truncated": .bool(false),
            "controls": .array([
                .object(["role": .string("button"), "name": .string("Open"), "actions": .array([.string("CLICK")]), "ordinal": .int(1)]),
                .object(["role": .string("textbox"), "name": .string("Search"), "actions": .array([.string("CLICK"), .string("TYPE_TEXT")])]),
                .object(["role": .string("checkbox"), "name": .string("Show details"), "actions": .array([.string("UNCHECK")])]),
                .object(["role": .string("button"), "name": .string("Open"), "actions": .array([.string("CLICK")]), "ordinal": .int(2)]),
                .object(["role": .string("button"), "name": .string("Open"), "actions": .array([.string("CLICK")]), "ordinal": .int(3)]),
            ]),
        ])
        #expect(report == expected)
    }

    @Test func pageInspectionWithholdsSessionMetadataAndUnsafeLabels() {
        let labels = [
            "Password", "Show API key", "https://example.org/private", "www.example.org", "mailto:person", "DATA:text", "javascript:alert(1)", "/Users/private", "folder\\private",
            "person@example.org", "Open snapshot:21", "Open\u{202E}file", "a\nb",
        ]
        let controls = labels.map { button($0) } + [Control(ref: "bad", role: "button/path", name: "Other", actions: [.click]), button("Continue")]
        let report = inspect(controls, surface: "page", id: "private-tab")
        let expected: JSON = .object([
            "windowId": .null, "truncated": .bool(false), "controls": .array([.object(["role": .string("button"), "name": .string("Continue"), "actions": .array([.string("CLICK")])])]),
        ])
        #expect(report == expected)
        #expect(inspect([], id: "private/window")["windowId"] == .null)
        #expect(inspect([], id: String(repeating: "x", count: 129))["windowId"] == .null)
    }

    @Test func inspectionReportsPartialReadsAndOmitsRatherThanClipsOversizedLabels() throws {
        let controls = (0..<100).map { button("Item \($0)") }
        #expect(inspect(controls + [button("Hidden", states: ["hidden"])])["truncated"] == .bool(false))
        let dense = inspect(controls + [button("Extra")])
        let items = try #require(dense["controls"].array)
        #expect(dense["truncated"] == .bool(true))
        #expect(items.count == 100)
        #expect(items.last?["name"] == .string("Item 99"))
        let limit = String(repeating: "x", count: 160)
        let long = inspect([button(limit + "x"), button(limit), button("Continue")])
        #expect(long["truncated"] == .bool(true))
        #expect(long["controls"].array?.map { $0["name"] } == [.string(limit), .string("Continue")])
        #expect(inspect([], evidence: nil)["truncated"] == .bool(true))
        #expect(inspect([], truncated: true)["truncated"] == .bool(true))
    }

    // A command outside the passive allowlist fails the test even if doctor
    // recovers from a driver error or another optional driver is ready.
    private actor Commands {
        private(set) var calls: [String] = []
        func record(_ command: String) { calls.append(command) }
    }

    private func doctor(
        _ backend: String? = nil, visual: String = "off", model: String = "jev", installed: Bool = false, replies: [String: String], failures: Set<String> = [],
        credential: @escaping @Sendable (String) throws -> Bool = { $0 == "TYPESAFE_API_KEY" }
    ) async throws -> JSON {
        var options = Options()
        options.command = "doctor"
        options.model = model
        if let backend {
            options.backend = backend
            options.explicitBackend = true
        }
        options.visual = visual
        let commands = Commands()
        let probes = Diagnostics.Probes(
            run: { program, args in
                let command = ([program] + args).joined(separator: " ")
                await commands.record(command)
                guard let reply = replies[command] else { throw DecisionError("driver_error", "private-stderr") }
                return ProcessResult(stdout: Data(reply.utf8), status: failures.contains(command) ? 1 : 0)
            }, browserInstalled: { installed }, credentialPresent: credential)
        let report = JSON.object(try await Diagnostics.doctor(options, probes: probes))
        let calls = await commands.calls
        #expect(calls.sorted() == Set(replies.keys).union(failures).sorted())
        let output = String(decoding: try report.encoded(), as: UTF8.self)
        #expect(!output.contains("private"))
        return report
    }

    private func desktop(privacy: String = "true", accessibility: String = "granted", recording: String = "denied") -> String {
        """
        {"ok":true,"data":{"version":"1.4.1","state_root_privacy":{"ok":\(privacy),"path":"private-home"},
        "permissions":{"accessibility":{"state":"\(accessibility)"},"screen_recording":{"state":"\(recording)"}}}}
        """
    }

    @Test func independentChecksAcceptOneUsableDriverAndAStoredCredential() async throws {
        let report = try await doctor(
            replies: ["agent-desktop status": desktop(), "agent-browser --version": "agent-browser 0.45.1", "yab --version": "Yab 2.3.4", "yab status --json": "private-invalid-json"],
            failures: ["cua-driver --version"], credential: { key in try Credentials.resolve(key, environment: ["GEMINI_API_KEY": "other"]) { ["TYPESAFE_API_KEY": "private-key"][$0] } != nil })
        let checks = try #require(report["checks"].array)
        #expect(report["ok"] == .bool(true))
        #expect(checks.compactMap { $0["backend"].string } == ["cua", "agent-desktop", "agent-browser", "yab"])
        #expect(checks.map { $0["ok"].bool } == [false, true, false, false, true])
        for check in checks where check["ok"] == .bool(false) { #expect(check["hint"].string?.isEmpty == false) }
        let desktopCheck = try #require(checks.first { $0["backend"] == .string("agent-desktop") })
        #expect(desktopCheck["version"] == .string("1.4.1"))
        #expect(desktopCheck["screenRecording"] == .bool(false))
        #expect(checks.last == .object(["model": .string("jev-1.16.0"), "keyEnv": .string("TYPESAFE_API_KEY"), "ok": .bool(true)]))
    }

    @Test func noUsableDriverFailsEvenWithCredentials() async throws {
        let report = try await doctor(replies: [:], failures: ["cua-driver --version", "agent-desktop status", "agent-browser --version", "yab --version"])
        let checks = try #require(report["checks"].array)
        #expect(report["ok"] == .bool(false))
        #expect(checks.first?["hint"].string?.contains("cua-driver") == true)
        #expect(checks.last?["ok"] == .bool(true))
    }

    @Test func missingOrInaccessibleSelectedKeyDoesNotBorrowFromAnotherProvider() async throws {
        for locked in [false, true] {
            let report = try await doctor("agent-desktop", model: "gemini", replies: ["agent-desktop status": desktop()]) { key in
                try Credentials.resolve(key, environment: ["TYPESAFE_API_KEY": "private-other"]) { _ in
                    if locked { throw DecisionError("keychain_error", "private-keychain-error") }
                    return nil
                } != nil
            }
            let checks = try #require(report["checks"].array)
            #expect(report["ok"] == .bool(false))
            #expect(checks.first?["ok"] == .bool(true))
            #expect(checks.last?["keyEnv"] == .string("GEMINI_API_KEY"))
            #expect(checks.last?["ok"] == .bool(false))
            #expect(checks.last?["hint"].string?.contains("GEMINI_API_KEY") == true)
        }
    }

    @Test func desktopRequiresAffirmativeStatePrivacyAndTheRequestedPermissions() async throws {
        for (status, visual, reason) in [
            (desktop(privacy: "false"), "off", "state_root_privacy"), (desktop(privacy: "null"), "off", "state_root_privacy"), (desktop(accessibility: "unknown"), "off", "Accessibility"),
            (desktop(), "auto", "Screen Recording"),
        ] {
            let report = try await doctor("agent-desktop", visual: visual, replies: ["agent-desktop status": status])
            let check = try #require(report["checks"].array?.first)
            #expect(report["ok"] == .bool(false))
            #expect(check["hint"].string?.contains(reason) == true)
        }
        let failed = try await doctor("agent-desktop", replies: ["agent-desktop status": desktop()], failures: ["agent-desktop status"])
        #expect(failed["ok"] == .bool(false))
    }

    @Test func cuaUsesPassiveStatusAndRespectsCaptureAvailability() async throws {
        for (visual, accessibility, recording, capturable, ready) in [
            ("off", true, false, "false", true), ("off", false, true, "true", false), ("always", true, false, "null", false), ("auto", true, true, "false", false),
            ("always", true, true, "null", true),
        ] {
            let status = """
                {"accessibility":\(accessibility),"screen_recording":\(recording),"screen_recording_capturable":\(capturable)}
                """
            let report = try await doctor("cua", visual: visual, replies: ["cua-driver --version": "cua-driver 0.82.1", "cua-driver permissions status --json": status])
            let check = try #require(report["checks"].array?.first)
            #expect(report["ok"] == .bool(ready))
            #expect(check["version"] == .string("0.82.1"))
            #expect(check["accessibility"] == .bool(accessibility))
            #expect(check["screenRecording"] == .bool(recording && capturable != "false"))
        }
    }

    @Test func yabReportsRunningIndependentlyOfServingWithoutExposingPersonalSessionMetadata() async throws {
        for (running, serving, ready) in [(false, true, false), (true, false, true), (true, true, true)] {
            let status = """
                {"running":\(running),"serving":\(serving),"pid":12345,"room":"private-room","working":["private-task"]}
                """
            let report = try await doctor("yab", replies: ["yab --version": "Yab 2.3.4 (private-info)", "yab status --json": status])
            let check = try #require(report["checks"].array?.first)
            #expect(report["ok"] == .bool(ready))
            #expect(check["version"] == .string("2.3.4"))
            #expect(check["running"] == .bool(running))
            #expect(check["serving"] == .bool(serving))
            if ready { #expect(check.object?["hint"] == nil) }
            #expect(check.object?["pid"] == nil)
        }
    }

    @Test func yabRequiresExplicitRunningStatusButAllowsMissingServing() async throws {
        for (status, ready) in [(#"{"serving":true}"#, false), (#"{"running":true}"#, true)] {
            let report = try await doctor("yab", replies: ["yab --version": "Yab 2.3.4", "yab status --json": status])
            let check = try #require(report["checks"].array?.first)
            #expect(report["ok"] == .bool(ready))
            #expect(check.object?[ready ? "serving" : "running"] == .null)
        }
    }

    @Test func browserUsesOnlyVersionAndLocalExecutableDiscovery() async throws {
        for (installed, version, ready) in [(false, "agent-browser 0.45.1", false), (true, "agent-browser v0.45.1", true), (true, "private-path/0.45.1", false)] {
            let report = try await doctor("agent-browser", installed: installed, replies: ["agent-browser --version": version])
            let check = try #require(report["checks"].array?.first)
            #expect(report["ok"] == .bool(ready))
            #expect(check.object?["browserReady"] == (installed ? .bool(true) : .null))
            if !installed { #expect(check["hint"].string?.contains("agent-browser install") == true) }
        }
    }
}
