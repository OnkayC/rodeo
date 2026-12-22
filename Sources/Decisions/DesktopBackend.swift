import Foundation

actor DesktopBackend: Backend {
    typealias Invoke = @Sendable ([String], Data?) async throws -> ProcessResult

    private let app: String
    private let preview: Bool
    private let fullRead: Bool
    private var overlayListed = false
    private let visual: Bool
    private let verifyMs: Double
    private let invoke: Invoke
    private var pinned: String?
    private var activeRoot: String?
    private var latest: DesktopSnapshot?
    private var busy = false
    private var closed = false

    init(_ options: Options, environment: [String: String] = ProcessInfo.processInfo.environment, invoke: Invoke? = nil) async throws {
        guard let app = options.app, DesktopSnapshot.validScope(app), options.windowID.map(DesktopSnapshot.validScope) != false else {
            throw DecisionError("usage", "agent-desktop requires a valid app and window scope.")
        }
        self.app = app
        pinned = options.windowID
        preview = options.dryRun || options.benchmark || options.command == "inspect"
        fullRead = !preview || options.command == "inspect" || options.expectText != nil || !options.expectSteps.isEmpty
        visual = options.visual != "off" && options.text.isEmpty
        guard let duration = Double(environment["JEV_VERIFY_MS"] ?? "2000"), (0...60_000).contains(duration) else {
            throw DecisionError("usage", "JEV_VERIFY_MS must be a number of milliseconds from 0 to 60000.")
        }
        verifyMs = duration
        let binary = environment["AGENT_DESKTOP_BIN"] ?? "agent-desktop"
        let timeout = min(options.timeoutMs, 15_000)
        self.invoke = invoke ?? { args, input in try await DriverProcess.run(binary, args, input: input, timeoutMs: timeout, maxBytes: 64 * 1024 * 1024) }
    }

    private struct Reply {
        let data: JSON
        let refusal: String?
        let disposition: JSON

        var delivery: Delivery {
            if disposition["delivery"] == .string("not_delivered") { return .notDelivered }
            guard refusal == nil else { return .uncertain }
            switch disposition["delivery"].string {
            case "delivered_verified":
                if let effect = data["effect"].string, effect != "observed" { return .unverified }
                return .verified
            case "delivered_unverified": return .unverified
            default: return .uncertain
            }
        }

        var safeRefusal: Bool { refusal != nil && refusal != "POLICY_DENIED" && delivery == .notDelivered && disposition["retry"] == .string("safe") }

        func read() throws -> JSON {
            switch refusal {
            case nil: return data
            case "WINDOW_NOT_FOUND": throw DecisionError("window_closed", "The desktop window is no longer available.")
            case "AMBIGUOUS_TARGET": throw DesktopSnapshot.ambiguous
            case "POLICY_DENIED": throw DecisionError("backend_error", "agent-desktop refused the headless operation.", "Use a supported headless action; no foreground input was sent.")
            default: throw DecisionError("backend_error", "agent-desktop could not read the target.")
            }
        }
    }

    // Read structured refusals even on a nonzero exit. Never project the driver's
    // messages, details or echoed stdin into errors or action history.
    private func request(_ args: [String], input: Data? = nil) async throws -> Reply {
        try Task.checkCancellation()
        guard !closed else { throw DesktopSnapshot.invalid }
        let process = try await invoke(args, input)
        try Task.checkCancellation()
        guard !closed, let result = try? JSON(data: process.stdout) else { throw DesktopSnapshot.invalid }
        if result["ok"] == .bool(false), result["data"] == .null, let code = result["error"]["code"].string, code.wholeMatch(of: /[A-Z][A-Z0-9_]{0,63}/) != nil {
            return Reply(data: .null, refusal: code, disposition: result["error"]["disposition"])
        }
        guard process.status == 0, result["ok"] == .bool(true), result["error"] == .null, result["data"].object != nil else { throw DesktopSnapshot.invalid }
        return Reply(data: result["data"], refusal: nil, disposition: result["data"]["disposition"])
    }

    private func scope() -> [String] {
        var result = ["--app", app]
        if let pinned { result += ["--window-id", pinned] }
        return result
    }

    private func overlay() async throws -> String? {
        let listed = try await request(["list-surfaces"] + scope()).read()
        let surfaces = try DesktopSnapshot.surfaceList(listed, app: app, pinned: pinned)
        pinned = surfaces.window
        return surfaces.overlay
    }

    private func snapshot(root: String?, overlay: String?, full: Bool) async throws -> JSON {
        var args = ["snapshot"] + scope()
        if !full { args.append("-i") }
        args += ["--compact", "--include-bounds"]
        if let overlay { args += ["--surface", overlay] } else if let root { args += ["--root", root] } else if !full { args.append("--skeleton") }
        var reply = try await request(args)
        if args.last == "--skeleton", reply.safeRefusal, reply.refusal == "ACTION_NOT_SUPPORTED" || reply.refusal == "INVALID_ARGS" {
            args.removeLast()
            reply = try await request(args + ["--max-depth", "4"])
        }
        let data = try reply.read()
        pinned = try DesktopSnapshot.owner(data, app: app, pinned: pinned, rooted: root != nil)
        return data
    }

    func observe(root: String?, expected: String?) async throws -> Observation {
        guard !busy, !closed, root == activeRoot else { throw DesktopSnapshot.ambiguous }
        busy = true
        defer { busy = false }
        latest = nil
        let full = fullRead || expected != nil
        var surface = try await overlay()
        overlayListed = surface != nil
        var data = try await snapshot(root: surface == nil ? root : nil, overlay: surface, full: full)
        if surface == nil, let detected = try DesktopSnapshot.treeOverlay(data["tree"]) {
            surface = detected
            data = try await snapshot(root: nil, overlay: detected, full: full)
        }
        guard let pinned else { throw DesktopSnapshot.invalid }
        let current = try DesktopSnapshot(data, app: app, window: pinned, overlay: surface, root: surface == nil ? root : nil, full: full)
        activeRoot = current.observation.root
        latest = current
        return current.observation
    }

    func execute(_ action: Action) async throws -> Delivery {
        guard !busy, !closed, !preview, let current = latest, action.observationID == current.observation.id else { return .notDelivered }
        busy = true
        defer { busy = false }
        // Consume before the first suspension. Even an uncertain command cannot be replayed.
        latest = nil
        switch action.operation {
        case .wait:
            guard action.control == nil else { return .notDelivered }
            try await Task.sleep(for: .milliseconds(250))
            return .verified
        case .widen:
            guard action.control == nil, activeRoot != nil else { return .notDelivered }
            activeRoot = nil
            return .verified
        default: break
        }
        let observation = current.observation
        guard let control = action.control, observation.controls.contains(control), Candidates.actions(for: control, rooted: activeRoot != nil).contains(action.operation) else { return .notDelivered }
        if action.operation == .drill {
            activeRoot = control.ref
            return .verified
        }
        let label = control.name.isEmpty ? control.description : control.name
        guard
            !observation.controls.contains(where: {
                $0.ref != control.ref && $0.role == control.role && $0.path == control.path && ($0.name.isEmpty ? $0.description : $0.name) == label && $0.actions.contains(action.operation)
            })
        else { return .notDelivered }
        if let active = try await overlay() { guard active == observation.surface else { return .notDelivered } } else if overlayListed { return .notDelivered }
        let args: [String]
        switch action.operation {
        case .click, .check, .uncheck, .expand, .collapse: args = [action.operation.rawValue.lowercased(), "--", control.ref]
        case .scroll: args = ["scroll", "--direction", "down", "--", control.ref]
        case .typeText: return try await enter(action, into: control, current: current)
        default: return .notDelivered
        }
        return try await send(args, action: action)?.delivery ?? .uncertain
    }

    // Once the process has started, a timeout, malformed reply or conflicting receipt
    // cannot prove that nothing happened. Do not translate these into safe refusals.
    private func send(_ args: [String], action: Action, input: Data? = nil) async throws -> Reply? {
        try await action.checkDispatch()
        do {
            let reply = try await request(args, input: input)
            _ = try DesktopSnapshot.owner(reply.data, app: app, pinned: pinned, required: false)
            return reply
        } catch is DecisionError { return nil }
    }

    private func enter(_ action: Action, into control: Control, current: DesktopSnapshot) async throws -> Delivery {
        guard let text = action.text, !text.isEmpty, !visual else { return .notDelivered }
        let ref = control.ref
        let input = Data(text.utf8)
        if current.writable.contains(ref) {
            guard let write = try await send(["set-value", "--stdin", "--", ref], action: action, input: input) else { return .uncertain }
            guard write.safeRefusal, write.refusal == "ACTION_FAILED" || write.refusal == "ACTION_NOT_SUPPORTED" else { return write.delivery }
        }
        // Type inserts rather than replaces. Require an explicitly empty live field,
        // never a cached `get`, clipboard paste, global key chord or focus change.
        guard current.insertable.contains(ref), current.observation.surface == "window", text.rangeOfCharacter(from: .controlCharacters) == nil, try await field(control) == "" else {
            return .notDelivered
        }
        guard let typed = try await send(["type", "--stdin", "--", ref], action: action, input: input) else { return .uncertain }
        guard typed.delivery == .verified || typed.delivery == .unverified else { return typed.delivery }
        let deadline = ContinuousClock.now + .milliseconds(verifyMs)
        do {
            repeat {
                guard let value = try await field(control) else { return .unverified }
                if value.utf8.elementsEqual(text.utf8) { return .verified }
                if ContinuousClock.now >= deadline { break }
                try await Task.sleep(until: min(deadline, .now + .milliseconds(100)), clock: .continuous)
            } while true
        } catch is DecisionError { return .unverified }
        return .unverified
    }

    private func field(_ control: Control) async throws -> String? {
        guard try await overlay() == nil else { return nil }
        let data = try await snapshot(root: control.ref, overlay: nil, full: true)
        guard let pinned else { return nil }
        let read = try DesktopSnapshot(data, app: app, window: pinned, overlay: nil, root: control.ref, full: true)
        guard !read.observation.truncated, read.insertable.contains(control.ref), data["tree"]["role"] == .string(control.role) else { return nil }
        return data["tree"]["value"].string
    }

    func capture(_ observation: Observation) async throws -> Data {
        guard visual, !closed, !busy, observation.id == latest?.observation.id, observation.surface == "window", observation.windowID == pinned else {
            throw DecisionError("backend_error", "A screenshot requires an observed window without an active overlay.")
        }
        busy = true
        defer { busy = false }
        guard try await overlay() == nil else { throw DesktopSnapshot.ambiguous }
        let data = try await request(["screenshot"] + scope()).read()
        _ = try DesktopSnapshot.owner(data, app: app, pinned: pinned, required: false)
        guard data["format"] == .string("png"), let encoded = data["data"].string, encoded.utf8.count <= 22_369_624, let bytes = Data(base64Encoded: encoded) else { throw DesktopSnapshot.invalid }
        return try Images.png(bytes)
    }

    func close() {
        closed = true
        latest = nil
        activeRoot = nil
    }
}
