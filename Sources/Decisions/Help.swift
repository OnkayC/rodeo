enum Help {
    private static let common = """
        Common options:
          --config PATH    Read this TOML file instead of the optional user config.
          --no-config      Skip TOML settings. Do not combine with --config.
          --json           Write one JSON event per line with schemaVersion, command and type.
                           Progress and success go to stdout. Failures go to stderr.
                           Exit status: 0 for success, 1 for failure.
          -h, --help       Show help for this command.
          --version        Show the installed version.

        Config: ~/.config/computer-decisions/config.toml. An absolute XDG_CONFIG_HOME
        replaces ~/.config. Flags override per-app settings, then [defaults], then built-ins.
        For models, COMPUTER_DECISIONS_MODEL overrides file settings but not --model.
        Store only environment variable names in TOML, never API keys.
        """

    private static let target = """
        Choose one target:
          --app NAME       Desktop: cua (default, requires cua-driver) or agent-desktop.
          --url URL        Browser: agent-browser (default) or yab. Use an absolute HTTP(S)
                           URL without credentials. Even inspection and previews open it.
          --backend NAME   Choose a backend for this target. The CLI never switches backends.
          --window-id ID   Pin a desktop window. Cua accepts 123 or w-123.
          --query TEXT     Limit Cua accessibility results. This does not crop screenshots.
                           Use trusted windows. Cua can act on embedded web content.
          --select TEXT    Repeat for each permitted browser option. Use nonsecret text.
          --allow-yab      Required each time yab opens a tab in your signed-in browser,
                           even if config selects yab. Obtain explicit session consent first.
        """

    private static let model = """
          --model ID       Built-ins: jev (default: jev-1.16.0), jev-latest (stable alias)
                           and gemini (gemini-decision-2). Versioned IDs also work.
                           Config can set aliases, including jev or gemini within their family.
                           Set TYPESAFE_API_KEY or GEMINI_API_KEY, optionally with a configured
                           uppercase prefix such as WORK_. For the standard keys, you can use
                           computer-decisions auth login jev or auth login gemini instead.
        """

    static func text(for command: String?) -> String {
        switch command {
        case "mcp":
            return """
                computer-decisions mcp

                Start an MCP server on standard input and output. No network port is opened.
                Use only with a trusted client: tools can inspect and act on your computer.
                The server uses the normal user config and credentials. Set target and run
                options in each tool call, not on the server command line.

                  desktop_inspect  List controls. Browser inspection opens the URL.
                  desktop_run      Run or preview a goal with the model API.
                  desktop_resume   Request user approval for a pending action. Without MCP
                                   form elicitation and explicit approval the action is refused.
                  desktop_cancel   Cancel a task. Use the original run request ID as taskId.

                  -h, --help       Show this help.
                  --version        Show the installed version.
                """
        case "auth":
            return """
                computer-decisions auth (login | logout | status) (jev | gemini) [--json]

                  login    Save or replace a key in macOS Keychain. Enter it at the hidden
                           prompt or pipe a single key on stdin. Never pass a key in argv.
                  logout   Remove the Keychain entry. Environment variables are unchanged.
                  status   Check locally whether a key is available. Exit 1 if it is missing.
                           This does not validate the key with the provider.

                Environment variables take precedence over Keychain: TYPESAFE_API_KEY for
                jev and GEMINI_API_KEY for gemini. These commands use the standard names,
                not aliases or prefixes from a config file.

                  --json           Write a JSON event to stdout, or stderr on failure.
                  -h, --help       Show this help.
                  --version        Show the installed version.
                """
        case "inspect":
            return """
                computer-decisions inspect (--app NAME | --url URL) [options]

                Read controls and available actions without a model, API key or screenshot.
                Inspection is read-only except that --url opens the page. A truncated list
                cannot prove that a control is absent.

                \(target)

                Examples:
                  computer-decisions inspect --app Finder --json
                  computer-decisions inspect --url https://example.org --backend agent-browser

                \(common)
                """
        case "doctor":
            return """
                computer-decisions doctor [options]

                Check local backend readiness, permissions and the selected model's key presence.
                No model request runs. This check cannot validate the key with the provider.

                  --backend NAME   Check only cua, agent-desktop, agent-browser or yab.
                                   Otherwise check all four. One usable backend is sufficient.
                \(model)
                  --visual MODE    Check requirements for off (default), auto or always.

                Examples:
                  computer-decisions doctor --backend cua --model jev
                  computer-decisions doctor --visual auto --json

                \(common)
                """
        case "run":
            return """
                computer-decisions run (--app NAME | --url URL) [options] "goal"

                Without --dry-run or --benchmark, the runner can act. Each provider can receive
                the goal, window title or origin, accessibility labels and recent actions.
                Obtain permission for each provider and for screenshots, including in previews.

                \(target)

                Decisions and previews:
                \(model)
                  --fallback-model ID  Allow a different model to receive the same data after a
                                   transient decision failure. Risk checks never use fallback.
                  --dry-run        Preview one decision without acting. This still uses the API.
                  --benchmark      Preview Jev and Gemini on one snapshot. Report timing and usage.
                                   Omit --model, --fallback-model and --dry-run.
                  --visual MODE    off (default): use accessibility data only.
                                   auto: retry a blocked or low-confidence decision once with an image.
                                   always: send a fresh screenshot each turn.
                                   Screenshots can reveal the entire unredacted window or page.
                                   Jev image support is beta. Each side must be 280–1568 pixels.
                                   The PNG must be at most 16 MiB before base64 encoding.

                Limits for the entire command:
                  --max-steps N    Limit actions to 1–40 (default: 10). Use 1 for a single step.
                  --max-calls N    Limit provider attempts to 1–80 (default: 80). This includes
                                   risk checks, visual retries, fallback and both benchmarks.
                  --timeout-ms N   Set the deadline in milliseconds (1–2147483647, default: 120000).
                  --max-usd USD    Set a positive decimal limit on estimated spend, not the invoice.
                  --max-recoveries N  Allow 0–3 recovery attempts (default: 1).

                Input and confirmation:
                  --text VALUE     Repeat for each nonsecret value in entry order. Use --visual off.
                                   Cua and browsers accept single-line text or '' to clear a field.
                                   Omit --query for Cua text input and scrolling.
                  --text-stdin     Read one value instead of --text. The same restrictions apply.
                                   The CLI removes one final newline and rejects an empty stream.
                  --confirm-action CODE  Approve one matching action on a rerun with a pinned target.
                                   Review the refusal and obtain explicit approval first. No previews.
                  --confirm-only   Require --confirm-action to match the first action and stop
                                   after that action. Never execute a different action.

                Verification (choose one):
                  --expect-text TEXT  Check for this final text in the target window or page.
                  --expect-step TEXT  Repeat in mutation order. Pin desktop runs with --window-id.
                                   Browser runs pin their own tab. Each exact message must appear
                                   only after its mutation on the same surface. Use desktop static
                                   text or browser page text, never a field value or secret.
                Without either expectation, model_done is unverified and exits with status 1.

                Examples:
                  computer-decisions run --app Finder --dry-run 'Open Downloads'
                  computer-decisions run --url https://example.org --model gemini --dry-run 'Find a link'

                \(common)
                """
        default:
            return """
                computer-decisions [run] (--app NAME | --url URL) [options] "goal"
                  computer-decisions inspect (--app NAME | --url URL) [options]
                  computer-decisions doctor [options]
                  computer-decisions auth (login | logout | status) (jev | gemini)
                  computer-decisions mcp

                  run       Act on a goal, or preview with --dry-run. Both use the model API.
                  inspect   List controls without a model or actions. Browser inspection opens the URL.
                  doctor    Check local backends, permissions and the selected model's key presence.
                  auth      Save, remove or check a provider key with macOS Keychain.
                  mcp       Serve MCP tools over standard input and output for a trusted client.

                Examples:
                  computer-decisions doctor --backend cua --model jev
                  computer-decisions inspect --app Finder --json
                  computer-decisions run --app Finder --dry-run 'Open Downloads'
                  computer-decisions run --url https://example.org --dry-run 'Find a link'

                Use computer-decisions COMMAND --help for options and safety requirements.
                Check the configured backend, model and --visual mode before sharing data.
                Yab requires explicit consent and --allow-yab on every run or inspection.

                \(common)
                """
        }
    }
}
