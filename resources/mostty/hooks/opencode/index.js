import { Plugin } from "@opencode/plugin";
import { reporter } from "../report.mjs";

export default Plugin.define({
    id: "mostty-status",
    setup(ctx) {
        if (!process.env.MOSTTY_PANE_ID) return;
        const send = reporter("opencode");
        const controller = new AbortController();
        // shortcut: bind one local root session per pane; add explicit selection for shared servers.
        let session;
        void (async () => {
            const types = ["session.execution.started", "session.execution.failed", "session.execution.interrupted",
                "session.status", "permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled", "session.deleted"];
            for await (const event of ctx.event.subscribe({ types, signal: controller.signal })) {
                if (controller.signal.aborted) break;
                const data = event.data;
                const id = data?.sessionID || data?.form?.sessionID;
                if (!id) continue;
                if (!session) {
                    const info = await ctx.session.get({ sessionID: id });
                    if (controller.signal.aborted) break;
                    if (info.parentID) continue;
                    session = id;
                    await send(id, "SessionStart");
                }
                if (controller.signal.aborted) break;
                if (session !== id) continue;
                if (event.type === "session.status") await send(id, data.status.type === "idle" ? "Stop" : "UserPromptSubmit");
                else if (["permission.asked", "form.created"].includes(event.type)) await send(id, "PermissionRequest");
                else if (["session.execution.failed", "session.execution.interrupted"].includes(event.type)) await send(id, "Interrupt");
                else if (event.type === "session.deleted") { await send(id, "SessionEnd"); session = undefined; }
                else await send(id, "UserPromptSubmit");
            }
        })().catch((error) => {
            if (!controller.signal.aborted) console.error(`Mostty events: ${error.message}`);
        });
        return async () => {
            controller.abort();
            if (session) await send(session, "SessionEnd");
        };
    },
});
