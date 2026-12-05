//! Agent command grammar. Transport and terminal state belong to the host.
const std = @import("std");
pub const agents = @import("agent_state.zig");

pub const Request = struct {
    action: enum { list, get, new_tab, focus, split, input, close, resources, read, run, keys, agent },
    id: ?[]const u8 = null,
    direction: enum { right, down } = .right,
    text: []const u8 = "",
    directory: []const u8 = "",
    command: ?[]const u8 = null,
    lines: u16 = 80,
    agent: ?agents.Request = null,
};

pub const Command = struct {
    request: Request,
    tabs: bool = false,
    tab: ?[]const u8 = null,
    json: bool = false,
    watch: bool = false,
    hook: ?[]const u8 = null,
};

pub const help =
    \\Agent commands (Windows):
    \\  Mostty [--target-process PID] tab list [--json]
    \\  Mostty [--target-process PID] pane list [--tab TAB_ID] [--json]
    \\  Mostty pane get PANE_ID [--json]
    \\  Mostty pane read PANE_ID [--lines N] [--json]
    \\  Mostty pane send-text PANE_ID TEXT
    \\  Mostty pane send-keys PANE_ID KEY
    \\  Mostty pane run PANE_ID COMMAND
    \\  Mostty agent list
    \\  Mostty agent report --pane ID --name NAME --session ID --seq N --state STATE [--start] [--reason TEXT]
    \\  Mostty agent watch [--since REVISION]
    \\  Mostty agent hook NAME  (claude, codex, gemini, antigravity, pi, omp, opencode)
    \\Read returns the last N lines of the current viewport as UTF-8 text.
    \\Other commands return JSON. Keys: enter, tab, esc, backspace,
    \\up/down/left/right, home/end, page_up/page_down, insert/delete,
    \\f1..f12, shift+tab, ctrl+a..ctrl+z. Text/run takes one quoted argument.
    \\Input success means queued; read again to confirm execution.
    \\
;

pub fn parse(group: []const u8, args: anytype) !Command {
    const verb = args.next() orelse return error.MissingAgentCommand;
    if (std.mem.eql(u8, group, "agent")) {
        var result: Command = .{ .request = .{ .action = .agent, .agent = .{ .action = .list } } };
        if (std.mem.eql(u8, verb, "hook")) {
            result.hook = args.next() orelse return error.MissingAgentName;
            const names = [_][]const u8{ "claude", "codex", "gemini", "antigravity", "pi", "omp", "opencode" };
            var known = false;
            for (names) |name| {
                if (std.mem.eql(u8, result.hook.?, name)) known = true;
            }
            if (!known) return error.UnknownAgentName;
            if (args.next() != null) return error.UnexpectedAgentArgument;
            return result;
        }
        if (std.mem.eql(u8, verb, "watch")) {
            result.watch = true;
        } else if (std.mem.eql(u8, verb, "report")) {
            result.request.agent.?.action = .report;
            result.request.agent.?.report = .{ .name = "", .session = "", .sequence = 0, .state = .unknown };
        } else if (!std.mem.eql(u8, verb, "list")) return error.UnknownAgentCommand;
        while (args.next()) |option| {
            if (std.mem.eql(u8, option, "--json")) continue;
            if (std.mem.eql(u8, option, "--start") and result.request.agent.?.action == .report) {
                result.request.agent.?.report.?.start = true;
                continue;
            }
            const value = args.next() orelse return error.MissingAgentOptionValue;
            if (std.mem.eql(u8, option, "--since") and result.watch) {
                result.request.agent.?.action = .events;
                result.request.agent.?.since = try std.fmt.parseInt(u64, value, 10);
            } else if (result.request.agent.?.action == .report) {
                const report = &result.request.agent.?.report.?;
                if (std.mem.eql(u8, option, "--pane")) result.request.id = value else if (std.mem.eql(u8, option, "--name")) report.name = value else if (std.mem.eql(u8, option, "--session")) report.session = value else if (std.mem.eql(u8, option, "--seq")) report.sequence = try std.fmt.parseInt(u64, value, 10) else if (std.mem.eql(u8, option, "--state")) report.state = std.meta.stringToEnum(agents.State, value) orelse return error.InvalidAgentState else if (std.mem.eql(u8, option, "--reason")) report.reason = value else return error.UnexpectedAgentArgument;
            } else return error.UnexpectedAgentArgument;
        }
        if (result.request.agent.?.action == .report) {
            if (result.request.id == null) return error.MissingPaneId;
            result.request.agent.?.id = result.request.id;
            const report = result.request.agent.?.report.?;
            if (report.name.len == 0 or report.session.len == 0 or report.sequence == 0) return error.InvalidAgentReport;
        }
        return result;
    }
    var result: Command = .{ .request = .{ .action = .list } };
    result.tabs = std.mem.eql(u8, group, "tab");
    if (result.tabs) {
        if (!std.mem.eql(u8, verb, "list")) return error.UnknownAgentCommand;
    } else if (!std.mem.eql(u8, verb, "list")) {
        result.request.action = if (std.mem.eql(u8, verb, "send-text")) .input else if (std.mem.eql(u8, verb, "send-keys")) .keys else if (std.mem.eql(u8, verb, "run")) .run else if (std.mem.eql(u8, verb, "read")) .read else if (std.mem.eql(u8, verb, "get")) .get else return error.UnknownAgentCommand;
        result.request.id = args.next() orelse return error.MissingPaneId;
        if (result.request.id.?.len == 0 or std.mem.startsWith(u8, result.request.id.?, "--")) return error.MissingPaneId;
        if (result.request.action == .input or result.request.action == .run) {
            result.request.text = args.next() orelse return error.MissingText;
        }
    }
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            result.json = true;
        } else if (std.mem.eql(u8, arg, "--lines") and result.request.action == .read) {
            result.request.lines = std.fmt.parseInt(u16, args.next() orelse return error.MissingLineCount, 10) catch return error.InvalidLineCount;
            if (result.request.lines == 0) return error.InvalidLineCount;
        } else if (std.mem.eql(u8, arg, "--tab") and result.request.action == .list and !result.tabs) {
            result.tab = args.next() orelse return error.MissingTabId;
        } else if (result.request.action == .keys and result.request.text.len == 0) {
            result.request.text = arg;
        } else return error.UnexpectedAgentArgument;
    }
    if (result.request.action == .keys and result.request.text.len == 0) return error.MissingKey;
    return result;
}

pub fn hookRequest(a: std.mem.Allocator, name: []const u8, pane: []const u8, input: []const u8, sequence: u64) !?Request {
    const Hook = struct {
        hook_event_name: []const u8 = "",
        session_id: []const u8 = "",
        hookEventName: []const u8 = "",
        conversationId: []const u8 = "",
        notification_type: []const u8 = "",
        tool_name: []const u8 = "",
        toolName: []const u8 = "",
        fullyIdle: bool = false,
    };
    const parsed = try std.json.parseFromSlice(Hook, a, input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    var hook = parsed.value;
    if (std.mem.eql(u8, name, "antigravity")) {
        hook.hook_event_name = hook.hookEventName;
        hook.session_id = hook.conversationId;
        hook.tool_name = hook.toolName;
        if (std.mem.eql(u8, hook.hook_event_name, "PostInvocation")) return null;
        if (std.mem.eql(u8, hook.hook_event_name, "PreInvocation")) hook.hook_event_name = "UserPromptSubmit";
        if (std.mem.eql(u8, hook.hook_event_name, "Stop") and !hook.fullyIdle) hook.hook_event_name = "UserPromptSubmit";
    }
    if (std.mem.eql(u8, name, "gemini")) {
        if (std.mem.eql(u8, hook.hook_event_name, "BeforeAgent")) hook.hook_event_name = "UserPromptSubmit";
        if (std.mem.eql(u8, hook.hook_event_name, "AfterAgent")) hook.hook_event_name = "Stop";
        if (std.mem.eql(u8, hook.hook_event_name, "BeforeTool")) hook.hook_event_name = "PreToolUse";
        if (std.mem.eql(u8, hook.hook_event_name, "AfterTool")) hook.hook_event_name = "PostToolUse";
        if (std.mem.eql(u8, hook.notification_type, "ToolPermission")) hook.notification_type = "permission_prompt";
    }
    const state: agents.State = if (std.mem.eql(u8, hook.hook_event_name, "SessionStart")) .unknown else if (std.mem.eql(u8, hook.hook_event_name, "SessionEnd")) .exited else if (std.mem.eql(u8, hook.hook_event_name, "Stop")) .done else if (std.mem.eql(u8, hook.hook_event_name, "PermissionRequest")) .waiting else if (std.mem.eql(u8, hook.hook_event_name, "Interrupt") or std.mem.eql(u8, hook.hook_event_name, "StopFailure")) .unknown else if (std.mem.eql(u8, hook.hook_event_name, "Notification")) blk: {
        if (!std.mem.eql(u8, hook.notification_type, "permission_prompt") and !std.mem.eql(u8, hook.notification_type, "elicitation_dialog")) return null;
        break :blk .waiting;
    } else if (std.mem.eql(u8, hook.hook_event_name, "UserPromptSubmit") or std.mem.eql(u8, hook.hook_event_name, "PreToolUse") or std.mem.eql(u8, hook.hook_event_name, "PostToolUse")) blk: {
        break :blk if (std.mem.eql(u8, hook.hook_event_name, "PreToolUse") and (std.mem.eql(u8, hook.tool_name, "AskUserQuestion") or std.mem.eql(u8, hook.tool_name, "ask_question") or std.mem.eql(u8, hook.tool_name, "ask_user"))) .waiting else .working;
    } else return null;
    const permission = std.mem.eql(u8, hook.hook_event_name, "PermissionRequest") or std.mem.eql(u8, hook.notification_type, "permission_prompt");
    return .{ .action = .agent, .id = pane, .agent = .{ .action = .report, .id = pane, .report = .{ .name = name, .session = hook.session_id, .sequence = sequence, .state = state, .start = std.mem.eql(u8, hook.hook_event_name, "SessionStart"), .reason = if (state == .waiting) (if (permission) "permission" else "question") else "" } } };
}

pub fn hookOsc(a: std.mem.Allocator, name: []const u8, input: []const u8) !?[]const u8 {
    const request = (try hookRequest(a, name, "", input, 1)) orelse return null;
    const report = request.agent.?.report.?;
    const state = switch (report.state) {
        .unknown => "idle",
        .working => "working",
        .waiting => "blocked",
        .done => "done",
        .exited => "clear",
        else => unreachable,
    };
    const permission = std.mem.eql(u8, report.reason, "permission");
    return try std.fmt.allocPrint(a, "\x1b]7501;state={s}:app={s}{s}\x1b\\", .{ state, name, if (report.state == .waiting) (if (permission) ":kind=permission" else ":kind=question") else "" });
}

fn bridgeResult(a: std.mem.Allocator, value: anytype, buf: [*]u8, cap: usize) usize {
    const encoded = std.json.Stringify.valueAlloc(a, value, .{}) catch return 0;
    if (encoded.len > cap) return 0;
    @memcpy(buf[0..encoded.len], encoded);
    return encoded.len;
}
export fn mostty_agent_cli_parse(ptr: [*]const u8, len: usize, buf: [*]u8, cap: usize) usize {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (len > 65536) return 0;
    const parsed = std.json.parseFromSlice([]const []const u8, a, ptr[0..len], .{}) catch return 0;
    const Args = struct {
        values: []const []const u8,
        pub fn next(self: *@This()) ?[]const u8 {
            if (self.values.len == 0) return null;
            const value = self.values[0];
            self.values = self.values[1..];
            return value;
        }
    };
    var args: Args = .{ .values = parsed.value };
    const command = parse("agent", &args) catch |err| return bridgeResult(a, .{ .ok = false, .@"error" = @errorName(err) }, buf, cap);
    return bridgeResult(a, .{ .ok = true, .command = command }, buf, cap);
}
export fn mostty_agent_hook_request(name: [*]const u8, name_len: usize, pane: [*]const u8, pane_len: usize, ptr: [*]const u8, len: usize, buf: [*]u8, cap: usize) usize {
    if (len > 65536) return 0;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = pane;
    _ = pane_len;
    const report = hookOsc(a, name[0..name_len], ptr[0..len]) catch return 0;
    return bridgeResult(a, report, buf, cap);
}

pub fn keyBytes(name: []const u8, app_cursor: bool, buffer: *[16]u8) ![]const u8 {
    const keys = @import("terminal/key_encode.zig");
    if (std.mem.eql(u8, name, "shift+tab")) return "\x1b[Z";
    if (std.mem.startsWith(u8, name, "ctrl+") and name.len == 6 and name[5] >= 'a' and name[5] <= 'z') {
        buffer[0] = name[5] - 'a' + 1;
        return buffer[0..1];
    }
    const key = if (std.mem.eql(u8, name, "esc")) keys.Key.escape else std.meta.stringToEnum(keys.Key, name) orelse return error.UnknownKey;
    return keys.encodeKey(key, 0, app_cursor, buffer);
}

test "agent parser requires explicit targets and rejects unsupported options" {
    const Args = struct {
        values: []const []const u8,
        pub fn next(self: *@This()) ?[]const u8 {
            if (self.values.len == 0) return null;
            const value = self.values[0];
            self.values = self.values[1..];
            return value;
        }
    };
    var args: Args = .{ .values = &.{ "read", "123:456:1", "--lines", "12" } };
    const command = try parse("pane", &args);
    try std.testing.expectEqual(@as(u16, 12), command.request.lines);
    args.values = &.{"read"};
    try std.testing.expectError(error.MissingPaneId, parse("pane", &args));
    args.values = &.{ "read", "id", "--lines", "0" };
    try std.testing.expectError(error.InvalidLineCount, parse("pane", &args));
    args.values = &.{ "send-text", "id", "中文\"\n", "extra" };
    try std.testing.expectError(error.UnexpectedAgentArgument, parse("pane", &args));
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("\x03", try keyBytes("ctrl+c", false, &buffer));
    try std.testing.expectEqualStrings("\x1bOA", try keyBytes("up", true, &buffer));
    try std.testing.expectError(error.UnknownKey, keyBytes("control+oops", false, &buffer));
}

test "hook payloads map lifecycle and ignore unrelated notifications without copying prompts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = .{
        .{ "SessionStart", agents.State.unknown },      .{ "UserPromptSubmit", agents.State.working },
        .{ "PermissionRequest", agents.State.waiting }, .{ "PostToolUse", agents.State.working },
        .{ "Stop", agents.State.done },                 .{ "SessionEnd", agents.State.exited },
    };
    inline for (cases) |case| {
        const json = try std.fmt.allocPrint(a, "{{\"hook_event_name\":\"{s}\",\"session_id\":\"session\",\"prompt\":\"private\"}}", .{case[0]});
        const request = (try hookRequest(a, "codex", "pane", json, 1)).?;
        try std.testing.expectEqual(case[1], request.agent.?.report.?.state);
        try std.testing.expectEqualStrings("", request.text);
    }
    try std.testing.expectEqual(@as(?Request, null), try hookRequest(a, "claude", "pane", "{\"hook_event_name\":\"Notification\",\"session_id\":\"s\",\"notification_type\":\"idle_prompt\"}", 1));
    const gemini = (try hookRequest(a, "gemini", "pane", "{\"hook_event_name\":\"Notification\",\"session_id\":\"s\",\"notification_type\":\"ToolPermission\"}", 1)).?;
    try std.testing.expectEqual(agents.State.waiting, gemini.agent.?.report.?.state);
    const background = (try hookRequest(a, "antigravity", "pane", "{\"hookEventName\":\"Stop\",\"conversationId\":\"s\",\"fullyIdle\":false}", 1)).?;
    try std.testing.expectEqual(agents.State.working, background.agent.?.report.?.state);
    const settled = (try hookRequest(a, "antigravity", "pane", "{\"hookEventName\":\"Stop\",\"conversationId\":\"s\",\"fullyIdle\":true}", 2)).?;
    try std.testing.expectEqual(agents.State.done, settled.agent.?.report.?.state);
    try std.testing.expectEqual(@as(?Request, null), try hookRequest(a, "antigravity", "pane", "{\"hookEventName\":\"PostInvocation\",\"conversationId\":\"s\"}", 1));
}

test "hook encoder maps permission and question waits without inspecting prompt content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\x1b]7501;state=blocked:app=claude:kind=question\x1b\\", (try hookOsc(a, "claude", "{\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"AskUserQuestion\",\"prompt\":\"PermissionRequest\"}")).?);
    try std.testing.expectEqualStrings("\x1b]7501;state=blocked:app=gemini:kind=permission\x1b\\", (try hookOsc(a, "gemini", "{\"hook_event_name\":\"Notification\",\"notification_type\":\"ToolPermission\"}")).?);
}
