# Program status and resume

Mostty supports [Program Status (OSC 7501)](https://www.superlogical.com/rex/docs/build/program-status)
and [Program Resume (OSC 7577)](https://www.superlogical.com/rex/docs/build/program-resume).
Programs report through their terminal without a Mostty-specific CLI.

## Status

Send `ESC ] 7501 ; state=working:app=build ST`; ST is BEL or ESC followed by
backslash. Query `OSC 7501 ; ? ST` receives `OSC 7501 ; ? ST`.
States are `idle`, `working`, `blocked`, `done`, `error`. `state=clear` removes
the addressed record and its descendants; missing `id` addresses the root.
Each report replaces all fields. Child records inherit the nearest ancestor's
app. `msg` and `title` are base64 UTF-8 single-line text, never markup.

Each pane holds 64 records, evicting the least recently updated at capacity.
OSC 133 A clears working/blocked; done/error survive. RIS clears all status;
DECSTR and screen switches do not. There is no heartbeat. Shell exit closes the
pane under the existing host lifecycle, removing its status surface.

`agent list/watch` expose pane `id`, `record_id`, effective app `name`, blocked
kind `reason`, `title`, `message`, and `progress`. Identify a record by
`(id, record_id)`. `sequence` is a local update revision, and OSC `session` is
empty. Unreported panes initially have an `unknown` placeholder; cleared panes
can have no records. Watch removals include clear, expiry, eviction, reset and
pane close. Events contain raw app values; resnapshot to resolve inheritance.
The existing 64-change journal and 64 KiB response limit apply.

Bundled hooks emit OSC 7501 without retaining prompts/tool arguments.
SessionStart/interruption maps to idle, permission/question waits to blocked,
completion to done, SessionEnd to clear. Windows `agent hook` encodes to stdout;
its PowerShell/JS adapter forwards to the controlling console. macOS writes to
`/dev/tty`, keeping captured hook stdout free of protocol bytes.
Use native OSC support without also installing adapters. The old `agent report`
CLI retains its original session/sequence checks for compatibility.

## Restart recovery

Every new non-elevated pane receives a fresh random `OSC7577_TOKEN`, replacing
any inherited token. Reports carry `pid`, Unix `time`, individually base64
encoded `argv` elements, optional absolute base64 `cwd`, and final `mac`.
The MAC is SHA-256 of the exact preceding body, a colon, and the token.
Mostty checks authentication before decoding, allows 60 seconds of clock skew,
and ignores timestamps earlier than an owner's last accepted report.
Authenticated invalid updates remove that owner's record; invalid MAC/time
changes nothing. Resume has no query/reply. Limits are 4096 bytes including
framing, 64 arguments, and 64 distinct owners per pane lifetime.

A pane stores its latest accepted command. Programs must send authenticated
`clear=1` when intentionally finished; process-tree monitoring is not implemented.
Never forward the token over SSH or to restricted children. A reporting program
should remove it from all children. The token and environment are never saved.

Accepted records are written atomically. Windows uses account-bound DPAPI under
`%LOCALAPPDATA%/Mostty/Resume`; macOS uses an owner-checked 0700 directory and
0600 files under `~/Library/Application Support/Mostty/Resume`. Root/elevated
processes neither advertise nor restore resume.

On restart, records from dead Mostty processes are claimed before launching;
live instances' records are left alone. Each command opens in a new tab as the
first PTY process. Arguments stay data through Windows CRT quoting or POSIX
execve. Reported cwd must exist. Otherwise the normal new-terminal directory
applies. Recovery uses the current application environment/PATH without running
shell startup files. A resumed program should report again on startup; consumed
records are not retried if startup fails or the program does not report again.

Application quit preserves records; intentionally closing individual panes/tabs
removes theirs. Original splits, screen contents and shell state are not restored.
The hook adapters only report status; they do not invent resume commands for
agents that have not adopted OSC 7577.

Windows: `tools/agent-cli-test.ps1 -Executable <built-Mostty.exe>` verifies hook
status, watch removals, crash/restart recovery, literal arguments, authenticated
cwd and explicit-close cleanup in isolated instances under `tmp`.
`tools/ResumeProbe.ps1` is its reporting-program fixture. Core tests cover
framing, resets, hierarchy, text validation, hashes and clock/replay checks.
macOS runtime checks require a macOS host.
