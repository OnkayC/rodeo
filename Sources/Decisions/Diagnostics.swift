import Foundation

enum Diagnostics {
    private static let unsafeLabelCharacters = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\/@"))

    // The backend has already removed field values. Never substitute a description,
    // an ancestor, or a driver reference for a control's own public label.
    private static func publicLabel(_ control: Control) -> String? {
        let name = control.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, control.role.wholeMatch(of: /[A-Za-z][A-Za-z0-9_-]{0,63}/) != nil, !Safety.destructive(control), !Candidates.sensitiveField(name),
            name.rangeOfCharacter(from: unsafeLabelCharacters) == nil, name.firstMatch(of: /(?i)\b(?:www\.|mailto:|data:|javascript:)/) == nil,
            !(control.ref.contains(":") && name.contains(control.ref))
        else { return nil }
        return name
    }

    static func inspect(_ observation: Observation) -> [String: JSON] {
        var controls: [[String: JSON]] = []
        var seen: [String: (first: Int, count: Int)] = [:]
        var truncated = observation.truncated || observation.evidence == nil
        for control in observation.controls {
            let actions = Candidates.actions(for: control)
            guard !actions.isEmpty, let name = publicLabel(control) else { continue }
            guard controls.count < 100 else {
                truncated = true
                break
            }
            guard name.utf16.count <= 160 else {
                truncated = true
                continue
            }
            var entry: [String: JSON] = ["role": .string(control.role), "name": .string(name), "actions": .array(actions.map { .string($0.rawValue) })]
            let key = "\(control.role):\(name)"
            if let prior = seen[key] {
                if prior.count == 1 { controls[prior.first]["ordinal"] = .int(1) }
                entry["ordinal"] = .int(prior.count + 1)
                seen[key] = (prior.first, prior.count + 1)
            } else {
                seen[key] = (controls.count, 1)
            }
            controls.append(entry)
        }
        let id = observation.windowID
        let pinned = observation.surface != "page" && id.wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil
        return ["controls": .array(controls.map(JSON.object)), "truncated": .bool(truncated), "windowId": pinned ? .string(id) : .null]
    }

    struct Probes: Sendable {
        let run: @Sendable (String, [String]) async throws -> ProcessResult
        let browserInstalled: @Sendable () -> Bool
        let credentialPresent: @Sendable (String) throws -> Bool

        static let live = Probes(
            run: { program, args in
                let file = program == "agent-desktop" ? ProcessInfo.processInfo.environment["AGENT_DESKTOP_BIN"] ?? program : program
                return try await DriverProcess.run(file, args, timeoutMs: 2_500, maxBytes: 128 * 1024)
            }, browserInstalled: Diagnostics.hasBrowser, credentialPresent: { try Credentials.resolve($0) != nil })
    }

    private enum Driver: String, CaseIterable, Sendable {
        case cua
        case desktop = "agent-desktop"
        case browser = "agent-browser"
        case yab

        var program: String { self == .cua ? "cua-driver" : rawValue }
    }

    static func doctor(_ options: Options) async throws -> [String: JSON] { try await doctor(options, probes: .live) }

    static func doctor(_ options: Options, probes: Probes) async throws -> [String: JSON] {
        let model = try options.config.resolve(options.model)
        let drivers: [Driver]
        if options.explicitBackend {
            guard let driver = Driver(rawValue: options.backend) else { throw DecisionError("invalid_arguments", "Invalid --backend") }
            drivers = [driver]
        } else {
            drivers = Driver.allCases
        }

        // Driver failures are independent. Keep a stable report order even if a
        // missing optional driver fails before an earlier check finishes.
        var checks = try await withThrowingTaskGroup(of: (Int, JSON).self) { group in
            for (index, driver) in drivers.enumerated() { group.addTask { try await (index, check(driver, visual: options.visual, probes: probes)) } }
            var results = Array(repeating: JSON.null, count: drivers.count)
            for try await (index, result) in group { results[index] = result }
            return results
        }
        try Task.checkCancellation()
        let ready = checks.contains { $0["ok"] == .bool(true) }
        var credential: [String: JSON] = ["model": .string(model.id), "keyEnv": .string(model.keyEnv)]
        let present: Bool
        do {
            present = try probes.credentialPresent(model.keyEnv)
            if !present { credential["hint"] = .string("Set \(model.keyEnv) in your environment or Keychain for \(model.id).") }
        } catch {
            present = false
            credential["hint"] = .string("Check Keychain access or set a valid \(model.keyEnv) in your environment.")
        }
        credential["ok"] = .bool(present)
        checks.append(.object(credential))
        return ["ok": .bool(ready && present), "checks": .array(checks)]
    }

    private static func check(_ driver: Driver, visual: String, probes: Probes) async throws -> JSON {
        var fields: [String: JSON] = ["backend": .string(driver.rawValue)]
        var hint = "Install \(driver.program) and check that it is on PATH."
        func result(_ failure: String? = nil) -> JSON {
            fields["ok"] = .bool(failure == nil)
            if let failure { fields["hint"] = .string(failure) }
            return .object(fields)
        }
        func read(_ args: [String]) async throws -> Data {
            let response = try await probes.run(driver.program, args)
            guard response.status == 0 else { throw DecisionError("backend_error", "Driver check failed.") }
            return response.stdout
        }

        do {
            let accessibility: Bool?
            let recording: Bool?
            if driver == .desktop {
                hint = "Check agent-desktop installation and run agent-desktop status."
                let status = try await JSON(data: read(["status"]))
                guard status["ok"].bool == true else { return result(hint) }
                let data = status["data"]
                fields["version"] = version(data["version"].string)
                let permissions = data["permissions"]
                accessibility = permission(permissions["accessibility"])
                recording = permission(permissions["screen_recording"])
                fields["stateRootPrivacy"] = data["state_root_privacy"]["ok"].bool.map(JSON.bool) ?? .null
            } else {
                let output = try await read(["--version"])
                fields["version"] = version(String(data: output, encoding: .utf8))
                if driver == .browser {
                    let installed = probes.browserInstalled()
                    fields["browserReady"] = installed ? .bool(true) : .null
                    guard installed else { return result("Could not verify a local Chrome installation. Run agent-browser install or check your Chrome installation.") }
                    return result(fields["version"] == nil ? "Check agent-browser --version." : nil)
                }
                if driver == .yab {
                    hint = "Start Yab and check yab status --json."
                    let status = try await JSON(data: read(["status", "--json"]))
                    let running = status["running"].bool
                    let serving = status["serving"].bool
                    fields["running"] = running.map(JSON.bool) ?? .null
                    fields["serving"] = serving.map(JSON.bool) ?? .null
                    // MCP can connect with serving false. Passive status cannot verify approval.
                    return result(running == true ? nil : hint)
                }
                // Query the driver, not this process: macOS permissions depend on
                // the executable and its launching app. Never request a grant.
                hint = "Check cua-driver permissions status --json."
                let status = try await JSON(data: read(["permissions", "status", "--json"]))
                accessibility = status["accessibility"].bool
                recording = status["screen_recording_capturable"].bool == false ? false : status["screen_recording"].bool
            }
            fields["accessibility"] = accessibility.map(JSON.bool) ?? .null
            fields["screenRecording"] = recording.map(JSON.bool) ?? .null
            if driver == .desktop && fields["stateRootPrivacy"] != .bool(true) { return result("Run agent-desktop status and follow its state_root_privacy instructions before use.") }
            guard accessibility == true else { return result("Check Accessibility permission for \(driver.program) and its launching app.") }
            if visual != "off" && recording != true { return result("Check Screen Recording permission for \(driver.program) and its launching app or use --visual off.") }
            return result()
        } catch {
            try Task.checkCancellation()
            return result(hint)
        }
    }

    private static func permission(_ value: JSON) -> Bool? {
        switch value["state"].string {
        case "granted": true
        case "denied": false
        default: nil
        }
    }

    private static func version(_ value: String?) -> JSON? {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text?.prefixMatch(of: /(?i)(?:(?:agent-browser|cua-driver|yab)\s+)?v?([0-9]{1,8}(?:\.[0-9]{1,8}){1,3})\b/) else { return nil }
        return .string(String(match.1))
    }

    // `agent-browser doctor` launches Chrome and tests the network. Look only
    // for local executables; a miss is unknown, not proof of absence.
    private static func hasBrowser() -> Bool {
        let environment = DriverProcess.environment()
        let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        func executable(_ path: String) -> Bool { (try? DriverProcess.executable(path, environment: environment)) != nil }
        for root in ["/Applications", home.map { "\($0)/Applications" }].compactMap({ $0 }) {
            for app in ["Google Chrome", "Google Chrome Canary", "Chromium", "Brave Browser"] { if executable("\(root)/\(app).app/Contents/MacOS/\(app)") { return true } }
        }
        if ["google-chrome", "google-chrome-stable", "chromium", "chromium-browser"].contains(where: executable) { return true }
        guard let home else { return false }
        let files = FileManager.default
        for (root, prefix, app) in [("\(home)/.cache/puppeteer/chrome", "", "Google Chrome for Testing"), ("\(home)/Library/Caches/ms-playwright", "chromium-", "Chromium")] {
            guard let versions = try? files.contentsOfDirectory(atPath: root) else { continue }
            for version in versions where version.hasPrefix(prefix) {
                let base = "\(root)/\(version)"
                guard let builds = try? files.contentsOfDirectory(atPath: base) else { continue }
                for build in builds where build.hasPrefix("chrome-mac") { if executable("\(base)/\(build)/\(app).app/Contents/MacOS/\(app)") { return true } }
            }
        }
        return false
    }
}
