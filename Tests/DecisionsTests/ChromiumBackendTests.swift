import Foundation
import Testing

@testable import Decisions

struct ChromiumBackendTests {
    private static let url = "https://shop.test/catalog?from=private"

    // A disposable executable on a private PATH records the real process boundary.
    // It returns recorded AX data, not the controls or receipts under test.
    private struct CLI: Sendable {
        let directory: URL

        func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

        func install() throws {
            let script = #"""
                #!/bin/sh
                set -efu
                fixture=${0%/*}
                [ "$PATH" = "$fixture" ] && [ "$HOME" = "$fixture" ] || exit 1
                [ "$AGENT_BROWSER_NO_VERSION_CHECK" = 1 ]
                [ -z "${AGENT_BROWSER_CDP+x}${AGENT_BROWSER_SESSION+x}${AGENT_BROWSER_PROFILE+x}${AGENT_BROWSER_HEADERS+x}${TYPESAFE_API_KEY+x}${GEMINI_API_KEY+x}${USER+x}" ]
                printf '%s\n' "$*" >> "$fixture/argv"
                while [ "$#" -gt 0 ]; do
                  case "$1" in
                    --config) config=$2; shift ;;
                    --session) session=$2; shift ;;
                    --download-path) downloads=$2; shift ;;
                    --allowed-domains) [ "$2" = shop.test ]; shift ;;
                    batch|close) verb=$1 ;;
                  esac
                  shift
                done
                [ "$config" -ef ./config.json ] && [ "$downloads" -ef ./downloads ] || exit 1
                [ "$(/bin/cat "$config")" = '{}' ]
                printf '%s\t%s\t%s\n' "$verb" "$session" "$config" >> "$fixture/calls"
                if [ "$verb" = close ]; then
                  /bin/cat "$fixture/close"
                  if [ -f "$fixture/close-fail" ]; then printf 'private driver output' >&2; exit 3; fi
                  exit 0
                fi
                input=$(/bin/cat)
                printf '%s\n' "$input" >> "$fixture/commands"
                if [ -f "$fixture/fail" ]; then printf 'private driver output' >&2; exit 3; fi
                case "$input" in
                  '[["open",'*'["get","url"]]') /bin/cat "$fixture/open"; exit 0 ;;
                  '[["get","url"]'*) /bin/cat "$fixture/snapshot"; exit 0 ;;
                  '[["get","attr",'*)
                    # Only get/attr, @eN, attribute names and get/url occur in this batch.
                    set -- $(printf '%s' "$input" | /usr/bin/tr -cs '[:alnum:]@' ' ')
                    printf '['
                    i=0
                    while [ "$2" = attr ]; do
                      printf '{"index":%d,"success":true,"result":{"value":' "$i"
                      if [ -f "$fixture/$3.$4" ]; then /bin/cat "$fixture/$3.$4"; else printf null; fi
                      printf '}},'
                      i=$((i + 1))
                      shift 4
                    done
                    [ "$*" = 'get url' ]
                    printf '{"index":%d,"success":true,"result":{"url":' "$i"
                    /bin/cat "$fixture/location"
                    printf '}}]'
                    exit 0 ;;
                  '[["screenshot",'*)
                    image=$(printf '%s' "$input" | /usr/bin/plutil -extract 0.1 raw -o - -)
                    /bin/cp "$fixture/image" "$image" ;;
                esac
                if [ -f "$fixture/after" ]; then /bin/mv "$fixture/after" "$fixture/snapshot"; fi
                printf '[{"index":0,"success":true,"result":{}}]'
                """#
            let executable = file("agent-browser")
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            try batch("open", [.object([:]), .object(["url": .string(url)])])
            try JSON.object(["success": .bool(true)]).encoded().write(to: file("close"))
            try JSON.string(url).encoded().write(to: file("location"))
            try page("")
        }

        func batch(_ name: String, _ results: [JSON]) throws {
            let rows = results.enumerated().map { index, result in JSON.object(["index": .int(index), "success": .bool(true), "result": result]) }
            try JSON.array(rows).encoded().write(to: file(name))
        }

        func page(_ tree: String, afterAction: Bool = false, end: String = url) throws {
            try batch(afterAction ? "after" : "snapshot", [.object(["url": .string(url)]), .object(["snapshot": .string(tree)]), .object(["url": .string(end)])])
        }

        func attribute(_ name: String, _ value: String) throws { try JSON.string(value).encoded().write(to: file(name)) }

        func open(_ target: String = url, select: [String] = []) async throws -> any Backend {
            var options = Options()
            options.url = target
            options.backend = "agent-browser"
            options.select = select
            return try await ChromiumBackend.open(
                options,
                environment: [
                    "PATH": directory.path, "HOME": directory.path, "USER": "inherited", "AGENT_BROWSER_CDP": "inherited", "AGENT_BROWSER_SESSION": "inherited", "AGENT_BROWSER_PROFILE": "inherited",
                    "AGENT_BROWSER_HEADERS": "inherited", "TYPESAFE_API_KEY": "private", "GEMINI_API_KEY": "private",
                ])
        }

        func log(_ name: String) throws -> String { try String(contentsOf: file(name), encoding: .utf8) }

        func commands() throws -> [[String]] { try log("commands").split(separator: "\n").flatMap { try JSONDecoder().decode([[String]].self, from: Data($0.utf8)) } }
    }

    private func fixture(_ body: (CLI) async throws -> Void) async throws {
        let cli = CLI(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try FileManager.default.createDirectory(at: cli.directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: cli.directory) }
        try cli.install()
        try await body(cli)
    }

    private func withBackend(select: [String] = [], _ body: (CLI, any Backend) async throws -> Void) async throws {
        try await fixture { cli in
            let backend = try await cli.open(select: select)
            do { try await body(cli, backend) } catch {
                await backend.close()
                throw error
            }
            try await backend.finish()
        }
    }

    @Test func pinnedSessionsCloseAndRemovePrivateDirectoriesEvenAfterLaunchFailure() async throws {
        try await fixture { cli in
            let first = try await cli.open()
            let seen = try await first.observe(root: nil, expected: nil)
            await first.close()
            try cli.batch("open", [.object([:]), .object(["url": .string("https://shop.test:9443/other")])])
            let redirect = await #expect(throws: DecisionError.self) { try await cli.open() }
            #expect(redirect?.message.contains("origin") == true)
            try Data().write(to: cli.file("fail"))
            let failure = await #expect(throws: DecisionError.self) { try await cli.open() }
            #expect(failure?.message == "agent-browser batch failed")
            let calls = try cli.log("calls").split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
            let sessions = calls.filter { $0[0] == "close" }.map { $0[1] }
            #expect(sessions.contains(seen.windowID))
            #expect(Set(sessions).count == 3)
            #expect(Set(calls.map { $0[2] }).count == 3)
            for call in calls {
                #expect(sessions.contains(call[1]))
                #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: call[2]).deletingLastPathComponent().path))
            }
            for args in try cli.log("argv").split(separator: "\n") {
                for flag in ["--json", "--pin-tab", "--allowed-domains shop.test", "--no-auto-connect", "--no-auto-dialog", "--no-webmcp"] { #expect(args.contains(flag)) }
                if !args.hasSuffix(" close") { #expect(args.hasSuffix(" batch --bail --omit-command")) }
                #expect(!args.contains("--all "))
                #expect(!args.contains("from=private"))
                #expect(!args.contains("inherited"))
            }
        }
    }

    @Test func failedCloseReportsSanitizedErrorAndStillRemovesPrivateDirectory() async throws {
        let replies: [String?] = [nil, #"{"success":false,"error":"private driver output"}"#, "{}", "private malformed output"]
        for reply in replies {
            try await fixture { cli in
                let backend = try await cli.open()
                if let reply {
                    try reply.write(to: cli.file("close"), atomically: true, encoding: .utf8)
                } else {
                    // A success acknowledgement cannot override an unsuccessful exit.
                    try Data().write(to: cli.file("close-fail"))
                }
                let failure = await #expect(throws: DecisionError.self) { try await backend.finish() }
                #expect(failure?.code == "backend_error")
                #expect(failure?.message.contains("close") == true)
                #expect(!String(describing: failure).contains("private"))
                let calls = try cli.log("calls")
                let close = try #require(calls.split(separator: "\n").first { $0.hasPrefix("close\t") })
                let config = try #require(close.split(separator: "\t").last)
                #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: String(config)).deletingLastPathComponent().path))
            }
        }
    }

    @Test func rejectsCredentialsNonWebURLsAndDomainPatternsBeforeLaunch() async throws {
        try await fixture { cli in
            for target in ["file:///private/file", "https://user:pass@shop.test/catalog", "https://shop.test,other.test/", "https://*.shop.test/", "--auto-connect"] {
                let error = await #expect(throws: DecisionError.self) { try await cli.open(target) }
                #expect(error?.message.contains("HTTP") == true || error?.message.contains("host") == true)
            }
            #expect(!FileManager.default.fileExists(atPath: cli.file("argv").path))
        }
    }

    @Test func offersApprovedLabelsNotValuesAndSendsFlagShapedInputsOnlyOnStdin() async throws {
        let tree = #"""
            - LabelText
              - textbox "Search " [ref=e3] hint="Find": private text
                - StaticText "private text"
            - textbox "Account" [ref=e9]
            - textbox "Code" [ref=e10]
            - textbox "API key" [ref=e11]
            - textbox "Restricted" [ref=e12, protected]
            - combobox "Category" [expanded=false, ref=e1]: All
              - MenuListPopup
                - option "All" [selected, ref=e4]
                - option "Tables" [ref=e5]
                - option "--profile" [ref=e6]
                - option "Hidden" [disabled, ref=e7]
            - StaticText "Found oak"
            - StaticText "private text"
            - button "Next \"page\"" [ref=e2]
            """#
        try await withBackend(select: ["--profile", "Hidden", "Invented"]) { cli, backend in
            try cli.page(tree)
            try cli.attribute("@e9.type", "password")
            try cli.attribute("@e10.autocomplete", "one-time-code")
            let before = try await backend.observe(root: nil, expected: nil)
            #expect(before.controls.map(\.name) == ["Search", "Category: --profile", "Next \"page\"", "Scroll down"])
            #expect(before.evidence == ["Found oak"])
            let typed = tree.replacingOccurrences(of: "private text", with: "--session=private")
            try cli.page(typed, afterAction: true)
            let fill = Action(operation: .typeText, control: before.controls.first, text: "--session=private", observationID: before.id)
            #expect(try await backend.execute(fill) == .verified)
            let next = try await backend.observe(root: nil, expected: nil)
            try cli.page(typed.replacingOccurrences(of: "]: All", with: "]: --profile"), afterAction: true)
            let choose = Action(operation: .choose, control: next.controls.first { $0.actions.contains(.choose) }, observationID: next.id)
            #expect(try await backend.execute(choose) == .verified)
            let commands = try cli.commands()
            #expect(commands.contains(["fill", "@e3", "--", "--session=private"]))
            #expect(commands.contains(["select", "@e1", "--by", "label", "--", "--profile"]))
            let argv = try cli.log("argv")
            #expect(!argv.contains("--session=private"))
            #expect(!argv.contains("--profile"))
        }
    }

    @Test func attributeExcludedFieldValuesCannotReappearAsButtonsOrEvidence() async throws {
        try await withBackend { cli, backend in
            try cli.page(
                """
                - textbox "Entry" [ref=e1]: 483275
                - button "483275" [ref=e2]
                - StaticText "483275"
                - button "Continue" [ref=e3]
                - StaticText "Review"
                """)
            try cli.attribute("@e1.autocomplete", "one-time-code")
            let seen = try await backend.observe(root: nil, expected: nil)
            #expect(seen.controls.map(\.name) == ["Continue", "Scroll down"])
            #expect(seen.evidence == ["Review"])
        }
    }

    @Test func replacingAFieldCannotMakeAnUnchangedHeadingProveAStep() async throws {
        try await withBackend { cli, backend in
            try cli.page(
                """
                - StaticText "Saved"
                - textbox "Title" [ref=e1]: Saved
                """)
            let before = try await backend.observe(root: nil, expected: nil)
            try cli.page(
                """
                - StaticText "Saved"
                - textbox "Title" [ref=e1]: Draft
                - StaticText "Title changed"
                """, afterAction: true)
            let edit = Action(operation: .typeText, control: before.controls.first, text: "Draft", observationID: before.id)
            #expect(try await backend.execute(edit) == .verified)
            let after = try await backend.observe(root: nil, expected: nil)
            #expect(!Safety.transition(before, after, expected: "Saved"))
            #expect(Safety.transition(before, after, expected: "Title changed"))
        }
    }

    @Test func modalExcludesBackgroundFrameContentsAndScroll() async throws {
        try await withBackend { cli, backend in
            try cli.page(
                """
                - button "Behind" [ref=e1]
                - StaticText "Not confirmed"
                - dialog
                  - Iframe "Partner"
                    - button "Foreign" [ref=e2]
                    - StaticText "Not observed"
                  - StaticText "Confirm selection"
                  - button "Confirm desk" [ref=e7]
                - button "Also behind" [ref=e3]
                """)
            let seen = try await backend.observe(root: nil, expected: nil)
            #expect(seen.controls.map(\.name) == ["Confirm desk"])
            #expect(seen.evidence == ["Confirm selection"])
            let click = Action(operation: .click, control: seen.controls.first, observationID: seen.id)
            #expect(try await backend.execute(click) == .unverified)
            #expect(try cli.commands().contains(["click", "@e7"]))
        }
    }

    @Test func backgroundValuesCannotReappearInDialogControlsOrEvidence() async throws {
        try await withBackend { cli, backend in
            try cli.page(
                """
                - textbox "Code" [ref=e1]: 478291
                - dialog
                  - button "478291" [ref=e2]
                  - StaticText "478291"
                  - button "private query" [ref=e3]
                  - StaticText "private query"
                  - button "Continue" [ref=e4]
                  - StaticText "Review"
                - searchbox "Search" [ref=e5]: private query
                """)
            let seen = try await backend.observe(root: nil, expected: nil)
            #expect(seen.controls.map(\.name) == ["Continue"])
            #expect(seen.evidence == ["Review"])
        }
    }

    @Test func protectedBackgroundAfterDialogPreventsScreenshotCommands() async throws {
        try await withBackend { cli, backend in
            try cli.attribute("@e4.type", "password")
            for background in [#"- textbox "Search" [ref=e3]: private query"#, #"- iframe "Partner""#, #"- textbox "Account" [ref=e4]"#] {
                try cli.page(
                    """
                    - dialog
                      - button "Continue" [ref=e1]
                    - button "Behind" [ref=e2]
                    \(background)
                    """)
                let seen = try await backend.observe(root: nil, expected: nil)
                #expect(seen.controls.map(\.name) == ["Continue"])
                let failure = await #expect(throws: DecisionError.self) { try await backend.capture(seen) }
                #expect(failure?.message.contains("safely capture") == true)
            }
            let commands = try cli.commands()
            #expect(!commands.contains { $0.first == "screenshot" })
        }
    }

    @Test func reorderedRowsInvalidateSelectionEvenWhenButtonRefsAreUnchanged() async throws {
        func rows(_ first: String, _ second: String) -> String {
            """
            - StaticText "\(first)"
            - button "Open" [ref=e1]
            - StaticText "\(second)"
            - button "Open" [ref=e2]
            """
        }
        try await withBackend { cli, backend in
            try cli.page(rows("Oak", "Birch"))
            let seen = try await backend.observe(root: nil, expected: nil)
            #expect(seen.controls.map(\.name) == ["Open", "Open", "Scroll down"])
            let openOak = Action(operation: .click, control: seen.controls.first, observationID: seen.id)
            try cli.page(rows("Birch", "Oak"))
            let stale = await #expect(throws: DecisionError.self) { try await backend.execute(openOak) }
            #expect(stale?.message.contains("Stale") == true)
            let commands = try cli.commands()
            #expect(!commands.contains { $0.first == "click" })
        }
    }

    @Test func onlyRevalidatedSameOriginDestinationsCanNavigate() async throws {
        try await withBackend { cli, backend in
            try cli.page(
                """
                - link "Next" [ref=e1]
                - link "Other" [ref=e2]
                - link "Script" [ref=e3]
                - link "Login" [ref=e4]
                """)
            try cli.attribute("@e1.href", "./next")
            try cli.attribute("@e2.href", "//outside.test/")
            try cli.attribute("@e3.href", "javascript:alert(1)")
            try cli.attribute("@e4.href", "https://user@shop.test/")
            let seen = try await backend.observe(root: nil, expected: nil)
            #expect(seen.controls.map(\.name) == ["Next", "Scroll down"])
            try cli.attribute("@e1.href", "/changed")
            let stale = await #expect(throws: DecisionError.self) { try await backend.execute(Action(operation: .click, control: seen.controls.first, observationID: seen.id)) }
            #expect(stale?.message.contains("Stale") == true)
            let navigations = try cli.commands().filter { $0.first == "open" || $0.first == "click" }
            #expect(navigations == [["open", Self.url]])
            try cli.attribute("@e1.href", "./next")
            let fresh = try await backend.observe(root: nil, expected: nil)
            _ = try await backend.execute(Action(operation: .click, control: fresh.controls.first, observationID: fresh.id))
            #expect(try cli.commands().contains(["open", "https://shop.test/next"]))
        }
    }

    @Test func explicitCapturesValidatePNGAndRemoveEvenInvalidFiles() async throws {
        try await withBackend { cli, backend in
            try cli.page(#"- StaticText "Catalog""#)
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
            try png.write(to: cli.file("image"))
            let seen = try await backend.observe(root: nil, expected: nil)
            let scroll = Action(operation: .scroll, control: seen.controls.first, observationID: seen.id)
            #expect(try await backend.execute(scroll) == .unverified)
            let commands = try cli.commands()
            #expect(commands.contains(["scroll", "down", "600"]))
            #expect(!commands.contains { $0.first == "screenshot" })
            let fresh = try await backend.observe(root: nil, expected: nil)
            #expect(try await backend.capture(fresh) == png)
            try Data("bad".utf8).write(to: cli.file("image"))
            let failure = await #expect(throws: DecisionError.self) { try await backend.capture(fresh) }
            #expect(failure?.message.contains("PNG") == true)
            // A frame can appear during capture without changing the offered controls or text.
            try png.write(to: cli.file("image"))
            try cli.page(
                """
                - StaticText "Catalog"
                - iframe "Partner"
                """, afterAction: true)
            let changing = try await backend.observe(root: nil, expected: nil)
            await #expect(throws: DecisionError.self) { try await backend.capture(changing) }
            #expect(!FileManager.default.fileExists(atPath: cli.file("after").path))
            for command in try cli.commands() where command.first == "screenshot" { #expect(!FileManager.default.fileExists(atPath: command[1])) }
        }
    }

    @Test func excludedInputsAndFramesAlsoPreventScreenshotCommands() async throws {
        try await withBackend { cli, backend in
            try cli.attribute("@e1.placeholder", "Recovery code")
            for tree in [#"- textbox "Account" [ref=e1]"#, #"- textbox "Password" [ref=e2]"#, #"- iframe "Partner""#, #"- searchbox "Query" [readonly, ref=e3]: hidden"#] {
                try cli.page(tree)
                let seen = try await backend.observe(root: nil, expected: nil)
                #expect(seen.controls.map(\.name) == ["Scroll down"])
                let failure = await #expect(throws: DecisionError.self) { try await backend.capture(seen) }
                #expect(failure?.message.contains("safely capture") == true)
            }
            let commands = try cli.commands()
            #expect(!commands.contains { $0.first == "screenshot" })
        }
    }

    @Test func rejectsIncompleteBatchesMalformedAttributesAndMidReadNavigation() async throws {
        try await withBackend { cli, backend in
            try cli.batch("snapshot", [.object([:])])
            let missing = await #expect(throws: DecisionError.self) { try await backend.observe(root: nil, expected: nil) }
            #expect(missing?.message == "Incomplete agent-browser batch")
            try cli.page("", end: "https://shop.test/changed")
            let moved = await #expect(throws: DecisionError.self) { try await backend.observe(root: nil, expected: nil) }
            #expect(moved?.message.contains("stale") == true)
            try cli.page(#"- link "Next" [ref=e1]"#)
            try JSON.int(7).encoded().write(to: cli.file("@e1.href"))
            let malformed = await #expect(throws: DecisionError.self) { try await backend.observe(root: nil, expected: nil) }
            #expect(malformed?.message == "Invalid agent-browser attribute")
            try cli.attribute("@e1.href", "./next")
            try cli.attribute("location", "https://shop.test/changed")
            let stale = await #expect(throws: DecisionError.self) { try await backend.observe(root: nil, expected: nil) }
            #expect(stale?.message == "Stale browser page")
        }
    }
}
