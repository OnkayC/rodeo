import Foundation

private struct AXFrame: Hashable {
    let x: Double
    let y: Double
    let w: Double
    let h: Double

    init?(_ frame: JSON) {
        guard let x = frame["x"].double, let y = frame["y"].double, let w = frame["w"].double ?? frame["width"].double, let h = frame["h"].double ?? frame["height"].double, x.isFinite, y.isFinite,
            w.isFinite, h.isFinite, w > 0, h > 0
        else { return nil }
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    func intersects(_ bounds: AXFrame?) -> Bool {
        guard let bounds else { return false }
        return x + w > bounds.x && y + h > bounds.y && x < bounds.x + bounds.w && y < bounds.y + bounds.h
    }
}

// Classify before decoding the state. A mixed or contradictory switch must never become a plain click.
private enum AXKind: String {
    case checkbox, `switch`, disclosure

    init?(_ row: JSON) {
        let role = row["role"].string
        let subrole = row["subrole"].string
        if role == "AXSwitch" || ((role == "AXButton" || role == "AXCheckBox") && subrole == "AXSwitch") {
            self = .switch
        } else if role == "AXCheckBox" {
            self = .checkbox
        } else if role == "AXDisclosureTriangle" || role == "AXDisclosureButton"
            || (role == "AXButton" && (subrole == "AXDisclosureTriangle" || subrole == "AXDisclosureButton" || row.object?["expanded"] != nil))
        {
            self = .disclosure
        } else {
            return nil
        }
    }

    func direction(_ row: JSON) -> CuaDirection? {
        guard row.object?[self == .disclosure ? "checked" : "expanded"] == nil else { return nil }
        var known: Bool?
        for key in self == .disclosure ? ["expanded", "value"] : ["checked", "selected", "value"] {
            guard let raw = row.object?[key] else { continue }
            let on: Bool
            switch raw {
            case .bool(true), .int(1), .string("1"), .string("true"), .string("on"): on = true
            case .bool(false), .int(0), .string("0"), .string("false"), .string("off"): on = false
            default: return nil
            }
            if let known, known != on { return nil }
            known = on
        }
        guard let known else { return nil }
        if self == .disclosure { return known ? .expanded : .collapsed }
        return known ? .checked : .unchecked
    }
}

enum CuaDirection: String, Sendable {
    case expanded, collapsed, checked, unchecked

    var operation: Operation {
        switch self {
        case .expanded: .collapse
        case .collapsed: .expand
        case .checked: .uncheck
        case .unchecked: .check
        }
    }

    var desired: Self {
        switch self {
        case .expanded: .collapsed
        case .collapsed: .expanded
        case .checked: .unchecked
        case .unchecked: .checked
        }
    }
}

// AXScrollToVisible on an individual item does not identify a scroll container. Track
// unique direct children by everything except their vertical position and transient token.
struct CuaViewport: Sendable {
    private struct Anchor: Hashable {
        let role: String
        let label: String
        let x: Double
        let width: Double
        let height: Double
    }

    private let height: Double
    private var anchors: [Anchor: Double] = [:]
    private var overflow = false

    fileprivate init(_ area: AXFrame, children: [JSON]) {
        height = area.h
        var ambiguous = Set<Anchor>()
        for row in children {
            guard let frame = AXFrame(row["frame"]), let role = row["role"].string, let label = row["label"].string, !label.isEmpty else { continue }
            if frame.y >= area.y + area.h { overflow = true }
            let key = Anchor(role: role, label: label, x: frame.x, width: frame.w, height: frame.h)
            if ambiguous.contains(key) { continue }
            if anchors.removeValue(forKey: key) != nil { ambiguous.insert(key) } else { anchors[key] = frame.y - area.y }
        }
    }

    fileprivate var canScroll: Bool {
        guard overflow, let first = anchors.values.first(where: { $0 >= 0 && $0 < height }) else { return false }
        return anchors.values.contains { $0 >= 0 && $0 < height && $0 != first }
    }

    func movedDown(to after: Self) -> Bool {
        var shifts: [Double: Double] = [:]
        for (key, y) in anchors where y < height {
            guard let next = after.anchors[key], next >= 0, y > next else { continue }
            if let previous = shifts.updateValue(y, forKey: y - next), previous != y { return true }
        }
        return false
    }
}

// Element indices can change between snapshots. Keep these keys and values entirely local.
struct CuaIdentity: Hashable, Sendable {
    private let role: String
    private let subrole: JSON
    private let identifier: JSON
    private let automationID: JSON
    private let placeholder: JSON
    private let url: JSON
    private let web: JSON
    private let label: String?
    private let frame: AXFrame

    fileprivate init(_ row: JSON, role: String, label: String?, frame: AXFrame) {
        self.role = role
        subrole = row["subrole"]
        identifier = row["identifier"]
        automationID = row["automation_id"]
        placeholder = row["placeholder"]
        url = row["url"]
        web = row["in_web_content"]
        self.label = label
        self.frame = frame
    }
}

struct CuaProof: Sendable {
    enum State: Sendable {
        case text(String)
        case direction(CuaDirection)
        case viewport(CuaViewport)
    }

    let token: String
    let revision: Int
    let state: State
}

struct CuaControls: Sendable {
    private static let clickRoles = ["AXButton": "button", "AXLink": "link", "AXRadioButton": "radio", "AXTab": "tab"]
    private(set) var nodes: [Control] = []
    private(set) var visibleText: Set<String>?
    private(set) var proofs: [CuaIdentity: CuaProof] = [:]

    init(_ page: CuaPage, window: CuaWindow, scoped: Bool, terms: [String], allowText: Bool) throws {
        guard !page.blocked else { return }
        let bounds = AXFrame(page.state["window_bounds"]) ?? Self.windowBounds(in: page.elements) ?? Self.windowBounds(in: page.observations) ?? AXFrame(window.bounds)
        let revision = scoped ? nil : page.state["ui_tree_revision"].int
        var evidence = Set<String>()
        var tokens = Set<String>()
        var labels: [String: Int] = [:]
        var placeholders: [String: Int] = [:]
        var fieldValues = Set<String>()
        var children: [Int: [JSON]] = [:]
        for rows in [page.elements, page.observations] {
            for row in rows {
                let role = row["role"].string
                if role == "AXTextField", let placeholder = row["placeholder"].string { placeholders[placeholder, default: 0] += 1 }
                if role == "AXTextField" || role == "AXTextArea" || role == "AXSecureTextField" || role == "AXComboBox" || Self.protected(row) {
                    if let value = Self.nonblank(row["value"]) { fieldValues.insert(value) }
                }
                guard row["hidden"].bool != true else { continue }
                guard window.matches(row), row["snapshot_id"] == .null || row["snapshot_id"] == .string(page.id) else { throw DecisionError("surface_outside_window", "Cua element scope mismatch.") }
                if let token = row["element_token"].string, !token.isEmpty, !tokens.insert(token).inserted { throw DecisionError("backend_error", "Cua duplicate token.") }
                if AXKind(row) != nil, let label = Self.nonblank(row["label"]) { labels[label.lowercased(), default: 0] += 1 }
                guard !Self.protected(row), role == "AXStaticText" || role == "AXHeading" else { continue }
                if row["element_token"] != .null {
                    guard let token = Self.token(row) else { throw DecisionError("backend_error", "Cua returned an inconsistent text token.") }
                    guard token.snapshot == page.id else { continue }
                }
                if revision != nil, let parent = row["parent_index"].int { children[parent, default: []].append(row) }
                if role == "AXStaticText", row["frame"] == .null || AXFrame(row["frame"])?.intersects(bounds) == true {
                    for text in [row["label"], row["value"]] where Self.nonblank(text) != nil { if let value = text.string { evidence.insert(value) } }
                }
            }
        }
        visibleText = evidence
        var ambiguous = Set<CuaIdentity>()
        for row in page.elements {
            guard row["enabled"].bool == true, row["hidden"].bool != true, !Self.protected(row), let role = row["role"].string, let current = Self.token(row), current.snapshot == page.id,
                let frame = AXFrame(row["frame"]), frame.intersects(bounds)
            else { continue }
            let token = current.raw
            let kind = AXKind(row)
            let press = row["actions"].array?.contains(.string("AXPress")) == true
            let label = row["label"].string ?? ""
            let key = label.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeLabel = !key.isEmpty && !fieldValues.contains(key) && key != Self.valueLabel(row["value"]) && !label.contains(token)
            if kind == nil, row.object?["checked"] == nil, let name = Self.clickRoles[role], press, safeLabel, terms.isEmpty || terms.contains(where: label.lowercased().contains) {
                nodes.append(Control(ref: token, role: name, name: label, actions: [.click]))
                continue
            }
            guard let revision, (0...9_007_199_254_740_991).contains(revision), kind != nil || role == "AXTextField" || role == "AXScrollArea" || role == "AXWebArea" else { continue }
            let identity = CuaIdentity(row, role: role, label: kind == nil ? nil : label, frame: frame)
            if ambiguous.contains(identity) { continue }
            if let other = proofs.removeValue(forKey: identity) {
                ambiguous.insert(identity)
                nodes.removeAll { $0.ref == other.token }
                continue
            }
            let state: CuaProof.State
            if let kind {
                guard press, safeLabel, labels[key.lowercased()] == 1, let direction = kind.direction(row) else { continue }
                state = .direction(direction)
                nodes.append(Control(ref: token, role: kind.rawValue, name: label, actions: [direction.operation], states: [direction.rawValue]))
            } else if role == "AXTextField" {
                guard allowText, let placeholder = row["placeholder"].string, Self.nonblank(row["placeholder"]) != nil, placeholders[placeholder] == 1, !placeholder.contains(token),
                    !Self.sensitive(row), row["read_only"].bool != true, row["editable"].bool != false, row["value_settable"].bool != false,
                    row["editable"].bool == true || row["value_settable"].bool == true || press
                else { continue }
                // WebKit reports the current value as its label and may omit an empty value.
                let value = row["value"] == .null && label == placeholder ? "" : row["value"].string
                guard let value else { continue }
                state = .text(value)
                if !fieldValues.contains(placeholder.trimmingCharacters(in: .whitespacesAndNewlines)) { nodes.append(Control(ref: token, role: "textfield", name: placeholder, actions: [.typeText])) }
            } else {
                guard let index = row["element_index"].int else { continue }
                let view = CuaViewport(frame, children: children[index] ?? [])
                state = .viewport(view)
                if view.canScroll { nodes.append(Control(ref: token, role: "scrollarea", name: safeLabel ? label : "", actions: [.scroll])) }
            }
            proofs[identity] = CuaProof(token: token, revision: revision, state: state)
        }
    }

    private static func windowBounds(in rows: [JSON]) -> AXFrame? {
        for row in rows where row["role"].string == "AXWindow" && row["hidden"].bool != true { if let bounds = AXFrame(row["frame"]) { return bounds } }
        return nil
    }

    private static func nonblank(_ value: JSON) -> String? {
        guard let text = value.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func valueLabel(_ value: JSON) -> String? {
        switch value {
        case .int(let number): String(number)
        case .bool(let flag): String(flag)
        default: nonblank(value)
        }
    }

    private static func protected(_ row: JSON) -> Bool { row["secure"].bool == true || row["protected"].bool == true || row["subrole"].string?.localizedCaseInsensitiveContains("secure") == true }

    private static func sensitive(_ row: JSON) -> Bool {
        for key in ["subrole", "placeholder", "description", "automation_id", "identifier", "label"] {
            guard let text = row[key].string, key != "label" || row[key] != row["value"] else { continue }
            if text.localizedCaseInsensitiveContains("secure") || Candidates.sensitiveField(text) { return true }
        }
        return false
    }

    private static func token(_ row: JSON) -> (raw: String, snapshot: Substring)? {
        guard let token = row["element_token"].string, let separator = token.firstIndex(of: ":"), separator != token.startIndex else { return nil }
        let index = token[token.index(after: separator)...]
        guard !index.isEmpty, index.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(index), row["element_index"] == .null || row["element_index"].int == n else { return nil }
        return (token, token[..<separator])
    }
}
