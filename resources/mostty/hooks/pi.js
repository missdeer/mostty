import { reporter } from "./report.mjs";

export default function mostty(pi) {
    const send = reporter("pi");
    const on = (event, stateEvent) => pi.on(event, (_event, ctx) => send(ctx.sessionManager.getSessionId(), stateEvent));
    on("session_start", "SessionStart");
    on("agent_start", "UserPromptSubmit");
    // agent_end can precede retries or compaction; only settled means finished.
    on("agent_settled", "Stop");
    on("ui_prompt_start", "PermissionRequest");
    on("ui_prompt_end", "PostToolUse");
    on("session_shutdown", "SessionEnd");
}
