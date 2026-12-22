import Foundation

actor ChromiumBackend: PageDriver {
    nonisolated var id: String { session.id }
    private let session: Session
    private let origin: String
    private let select: Set<String>
    private var visual = false
    private var links: [String: String] = [:]
    private var closing: Task<Void, Error>?

    private init(session: Session, origin: String, select: [String]) {
        self.session = session
        self.origin = origin
        self.select = Set(select)
    }

    deinit { if closing == nil { Task { [session] in try? await session.close() } } }

    static func open(_ options: Options) async throws -> any Backend { try await open(options, environment: ProcessInfo.processInfo.environment) }

    static func open(_ options: Options, environment: [String: String]) async throws -> any Backend {
        let url = options.url ?? ""
        let origin = try BrowserBackend.origin(url)
        // --allowed-domains interprets commas and wildcards as patterns, not URL characters.
        guard let host = URL(string: origin)?.host(), host.wholeMatch(of: /(?:[a-zA-Z0-9][a-zA-Z0-9.-]*|\[[a-fA-F0-9:]+\])/) != nil, let target = URL(string: url) else {
            throw DecisionError("invalid_arguments", "Invalid agent-browser host")
        }
        try Task.checkCancellation()
        let session = try Session(host: host, environment: environment)
        let driver = ChromiumBackend(session: session, origin: origin, select: options.select)
        do {
            let opened = try await session.batch([["open", target.absoluteString], ["get", "url"]])
            _ = try driver.scoped(opened[1])
            return try BrowserBackend(options, driver: driver)
        } catch {
            try await driver.finish()
            throw error
        }
    }

    func close() async { try? await finish() }

    func finish() async throws {
        if let closing { return try await closing.value }
        // Cleanup must still run if a cancelled request interrupted launch or a command.
        let task = Task { [session] in try await session.close() }
        closing = task
        try await task.value
    }

    private nonisolated func scoped(_ result: [String: JSON]) throws -> String {
        guard let url = result["url"]?.string, try BrowserBackend.origin(url) == origin else { throw DecisionError("backend_error", "agent-browser left the requested origin") }
        return url
    }

    func snapshot() async throws -> Page {
        visual = false
        links.removeAll(keepingCapacity: true)
        let rows = try await session.batch([["get", "url"], ["snapshot"], ["get", "url"]])
        let page = try scoped(rows[0])
        guard try scoped(rows[2]) == page, let tree = rows[1]["snapshot"]?.string else { throw DecisionError("backend_error", "Invalid or stale agent-browser snapshot") }
        var parsed = parseTree(tree)
        try await validateAttributes(&parsed, page: page)
        visual = parsed.visual
        // The shared backend suppresses matching values without treating them as absent.
        return Page(
            url: page, controls: parsed.controls, evidence: Set(parsed.orderedEvidence), orderedEvidence: parsed.orderedEvidence, excludedValues: parsed.excludedValues, sensitive: !parsed.visual)
    }

    // AX labels alone cannot distinguish ordinary inputs from passwords and OTPs.
    private func validateAttributes(_ parsed: inout Tree, page: String) async throws {
        var requests: [[String]] = []
        // Screenshots include background fields. If capture is already forbidden,
        // only actionable fields still need attribute validation.
        let fields = parsed.visual ? parsed.fieldRefs : Set(parsed.controls.lazy.filter { $0.operation == .typeText || $0.operation == .choose }.map(\.ref))
        for ref in fields { for key in ["type", "autocomplete", "name", "id", "placeholder"] { requests.append(["get", "attr", ref, key]) } }
        for control in parsed.controls where control.role == "link" { requests.append(["get", "attr", control.ref, "href"]) }
        guard !requests.isEmpty else { return }
        requests.append(["get", "url"])
        let results = try await session.batch(requests)
        guard try scoped(results[requests.count - 1]) == page else { throw DecisionError("backend_error", "Stale browser page") }
        var excluded = Set<String>()
        var destinations: [String: String] = [:]
        for (request, result) in zip(requests.dropLast(), results) {
            let ref = request[2]
            let key = request[3]
            guard let value = result["value"], value == .null || value.string != nil else { throw DecisionError("backend_error", "Invalid agent-browser attribute") }
            if key == "href" {
                guard let href = value.string, !href.isEmpty, !href.contains("\\"), let target = URL(string: href, relativeTo: URL(string: page))?.absoluteString,
                    (try? BrowserBackend.origin(target)) == origin
                else {
                    excluded.insert(ref)
                    continue
                }
                destinations[ref] = target
            } else if let field = value.string, !field.isEmpty,
                Candidates.sensitiveField(field) || (key == "type" && field.wholeMatch(of: /(?i)text|search/) == nil) || (key == "autocomplete" && field.wholeMatch(of: /(?i)on|off/) == nil)
            {
                parsed.visual = false
                excluded.insert(ref)
            }
        }
        parsed.controls.removeAll { excluded.contains($0.ref) }
        // Bind the exact destination into the private ref, so a changed href invalidates the observation.
        for index in parsed.controls.indices where parsed.controls[index].role == "link" {
            let link = parsed.controls[index]
            guard let target = destinations[link.ref] else { throw DecisionError("backend_error", "Invalid agent-browser link") }
            let ref = "\(link.ref):\(target)"
            links[ref] = target
            parsed.controls[index] = PageControl(ref: ref, role: link.role, name: link.name, operation: .click)
        }
    }

    func act(_ operation: Operation, ref: String, value: String?) async throws {
        let command: [String]
        switch operation {
        case .click: command = links[ref].map { ["open", $0] } ?? ["click", ref]
        case .typeText, .choose:
            guard let value, operation != .choose || select.contains(value) else { throw DecisionError("unsupported", "Invalid agent-browser input") }
            command = operation == .typeText ? ["fill", ref, "--", value] : ["select", ref, "--by", "label", "--", value]
        case .scroll: command = ["scroll", "down", "600"]
        default: throw DecisionError("unsupported", "Unsupported agent-browser action")
        }
        visual = false
        _ = try await session.batch([command])
    }

    func capture() async throws -> Data {
        guard visual else { throw DecisionError("backend_error", "Cannot safely capture this browser page") }
        let file = session.directory.appendingPathComponent("page.png")
        defer { try? FileManager.default.removeItem(at: file) }
        _ = try await session.batch([["screenshot", file.path]])
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), let png = try? Images.png(data) else { throw DecisionError("backend_error", "Invalid agent-browser PNG") }
        return png
    }

    private struct Tree {
        var controls: [PageControl] = []
        var orderedEvidence: [String] = []
        var excludedValues = Set<String>()
        var fieldRefs = Set<String>()
        var visual = true
    }

    // Only independent static text is evidence. Chromium repeats input values as
    // descendants and may include even the hidden options of a collapsed list.
    private func parseTree(_ tree: String) -> Tree {
        var parsed = Tree()
        var modal: Int?
        var outsideModal = false
        var skip: Int?
        var combo: (depth: Int, control: PageControl)?
        let rowPattern = #/([ ]*)- ([A-Za-z0-9_-]+)(.*)/#
        let fieldPattern = #/(?: "((?:[^"\\]|\\.)*)")?(?: \[([^\]]*)\])?(?: hint="(?:[^"\\]|\\.)*")?(?:: (.*))?/#
        for line in tree.split(whereSeparator: \.isNewline) {
            guard let row = line.wholeMatch(of: rowPattern) else { continue }
            let depth = row.1.utf8.count
            if let skipDepth = skip, depth <= skipDepth { skip = nil }
            if let modal, depth <= modal { outsideModal = true }
            let inScope = !outsideModal && skip == nil
            if let depthLimit = combo?.depth, depth <= depthLimit { combo = nil }
            let role = row.2.lowercased()
            // Modal and descendant boundaries restrict actions and evidence, not
            // the pixels in a screenshot or values that could be echoed elsewhere.
            if role.hasPrefix("iframe") || role == "frame" {
                parsed.visual = false
                if inScope { skip = depth }
                continue
            }
            let text = role == "textbox" || role == "searchbox"
            let choice = role == "combobox" || role == "listbox"
            guard inScope || text || choice else { continue }
            if role == "dialog" || role == "alertdialog" {
                parsed.controls.removeAll()
                parsed.orderedEvidence.removeAll()
                modal = depth
                combo = nil
                continue
            }
            let fields = row.3.wholeMatch(of: fieldPattern)
            let name = (fields?.1 ?? "").replacing(#/\\(["\\])/#) { String($0.1) }.trimmingCharacters(in: .whitespacesAndNewlines)
            let attrs = fields?.2 ?? ""
            let disabled = attrs.contains(/(?i)\b(?:disabled|readonly|read-only|protected|secure)\b(?![=]false)/)
            let ref = attrs.firstMatch(of: /(?:^|,\s*)ref=(e[0-9]+)(?:,|$)/).map { "@\($0.1)" }
            if text || choice {
                if let current = fields?.3, !current.isEmpty {
                    parsed.excludedValues.insert(current.trimmingCharacters(in: .whitespacesAndNewlines))
                    if text { parsed.visual = false }
                }
                guard !disabled, !name.isEmpty, let ref, !Candidates.sensitiveField(name) else {
                    parsed.visual = false
                    if inScope { skip = depth }
                    continue
                }
                if parsed.visual { parsed.fieldRefs.insert(ref) }
            }
            guard inScope else { continue }
            if let combo {
                if role == "option", !disabled, !name.isEmpty, select.contains(name) {
                    let control = combo.control
                    parsed.controls.append(PageControl(ref: control.ref, role: control.role, name: control.name, operation: .choose, option: name, current: control.current))
                }
                continue
            }
            if role == "statictext", !name.isEmpty { parsed.orderedEvidence.append(name) }
            if disabled {
                skip = depth
                continue
            }
            let click = role == "button" || role == "link" || role == "tab"
            guard text || choice || click || role == "option" else { continue }
            skip = depth
            guard role != "option", !name.isEmpty, let ref else { continue }
            if click {
                parsed.controls.append(PageControl(ref: ref, role: role, name: name, operation: .click))
            } else {
                let current = String(fields?.3 ?? "")
                if choice {
                    skip = nil
                    combo = (depth, PageControl(ref: ref, role: role, name: name, operation: .choose, current: current))
                } else {
                    parsed.controls.append(PageControl(ref: ref, role: role, name: name, operation: .typeText, current: current))
                }
            }
        }
        if modal == nil { parsed.controls.append(PageControl(ref: "page", role: "page", name: "Scroll down", operation: .scroll)) }
        return parsed
    }

    private struct Session: Sendable {
        let id = "cd-\(UUID().uuidString.lowercased())"
        let directory: URL
        let flags: [String]
        let environment: [String: String]

        init(host: String, environment: [String: String]) throws {
            let files = FileManager.default
            directory = files.temporaryDirectory.appendingPathComponent("computer-decisions-\(UUID().uuidString)", isDirectory: true)
            let config = directory.appendingPathComponent("config.json")
            let downloads = directory.appendingPathComponent("downloads", isDirectory: true)
            let failure = DecisionError("backend_error", "Could not create an isolated agent-browser session")
            do { try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) } catch { throw failure }
            do {
                try files.createDirectory(at: downloads, withIntermediateDirectories: false)
                try Data("{}".utf8).write(to: config, options: .withoutOverwriting)
            } catch {
                try? files.removeItem(at: directory)
                throw failure
            }
            flags = [
                "--json", "--config", config.path, "--session", id, "--pin-tab", "--allowed-domains", host, "--download-path", downloads.path, "--no-auto-connect", "--no-auto-dialog", "--no-webmcp",
            ]
            // DriverProcess adds AGENT_BROWSER_NO_VERSION_CHECK; never pass ambient session or auth variables.
            self.environment = environment.filter { $0.key == "PATH" || $0.key == "HOME" }
        }

        private func run(_ args: [String], input: Data? = nil) async throws -> ProcessResult {
            try await DriverProcess.run("agent-browser", flags + args, input: input, timeoutMs: 35_000, maxBytes: 8 * 1024 * 1024, environment: environment, workingDirectory: directory)
        }

        func close() async throws {
            let failure = DecisionError("backend_error", "Could not close the isolated agent-browser session")
            let result = try? await run(["close"])
            do { try FileManager.default.removeItem(at: directory) } catch { throw failure }
            guard let result, result.status == 0, let response = try? JSON(data: result.stdout), response["success"].bool == true else { throw failure }
        }

        // Never expose text, URLs, or the driver's (potentially page-controlled) errors in argv or diagnostics.
        private static let batchFailure = DecisionError("backend_error", "agent-browser batch failed")

        func batch(_ commands: [[String]]) async throws -> [[String: JSON]] {
            let response: JSON
            do {
                let result = try await run(["batch", "--bail", "--omit-command"], input: JSONEncoder().encode(commands))
                guard result.status == 0 else { throw Self.batchFailure }
                response = try JSON(data: result.stdout)
            } catch is CancellationError { throw CancellationError() } catch { throw Self.batchFailure }
            guard let rows = response.array, rows.count == commands.count else { throw DecisionError("backend_error", "Incomplete agent-browser batch") }
            return try rows.enumerated()
                .map { index, row in
                    guard row["index"].int == index, row["success"].bool == true else { throw DecisionError("backend_error", "agent-browser command failed") }
                    guard let result = row["result"].object else { throw DecisionError("backend_error", "Invalid agent-browser response") }
                    return result
                }
        }
    }
}
