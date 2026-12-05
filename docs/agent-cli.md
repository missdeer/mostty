# Agent CLI

Mostty implements the `tab` / `pane` command style from the
[Herdr CLI](https://herdr.dev/zh-cn/tui/docs/cli-reference/), using its existing native
automation transport. Start the application normally before using these commands.

Agent lifecycle reporting and event subscriptions are covered in the
[hook deployment guide](agent-hooks.md).
Generic status and crash recovery use [OSC 7501 and OSC 7577](program-protocols.md).

```text
Mostty tab list
Mostty pane list
Mostty pane list --tab TAB_ID
Mostty pane get PANE_ID
Mostty pane read PANE_ID --lines 80
Mostty pane read PANE_ID --json
Mostty pane send-text PANE_ID "literal text"
Mostty pane send-keys PANE_ID enter
Mostty pane run PANE_ID "command to execute"
```

On Windows use `Mostty.exe`; on macOS use the executable inside the app bundle,
for example `/Applications/Mostty.app/Contents/MacOS/Mostty`.
Windows discovery with multiple processes requires a prefix:
`Mostty --target-process PID pane list`. Explicit pane IDs select their owning
Windows process automatically. macOS uses the single running Mostty application
through AppleScript and may ask for Automation permission.

Lists and writes return JSON; plain `read` returns UTF-8 text. Add `--json` to
read for a response containing `text` and `terminal`. Tab lists contain `items`
with `id`, `title`, `active`; pane lists contain `items` with `id`, `tab_id`,
`title`, `directory`, `at_prompt`, `active`, `tab_active`, `tab_title`.
IDs are opaque and expire when a pane or the application closes.

`send-text` does not add Enter. `send-keys` accepts one lowercase key name:
`enter`, `tab`, `esc`/`escape`, `backspace`, arrows, `home`, `end`, `page_up`,
`page_down`, `insert`, `delete`, `f1`–`f12`, `shift+tab`, `ctrl+a`–`ctrl+z`.
`run` uses the target's bracketed-paste mode and queues text plus Enter together.
The text must be one argument quoted for the calling shell. Input success means
queued; read again to confirm the command's result. Input is never retried
automatically, because a timed-out request might already have arrived.

Read snapshots cover the current viewport, including hidden panes and alternate
screens, without moving focus. They omit ANSI styling and trailing blank lines.
`--lines` selects the last 1–65535 lines (default 80), limited by viewport height.
This interface does not expose full scrollback or continuous output streaming.
Requests/responses have a 64 KiB limit. Failures return nonzero exit codes;
Windows API failures use `ok: false` JSON, while transport/argument failures and
macOS AppleScript failures explain the error on stderr.

The agent skill lives at [`.agents/skills/mostty/SKILL.md`](../.agents/skills/mostty/SKILL.md).
For agents that do not discover project skills, copy the `mostty` folder into
their skill directory. No additional dependency or background server is needed.

## Verification

Windows: build, then run `pwsh -NoProfile -File tools/agent-cli-test.ps1
-Executable <built-Mostty.exe>`. The test starts isolated instances under `tmp`
and checks discovery, hidden panes, Unicode, submit behavior, process routing,
and failures. It does not operate existing user panes.

macOS: the existing `AutomationTests.swift` suite exercises the JSON/AppleScript
entry point, hidden-pane command execution, line limits, and invalid requests.
The C ABI integration test also checks viewport extraction and buffer sizing.
Run `zig build test-macos-automation` on a macOS host for the automation tests,
and the normal `zig build test` step for the C ABI tests.
