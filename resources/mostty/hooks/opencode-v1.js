import { reporter } from "./report.mjs";

// shortcut: bind one local root session per pane; add explicit selection for shared servers.
export const Mostty = async ({ client }) => {
    if (!process.env.MOSTTY_PANE_ID) return {};
    const send = reporter("opencode");
    let session;
    return {
        event: async ({ event }) => {
            if (!["session.status", "permission.asked", "permission.replied", "session.error", "session.deleted"].includes(event.type)) return;
            const properties = event.properties;
            const id = properties?.sessionID || properties?.info?.id;
            if (!id) return;
            if (!session) {
                const response = await client.session.get({ path: { id } });
                if (!response.data || response.data.parentID) return;
                session = id;
                await send(id, "SessionStart");
            }
            if (session !== id) return;
            if (event.type === "session.status") {
                await send(id, properties.status.type === "idle" ? "Stop" : "UserPromptSubmit");
            } else if (event.type === "permission.asked") await send(id, "PermissionRequest");
            else if (event.type === "permission.replied") await send(id, "PostToolUse");
            else if (event.type === "session.error") await send(id, "Interrupt");
            else if (event.type === "session.deleted") { await send(id, "SessionEnd"); session = undefined; }
        },
    };
};
