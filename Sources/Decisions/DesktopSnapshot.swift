import Foundation

// Keep the native tree local. Only scoped controls and independent receipt text survive a read.
struct DesktopSnapshot: Sendable {
    static let invalid = DecisionError("backend_error", "Invalid agent-desktop response.")
    static let ambiguous = DecisionError("backend_error", "The desktop target is ambiguous.", "Pin one window with --window-id and inspect it again.")
    private static let overlays = ["alert", "sheet", "popover", "menu"]
    private static let excluded: Set<String> = ["hidden", "offscreen", "protected", "secure", "password"]

    static func validScope(_ value: String) -> Bool {
        !value.hasPrefix("-") && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    // Surface snapshots can identify the owner without including a window record. Never
    // substitute the requested ID for a missing one, or accept competing owners.
    static func owner(_ data: JSON, app: String, pinned: String?, rooted: Bool = false, required: Bool = true) throws -> String? {
        let outside = DecisionError(rooted ? "root_outside_window" : "surface_outside_window", "The desktop response does not identify the requested window.")
        var found: String?
        for id in [data["window"]["id"], data["window_id"], data["surface"]["window_id"]] where id != .null {
            guard let value = id.string, validScope(value), pinned == nil || pinned == value, found == nil || found == value else { throw outside }
            found = value
        }
        for name in [data["window"]["app"], data["app"]] { if let name = name.string, name.caseInsensitiveCompare(app) != .orderedSame { throw outside } }
        guard !required || found != nil else { throw outside }
        return found
    }

    static func surfaceList(_ data: JSON, app: String, pinned: String?) throws -> (window: String?, overlay: String?) {
        guard let surfaces = data["surfaces"].array, data["complete"] != .bool(false), data["truncated"] != .bool(true) else { throw invalid }
        var owner = try Self.owner(data, app: app, pinned: pinned, required: false) ?? pinned
        var kinds = Set<String>()
        for surface in surfaces {
            guard let kind = surface["type"].string, !kind.isEmpty else { throw invalid }
            owner = try Self.owner(surface, app: app, pinned: owner, required: false) ?? owner
            if overlays.contains(kind), !kinds.insert(kind).inserted { throw ambiguous }
        }
        return (owner, overlays.first(where: kinds.contains))
    }

    // A window can report a modal in the tree before list-surfaces reports it.
    static func treeOverlay(_ tree: JSON) throws -> String? {
        var kinds = Set<String>()
        func visit(_ node: JSON) throws {
            if let role = node["role"].string, overlays.contains(role), !kinds.insert(role).inserted { throw ambiguous }
            for child in node["children"].array ?? [] { try visit(child) }
        }
        try visit(tree)
        return overlays.first(where: kinds.contains)
    }

    let observation: Observation
    let insertable: Set<String>
    let writable: Set<String>

    init(_ data: JSON, app: String, window: String, overlay: String?, root: String?, full: Bool) throws {
        let tree = data["tree"]
        if let kind = data["surface"]["type"].string, kind != (overlay ?? "window") { throw Self.ambiguous }
        if let root, tree["ref_id"].string != root { throw Self.ambiguous }
        let complete = data["complete"] == .bool(true) && (data["truncated"] == .null || data["truncated"] == .bool(false))
        var parser = Parser(snapshot: data["snapshot_id"].string, evidence: full && complete ? [] : nil, drillable: root == nil && overlay == nil)
        try parser.visit(tree, parent: nil, enabled: true, independent: true, label: nil)
        observation = Observation(
            app: app, windowID: window, window: data["window"]["title"].string ?? "", surface: overlay ?? "window", controls: parser.controls, evidence: parser.evidence, truncated: !complete,
            root: root)
        insertable = parser.insertable
        writable = parser.writable
    }

    private struct Parser {
        var snapshot: String?
        var evidence: Set<String>?
        let drillable: Bool
        var controls: [Control] = []
        var insertable = Set<String>()
        var writable = Set<String>()
        var refs = Set<String>()
        var path: [String] = []
        var fieldValues: [JSON] = []

        mutating func validate(_ ref: String) throws {
            guard let match = ref.wholeMatch(of: /@([A-Za-z0-9_-]+):e[0-9]+/), refs.insert(ref).inserted else { throw ambiguous }
            if let snapshot { guard match.1 == snapshot else { throw ambiguous } } else { snapshot = String(match.1) }
        }

        func strings(_ value: JSON) throws -> [String] {
            if value == .null { return [] }
            guard let array = value.array else { throw invalid }
            return try array.map {
                guard let string = $0.string else { throw invalid }
                return string
            }
        }

        mutating func visit(_ node: JSON, parent: String?, enabled: Bool, independent: Bool, label: String?) throws {
            guard let role = node["role"].string, !role.isEmpty, node["children"] == .null || node["children"].array != nil else { throw invalid }
            if let ref = node["ref_id"].string { try validate(ref) }
            let states = Set(try strings(node["states"]).map { $0.lowercased() })
            let subrole = node["subrole"].string ?? ""
            guard states.isDisjoint(with: excluded), node["hidden"] != .bool(true), node["visible"] != .bool(false), node["secure"] != .bool(true), node["protected"] != .bool(true),
                !role.contains(/(?i)secure|protected/), !subrole.contains(/(?i)secure|protected/), !Candidates.sensitiveField(role), !Candidates.sensitiveField(subrole)
            else { return }

            // Disabled subtrees can still contain visible status text.
            let enabled = enabled && !states.contains("disabled") && node["disabled"] != .bool(true) && node["enabled"] != .bool(false)
            guard enabled || evidence != nil else { return }
            let actions = try strings(node["available_actions"])
            let editable = actions.contains("SetValue") || actions.contains("TypeText") || role.contains(/(?i)field|textbox|textarea|searchbox|combobox|input/)
            if editable, ["name", "description", "placeholder"].contains(where: { node[$0].string.map(Candidates.sensitiveField) == true }) { return }
            let isText = role == "statictext" || role == "heading"
            let independent = independent && !editable
            if independent && isText && evidence != nil { for key in ["name", "value"] { if let text = node[key].string, text != label { evidence?.insert(text) } } }
            var raw: Control?
            if enabled, !isText, let ref = node["ref_id"].string, !(role == "cell" && parent == "treeitem") {
                var supported = Set<Operation>()
                for action in actions {
                    switch action {
                    case "Click": supported.insert(.click)
                    case "Toggle": supported.formUnion([.check, .uncheck])
                    case "Expand": supported.insert(.expand)
                    case "Collapse": supported.insert(.collapse)
                    case "Scroll": supported.insert(.scroll)
                    case "SetValue" where !states.contains("readonly"):
                        supported.insert(.typeText)
                        writable.insert(ref)
                    case "TypeText" where !states.contains("readonly"):
                        if node["value"] == .string("") { supported.insert(.typeText) }
                        insertable.insert(ref)
                    default: break
                    }
                }
                if drillable && (node["children_count"].int ?? 0) > 0 { supported.insert(.drill) }
                if !supported.isEmpty { raw = Control(ref: ref, role: role, name: node["name"].string ?? "", actions: supported, states: states, description: node["description"].string) }
            }
            let destructive = raw.map(Safety.destructive) ?? false
            let value = node["value"]
            let name = isText ? nil : visibleLabel(node["name"].string, value: value)
            let description = isText ? nil : visibleLabel(node["description"].string, value: value)
            if let raw {
                controls.append(Control(ref: raw.ref, role: role, name: name ?? "", actions: raw.actions, states: states, description: description, path: path, destructiveHint: destructive))
            }
            guard let children = node["children"].array, !children.isEmpty else { return }
            path.append(name.map { "\(role) \"\($0)\"" } ?? role)
            let nextLabel = actions.contains("Click") ? (name ?? description ?? label) : label
            if editable { fieldValues.append(value) }
            for child in children { try visit(child, parent: role, enabled: enabled, independent: independent, label: nextLabel) }
            if editable { fieldValues.removeLast() }
            path.removeLast()
        }

        // A label can echo the value verbatim or embed it in other text. Reject it before
        // constructing paths, display labels and approval identities, not only at output.
        func visibleLabel(_ candidate: String?, value: JSON) -> String? {
            guard let candidate, !candidate.isEmpty, !candidate.contains(/@[A-Za-z0-9_-]+:e[0-9]+/), !Self.echoes(candidate, value), !fieldValues.contains(where: { Self.echoes(candidate, $0) }) else {
                return nil
            }
            return candidate
        }

        static func echoes(_ candidate: String, _ value: JSON) -> Bool {
            switch value {
            case .string(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && candidate.contains(trimmed)
            case .int(let number): return candidate == String(number)
            case .double(let number): return candidate == String(number)
            case .bool(let flag): return candidate == String(flag)
            default: return false
            }
        }
    }
}
