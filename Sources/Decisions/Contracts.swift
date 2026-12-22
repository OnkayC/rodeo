import Foundation

// These fields can be shown to the caller. Never include raw driver or model output.
struct DecisionError: Error, Sendable {
    let code: String
    let message: String
    let hint: String

    init(_ code: String, _ message: String, _ hint: String = "Inspect the target for changes and run computer-decisions doctor before retrying.") {
        self.code = code
        self.message = message
        self.hint = hint
    }
}

enum Operation: String, Sendable, CaseIterable, Codable {
    case click = "CLICK"
    case typeText = "TYPE_TEXT"
    case check = "CHECK"
    case uncheck = "UNCHECK"
    case expand = "EXPAND"
    case collapse = "COLLAPSE"
    case scroll = "SCROLL"
    case choose = "CHOOSE"
    case drill = "DRILL"
    case widen = "WIDEN"
    case wait = "WAIT"
}

struct Control: Sendable, Equatable {
    let ref: String
    let role: String
    let name: String
    let actions: Set<Operation>
    let states: Set<String>
    let description: String?
    let path: [String]
    // Local safety and identity checks only; never include these in model input or logs.
    let destructiveHint: Bool
    let destinationDigest: String?

    init(
        ref: String, role: String, name: String, actions: Set<Operation>, states: Set<String> = [], description: String? = nil, path: [String] = [], destructiveHint: Bool = false,
        destinationDigest: String? = nil
    ) {
        self.ref = ref
        self.role = role
        self.name = name
        self.actions = actions
        self.states = states
        self.description = description
        self.path = path
        self.destructiveHint = destructiveHint
        self.destinationDigest = destinationDigest
    }
}

struct Observation: Sendable {
    let id = UUID()
    let app: String
    let windowID: String
    let window: String
    let surface: String
    let controls: [Control]
    // An incomplete read cannot prove absence; only a complete read may report an empty set.
    let evidence: Set<String>?
    let truncated: Bool
    let pageIdentity: String?
    let root: String?
    // Suppressed text can block a claim of absence, never establish presence.
    let ambiguousEvidence: Set<String>

    init(
        app: String, windowID: String, window: String, surface: String, controls: [Control], evidence: Set<String>? = nil, truncated: Bool = false, pageIdentity: String? = nil, root: String? = nil,
        ambiguousEvidence: Set<String> = []
    ) {
        self.app = app
        self.windowID = windowID
        self.window = window
        self.surface = surface
        self.controls = controls
        self.evidence = evidence
        self.truncated = truncated
        self.pageIdentity = pageIdentity
        self.root = root
        self.ambiguousEvidence = ambiguousEvidence
    }
}

// Constructed locally from a selected candidate, never decoded from the model response.
struct Action: Sendable {
    let operation: Operation
    let control: Control?
    let text: String?
    let observationID: UUID
    let budget: Budget?

    init(operation: Operation, control: Control?, text: String? = nil, observationID: UUID, budget: Budget? = nil) {
        self.operation = operation
        self.control = control
        self.text = text
        self.observationID = observationID
        self.budget = budget
    }

    // Call after preflight, immediately before dispatching to the driver.
    func checkDispatch() async throws {
        try await budget?.check()
        try Task.checkCancellation()
    }
}

enum Delivery: String, Sendable {
    case verified = "delivered_verified"
    case unverified = "delivered_unverified"
    case notDelivered = "not_delivered"
    case uncertain = "unknown"
}

protocol Backend: Sendable {
    func observe(root: String?, expected: String?) async throws -> Observation
    func execute(_ action: Action) async throws -> Delivery
    func capture(_ observation: Observation) async throws -> Data
    func close() async
    func finish() async throws
}

extension Backend { func finish() async throws { await close() } }
