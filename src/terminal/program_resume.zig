//! OSC 7577 authenticated records. Tokens never enter serialized state.
const std = @import("std");
const builtin = @import("builtin");
const Status = @import("program_status.zig");
pub const Command = struct { pid: u32, time: u64, argv: []const []const u8, cwd: ?[]const u8 = null };
pub const Clock = struct { pid: u32 = 0, time: u64 = 0 };
pub const Result = union(enum) { ignored, rejected: u32, clear: Clock, command: Command };
pub fn absolute(path: []const u8) bool {
    if (builtin.os.tag != .windows) return std.mem.startsWith(u8, path, "/");
    return (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '/' or path[2] == '\\')) or std.mem.startsWith(u8, path, "\\\\");
}
fn number(comptime T: type, text: []const u8) ?T {
    if (text.len == 0 or text[0] < '1' or text[0] > '9') return null;
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(T, text, 10) catch null;
}
pub fn parse(a: std.mem.Allocator, body: []const u8, token: []const u8, now: u64, history: []const Clock) !Result {
    if (body.len > 4087 or body.len < 69) return .ignored;
    const suffix = body.len - 69;
    if (!std.mem.eql(u8, body[suffix..][0..5], ":mac=")) return .ignored;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(body[0..suffix]);
    hash.update(":");
    hash.update(token);
    const digest = hash.finalResult();
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.crypto.timing_safe.eql([64]u8, hex, body[body.len - 64 ..][0..64].*)) return .ignored;
    var pid: ?u32 = null;
    var time: ?u64 = null;
    var pairs = std.mem.splitScalar(u8, body[0..suffix], ':');
    while (pairs.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "pid=")) pid = number(u32, pair[4..]);
        if (std.mem.startsWith(u8, pair, "time=")) time = number(u64, pair[5..]);
    }
    const timestamp = time orelse return .ignored;
    if (now -| timestamp > 60 or timestamp -| now > 60) return .ignored;
    const owner = pid orelse return .ignored;
    if (builtin.os.tag != .windows and owner > std.math.maxInt(i32)) return .ignored;
    for (history) |clock| if (owner == clock.pid and timestamp < clock.time) return .ignored;
    return validate(a, body[0..suffix], owner, timestamp) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => .{ .rejected = owner },
    };
}
fn validate(a: std.mem.Allocator, body: []const u8, pid: u32, time: u64) !Result {
    var keys: std.StringHashMap(void) = .init(a);
    defer keys.deinit();
    var argv: ?[]const []const u8 = null;
    var cwd: ?[]const u8 = null;
    var clear = false;
    var pairs = std.mem.splitScalar(u8, body, ':');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.Malformed;
        const key = pair[0..eq];
        const value = pair[eq + 1 ..];
        if (key.len == 0) return error.Malformed;
        for (key) |c| if (!std.ascii.isLower(c)) return error.Malformed;
        for (value) |c| if (!Status.valueByte(c)) return error.Malformed;
        const slot = try keys.getOrPut(key);
        if (slot.found_existing or std.mem.eql(u8, key, "mac")) return error.Duplicate;
        if (std.mem.eql(u8, key, "argv")) {
            var args: std.ArrayList([]const u8) = .empty;
            var parts = std.mem.splitScalar(u8, value, ',');
            while (parts.next()) |encoded| {
                if (args.items.len == 64) return error.TooManyArguments;
                const decoded = try Status.decode(3072, encoded);
                try args.append(a, try a.dupe(u8, decoded.slice()));
            }
            const exe = args.items[0];
            if (exe.len == 0 or (!absolute(exe) and (exe[0] == '-' or std.mem.indexOfAny(u8, exe, "/\\:") != null))) return error.InvalidExecutable;
            argv = try args.toOwnedSlice(a);
        } else if (std.mem.eql(u8, key, "cwd")) {
            const decoded = try Status.decode(3072, value);
            if (!absolute(decoded.slice())) return error.InvalidDirectory;
            cwd = try a.dupe(u8, decoded.slice());
        } else if (std.mem.eql(u8, key, "clear")) {
            if (!std.mem.eql(u8, value, "1")) return error.InvalidClear;
            clear = true;
        } else if (std.mem.eql(u8, key, "need")) {
            var needs = std.mem.splitScalar(u8, value, ',');
            while (needs.next()) |need| {
                var supported = false;
                inline for (.{ "pid", "time", "argv", "cwd", "clear", "need", "mac" }) |k| {
                    if (std.mem.eql(u8, need, k)) supported = true;
                }
                if (!supported) return error.UnsupportedKey;
            }
        }
    }
    if ((argv != null) == clear) return error.InvalidCommand;
    if (clear) return .{ .clear = .{ .pid = pid, .time = time } };
    return .{ .command = .{ .pid = pid, .time = time, .argv = argv.?, .cwd = cwd } };
}
pub fn newToken(io: std.Io) ![32]u8 {
    var bytes: [24]u8 = undefined;
    try io.randomSecure(&bytes);
    var token: [32]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&token, &bytes);
    return token;
}
test "7577 published hash vector, authentication before validation and clock window" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = "pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93";
    const a = arena.allocator();
    try std.testing.expectEqual(@as(u32, 74877), (try parse(a, body, "dummy-token-replace-me", 1795543200, &.{})).clear.pid);
    try std.testing.expect((try parse(a, body, "wrong", 1795543200, &.{})) == .ignored);
    try std.testing.expect((try parse(a, body, "dummy-token-replace-me", 1795543261, &.{})) == .ignored);
    try std.testing.expect((try parse(a, body, "dummy-token-replace-me", 1795543200, &.{.{ .pid = 74877, .time = 1795543201 }})) == .ignored);
}

test "7577 rejects authenticated invalid changes and keeps shell syntax as argument data" {
    const Sign = struct {
        fn body(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            hash.update(raw);
            hash.update(":test-token");
            return std.fmt.allocPrint(allocator, "{s}:mac={s}", .{ raw, std.fmt.bytesToHex(hash.finalResult(), .lower) });
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const literal = "$(literal); '中文' \\\"";
    const encoded = try a.alloc(u8, std.base64.standard.Encoder.calcSize(literal.len));
    _ = std.base64.standard.Encoder.encode(encoded, literal);
    const raw = try std.fmt.allocPrint(a, "pid=1:time=1000:argv=dG9vbA==,,{s}:future=value", .{encoded});
    const command = (try parse(a, try Sign.body(a, raw), "test-token", 1000, &.{})).command;
    try std.testing.expectEqualStrings("", command.argv[1]);
    try std.testing.expectEqualStrings(literal, command.argv[2]);
    inline for (.{
        "pid=1:time=1000:argv=Li90b29s",
        "pid=1:time=1000:argv=dG9vbA==:argv=dG9vbA==",
        "pid=1:time=1000:argv=dG9vbA==:clear=1",
        "pid=1:time=1000:argv=dG9vbA==:need=future",
        "pid=1:time=1000:argv=dG9vbA==,Cg==",
        "pid=1:time=1000:argv=dG9vbA==:cwd=cmVsYXRpdmU=",
        "pid=1:time=1000:argv=",
        "pid=1:time=1000:clear=0",
        "pid=1:time=1000:malformed:clear=1",
    }) |invalid| {
        try std.testing.expectEqual(@as(u32, 1), (try parse(a, try Sign.body(a, invalid), "test-token", 1000, &.{})).rejected);
    }
    const ignored = try Sign.body(a, "pid=1:time=1000:argv=dG9vbA==:need=future");
    try std.testing.expect((try parse(a, ignored, "wrong-token", 1000, &.{})) == .ignored);
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "pid=1:time=1000:argv=dG9vbA==");
    try many.appendNTimes(a, ',', 63);
    try std.testing.expectEqual(@as(usize, 64), (try parse(a, try Sign.body(a, many.items), "test-token", 1000, &.{})).command.argv.len);
    try many.append(a, ',');
    try std.testing.expectEqual(@as(u32, 1), (try parse(a, try Sign.body(a, many.items), "test-token", 1000, &.{})).rejected);
}
