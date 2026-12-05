import { spawn } from "node:child_process";
import { openSync, writeSync, closeSync } from "node:fs";

// Serialize submissions so simultaneous extension callbacks retain event order.
export function reporter(name) {
    let pending = Promise.resolve();
    return (session, event, extra = {}) => {
        if (!process.env.MOSTTY_PANE_ID || !session) return Promise.resolve();
        const payload = JSON.stringify({ hook_event_name: event, session_id: session, ...extra });
        pending = pending.then(() => new Promise((resolve) => {
            const executable = process.env.MOSTTY_EXECUTABLE || (process.platform === "darwin"
                ? "/Applications/Mostty.app/Contents/MacOS/Mostty" : "Mostty.exe");
            const child = spawn(executable, ["agent", "hook", name], {
                windowsHide: true, stdio: ["pipe", "pipe", "pipe"], timeout: 5000,
            });
            let diagnostics = "";
            let report = "";
            child.stdout.setEncoding("utf8").on("data", (text) => { report = (report + text).slice(0, 4096); });
            child.stderr.setEncoding("utf8").on("data", (text) => { diagnostics = (diagnostics + text).slice(-1024); });
            child.stdin.on("error", () => {});
            child.on("error", (error) => { console.error(`Mostty hook: ${error.message}`); resolve(); });
            child.on("close", (code) => {
                if (code !== 0) console.error(`Mostty hook: ${diagnostics || `exit ${code}`}`);
                else if (report) {
                    try {
                        const tty = openSync(process.platform === "win32" ? "\\\\.\\CONOUT$" : "/dev/tty", "w");
                        try { writeSync(tty, report); } finally { closeSync(tty); }
                    } catch (error) { console.error(`Mostty hook: ${error.message}`); }
                }
                resolve();
            });
            child.stdin.end(payload);
        }));
        return pending;
    };
}
