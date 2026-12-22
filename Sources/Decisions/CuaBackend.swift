import Foundation

protocol CuaTransport: Sendable {
    func call(_ name: String, _ arguments: [String: JSON]) async throws -> JSON
    func close() async
}

extension MCPDriver: CuaTransport {}

struct CuaWindow: Sendable {
    let app: String
    let pid: Int
    let number: Int
    let bounds: JSON
    var id: String { "w-\(number)" }

    init(app: String, pin: String?, windows: [JSON]) throws {
        let target = pin.map { $0.hasPrefix("w-") ? String($0.dropFirst(2)) : $0 }
        let matches = windows.filter { window in window["app_name"].string?.lowercased() == app.lowercased() && (target == nil || window["window_id"].int.map(String.init) == target) }
        guard matches.count == 1, let window = matches.first, let pid = window["pid"].int, pid > 0, let number = window["window_id"].int, number > 0 else {
            throw DecisionError("backend_error", "No unique matching window was found.", "Open the target window and specify the exact --app and --window-id.")
        }
        self.app = app
        self.pid = pid
        self.number = number
        bounds = window["bounds"]
    }

    func matches(_ row: JSON) -> Bool { (row["pid"] == .null || row["pid"].int == pid) && (row["window_id"] == .null || row["window_id"].int == number) }
}

struct CuaPage: Sendable {
    static let overlays = ["AXSheet", "AXAlert", "AXMenu", "AXDialog", "AXSystemDialog", "AXPopover"]
    private static let modalRow = #"(?m)^\s*-\s+(?:\[\d+\]\s+)?(?:"# + overlays.joined(separator: "|") + #")\b"#
    static let limit = 5000
    private static let partial = DecisionError("backend_error", "Partial Cua observation.", "Narrow --query to include the controls and verification labels.")

    let id: String
    let state: JSON
    let elements: [JSON]
    let observations: [JSON]
    let blocked: Bool
    let image: String?
    var truncated: Bool { state["truncated"].bool == true || state["observations_truncated"].bool == true }

    init(_ reply: JSON, window: CuaWindow, query: String?, visual: Bool, seen: inout Set<String>) throws {
        let state = reply["structuredContent"]
        guard state["pid"].int == window.pid, state["window_id"].int == window.number, state["app_name"] == .null || state["app_name"].string?.lowercased() == window.app.lowercased() else {
            throw DecisionError("surface_outside_window", "Cua window mismatch.")
        }
        guard let id = state["snapshot_id"].string, !id.isEmpty else { throw DecisionError("backend_error", "Missing Cua snapshot ID.") }
        for retired in state["invalidated_snapshot_ids"].array ?? [] { if let key = retired.string { seen.insert(key) } }
        guard seen.insert(id).inserted, state["query"] == .null || state["query"] == query.map(JSON.string) else { throw DecisionError("backend_error", "Cua rejected stale snapshot.") }
        guard state["degraded"] == .null || state["degraded"].bool == false, let elements = state["elements"].array, elements.count <= Self.limit,
            state["returned_element_count"].int == elements.count, state["observations"] == .null || state["observations"].array != nil
        else { throw Self.partial }
        let observations = state["observations"].array ?? []
        guard observations.count <= Self.limit else { throw Self.partial }
        self.id = id
        self.state = state
        self.elements = elements
        self.observations = observations
        let blocked =
            state["modal"].bool == true || state["tree_markdown"].string?.range(of: Self.modalRow, options: .regularExpression) != nil || elements.contains(where: Self.overlay)
            || observations.contains(where: Self.overlay)
        self.blocked = blocked
        if visual, !blocked, state["screenshot_frame_valid"].bool == true, state["capture_id"].string?.isEmpty == false {
            image = reply["content"].array?.first { $0["type"].string == "image" && $0["mimeType"].string == "image/png" }?["data"].string
        } else {
            image = nil
        }
    }

    private static func overlay(_ row: JSON) -> Bool {
        row["hidden"].bool != true && (row["modal"].bool == true || overlays.contains(row["role"].string ?? "") || overlays.contains(row["subrole"].string ?? ""))
    }

    func requireComplete(scoped: Bool) throws {
        // A completed full walk can split non-tokenized rows into observations.
        guard state["truncated"].bool == false, state["observations_truncated"] == .null || state["observations_truncated"].bool == false,
            state["nodes_pending"] == .null || state["nodes_pending"].int == 0, state["elements_complete"].bool != false || state["nodes_pending"].int == 0,
            scoped ? (state["filtered_element_count"] == .null || state["filtered_element_count"].int == elements.count) : state["total_element_count"].int == elements.count
        else { throw Self.partial }
    }
}

actor CuaBackend: Backend {
    private struct Reading {
        let observation: Observation
        let proofs: [CuaIdentity: CuaProof]
        let revision: Int?
        let image: String?
        let blocked: Bool
    }

    private let driver: any CuaTransport
    private let window: CuaWindow
    private let query: String?
    private let goal: String
    private let visual: Bool
    private var seen = Set<String>()
    private var active: Reading?
    private var busy = false
    private var closed = false

    init(_ options: Options, connect: @Sendable () async throws -> any CuaTransport = { try await MCPDriver.connect("cua") }) async throws {
        guard let app = options.app, !app.isEmpty else { throw DecisionError("invalid_arguments", "Cua requires --app.") }
        let driver = try await connect()
        do {
            let result = try await driver.call("list_windows", ["app": .string(app), "on_screen_only": .bool(true)])
            try Task.checkCancellation()
            window = try CuaWindow(app: app, pin: options.windowID, windows: result["structuredContent"]["windows"].array ?? [])
        } catch {
            await driver.close()
            throw error
        }
        self.driver = driver
        query = options.query
        goal = options.goal
        visual = options.visual != "off"
    }

    func close() async {
        closed = true
        active = nil
        await driver.close()
    }

    // Actor methods can interleave at every driver call. A read, or a mutation and
    // all its proof reads, must own the session until it finishes or is cancelled.
    private func begin() throws {
        try Task.checkCancellation()
        guard !closed, !busy else { throw DecisionError("backend_error", "Cua session is unavailable.") }
        busy = true
    }

    private func call(_ name: String, _ arguments: [String: JSON]) async throws -> JSON {
        try Task.checkCancellation()
        guard !closed else { throw DecisionError("backend_error", "Cua session is closed.") }
        let reply = try await driver.call(name, arguments)
        try Task.checkCancellation()
        guard !closed else { throw DecisionError("backend_error", "Cua session is closed.") }
        return reply
    }

    private func snapshot(_ filter: String?, includeImage: Bool) async throws -> CuaPage {
        var arguments: [String: JSON] = [
            "pid": .int(window.pid), "window_id": .int(window.number), "tree_format": .string("elements"), "full_output": .bool(true), "max_elements": .int(CuaPage.limit), "timeout_ms": .int(5000),
            "include_screenshot": .bool(includeImage),
        ]
        if includeImage {
            arguments["screenshot_format"] = .string("png")
            arguments["max_image_dimension"] = .int(1200)
        }
        if let filter { arguments["query"] = .string(filter) }
        let reply = try await call("get_window_state", arguments)
        return try CuaPage(reply, window: window, query: filter, visual: includeImage, seen: &seen)
    }

    private static let ignored: Set<String> = [
        "the", "and", "then", "with", "from", "into", "this", "that", "please", "click", "press", "open", "find", "select", "check", "uncheck", "expand", "collapse", "button", "switch", "checkbox",
        "to", "in", "of", "on", "at", "as", "or", "is", "it", "go", "for", "by", "my", "an", "me", "show", "navigate",
    ]

    private func goalTerms() -> [String] {
        var terms: [String] = []
        for match in goal.matches(of: /[\p{L}\p{N}]+/) {
            let term = match.output.lowercased()
            if (2...48).contains(term.utf16.count), !Self.ignored.contains(term), !terms.contains(term) { terms.append(term) }
            if terms.count == 6 { break }
        }
        return terms
    }

    private func read(expected: String? = nil, includeImage: Bool = false) async throws -> Reading {
        var page = try await snapshot(query, includeImage: includeImage)
        var terms: [String] = []
        if query == nil && page.truncated {
            guard !page.blocked else { throw DecisionError("backend_error", "Partial Cua observation with a modal or overlay.") }
            terms = goalTerms()
            // Cua ORs literal substrings, including matching ancestors. Discard every
            // token from the partial walk and keep overlay guards in the retry.
            if !terms.isEmpty { page = try await snapshot((terms + CuaPage.overlays).joined(separator: "|"), includeImage: includeImage) }
        }
        let scoped = query != nil || !terms.isEmpty
        try page.requireComplete(scoped: scoped)
        let controls = try CuaControls(page, window: window, scoped: scoped, terms: terms, allowText: !visual)
        // A filtered result can answer an explicit presence check, never prove absence.
        var evidence = controls.visibleText
        if scoped { if let expected, evidence?.contains(expected) == true { evidence = [expected] } else { evidence = nil } }
        let observation = Observation(
            app: window.app, windowID: window.id, window: page.state["window_title"].string ?? "", surface: "window", controls: controls.nodes, evidence: evidence, truncated: scoped || page.blocked)
        return Reading(observation: observation, proofs: controls.proofs, revision: page.state["ui_tree_revision"].int, image: page.image, blocked: page.blocked)
    }

    func observe(root: String?, expected: String?) async throws -> Observation {
        guard root == nil else { throw DecisionError("root_outside_window", "Cua observation scope mismatch.") }
        try begin()
        defer { busy = false }
        active = nil
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            let result = try await read(expected: expected, includeImage: visual)
            if let expected, !expected.isEmpty, !result.blocked, result.observation.evidence?.contains(expected) != true, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            active = result
            return result.observation
        }
    }

    func capture(_ observation: Observation) throws -> Data {
        guard active?.observation.id == observation.id, let image = active?.image, image.utf8.count <= 22_369_624, let png = Data(base64Encoded: image) else {
            throw DecisionError("backend_error", "No current Cua window screenshot.")
        }
        return try Images.png(png)
    }

    func execute(_ action: Action) async throws -> Delivery {
        try begin()
        defer { busy = false }
        let stale = DecisionError("backend_error", "Cua rejected stale or unsupported action.")
        guard let reading = active, reading.observation.id == action.observationID else { throw stale }
        if action.operation == .wait, action.control == nil, action.text == nil {
            active = nil
            try await Task.sleep(for: .milliseconds(250))
            return .verified
        }
        guard let control = action.control, control.actions.contains(action.operation), reading.observation.controls.contains(control) else { throw stale }
        active = nil
        if action.operation == .click {
            let sent = try await send(action, token: control.ref, revision: reading.revision)
            return sent ? .unverified : .uncertain
        }
        guard let (identity, initial) = reading.proofs.first(where: { $0.value.token == control.ref }) else { return .notDelivered }
        var proof = initial
        switch initial.state {
        case .text(let old): guard let text = action.text, text != old, text.rangeOfCharacter(from: .newlines) == nil, !text.contains("\t") else { return .notDelivered }
        case .direction(let before):
            // AXPress is not idempotent. Reconfirm direction after model latency and
            // press only the fresh token from that exact complete read.
            guard let fresh = try await read().proofs[identity], fresh.revision >= initial.revision, case .direction(let current) = fresh.state, current == before else { return .notDelivered }
            proof = fresh
        case .viewport: break
        }
        guard try await send(action, token: proof.token, revision: proof.revision) else { return .uncertain }
        return try await verify(identity, proof: proof, value: action.text)
    }

    private func send(_ action: Action, token: String, revision: Int?) async throws -> Bool {
        var args: [String: JSON] = ["pid": .int(window.pid), "element_token": .string(token)]
        if let revision { args["ui_tree_revision"] = .int(revision) }
        let tool: String
        if action.operation == .typeText {
            // set_value accepts only the scoped token, pid, revision and replacement.
            tool = "set_value"
            args["value"] = action.text.map(JSON.string)
        } else {
            args["window_id"] = .int(window.number)
            args["delivery_mode"] = .string("background")
            if action.operation == .scroll {
                tool = "scroll"
                args["direction"] = .string("down")
                args["amount"] = .int(3)
            } else {
                tool = "click"
                args["post_action_wait"] = .string("none")
            }
        }
        try await action.checkDispatch()
        let result = try await call(tool, args)["structuredContent"]
        return window.matches(result) && result["delivery"]["mode"].string == "background" && result["committed"].string != "not_committed" && result["error"] == .null
            && result["status"].string != "refused" && (result["refusal"] == .null || result["refusal"].bool == false)
    }

    private func verify(_ identity: CuaIdentity, proof: CuaProof, value: String?) async throws -> Delivery {
        // WebKit may briefly return the old frame. Retry only the read, never the write.
        for _ in 0..<3 {
            guard let after = try await read().proofs[identity], after.revision >= proof.revision else { break }
            switch (proof.state, after.state) {
            case (.text(let old), .text(let new)):
                if new == value { return .verified }
                if new != old { return .unverified }
            case (.direction(let old), .direction(let new)):
                if new == old.desired { return .verified }
                if new != old { return .unverified }
            case (.viewport(let old), .viewport(let new)): if old.movedDown(to: new) { return .verified }
            default: return .unverified
            }
        }
        return .unverified
    }
}
