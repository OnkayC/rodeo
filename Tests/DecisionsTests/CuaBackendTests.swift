import Foundation
import Synchronization
import Testing

@testable import Decisions

private typealias AXFields = [String: JSON]
private let demoWindow: AXFields = ["app_name": .string("Demo"), "pid": .int(4), "window_id": .int(7), "bounds": .object(["x": .int(0), "y": .int(0), "w": .int(100), "h": .int(100)])]
private let frame: AXFields = ["x": .int(0), "y": .int(0), "w": .int(90), "h": .int(90)]
private let button: AXFields = [
    "role": .string("AXButton"), "label": .string("Open"), "actions": .array([.string("AXPress")]), "enabled": .bool(true), "in_web_content": .bool(true), "frame": .object(frame),
]
private let field = replacing(button, ["role": .string("AXTextField"), "placeholder": .string("Search"), "label": .string("Search")])
private let box = replacing(button, ["role": .string("AXCheckBox"), "label": .string("Notifications"), "value": .string("0")])
private let triangle = replacing(box, ["role": .string("AXDisclosureTriangle"), "label": .string("Details")])
private let receipt: AXFields = ["role": .string("AXStaticText"), "value": .string("receipt")]
private let sheet: AXFields = ["role": .string("AXSheet")]
private let delivered: AXFields = ["delivery": .object(["mode": .string("background")]), "committed": .string("unproven")]

private func replacing(_ fields: AXFields, _ overrides: AXFields) -> AXFields { fields.merging(overrides) { _, new in new } }

private func page(_ n: Int, _ rows: [AXFields], _ overrides: AXFields = [:], extra: [AXFields] = [], image: String? = nil) -> JSON {
    let elements = rows.enumerated().map { index, row in JSON.object(replacing(["element_index": .int(index), "element_token": .string("s\(n):\(index)")], row)) }
    let fields: AXFields = [
        "snapshot_id": .string("s\(n)"), "ui_tree_revision": .int(n), "truncated": .bool(false), "elements": .array(elements), "observations": .array(extra.map(JSON.object)),
        "returned_element_count": .int(rows.count), "total_element_count": .int(rows.count),
    ]
    let content: [JSON] = image.map { [.object(["type": .string("image"), "mimeType": .string("image/png"), "data": .string($0)])] } ?? []
    return .object(["content": .array(content), "structuredContent": .object(replacing(replacing(demoWindow, fields), overrides))])
}

private actor CuaFixture: CuaTransport {
    struct Write: Equatable, Sendable {
        let name: String
        let args: AXFields
    }

    let windows: [AXFields]
    let pages: [JSON]
    let result: AXFields
    private(set) var reads: [AXFields] = []
    private(set) var writes: [Write] = []
    private(set) var closed = false
    private var nextSnapshot: (@Sendable () -> Void)?

    init(_ pages: [JSON], windows: [AXFields] = [demoWindow], result: AXFields = delivered) {
        self.pages = pages
        self.windows = windows
        self.result = result
    }

    func onNextSnapshot(_ callback: @escaping @Sendable () -> Void) { nextSnapshot = callback }

    func call(_ name: String, _ arguments: AXFields) throws -> JSON {
        switch name {
        case "list_windows":
            #expect(arguments == ["app": .string("Demo"), "on_screen_only": .bool(true)])
            return .object(["structuredContent": .object(["windows": .array(windows.map(JSON.object))])])
        case "get_window_state":
            let index = reads.count
            reads.append(arguments)
            guard pages.indices.contains(index) else {
                Issue.record("Unexpected extra Cua read")
                throw DecisionError("backend_error", "No more fixture responses.")
            }
            nextSnapshot?()
            nextSnapshot = nil
            return pages[index]
        default:
            writes.append(Write(name: name, args: arguments))
            return .object(["structuredContent": .object(result)])
        }
    }

    func close() { closed = true }

    nonisolated func open(pin: String? = "7", goal: String = "", query: String? = nil, visual: String = "off") async throws -> CuaBackend {
        var options = Options()
        options.app = "Demo"
        options.windowID = pin
        options.goal = goal
        options.query = query
        options.visual = visual
        return try await CuaBackend(options) { self }
    }
}

private func action(_ snapshot: Observation, _ operation: Decisions.Operation, _ text: String? = nil) throws -> Action {
    let control: Control = try #require(snapshot.controls.first)
    return Action(operation: operation, control: control, text: text, observationID: snapshot.id)
}

struct CuaBackendTests {
    @Test func exactWindowSelectionAndStartupCleanup() async throws {
        let other = replacing(demoWindow, ["window_id": .int(9)])
        let partialName = replacing(demoWindow, ["app_name": .string("Demo Test")])
        for windows in [[demoWindow, other], [partialName], []] {
            let driver = CuaFixture([], windows: windows)
            let error = await #expect(throws: DecisionError.self) { try await driver.open(pin: nil) }
            #expect(error?.message.contains("unique") == true)
            #expect(await driver.closed)
        }
        let driver = CuaFixture([page(1, [button])], windows: [partialName, other, replacing(demoWindow, ["app_name": .string("DEMO")])])
        let backend = try await driver.open(pin: "w-7")
        await #expect(throws: DecisionError.self) { try await backend.observe(root: "outside", expected: nil) }
        let seen = try await backend.observe(root: nil, expected: nil)
        #expect(seen.app == "Demo" && seen.windowID == "w-7" && seen.surface == "window")
        await backend.close()
        #expect(await driver.closed)
        await #expect(throws: DecisionError.self) { try await backend.execute(action(seen, .click)) }
        #expect(await driver.writes.isEmpty)
    }

    @Test func webviewPressIsEnabledScopedAndSingleUse() async throws {
        let rows = [
            button, replacing(button, ["enabled": .bool(false)]), replacing(button, ["hidden": .bool(true)]), replacing(button, ["frame": .object(replacing(frame, ["x": .int(100)]))]),
            replacing(button, ["element_token": .string("s2:4:0")]), replacing(button, ["element_token": .string("s2:8")]), replacing(button, ["element_token": .string("old:6")]),
        ]
        let extra = [
            receipt, replacing(receipt, ["value": .string("stale"), "element_token": .string("old:2")]), replacing(receipt, ["value": .string("hidden"), "hidden": .bool(true)]),
            replacing(receipt, ["value": .string("outside"), "frame": .object(replacing(frame, ["y": .int(101)]))]),
        ]
        let driver = CuaFixture([page(1, [button]), page(2, rows, ["ui_tree_revision": .null], extra: extra)])
        let backend = try await driver.open()
        let old = try await backend.observe(root: nil, expected: nil)
        let current = try await backend.observe(root: nil, expected: nil)
        #expect(current.evidence == ["receipt"])
        #expect(current.controls == [Control(ref: "s2:0", role: "button", name: "Open", actions: [.click])])
        await #expect(throws: DecisionError.self) { try await backend.execute(action(old, .click)) }
        let forged = Control(ref: "s2:0", role: "button", name: "Other", actions: [.click])
        await #expect(throws: DecisionError.self) { try await backend.execute(Action(operation: .click, control: forged, observationID: current.id)) }
        let click = try action(current, .click)
        #expect(try await backend.execute(click) == .unverified)
        await #expect(throws: DecisionError.self) { try await backend.execute(click) }
        let args: AXFields = ["pid": .int(4), "window_id": .int(7), "element_token": .string("s2:0"), "delivery_mode": .string("background"), "post_action_wait": .string("none")]
        #expect(await driver.writes == [.init(name: "click", args: args)])
    }

    @Test func tokenlessWindowObservationMovesTheVisibleControlsAndReceipts() async throws {
        let moved = JSON.object(replacing(frame, ["x": .int(200)]))
        let window: AXFields = ["role": .string("AXWindow"), "frame": moved]
        let current = replacing(button, ["frame": moved])
        let outside = replacing(button, ["label": .string("Outside")])
        let visible = replacing(receipt, ["frame": moved])
        let stale = replacing(receipt, ["frame": .object(frame), "value": .string("outside")])
        let backend = try await CuaFixture([page(1, [current, outside], extra: [window, visible, stale])]).open()
        let seen = try await backend.observe(root: nil, expected: nil)
        #expect(seen.controls.map(\.name) == ["Open"])
        #expect(seen.evidence == ["receipt"])
    }

    @Test func correctingAMismatchedStaticTextTokenCannotCreateANewReceipt() async throws {
        let malformed = replacing(receipt, ["element_token": .string("s1:9")])
        let backend = try await CuaFixture([page(1, [button, malformed]), page(2, [button, receipt])]).open()
        let before: Observation?
        do { before = try await backend.observe(root: nil, expected: nil) } catch let error as DecisionError where error.code == "backend_error" { before = nil }
        let after = try await backend.observe(root: nil, expected: nil)
        #expect(after.evidence == ["receipt"])
        if let before {
            #expect(!Safety.hasEvidence(before, app: "Demo", windowID: "w-7"))
            #expect(!Safety.transition(before, after, expected: "receipt"))
        }
    }

    @Test func rejectsMismatchedPartialAndRetiredSnapshotsEvenWhenFiltered() async throws {
        let invalid: [AXFields] = [
            ["pid": .int(9)], ["window_id": .int(8)], ["app_name": .string("Other")], ["snapshot_id": .string("")], ["truncated": .bool(true)], ["nodes_pending": .int(1)],
            ["elements_complete": .bool(false)], ["degraded": .bool(true)], ["returned_element_count": .int(2)], ["filtered_element_count": .int(2)], ["query": .string("Other")],
            ["invalidated_snapshot_ids": .array([.string("s1")])], ["observations_truncated": .bool(true)],
        ]
        for bad in invalid {
            let driver = CuaFixture([page(1, [button], bad)])
            let backend = try await driver.open(goal: "Open Dashboard", query: "Open")
            await #expect(throws: DecisionError.self) { try await backend.observe(root: nil, expected: nil) }
            #expect(await driver.reads.count == 1)
        }
        for extra in [["pid": JSON.int(5)], ["window_id": .int(9)], ["snapshot_id": .string("old")], ["element_token": .string("s2:0")]] {
            let driver = CuaFixture([page(1, [button]), page(2, [button], extra: [replacing(receipt, extra)])])
            let backend = try await driver.open()
            let seen = try await backend.observe(root: nil, expected: nil)
            await #expect(throws: DecisionError.self) { try await backend.observe(root: nil, expected: nil) }
            await #expect(throws: DecisionError.self) { try await backend.execute(action(seen, .click)) }
            #expect(await driver.writes.isEmpty)
        }
    }

    @Test func truncatedWalkRetriesOnlyGoalTermsAndOverlayGuards() async throws {
        let first = page(1, [button], ["truncated": .bool(true), "nodes_pending": .int(5)], extra: [receipt])
        let rows = [button, replacing(button, ["label": .string("Dashboard")]), field, box]
        let second = page(2, rows, ["filtered_element_count": .int(4), "total_element_count": .int(8000)])
        let driver = CuaFixture([first, second])
        let backend = try await driver.open(pin: nil, goal: "Open the Dashboard Dashboard")
        let seen = try await backend.observe(root: nil, expected: nil)
        #expect(seen.truncated && seen.evidence == nil)
        #expect(seen.controls.map(\.name) == ["Dashboard"])
        let reads = await driver.reads
        #expect(reads.first?["query"] == nil)
        #expect(reads.last?["query"] == .string("dashboard|AXSheet|AXAlert|AXMenu|AXDialog|AXSystemDialog|AXPopover"))
        #expect(reads.allSatisfy { $0["pid"] == .int(4) && $0["window_id"] == .int(7) && $0["max_elements"] == .int(5000) && $0["include_screenshot"] == .bool(false) })
        #expect(try await backend.execute(action(seen, .click)) == .unverified)
        #expect(await driver.writes.first?.args["element_token"] == .string("s2:1"))
    }

    @Test func automaticQueryRetryCanProveOnlyTheRequestedVisibleText() async throws {
        let first = page(1, [button], ["truncated": .bool(true)])
        let other = replacing(receipt, ["value": .string("receipt number")])
        let driver = CuaFixture([first, page(2, [], extra: [receipt, other])])
        let backend = try await driver.open(goal: "Find receipt")
        let seen = try await backend.observe(root: nil, expected: "receipt")
        #expect(seen.truncated)
        #expect(seen.evidence == ["receipt"])
        #expect(!Safety.hasEvidence(seen, app: "Demo", windowID: "w-7"))
    }

    @Test func automaticRetryCannotBypassAnOverlayReuseATokenOrAcceptAnotherPartialWalk() async throws {
        let first = page(1, [button], ["truncated": .bool(true)])
        let badRetries: [AXFields] = [["window_id": .int(8)], ["snapshot_id": .string("s1")], ["truncated": .bool(true)], ["observations_truncated": .bool(true)], ["filtered_element_count": .int(5)]]
        for bad in badRetries {
            let driver = CuaFixture([first, page(2, [button], bad)])
            let backend = try await driver.open(goal: "Dashboard")
            await #expect(throws: DecisionError.self) { try await backend.observe(root: nil, expected: nil) }
            #expect(await driver.reads.count == 2)
        }
        let blocked = CuaFixture([page(1, [button], ["truncated": .bool(true)], extra: [sheet])])
        let backend = try await blocked.open(goal: "Dashboard")
        let error = await #expect(throws: DecisionError.self) { try await backend.observe(root: nil, expected: nil) }
        #expect(error?.message.contains("modal") == true)
        #expect(await blocked.reads.count == 1)
        let markdown = CuaFixture([first, page(2, [button], ["tree_markdown": .string("- AXWindow\n  - [91] AXSheet")], extra: [receipt])])
        let retry = try await markdown.open(goal: "Dashboard")
        let seen = try await retry.observe(root: nil, expected: "receipt")
        #expect(seen.controls.isEmpty && seen.evidence == nil && seen.truncated)
    }

    @Test func exactQueryCanAnswerPresenceButCannotEstablishAbsenceOrExposeStatefulActions() async throws {
        let rows = [button, field, box, triangle]
        let split: AXFields = ["elements_complete": .bool(false), "nodes_pending": .int(0), "total_element_count": .int(200)]
        let driver = CuaFixture([page(1, rows, split, extra: [receipt]), page(2, rows, split), page(3, rows, split, extra: [receipt])])
        let backend = try await driver.open(query: "Open|receipt")
        let before = try await backend.observe(root: nil, expected: nil)
        #expect(before.truncated && before.evidence == nil)
        #expect(before.controls.map(\.name) == ["Open"])
        let after = try await backend.observe(root: nil, expected: "receipt")
        #expect(after.truncated && after.evidence == ["receipt"])
        let reads = await driver.reads
        #expect(reads.map { $0["query"] } == Array(repeating: JSON.string("Open|receipt"), count: 3))
        let full = try await CuaFixture([page(1, rows, split)]).open()
        await #expect(throws: DecisionError.self) { try await full.observe(root: nil, expected: nil) }
    }

    @Test func textReplacementAndClearUseOnlyThePinnedTokenAndVerifyDelayedWebKitReadback() async throws {
        let filled = replacing(field, ["value": .string("private"), "label": .string("private"), "description": .string("private")])
        for (before, after, text) in [(field, filled, "private"), (filled, field, "")] {
            let driver = CuaFixture([page(1, [before]), page(2, [before]), page(3, [after])])
            let backend = try await driver.open()
            let seen = try await backend.observe(root: nil, expected: nil)
            #expect(seen.controls == [Control(ref: "s1:0", role: "textfield", name: "Search", actions: [.typeText])])
            let type = try action(seen, .typeText, text)
            #expect(try await backend.execute(type) == .verified)
            await #expect(throws: DecisionError.self) { try await backend.execute(type) }
            let args: AXFields = ["pid": .int(4), "ui_tree_revision": .int(1), "element_token": .string("s1:0"), "value": .string(text)]
            #expect(await driver.writes == [.init(name: "set_value", args: args)])
        }
    }

    @Test func withholdsAmbiguousSensitiveReadOnlyAndValueEchoingFields() async throws {
        let invalid: [AXFields] = [
            ["subrole": .string("AXSecureTextField")], ["description": .string("One-time code")], ["placeholder": .string("API key")], ["read_only": .bool(true)], ["editable": .bool(false)],
            ["value_settable": .bool(false)], ["enabled": .bool(false)], ["protected": .bool(true)],
        ]
        let rows = invalid.map { [replacing(field, $0)] } + [[field, field], [field, sheet]]
        for group in rows {
            let backend = try await CuaFixture([page(1, group)]).open()
            #expect(try await backend.observe(root: nil, expected: nil).controls.isEmpty)
        }
        let sensitive = replacing(field, ["secure": .bool(true), "value": .string("private")])
        let echo = replacing(button, ["label": .string("private")])
        let backend = try await CuaFixture([page(1, [sensitive, echo, replacing(button, ["subrole": .string("AXSecureTextField")])])]).open()
        #expect(try await backend.observe(root: nil, expected: nil).controls.isEmpty)
        for text in ["", "line\nbreak", "tab\tkey", "cr\rkey"] {
            let driver = CuaFixture([page(1, [field])])
            let session = try await driver.open()
            let seen = try await session.observe(root: nil, expected: nil)
            #expect(try await session.execute(action(seen, .typeText, text)) == .notDelivered)
            #expect(await driver.writes.isEmpty)
        }
    }

    @Test func wrongFieldOrUnexpectedIntermediateValueCannotVerifyAWrite() async throws {
        let changed = replacing(field, ["value": .string("new")])
        let invalid = [replacing(changed, ["placeholder": .string("Other")]), replacing(changed, ["url": .string("other")]), replacing(changed, ["value": .string("wrong")])]
        for after in invalid + [field] {
            let driver = CuaFixture([page(1, [field]), page(2, [after]), page(3, [after]), page(4, [after])])
            let backend = try await driver.open()
            let seen = try await backend.observe(root: nil, expected: nil)
            #expect(try await backend.execute(action(seen, .typeText, "new")) == .unverified)
            #expect(await driver.writes.count == 1)
            #expect(await driver.reads.count == (after == field ? 4 : 2))
        }
    }

    @Test func refusesNonbackgroundRejectedAndCrossWindowDeliveryWithoutReadbackOrReplay() async throws {
        let bad: [AXFields] = [
            ["delivery": .object(["mode": .string("foreground")])], ["pid": .int(9)], ["window_id": .int(9)], ["status": .string("refused")], ["error": .string("private")], ["refusal": .bool(true)],
            ["committed": .string("not_committed")],
        ]
        for result in bad {
            let driver = CuaFixture([page(1, [field])], result: replacing(delivered, result))
            let backend = try await driver.open()
            let seen = try await backend.observe(root: nil, expected: nil)
            let type = try action(seen, .typeText, "new")
            #expect(try await backend.execute(type) == .uncertain)
            await #expect(throws: DecisionError.self) { try await backend.execute(type) }
            #expect(await driver.writes.count == 1)
        }
    }

    @Test func scrollRequiresOverflowAndTwoDistinctAnchorsMovingUpTogether() async throws {
        func rows(_ role: String, _ offsets: [Int]) -> [AXFields] {
            let area: AXFields = ["role": .string(role), "frame": .object(frame), "enabled": .bool(true)]
            return [area]
                + zip([20, 50, 110], offsets)
                .map { y, offset in
                    ["role": .string("AXStaticText"), "parent_index": .int(0), "label": .string("row \(y)"), "frame": .object(replacing(frame, ["y": .int(y + offset), "h": .int(10)]))]
                }
        }
        for role in ["AXWebArea", "AXScrollArea"] {
            let before = rows(role, [0, 0, 0])
            for delta in [[-12, -12, -12], [0, 0, 0], [5, 5, 5], [-12, -10, -12], [-30, -30, -30]] {
                let after = rows(role, delta)
                let driver = CuaFixture([page(1, before), page(2, after), page(3, after), page(4, after)])
                let backend = try await driver.open()
                let seen = try await backend.observe(root: nil, expected: nil)
                let expected: Delivery = delta == [-12, -12, -12] ? .verified : .unverified
                #expect(try await backend.execute(action(seen, .scroll)) == expected)
                let args: AXFields = [
                    "direction": .string("down"), "amount": .int(3), "pid": .int(4), "window_id": .int(7), "ui_tree_revision": .int(1), "element_token": .string("s1:0"),
                    "delivery_mode": .string("background"),
                ]
                #expect(await driver.writes == [.init(name: "scroll", args: args)])
            }
            let noScroll = [rows(role, [0, 0, -40]), rows(role, [0, -30, 0]), before + [before[1]]]
            for group in noScroll {
                let backend = try await CuaFixture([page(1, group)]).open()
                #expect(try await backend.observe(root: nil, expected: nil).controls.isEmpty)
            }
        }
    }

    @Test func directionalPressRechecksTheCurrentTokenAndWaitsForTheDesiredState() async throws {
        let on = replacing(box, ["role": .string("AXButton"), "subrole": .string("AXSwitch"), "value": .bool(true)])
        var expanded = replacing(triangle, ["expanded": .bool(true)])
        expanded.removeValue(forKey: "value")
        let cases: [(AXFields, AXFields, Decisions.Operation, String)] = [
            (box, replacing(box, ["value": .string("1"), "selected": .bool(true)]), .check, "unchecked"), (on, replacing(on, ["value": .bool(false)]), .uncheck, "checked"),
            (triangle, replacing(triangle, ["value": .string("on")]), .expand, "collapsed"), (expanded, replacing(expanded, ["expanded": .bool(false)]), .collapse, "expanded"),
        ]
        for (before, after, operation, state) in cases {
            let driver = CuaFixture([page(1, [before]), page(2, [receipt, before]), page(3, [receipt, before]), page(4, [receipt, after])])
            let backend = try await driver.open()
            let seen = try await backend.observe(root: nil, expected: nil)
            #expect(seen.controls.first?.states == [state])
            #expect(seen.controls.first?.actions == [operation])
            await #expect(throws: DecisionError.self) { try await backend.execute(action(seen, .click)) }
            let press = try action(seen, operation)
            #expect(try await backend.execute(press) == .verified)
            await #expect(throws: DecisionError.self) { try await backend.execute(press) }
            let args: AXFields = [
                "pid": .int(4), "window_id": .int(7), "ui_tree_revision": .int(2), "element_token": .string("s2:1"), "delivery_mode": .string("background"), "post_action_wait": .string("none"),
            ]
            #expect(await driver.writes == [.init(name: "click", args: args)])
        }
    }

    @Test func ambiguousMixedOrUnsupportedStateDoesNotBecomeAClick() async throws {
        let invalid: [AXFields] = [
            ["value": .string("2")], ["value": .null], ["selected": .bool(true)], ["enabled": .bool(false)], ["enabled": .null], ["actions": .array([.string("AXShowMenu")])],
            ["role": .string("AXButton"), "expanded": .string("unknown")], ["role": .string("AXButton"), "checked": .bool(false)],
            ["role": .string("AXButton"), "subrole": .string("AXSwitch"), "value": .string("mixed")],
        ]
        let groups =
            invalid.map { [replacing(box, $0)] } + [
                [replacing(triangle, ["expanded": .bool(true)])], [replacing(triangle, ["label": .string("0")])], [box, replacing(box, ["label": .string(" NOTIFICATIONS ")])], [box, sheet],
            ]
        for rows in groups {
            let backend = try await CuaFixture([page(1, rows)]).open()
            #expect(try await backend.observe(root: nil, expected: nil).controls.isEmpty)
        }
    }

    @Test func deadlineReachedDuringDirectionRecheckPreventsThePress() async throws {
        let driver = CuaFixture([page(1, [box]), page(2, [box])])
        let backend = try await driver.open()
        let seen = try await backend.observe(root: nil, expected: nil)
        let control = try #require(seen.controls.first)
        let options = Options()
        let now = Mutex(ContinuousClock.now)
        let budget = Budget(options, now: { now.withLock { $0 } })
        let timeout = Duration.milliseconds(options.timeoutMs)
        await driver.onNextSnapshot { now.withLock { $0 = $0.advanced(by: timeout) } }
        let press = Action(operation: .check, control: control, observationID: seen.id, budget: budget)
        let error = try await #require(throws: DecisionError.self) { try await backend.execute(press) }
        #expect(error.code == "time_limit")
        #expect(await driver.writes.isEmpty)
    }

    @Test func changedStateOrLostIdentityBeforeDeliveryCancelsThePress() async throws {
        let changed = replacing(box, ["value": .string("1")])
        let groups = [[changed], [box, box], [box, ["role": .string("AXDialog")]], [replacing(box, ["automation_id": .string("other")])]]
        for fresh in groups.map({ page(2, $0) }) + [page(2, [box], ["ui_tree_revision": .int(0)])] {
            let driver = CuaFixture([page(1, [box]), fresh])
            let backend = try await driver.open()
            let seen = try await backend.observe(root: nil, expected: nil)
            await #expect(throws: DecisionError.self) { try await backend.execute(action(seen, .uncheck)) }
            let press = try action(seen, .check)
            #expect(try await backend.execute(press) == .notDelivered)
            await #expect(throws: DecisionError.self) { try await backend.execute(press) }
            #expect(await driver.writes.isEmpty)
        }
    }

    @Test func aPressAloneOrChangedObscuredOrAmbiguousReadbackDoesNotVerifyOrReplay() async throws {
        let checked = replacing(box, ["value": .string("1")])
        let groups = [
            [box], [replacing(checked, ["label": .string("Other")])], [checked, checked], [checked, sheet], [replacing(checked, ["enabled": .bool(false)])],
            [replacing(checked, ["checked": .bool(false)])],
        ]
        for rows in groups {
            let driver = CuaFixture([page(1, [box]), page(2, [box]), page(3, rows), page(4, rows), page(5, rows)])
            let backend = try await driver.open()
            let seen = try await backend.observe(root: nil, expected: nil)
            let press = try action(seen, .check)
            #expect(try await backend.execute(press) == .unverified)
            await #expect(throws: DecisionError.self) { try await backend.execute(press) }
            #expect(await driver.writes.count == 1)
        }
    }

    @Test func screenshotRequiresOptInValidFrameAndTheSameCurrentObservation() async throws {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let valid: AXFields = ["screenshot_frame_valid": .bool(true), "capture_id": .string("capture")]
        let initial = page(1, [button, field], valid, image: png)
        let off = try await CuaFixture([initial]).open()
        let noImage = try await off.observe(root: nil, expected: nil)
        await #expect(throws: DecisionError.self) { try await off.capture(noImage) }
        let driver = CuaFixture([
            initial, page(2, [button], ["screenshot_frame_valid": .bool(false)], image: png), page(3, [button, sheet], valid, image: png), page(4, [button], valid, image: "AA=="),
        ])
        let backend = try await driver.open(visual: "auto")
        let seen = try await backend.observe(root: nil, expected: nil)
        #expect(seen.controls.map(\.name) == ["Open"])
        #expect(try await backend.capture(seen).base64EncodedString() == png)
        for _ in 0..<3 {
            let invalid = try await backend.observe(root: nil, expected: nil)
            await #expect(throws: DecisionError.self) { try await backend.capture(invalid) }
        }
        await #expect(throws: DecisionError.self) { try await backend.capture(seen) }
        let reads = await driver.reads
        #expect(reads.allSatisfy { $0["include_screenshot"] == .bool(true) && $0["screenshot_format"] == .string("png") && $0["max_image_dimension"] == .int(1200) })
    }
}
