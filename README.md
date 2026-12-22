# computer-decisions

`computer-decisions` is a Swift CLI for macOS that lets you inspect a desktop window or web page, preview an action, and verify its result. The CLI reads accessible controls and offers a limited set of actions to TypeSafe Jev or Google Gemini Decision 2. The model chooses from those actions. The CLI checks the choice before it asks a local driver to act.

## Install

Requires **Apple silicon (arm64) and macOS 15 or later**. Choose one installation method.

**Mise:** When [GitHub Releases](https://github.com/OnkayC/computer-decisions/releases) lists `v0.1.0`, install the raw executable with [Mise](https://mise.jdx.dev/):

```sh
tool='github:OnkayC/computer-decisions[asset_pattern=computer-decisions-darwin-arm64,bin=computer-decisions]@0.1.0'
mise install "$tool"
mise exec "$tool" -- computer-decisions --version
```

**From source:** With Swift 6.2.3 and SwiftPM, run these commands from the repository root:

```sh
make build
./dist/computer-decisions --version
```

The examples below assume `computer-decisions` is on `PATH`. Otherwise, use `mise exec "$tool" -- computer-decisions` or `./dist/computer-decisions` in its place.

## Choose a backend

Install the driver for your target separately. Make its executable available on `PATH`. The CLI never switches backends automatically.

| Target                     | `--backend`               | Requirements                                                                                                    |
| -------------------------- | ------------------------- | --------------------------------------------------------------------------------------------------------------- |
| Desktop (`--app`)          | `cua` (default)           | `cua-driver` with Accessibility permission for its MCP process.                                                 |
| Desktop (`--app`)          | `agent-desktop`           | `agent-desktop status` must report Accessibility access and `state_root_privacy.ok: true`.                      |
| Browser (`--url`)          | `agent-browser` (default) | `agent-browser` and a local Chrome or Chromium installation. Use `agent-browser install` if you need a browser. |
| Personal browser (`--url`) | `yab`                     | The `yab` CLI and a running Yab browser. Check `yab status --json`.                                             |

Yab opens a new tab in your personal session. Obtain explicit session consent before **each** inspection, preview or run. Only then pass `--backend yab --allow-yab`.

## Preview your first action

1. **Check local readiness.** `doctor` checks the driver and key availability without contacting the model provider. It cannot validate the key. A missing key prevents a preview but does not prevent inspection.

   ```sh
   computer-decisions doctor --backend agent-browser --model jev --visual off
   ```

2. **Inspect the controls.** Use only a URL you have permission to open. Both inspection and preview load the page. Inspection needs no model, key or screenshot.

   ```sh
   computer-decisions inspect --url https://example.org --backend agent-browser --json
   ```

   Review `controls` and their `actions`. If `truncated` is true, the list may omit controls. For desktop tasks, use `inspect --app Finder --json` and pin the returned `windowId` with `--window-id ID`.

3. **Configure a provider key** if needed. Enter the key at the hidden prompt to save it in macOS Keychain. Repeat `doctor` after login.

   ```sh
   computer-decisions auth login jev
   ```

   For Google, replace `jev` with `gemini` throughout. A nonempty `TYPESAFE_API_KEY` or `GEMINI_API_KEY` overrides the corresponding Keychain entry. Keep keys out of arguments, URLs, configuration files, logs and MCP messages.

4. **Preview one step.** `--dry-run` skips the proposed action, but the provider can bill the request. Proceed only with permission to share the goal, page origin or window title, control labels and recent actions.

   ```sh
   computer-decisions run --url https://example.org --backend agent-browser \
     --model jev --visual off --dry-run --max-steps 1 --max-calls 3 \
     --timeout-ms 30000 'Open the information link'
   ```

## Run and verify

- Remove `--dry-run` only for an authorized task. Use `--expect-text` for a unique final message or repeat `--expect-step` for one new message per change. Do not combine them.
- Use only nonsensitive targets and inputs. Screenshots default to off. Get separate permission before sharing the entire target window or page, including with a fallback provider. Desktop capture requires Screen Recording permission.
- A step can require several provider calls. `--max-calls` includes failed requests, risk checks, visual retries and fallback attempts. `--max-usd` limits estimated cost, not the provider's invoice. `--max-recoveries 0` disables recovery observations.
- If the CLI requests confirmation, stop for explicit approval of that exact action. A confirmation code is not approval. If delivery or verification fails, inspect for partial effects. Never repeat an action to learn whether it succeeded.

## Scripts and agents

`--json` emits one event per line. Read progress and success from stdout and failures from stderr. Each event includes `schemaVersion: 1`, `command` and `type`. Exit status `0` means command success, including previews. Status `1` means failure.

For `run`, read the final `result` or `error` for each model after any `turn` events. `stop: "done"` with `verified: true` means the expected evidence matched. `model_done` means only that the model reported success. Check the live result before claiming success without evidence.

For optional MCP access, configure a trusted client to start `computer-decisions mcp` over stdio. The server exposes `desktop_inspect`, `desktop_run`, `desktop_cancel` and `desktop_resume` for desktop and browser tasks. Cancellation does not undo actions.

See the [computer-decisions skill](skills/computer-decisions/SKILL.md) for configuration, provider selection, verification rules and confirmation procedures.

[Apache License 2.0](LICENSE) · [Third-party notices](THIRD-PARTY-NOTICES.txt)
