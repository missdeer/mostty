# Agent hooks: installation and status

Mostty accepts lifecycle reports without reading prompts or guessing activity from
terminal output. Hooks emit OSC 7501 on Windows and macOS. Each pane supports
64 hierarchical program records, with a journal of 64 changes per Mostty process.
Native OSC 7501 programs need no hooks. OSC 7577 restart recovery is documented
in the repository's `docs/program-protocols.md`.

## Deploy Mostty first

Build the updated application, stop the old application when convenient, and
install the new executable **with its resources**. On Windows keep `share/mostty`
beside `Mostty.exe`, or next to its `bin` directory. On macOS install the complete
`Mostty.app`; resources live in `Contents/Resources/mostty`.

Open new tabs/panes after updating. Existing shells do not acquire new environment
variables. Check `$env:MOSTTY_PANE_ID` in PowerShell or `$MOSTTY_PANE_ID` in a POSIX
shell. The value must match `Mostty pane list`. Do not copy an ID from another pane.
Hooks inherit this value automatically. Outside Mostty the native hook command
does nothing. Native OSC 7501 reports work through SSH without these adapters.
Bundled adapters need installation on the reporting host. Never forward
`OSC7577_TOKEN` to a remote machine.

Set `MOSTTY_EXECUTABLE` to the absolute native executable path for the Pi, OMP and
OpenCode extensions. If unset, they use `Mostty.exe` from PATH on Windows, or
`/Applications/Mostty.app/Contents/MacOS/Mostty` on macOS. Keep this variable in the
shell/launcher that starts the agent, not only in the observer terminal.

## Observe state

```text
Mostty agent list
Mostty agent watch
Mostty agent watch --since 42
Mostty --target-process PID agent watch
```

The last form selects a Windows process when more than one Mostty is running.
`list` returns JSON with `revision` and `items`. Each item has pane `id`, `name`,
`session`, `sequence`, `state`, `reason`, `record_id`, `title`, `message`, `progress`.
Join its ID to `pane list` for tab/title; record identity is `(id, record_id)`.
OSC records have no vendor session ownership; sequence is a local revision.
Unhooked panes report `unknown` with empty name/session.

`watch` emits one initial snapshot, then one NDJSON object per retained event:
`{"revision":43,"removed":false,"agent":{"id":"...","state":"working",...}}`.
It polls the small event journal every 250 ms, without reading terminal text.
`--since` skips the initial snapshot. Store the last event revision to reconnect.
The journal retains 64 events and returns at most 16 per read. A gap stops watch
with `AgentEventGapResnapshotRequired`; restart without `--since`. Revisions are
valid only for that running application instance. Closing a pane publishes an
`exited` event with `removed:true`, then removes its list entry.

| State | Meaning |
| --- | --- |
| `unknown` | Unreported pane placeholder (or legacy CLI report) |
| `idle` | Session started or interrupted; waiting for the next instruction |
| `working` | Agent is executing or has automatic/background continuation |
| `blocked` | Hook reported a permission or interactive user-input wait |
| `done` | Agent reported the current turn finished; success is not implied |
| `error` | A native program reported failure |

These are hook states, not process-liveness measurements. A forced kill, a missing
exit hook, or a reporting failure can leave the last state visible until the next
report or pane close. OSC 133 A clears working/blocked; SessionEnd clears the
root and its children. Done/error survive shell prompts. State is exposed through
the CLI; this change does not add tab-bar badges or task notifications.

## Claude Code, Codex, Gemini CLI and Antigravity CLI

All four use command hooks with JSON on stdin. Use the configuration generator
beside this guide; it prints a fragment and does not edit existing configuration.

Windows, PowerShell 7:

```powershell
& 'C:/Apps/Mostty/share/mostty/Get-MosttyHookConfig.ps1' `
  -Agent claude -Executable 'C:/Apps/Mostty/bin/Mostty.exe'
```

Choose `claude`, `codex`, `gemini`, or `antigravity`. The Windows fragment calls
`Invoke-MosttyAgentHook.ps1` through `pwsh`: it explicitly forwards stdin and waits
for the GUI-subsystem executable. Direct PowerShell pipelines to `Mostty.exe`
are not a reliable hook transport. Keep both scripts at their deployed paths.
The wrapper is compatible with Windows PowerShell 5.1 too; the generated command
uses `pwsh`, so replace that executable with `powershell.exe` when required.

The generator also accepts `-Platform macos -Executable
'/Applications/Mostty.app/Contents/MacOS/Mostty'`, producing direct native commands.
Without PowerShell on macOS, create the equivalent entries using this pattern:

```json
{
  "hooks": {
    "SessionStart": [{"hooks": [{"type": "command", "command": "'/Applications/Mostty.app/Contents/MacOS/Mostty' agent hook claude", "timeout": 3}]}]
  }
}
```

Repeat the handler for the events below, using the correct agent name. Shell-hook
paths containing apostrophes need shell quoting; the generator rejects those
paths rather than guessing. Use a path without apostrophes for generated hooks.
On Windows the generator also rejects shell expansion characters in paths;
spaces are supported.

| Agent | Config location | Events to install |
| --- | --- | --- |
| Claude Code | `~/.claude/settings.json` or project `.claude/settings.local.json` | SessionStart, UserPromptSubmit, PreToolUse, PermissionRequest, PostToolUse, Stop, SessionEnd, StopFailure, Notification |
| Codex | `$CODEX_HOME/hooks.json` (default `~/.codex/hooks.json`) or trusted project `.codex/hooks.json` | SessionStart, UserPromptSubmit, PreToolUse, PermissionRequest, PostToolUse, Stop, SessionEnd, Interrupt |
| Gemini CLI | `~/.gemini/settings.json` or project `.gemini/settings.json` | SessionStart, BeforeAgent, BeforeTool, AfterTool, AfterAgent, SessionEnd, Notification |
| Antigravity CLI | `~/.gemini/config/hooks.json` or project `.agents/hooks.json` | SessionStart, PreInvocation, PreToolUse, PostToolUse, Stop |

Append handler groups to existing event arrays; **do not replace your existing
hooks or whole settings file**. Back up the config first. Inspect the generated
commands and absolute paths. Restart the agent inside a new Mostty pane. Review
new Codex hooks in `/hooks` and trust them before expecting reports. Use the
agent's hook inspection UI to confirm entries loaded. Avoid installing the same
integration at both user and project scope.

Claude Notification should match `permission_prompt|elicitation_dialog`; Gemini
Notification should match `ToolPermission`. Permission events report blocked;
subsequent tool events restore working. AskUserQuestion/ask_question/ask_user tool
starts also report blocked. SessionStart reports idle, Stop or
AfterAgent reports done, SessionEnd clears status. Keep reporting hooks
synchronous: asynchronous SessionStart can arrive after later events.

Antigravity has a different schema: add the generated `mostty-status` top-level
group directly to `hooks.json`, **without a `hooks` wrapper**. SessionStart,
PreInvocation and Stop take flat handler arrays, whereas tool events contain
matcher groups with `hooks` arrays. For example on macOS:

```json
{
  "mostty-status": {
    "SessionStart": [{"type":"command","command":"'/Applications/Mostty.app/Contents/MacOS/Mostty' agent hook antigravity","timeout":3}],
    "PreInvocation": [{"type":"command","command":"'/Applications/Mostty.app/Contents/MacOS/Mostty' agent hook antigravity","timeout":3}],
    "Stop": [{"type":"command","command":"'/Applications/Mostty.app/Contents/MacOS/Mostty' agent hook antigravity","timeout":3}]
  }
}
```

Antigravity Stop reports done only with `fullyIdle:true`; otherwise it remains
working. PostInvocation is ignored because it is only one model invocation.
Its documented hook set has no SessionEnd or permission-prompt event: exit and
permission-wait reporting are therefore partial (ask_question waits are covered).
Hooks in `~/.gemini/antigravity-cli/settings.json` are not loaded.

Gemini AfterAgent may precede continuation requested by another validation hook;
the next BeforeAgent restores working. SessionEnd is best effort. These events
cannot certify success or absolutely settled state when other hooks intervene.

## Pi Agent and OhMyPi

Keep the bundled `hooks` directory intact, because entry files import
`report.mjs`. Load only the desired entry, not every adapter at once:

```text
pi -e /absolute/path/to/mostty/hooks/pi.js
omp -e /absolute/path/to/mostty/hooks/omp.js
```

For persistent deployment add the absolute entry path to the agent's existing
`extensions` array in its settings/config, preserving other entries. Pi also
discovers `~/.pi/agent/extensions/` and project `.pi/extensions/`; OMP discovers
`~/.omp/agent/extensions/` and project `.omp/extensions/`. Named OMP profiles have
their own agent directory. If copying into discovery directories, put the entry
and `report.mjs` together and do not copy unrelated `.js` adapters there.

Pi uses SessionStart, agent_start, **agent_settled**, ui_prompt_start/end and
session_shutdown. It deliberately does not treat agent_end as completion, since
retries, compaction or queued follow-ups can still run. This requires a Pi release
that exposes agent_settled and ui_prompt events. The current upstream package is
`@earendil-works/pi-coding-agent`; older distributions may use a different name.

OMP checks `ctx.agent.kind === "main"`, so subagents cannot overwrite the pane's
main state. agent_end is done only without `willContinue` or `awaitingAsyncWork`.
session_switch reports idle for the new session. The documented ExtensionAPI
does not expose Pi's ui_prompt events; this adapter does not claim reliable
permission/user-input waiting for OMP.

## OpenCode

Use a **local terminal-owned server with one root session per pane**. Remote or
shared servers do not reliably inherit the calling pane's identity. The adapters
bind to the first observed root session and ignore child/other sessions. Restart
OpenCode when switching the pane to another root session. Do not load both APIs.

For OpenCode V2 add its plugin directory to the existing `plugins` array in
`opencode.json(c)`:

```json
{"plugins": ["/absolute/path/to/mostty/hooks/opencode"]}
```

It uses the installed `@opencode/plugin` API and public event stream. Busy/retry
status means working; idle means done; permissions/forms mean blocked; execution
error/interruption means idle. Cleanup reports SessionEnd. Session ownership
is checked through the native session API before emitting status.

For V1 copy `opencode-v1.js` and `report.mjs` together into project
`.opencode/plugins/` or `~/.config/opencode/plugins/`. The V1 event plugin checks
session parentID and uses session.status and permission events. It has no reliable
process-exit hook; pane closure still removes state. V1 and V2 plugins are not
interchangeable. No extra npm dependency is added by Mostty.

## Custom agents and failure behavior

New integrations should emit OSC 7501 directly. The following private CLI
remains for compatibility; its session checks do not apply to OSC records.

```text
Mostty agent report --pane PANE_ID --name custom --session SESSION_ID --seq 100 --state unknown --start
Mostty agent report --pane PANE_ID --name custom --session SESSION_ID --seq 101 --state working
Mostty agent report --pane PANE_ID --name custom --session SESSION_ID --seq 102 --state waiting --reason permission
```

Sequence numbers must strictly increase for the pane, including a new owner.
Legacy callers supply their own sequence numbers.
`--start` claims ownership; all subsequent reports must match name and session.
Stale events and wrong sessions fail without changing state. Text fields are
UTF-8, at most 128 bytes, without control characters. Prompts/tool arguments,
transcripts and model responses are ignored and never stored in status records.

The Windows native hook encoder writes OSC to stdout; bundled adapters relay it
to the controlling console. macOS writes to `/dev/tty`. Reporting failures exit 1 (nonblocking warning),
never the agent-reserved blocking code 2. Generic CLI errors may use code 2.
There are no automatic input/report retries after a timeout. The JS reporter
serializes callbacks and uses a five-second child timeout. The Windows wrapper
waits at most ten seconds; hook configuration uses three seconds to keep agent
latency bounded. Inspect stderr on failures. Later valid OSC reports replace
the record even if SessionStart was missed.

To uninstall, remove only the Mostty handler entries / mostty-status group, or
the Pi/OMP extension path / OpenCode plugin entry, then restart that agent.
Keep scripts until no configuration references them.

## Verification and sources

Windows checks: `pwsh -NoProfile -File tools/agent-cli-test.ps1` and
`pwsh -NoProfile -File tools/agent-hook-config-test.ps1` from the repository.
Shared checks: `zig test src/agent_cli.zig`. macOS checks:
`zig build test-macos-automation` and `zig build test` on a macOS host.
The Windows acceptance test exercises synthetic lifecycle payloads through a live
Mostty pane and its event stream; it does not assert real agent-vendor integration.

Contracts checked against primary documentation on 2026-12-04:
[Claude Code](https://code.claude.com/docs/en/hooks),
[Codex](https://learn.chatgpt.com/docs/hooks),
[Gemini CLI](https://geminicli.com/docs/hooks/reference/),
[Antigravity](https://antigravity.google/docs/hooks),
[Pi](https://github.com/badlogic/pi-mono/blob/main/packages/coding-agent/docs/extensions.md),
[OMP](https://github.com/can1357/oh-my-pi/blob/main/docs/extensions.md),
[OpenCode V2](https://opencode.ai/docs/build/plugins/server/),
[OpenCode V1](https://opencode.ai/v1/docs/plugins/).
