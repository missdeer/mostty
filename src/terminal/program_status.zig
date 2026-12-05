//! OSC 7501 records. Parsing is transactional; no report mutates live state.
const std = @import("std");
pub const State = enum { idle, working, done, blocked, @"error", clear };
pub const Kind = enum { permission, question, auth };
pub fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,
        pub fn init(value: []const u8) !@This() {
            if (value.len > capacity or !validText(value)) return error.InvalidText;
            var result: @This() = .{};
            @memcpy(result.bytes[0..value.len], value);
            result.len = value.len;
            return result;
        }
        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}
pub const Record = struct {
    id: Text(128) = .{},
    app: Text(32) = .{},
    title: Text(192) = .{},
    msg: Text(2048) = .{},
    state: State,
    kind: ?Kind = null,
    progress: ?u8 = null,
};
pub fn validText(value: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(value)) return false;
    var it = std.unicode.Utf8View.initUnchecked(value).iterator();
    while (it.nextCodepoint()) |cp| if (cp < 32 or (cp >= 127 and cp <= 159)) return false;
    return true;
}
pub fn decode(comptime capacity: usize, value: []const u8) !Text(capacity) {
    const padded = std.mem.indexOfScalar(u8, value, '=') != null;
    const decoder = if (padded) std.base64.standard.Decoder else std.base64.standard_no_pad.Decoder;
    if (value.len > ((capacity + 2) / 3) * 4) return error.InvalidText;
    const n = try decoder.calcSizeForSlice(value);
    if (n > capacity) return error.InvalidText;
    var result: Text(capacity) = .{};
    try decoder.decode(result.bytes[0..n], value);
    result.len = n;
    if (!validText(result.slice())) return error.InvalidText;
    return result;
}
pub fn segment(value: []const u8) bool {
    if (value.len == 0 or value.len > 32) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_.+-", c) == null) return false;
    return true;
}
pub fn validId(value: []const u8) bool {
    if (value.len == 0 or value.len > 128) return false;
    var parts = std.mem.splitScalar(u8, value, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        if (!segment(part)) return false;
        depth += 1;
    }
    return depth <= 8;
}
pub fn valueByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_.,+/=-", c) != null;
}
pub fn parse(body: []const u8) !?Record {
    if (body.len > 4087) return error.ReportTooLarge;
    var result: Record = .{ .state = .idle };
    var state: ?State = null;
    var id: ?[]const u8 = null;
    var app: ?[]const u8 = null;
    var title: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var pairs = std.mem.splitScalar(u8, body, ':');
    while (pairs.next()) |raw| {
        const eq = std.mem.indexOfScalar(u8, raw, '=') orelse continue;
        const key = std.mem.trim(u8, raw[0..eq], " \t\r\n");
        const value = std.mem.trim(u8, raw[eq + 1 ..], " \t\r\n");
        if (key.len > 16) return error.ReportTooLarge;
        if (key.len == 0) continue;
        var valid = true;
        for (key) |c| if (!std.ascii.isLower(c)) {
            valid = false;
        };
        for (value) |c| if (!valueByte(c)) {
            valid = false;
        };
        if (!valid) continue;
        if (std.mem.eql(u8, key, "state")) state = std.meta.stringToEnum(State, value) else if (std.mem.eql(u8, key, "id")) {
            if (value.len > 128) return error.ReportTooLarge;
            id = value;
        } else if (std.mem.eql(u8, key, "app")) {
            if (value.len > 32) return error.ReportTooLarge;
            app = value;
        } else if (std.mem.eql(u8, key, "title")) {
            if (value.len > 256) return error.ReportTooLarge;
            _ = try decode(192, value);
            title = value;
        } else if (std.mem.eql(u8, key, "msg")) {
            if (value.len > 2732) return error.ReportTooLarge;
            _ = try decode(2048, value);
            msg = value;
        } else if (std.mem.eql(u8, key, "kind")) result.kind = std.meta.stringToEnum(Kind, value) else if (std.mem.eql(u8, key, "progress")) {
            result.progress = std.fmt.parseInt(u8, value, 10) catch null;
            if (result.progress != null and result.progress.? > 100) result.progress = null;
        }
    }
    if (title) |v| result.title = try decode(192, v);
    if (msg) |v| result.msg = try decode(2048, v);
    result.state = state orelse return null;
    if (id) |v| {
        if (!validId(v)) return null;
        result.id = try .init(v);
    }
    if (app) |v| {
        if (segment(v)) result.app = try .init(v);
    }
    if (result.state != .blocked) result.kind = null;
    if (result.state != .working and result.state != .blocked) result.progress = null;
    return result;
}
pub fn descendant(id: []const u8, parent: []const u8) bool {
    return parent.len == 0 or std.mem.eql(u8, id, parent) or
        (id.len > parent.len and std.mem.startsWith(u8, id, parent) and id[parent.len] == '/');
}
test "7501 replacement fields, malformed pairs, unknown state, UTF-8 controls and hierarchy" {
    const t = std.testing;
    const r = (try parse("state=working:state=blocked:kind=question:progress=55:app=build:id=job/test:msg=5L2g5aW9:bad pair:future=yes")).?;
    try t.expectEqual(State.blocked, r.state);
    try t.expectEqualStrings("你好", r.msg.slice());
    try t.expectEqual(@as(?u8, 55), r.progress);
    try t.expectEqual(@as(?Record, null), try parse("state=future"));
    try t.expectEqual(@as(?Record, null), try parse("state=working:id=job//test"));
    try t.expectError(error.InvalidText, parse("state=done:msg=woA="));
    try t.expect(descendant("job/test", "job"));
    try t.expect(!descendant("jobs", "job"));
}
