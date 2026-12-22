import Foundation
import Testing

@testable import Decisions

struct ServerToolsTests {
    private let app = JSON.string("Demo")
    private let url = JSON.string("https://example.test/catalog?sort=name")
    private let goal = JSON.string("Open Downloads")

    // Exercise the real argument parser without consulting a user's config, environment model or stdin.
    private func parse(_ name: String, _ args: [String: JSON]) throws -> ToolCall {
        try ServerTools.parse(name, arguments: args) { argv in
            try Options.parse(["--no-config"] + argv, environmentModel: nil) {
                Issue.record("Tool arguments enabled stdin")
                return Data()
            }
        }
    }

    private func reject(_ name: String, _ args: [String: JSON], _ reason: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        do {
            _ = try parse(name, args)
            Issue.record("Expected rejection: \(reason)", sourceLocation: sourceLocation)
        } catch let error as DecisionError {
            #expect(error.code == "invalid_arguments", sourceLocation: sourceLocation)
            #expect(error.message.contains(reason), sourceLocation: sourceLocation)
            #expect(!(error.message + error.hint).contains("private-marker"), sourceLocation: sourceLocation)
        }
    }

    @Test func discoverySeparatesActionObservationAndApproval() throws {
        let data = try JSONEncoder().encode(ServerTools.tools)
        let tools = try #require(try JSON(data: data).array)
        var schemas: [String: JSON] = [:]
        for tool in tools {
            let name = try #require(tool["name"].string)
            let schema = tool["inputSchema"]
            #expect(schema["type"] == .string("object"))
            #expect(schema["additionalProperties"] == .bool(false))
            let properties = try #require(schema["properties"].object)
            for key in ["text", "textStdin", "confirmAction", "confirmOnly", "approve", "config", "apiKeyEnv"] { #expect(properties[key] == nil) }
            schemas[name] = schema
        }
        let action = try #require(schemas["desktop_run"])
        let inspection = try #require(schemas["desktop_inspect"])
        #expect(inspection["properties"]["goal"] == .null)
        #expect(action["required"] == .array([.string("goal")]))
        #expect(action["not"]["required"] == .array([.string("expectText"), .string("expectStep")]))
        #expect(action["if"]["required"] == .array([.string("app"), .string("expectStep")]))
        #expect(action["then"]["required"] == .array([.string("windowId")]))
        for (key, bounds) in ["maxSteps": 1...40, "maxCalls": 1...80, "maxRecoveries": 0...3, "timeoutMs": 1...2_147_483_647] {
            let field = action["properties"][key]
            #expect(field["type"] == .string("integer"))
            #expect(field["minimum"] == .int(bounds.lowerBound))
            #expect(field["maximum"] == .int(bounds.upperBound))
        }
        #expect(action["properties"]["maxUsd"]["exclusiveMinimum"] == .int(0))
        for schema in [action, inspection] {
            let targets = try #require(schema["oneOf"].array)
            let yab = try #require(targets.first { $0["properties"]["backend"]["const"] == .string("yab") })
            #expect(yab["required"] == .array([.string("url"), .string("backend"), .string("allowYab")]))
            #expect(yab["properties"]["allowYab"]["const"] == .bool(true))
        }
        for name in ["desktop_cancel", "desktop_resume"] {
            let schema = try #require(schemas[name])
            #expect(schema["required"] == .array([.string("taskId")]))
            let properties = try #require(schema["properties"].object)
            #expect(Array(properties.keys) == ["taskId"])
            #expect(properties["taskId"]?["maxLength"] == .int(128))
        }
    }

    @Test func optionLikeInputsStayDataThroughCLIParsing() throws {
        let query = "--config=/tmp/other"
        let command = "--confirm-action=" + String(repeating: "a", count: 64)
        let steps = ["--allow-yab", "--", "--text-stdin"]
        let call = try parse(
            "desktop_run", ["app": app, "goal": .string(command), "query": .string(query), "windowId": .string("w-23"), "expectStep": .array(steps.map(JSON.string)), "dryRun": .bool(false)])
        guard case .run(let options) = call else {
            Issue.record("Expected run")
            return
        }
        #expect(options.command == "run" && options.json)
        #expect(options.goal == command)
        #expect(options.query == query)
        #expect(options.expectSteps == steps)
        #expect(options.windowID == "w-23")
        #expect(options.confirmAction == nil && !options.confirmOnly)
        #expect(!options.allowYab && !options.dryRun && options.text.isEmpty)
    }

    @Test func browserConsentMustAccompanyAnExplicitYabTarget() throws {
        let call = try parse("desktop_inspect", ["url": url, "backend": .string("yab"), "allowYab": .bool(true), "select": .array([.string("Tables"), .string("--new-tab")])])
        guard case .inspect(let options) = call else {
            Issue.record("Expected inspection")
            return
        }
        #expect(options.command == "inspect" && options.json)
        #expect(options.url == url.string && options.backend == "yab" && options.allowYab)
        #expect(options.select == ["Tables", "--new-tab"])
        let invalid: [[String: JSON]] = [
            ["backend": .string("yab")], ["backend": .string("yab"), "allowYab": .bool(false)], ["backend": .string("yab"), "allowYab": .string("true")], ["allowYab": .bool(true)],
            ["backend": .string("agent-browser"), "allowYab": .bool(true)],
        ]
        for var args in invalid {
            args["url"] = url
            try reject("desktop_inspect", args, "allowYab")
            args["goal"] = goal
            try reject("desktop_run", args, "allowYab")
        }
    }

    @Test func invalidTargetsFailBeforeRunningOrInspecting() throws {
        let cases: [([String: JSON], String)] = [
            ([:], "exactly one"), (["app": app, "url": url], "exactly one"), (["app": app, "backend": .string("agent-browser")], "desktop target"),
            (["app": app, "backend": .string("yab"), "allowYab": .bool(true)], "desktop target"), (["app": app, "allowYab": .bool(false)], "desktop target"),
            (["app": app, "backend": .string("agent-desktop"), "query": .string("Next")], "query requires Cua"), (["app": app, "select": .array([.string("Next")])], "desktop target"),
            (["app": app, "windowId": .string("w-1x")], "numeric windowId"), (["app": app, "windowId": .int(12)], "windowId"),
            (["app": app, "backend": .string("agent-desktop"), "windowId": .string("--help")], "windowId"), (["app": app, "query": .string("\n")], "query"),
            (["url": url, "windowId": .string("1")], "browser target"), (["url": url, "query": .string("Menu")], "browser target"), (["url": url, "backend": .string("cua")], "browser target"),
            (["url": url, "backend": .string("chromium")], "backend"), (["url": url, "select": .array([])], "select"), (["url": url, "select": .array([.string("valid"), .string(" ")])], "select"),
            (["url": url, "select": .string("Yes")], "select"), (["url": url, "select": .array(Array(repeating: .string("x"), count: 41))], "select"),
        ]
        for (var args, reason) in cases {
            try reject("desktop_inspect", args, reason)
            args["goal"] = goal
            try reject("desktop_run", args, reason)
        }
        for name in [" ", "--help", "Demo\0", " Demo", "Demo ", String(repeating: "a", count: 257)] { try reject("desktop_inspect", ["app": .string(name)], "Invalid app") }
    }

    @Test func validationRequiresAGoalAndCompatibleVerification() throws {
        try reject("desktop_run", ["app": app], "goal is required")
        try reject("desktop_run", ["app": app, "goal": .string(" ")], "Invalid goal")
        try reject("desktop_run", ["app": app, "goal": goal, "expectStep": .array([.string("Opened")])], "requires windowId")
        try reject("desktop_run", ["url": url, "goal": goal, "expectStep": .array([.string("Opened")]), "expectText": .string("Finished")], "excludes expectText")
        try reject("desktop_run", ["app": app, "goal": goal, "expectText": .string("")], "Invalid expectText")
        try reject("desktop_run", ["app": app, "goal": goal, "model": .string("jev"), "fallbackModel": .string("jev")], "different fallbackModel")
        try reject("desktop_inspect", ["app": app, "goal": goal], "Unsupported")
    }

    @Test func ambiguousOrCredentialBearingURLsAreNotReflected() throws {
        for address in [
            "file:///private-marker", "https:private-marker", "https:///private-marker", "https://private-marker\\example.test", "https://example.test/\nprivate-marker",
            "https://@private-marker.test/", "https://user:private-marker@example.test/",
        ] { try reject("desktop_inspect", ["url": .string(address)], "Invalid url") }
        for address in ["https://private-marker:65536/", "https://example.test/%zzprivate-marker"] { try reject("desktop_inspect", ["url": .string(address)], "absolute HTTP") }
        for suffix in ["?api%5Fkey=", "?sort=asc&api+key=", "#access_token=", "#access%5Ftoken%3D"] {
            try reject("desktop_inspect", ["url": .string("https://example.test/" + suffix + "private-marker")], "credentials")
        }
    }

    @Test func noUndeclaredChannelsForCredentialsApprovalsOrConfiguration() throws {
        let extras: [String: JSON] = [
            "config": .string("/tmp/private-marker"), "noConfig": .bool(true), "apiKeyEnv": .string("private-marker"), "confirmAction": .string(String(repeating: "a", count: 64)),
            "confirmOnly": .bool(true), "approve": .bool(true), "textStdin": .bool(true), "text": .array([.string("private-marker")]), "stdin": .string("private-marker"),
            "argv": .array([.string("--help")]), "taskId": .string("fake"), "constructor": .bool(true), "__proto__": .object([:]), "private-marker": .null,
        ]
        for (key, value) in extras { try reject("desktop_run", ["app": app, "goal": goal, key: value], "Unsupported") }
        for (key, value) in ["model": "GEMINI_API_KEY", "fallbackModel": "--version", "visual": "yes"] { try reject("desktop_run", ["app": app, "goal": goal, key: .string(value)], "Invalid \(key)") }
        try reject("private-marker", ["app": app, "goal": goal], "Unknown tool")
    }

    @Test func spendingLimitsRoundTripWithoutExponentOrRoundingLoss() throws {
        for amount in [1e-7, 1.2345678901234567e-10, 1e20, Double.leastNonzeroMagnitude, Double.greatestFiniteMagnitude] {
            let call = try parse(
                "desktop_run",
                [
                    "url": url, "goal": goal, "model": .string("jev-1.16.0"), "fallbackModel": .string("gemini"), "visual": .string("auto"), "dryRun": .bool(true), "maxSteps": .double(40),
                    "maxCalls": .int(80), "timeoutMs": .int(2_147_483_647), "maxRecoveries": .int(0), "maxUsd": .double(amount), "expectText": .string("Done"),
                ])
            guard case .run(let options) = call else {
                Issue.record("Expected run")
                return
            }
            #expect(options.maxUSD == amount)
            #expect(options.maxSteps == 40 && options.maxCalls == 80)
            #expect(options.timeoutMs == 2_147_483_647 && options.maxRecoveries == 0)
            #expect(options.dryRun && options.visual == "auto")
            #expect(options.model == "jev-1.16.0" && options.fallbackModel == "gemini")
            #expect(options.expectText == "Done")
        }
    }

    @Test func rejectNumericCoercionNonfiniteAndOutOfBudgetValues() throws {
        let cases: [String: [JSON]] = [
            "maxSteps": [.int(0), .int(41), .double(1.5), .string("5")], "maxCalls": [.int(0), .int(81), .double(.infinity)], "timeoutMs": [.int(0), .int(2_147_483_648), .bool(false)],
            "maxRecoveries": [.int(-1), .int(4), .double(.nan)], "maxUsd": [.int(0), .int(-1), .double(.nan), .double(.infinity), .string("0.01")],
        ]
        for (key, values) in cases { for value in values { try reject("desktop_run", ["app": app, "goal": goal, key: value], "Invalid \(key)") } }
    }

    @Test func resumeAndCancelAcceptOnlyTheOriginalOpaqueID() throws {
        for name in ["desktop_resume", "desktop_cancel"] {
            for id in ["0", " 007 ", String(repeating: "a", count: 128)] {
                let call = try ServerTools.parse(name, arguments: ["taskId": .string(id)])
                switch (name, call) {
                case ("desktop_resume", .resume(let task)), ("desktop_cancel", .cancel(let task)): #expect(task == id)
                default: Issue.record("Wrong task operation")
                }
            }
            let invalid: [[String: JSON]] = [
                [:], ["taskId": .int(0)], ["taskId": .string(" ")], ["taskId": .string("a\nb")], ["taskId": .string("a\u{85}b")], ["taskId": .string("a\u{2028}b")],
                ["taskId": .string(String(repeating: "a", count: 129))], ["taskId": .string("0"), "app": app], ["taskId": .string("0"), "approve": .bool(true)],
                ["taskId": .string("0"), "confirmationCode": .string(String(repeating: "a", count: 64))],
            ]
            for args in invalid { try reject(name, args, "only the original request ID") }
        }
    }
}
