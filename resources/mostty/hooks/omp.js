import { reporter } from "./report.mjs";

export default function mostty(omp) {
    const send = reporter("omp");
    const bind = (event, map) => omp.on(event, (data, ctx) => {
        if (ctx.agent.kind !== "main") return;
        return send(ctx.sessionManager.getSessionId(), map(data));
    });
    bind("session_start", () => "SessionStart");
    bind("session_switch", () => "SessionStart");
    bind("agent_start", () => "UserPromptSubmit");
    // shortcut: OMP has no documented ui_prompt events; add waiting when available.
    bind("agent_end", (event) => event.willContinue || event.awaitingAsyncWork ? "UserPromptSubmit" : "Stop");
    bind("session_shutdown", () => "SessionEnd");
}
