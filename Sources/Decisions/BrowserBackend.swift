import CryptoKit
import Foundation

protocol PageDriver: Sendable {
    var id: String { get }
    func snapshot() async throws -> Page
    func act(_ operation: Operation, ref: String, value: String?) async throws
    func capture() async throws -> Data
    func close() async
    func finish() async throws
}

extension PageDriver { func finish() async throws { await close() } }

struct Page: Sendable, Equatable {
    let url: String
    let controls: [PageControl]
    // Independent static labels in the active page or dialog, before value suppression.
    let evidence: Set<String>
    // Revalidation must detect reordered or repeated labels even when the set is unchanged.
    private let orderedEvidence: [String]
    fileprivate let excludedValues: Set<String>
    // Screenshot eligibility covers the whole page, including content outside a modal.
    fileprivate let sensitive: Bool

    init(url: String, controls: [PageControl], evidence: Set<String>, orderedEvidence: [String] = [], excludedValues: Set<String> = [], sensitive: Bool = false) {
        self.url = url
        self.controls = controls
        self.evidence = evidence
        self.orderedEvidence = orderedEvidence
        self.excludedValues = excludedValues
        self.sensitive = sensitive
    }
}

struct PageControl: Sendable, Equatable {
    let ref: String
    let role: String
    let name: String
    let operation: Operation
    let option: String?
    // Local readback for delivery proof, not a state or label for the model.
    let current: String?

    init(ref: String, role: String, name: String, operation: Operation, option: String? = nil, current: String? = nil) {
        self.ref = ref
        self.role = role
        self.name = name
        self.operation = operation
        self.option = option
        self.current = current
    }

    // Only distinct options on the same select may share a driver ref. Apply
    // this rule to readback too: an ambiguous field cannot prove delivery.
    func binding(in page: Page) -> PageControl? {
        var match: PageControl?
        for candidate in page.controls where candidate.ref == ref {
            guard candidate.role == role, candidate.name == name, candidate.operation == operation else { return nil }
            if operation == .choose, candidate.option != option { continue }
            guard candidate.option == option, match == nil else { return nil }
            match = candidate
        }
        return match
    }

    var sensitive: Bool {
        if role.contains(/(?i)secure|protected|hidden/) || Candidates.sensitiveField(role) { return true }
        return (operation == .typeText || operation == .choose) && (Candidates.sensitiveField(name) || option.map(Candidates.sensitiveField) == true)
    }
}

actor BrowserBackend: Backend {
    private struct Snapshot {
        let observation: Observation
        let page: Page
        // Public one-based refs index only offered controls. Driver refs, including
        // private link destinations, stay in the corresponding original page.
        let indices: [Int]

        func target(_ action: Action) throws -> PageControl {
            guard let control = action.control, let ref = Int(control.ref), ref > 0, ref <= indices.count, observation.controls[ref - 1] == control, control.actions.contains(action.operation) else {
                throw BrowserBackend.staleAction
            }
            let target = page.controls[indices[ref - 1]]
            guard target.binding(in: page) != nil else { throw DecisionError("backend_error", "Ambiguous browser control.") }
            return target
        }
    }

    private static let staleAction = DecisionError("backend_error", "Stale or unsupported browser action.")
    private let app: String
    private let id: String
    private let origin: String
    private let driver: any PageDriver
    private let choices: Set<String>
    private var active: Snapshot?
    private var inputs: [String] = []
    private var closed = false
    private var busy = false

    init(_ options: Options, driver: any PageDriver) throws {
        origin = try Self.origin(options.url ?? "")
        app = options.backend
        id = driver.id
        guard !Self.blank(app), !Self.blank(id) else { throw DecisionError("backend_error", "Missing browser identity.") }
        self.driver = driver
        choices = Set(options.select)
    }

    static func origin(_ url: String) throws -> String {
        // Reject ambiguous authorities before Foundation has a chance to escape
        // malformed input. Never put a path, credentials or query in the error.
        guard let authority = url.firstMatch(of: #/^(?i:https?)://([^/?#@\s\\]+)(?:[/?#]|$)/#)?.1, !url.utf8.contains(where: { $0 < 32 || $0 == 127 }), let parsed = URL(string: url),
            let scheme = parsed.scheme?.lowercased(), parsed.user() == nil, parsed.password() == nil, let host = parsed.host(percentEncoded: true)?.lowercased(),
            host.wholeMatch(of: /(?:[a-z0-9._-]+|\[[a-f0-9:.]+\])/) != nil, parsed.port != nil || !authority.contains(":") || authority.hasSuffix("]"), (0...65535).contains(parsed.port ?? 0)
        else { throw DecisionError("backend_error", "Browser requires an HTTP(S) URL without credentials.") }
        let base = "\(scheme)://\(host)"
        guard let port = parsed.port, port != (scheme == "https" ? 443 : 80) else { return base }
        return "\(base):\(port)"
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func blank(_ text: String) -> Bool { trimmed(text).isEmpty }

    private static func digest(_ text: some StringProtocol) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }

    private static func destinationDigest(_ control: PageControl) -> String? {
        // Link refs contain a volatile driver ID followed by ":" and the exact destination.
        guard control.role == "link", let separator = control.ref.firstIndex(of: ":") else { return nil }
        let destination = control.ref[control.ref.index(after: separator)...]
        return destination.isEmpty ? nil : digest(destination)
    }

    private func checkScope() throws {
        try Task.checkCancellation()
        guard !closed, driver.id == id else { throw DecisionError("backend_error", "Browser page scope mismatch.") }
    }

    // Actor methods can reenter while a driver call is suspended. Never allow a
    // second read to replace the driver's bindings in the middle of dispatch.
    private func begin() throws {
        try checkScope()
        guard !busy else { throw DecisionError("backend_error", "Browser operation already in progress.") }
        busy = true
    }

    private func read() async throws -> Page {
        try checkScope()
        let page = try await driver.snapshot()
        try checkScope()
        guard try Self.origin(page.url) == origin else { throw DecisionError("backend_error", "Browser left the requested origin.") }
        return page
    }

    private func readUntil(_ expected: String?) async throws -> Page {
        let deadline = ContinuousClock.now + .milliseconds(1200)
        var page = try await read()
        if let expected, !Self.blank(expected), !inputs.contains(expected) {
            for delay in [50, 100, 200, 400] {
                if page.evidence.contains(expected) || ContinuousClock.now + .milliseconds(delay) >= deadline { break }
                try await Task.sleep(for: .milliseconds(delay))
                page = try await read()
            }
        }
        return page
    }

    private func revalidate(_ page: Page) async throws { guard try await read() == page else { throw DecisionError("backend_error", "Stale browser snapshot.") } }

    func observe(root: String?, expected: String?) async throws -> Observation {
        try begin()
        defer { busy = false }
        active = nil
        guard root == nil else { throw DecisionError("unsupported", "Browser pages do not support roots.") }
        let page = try await readUntil(expected)
        var excluded = Set(page.excludedValues.lazy.map(Self.trimmed))
        excluded.formUnion(inputs.lazy.map(Self.trimmed))
        excluded.formUnion(page.controls.lazy.compactMap(\.current).map(Self.trimmed))
        let redactor = CandidateRedactor(Array(excluded))
        var controls: [Control] = []
        var indices: [Int] = []
        for (index, source) in page.controls.enumerated() {
            let name = Self.trimmed(source.name)
            guard !Self.blank(source.ref), !Self.blank(source.role), !name.isEmpty, !source.sensitive, !excluded.contains(name) else { continue }
            var label = source.name
            switch source.operation {
            case .click, .typeText, .scroll: break
            case .choose:
                guard let option = source.option, !Self.blank(option), choices.contains(option) else { continue }
                label += ": \(option)"
            default: continue
            }
            let original = Control(ref: String(controls.count + 1), role: source.role, name: label, actions: [source.operation])
            let destructive = Safety.destructive(original)
            controls.append(
                Control(ref: original.ref, role: original.role, name: redactor(label), actions: original.actions, destructiveHint: destructive, destinationDigest: Self.destinationDigest(source)))
            indices.append(index)
        }
        var evidence = page.evidence
        var ambiguous = Set<String>()
        for text in page.evidence {
            let trimmed = Self.trimmed(text)
            if trimmed.isEmpty || excluded.contains(trimmed) {
                evidence.remove(text)
                // A withheld label cannot prove presence or establish a baseline of absence.
                if !trimmed.isEmpty { ambiguous.insert(text) }
            }
        }
        let observation = Observation(
            app: app, windowID: id, window: origin, surface: "page", controls: controls, evidence: evidence, pageIdentity: Self.digest(page.url), ambiguousEvidence: ambiguous)
        active = Snapshot(observation: observation, page: page, indices: indices)
        return observation
    }

    func execute(_ action: Action) async throws -> Delivery {
        try begin()
        defer { busy = false }
        let snapshot = active
        active = nil
        guard let snapshot, snapshot.observation.id == action.observationID else { throw Self.staleAction }
        if action.operation == .wait, action.control == nil, action.text == nil {
            try await Task.sleep(for: .milliseconds(100))
            _ = try await read()
            return .unverified
        }
        let target = try snapshot.target(action)
        if action.operation == .typeText {
            guard let value = action.text, !value.utf8.contains(where: { $0 < 32 || $0 == 127 }), value.isEmpty || !Self.blank(value) else { return .notDelivered }
        } else if action.text != nil {
            return .notDelivered
        }
        let input = action.operation == .choose ? target.option : action.text
        try await revalidate(snapshot.page)
        if let text = action.text, !text.isEmpty, !inputs.contains(text) { inputs.append(text) }
        try await action.checkDispatch()
        try checkScope()
        try await driver.act(action.operation, ref: target.ref, value: input)
        let after = try await read()
        switch action.operation {
        case .click:
            // Ref churn, a receipt or changes elsewhere do not prove this click.
            let stillPresent = after.controls.contains { $0.role == target.role && $0.name == target.name && $0.operation == .click }
            return after.url != snapshot.page.url || !stillPresent ? .verified : .unverified
        case .typeText, .choose:
            guard let previous = target.current, let input, previous != input, target.binding(in: after)?.current == input else { return .unverified }
            return .verified
        default:
            // A snapshot without a viewport offset cannot prove a scroll.
            return .unverified
        }
    }

    func capture(_ observation: Observation) async throws -> Data {
        try begin()
        defer { busy = false }
        guard let snapshot = active, snapshot.observation.id == observation.id, inputs.isEmpty else { throw DecisionError("backend_error", "No current browser page screenshot.") }
        active = nil
        guard !snapshot.page.sensitive, !snapshot.page.controls.contains(where: { $0.sensitive || ($0.operation == .typeText && $0.current?.isEmpty == false) }) else {
            throw DecisionError("safety_stop", "Cannot safely capture a sensitive browser page.")
        }
        try await revalidate(snapshot.page)
        let image = try await driver.capture()
        try await revalidate(snapshot.page)
        active = snapshot
        return image
    }

    func close() async { try? await finish() }

    func finish() async throws {
        guard !closed else { return }
        closed = true
        active = nil
        inputs.removeAll()
        try await driver.finish()
    }
}
