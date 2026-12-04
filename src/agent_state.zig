//! UI-thread-owned hook state and a bounded replay journal, shared by both hosts.
const std = @import("std");
pub const State = enum { unknown, working, waiting, done, exited };
pub const Report = struct {
    name: []const u8,
    session: []const u8,
    sequence: u64,
    state: State,
    start: bool = false,
    reason: []const u8 = "",
};
pub const Request = struct {
    action: enum { list, report, events },
    id: ?[]const u8 = null,
    report: ?Report = null,
    since: u64 = 0,
};
pub const View = struct { id: []const u8, name: []const u8, session: []const u8, sequence: u64, state: State, reason: []const u8 };
pub const Event = struct { revision: u64, removed: bool, agent: View };
pub const Response = struct {
    ok: bool = true,
    @"error": ?[]const u8 = null,
    revision: u64 = 0,
    gap: bool = false,
    items: []const View = &.{},
    events: []const Event = &.{},
};
const Text = struct {
    bytes: [128]u8 = @splat(0),
    len: usize = 0,
    fn init(value: []const u8) !Text {
        if (value.len > 128 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidAgentText;
        for (value) |c| if (c < 32 or c == 127) return error.InvalidAgentText;
        var result: Text = .{};
        @memcpy(result.bytes[0..value.len], value);
        result.len = value.len;
        return result;
    }
    fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
};
const Entry = struct {
    id: Text,
    name: Text = .{},
    session: Text = .{},
    reason: Text = .{},
    sequence: u64 = 0,
    state: State = .unknown,
    fn view(self: *const Entry) View {
        return .{ .id = self.id.slice(), .name = self.name.slice(), .session = self.session.slice(), .reason = self.reason.slice(), .sequence = self.sequence, .state = self.state };
    }
};
const Change = struct { revision: u64, removed: bool, entry: Entry };
pub const Store = struct {
    entries: std.ArrayList(Entry) = .empty,
    journal: [64]Change = undefined,
    revision: u64 = 0,
    pub fn deinit(self: *Store, a: std.mem.Allocator) void {
        self.entries.deinit(a);
    }
    fn record(self: *Store, entry: Entry, removed: bool) void {
        self.revision += 1;
        self.journal[(self.revision - 1) % self.journal.len] = .{ .revision = self.revision, .removed = removed, .entry = entry };
    }
    pub fn register(self: *Store, a: std.mem.Allocator, id: []const u8) !void {
        for (self.entries.items) |*entry| if (std.mem.eql(u8, entry.id.slice(), id)) return error.DuplicatePane;
        const entry: Entry = .{ .id = try Text.init(id) };
        try self.entries.append(a, entry);
        self.record(entry, false);
    }
    pub fn remove(self: *Store, id: []const u8) void {
        for (self.entries.items, 0..) |*entry, i| {
            if (!std.mem.eql(u8, entry.id.slice(), id)) continue;
            entry.state = .exited;
            self.record(entry.*, true);
            _ = self.entries.orderedRemove(i);
            return;
        }
    }
    pub fn execute(self: *Store, a: std.mem.Allocator, request: Request) !Response {
        if (request.action == .report) {
            const id = request.id orelse return error.MissingPaneId;
            const report = request.report orelse return error.MissingAgentReport;
            if (report.session.len == 0 or report.name.len == 0 or report.sequence == 0) return error.InvalidAgentReport;
            const name = try Text.init(report.name);
            const session = try Text.init(report.session);
            const reason = try Text.init(report.reason);
            for (self.entries.items) |*entry| {
                if (!std.mem.eql(u8, entry.id.slice(), id)) continue;
                if (report.sequence <= entry.sequence) return error.StaleAgentEvent;
                if (!report.start and (!std.mem.eql(u8, entry.session.slice(), report.session) or !std.mem.eql(u8, entry.name.slice(), report.name))) return error.AgentSessionMismatch;
                entry.name = name;
                entry.session = session;
                entry.reason = reason;
                entry.sequence = report.sequence;
                entry.state = report.state;
                self.record(entry.*, false);
                const items = try a.alloc(View, 1);
                items[0] = entry.view();
                return .{ .revision = self.revision, .items = items };
            }
            return error.InvalidTerminal;
        }
        if (request.action == .list) {
            const items = try a.alloc(View, self.entries.items.len);
            for (self.entries.items, items) |*entry, *item| item.* = entry.view();
            return .{ .revision = self.revision, .items = items };
        }
        if (request.since > self.revision) return error.InvalidAgentRevision;
        const oldest = self.revision -| (self.journal.len - 1);
        var events: std.ArrayList(Event) = .empty;
        var next = @max(request.since + 1, @max(1, oldest));
        while (next <= self.revision and events.items.len < 16) : (next += 1) {
            const change = &self.journal[(next - 1) % self.journal.len];
            try events.append(a, .{ .revision = next, .removed = change.removed, .agent = change.entry.view() });
        }
        return .{ .revision = next - 1, .gap = request.since + 1 < oldest, .events = try events.toOwnedSlice(a) };
    }
};
pub var store: Store = .{};

// Main-thread C ABI. One call executes once; the response must fit the caller's buffer.
export fn mostty_agent_register(ptr: [*]const u8, len: usize) bool {
    store.register(std.heap.page_allocator, ptr[0..len]) catch return false;
    return true;
}
export fn mostty_agent_remove(ptr: [*]const u8, len: usize) void {
    store.remove(ptr[0..len]);
}
export fn mostty_agent_request(ptr: [*]const u8, len: usize, buf: [*]u8, cap: usize) usize {
    if (len > 65536) return 0;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = std.json.parseFromSlice(Request, a, ptr[0..len], .{}) catch return 0;
    const response = store.execute(a, parsed.value) catch |err| Response{ .ok = false, .@"error" = @errorName(err) };
    const encoded = std.json.Stringify.valueAlloc(a, response, .{}) catch return 0;
    const result = if (encoded.len <= cap) encoded else "{\"ok\":false,\"error\":\"ResponseTooLarge\"}";
    if (result.len > cap) return 0;
    @memcpy(buf[0..result.len], result);
    return result.len;
}

test "hook ordering, session ownership, replay gaps and pane removal" {
    const a = std.testing.allocator;
    var s: Store = .{};
    defer s.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try s.register(a, "pane");
    var request: Request = .{ .action = .report, .id = "pane", .report = .{ .name = "claude", .session = "a", .sequence = 1, .state = .working, .start = true } };
    _ = try s.execute(arena.allocator(), request);
    try std.testing.expectError(error.StaleAgentEvent, s.execute(arena.allocator(), request));
    request.report.?.sequence = 2;
    request.report.?.session = "b";
    request.report.?.start = false;
    try std.testing.expectError(error.AgentSessionMismatch, s.execute(arena.allocator(), request));
    request.report.?.start = true;
    for (2..70) |seq| {
        request.report.?.sequence = seq;
        _ = try s.execute(arena.allocator(), request);
    }
    const replay = try s.execute(arena.allocator(), .{ .action = .events });
    try std.testing.expect(replay.gap);
    try std.testing.expectEqual(@as(usize, 16), replay.events.len);
    s.remove("pane");
    const removed = try s.execute(arena.allocator(), .{ .action = .events, .since = s.revision - 1 });
    try std.testing.expect(removed.events[0].removed);
    try std.testing.expectEqual(State.exited, removed.events[0].agent.state);
    try std.testing.expectEqual(@as(usize, 0), (try s.execute(arena.allocator(), .{ .action = .list })).items.len);
}
