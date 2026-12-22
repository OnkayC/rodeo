import CryptoKit
import Foundation
import Testing

@testable import Decisions

struct SafetyTests {
    private var pinned: Options {
        var options = Options()
        options.goal = "Send the draft"
        options.backend = "agent-desktop"
        options.app = "Mail"
        options.windowID = "w-42"
        return options
    }

    private func target(
        _ ref: String = "snapshot:1", role: String = "button", name: String = "Send", actions: Set<Decisions.Operation> = [.click], states: Set<String> = [], description: String? = nil,
        path: [String] = ["Compose", "Team"]
    ) -> Control { Control(ref: ref, role: role, name: name, actions: actions, states: states, description: description, path: path) }

    private func view(
        _ controls: [Control] = [], evidence: Set<String>? = [], app: String = "Mail", id: String = "w-42", window: String = "Draft", surface: String = "window", truncated: Bool = false,
        root: String? = nil
    ) -> Observation { Observation(app: app, windowID: id, window: window, surface: surface, controls: controls, evidence: evidence, truncated: truncated, root: root) }

    private func code(_ options: Options, _ observation: Observation, _ control: Control, operation: Decisions.Operation = .click, confidence: Double = 1, history: [JSON] = []) -> String? {
        let selection = Selection(operation: operation.rawValue, control: control, confidence: confidence, label: "\(control.role) \"\(control.name)\"")
        return Safety.approval(options, observation: observation, selection: selection, history: history)
    }

    @Test func confirmationUsesPortableOrderedIdentity() throws {
        let send = target(actions: [.click, .check])
        let compose = JSON.object(["operation": .string("CLICK"), "target": .string("button \"Compose\""), "ref": .string("old:2")])
        let wait = JSON.object(["operation": .string("WAIT"), "target": .null])
        let history = [compose, wait]
        let issued = try #require(code(pinned, view([send]), send, history: history))
        // Original CLI's JSON.stringify wire bytes, independent of Swift encoding.
        let wire =
            #"["Send the draft","[\"agent-desktop\",\"Mail\",\"w-42\"]","Mail","Draft","window","w-42","CLICK",["button","Send",["Compose","Team"]],null,[["CLICK","button \"Compose\""],["WAIT",null]]]"#
        let expected = SHA256.hash(data: Data(wire.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(issued == expected)
        let fresh = target("fresh:9")
        let newTurn = JSON.object(["operation": .string("CLICK"), "target": .string("button \"Compose\""), "confidence": .double(0.93)])
        #expect(code(pinned, view([fresh]), fresh, confidence: 0.9, history: [newTurn, wait]) == issued)
        #expect(code(pinned, view([send]), send, operation: .check, history: history) != issued)
        #expect(code(pinned, view([send]), send, history: [wait, compose]) != issued)
        let otherTurn = JSON.object(["operation": .string("CLICK"), "target": .string("button \"Reply\"")])
        #expect(code(pinned, view([send]), send, history: [otherTurn, wait]) != issued)
        for changed in [target(role: "link"), target(name: "Send all"), target(description: "Send as team"), target(path: ["Other"])] {
            #expect(code(pinned, view([changed]), changed, history: history) != issued)
        }
        var other = pinned
        other.goal = "Send the other draft"
        #expect(code(other, view([send]), send, history: history) != issued)
        #expect(code(pinned, view([send], window: "Reply"), send, history: history) != issued)
        #expect(code(pinned, view([send], surface: "sheet"), send, history: history) != issued)
    }

    @Test func desktopApprovalRequiresPinnedMatchingScope() throws {
        let send = target()
        let issued = try #require(code(pinned, view([send]), send))
        var options = pinned
        options.windowID = nil
        #expect(code(options, view([send]), send) == nil)
        options.backend = "cua"
        let autoPinned = try #require(code(options, view([send]), send))
        #expect(autoPinned != issued)
        options.windowID = "42"
        #expect(code(options, view([send]), send) == autoPinned)
        options.windowID = "w-43"
        #expect(code(options, view([send]), send) == nil)
        for screen in [view([send], app: "Chat"), view([send], id: "w-43"), view([send], surface: " "), view([send], truncated: true)] { #expect(code(pinned, screen, send) == nil) }
        options = pinned
        options.windowID = "w-43"
        #expect(code(options, view([send], id: "w-43"), send) != issued)
    }

    @Test func browserApprovalSurvivesFreshTabButNotURLDrift() throws {
        var options = Options()
        options.backend = "agent-browser"
        options.goal = "Send the draft"
        options.url = "https://example.test/draft/1"
        func page(_ control: Control, tab: String, identity: String?) -> Observation {
            Observation(app: "agent-browser", windowID: tab, window: "https://example.test", surface: "page", controls: [control], pageIdentity: identity)
        }
        let send = target()
        let initial = page(send, tab: "tab-1", identity: "page-one")
        let issued = try #require(code(options, initial, send))
        let fresh = target("new:6")
        let next = page(fresh, tab: "tab-2", identity: "page-one")
        #expect(code(options, next, fresh) == issued)
        #expect(code(options, next, send) == nil)
        #expect(code(options, page(fresh, tab: "tab-2", identity: nil), fresh) == nil)
        let redirected = page(fresh, tab: "tab-2", identity: "page-two")
        #expect(code(options, redirected, fresh) != issued)
        #expect(Safety.fingerprint(next) != Safety.fingerprint(redirected))
        options.confirmOnly = true
        #expect(code(options, next, fresh) == nil)
        options.confirmOnly = false
        options.url = "https://example.test/draft/2"
        #expect(code(options, next, fresh) != issued)
    }

    @Test func noApprovalForAmbiguousHiddenPrivateOrUnreviewableTargets() {
        let send = target()
        for other in [target("b", path: ["Other"]), target("b", name: " ＳＥＮＤ "), target("b", name: "S\u{200B}end")] { #expect(code(pinned, view([send, other]), send) == nil) }
        #expect(code(pinned, view([send, target("b", name: "Save")]), send) != nil)
        for invalid in [target(name: "\u{200B} "), target(states: ["hidden"]), target(states: ["disabled"]), target(name: "Send [redacted]")] { #expect(code(pinned, view([invalid]), invalid) == nil) }
        let field = target(actions: [.typeText])
        #expect(code(pinned, view([field]), field, operation: .typeText) == nil)
        #expect(code(pinned, view([send]), send, confidence: 0.89) == nil)
        var options = pinned
        options.minConfidence = 0.95
        #expect(code(options, view([send]), send, confidence: 0.92) == nil)
        options.text = ["private-marker"]
        options.expectSteps = ["sent-receipt"]
        for hidden in [target(name: "Send private-marker"), target(description: "Send sent-receipt")] { #expect(code(options, view([hidden]), hidden) == nil) }
        options.confirmOnly = true
        let wait = JSON.object(["operation": .string("WAIT"), "target": .null])
        #expect(code(options, view([send]), send, history: [wait]) == nil)
    }

    @Test func localRiskMatchesVisibleNamesAndAccessibleDescriptions() {
        for name in ["Purchase now", "Place an\norder", "Delete permanently", "ＳＥＮＤ", "Pub\u{200B}lish post", "Don’t save", "确认购买", "立即付款", "删除草稿", "發送郵件", "发 布"] {
            #expect(Safety.destructive(target(name: name)))
        }
        #expect(Safety.destructive(target(name: "OK", description: "Erase disk")))
        for name in ["Save draft", "Sender", "Deleted items", "查看详情"] { #expect(!Safety.destructive(target(name: name))) }
    }

    @Test func goalAndStepReceiptsRequireNewExactEvidenceInScope() {
        let before = view(evidence: ["Unsaved"])
        let after = view(evidence: ["Saved"], window: "Report")
        #expect(Safety.transition(before, after, expected: "Saved"))
        #expect(Safety.transition(view(), after, expected: "Saved"))
        #expect(!Safety.transition(after, after, expected: "Saved"))
        #expect(!Safety.transition(before, view(evidence: ["  "]), expected: "  "))
        for expected in [" Saved ", "saved", "Save", "Missing"] { #expect(!Safety.transition(before, after, expected: expected)) }
        let saved: Set<String> = ["Saved"]
        for (baseline, changed) in [
            (view(evidence: nil), view(evidence: nil)), (view(truncated: true), view(evidence: saved, truncated: true)), (view(app: "Viewer"), view(evidence: saved, app: "Viewer")),
            (view(id: "w-43"), view(evidence: saved, id: "w-43")), (view(surface: "sheet"), view(evidence: saved, surface: "sheet")), (view(root: "other"), view(evidence: saved, root: "other")),
        ] {
            #expect(!Safety.transition(baseline, after, expected: "Saved"))
            #expect(!Safety.transition(before, changed, expected: "Saved"))
        }
        for missing in [view(app: " "), view(id: " "), view(surface: " ")] { #expect(!Safety.hasEvidence(missing, app: missing.app, windowID: missing.windowID)) }
        #expect(!Safety.hasEvidence(before, app: "Mail", windowID: "w-43"))
        #expect(!Safety.hasEvidence(before, app: "Other", windowID: "w-42"))
    }

    @Test func navigationProgressIsNotFinalGoalEvidence() {
        let reports = target(name: "Reports")
        let home = view([reports], evidence: ["Home"])
        let destination = view(evidence: ["Reports"])
        let click = Action(operation: .click, control: reports, observationID: home.id)
        #expect(Safety.progress(home, destination, action: click))
        #expect(!Safety.transition(home, destination, expected: "Summary ready"))
        #expect(!Safety.progress(view([reports]), destination, action: click))
        for text in ["Report", "Reports opened", "reports", " Reports "] { #expect(!Safety.progress(home, view(evidence: [text]), action: click)) }
        let duplicate = target("b", role: "link", name: " reports ")
        for invalid in [view([reports, duplicate]), view([reports], evidence: ["Reports"]), view([reports], evidence: nil)] {
            let attempt = Action(operation: .click, control: reports, observationID: invalid.id)
            #expect(!Safety.progress(invalid, destination, action: attempt))
        }
        for invalid in [
            target(name: "Reports", states: ["disabled"]), target(name: "Reports", states: ["hidden"]), target(name: "Reports", actions: [.scroll]),
            target(name: "Reports", actions: [.click, .typeText]),
        ] {
            let start = view([invalid])
            let attempt = Action(operation: .click, control: invalid, observationID: start.id)
            #expect(!Safety.progress(start, destination, action: attempt))
        }
        let wait = Action(operation: .wait, control: nil, observationID: home.id)
        #expect(!Safety.progress(home, destination, action: wait))
    }

    @Test func stateProgressRequiresUniqueContextAndExplicitOpposites() {
        let changes: [(Decisions.Operation, String, String)] = [
            (.click, "unselected", "selected"), (.check, "unchecked", "checked"), (.uncheck, "checked", "unchecked"), (.expand, "collapsed", "expanded"), (.collapse, "expanded", "collapsed"),
        ]
        for (operation, from, to) in changes {
            let old = target(actions: [operation], states: [from])
            let new = target("fresh:6", actions: [operation], states: [to])
            let before = view([old])
            let after = view([new])
            let action = Action(operation: operation, control: old, observationID: before.id)
            #expect(Safety.progress(before, after, action: action))
            for bad in [
                view([old]), view([new, target("another")]), view([target(role: "row", states: [to])]), view([target(states: [to], path: ["Other"])]), view([target(states: [to, from])]),
                view([target(states: [to, "mixed"])]), view([target(states: ["focused"])]), view([new], evidence: nil), view([new], id: "w-43"), view([new], root: "other"),
            ] { #expect(!Safety.progress(before, bad, action: action)) }
            let invalidStates: [Set<String>] = [[], [to], [from, "mixed"], [from, to]]
            for states in invalidStates {
                let initial = target(actions: [operation], states: states)
                let start = view([initial])
                let attempt = Action(operation: operation, control: initial, observationID: start.id)
                #expect(!Safety.progress(start, after, action: attempt))
            }
        }
    }

    @Test func refChurnAndReturnNavigationCannotUnlockPriorActions() {
        var guardrail = ProgressGuard()
        let send = target()
        let back = target("next", name: "Back")
        let fresh = target("fresh")
        let first = view([send])
        let second = view([back])
        let returned = view([fresh], evidence: ["New text"])
        let click = Action(operation: .click, control: send, observationID: first.id)
        guardrail.record(first, action: click, after: second, verified: false)
        let goBack = Action(operation: .click, control: back, observationID: second.id)
        #expect(!guardrail.repeated(second, action: goBack))
        guardrail.record(second, action: goBack, after: returned, verified: false)
        let retry = Action(operation: .click, control: fresh, observationID: returned.id)
        #expect(guardrail.repeated(returned, action: retry))
        #expect(!guardrail.repeated(returned, action: Action(operation: .drill, control: fresh, observationID: returned.id)))
        let other = target("new", path: ["Other"])
        let different = view([other])
        #expect(!guardrail.repeated(different, action: Action(operation: .click, control: other, observationID: different.id)))
    }

    @Test func verifiedToggleStillCannotReplayWhenStateReturns() {
        var guardrail = ProgressGuard()
        let box = target(name: "Notify", actions: [.check], states: ["unchecked"])
        let checked = target("new", name: "Notify", actions: [.uncheck], states: ["checked"])
        let off = view([box])
        let on = view([checked])
        let check = Action(operation: .check, control: box, observationID: off.id)
        let uncheck = Action(operation: .uncheck, control: checked, observationID: on.id)
        guardrail.record(off, action: check, after: on, verified: true)
        #expect(!guardrail.repeated(on, action: uncheck))
        guardrail.record(on, action: uncheck, after: off, verified: true)
        #expect(guardrail.repeated(off, action: check))
    }

    @Test func waitingOnAlternatingScreensIsBounded() {
        var guardrail = ProgressGuard()
        let a = view([target()])
        let b = view([target(name: "Back")])
        for (before, after) in [(a, b), (b, a), (a, b), (b, a)] {
            let wait = Action(operation: .wait, control: nil, observationID: before.id)
            #expect(!guardrail.repeated(before, action: wait))
            #expect(!guardrail.stalled)
            guardrail.record(before, action: wait, after: after, verified: false)
        }
        #expect(guardrail.stalled)
    }

    @Test func onlyVerifiedInputChoiceAndScrollMayRepeatOnTheSameScreen() {
        for operation in [Decisions.Operation.typeText, .choose, .scroll] {
            var guardrail = ProgressGuard()
            let field = target(name: "To", actions: [operation])
            let send = target("send")
            let same = view([field, send])
            let click = Action(operation: .click, control: send, observationID: same.id)
            let input = Action(operation: operation, control: field, observationID: same.id)
            guardrail.record(same, action: click, after: same, verified: false)
            guardrail.record(same, action: input, after: same, verified: true)
            #expect(!guardrail.repeated(same, action: input))
            #expect(guardrail.repeated(same, action: click))
            guardrail.record(same, action: input, after: same, verified: false)
            #expect(guardrail.repeated(same, action: input))
            let wait = Action(operation: .wait, control: nil, observationID: same.id)
            guardrail.record(same, action: wait, after: same, verified: false)
            #expect(!guardrail.stalled)
            guardrail.record(same, action: wait, after: same, verified: false)
            #expect(guardrail.stalled)
        }
    }
}
