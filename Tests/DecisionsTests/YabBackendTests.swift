import Foundation
import Testing

@testable import Decisions

private let url = "https://example.test/catalog"
private let tab = "49bcfc03"
private let header = "tab: \(tab) · Test · catalog · \(url)"
private let catalog = """
    \(header)
    text "Catalog"
    e1 textbox "Search" value=""
    e2 combobox "Category" value="All"
    e3 button "Next page"
    """
private let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

private func text(_ value: String) -> JSON { .object(["content": .array([.object(["type": .string("text"), "text": .string(value)])])]) }

private func image(_ type: String, _ data: String) -> JSON { .object(["type": .string("image"), "mimeType": .string(type), "data": .string(data)]) }

private struct Request: Sendable, Equatable {
    let name: String
    let arguments: [String: JSON]

    init(_ name: String, _ arguments: [String: JSON]) {
        self.name = name
        self.arguments = arguments
    }
}

private actor Session: YabSession {
    private let opened: JSON
    private var replies: [String: JSON]
    private var changes: [String: String]
    private(set) var requests: [Request] = []
    private(set) var disconnected = false

    init(opened: JSON = text(header), snapshot: String = catalog, replies: [String: JSON] = [:], changes: [String: String] = [:]) {
        self.opened = opened
        self.replies = replies
        self.replies["snapshot"] = text(snapshot)
        self.changes = changes
    }

    func openYab(_ url: String) -> JSON {
        requests.append(Request("open", ["url": .string(url)]))
        return opened
    }

    func setSnapshot(_ snapshot: String) { replies["snapshot"] = text(snapshot) }

    func call(_ name: String, _ arguments: [String: JSON]) throws -> JSON {
        requests.append(Request(name, arguments))
        let reply = replies[name] ?? text(header)
        try MCPDriver.checkYabStatus(reply)
        if let snapshot = changes[name] { setSnapshot(snapshot) }
        return reply
    }

    func close() { disconnected = true }
}

struct YabBackendTests {
    private let closeTab = Request("close", ["tab": .string(tab)])

    private func options() -> Options {
        var options = Options()
        options.url = url
        options.backend = "yab"
        options.allowYab = true
        options.select = ["Tables", "Chairs"]
        return options
    }

    private func open(_ session: Session) async throws -> any Backend { try await YabBackend.open(options()) { session } }

    @Test func consentAndSafeURLAreRequiredBeforeConnecting() async {
        var denied = options()
        denied.allowYab = false
        var unsafe = options()
        unsafe.url = "https://private@example.test/"
        for target in [denied, unsafe] {
            let error = await #expect(throws: DecisionError.self) {
                try await YabBackend.open(target) {
                    Issue.record("Connected to a signed-in browser without a valid request")
                    return Session()
                }
            }
            #expect(error?.message.contains(target.allowYab ? "credentials" : "--allow-yab") == true)
            #expect(error?.message.contains("private") == false)
        }
    }

    @Test func onlyLeadingOpenHeaderGrantsOwnershipEvenWhenNavigationStops() async {
        let redirect = header.replacingOccurrences(of: url, with: "https://private.invalid/")
        let cases = [
            ("status: needs_user\nprivate\n\(header)", "permission_denied", false), ("Changed:\n\(header)", "backend_error", false), ("\(header)\nNeeds: private", "safety_stop", true),
            ("\(header)\nstatus: needs_user\nNeeds: a password, call sign_in or handoff\nprivate", "authentication_required", true),
            ("\(header)\nNeeds: a password\nstatus: refused", "safety_stop", true), ("\(header)\nstatus: blocked\nprivate", "safety_stop", true), (redirect, "safety_stop", true),
        ]
        for (body, code, owned) in cases {
            let session = Session(opened: text(body))
            let error = await #expect(throws: DecisionError.self) { try await open(session) }
            #expect(error?.code == code)
            #expect(error?.message.contains("private") == false)
            #expect(error?.hint.contains("private") == false)
            let requests = await session.requests
            #expect(requests.map(\.name) == (owned ? ["open", "close"] : ["open"]))
            if owned { #expect(requests.last == closeTab) }
            #expect(await session.disconnected)
        }
    }

    @Test func exposesOnlyNamedEnabledControlsAndIndependentEvidence() async throws {
        let session = Session(
            snapshot: """
                \(catalog)
                e4 textbox "Password" value="private"
                e5 textbox "Answer" value="private" secure
                e6 textbox "API key" value="private"
                e7 button "Delete" disabled
                e8 textbox "Memo" value="private" readonly
                e9 searchbox "Lookup" value="private" read-only
                e10 textbox "" value="private"
                e11 textbox "Recovery" value="private" hidden
                e12 textbox "Answer" value="private" protected
                text "private" hidden
                """)
        let backend = try await open(session)
        let page = try await backend.observe(root: nil, expected: nil)
        #expect(page.windowID == tab)
        #expect(page.controls.map(\.name) == ["Search", "Category: Tables", "Category: Chairs", "Next page", "Page"])
        #expect(page.evidence == Set(["Catalog"]))
        #expect(!String(describing: page).contains("private"))
        #expect(!String(describing: page).contains("All"))
        let requests = await session.requests
        #expect(requests == [Request("open", ["url": .string(url)]), Request("snapshot", ["tab": .string(tab), "interactive": .bool(false)])])
        let error = await #expect(throws: DecisionError.self) { try await backend.capture(page) }
        #expect(error?.message.contains("sensitive") == true)
        await backend.close()
        let final = await session.requests
        #expect(!final.contains { $0.name == "screenshot" })
        #expect(final.last == closeTab)
        #expect(await session.disconnected)
    }

    @Test func protectedTextAndPrefilledFieldsBlockCaptureBeforeRequest() async throws {
        let draft = catalog.replacingOccurrences(of: #"value="""#, with: #"value="unpublished draft""#)
        let screenshot: JSON = .object(["content": .array([image("image/png", png)])])
        let protectedText = "\(header)\ntext \"Catalog\"\ntext \"private\" protected"
        let dialog = draft + "\ndialog \"Confirm\"\n  text \"Review\"\n  e5 button \"OK\""
        let background = "\(header)\ndialog \"Confirm\"\n  text \"Review\"\ntext \"private\" protected"
        for (snapshot, visible) in [(protectedText, "Catalog"), (draft, "Catalog"), (dialog, "Review"), (background, "Review")] {
            let session = Session(snapshot: snapshot, replies: ["screenshot": screenshot])
            let backend = try await open(session)
            let page = try await backend.observe(root: nil, expected: nil)
            #expect(page.evidence == Set([visible]))
            let error = await #expect(throws: DecisionError.self) { try await backend.capture(page) }
            #expect(error?.code == "safety_stop")
            #expect(error?.message.contains("sensitive") == true)
            let requests = await session.requests
            #expect(!requests.contains { $0.name == "screenshot" })
            await backend.close()
        }
    }

    @Test func protectedBackgroundAppearingDuringCaptureInvalidatesTheImage() async throws {
        let session = Session(replies: ["screenshot": .object(["content": .array([image("image/png", png)])])], changes: ["screenshot": "\(catalog)\ntext \"private\" protected"])
        let backend = try await open(session)
        let page = try await backend.observe(root: nil, expected: nil)
        await #expect(throws: DecisionError.self) { try await backend.capture(page) }
        let requests = await session.requests
        #expect(requests.contains(Request("screenshot", ["tab": .string(tab)])))
        await backend.close()
    }

    @Test func excludedFieldsOnEitherSideOfModalCannotSupplyLabelsOrEvidence() async throws {
        let session = Session(
            snapshot: """
                \(header)
                e1 textbox "PIN" value="38467" disabled
                dialog "Review"
                  text "38467"
                  text "draft"
                  text "Review"
                  e2 button "38467"
                  e3 button "draft"
                  e4 button "Cancel"
                textbox "" readonly value="draft"
                """)
        let backend = try await open(session)
        let page = try await backend.observe(root: nil, expected: nil)
        #expect(page.controls.map(\.name) == ["Cancel"])
        #expect(page.evidence == Set(["Review"]))
        #expect(page.ambiguousEvidence == Set(["38467", "draft"]))
        await backend.close()
    }

    @Test func reorderedRepeatedRowLabelsInvalidatePositionalTargets() async throws {
        let prefix = "\(header)\ntext \"Oak\"\ntext \"Pine\""
        let session = Session(snapshot: "\(prefix)\ntext \"Oak\"\ne1 button \"Open\"\ntext \"Pine\"\ne2 button \"Open\"")
        let backend = try await open(session)
        let before = try await backend.observe(root: nil, expected: nil)
        let target = try #require(before.controls.first)
        await session.setSnapshot("\(prefix)\ntext \"Pine\"\ne1 button \"Open\"\ntext \"Oak\"\ne2 button \"Open\"")
        let error = await #expect(throws: DecisionError.self) { try await backend.execute(Action(operation: .click, control: target, observationID: before.id)) }
        #expect(error?.message.contains("Stale") == true)
        let requests = await session.requests
        #expect(!requests.contains { $0.name == "click" })
        await backend.close()
    }

    @Test func typeDoesNotSubmitAndChooseUsesOnlyBoundOptionWithPrivateReadback() async throws {
        let typed = catalog.replacingOccurrences(of: #"value="""#, with: #"value="oak""#)
        let chosen = typed.replacingOccurrences(of: #"value="All""#, with: #"value="Chairs""#)
        let session = Session(replies: ["type": text("\(header)\nchanged:\n~ e1 textbox \"Search\" value=\"oak\" focused")], changes: ["type": typed, "choose": chosen])
        let backend = try await open(session)
        let before = try await backend.observe(root: nil, expected: nil)
        let search = try #require(before.controls.first { $0.name == "Search" })
        let type = Action(operation: .typeText, control: search, text: "oak", observationID: before.id)
        #expect(try await backend.execute(type) == .verified)
        let choices = try await backend.observe(root: nil, expected: nil)
        #expect(!String(describing: choices).contains("oak"))
        let chairs = try #require(choices.controls.first { $0.name == "Category: Chairs" })
        let choose = Action(operation: .choose, control: chairs, observationID: choices.id)
        #expect(try await backend.execute(choose) == .verified)
        let requests = await session.requests
        #expect(requests.contains(Request("type", ["tab": .string(tab), "ref": .string("e1"), "text": .string("oak"), "submit": .bool(false)])))
        #expect(requests.contains(Request("choose", ["tab": .string(tab), "ref": .string("e2"), "value": .string("Chairs")])))
        await backend.close()
    }

    @Test func scrollIsPageScopedAndDialogReplacesBackgroundControlsAndEvidence() async throws {
        let dialog = #"""
            \#(catalog)
            e4 alertdialog "Confirm selection"
              heading "Review \u0069tems"
              e5 button "Confirm \"desk\"" focused
            e6 button "Behind"
              text "Background"
            """#
        let session = Session(replies: ["click": text("Clicked (a real click landed on it).\n\(header)/done")], changes: ["scroll": dialog, "click": "\(header)/done\ntext \"Selected oak desk\""])
        let backend = try await open(session)
        let page = try await backend.observe(root: nil, expected: nil)
        let scroll = try #require(page.controls.first { $0.role == "scrollarea" })
        #expect(try await backend.execute(Action(operation: .scroll, control: scroll, observationID: page.id)) == .unverified)
        let modal = try await backend.observe(root: nil, expected: nil)
        #expect(modal.controls.map(\.name) == ["Confirm \"desk\""])
        #expect(modal.evidence == Set(["Review items"]))
        let confirm = try #require(modal.controls.first)
        #expect(try await backend.execute(Action(operation: .click, control: confirm, observationID: modal.id)) == .verified)
        let done = try await backend.observe(root: nil, expected: nil)
        #expect(done.evidence == Set(["Selected oak desk"]))
        let requests = await session.requests
        #expect(requests.contains(Request("scroll", ["tab": .string(tab), "dy": .int(600)])))
        #expect(requests.contains(Request("click", ["tab": .string(tab), "ref": .string("e5")])))
        await backend.close()
    }

    @Test func scopeChangesFramesAndAmbiguousDialogsStopBeforeDispatchWithoutChangingOwnership() async throws {
        let other = header.replacingOccurrences(of: tab, with: "other")
        for (body, reason) in [
            (catalog.replacingOccurrences(of: tab, with: "other"), "tab or origin"), (catalog.replacingOccurrences(of: url, with: "https://elsewhere.example/"), "tab or origin"),
            ("\(catalog)\n\(other)", "tab or origin"), ("\(catalog)\nf1e3 textbox \"Foreign\"", "frame"), ("\(catalog)\n  e4 iframe\n    text \"Foreign\"", "frame"),
            ("\(catalog)\ndialog \"First\"\n  alertdialog \"Nested\"", "dialogs"),
        ] {
            let session = Session()
            let backend = try await open(session)
            let before = try await backend.observe(root: nil, expected: nil)
            let search = try #require(before.controls.first { $0.name == "Search" })
            await session.setSnapshot(body)
            let error = await #expect(throws: DecisionError.self) { try await backend.execute(Action(operation: .typeText, control: search, text: "oak", observationID: before.id)) }
            #expect(error?.message.contains(reason) == true)
            await backend.close()
            let requests = await session.requests
            #expect(!requests.contains { $0.name == "type" })
            #expect(requests.last == closeTab)
        }
    }

    @Test func refusalOrForeignActionReplyIsTerminalAndCloseFailuresStillDisconnect() async throws {
        for (reply, reason) in [("status: refused\nprivate", "refused"), (header.replacingOccurrences(of: tab, with: "another"), "tab or origin")] {
            let session = Session(replies: ["type": text(reply), "close": text("status: needs_user\nprivate")])
            let backend = try await open(session)
            let before = try await backend.observe(root: nil, expected: nil)
            let search = try #require(before.controls.first { $0.name == "Search" })
            let error = await #expect(throws: DecisionError.self) { try await backend.execute(Action(operation: .typeText, control: search, text: "private", observationID: before.id)) }
            #expect(error?.message.contains(reason) == true)
            #expect(error?.message.contains("private") == false)
            await backend.close()
            let requests = await session.requests
            #expect(requests.filter { $0.name == "type" }.count == 1)
            #expect(requests.last == closeTab)
            #expect(await session.disconnected)
        }
    }

    @Test func explicitCaptureRequiresOneScopedValidImage() async throws {
        let valid = image("image/png", png)
        let session = Session(replies: ["screenshot": .object(["content": .array([valid])])])
        let backend = try await open(session)
        let page = try await backend.observe(root: nil, expected: nil)
        let initial = await session.requests
        #expect(!initial.contains { $0.name == "screenshot" })
        let bytes = try await backend.capture(page)
        #expect(bytes.base64EncodedString() == png)
        let requests = await session.requests
        #expect(requests.contains(Request("screenshot", ["tab": .string(tab)])))
        await backend.close()

        for parts in [[], [valid, valid], [image("image/jpeg", png)], [image("image/png", String(png.prefix(32)))], [image("image/png", "private!\(png)")]] {
            let invalid = Session(replies: ["screenshot": .object(["content": .array(parts)])])
            let backend = try await open(invalid)
            let page = try await backend.observe(root: nil, expected: nil)
            let error = await #expect(throws: DecisionError.self) { try await backend.capture(page) }
            #expect(error?.code == "backend_error")
            #expect(error?.message.contains("screenshot") == true)
            #expect(error?.message.contains("private") == false)
            await backend.close()
        }
    }
}
