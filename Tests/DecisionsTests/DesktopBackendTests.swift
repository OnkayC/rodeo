import Foundation
import Synchronization
import Testing

@testable import Decisions

struct DesktopBackendTests {
    private actor Script {
        var calls: [[String]] = []
        var inputs: [Data] = []
        private let replies: [ProcessResult]
        private let onLastReply: (@Sendable () -> Void)?

        init(_ replies: [ProcessResult], onLastReply: (@Sendable () -> Void)? = nil) {
            self.replies = replies
            self.onLastReply = onLastReply
        }

        func invoke(_ args: [String], input: Data?) throws -> ProcessResult {
            let index = calls.count
            calls.append(args)
            if let input { inputs.append(input) }
            guard index < replies.count else {
                Issue.record("Unexpected desktop command: \(args.first ?? "")")
                throw DecisionError("backend_error", "Unexpected command")
            }
            if index == replies.count - 1 { onLastReply?() }
            return replies[index]
        }
    }

    private func backend(_ script: Script, pinned: Bool = true, visual: Bool = false, preview: Bool = false) async throws -> DesktopBackend {
        var options = Options()
        options.app = "Editor"
        options.backend = "agent-desktop"
        options.windowID = pinned ? "w-42" : nil
        options.visual = visual ? "auto" : "off"
        options.dryRun = preview
        return try await DesktopBackend(options, environment: ["JEV_VERIFY_MS": "0"], invoke: { try await script.invoke($0, input: $1) })
    }

    private func result(_ json: String, status: Int32 = 0) -> ProcessResult { ProcessResult(stdout: Data(json.utf8), status: status) }
    private func ok(_ data: String) -> ProcessResult { result("{\"ok\":true,\"data\":\(data)}") }
    private func snapshot(_ tree: String, metadata: String = #""complete":true"#) -> ProcessResult { ok(#"{"window":{"id":"w-42","title":"Draft"},\#(metadata),"tree":\#(tree)}"#) }
    private var none: ProcessResult { ok(#"{"surfaces":[]}"#) }
    private var verified: ProcessResult { ok(#"{"disposition":{"delivery":"delivered_verified"}}"#) }
    private var button: String { #"{"role":"button","ref_id":"@s1:e1","name":"Next","available_actions":["Click"]}"# }
    private let scope = ["--app", "Editor", "--window-id", "w-42"]
    private var read: [String] { ["snapshot"] + scope + ["--compact", "--include-bounds"] }

    @Test func evidenceIsExactIndependentAndNeverAnActionLabelOrAncestor() async throws {
        let tree = #"""
            {"role":"window","name":"Editor","children":[
              {"role":"heading","name":" Reports ","ref_id":"@s1:e9","available_actions":["Click"],"children":[
                {"role":"button","name":"Go","ref_id":"@s1:e1","available_actions":["Click"],"children":[{"role":"statictext","name":"Go"}]}]},
              {"role":"statictext","value":"Ready"}, {"role":"statictext","value":42},
              {"role":"textfield","name":"Input: private","value":"private","description":"private","ref_id":"@s1:e2","available_actions":["SetValue"],
               "children":[{"role":"statictext","name":"Typed"}]},
              {"role":"custom","available_actions":["SetValue"],"children":[{"role":"heading","name":"Echo"}]},
              {"role":"group","states":["hidden"],"children":[{"role":"statictext","name":"Not here"}]},
              {"role":"statictext","states":["offscreen"],"name":"Old page"},
              {"role":"textbox","subrole":"AXSecureTextField","ref_id":"@s1:e3","name":"Account","available_actions":["Click","SetValue"]},
              {"role":"textbox","placeholder":"Security code","ref_id":"@s1:e4","available_actions":["Click","SetValue"]},
              {"role":"button","states":["disabled"],"ref_id":"@s1:e5","available_actions":["Click"]},
              {"role":"treeitem","name":"Files","ref_id":"@s1:e6","available_actions":["Click"],"children":[
                {"role":"cell","name":"Files","ref_id":"@s1:e7","available_actions":["Click"]}]}
            ]}
            """#
        let script = Script([none, snapshot(tree)])
        let desktop = try await backend(script)
        let seen = try await desktop.observe(root: nil, expected: "--headed")
        #expect(seen.evidence == [" Reports ", "Ready"])
        #expect(seen.controls.map(\.name) == ["Go", "", "Files"])
        #expect(seen.controls.first?.path == ["window \"Editor\"", "heading"])
        #expect(seen.controls.first(where: { $0.role == "textfield" })?.description == nil)
        #expect(await script.calls == [["list-surfaces"] + scope, read])
    }

    @Test(arguments: [#""states":["disabled"]"#, #""disabled":true"#, #""enabled":false"#]) func enablingVisibleControlsDoesNotCreateAReceipt(_ disabled: String) async throws {
        let children = #"[{"role":"statictext","name":"Saved"},\#(button)]"#
        let before = snapshot(#"{"role":"group",\#(disabled),"children":\#(children)}"#)
        let after = snapshot(#"{"role":"group","children":\#(children)}"#)
        let desktop = try await backend(Script([none, before, none, after]))
        let disabledGroup = try await desktop.observe(root: nil, expected: "Saved")
        let enabledGroup = try await desktop.observe(root: nil, expected: "Saved")
        #expect(disabledGroup.controls.isEmpty)
        #expect(enabledGroup.controls.map(\.name) == ["Next"])
        #expect(disabledGroup.evidence == ["Saved"])
        #expect(enabledGroup.evidence == ["Saved"])
        #expect(!Safety.transition(disabledGroup, enabledGroup, expected: "Saved"))
    }

    @Test func incompleteSnapshotsRetainPartialControlsButCannotProveAbsence() async throws {
        for metadata in [#""complete":false"#, #""complete":true,"truncated":true"#, #""truncated":false"#] {
            let script = Script([none, snapshot(button, metadata: metadata)])
            let desktop = try await backend(script)
            let seen = try await desktop.observe(root: nil, expected: "Saved")
            #expect(seen.evidence == nil)
            #expect(seen.truncated)
            #expect(seen.controls.map(\.name) == ["Next"])
        }
    }

    @Test func drillWidenAndOverlayRespectTheOriginalWindow() async throws {
        let region = #"{"role":"group","ref_id":"@s1:e7","children_count":8}"#
        let detail = #"{"role":"group","ref_id":"@s1:e7","children":[\#(button)]}"#
        let hidden = #"{"role":"window","children":[{"role":"statictext","name":"behind"},{"role":"sheet"}]}"#
        let foreground = #"{"role":"sheet","children":[{"role":"statictext","name":"front"}]}"#
        let script = Script([none, snapshot(region), none, snapshot(detail), none, snapshot(hidden), snapshot(foreground)])
        let desktop = try await backend(script, pinned: false)
        let seen = try await desktop.observe(root: nil, expected: nil)
        let group = try #require(seen.controls.first)
        #expect(group.actions == [.drill])
        let drill = Action(operation: .drill, control: group, observationID: seen.id)
        #expect(try await desktop.execute(drill) == .verified)
        let inside = try await desktop.observe(root: group.ref, expected: nil)
        #expect(inside.controls.map(\.name) == ["Next"])
        #expect(inside.root == group.ref)
        let widen = Action(operation: .widen, control: nil, observationID: inside.id)
        #expect(try await desktop.execute(widen) == .verified)
        let sheet = try await desktop.observe(root: nil, expected: nil)
        #expect(sheet.root == nil)
        #expect(sheet.surface == "sheet")
        #expect(sheet.evidence == ["front"])
        let expected = [
            ["list-surfaces", "--app", "Editor"], ["snapshot", "--app", "Editor", "--compact", "--include-bounds"], ["list-surfaces"] + scope, read + ["--root", "@s1:e7"], ["list-surfaces"] + scope,
            read, read + ["--surface", "sheet"],
        ]
        #expect(await script.calls == expected)
    }

    @Test(arguments: [true, false]) func dismissingAnOverlayDuringDrillReturnsToTheWholeWindow(listed: Bool) async throws {
        let region = snapshot(#"{"role":"group","ref_id":"@s1:e7","children_count":8}"#)
        let surfaces = ok(#"{"surfaces":[{"type":"sheet","window_id":"w-42"}]}"#)
        let inside = snapshot(#"{"role":"group","ref_id":"@s1:e7","children":[{"role":"sheet"}]}"#)
        let sheet = snapshot(#"{"role":"sheet","children":[{"role":"statictext","name":"Review"}]}"#)
        let script = Script([none, region] + (listed ? [surfaces] : [none, inside]) + [sheet, none, snapshot(button)])
        let desktop = try await backend(script)
        let initial = try await desktop.observe(root: nil, expected: nil)
        let group = try #require(initial.controls.first)
        let drill = Action(operation: .drill, control: group, observationID: initial.id)
        try #require(try await desktop.execute(drill) == .verified)
        let overlay = try await desktop.observe(root: group.ref, expected: nil)
        #expect(overlay.surface == "sheet")
        #expect(overlay.root == nil)
        let dismissed = try await desktop.observe(root: overlay.root, expected: nil)
        #expect(dismissed.surface == "window")
        #expect(dismissed.controls.map(\.name) == ["Next"])
        #expect(await script.calls.last == read)
    }

    @Test func listedOverlayOwnsInputAndCannotBeReplacedByAWindowCapture() async throws {
        let surfaces = ok(#"{"surfaces":[{"type":"menu"},{"type":"alert","window_id":"w-42"}]}"#)
        let modal = ok(#"{"surface":{"type":"alert","window_id":"w-42"},"complete":true,"tree":\#(button)}"#)
        let script = Script([surfaces, modal])
        let desktop = try await backend(script, visual: true)
        let alert = try await desktop.observe(root: nil, expected: nil)
        #expect(alert.surface == "alert")
        await #expect(throws: DecisionError.self) { try await desktop.capture(alert) }
        #expect(await script.calls == [["list-surfaces"] + scope, read + ["--surface", "alert"]])
    }

    @Test func missingConflictingOrDuplicatedIdentitiesNeverAuthorizeARead() async throws {
        let mismatch = ok(#"{"window":{"id":"w-42"},"surface":{"window_id":"w-43"},"tree":\#(button)}"#)
        let stale = result(#"{"ok":false,"error":{"code":"WINDOW_NOT_FOUND","message":"private reply"}}"#, status: 1)
        let cases: [([ProcessResult], String)] = [
            ([none, mismatch], "surface_outside_window"), ([none, ok(#"{"tree":\#(button)}"#)], "surface_outside_window"), ([none, stale], "window_closed"),
            ([none, snapshot(#"{"role":"window","children":[\#(button),\#(button)]}"#)], "backend_error"),
            ([none, snapshot(#"{"role":"button","ref_id":"--headed","available_actions":["Click"]}"#)], "backend_error"), ([ok(#"{"surfaces":[{"type":"menu"},{"type":"menu"}]}"#)], "backend_error"),
            ([ok(#"{"surfaces":[{"type":"sheet"}]}"#), mismatch], "surface_outside_window"), ([none, result("private raw error", status: 1)], "backend_error"),
        ]
        for (replies, code) in cases {
            let script = Script(replies)
            let desktop = try await backend(script)
            let error = try await #require(throws: DecisionError.self) { try await desktop.observe(root: nil, expected: nil) }
            #expect(error.code == code)
            #expect(!error.message.contains("private"))
            #expect(await script.calls.count == replies.count)
        }
    }

    @Test func onlySafeUnsupportedSkeletonReadsMayRetryAtLimitedDepth() async throws {
        let unsupported = refusal("ACTION_NOT_SUPPORTED", "safe", "not_delivered")
        let script = Script([none, unsupported, snapshot(button)])
        let desktop = try await backend(script, preview: true)
        let shallow = try await desktop.observe(root: nil, expected: nil)
        #expect(shallow.evidence == nil)
        #expect(shallow.controls.map(\.name) == ["Next"])
        let args = ["snapshot"] + scope + ["-i", "--compact", "--include-bounds"]
        #expect(await script.calls == [["list-surfaces"] + scope, args + ["--skeleton"], args + ["--max-depth", "4"]])
        let full = Script([none, unsupported])
        let required = try await backend(full, preview: true)
        await #expect(throws: DecisionError.self) { try await required.observe(root: nil, expected: "Saved") }
        #expect(await full.calls == [["list-surfaces"] + scope, read])
    }

    @Test func aFieldValueCannotBeExposedByANestedControlOrItsPath() async throws {
        let tree = #"""
            {"role":"textfield","name":"Search","value":"hidden input","children":[
              {"role":"group","name":"hidden input","children":[
                {"role":"button","ref_id":"@s1:e1","name":"Clear","description":"Clear hidden input","available_actions":["Click"]}]}]}
            """#
        let desktop = try await backend(Script([none, snapshot(tree)]))
        let seen = try await desktop.observe(root: nil, expected: nil)
        let control = try #require(seen.controls.first)
        #expect(control.name == "Clear")
        #expect(control.description == nil)
        #expect(control.path == ["textfield \"Search\"", "group"])
    }

    @Test(arguments: ["", "inner input"]) func nestedTextboxesCannotExposeEnclosingValues(_ inner: String) async throws {
        let tree = #"""
            {"role":"textfield","value":"outer input","children":[
              {"role":"textbox","value":"\#(inner)","children":[
                {"role":"group","name":"Results for outer input","children":[
                  {"role":"button","ref_id":"@s1:e1","name":"Clear outer input","description":"\#(inner)","available_actions":["Click"]}]}]}]}
            """#
        let desktop = try await backend(Script([none, snapshot(tree)]))
        let seen = try await desktop.observe(root: nil, expected: nil)
        let control = try #require(seen.controls.first)
        #expect(control.name.isEmpty)
        #expect(control.description == nil)
        #expect(control.path == ["textfield", "textbox", "group"])
    }

    @Test func maskingADestructiveButtonCannotMakeItsClickLowRisk() async throws {
        let tree = #"""
            {"role":"window","children":[
              \#(button),
              {"role":"button","ref_id":"@s1:e2","name":"Delete","value":"Delete","available_actions":["Click"]}]}
            """#
        let desktop = try await backend(Script([none, snapshot(tree)]))
        let seen = try await desktop.observe(root: nil, expected: nil)
        let masked = try #require(seen.controls.first { $0.ref == "@s1:e2" })
        #expect(masked.name.isEmpty)
        #expect(Safety.destructive(masked))
        let lowRiskClicks = seen.controls.filter { Candidates.actions(for: $0).contains(.click) && !Safety.destructive($0) }
        #expect(lowRiskClicks.map(\.ref) == ["@s1:e1"])
    }

    @Test func rootedReadCannotEscapeThePinnedWindowOrFallBackToTheWindowTree() async throws {
        let region = #"{"role":"group","ref_id":"@s1:e2","children_count":3}"#
        let script = Script([none, snapshot(region), none, ok(#"{"window":{"id":"w-9"},"tree":\#(region)}"#)])
        let desktop = try await backend(script)
        let initial = try await desktop.observe(root: nil, expected: nil)
        let drill = Action(operation: .drill, control: initial.controls.first, observationID: initial.id)
        #expect(try await desktop.execute(drill) == .verified)
        let error = try await #require(throws: DecisionError.self) { try await desktop.observe(root: "@s1:e2", expected: nil) }
        #expect(error.code == "root_outside_window")
    }

    @Test func onlyQualifiedObservedTargetsCanReceiveOneAction() async throws {
        let cases: [(Decisions.Operation, String, [String])] = [
            (.click, "Click", ["click"]), (.check, "Toggle", ["check"]), (.uncheck, "Toggle", ["uncheck"]), (.expand, "Expand", ["expand"]), (.collapse, "Collapse", ["collapse"]),
            (.scroll, "Scroll", ["scroll", "--direction", "down"]),
        ]
        for (operation, capability, command) in cases {
            let state = operation == .uncheck ? "checked" : "unchecked"
            let node = #"{"role":"checkbox","name":"Reports","ref_id":"@s1:e17","states":["\#(state)"],"available_actions":["\#(capability)"]}"#
            let script = Script([none, snapshot(node), none, verified])
            let desktop = try await backend(script)
            let seen = try await desktop.observe(root: nil, expected: nil)
            let action = Action(operation: operation, control: seen.controls.first, observationID: seen.id)
            #expect(try await desktop.execute(action) == .verified)
            #expect(try await desktop.execute(action) == .notDelivered)
            #expect(await script.calls.last == command + ["--", "@s1:e17"])
        }
    }

    @Test func staleForgedAmbiguousAndObscuredActionsDoNotReachTheDriver() async throws {
        let twin = button.replacingOccurrences(of: "e1", with: "e2")
        let tree = #"{"role":"window","children":[\#(button),\#(twin)]}"#
        let script = Script([none, snapshot(tree), none, snapshot(button), none, snapshot(button), ok(#"{"surfaces":[{"type":"menu"}]}"#)])
        let desktop = try await backend(script)
        let first = try await desktop.observe(root: nil, expected: nil)
        let ambiguous = Action(operation: .click, control: first.controls.first, observationID: first.id)
        #expect(try await desktop.execute(ambiguous) == .notDelivered)
        let second = try await desktop.observe(root: nil, expected: nil)
        let forged = Control(ref: "@s1:e1", role: "button", name: "Send", actions: [.click])
        #expect(try await desktop.execute(Action(operation: .click, control: forged, observationID: second.id)) == .notDelivered)
        let latest = try await desktop.observe(root: nil, expected: nil)
        let stale = Action(operation: .click, control: second.controls.first, observationID: second.id)
        #expect(try await desktop.execute(stale) == .notDelivered)
        let obstructed = Action(operation: .click, control: latest.controls.first, observationID: latest.id)
        #expect(try await desktop.execute(obstructed) == .notDelivered)
        #expect(await script.calls.allSatisfy { $0.first != "click" })
    }

    @Test func failedProcessesAndUncertainReceiptsCannotClaimSuccessfulDelivery() async throws {
        let cases: [(ProcessResult, Delivery)] = [
            (ok(#"{"disposition":{"delivery":"delivered_unverified"}}"#), .unverified), (ProcessResult(stdout: verified.stdout, status: 2), .uncertain), (ok("{}"), .uncertain),
            (result(#"{"ok":true,"error":{"code":"TIMEOUT"},"data":{"disposition":{"delivery":"delivered_verified"}}}"#), .uncertain),
            (result(#"{"ok":false,"error":{"code":"ACTION_FAILED","disposition":{"delivery":"not_delivered"}}}"#, status: 1), .notDelivered),
            (result(#"{"ok":false,"error":{"code":"TIMEOUT","disposition":{"delivery":"delivery_uncertain"}}}"#), .uncertain),
        ]
        for (reply, delivery) in cases {
            let script = Script([none, snapshot(button), none, reply])
            let desktop = try await backend(script)
            let seen = try await desktop.observe(root: nil, expected: nil)
            let action = Action(operation: .click, control: seen.controls.first, observationID: seen.id)
            #expect(try await desktop.execute(action) == delivery)
            #expect(try await desktop.execute(action) == .notDelivered)
        }
    }

    private func field(_ value: String) -> String { #"{"role":"textfield","ref_id":"@s1:e3","name":"Search","value":"\#(value)","available_actions":["SetValue","TypeText"]}"# }
    private func refusal(_ code: String, _ retry: String, _ delivery: String) -> ProcessResult {
        result(#"{"ok":false,"error":{"code":"\#(code)","disposition":{"retry":"\#(retry)","delivery":"\#(delivery)"}}}"#, status: 1)
    }

    @Test func valueWritesUseStdinAndNeverFallBackOnPolicyDenialOrUncertainDelivery() async throws {
        let cases: [(ProcessResult, Delivery)] = [
            (verified, .verified), (refusal("POLICY_DENIED", "safe", "not_delivered"), .notDelivered), (refusal("ACTION_FAILED", "unsafe", "not_delivered"), .notDelivered),
            (refusal("TIMEOUT", "safe", "delivery_uncertain"), .uncertain), (refusal("AMBIGUOUS_TARGET", "safe", "not_delivered"), .notDelivered),
            (result(#"{"ok":false,"data":{"disposition":{"delivery":"delivered_verified"}},"error":{"code":"ACTION_FAILED","disposition":{"retry":"safe","delivery":"not_delivered"}}}"#), .uncertain),
            (result(#"{"ok":false,"error":{"code":"ACTION_NOT_SUPPORTED"}}"#), .uncertain),
        ]
        for (reply, delivery) in cases {
            let script = Script([none, snapshot(field("")), none, reply])
            let desktop = try await backend(script)
            let seen = try await desktop.observe(root: nil, expected: nil)
            let text = delivery == .verified ? "--headed\n試験" : "--headed 試験"
            let action = Action(operation: .typeText, control: seen.controls.first, text: text, observationID: seen.id)
            #expect(try await desktop.execute(action) == delivery)
            #expect(await script.inputs == [Data(text.utf8)])
            #expect(await script.calls == [["list-surfaces"] + scope, read, ["list-surfaces"] + scope, ["set-value", "--stdin", "--", "@s1:e3"]])
        }
    }

    @Test(arguments: ["click", "set-value", "type"]) func reachingTheDeadlineDuringPreflightStopsTheNextMutation(_ command: String) async throws {
        final class Clock: Sendable { let instant = Mutex(ContinuousClock.now) }
        let clock = Clock()
        var options = Options()
        options.timeoutMs = 1_000
        let budget = Budget(options, now: { clock.instant.withLock { $0 } })
        let click = command == "click"
        let listing = ["list-surfaces"] + scope
        var replies = [none, snapshot(click ? button : field("")), none]
        var expected = [listing, read, listing]
        if command == "type" {
            replies += [refusal("ACTION_NOT_SUPPORTED", "safe", "not_delivered"), none, snapshot(field(""))]
            expected += [["set-value", "--stdin", "--", "@s1:e3"], listing, read + ["--root", "@s1:e3"]]
        }
        let script = Script(replies) { clock.instant.withLock { $0 += .seconds(1) } }
        let desktop = try await backend(script)
        let seen = try await desktop.observe(root: nil, expected: nil)
        let action = Action(operation: click ? .click : .typeText, control: seen.controls.first, text: click ? nil : "requested", observationID: seen.id, budget: budget)
        let error = try await #require(throws: DecisionError.self) { try await desktop.execute(action) }
        #expect(error.code == "time_limit")
        #expect(await script.calls == expected)
    }

    @Test func insertionNeedsAnEmptyLiveFieldAndIndependentReadbackWithoutClipboardOrGlobalKeys() async throws {
        let safe = refusal("ACTION_NOT_SUPPORTED", "safe", "not_delivered")
        let sent = ok(#"{"disposition":{"delivery":"delivered_unverified"}}"#)
        let cases: [(String, String, Delivery)] = [("existing", "", .notDelivered), ("", "unexpected", .unverified), ("", "requested", .verified)]
        for (prior, final, delivery) in cases {
            var replies = [none, snapshot(field("")), none, safe, none, snapshot(field(prior))]
            if prior.isEmpty { replies += [sent, none, snapshot(field(final))] }
            let script = Script(replies)
            let desktop = try await backend(script)
            let seen = try await desktop.observe(root: nil, expected: nil)
            let action = Action(operation: .typeText, control: seen.controls.first, text: "requested", observationID: seen.id)
            #expect(try await desktop.execute(action) == delivery)
            let listing = ["list-surfaces"] + scope
            let rooted = read + ["--root", "@s1:e3"]
            var expected = [listing, read, listing, ["set-value", "--stdin", "--", "@s1:e3"], listing, rooted]
            if prior.isEmpty { expected += [["type", "--stdin", "--", "@s1:e3"], listing, rooted] }
            #expect(await script.calls == expected)
            #expect(await script.inputs == Array(repeating: Data("requested".utf8), count: prior.isEmpty ? 2 : 1))
        }
    }

    @Test func screenshotsAreOptInScopedAndValidatedWithoutFullScreenFallback() async throws {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let good = ok(#"{"format":"png","data":"\#(png)"}"#)
        let script = Script([none, snapshot(button), none, good])
        let desktop = try await backend(script, visual: true, preview: true)
        let seen = try await desktop.observe(root: nil, expected: nil)
        #expect(try await desktop.capture(seen) == Data(base64Encoded: png))
        let shallow = ["snapshot"] + scope + ["-i", "--compact", "--include-bounds", "--skeleton"]
        #expect(await script.calls == [["list-surfaces"] + scope, shallow, ["list-surfaces"] + scope, ["screenshot"] + scope])
        await desktop.close()
        await #expect(throws: DecisionError.self) { try await desktop.capture(seen) }
        for bad in [ok(#"{"format":"jpeg","data":"\#(png)"}"#), ok(#"{"format":"png","data":"bm90IGEgcG5n"}"#), ok(#"{"format":"png","data":"\#(png)","window_id":"other"}"#)] {
            let scoped = Script([none, snapshot(button), none, bad])
            let driver = try await backend(scoped, visual: true)
            let initial = try await driver.observe(root: nil, expected: nil)
            await #expect(throws: DecisionError.self) { try await driver.capture(initial) }
            #expect(await scoped.calls.last == ["screenshot"] + scope)
        }
        let disabled = Script([none, snapshot(button)])
        let off = try await backend(disabled)
        let initial = try await off.observe(root: nil, expected: nil)
        await #expect(throws: DecisionError.self) { try await off.capture(initial) }
        #expect(await disabled.calls.count == 2)
    }
}
