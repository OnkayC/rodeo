import Foundation
import Testing

@testable import Decisions

struct CandidatesTests {
    private func screen(_ controls: [Control], truncated: Bool = false) -> Observation {
        Observation(
            app: "Editor", windowID: "private-window-id", window: "Draft", surface: "window", controls: controls, evidence: ["private receipt"], truncated: truncated, pageIdentity: "private-url-hash")
    }

    private func button(_ name: String, ref: String = "@s1:e1") -> Control { Control(ref: ref, role: "button", name: name, actions: [.click]) }

    private func choice(_ id: String, confidence: Double = 1) -> JSON {
        let other = id == "abstain" ? "1" : "abstain"
        return .object(["choice": .string(id), "confidence": .double(confidence), "probabilities": .object([id: .double(confidence), other: .double(1 - confidence)])])
    }

    @Test func refusedActionsReportOnlyTheHeadsThatWereValidated() throws {
        let candidates = Candidates(screen([button("Save")]), goal: "Save", hasText: false, rooted: false)
        let weakOperation = response(choice("CLICK", confidence: 0.5), ["click_target": choice("1")])
        let operation = try #require(candidates.refusal(weakOperation, minimum: 0.7))
        #expect(operation.confidence == 0.5 && operation.control == nil)
        let weakTarget = response(choice("CLICK"), ["click_target": choice("1", confidence: 0.45)])
        try reject(candidates, weakTarget, code: "low_confidence", stop: "abstain: two elements fit equally well (0.45)")
        let target = try #require(candidates.refusal(weakTarget, minimum: 0.7))
        #expect(target.confidence == 0.45)
        #expect(target.criterion == "[1] button \"Save\"")
        #expect(candidates.refusal(response(choice("CLICK"), ["click_target": choice("bad")]), minimum: 0.7) == nil)
    }

    private func response(_ operation: JSON, _ heads: [String: JSON] = [:]) -> JSON {
        var answers = heads
        answers["operation"] = operation
        return .object(["answers": .object(answers)])
    }

    private func reject(_ candidates: Candidates, _ answer: JSON, minimum: Double = 0.7, code: String = "invalid_decision", stop: String? = nil) throws {
        do {
            let selection = try candidates.decide(answer, minimum: minimum)
            Issue.record("Unexpected selection: \(selection.operation)")
        } catch let error as DecisionError {
            #expect(error.code == code)
            if let stop { #expect(error.message == stop) }
        }
    }

    @Test func oneIndexPerElementAndOnlyCompatibleTargetsPerOperation() throws {
        let controls = [
            Control(ref: "field", role: "textbox", name: "Find", actions: [.click, .typeText]), Control(ref: "on", role: "switch", name: "Sync", actions: [.check, .uncheck], states: ["checked"]),
            Control(ref: "off", role: "checkbox", name: "Wrap", actions: [.check, .uncheck], states: ["unchecked"]), Control(ref: "choice", role: "combobox", name: "Region: West", actions: [.choose]),
            Control(ref: "tree", role: "treeitem", name: "More", actions: [.expand, .drill]), Control(ref: "open", role: "treeitem", name: "Less", actions: [.collapse]),
            Control(ref: "list", role: "scrollarea", name: "Results", actions: [.scroll]), button("Find"),
        ]
        let candidates = Candidates(screen(controls), goal: "Find", hasText: true, rooted: false)
        let request = candidates.request(history: [])
        let questions = request["questions"]
        let expected = ["CLICK": ["1", "8"], "TYPE_TEXT": ["1"], "UNCHECK": ["2"], "CHECK": ["3"], "CHOOSE": ["4"], "EXPAND": ["5"], "DRILL": ["5"], "COLLAPSE": ["6"], "SCROLL": ["7"]]
        let verbs = try #require(questions["operation"]["criteria"].object)
        #expect(Set(verbs.keys) == Set(expected.keys).union(["WAIT", "DONE", "BLOCKED"]))
        #expect(request["state"]["truncated"] == .bool(false))
        #expect(questions["destructive"] == .null)
        for (verb, indexes) in expected {
            let key = verb.lowercased() + "_target"
            let criteria = try #require(questions[key]["criteria"].object)
            #expect(Set(criteria.keys) == Set(indexes))
            for index in indexes {
                let answer = response(choice(verb), [key: choice(index), "value": .string("invented")])
                let selected = try candidates.decide(answer, minimum: 0.7)
                let position = try #require(Int(index))
                #expect(selected.control == controls[position - 1])
                #expect(selected.operation == verb)
            }
        }
        #expect(questions["uncheck_target"]["criteria"]["2"] == .string("[2] switch \"Sync\" · checked"))
        #expect(questions["click_target"]["criteria"]["8"] == .string("[8] button \"Find\""))
        for verb in ["WAIT", "DONE", "BLOCKED"] {
            #expect(questions[verb.lowercased() + "_target"] == .null)
            let result = try candidates.decide(response(choice(verb)), minimum: 0.9)
            #expect(result.operation == verb && result.control == nil)
        }
    }

    @Test func exhaustedTextAndRootedViewsRemoveOnlyUnavailableCapabilities() throws {
        let controls = [Control(ref: "field", role: "textbox", name: "Search", actions: [.typeText, .click]), Control(ref: "region", role: "group", name: "More", actions: [.drill])]
        let candidates = Candidates(screen(controls, truncated: true), goal: "Find", hasText: false, rooted: true)
        let request = candidates.request(history: [])
        let verbs = try #require(request["questions"]["operation"]["criteria"].object)
        #expect(Set(verbs.keys) == ["CLICK", "WAIT", "DONE", "BLOCKED", "WIDEN"])
        #expect(request["state"]["element_count"] == .int(1))
        #expect(request["state"]["truncated"] == .bool(true))
        try reject(candidates, response(choice("TYPE_TEXT"), ["type_text_target": choice("1")]))
        try reject(candidates, response(choice("DRILL"), ["drill_target": choice("2")]))
        let emptyRegion = Candidates(screen([]), goal: "Find", hasText: false, rooted: true)
        #expect(!emptyRegion.isEmpty)
        let widen = try emptyRegion.decide(response(choice("WIDEN")), minimum: 0.7)
        #expect(widen.operation == "WIDEN" && widen.control == nil)
        let overview = Candidates(screen([]), goal: "Find", hasText: false, rooted: false)
        #expect(overview.isEmpty)
        try reject(overview, response(choice("WIDEN")))
    }

    @Test func wholeControlIsExcludedBeforeMaskingOrRemovingTextEntry() {
        var controls = ["disabled", "Hidden", "SECURE", "password", "protected", "offscreen"]
            .map { Control(ref: "field", role: "textbox", name: "Search", actions: [.click, .typeText, .drill], states: [$0]) }
        controls += [
            Control(ref: "a", role: "AXSecureTextField", name: "Account", actions: [.click]), Control(ref: "b", role: "textbox", name: "API key", actions: [.click]),
            Control(ref: "c", role: "combobox", name: "Credit card number", actions: [.choose]),
            Control(ref: "d", role: "textfield", name: "Account", actions: [.click], description: "Verification code"),
            Control(ref: "e", role: "button", name: "Password", actions: [.click, .typeText, .drill]), Control(ref: "f", role: "switch", name: "Unknown", actions: [.check, .uncheck]),
            Control(ref: "g", role: "switch", name: "Both", actions: [.check, .uncheck], states: ["checked", "unchecked"]), Control(ref: "h", role: "statictext", name: "Receipt", actions: []),
        ]
        let candidates = Candidates(screen(controls + [button("Continue")]), goal: "Password", hasText: false, rooted: false, privateText: ["Password"])
        #expect(candidates.request(history: [])["state"]["elements"] == .array([.string("[1] button \"Continue\"")]))
    }

    @Test func rankOnlyVisibleDistinctWordsWhenAnEligibleControlWouldBeDropped() throws {
        let rows = (0..<254).map { button("Region \($0)", ref: "row:\($0)") }
        let exactFit = Candidates(screen(rows), goal: "Choose region", hasText: false, rooted: false)
        #expect(!exactFit.truncated)
        let hidden = button("invoice", ref: "North")
        let repeated = button("Region Region Region", ref: "repeat")
        let selected = Control(ref: "raw:region-select", role: "combobox", name: "Region: 北部", actions: [.choose])
        let candidates = Candidates(screen(rows + [hidden, repeated, selected]), goal: "Choose 北部 REGION invoice North", hasText: false, rooted: false, privateText: ["invoice"])
        let request = candidates.request(history: [])
        let questions = request["questions"]
        #expect(request["state"]["element_count"] == .int(254))
        #expect(request["state"]["truncated"] == .bool(true))
        #expect(questions["operation"]["instructions"]["rules"].string?.contains("prefer DRILL") == true)
        #expect(questions["click_target"]["criteria"]["252"] == .string("[252] button \"Region 251\""))
        #expect(questions["click_target"]["criteria"]["253"] == .string("[253] button \"Region Region Region\""))
        #expect(questions["click_target"]["criteria"]["254"] == .null)
        #expect(questions["choose_target"]["criteria"]["254"] == .string("[254] combobox \"Region: 北部\""))
        let result = try candidates.decide(response(choice("CHOOSE"), ["choose_target": choice("254")]), minimum: 0.7)
        #expect(result.control == selected)
    }

    @Test func selectionAndRiskShareOnlyMaskedSemanticEvidence() throws {
        let original = Control(ref: "snapshot:21", role: "button", name: "Open private-value snapshot:21", actions: [.click], states: ["focused"], description: "private diagnostics")
        let alternative = Control(ref: "@s:e2", role: "textbox", name: "", actions: [.typeText], description: "Search private-value")
        let observation = Observation(
            app: "Editor", windowID: "private-id", window: "Draft private-value", surface: "window", controls: [original, alternative], evidence: ["private receipt"], pageIdentity: "private-url-hash")
        let candidates = Candidates(observation, goal: "Open private-value", hasText: true, rooted: false, privateText: ["private", "private-value"])
        let history: [JSON] = (1...10)
            .map { step in
                .object([
                    "step": .int(step), "operation": .string("TYPE_TEXT"), "target": .string("Field private-value"), "ref": .string("@s:e2"), "ok": .bool(true), "verified": .bool(true),
                    "text": .string("caller-input"), "post_state": .object(["value": .string("entered-value")]), "error": .string("trace-id"),
                ])
            }
        let request = candidates.request(history: history)
        let recent = try #require(request["state"]["recent_actions"].array)
        #expect(recent.map { $0["step"] } == (3...10).map(JSON.int))
        #expect(recent.first?["target"] == .string("Field [redacted]"))
        #expect(recent.last?["verified"] == .bool(true))
        #expect(request["questions"]["type_text_target"]["criteria"]["2"] == .string("[2] textbox \"Search [redacted]\""))
        let answer = response(choice("CLICK"), ["click_target": choice("1"), "type_text_target": .null, "ref": .string("@s:e2")])
        let selection = try candidates.decide(answer, minimum: 0.7)
        #expect(selection.control == original)
        #expect(selection.label == "button \"Open [redacted] [redacted]\"")
        #expect(selection.criterion == "[1] button \"Open [redacted] [redacted]\" · focused")
        let risk = candidates.risk(selection)
        #expect(risk["questions"]["destructive"]["type"] == .string("noul"))
        #expect(risk["questions"]["operation"] == .null)
        #expect(risk["state"]["step"]["operation"] == .string("CLICK"))
        #expect(risk["state"]["step"]["element"] == .string("[the target] button \"Open [redacted] [redacted]\" · focused"))
        let wire = String(decoding: try JSON.array([request, risk]).encoded(), as: UTF8.self)
        for forbidden in ["private", "[redacted]-value", "snapshot:21", "@s:e2", "caller-input", "entered-value", "trace-id"] { #expect(!wire.contains(forbidden)) }
    }

    @Test func rejectsMalformedOrIncompatibleChoicesWithoutUsingModelArguments() throws {
        let field = Control(ref: "raw-field", role: "textbox", name: "Search", actions: [.typeText])
        let candidates = Candidates(screen([button("Open"), field]), goal: "Find", hasText: true, rooted: false)
        let heads = ["click_target": choice("1")]
        try reject(candidates, .null)
        try reject(candidates, response(choice("RUN_SCRIPT"), heads))
        try reject(candidates, response(choice("CLICK")))
        for id in ["2", "01", "0", "raw-field", "@s1:e1", "abstain"] { try reject(candidates, response(choice("CLICK"), ["click_target": choice(id)])) }
        let scores: [JSON] = [.null, .bool(true), .string("0.9"), .double(.nan), .double(.infinity), .double(-0.1), .double(1.1)]
        for score in scores {
            let bad = JSON.object(["choice": .string("CLICK"), "confidence": score, "probabilities": .object(["CLICK": .int(1)])])
            try reject(candidates, response(bad, heads))
        }
        let probabilities: [JSON] = [
            .null, .array([.int(0), .int(1)]), .object(["2": .int(1)]), .object(["1": .double(0.4)]), .object(["1": .double(1.1), "2": .double(-0.1)]), .object(["1": .int(1), "2": .bool(false)]),
        ]
        for distribution in probabilities {
            let bad = JSON.object(["choice": .string("1"), "confidence": .int(1), "probabilities": distribution])
            try reject(candidates, response(choice("CLICK"), ["click_target": bad]))
        }
        for (key, value) in [("choice", JSON.int(1)), ("type", JSON.string("noul"))] {
            var bad = try #require(choice("1").object)
            bad[key] = value
            try reject(candidates, response(choice("CLICK"), ["click_target": .object(bad)]))
        }
    }

    @Test func confidenceUsesBothHeadsAndRejectsAWeakOperationBeforeReadingItsTarget() throws {
        let candidates = Candidates(screen([button("Save")]), goal: "Save", hasText: false, rooted: false)
        try reject(candidates, response(choice("CLICK", confidence: 0.82)), minimum: 0.9, code: "low_confidence", stop: "confirm: operation confidence 0.82 is under 0.9")
        let uncertain = response(choice("CLICK"), ["click_target": choice("1", confidence: 0.82)])
        try reject(candidates, uncertain, minimum: 0.9, code: "low_confidence", stop: "confirm: confidence 0.82 is under 0.9")
        for (operation, target) in [(0.82, 1.0), (1.0, 0.82)] {
            let answer = response(choice("CLICK", confidence: operation), ["click_target": choice("1", confidence: target)])
            let result = try candidates.decide(answer, minimum: 0.82)
            #expect(result.confidence == 0.82)
        }
    }
}
