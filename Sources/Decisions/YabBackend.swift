import Foundation

protocol YabSession: Sendable {
    func openYab(_ url: String) async throws -> JSON
    func call(_ name: String, _ arguments: [String: JSON]) async throws -> JSON
    func close() async
}

extension MCPDriver: YabSession {}

actor YabBackend: PageDriver {
    nonisolated let id: String
    private let origin: String
    private let choices: [String]
    private let session: any YabSession

    private init(tab: String, origin: String, choices: [String], session: any YabSession) {
        id = tab
        self.origin = origin
        self.choices = choices
        self.session = session
    }

    static func open(_ options: Options, connect: @Sendable () async throws -> any YabSession = { try await MCPDriver.connect("yab") }) async throws -> any Backend {
        guard options.backend == "yab", options.allowYab else {
            throw DecisionError("invalid_arguments", "--backend yab requires --allow-yab to open a signed-in browser tab", "Obtain explicit consent before opening a Yab tab.")
        }
        guard let url = options.url else { throw DecisionError("invalid_arguments", "Yab requires --url.") }
        let origin = try BrowserBackend.origin(url)
        let session = try await connect()
        var owned: String?
        do {
            let opened = try await session.openYab(url)
            let header = Header(text(opened))
            // A navigation stop may leave a tab behind. A tab mentioned later in a refusal is never ours.
            if let header, header.leading { owned = header.tab }
            try Task.checkCancellation()
            try MCPDriver.checkYabStatus(opened)
            guard let owned else { throw DecisionError("backend_error", "Yab did not open an agent tab.") }
            _ = try pageURL(header, tab: owned, origin: origin)
            let driver = YabBackend(tab: owned, origin: origin, choices: options.select, session: session)
            return try BrowserBackend(options, driver: driver)
        } catch {
            try? await disconnect(session, owned: owned)
            try Task.checkCancellation()
            throw error
        }
    }

    private static func disconnect(_ session: any YabSession, owned: String?) async throws {
        // Do not inherit the caller's cancellation or spend the normal approval
        // timeout waiting for an unresponsive tab. Always tear down the transport.
        try await Task {
            do {
                if let owned {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask { _ = try await session.call("close", ["tab": .string(owned)]) }
                        group.addTask {
                            try await Task.sleep(for: .seconds(2))
                            throw DecisionError("transport_error", "Yab tab close timed out.")
                        }
                        defer { group.cancelAll() }
                        _ = try await group.next()
                    }
                }
            } catch {
                await session.close()
                throw error
            }
            await session.close()
        }
        .value
    }

    func close() async { try? await finish() }

    func finish() async throws { try await Self.disconnect(session, owned: id) }

    private static func text(_ reply: JSON) -> String {
        var body = ""
        for part in reply["content"].array ?? [] where part["type"].string == "text" {
            if !body.isEmpty { body.append("\n") }
            body.append(part["text"].string ?? "")
        }
        return body
    }

    private struct Header {
        let tab: String
        let url: String
        let leading: Bool
        let unique: Bool

        init?(_ body: String) {
            // Delivery details can precede the header on a click. Titles may contain the separator.
            guard let line = body.firstMatch(of: /(?m)^tab:.*$/), let match = line.0.wholeMatch(of: /tab: ([a-zA-Z0-9_-]+) · .* · (\S+)/) else { return nil }
            tab = String(match.1)
            url = String(match.2)
            leading = line.range.lowerBound == body.startIndex
            unique = !body[line.range.upperBound...].contains(/(?m)^tab:/)
        }
    }

    private static func pageURL(_ header: Header?, tab: String, origin: String) throws -> String {
        guard let header, header.unique, header.tab == tab, (try? BrowserBackend.origin(header.url)) == origin else { throw DecisionError("safety_stop", "Yab tab or origin mismatch.") }
        return header.url
    }

    func snapshot() async throws -> Page {
        let body = Self.text(try await session.call("snapshot", ["tab": .string(id), "interactive": .bool(false)]))
        let url = try Self.pageURL(Header(body), tab: id, origin: origin)
        return try parse(body, url: url)
    }

    private static func quoted(_ token: Substring) throws -> String {
        if !token.utf8.contains(where: { $0 == 0x5c || $0 < 0x20 }) { return String(token.dropFirst().dropLast()) }
        guard let value = try? JSONDecoder().decode(String.self, from: Data(token.utf8)) else { throw DecisionError("backend_error", "Invalid Yab quoted label.") }
        return value
    }

    private func parse(_ body: String, url: String) throws -> Page {
        // Dropping frame refs alone would still admit unreferenced foreign evidence and pixels.
        guard !body.contains(/(?im)^[ \t]*(?:f[0-9]+e[0-9]+|(?:e[0-9]+ )?i?frame)\b/) else { throw DecisionError("safety_stop", "Yab frame outside page scope.") }
        var controls: [PageControl] = []
        var orderedEvidence: [String] = []
        var excludedValues = Set<String>()
        // Pixels include disabled fields, unreferenced nodes and both sides of a modal.
        var sensitive =
            Candidates.sensitiveField(body) || body.contains(/(?i)\b(?:secure|protected)\b/)
            || body.contains(/(?im)^[ \t]*(?:e[0-9]+ )?(?:textbox|searchbox|textarea|spinbutton)\b[^\r\n]*\bvalue=(?!"")/)
        var dialogDepth: Int?
        var inside = true
        for raw in body.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            let line = raw.drop(while: \.isWhitespace)
            guard !line.isEmpty else { continue }
            let depth = raw[..<line.startIndex].utf8.count
            if line.prefixMatch(of: /(?:e[0-9]+ )?(?:alert)?dialog\b/) != nil {
                guard dialogDepth == nil else { throw DecisionError("safety_stop", "Ambiguous Yab dialogs.") }
                dialogDepth = depth
                controls.removeAll(keepingCapacity: true)
                orderedEvidence.removeAll(keepingCapacity: true)
                continue
            }
            if let dialogDepth, depth <= dialogDepth { inside = false }
            guard let node = line.wholeMatch(of: /(?:(e[0-9]+) )?([a-z]+)(?: ("(?:[^"\\]|\\.)*"))?(?= |$)(.*)/) else { continue }
            let value = node.4.firstMatch(of: /[ \t]value=("(?:[^"\\]|\\.)*")(?=[ \t]|$)/)
            let current = try value.map { try Self.quoted($0.1) }
            if let current, !current.isEmpty { excludedValues.insert(current) }
            guard let label = node.3 else { continue }
            let name = try Self.quoted(label)
            let sensitiveName = Candidates.sensitiveField(name)
            if sensitiveName { sensitive = true }
            guard inside, name.contains(where: { !$0.isWhitespace }) else { continue }
            let role = String(node.2)
            if role == "text" || role == "heading" {
                if !node.4.contains(/(?i)\b(?:hidden|protected|secure)\b/) { orderedEvidence.append(name) }
                continue
            }
            guard let reference = node.1 else { continue }
            let ref = String(reference)
            let flags = value.map { String(node.4[..<$0.range.lowerBound]) + String(node.4[$0.range.upperBound...]) } ?? String(node.4)
            guard !flags.contains(/(?i)\b(?:disabled|readonly|read-only|hidden|protected|secure)\b/) else { continue }
            switch role {
            case "button", "link", "tab": controls.append(PageControl(ref: ref, role: role, name: name, operation: .click))
            case "textbox", "searchbox", "combobox":
                guard !sensitiveName, !Candidates.sensitiveField(flags) else { continue }
                if role == "combobox" {
                    for option in choices { controls.append(PageControl(ref: ref, role: role, name: name, operation: .choose, option: option, current: current)) }
                } else {
                    controls.append(PageControl(ref: ref, role: role, name: name, operation: .typeText, current: current))
                }
            default: continue
            }
        }
        if dialogDepth == nil { controls.append(PageControl(ref: "page", role: "scrollarea", name: "Page", operation: .scroll)) }
        return Page(url: url, controls: controls, evidence: Set(orderedEvidence), orderedEvidence: orderedEvidence, excludedValues: excludedValues, sensitive: sensitive)
    }

    func act(_ operation: Operation, ref: String, value: String?) async throws {
        let reply: JSON
        switch (operation, value) {
        case (.click, nil): reply = try await session.call("click", ["tab": .string(id), "ref": .string(ref)])
        case (.typeText, let text?): reply = try await session.call("type", ["tab": .string(id), "ref": .string(ref), "text": .string(text), "submit": .bool(false)])
        case (.choose, let option?) where choices.contains(option): reply = try await session.call("choose", ["tab": .string(id), "ref": .string(ref), "value": .string(option)])
        case (.scroll, nil): reply = try await session.call("scroll", ["tab": .string(id), "dy": .int(600)])
        default: throw DecisionError("unsupported", "Unsupported Yab action.")
        }
        _ = try Self.pageURL(Header(Self.text(reply)), tab: id, origin: origin)
    }

    func capture() async throws -> Data {
        let reply = try await session.call("screenshot", ["tab": .string(id)])
        let invalid = DecisionError("backend_error", "Invalid Yab screenshot.", "Use --visual off.")
        var image: JSON?
        for part in reply["content"].array ?? [] where part["type"].string == "image" {
            guard image == nil else { throw invalid }
            image = part
        }
        guard let image, let mime = image["mimeType"].string, let data = image["data"].string, data.utf8.count <= (16 * 1024 * 1024 + 2) / 3 * 4, let bytes = Data(base64Encoded: data) else {
            throw invalid
        }
        return try Images.png(bytes, mime: mime)
    }
}
