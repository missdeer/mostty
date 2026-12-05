const PtySession = @This();

const builtin = @import("builtin");
const std = @import("std");
const vt = @import("vt");
const Config = @import("../config.zig");
const TerminalSession = @import("../terminal/session.zig");
const WriteQueue = @import("../terminal/write_queue.zig");
const ShellIntegration = @import("shell_integration.zig");
const Restore = @import("../program_restore.zig");

const c = std.c;
const posix = std.posix;

comptime {
    if (builtin.os.tag != .macos) @compileError("PtySession is macOS-only");
}

extern "c" fn forkpty(
    master: *c_int,
    name: ?[*]u8,
    termios: ?*c.termios,
    window_size: ?*posix.winsize,
) c.pid_t;

const TIOCSWINSZ: c_int = @bitCast(@as(u32, 0x80087467));

pub const Exit = union(enum) {
    exited: u8,
    signaled: c.SIG,
    stopped: c.SIG,
    unknown: u32,
};

pub const Hooks = struct {
    context: *anyopaque,
    title_changed: ?*const fn (*anyopaque, *TerminalSession) void = null,
    clipboard_write: ?*const fn (*anyopaque, vt.clipboard.Write) void = null,
};

pub const Options = struct {
    io: std.Io,
    terminal_allocator: std.mem.Allocator,
    stream_allocator: std.mem.Allocator,
    cols: u16,
    rows: u16,
    shell: ?[:0]const u8 = null,
    command: ?[:0]const u8 = null,
    // Directory the child chdir's into before exec. null keeps the inherited
    // CWD (the app-bundle process directory). The caller resolves the default
    // ($HOME) and any configured override, so this is a plain absolute path.
    working_directory: ?[:0]const u8 = null,
    // Config `env = NAME=VALUE` entries. Each one replaces the inherited
    // variable of the same name, matching the Windows ConPTY child.
    env: []const Config.EnvEntry = &.{},
    shell_integration: bool = false,
    integration_resources: ?[]const u8 = null,
    hooks: ?Hooks = null,
    agent_id: []const u8 = "",
    images_enabled: bool = true,
    scrollback_limit_bytes: usize = TerminalSession.DEFAULT_SCROLLBACK_BYTES,
    image_storage_limit_bytes: usize = TerminalSession.DEFAULT_IMAGE_STORAGE_BYTES,
    cell_width: u32 = 0,
    cell_height: u32 = 0,
};

terminal: TerminalSession,
master_fd: c.fd_t,
child_pid: ?c.pid_t,
hooks: ?Hooks,
writer: WriteQueue,
program_restore: ?Restore.Pane = null,

pub fn init(self: *PtySession, options: Options) !void {
    if (options.cols == 0 or options.rows == 0) return error.InvalidSize;
    @import("png_decoder.zig").install();

    self.* = .{
        .terminal = undefined,
        .master_fd = -1,
        .child_pid = null,
        .hooks = options.hooks,
        .writer = .{ .allocator = std.heap.smp_allocator, .io = options.io, .context = self, .write = writeTransport },
        .program_restore = Restore.Pane.create(),
    };
    try self.terminal.init(.{
        .io = options.io,
        .terminal_allocator = options.terminal_allocator,
        .stream_allocator = options.stream_allocator,
        .cols = options.cols,
        .rows = options.rows,
        .agent_id = options.agent_id,
        .images_enabled = options.images_enabled,
        .scrollback_limit_bytes = options.scrollback_limit_bytes,
        .image_storage_limit_bytes = options.image_storage_limit_bytes,
        .hooks = .{
            .context = self,
            .status_report = onStatus,
            .status_reset = onStatusReset,
            .resume_report = onResume,
            .title_changed = onTitleChanged,
            .write_pty = onWritePty,
            .clipboard_write = onClipboardWrite,
            .size = onSize,
        },
    });
    errdefer self.terminal.deinit();
    self.terminal.syncPixelSize(options.cell_width, options.cell_height);

    const shell = options.shell orelse defaultShell();
    // The child reads these pointers after fork, so they only need to outlive
    // the exec handshake below; the arena covers both the entry array and the
    // NAME=VALUE strings built for config overrides.
    var environment_arena = std.heap.ArenaAllocator.init(options.terminal_allocator);
    defer environment_arena.deinit();
    const env_allocator = environment_arena.allocator();
    const resources = if (options.shell_integration)
        options.integration_resources orelse try ShellIntegration.bundledResources(env_allocator, options.io)
    else
        null;
    const launch = try ShellIntegration.prepare(env_allocator, shell, options.command, options.env, resources);
    const env = try env_allocator.alloc(Config.EnvEntry, launch.env.len + 1);
    @memcpy(env[0..launch.env.len], launch.env);
    env[launch.env.len] = .{ .name = "OSC7577_TOKEN", .value = if (self.program_restore) |*p| &p.token else "" };
    const environment = try childEnvironment(env_allocator, env);
    const restoring = Restore.selected;
    Restore.selected = null;
    var executable = shell;
    var arguments = launch.argv;
    var directory = options.working_directory;
    if (restoring) |record| {
        arguments = try env_allocator.allocSentinel(?[*:0]const u8, record.argv.len, null);
        for (record.argv, 0..) |arg, index| arguments[index] = (try env_allocator.dupeSentinel(u8, arg, 0)).ptr;
        executable = try resolveExecutable(env_allocator, record.argv[0]);
        if (record.cwd) |path| {
            // A reported directory is mandatory; do not fall back to a different one.
            var dir = try std.Io.Dir.openDirAbsolute(options.io, path, .{});
            dir.close(options.io);
            directory = try env_allocator.dupeSentinel(u8, path, 0);
        }
    }

    var exec_pipe = try createExecPipe();
    errdefer closeFd(exec_pipe[0]);
    errdefer closeFd(exec_pipe[1]);

    var window_size: posix.winsize = .{
        .row = options.rows,
        .col = options.cols,
        .xpixel = pixelDimension(options.cols, options.cell_width),
        .ypixel = pixelDimension(options.rows, options.cell_height),
    };
    var master_fd: c_int = -1;
    const pid = forkpty(&master_fd, null, null, &window_size);
    if (pid < 0) return error.ForkPtyFailed;

    if (pid == 0) {
        closeFd(exec_pipe[0]);
        execShell(executable, arguments.ptr, directory, environment.ptr, exec_pipe[1], restoring != null and restoring.?.cwd != null);
    }

    closeFd(exec_pipe[1]);
    exec_pipe[1] = -1;
    const exec_failed = readExecFailure(exec_pipe[0]) catch {
        closeFd(master_fd);
        _ = waitPid(pid) catch {};
        return error.ExecHandshakeFailed;
    };
    closeFd(exec_pipe[0]);
    exec_pipe[0] = -1;

    if (exec_failed) {
        closeFd(master_fd);
        _ = waitPid(pid) catch {};
        return error.ShellExecFailed;
    }

    self.master_fd = master_fd;
    self.child_pid = pid;
    errdefer {
        self.closeMaster();
        posix.kill(pid, .KILL) catch {};
        _ = waitPid(pid) catch {};
    }
    const fd_flags = c.fcntl(master_fd, c.F.GETFD);
    if (fd_flags < 0 or c.fcntl(master_fd, c.F.SETFD, fd_flags | c.FD_CLOEXEC) < 0) return error.PtyFlagsFailed;
    const flags = c.fcntl(master_fd, c.F.GETFL);
    const nonblock: c.O = .{ .NONBLOCK = true };
    if (flags < 0 or c.fcntl(master_fd, c.F.SETFL, flags | @as(c_int, @bitCast(nonblock))) < 0) return error.PtyFlagsFailed;
    try self.writer.start();
}

pub fn deinit(self: *PtySession) void {
    if (!Restore.preserving) if (self.program_restore) |*p| p.clear();
    self.writer.deinit();
    self.closeMaster();
    if (self.child_pid) |pid| {
        posix.kill(pid, .HUP) catch {};
        posix.kill(pid, .KILL) catch {};
        _ = waitPid(pid) catch {};
        self.child_pid = null;
    }
    self.terminal.deinit();
    self.* = undefined;
}

fn onStatus(context: *anyopaque, body: []const u8) void {
    const self: *PtySession = @ptrCast(@alignCast(context));
    if (self.terminal.agent_id.len == 0) return;
    @import("../agent_state.zig").store.statusReport(std.heap.page_allocator, self.terminal.agent_id, body) catch |err| std.log.warn("status rejected: {t}", .{err});
}
fn onStatusReset(context: *anyopaque, full: bool) void {
    const self: *PtySession = @ptrCast(@alignCast(context));
    @import("../agent_state.zig").store.resetStatus(self.terminal.agent_id, full);
}
fn onResume(context: *anyopaque, body: []const u8) void {
    const self: *PtySession = @ptrCast(@alignCast(context));
    if (self.program_restore) |*p| p.report(body);
}
fn resolveExecutable(allocator: std.mem.Allocator, executable: []const u8) ![:0]const u8 {
    if (Restore.Protocol.absolute(executable)) return allocator.dupeSentinel(u8, executable, 0);
    const path = if (c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin";
    var entries = std.mem.splitScalar(u8, path, ':');
    while (entries.next()) |entry| {
        const candidate = try std.fs.path.join(allocator, &.{ entry, executable });
        const terminated = try allocator.dupeSentinel(u8, candidate, 0);
        if (c.access(terminated.ptr, 1) == 0) return terminated;
    }
    return error.ResumeExecutableNotFound;
}

pub fn write(self: *PtySession, bytes: []const u8) !void {
    if (self.master_fd < 0) return error.SessionClosed;
    try self.writer.enqueue(bytes);
}

fn writeTransport(context: *anyopaque, bytes: []const u8, stopped: *const std.atomic.Value(bool)) !usize {
    const self: *PtySession = @ptrCast(@alignCast(context));
    while (!stopped.load(.acquire)) {
        const written = c.write(self.master_fd, bytes.ptr, bytes.len);
        switch (posix.errno(written)) {
            .SUCCESS => return @intCast(written),
            .INTR => continue,
            .AGAIN => {
                var fds = [_]posix.pollfd{.{ .fd = self.master_fd, .events = posix.POLL.OUT, .revents = 0 }};
                _ = try posix.poll(&fds, 50);
            },
            else => return error.PtyWriteFailed,
        }
    }
    return error.Canceled;
}

pub fn read(self: *PtySession, buffer: []u8) !usize {
    if (self.master_fd < 0) return error.SessionClosed;
    const count = while (true) {
        break posix.read(self.master_fd, buffer) catch |err| switch (err) {
            error.WouldBlock => {
                var fds = [_]posix.pollfd{.{ .fd = self.master_fd, .events = posix.POLL.IN, .revents = 0 }};
                _ = try posix.poll(&fds, 50);
                continue;
            },
            error.InputOutput => return 0,
            else => return err,
        };
    };
    if (count != 0) self.terminal.feed(buffer[0..count]);
    return count;
}

pub fn resize(self: *PtySession, cols: u16, rows: u16) !void {
    if (cols == 0 or rows == 0) return error.InvalidSize;
    if (self.master_fd < 0) return error.SessionClosed;

    const old_cols: u16 = @intCast(self.terminal.term.cols);
    const old_rows: u16 = @intCast(self.terminal.term.rows);
    const cell_width = self.terminal.term.width_px / old_cols;
    const cell_height = self.terminal.term.height_px / old_rows;
    try resizePty(self.master_fd, cols, rows, cell_width, cell_height);
    self.terminal.resize(cols, rows) catch |err| {
        resizePty(self.master_fd, old_cols, old_rows, cell_width, cell_height) catch {};
        return err;
    };
    self.terminal.syncPixelSize(cell_width, cell_height);
}

pub fn syncPixelSize(self: *PtySession, cell_width: u32, cell_height: u32) !void {
    if (self.master_fd < 0) return error.SessionClosed;
    if (cell_width == 0 or cell_height == 0) return error.InvalidSize;
    try resizePty(self.master_fd, @intCast(self.terminal.term.cols), @intCast(self.terminal.term.rows), cell_width, cell_height);
    self.terminal.syncPixelSize(cell_width, cell_height);
}

pub fn wait(self: *PtySession) !Exit {
    const pid = self.child_pid orelse return error.ChildAlreadyReaped;
    const status = try waitPid(pid);
    self.child_pid = null;
    return statusToExit(status);
}

pub fn tryWait(self: *PtySession) !?Exit {
    const pid = self.child_pid orelse return error.ChildAlreadyReaped;
    var status: c_int = undefined;
    while (true) {
        const result = c.waitpid(pid, &status, c.W.NOHANG);
        switch (posix.errno(result)) {
            .SUCCESS => {
                if (result == 0) return null;
                self.child_pid = null;
                return statusToExit(@bitCast(status));
            },
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
}

fn closeMaster(self: *PtySession) void {
    if (self.master_fd < 0) return;
    closeFd(self.master_fd);
    self.master_fd = -1;
}

fn onTitleChanged(context: *anyopaque, _: *vt.Terminal) void {
    const self: *PtySession = @ptrCast(@alignCast(context));
    const hooks = self.hooks orelse return;
    const callback = hooks.title_changed orelse return;
    callback(hooks.context, &self.terminal);
}

fn onWritePty(context: *anyopaque, bytes: []const u8) void {
    const self: *PtySession = @ptrCast(@alignCast(context));
    self.write(bytes) catch |err| {
        // Capacity/allocation rejection is recoverable. Only the transport
        // worker latches a permanent failure in WriteQueue.failed.
        std.log.warn("PTY reply rejected: {s}", .{@errorName(err)});
    };
}

fn onClipboardWrite(context: *anyopaque, request: vt.clipboard.Write) void {
    const self: *PtySession = @ptrCast(@alignCast(context));
    const hooks = self.hooks orelse {
        request.reply(.unsupported);
        return;
    };
    const callback = hooks.clipboard_write orelse {
        request.reply(.unsupported);
        return;
    };
    callback(hooks.context, request);
}

fn onSize(_: *anyopaque, term: *vt.Terminal) TerminalSession.SizeResponse {
    return .{
        .rows = term.rows,
        .columns = term.cols,
        .cell_width = term.width_px / term.cols,
        .cell_height = term.height_px / term.rows,
    };
}

fn defaultShell() [:0]const u8 {
    const shell_ptr = c.getenv("SHELL") orelse return "/bin/zsh";
    const shell = std.mem.span(shell_ptr);
    return if (shell.len == 0) "/bin/zsh" else shell;
}

// TERM must describe what the VT actually implements, not whatever the launching
// process happened to inherit, so it is forced unless the config names it.
const default_term = "TERM=xterm-256color";

fn childEnvironment(
    allocator: std.mem.Allocator,
    overrides: []const Config.EnvEntry,
) ![:null]?[*:0]const u8 {
    var entries: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
    var has_term = false;

    var index: usize = 0;
    while (c.environ[index]) |entry| : (index += 1) {
        const name = entryName(std.mem.span(entry));
        if (hasOverride(overrides, name)) continue;
        if (std.mem.eql(u8, name, "TERM")) {
            try entries.append(allocator, default_term);
            has_term = true;
            continue;
        }
        try entries.append(allocator, entry);
    }

    for (overrides, 0..) |override, position| {
        // Config keeps duplicate `env` names in declaration order, so drop all
        // but the last: emitting both would leave the winner up to the child's
        // libc, where Windows already defines it as last-one-wins.
        if (hasOverride(overrides[position + 1 ..], override.name)) continue;
        if (std.mem.eql(u8, override.name, "OSC7577_TOKEN") and override.value.len == 0) continue;
        const joined = try std.fmt.allocPrintSentinel(
            allocator,
            "{s}={s}",
            .{ override.name, override.value },
            0,
        );
        try entries.append(allocator, joined.ptr);
        if (std.mem.eql(u8, override.name, "TERM")) has_term = true;
    }

    if (!has_term) try entries.append(allocator, default_term);
    return entries.toOwnedSliceSentinel(allocator, null);
}

fn entryName(entry: []const u8) []const u8 {
    const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return entry;
    return entry[0..eq];
}

test "disabled resume omits the token even when an earlier override supplied it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env = try childEnvironment(arena.allocator(), &.{ .{ .name = "OSC7577_TOKEN", .value = "old" }, .{ .name = "OSC7577_TOKEN", .value = "" } });
    for (env) |entry| if (entry) |value| {
        try std.testing.expect(!std.mem.eql(u8, entryName(std.mem.span(value)), "OSC7577_TOKEN"));
    };
}

fn hasOverride(overrides: []const Config.EnvEntry, name: []const u8) bool {
    for (overrides) |override| {
        if (std.mem.eql(u8, override.name, name)) return true;
    }
    return false;
}

fn createExecPipe() ![2]c.fd_t {
    var pipe: [2]c.fd_t = undefined;
    if (c.pipe(&pipe) != 0) return error.PipeFailed;
    errdefer closeFd(pipe[0]);
    errdefer closeFd(pipe[1]);

    const flags = c.fcntl(pipe[1], c.F.GETFD);
    if (flags < 0) return error.PipeFailed;
    if (c.fcntl(pipe[1], c.F.SETFD, flags | c.FD_CLOEXEC) != 0) return error.PipeFailed;
    return pipe;
}

fn execShell(
    shell: [:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    working_directory: ?[:0]const u8,
    environment: [*:null]const ?[*:0]const u8,
    error_fd: c.fd_t,
    strict_directory: bool,
) noreturn {
    // Best-effort: a missing/invalid configured directory must not stop the
    // tab from opening, so on failure we fall through to the inherited CWD.
    const changed = if (working_directory) |dir| c.chdir(dir.ptr) == 0 else true;
    if (changed or !strict_directory) _ = c.execve(shell.ptr, argv, environment);
    var exec_errno: c_int = @backingInt(posix.errno(-1));
    _ = c.write(error_fd, @ptrCast(&exec_errno), @sizeOf(c_int));
    c._exit(127);
}

fn readExecFailure(fd: c.fd_t) !bool {
    var exec_errno: c_int = 0;
    var received: usize = 0;
    while (received < @sizeOf(c_int)) {
        const bytes: [*]u8 = @ptrCast(&exec_errno);
        const count = c.read(fd, bytes + received, @sizeOf(c_int) - received);
        switch (posix.errno(count)) {
            .SUCCESS => {
                if (count == 0) return received != 0;
                received += @intCast(count);
            },
            .INTR => continue,
            else => return error.ExecHandshakeFailed,
        }
    }
    return true;
}

fn pixelDimension(cells: u16, cell_pixels: u32) u16 {
    return @intCast(@min(@as(u64, cells) * cell_pixels, std.math.maxInt(u16)));
}

fn resizePty(fd: c.fd_t, cols: u16, rows: u16, cell_width: u32, cell_height: u32) !void {
    var window_size: posix.winsize = .{
        .row = rows,
        .col = cols,
        .xpixel = pixelDimension(cols, cell_width),
        .ypixel = pixelDimension(rows, cell_height),
    };
    if (c.ioctl(fd, TIOCSWINSZ, &window_size) != 0) return error.PtyResizeFailed;
}

fn waitPid(pid: c.pid_t) !u32 {
    var status: c_int = undefined;
    while (true) {
        const result = c.waitpid(pid, &status, 0);
        switch (posix.errno(result)) {
            .SUCCESS => return @bitCast(status),
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
}

fn statusToExit(status: u32) Exit {
    if (c.W.IFEXITED(status)) return .{ .exited = c.W.EXITSTATUS(status) };
    if (c.W.IFSIGNALED(status)) return .{ .signaled = c.W.TERMSIG(status) };
    if (c.W.IFSTOPPED(status)) return .{ .stopped = c.W.STOPSIG(status) };
    return .{ .unknown = status };
}

fn closeFd(fd: c.fd_t) void {
    if (fd >= 0) _ = c.close(fd);
}

fn drainToEof(session: *PtySession) !void {
    var buffer: [4096]u8 = undefined;
    while (try session.read(&buffer) != 0) {}
}

test "macOS PTY starts a shell and exchanges data through the VT session" {
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/bin/sh",
        .command = "printf '\\033]0;pty-test\\007'; read line; printf 'seen:%s\\n' \"$line\"; exit 7",
    });
    defer session.deinit();

    try std.testing.expect(c.fcntl(session.master_fd, c.F.GETFD) & c.FD_CLOEXEC != 0);
    const nonblock: c.O = .{ .NONBLOCK = true };
    try std.testing.expect(c.fcntl(session.master_fd, c.F.GETFL) & @as(c_int, @bitCast(nonblock)) != 0);

    try session.write("round-trip\n");
    try drainToEof(&session);
    const exit = try session.wait();
    try std.testing.expectEqual(@as(u8, 7), exit.exited);
    try std.testing.expectEqualStrings("pty-test", session.terminal.term.getTitle().?);

    const contents = try session.terminal.term.plainString(std.testing.allocator);
    defer std.testing.allocator.free(contents);
    try std.testing.expect(std.mem.indexOf(u8, contents, "seen:round-trip") != null);
}

test "a rejected VT reply does not poison input after the queue drains" {
    const Sink = struct {
        count: std.atomic.Value(usize) = .init(0),
        fn write(context: *anyopaque, bytes: []const u8, _: *const std.atomic.Value(bool)) !usize {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.count.fetchAdd(bytes.len, .release);
            return bytes.len;
        }
    };
    var sink: Sink = .{};
    var session: PtySession = .{
        .terminal = undefined,
        .master_fd = 1, // No OS I/O: the queue's test sink owns the transport.
        .child_pid = null,
        .hooks = null,
        .writer = .{ .allocator = std.testing.allocator, .io = std.testing.io, .context = &sink, .write = Sink.write },
    };
    try session.terminal.init(.{ .io = std.testing.io, .terminal_allocator = std.testing.allocator, .stream_allocator = std.testing.allocator, .cols = 80, .rows = 24, .hooks = .{ .context = &session, .write_pty = onWritePty } });
    defer session.terminal.deinit();
    defer session.writer.deinit();
    const full = try std.testing.allocator.alloc(u8, WriteQueue.max_bytes);
    defer std.testing.allocator.free(full);
    @memset(full, 'x');
    try session.write(full);
    try std.testing.expectError(error.InputQueueFull, session.write("overflow"));
    session.terminal.feed("\x1b[5n"); // DSR reply encounters the same full queue.
    try session.writer.start();
    while (true) {
        session.writer.mutex.lockUncancelable(std.testing.io);
        const drained = session.writer.pending == 0;
        session.writer.mutex.unlock(std.testing.io);
        if (drained) break;
        std.Thread.yield() catch {};
    }
    try session.write("user input");
    while (sink.count.load(.acquire) != full.len + "user input".len) std.Thread.yield() catch {};
}

test "macOS backpressure does not block enqueue or session teardown" {
    var session: PtySession = undefined;
    try session.init(.{ .io = std.testing.io, .terminal_allocator = std.testing.allocator, .stream_allocator = std.testing.allocator, .cols = 80, .rows = 24, .shell = "/bin/sh", .command = "sleep 30" });
    defer session.deinit();
    const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    try session.write(bytes);
    // No reader consumes the megabyte; resizing and teardown must still run.
    try session.resize(81, 25);
}

test "a later shell cannot inherit an earlier pane master" {
    var first: PtySession = undefined;
    try first.init(.{ .io = std.testing.io, .terminal_allocator = std.testing.allocator, .stream_allocator = std.testing.allocator, .cols = 80, .rows = 24, .shell = "/bin/sh", .command = "sleep 30" });
    defer first.deinit();
    var command_buffer: [160]u8 = undefined;
    const command = try std.mem.printSentinel(&command_buffer, "if test -e /dev/fd/{d}; then echo inherited-master; else echo isolated; fi", .{first.master_fd}, 0);
    var second: PtySession = undefined;
    try second.init(.{ .io = std.testing.io, .terminal_allocator = std.testing.allocator, .stream_allocator = std.testing.allocator, .cols = 80, .rows = 24, .shell = "/bin/sh", .command = command });
    defer second.deinit();
    try drainToEof(&second);
    _ = try second.wait();
    try expectChildOutputLine(&second, "isolated");
}

test "delayed PTY reader receives every queued byte in order" {
    var session: PtySession = undefined;
    try session.init(.{ .io = std.testing.io, .terminal_allocator = std.testing.allocator, .stream_allocator = std.testing.allocator, .cols = 100, .rows = 24, .shell = "/bin/sh", .command = "stty raw -echo; printf READY; sleep 1; dd bs=1 count=65536 2>/dev/null | /usr/bin/shasum -a 256" });
    defer session.deinit();
    var ready: [5]u8 = undefined;
    var received: usize = 0;
    while (received < ready.len) {
        const n = try session.read(ready[received..]);
        if (n == 0) return error.UnexpectedEof;
        received += n;
    }
    try std.testing.expectEqualStrings("READY", &ready);
    const input = try std.testing.allocator.alloc(u8, 65536);
    defer std.testing.allocator.free(input);
    for (input, 0..) |*byte, i| byte.* = @intCast(i % 251);
    try session.write(input[0..32768]);
    try session.write(input[32768..]);
    try session.resize(101, 25);
    try drainToEof(&session);
    const status = try session.wait();
    try std.testing.expectEqual(@as(u8, 0), status.exited);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(input, &digest, .{});
    const expected = std.fmt.bytesToHex(digest, .lower);
    const contents = try session.terminal.term.plainString(std.testing.allocator);
    defer std.testing.allocator.free(contents);
    try std.testing.expect(std.mem.indexOf(u8, contents, &expected) != null);
}

test "macOS PTY resize reaches both the child and VT grid" {
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/bin/sh",
        .command = "read line; stty size",
    });
    defer session.deinit();

    try session.resize(100, 40);
    try session.write("report\n");
    try drainToEof(&session);
    const exit = try session.wait();
    try std.testing.expectEqual(@as(u8, 0), exit.exited);
    try std.testing.expectEqual(@as(usize, 100), session.terminal.term.cols);
    try std.testing.expectEqual(@as(usize, 40), session.terminal.term.rows);

    const contents = try session.terminal.term.plainString(std.testing.allocator);
    defer std.testing.allocator.free(contents);
    try std.testing.expect(std.mem.indexOf(u8, contents, "40 100") != null);
}

test "Kitty client can obtain pixel dimensions through TIOCGWINSZ" {
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/bin/sh",
        .command = "read line",
        .cell_width = 10,
        .cell_height = 20,
    });
    defer session.deinit();
    var size: posix.winsize = undefined;
    const TIOCGWINSZ: c_int = @bitCast(@as(u32, 0x40087468));
    try std.testing.expectEqual(@as(c_int, 0), c.ioctl(session.master_fd, TIOCGWINSZ, &size));
    try std.testing.expectEqual(@as(u16, 800), size.xpixel);
    try std.testing.expectEqual(@as(u16, 480), size.ypixel);
    try session.resize(100, 30);
    try session.syncPixelSize(12, 24);
    try std.testing.expectEqual(@as(c_int, 0), c.ioctl(session.master_fd, TIOCGWINSZ, &size));
    try std.testing.expectEqual(@as(u16, 1200), size.xpixel);
    try std.testing.expectEqual(@as(u16, 720), size.ypixel);
    try std.testing.expectEqual(@as(u32, 1200), session.terminal.term.width_px);
    try std.testing.expectEqual(@as(u32, 720), session.terminal.term.height_px);
}

test "macOS PTY starts the shell in the requested working directory" {
    // MOSTTY-51: a configured working directory must be the child's CWD. `/usr`
    // is a real directory (not a symlink like /tmp -> /private/tmp), so `pwd -P`
    // reports it verbatim regardless of the test runner's own CWD.
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/bin/sh",
        .command = "pwd -P",
        .working_directory = "/usr",
    });
    defer session.deinit();

    try drainToEof(&session);
    const exit = try session.wait();
    try std.testing.expectEqual(@as(u8, 0), exit.exited);

    const contents = try session.terminal.term.plainString(std.testing.allocator);
    defer std.testing.allocator.free(contents);
    // Match the pwd output line exactly (trailing grid padding trimmed) so a
    // wrong CWD such as /usr/local cannot satisfy a mere substring check.
    var found = false;
    var it = std.mem.splitScalar(u8, contents, '\n');
    while (it.next()) |line| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, " "), "/usr")) found = true;
    }
    try std.testing.expect(found);
}

fn expectChildOutputLine(session: *PtySession, expected: []const u8) !void {
    const contents = try session.terminal.term.plainString(std.testing.allocator);
    defer std.testing.allocator.free(contents);
    var it = std.mem.splitScalar(u8, contents, '\n');
    while (it.next()) |line| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, " "), expected)) return;
    }
    std.debug.print("child output did not contain '{s}':\n{s}\n", .{ expected, contents });
    return error.TestExpectedEqual;
}

test "macOS size query replies with the resized grid through the PTY" {
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/bin/sh",
        .command = "stty -echo -icanon min 0 time 10; printf '\\033[18t'; reply=$(dd bs=1 count=11 2>/dev/null); test \"$reply\" = \"$(printf '\\033[8;32;100t')\" && printf 'SIZE_OK\\n'",
    });
    defer session.deinit();
    try session.resize(100, 32);
    try drainToEof(&session);
    const result = try session.wait();
    try std.testing.expectEqual(@as(u8, 0), result.exited);
    try expectChildOutputLine(&session, "SIZE_OK");
}

test "macOS PTY injects configured env entries into the child" {
    // MOSTTY-58: a `env = NAME=VALUE` line must be visible to the child process.
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/bin/sh",
        .command = "printf '%s\\n' \"$MOSTTY_TEST_ENV\"",
        .env = &.{.{ .name = "MOSTTY_TEST_ENV", .value = "from-config" }},
    });
    defer session.deinit();

    try drainToEof(&session);
    const exit = try session.wait();
    try std.testing.expectEqual(@as(u8, 0), exit.exited);
    try expectChildOutputLine(&session, "from-config");
}

test "a configured env entry overrides the inherited variable of the same name" {
    // The config is the more specific source, so it must win over whatever the
    // launching process exported — otherwise the key would silently do nothing
    // for the variables users most want to change (PATH, LANG, TERM).
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/bin/sh",
        // HOME is always inherited, so it proves the replacement rather than an
        // append; TERM additionally proves the forced default is overridable.
        .command = "printf '%s %s\\n' \"$HOME\" \"$TERM\"",
        .env = &.{
            .{ .name = "HOME", .value = "/config-home" },
            .{ .name = "TERM", .value = "dumb" },
        },
    });
    defer session.deinit();

    try drainToEof(&session);
    _ = try session.wait();
    try expectChildOutputLine(&session, "/config-home dumb");
}

test "a duplicated env name resolves to the last entry, as on Windows" {
    // Config keeps duplicate `env` lines in declaration order. Emitting both
    // would leave the winner up to the child's libc; the config format's rule
    // everywhere else is that the later line wins, and Windows implements that
    // explicitly, so macOS must not diverge.
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/bin/sh",
        .command = "printf '%s %s\\n' \"$MOSTTY_DUP\" \"$(env | grep -c '^MOSTTY_DUP=')\"",
        .env = &.{
            .{ .name = "MOSTTY_DUP", .value = "first" },
            .{ .name = "MOSTTY_DUP", .value = "last" },
        },
    });
    defer session.deinit();

    try drainToEof(&session);
    _ = try session.wait();
    try expectChildOutputLine(&session, "last 1");
}

test "macOS PTY forces TERM when the config leaves it alone" {
    // Without a config entry the VT's own capabilities decide TERM, so an
    // inherited value must not leak through to the child.
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/bin/sh",
        .command = "printf '%s\\n' \"$TERM\"",
    });
    defer session.deinit();

    try drainToEof(&session);
    _ = try session.wait();
    try expectChildOutputLine(&session, "xterm-256color");
}

test "macOS PTY reports an exec failure without leaving a child session" {
    var session: PtySession = undefined;
    try std.testing.expectError(error.ShellExecFailed, session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 80,
        .rows = 24,
        .shell = "/definitely/not/a/shell",
    }));
}

test "bundled zsh integration preserves startup files and reports live directory and prompt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", arena.allocator());
    const resources = try std.fs.path.join(arena.allocator(), &.{ root, "resources", "mostty" });
    const zdotdir = try std.fs.path.join(arena.allocator(), &.{ root, "tests", "macos", "shell-startup" });
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 120,
        .rows = 24,
        .shell = "/bin/zsh",
        .working_directory = "/",
        .shell_integration = true,
        .integration_resources = resources,
        .env = &.{.{ .name = "ZDOTDIR", .value = zdotdir }},
    });
    defer session.deinit();
    try waitForIntegratedPrompt(&session, "/");
    try session.write("printf '\\n%s\\n' \"$MOSTTY_STARTUP\"; cd /usr; false\r");
    try waitForIntegratedPrompt(&session, "/usr");
    try expectChildOutputLine(&session, "env:profile:rc");
    try std.testing.expect(session.terminal.term.cursorIsAtPrompt());
}

fn waitForIntegratedPrompt(session: *PtySession, path: []const u8) !void {
    var buffer: [8192]u8 = undefined;
    // Bound a broken integration to ten seconds rather than hanging CI.
    for (0..200) |_| {
        if (session.terminal.term.getPwd()) |pwd| {
            if (std.mem.endsWith(u8, pwd, path) and session.terminal.term.cursorIsAtPrompt()) return;
        }
        var fds = [_]posix.pollfd{.{ .fd = session.master_fd, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, 50) == 0) continue;
        const count = posix.read(session.master_fd, &buffer) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (count == 0) return error.UnexpectedShellExit;
        session.terminal.feed(buffer[0..count]);
    }
    return error.ShellIntegrationTimeout;
}

test "bundled system Bash manual integration preserves ENV and reports command completion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", arena.allocator());
    const resources = try std.fs.path.join(arena.allocator(), &.{ root, "resources", "mostty" });
    var session: PtySession = undefined;
    try session.init(.{
        .io = std.testing.io,
        .terminal_allocator = std.testing.allocator,
        .stream_allocator = std.testing.allocator,
        .cols = 120,
        .rows = 24,
        .shell = "/bin/bash",
        .working_directory = "/",
        .shell_integration = true,
        .integration_resources = resources,
        .env = &.{.{ .name = "ENV", .value = "/original-env-marker" }},
    });
    defer session.deinit();
    try session.write("source \"$MOSTTY_RESOURCES_DIR/shell-integration/bash/mostty.bash\"\r");
    try waitForIntegratedPrompt(&session, "/");
    try session.write("printf '\\n%s\\n' \"$ENV\"; cd /usr; false\r");
    try waitForIntegratedPrompt(&session, "/usr");
    try expectChildOutputLine(&session, "/original-env-marker");
    try std.testing.expect(session.terminal.term.cursorIsAtPrompt());
}
