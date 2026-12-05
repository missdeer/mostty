//! Per-pane crash records. Claim before launch prevents automatic retry loops.
const std = @import("std");
const builtin = @import("builtin");
pub const Protocol = @import("terminal/program_resume.zig");
const a = std.heap.page_allocator;
pub var preserving = false;
pub var pending: []const Protocol.Command = &.{};
pub var selected: ?Protocol.Command = null;
var loaded = false;
const windows = std.os.windows;
const Blob = extern struct { len: u32, ptr: [*]u8 };
extern "crypt32" fn CryptProtectData(*const Blob, ?[*:0]const u16, ?*const Blob, ?*anyopaque, ?*anyopaque, u32, *Blob) callconv(.winapi) i32;
extern "crypt32" fn CryptUnprotectData(*const Blob, ?*anyopaque, ?*const Blob, ?*anyopaque, ?*anyopaque, u32, *Blob) callconv(.winapi) i32;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn OpenProcess(u32, i32, u32) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn GetExitCodeProcess(windows.HANDLE, *u32) callconv(.winapi) i32;
extern "shell32" fn IsUserAnAdmin() callconv(.winapi) i32;
fn elevated() bool {
    return if (builtin.os.tag == .windows) IsUserAnAdmin() != 0 else std.c.getuid() == 0;
}
pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}
fn pid() u32 {
    return if (builtin.os.tag == .windows) GetCurrentProcessId() else @intCast(std.c.getpid());
}
fn alive(owner: u32) bool {
    if (builtin.os.tag == .windows) {
        const handle = OpenProcess(0x1000, 0, owner) orelse return windows.GetLastError() != .INVALID_PARAMETER;
        defer windows.CloseHandle(handle);
        var code: u32 = 0;
        return GetExitCodeProcess(handle, &code) == 0 or code == 259;
    }
    const owner_pid = std.math.cast(std.c.pid_t, owner) orelse return false;
    return std.c.kill(owner_pid, @fromBackingInt(@intCast(0))) == 0 or std.posix.errno(-1) != .SRCH;
}
fn directory() !std.Io.Dir {
    const base = if (builtin.os.tag == .windows) blk: {
        const env: std.process.Environ = .{ .block = .global };
        break :blk try env.getAlloc(a, "LOCALAPPDATA");
    } else try a.dupe(u8, std.mem.span(std.c.getenv("HOME") orelse return error.MissingHome));
    defer a.free(base);
    const path = try std.fs.path.join(a, &.{ base, if (builtin.os.tag == .windows) "Mostty/Resume" else "Library/Application Support/Mostty/Resume" });
    defer a.free(path);
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io(), path, .{ .open_options = .{ .iterate = true }, .permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700) });
    errdefer dir.close(io());
    if (builtin.os.tag != .windows) {
        const stat = try dir.stat(io());
        if (stat.permissions.toMode() & 0o077 != 0) return error.UnsafeResumeDirectory;
        var native: std.c.Stat = undefined;
        if (std.c.fstatat(dir.handle, ".", &native, 0) != 0 or native.uid != std.c.getuid()) return error.UnsafeResumeDirectory;
    }
    return dir;
}
fn protect(bytes: []const u8, encrypt: bool) ![]u8 {
    if (builtin.os.tag != .windows) return a.dupe(u8, bytes);
    const input: Blob = .{ .len = @intCast(bytes.len), .ptr = @constCast(bytes.ptr) };
    var output: Blob = undefined;
    const ok = if (encrypt) CryptProtectData(&input, null, null, null, null, 1, &output) else CryptUnprotectData(&input, null, null, null, null, 1, &output);
    if (ok == 0) return error.ResumeProtectionFailed;
    defer _ = LocalFree(output.ptr);
    return a.dupe(u8, output.ptr[0..output.len]);
}
pub const Pane = struct {
    // shortcut: the latest owner must send clear on exit; add process monitoring for programs that cannot.
    token: [32]u8,
    filename: [64]u8 = undefined,
    filename_len: usize,
    owner: u32 = 0,
    clocks: [64]Protocol.Clock = @splat(.{}),
    pub fn init() !Pane {
        if (builtin.is_test or elevated()) return error.ResumeDisabled;
        const token = try Protocol.newToken(io());
        var random: [16]u8 = undefined;
        try io().randomSecure(&random);
        var p: Pane = .{ .token = token, .filename_len = 0 };
        const name = try std.fmt.bufPrint(&p.filename, "{d}-{s}.resume", .{ pid(), std.fmt.bytesToHex(random, .lower) });
        p.filename_len = name.len;
        return p;
    }
    pub fn create() ?Pane {
        return init() catch |err| {
            if (err != error.ResumeDisabled) std.log.err("resume initialization: {t}", .{err});
            return null;
        };
    }
    pub fn clear(self: *Pane) void {
        var dir = directory() catch |err| {
            std.log.err("resume directory: {t}", .{err});
            return;
        };
        defer dir.close(io());
        dir.deleteFile(io(), self.filename[0..self.filename_len]) catch |err| if (err != error.FileNotFound) {
            std.log.err("resume removal: {t}", .{err});
        };
    }
    pub fn report(self: *Pane, body: []const u8) void {
        self.accept(body) catch |err| {
            self.clear();
            std.log.err("resume save failed: {t}", .{err});
        };
    }
    fn accept(self: *Pane, body: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const now: u64 = @intCast(@divTrunc(std.Io.Clock.real.now(io()).toNanoseconds(), std.time.ns_per_s));
        const result = try Protocol.parse(arena.allocator(), body, &self.token, now, &self.clocks);
        switch (result) {
            .ignored => return,
            .rejected => |owner| {
                if (owner == self.owner) self.clear();
            },
            .clear => |clock| {
                if (clock.pid == self.owner) self.clear();
                _ = self.remember(clock);
            },
            .command => |command| {
                if (!self.remember(.{ .pid = command.pid, .time = command.time })) return;
                const bytes = try std.json.Stringify.valueAlloc(arena.allocator(), command, .{});
                const encrypted = try protect(bytes, true);
                defer a.free(encrypted);
                var dir = try directory();
                defer dir.close(io());
                var file = try dir.createFileAtomic(io(), self.filename[0..self.filename_len], .{ .replace = true, .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) });
                defer file.deinit(io());
                try file.file.writeStreamingAll(io(), encrypted);
                try file.file.sync(io());
                try file.replace(io());
                self.owner = command.pid;
            },
        }
    }
    fn remember(self: *Pane, clock: Protocol.Clock) bool {
        for (&self.clocks) |*entry| if (entry.pid == clock.pid) {
            entry.* = clock;
            return true;
        };
        for (&self.clocks) |*entry| if (entry.pid == 0) {
            entry.* = clock;
            return true;
        };
        // shortcut: 64 owners per pane lifetime, reopen the pane if a workload exceeds this.
        return false;
    }
};
pub fn load() void {
    if (loaded or elevated()) return;
    loaded = true;
    loadRecords() catch |err| std.log.err("resume load failed: {t}", .{err});
}
fn loadRecords() !void {
    if (builtin.is_test) return;
    var dir = try directory();
    defer dir.close(io());
    var commands: std.ArrayList(Protocol.Command) = .empty;
    var it = dir.iterate();
    while (try it.next(io())) |entry| {
        if (commands.items.len >= 64) break;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".resume")) continue;
        const dash = std.mem.indexOfScalar(u8, entry.name, '-') orelse continue;
        const host = std.fmt.parseInt(u32, entry.name[0..dash], 10) catch continue;
        if (alive(host)) continue;
        const claimed = try std.fmt.allocPrint(a, "{s}.claimed", .{entry.name});
        defer a.free(claimed);
        dir.rename(entry.name, dir, claimed, io()) catch continue;
        defer dir.deleteFile(io(), claimed) catch {};
        if (builtin.os.tag != .windows) {
            const terminated = try a.dupeSentinel(u8, claimed, 0);
            defer a.free(terminated);
            var native: std.c.Stat = undefined;
            if (std.c.fstatat(dir.handle, terminated.ptr, &native, 0) != 0 or native.uid != std.c.getuid() or native.mode & 0o077 != 0) continue;
        }
        const encrypted = dir.readFileAlloc(io(), claimed, a, .limited(65536)) catch |err| {
            std.log.warn("unreadable resume record: {t}", .{err});
            continue;
        };
        defer a.free(encrypted);
        const bytes = protect(encrypted, false) catch continue;
        defer a.free(bytes);
        const parsed = std.json.parseFromSlice(Protocol.Command, a, bytes, .{ .allocate = .alloc_always }) catch continue;
        if (parsed.value.argv.len == 0 or parsed.value.argv.len > 64) {
            parsed.deinit();
            continue;
        }
        var valid = true;
        for (parsed.value.argv) |arg| if (!@import("terminal/program_status.zig").validText(arg)) {
            valid = false;
        };
        if (!valid) {
            parsed.deinit();
            continue;
        }
        // Parsed storage survives startup; each record is consumed once before execution.
        try commands.append(a, parsed.value);
    }
    pending = try commands.toOwnedSlice(a);
}
export fn mostty_resume_count() usize {
    load();
    return pending.len;
}
export fn mostty_resume_select(index: usize) bool {
    if (index >= pending.len) return false;
    selected = pending[index];
    return true;
}
export fn mostty_resume_preserve() void {
    preserving = true;
}

test "Windows persisted resume data is account-bound and rejects tampering" {
    if (builtin.os.tag != .windows) return;
    const plain = "{\"argv\":[\"tool\",\"$(literal); data\"]}";
    const encrypted = try protect(plain, true);
    defer a.free(encrypted);
    const decrypted = try protect(encrypted, false);
    defer a.free(decrypted);
    try std.testing.expectEqualStrings(plain, decrypted);
    encrypted[encrypted.len / 2] ^= 1;
    try std.testing.expectError(error.ResumeProtectionFailed, protect(encrypted, false));
}
