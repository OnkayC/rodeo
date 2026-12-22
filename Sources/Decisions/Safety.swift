import CryptoKit
import Foundation

// Snapshot refs identify controls for execution, not across observations.
private struct SemanticTarget: Hashable, Sendable {
    let role: String
    let label: String
    let path: [String]

    init(_ control: Control) {
        role = control.role
        label = control.name.isEmpty ? control.description ?? "" : control.name
        path = control.path
    }

    var identity: JSON { .array([.string(role), .string(label), .array(path.map(JSON.string))]) }
}

enum Safety {
    private static func visible(_ text: String) -> String {
        var normalized = text.precomposedStringWithCompatibilityMapping
        normalized.unicodeScalars.removeAll { $0.properties.generalCategory == .format }
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func destructiveText(_ text: String) -> Bool {
        let label = visible(text).lowercased().replacing(/\s+/, with: " ")
        if label.contains(
            /(?:^|[^a-z0-9_])(?:buy|purchase|pay|place (?:an? )?order|confirm (?:order|payment)|transfer|delete|erase|destroy|remove|discard|overwrite|empty trash|don['’]t save|send|resend|submit|publish|post)(?:$|[^a-z0-9_])/
        ) {
            return true
        }
        return label.replacing(" ", with: "").contains(/购买|購買|下单|下單|支付|付款|结账|結帳|转账|轉帳|汇款|匯款|删除|刪除|移除|清空|抹掉|擦除|丢弃|丟棄|不保存|不儲存|覆盖|覆蓋|发送|發送|传送|傳送|寄出|提交|送出|发布|發布|發佈|发表|發表/)
    }

    static func destructive(_ control: Control) -> Bool { control.destructiveHint || destructiveLabel(control) }

    private static func destructiveLabel(_ control: Control) -> Bool { destructiveText(control.name) || control.description.map(destructiveText) == true }

    private static func enabled(_ control: Control) -> Bool {
        !control.actions.isEmpty && !control.states.contains("disabled") && !control.states.contains("hidden") && !control.states.contains("offscreen")
    }

    // Only role and label distinguish controls in the confirmation prompt. A path
    // still binds the hash, but cannot disambiguate two identical visible buttons.
    private static func distinguishable(_ control: Control, in observation: Observation) -> Bool {
        let target = SemanticTarget(control)
        let label = visible(target.label).lowercased()
        let role = visible(target.role).lowercased()
        guard !label.isEmpty, !role.isEmpty else { return false }
        var found = false
        for other in observation.controls where visible(other.role).lowercased() == role {
            if visible(SemanticTarget(other).label).lowercased() == label {
                guard !found, other == control else { return false }
                found = true
            }
        }
        return found
    }

    static func bound(_ observation: Observation, app: String, windowID: String) -> Bool {
        observation.app == app && observation.windowID == windowID && !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !windowID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !observation.surface.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func approvalScope(_ options: Options, _ observation: Observation) -> String? {
        let scope: JSON
        if observation.surface == "page" {
            // A rerun opens a fresh tab. Bind both the requested URL and the
            // backend's digest of the current URL, including redirects.
            guard !options.confirmOnly, options.backend == "agent-browser" || options.backend == "yab", let url = options.url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let page = observation.pageIdentity, !page.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, bound(observation, app: options.backend, windowID: observation.windowID)
            else { return nil }
            scope = .array([.string(url), .string(page)])
        } else {
            guard let app = options.app, options.url == nil, bound(observation, app: app, windowID: observation.windowID) else { return nil }
            switch options.backend {
            case "agent-desktop": guard options.windowID == observation.windowID else { return nil }
            case "cua":
                // Cua pins a unique window at open and accepts the numeric ID too.
                if let requested = options.windowID, requested != observation.windowID {
                    guard !requested.isEmpty, requested.allSatisfy(\.isNumber), "w-" + requested == observation.windowID else { return nil }
                }
            default: return nil
            }
            scope = .array([.string(options.backend), .string(app), .string(observation.windowID)])
        }
        guard let data = try? scope.encoded() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // Called only after a destructive risk verdict. Do not include model scores,
    // refs, supplied values or receipts in the portable confirmation identity.
    static func approval(_ options: Options, observation: Observation, selection: Selection, history: [JSON]) -> String? {
        guard (0.9...1).contains(selection.confidence), selection.confidence >= options.minConfidence, !options.confirmOnly || history.isEmpty, !observation.truncated,
            let operation = Operation(rawValue: selection.operation), let control = selection.control, enabled(control), control.actions.contains(operation),
            !control.ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let scope = approvalScope(options, observation)
        else { return nil }
        switch operation {
        case .typeText, .drill, .widen, .wait: return nil
        case .click, .check, .uncheck, .expand, .collapse, .choose, .scroll: break
        }
        // A hint can force review, but cannot replace a label hidden by the backend.
        guard !control.destructiveHint || destructiveLabel(control), distinguishable(control, in: observation) else { return nil }
        let privateValues = Output.privateValues(options)
        for text in [selection.criterion, control.role, control.name, control.description ?? ""] {
            guard !text.contains("[redacted]"), !privateValues.contains(where: { text.contains($0) }) else { return nil }
        }
        var identity: [JSON] = [
            .string(options.goal), .string(scope), .string(observation.app), .string(observation.window), .string(observation.surface),
            observation.surface == "page" ? .null : .string(observation.windowID), .string(selection.operation), SemanticTarget(control).identity, control.description.map(JSON.string) ?? .null,
            .array(history.map { .array([$0["operation"], $0["target"]]) }),
        ]
        // Bind links to their destination, not the ephemeral snapshot ref. Keep
        // the portable identity unchanged for controls without a destination.
        if let destination = control.destinationDigest { identity.append(.string(destination)) }
        guard let data = try? JSON.array(identity).encoded() else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func hasEvidence(_ observation: Observation, app: String, windowID: String) -> Bool {
        observation.evidence != nil && !observation.truncated && bound(observation, app: app, windowID: windowID)
    }

    // A suppressed label is unknown, not absent. A filtered read can only be positive.
    static func presence(of expected: String, in observation: Observation) -> Bool? {
        guard !observation.ambiguousEvidence.contains(expected), let evidence = observation.evidence else { return nil }
        if evidence.contains(expected) { return true }
        return observation.truncated ? nil : false
    }

    private static func comparable(_ before: Observation, _ after: Observation) -> Bool {
        hasEvidence(before, app: before.app, windowID: before.windowID) && hasEvidence(after, app: before.app, windowID: before.windowID) && before.surface == after.surface
            && before.root == after.root
    }

    static func transition(_ before: Observation, _ after: Observation, expected: String) -> Bool {
        !expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && comparable(before, after) && presence(of: expected, in: before) == false && presence(of: expected, in: after) == true
    }

    private static func uniqueControl(_ observation: Observation, name: String) -> Control? {
        let label = visible(name).lowercased()
        var match: Control?
        for control in observation.controls where enabled(control) && visible(control.name).lowercased() == label {
            guard match == nil else { return nil }
            match = control
        }
        return match
    }

    private static func explicit(_ control: Control, _ state: String, excluding opposite: String) -> Bool {
        control.states.contains(state) && !control.states.contains(opposite) && !control.states.contains("mixed")
    }

    // This can resolve uncertain delivery of one action, never prove the goal.
    static func progress(_ before: Observation, _ after: Observation, action: Action) -> Bool {
        let from: String
        let to: String
        switch action.operation {
        case .click: (from, to) = ("unselected", "selected")
        case .check: (from, to) = ("unchecked", "checked")
        case .uncheck: (from, to) = ("checked", "unchecked")
        case .expand: (from, to) = ("collapsed", "expanded")
        case .collapse: (from, to) = ("expanded", "collapsed")
        default: return false
        }
        guard action.observationID == before.id, let control = action.control, !visible(control.name).isEmpty, control.actions.contains(action.operation), !control.actions.contains(.typeText),
            !control.name.contains("[redacted]"), uniqueControl(before, name: control.name) == control
        else { return false }
        if action.operation == .click && transition(before, after, expected: control.name) { return true }
        guard explicit(control, from, excluding: to), comparable(before, after), let current = uniqueControl(after, name: control.name), current.name == control.name, current.role == control.role,
            current.path == control.path, current.destinationDigest == control.destinationDigest
        else { return false }
        return explicit(current, to, excluding: from)
    }

    // Run-local equality only. Never include snapshot IDs, control refs, or
    // private text evidence; ref churn is not progress or permission to retry.
    static func fingerprint(_ observation: Observation) -> String {
        var hasher = Hasher()
        hasher.combine(observation.pageIdentity)
        hasher.combine(observation.surface)
        for control in observation.controls {
            hasher.combine(SemanticTarget(control))
            hasher.combine(control.states)
        }
        return String(hasher.finalize(), radix: 16)
    }
}

struct ProgressGuard: Sendable {
    private struct Attempt: Hashable, Sendable {
        let screen: String
        let operation: Operation
        let target: SemanticTarget?

        init(_ screen: String, _ action: Action) {
            self.screen = screen
            operation = action.operation
            target = action.control.map(SemanticTarget.init)
        }
    }

    private var seen: Set<String> = []
    private var attempts: Set<Attempt> = []
    private var stagnant = 0

    var stalled: Bool { stagnant >= 3 }

    func repeated(_ before: Observation, action: Action) -> Bool { attempts.contains(Attempt(Safety.fingerprint(before), action)) }

    mutating func record(_ before: Observation, action: Action, after: Observation, verified: Bool) {
        let screen = Safety.fingerprint(before)
        seen.insert(screen)
        // A verified input or scroll can advance invisibly. A verified toggle
        // is still a loop if we return to the same state and try it again.
        let repeatable = verified && (action.operation == .typeText || action.operation == .choose || action.operation == .scroll)
        if action.operation != .wait && !repeatable { attempts.insert(Attempt(screen, action)) }
        stagnant = !verified && seen.contains(Safety.fingerprint(after)) ? stagnant + 1 : 0
    }
}
