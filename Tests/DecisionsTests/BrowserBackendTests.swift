import Foundation
import Synchronization
import Testing

@testable import Decisions

private struct PageAction: Equatable, Sendable {
    let operation: Decisions.Operation
    let ref: String
    let value: String?
}

private actor BrowserFixture: PageDriver {
    nonisolated let identity = Mutex("tab-1")
    nonisolated var id: String { identity.withLock { $0 } }
    private var page: Page
    private var afterAction: Page?
    private var afterCapture: Page?
    private var afterSnapshot: Page?
    private var nextRead: (@Sendable () -> Void)?
    private var refusal: DecisionError?
    private let finishError: DecisionError?
    private(set) var actions: [PageAction] = []
    private(set) var captures = 0
    private(set) var closes = 0

    init(_ page: Page, finishError: DecisionError? = nil) {
        self.page = page
        self.finishError = finishError
    }

    func display(_ page: Page, followedBy next: Page? = nil) {
        self.page = page
        afterSnapshot = next
    }

    func onAction(_ page: Page) { afterAction = page }
    func onCapture(_ page: Page) { afterCapture = page }
    func onNextSnapshot(_ action: @escaping @Sendable () -> Void) { nextRead = action }
    func refuse(_ error: DecisionError) { refusal = error }

    func snapshot() -> Page {
        nextRead?()
        nextRead = nil
        let result = page
        if let afterSnapshot {
            page = afterSnapshot
            self.afterSnapshot = nil
        }
        return result
    }

    func act(_ operation: Decisions.Operation, ref: String, value: String?) throws {
        actions.append(PageAction(operation: operation, ref: ref, value: value))
        if let refusal { throw refusal }
        if let afterAction { page = afterAction }
    }

    func capture() -> Data {
        captures += 1
        if let afterCapture { page = afterCapture }
        return Data([1, 2, 3])
    }

    func close() { closes += 1 }

    func finish() async throws {
        close()
        if let finishError { throw finishError }
    }
}

struct BrowserBackendTests {
    private let url = "https://example.org/path?session=private-marker#fragment"
    private let next = PageControl(ref: "e1", role: "button", name: "Next", operation: .click)

    private func field(_ current: String? = "old input", ref: String = "e2", name: String = "Search", role: String = "textbox") -> PageControl {
        PageControl(ref: ref, role: role, name: name, operation: .typeText, current: current)
    }

    private func page(_ controls: [PageControl]? = nil, url: String? = nil, evidence: Set<String> = ["Catalog"]) -> Page {
        Page(url: url ?? self.url, controls: controls ?? [next], evidence: evidence)
    }

    private var browserOptions: Options {
        var options = Options()
        options.backend = "agent-browser"
        options.url = url
        return options
    }

    private func fixture(_ initial: Page? = nil, select: [String] = []) throws -> (BrowserBackend, BrowserFixture) {
        var options = browserOptions
        options.select = select
        let driver = BrowserFixture(initial ?? page())
        return (try BrowserBackend(options, driver: driver), driver)
    }

    private func proposal(_ operation: Decisions.Operation) -> JSON {
        func choice(_ id: String) -> JSON { .object(["choice": .string(id), "confidence": .int(1), "probabilities": .object([id: .int(1)])]) }
        return .object(["operation": choice(operation.rawValue), operation.rawValue.lowercased() + "_target": choice("1")])
    }

    private let lowRisk = JSON.object(["destructive": .object(["type": .string("noul"), "noul": .int(0)])])

    private func reject<T>(_ reason: String, sourceLocation: SourceLocation = #_sourceLocation, _ operation: () async throws -> T) async throws {
        do {
            _ = try await operation()
            Issue.record("Expected rejection: \(reason)", sourceLocation: sourceLocation)
        } catch let error as DecisionError {
            #expect(error.message.contains(reason), sourceLocation: sourceLocation)
            #expect(!(error.message + error.hint).contains("private-marker"), sourceLocation: sourceLocation)
        }
    }

    @Test func privatePageStateNeverBecomesAControlOrReceipt() async throws {
        let controls = [
            next, field(), field(name: "One-time passcode"), field(name: "Account", role: "password"), field(name: "old input"), field(name: "account_otp_code"), field(name: "cc-number"),
            field(role: "hidden"), PageControl(ref: "e3", role: "combobox", name: "Recovery code", operation: .choose, option: "Code A"),
            PageControl(ref: "e4", role: "button", name: "old input", operation: .click), PageControl(ref: "e5", role: "button", name: "Unexpected", operation: .drill),
            PageControl(ref: " ", role: "link", name: "Missing ref", operation: .click),
        ]
        let (backend, driver) = try fixture(page(controls, evidence: ["Catalog", "old input", " "]), select: ["Code A"])
        let seen = try await backend.observe(root: nil, expected: nil)
        #expect(seen.app == "agent-browser")
        #expect(seen.windowID == "tab-1")
        #expect(seen.surface == "page")
        #expect(seen.window == "https://example.org")
        #expect(seen.controls == [Control(ref: "1", role: "button", name: "Next", actions: [.click]), Control(ref: "2", role: "textbox", name: "Search", actions: [.typeText])])
        #expect(seen.evidence == ["Catalog"])
        let identity = try #require(seen.pageIdentity)
        #expect(identity.wholeMatch(of: /[a-f0-9]{64}/) != nil)
        await driver.display(page(url: "https://example.org/path?session=other#fragment"))
        let changed = try await backend.observe(root: nil, expected: nil)
        #expect(changed.pageIdentity != identity)
    }

    @Test func excludedAndVisibleFieldsMaskEmbeddedEchoesWithoutProvingAnUnchangedReceipt() async throws {
        let echo = PageControl(ref: "e3", role: "button", name: "Review 483275 for oak", operation: .click)
        let initial = Page(url: url, controls: [field("oak"), echo], evidence: ["483275", "Catalog"], excludedValues: [" 483275 "])
        let (backend, driver) = try fixture(initial)
        let before = try await backend.observe(root: nil, expected: nil)
        #expect(before.controls.map(\.name) == ["Search", "Review [redacted] for [redacted]"])
        #expect(before.evidence == ["Catalog"])
        await driver.display(page(evidence: ["483275", "Catalog", "Updated"]))
        let after = try await backend.observe(root: nil, expected: nil)
        #expect(after.evidence?.contains("483275") == true)
        #expect(!Safety.transition(before, after, expected: "483275"))
        #expect(Safety.transition(before, after, expected: "Updated"))
    }

    @Test func linkApprovalSurvivesRefChurnButNotADifferentDestination() async throws {
        var options = browserOptions
        options.goal = "Delete the selected record"
        func approval(_ ref: String, record: String) async throws -> String {
            let href = "https://example.org/delete?record=private-record-\(record)"
            let link = PageControl(ref: "\(ref):\(href)", role: "link", name: "Delete", operation: .click)
            let (backend, _) = try fixture(page([link]))
            let seen = try await backend.observe(root: nil, expected: nil)
            let candidates = Candidates(seen, goal: options.goal, hasText: false, rooted: false)
            let selection = try candidates.decide(.object(["answers": proposal(.click)]), minimum: options.minConfidence)
            for payload in [candidates.request(history: []), candidates.risk(selection)] {
                let wire = try payload.encoded()
                #expect(!String(decoding: wire, as: UTF8.self).contains("private-record"))
            }
            return try #require(Safety.approval(options, observation: seen, selection: selection, history: []))
        }

        let issued = try await approval("@e1", record: "1")
        #expect(try await approval("@e9", record: "1") == issued)
        #expect(try await approval("@e1", record: "2") != issued)
    }

    @Test func scopeIncludesProtocolHostPortCredentialsAndOwnedTab() async throws {
        #expect(try BrowserBackend.origin("HTTPS://EXAMPLE.org:443/a?q=b#c") == "https://example.org")
        #expect(try BrowserBackend.origin("http://localhost:80/") == "http://localhost")
        #expect(try BrowserBackend.origin("http://127.0.0.1:49964/") == "http://127.0.0.1:49964")
        for invalid in ["file:///tmp/page", "blob:https://example.org/id", "https://user:private-marker@example.org/", "https://@example.org", "https://example.org:65536/"] {
            try await reject("HTTP(S)") { try BrowserBackend.origin(invalid) }
        }
        let (backend, driver) = try fixture()
        try await reject("roots") { try await backend.observe(root: "element", expected: nil) }
        for redirect in ["http://example.org/", "https://example.org:8443/", "https://example.org.other/"] {
            await driver.display(page(url: redirect))
            try await reject("origin") { try await backend.observe(root: nil, expected: nil) }
        }
        await driver.display(page(url: "https://private-marker@example.org/"))
        try await reject("credentials") { try await backend.observe(root: nil, expected: nil) }
        await driver.display(page())
        let seen = try await backend.observe(root: nil, expected: nil)
        driver.identity.withLock { $0 = "another" }
        try await reject("scope") { try await backend.execute(Action(operation: .click, control: seen.controls.first, observationID: seen.id)) }
        #expect(await driver.actions.isEmpty)
    }

    @Test func refsRequireTheCurrentObservationExactOfferedControlAndOperation() async throws {
        let (backend, driver) = try fixture()
        let (other, _) = try fixture()
        let old = try await backend.observe(root: nil, expected: nil)
        let foreign = try await other.observe(root: nil, expected: nil)
        for stale in [old, foreign] {
            _ = try await backend.observe(root: nil, expected: nil)
            try await reject("Stale") { try await backend.execute(Action(operation: .click, control: stale.controls.first, observationID: stale.id)) }
        }
        let seen = try await backend.observe(root: nil, expected: nil)
        let forged = Control(ref: "1", role: "button", name: "Submit", actions: [.click])
        try await reject("Stale") { try await backend.execute(Action(operation: .click, control: forged, observationID: seen.id)) }
        let fresh = try await backend.observe(root: nil, expected: nil)
        try await reject("unsupported") { try await backend.execute(Action(operation: .typeText, control: fresh.controls.first, text: "x", observationID: fresh.id)) }
        await driver.display(page([next, field(ref: "e1", name: "Password")]))
        let ambiguous = try await backend.observe(root: nil, expected: nil)
        try await reject("Ambiguous") { try await backend.execute(Action(operation: .click, control: ambiguous.controls.first, observationID: ambiguous.id)) }
        #expect(await driver.actions.isEmpty)
    }

    @Test func dispatchRequiresFreshPageIncludingPrivateValuesAndChecksNavigationAgain() async throws {
        let before = page([next, field()])
        let (backend, driver) = try fixture(before)
        for changed in [
            page(before.controls, url: "https://example.org/another"), page([next, field("updated")]), page([PageControl(ref: "e1", role: "button", name: "Submit", operation: .click), field()]),
            page([PageControl(ref: "e1", role: "button", name: "Next", operation: .scroll), field()]), page(before.controls, evidence: ["Already submitted"]),
        ] {
            await driver.display(before)
            let seen = try await backend.observe(root: nil, expected: nil)
            await driver.display(changed)
            try await reject("Stale") { try await backend.execute(Action(operation: .click, control: seen.controls.first, observationID: seen.id)) }
        }
        #expect(await driver.actions.isEmpty)
        await driver.display(before)
        await driver.onAction(page(url: "https://elsewhere.example/"))
        let seen = try await backend.observe(root: nil, expected: nil)
        let click = Action(operation: .click, control: seen.controls.first, observationID: seen.id)
        try await reject("origin") { try await backend.execute(click) }
        try await reject("Stale") { try await backend.execute(click) }
        #expect(await driver.actions == [PageAction(operation: .click, ref: "e1", value: nil)])
    }

    @Test func deadlineReachedDuringBrowserRevalidationPreventsDispatch() async throws {
        var options = browserOptions
        options.goal = "Go to the next page"
        let (backend, driver) = try fixture()
        let seen = try await backend.observe(root: nil, expected: nil)
        let now = Mutex(ContinuousClock.now)
        let budget = Budget(options, now: { now.withLock { $0 } })
        let timeout = Duration.milliseconds(options.timeoutMs)
        await driver.onNextSnapshot { now.withLock { $0 = $0.advanced(by: timeout) } }
        let client = RunnerTests.Script([proposal(.click), lowRisk])
        let error = try await #require(throws: DecisionError.self) { try await Runner.run(options, backend: backend, client: client, budget: budget, initial: seen, initialImage: nil) { _ in } }
        #expect(error.code == "time_limit")
        #expect(await driver.actions.isEmpty)
    }

    @Test func clickProofIgnoresRefChurnUnrelatedChangesAndReceipts() async throws {
        let (backend, driver) = try fixture()
        let changedRef = PageControl(ref: "e5", role: "button", name: "Next", operation: .click)
        await driver.onAction(page([changedRef, field()], evidence: ["Order accepted"]))
        let seen = try await backend.observe(root: nil, expected: nil)
        let first = try await backend.execute(Action(operation: .click, control: seen.controls.first, observationID: seen.id))
        #expect(first == .unverified)
        let after = try await backend.observe(root: nil, expected: "Order accepted")
        #expect(after.evidence == ["Order accepted"])
        await driver.onAction(page(url: "https://example.org/next"))
        let navigation = try await backend.execute(Action(operation: .click, control: after.controls.first, observationID: after.id))
        #expect(navigation == .verified)
        let last = try await backend.observe(root: nil, expected: nil)
        await driver.onAction(page([], url: "https://example.org/next"))
        let removal = try await backend.execute(Action(operation: .click, control: last.controls.first, observationID: last.id))
        #expect(removal == .verified)
    }

    @Test func chooseBindsTheAllowedOptionAndRequiresChangedReadback() async throws {
        func choices(_ current: String) -> Page { page(["Oak", "Birch", "Pine"].map { PageControl(ref: "e3", role: "combobox", name: "Material", operation: .choose, option: $0, current: current) }) }
        let (backend, driver) = try fixture(choices("All"), select: ["Oak", "Birch"])
        let seen = try await backend.observe(root: nil, expected: nil)
        #expect(seen.controls.map(\.name) == ["Material: Oak", "Material: Birch"])
        let invalid = try await backend.execute(Action(operation: .choose, control: seen.controls.first, text: "Pine", observationID: seen.id))
        #expect(invalid == .notDelivered)
        await driver.onAction(choices("Birch"))
        let fresh = try await backend.observe(root: nil, expected: nil)
        let result = try await backend.execute(Action(operation: .choose, control: fresh.controls.last, observationID: fresh.id))
        #expect(result == .verified)
        #expect(await driver.actions == [PageAction(operation: .choose, ref: "e3", value: "Birch")])
        let after = try await backend.observe(root: nil, expected: nil)
        #expect(after.evidence == ["Catalog"])
        let unchanged = try await backend.execute(Action(operation: .choose, control: after.controls.last, observationID: after.id))
        #expect(unchanged == .unverified)
    }

    @Test func typedValuesAreLocalProofNeverScreenshotLabelsOrExactReceipts() async throws {
        let (backend, driver) = try fixture(page([field()]))
        let unsafe = try await backend.observe(root: nil, expected: nil)
        let rejected = try await backend.execute(Action(operation: .typeText, control: unsafe.controls.first, text: "ok\n", observationID: unsafe.id))
        #expect(rejected == .notDelivered)
        let repeatInput = PageControl(ref: "e1", role: "button", name: "Repeat oak", operation: .click)
        await driver.onAction(page([field("oak"), repeatInput], evidence: ["oak", "Found oak"]))
        let seen = try await backend.observe(root: nil, expected: nil)
        let delivery = try await backend.execute(Action(operation: .typeText, control: seen.controls.first, text: "oak", observationID: seen.id))
        #expect(delivery == .verified)
        #expect(await driver.actions == [PageAction(operation: .typeText, ref: "e2", value: "oak")])
        let after = try await backend.observe(root: nil, expected: "oak")
        #expect(after.controls.map(\.name) == ["Search", "Repeat [redacted]"])
        #expect(after.evidence == ["Found oak"])
        await driver.display(page([], evidence: ["oak"]))
        let submitted = try await backend.observe(root: nil, expected: nil)
        #expect(submitted.evidence == [])
        try await reject("screenshot") { try await backend.capture(submitted) }
        #expect(await driver.captures == 0)
    }

    @Test func maskingPrivateInputCannotMakeDeleteAccountSafeToClick() async throws {
        var options = browserOptions
        options.goal = "Search for the supplied term and open the result"
        options.text = ["Delete"]
        options.maxSteps = 2
        let (backend, driver) = try fixture(page([field()]))
        let delete = PageControl(ref: "e3", role: "button", name: "Delete account", operation: .click)
        await driver.onAction(page([field("Delete"), delete]))
        let seen = try await backend.observe(root: nil, expected: nil)
        let client = RunnerTests.Script([proposal(.typeText), lowRisk, proposal(.click), lowRisk])
        let result = try await Runner.run(options, backend: backend, client: client, budget: Budget(options), initial: seen, initialImage: nil) { _ in }
        #expect(await driver.actions == [PageAction(operation: .typeText, ref: "e2", value: "Delete")])
        let stop = try #require(result["stop"]?.string)
        #expect(stop.hasPrefix("confirm:") || stop == "nothing on this screen can be acted on")
        #expect(result["confirmationCode"] == nil)
        for request in await client.requests {
            let wire = try request.payload.encoded()
            #expect(!String(decoding: wire, as: UTF8.self).contains("Delete"))
        }
    }

    @Test func fieldProofNeedsAnObservedTransitionOnTheSameBinding() async throws {
        for (before, after) in [
            (field(nil), [field("oak")]), (field("oak"), [field("oak")]), (field(), [field("oak", ref: "e3")]), (field(), [field("other")]), (field(), [field("oak"), field("other")]),
        ] {
            let (backend, driver) = try fixture(page([before]))
            await driver.onAction(page(after))
            let seen = try await backend.observe(root: nil, expected: nil)
            let result = try await backend.execute(Action(operation: .typeText, control: seen.controls.first, text: "oak", observationID: seen.id))
            #expect(result == .unverified)
        }
    }

    @Test func boundedReceiptReadDoesNotReplayAnActionAndWaitStillChecksScope() async throws {
        let scroll = PageControl(ref: "page", role: "scrollarea", name: "Page", operation: .scroll)
        let (backend, driver) = try fixture(page([scroll]))
        let seen = try await backend.observe(root: nil, expected: nil)
        let delivery = try await backend.execute(Action(operation: .scroll, control: seen.controls.first, observationID: seen.id))
        #expect(delivery == .unverified)
        await driver.display(page(evidence: ["End of section"]), followedBy: page(evidence: ["End"]))
        let after = try await backend.observe(root: nil, expected: "End")
        #expect(after.evidence == ["End"])
        await driver.display(page(url: "https://outside.example/"))
        try await reject("origin") { try await backend.execute(Action(operation: .wait, control: nil, observationID: after.id)) }
        #expect(await driver.actions == [PageAction(operation: .scroll, ref: "page", value: nil)])
    }

    @Test func onlyTheCurrentStablePageCanBeCapturedAndThenActedOn() async throws {
        let (backend, driver) = try fixture()
        let (other, _) = try fixture()
        let old = try await backend.observe(root: nil, expected: nil)
        let current = try await backend.observe(root: nil, expected: nil)
        let foreign = try await other.observe(root: nil, expected: nil)
        for stale in [old, foreign] { try await reject("screenshot") { try await backend.capture(stale) } }
        #expect(await driver.captures == 0)
        let image = try await backend.capture(current)
        #expect(image == Data([1, 2, 3]))
        _ = try await backend.execute(Action(operation: .click, control: current.controls.first, observationID: current.id))
        #expect(await driver.actions == [PageAction(operation: .click, ref: "e1", value: nil)])
        let beforeChange = try await backend.observe(root: nil, expected: nil)
        await driver.display(page([field()]))
        try await reject("Stale") { try await backend.capture(beforeChange) }
        let privatePage = try await backend.observe(root: nil, expected: nil)
        try await reject("sensitive") { try await backend.capture(privatePage) }
        #expect(await driver.captures == 1)
        await driver.display(page())
        let beforeNavigation = try await backend.observe(root: nil, expected: nil)
        await driver.onCapture(page(url: "https://another.example/"))
        try await reject("origin") { try await backend.capture(beforeNavigation) }
        #expect(await driver.captures == 2)
        try await reject("Stale") { try await backend.execute(Action(operation: .click, control: beforeNavigation.controls.first, observationID: beforeNavigation.id)) }
    }

    @Test func backgroundBecomingSensitiveDuringCaptureInvalidatesTheImage() async throws {
        let (backend, driver) = try fixture()
        let seen = try await backend.observe(root: nil, expected: nil)
        await driver.onCapture(Page(url: url, controls: [next], evidence: ["Catalog"], sensitive: true))
        try await reject("Stale") { try await backend.capture(seen) }
        #expect(await driver.captures == 1)
    }

    @Test func finishingSurfacesDriverFailureAndInvalidatesThePage() async throws {
        let driver = BrowserFixture(page(), finishError: DecisionError("backend_error", "Browser close failed."))
        let backend: any Backend = try BrowserBackend(browserOptions, driver: driver)
        let seen = try await backend.observe(root: nil, expected: nil)
        try await reject("Browser close failed") { try await backend.finish() }
        try await reject("scope") { try await backend.execute(Action(operation: .click, control: seen.controls.first, observationID: seen.id)) }
        await backend.close()
        #expect(await driver.closes == 1)
        #expect(await driver.actions.isEmpty)
    }

    @Test func driverRefusalConsumesBindingAndCloseIsIdempotent() async throws {
        let (backend, driver) = try fixture()
        await driver.refuse(DecisionError("backend_error", "yab needs_user"))
        let seen = try await backend.observe(root: nil, expected: nil)
        let click = Action(operation: .click, control: seen.controls.first, observationID: seen.id)
        try await reject("yab needs_user") { try await backend.execute(click) }
        try await reject("Stale") { try await backend.execute(click) }
        #expect(await driver.actions == [PageAction(operation: .click, ref: "e1", value: nil)])
        await backend.close()
        await backend.close()
        #expect(await driver.closes == 1)
        try await reject("scope") { try await backend.observe(root: nil, expected: nil) }
    }
}
