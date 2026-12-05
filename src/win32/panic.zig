const std = @import("std");
const win32 = @import("win32").everything;

threadlocal var thread_is_panicking = false;
var writing_dump: std.atomic.Value(bool) = .init(false);

pub fn threadIsPanicking() bool {
    return thread_is_panicking;
}

/// Latches the panic state; true only for the entry that owns crash reporting.
pub fn enterPanic() bool {
    if (thread_is_panicking) return false;
    thread_is_panicking = true;
    return true;
}

pub fn panicHandler(msg: []const u8, ret_addr: ?usize) noreturn {
    if (enterPanic()) {
        crashMessageBox(msg, ret_addr orelse @returnAddress());
    }
    std.debug.defaultPanic(msg, ret_addr);
}

fn crashMessageBox(msg: []const u8, ret_addr: usize) void {
    var arena_instance: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    // don't free, we're about to crash
    const arena = arena_instance.allocator();
    var allocating: std.Io.Writer.Allocating = .init(arena);
    var report_failed = false;
    writeCrash(&allocating.writer, msg, ret_addr) catch {
        report_failed = true;
    };
    // Preserve the original report in the dump before adding the save result.
    const dump_path = saveCrashDump(arena, allocating.written(), ret_addr) catch |err| blk: {
        allocating.writer.print("\n\nCrash dump failed: {s}", .{@errorName(err)}) catch {
            report_failed = true;
        };
        break :blk null;
    };
    if (dump_path) |path| allocating.writer.print("\n\nCrash dump saved: {s}", .{path}) catch {
        report_failed = true;
    };
    allocating.writer.writeByte(0) catch {
        report_failed = true;
    };
    const final_msg: [*:0]const u8 = blk: {
        if (report_failed) {
            const marker = "[TRUNCATED]";
            const buf = allocating.writer.buffer;
            if (buf.len <= marker.len) break :blk "failed to allocate memory for error";
            const max_start = buf.len - marker.len - 1;
            const start = @min(allocating.writer.end, max_start);
            @memcpy(buf[start..][0..marker.len], marker);
            buf[start + marker.len] = 0;
        }
        break :blk @ptrCast(allocating.writer.buffer.ptr);
    };
    _ = win32.MessageBoxA(null, final_msg, "Mostty Crashed", .{ .ICONHAND = 1 });
}

fn writeCrash(writer: *std.Io.Writer, msg: []const u8, ret_addr: usize) error{WriteFailed}!void {
    try writer.print("{s}\n\n", .{msg});
    try std.debug.writeCurrentStackTrace(
        .{ .first_address = ret_addr },
        .{ .writer = writer, .mode = .no_color },
    );
}

fn saveCrashDump(arena: std.mem.Allocator, report: []const u8, ret_addr: usize) ![]const u8 {
    // DbgHelp is single-threaded; a concurrent panic must not enter it again.
    if (writing_dump.swap(true, .acq_rel)) return error.CrashDumpAlreadyInProgress;
    defer writing_dump.store(false, .release);

    const environ: std.process.Environ = .{ .block = .global };
    const local = try environ.getAlloc(arena, "LOCALAPPDATA");
    const app_dir = try std.fs.path.join(arena, &.{ local, "Mostty" });
    const dump_dir = try std.fs.path.join(arena, &.{ app_dir, "crashes" });
    for ([_][]const u8{ app_dir, dump_dir }) |dir| {
        const dir_w = try std.unicode.utf8ToUtf16LeAllocZ(arena, dir);
        if (win32.CreateDirectoryW(dir_w, null) == 0 and win32.GetLastError() != .ERROR_ALREADY_EXISTS)
            return error.CreateCrashDirectoryFailed;
    }
    const path = try std.fmt.allocPrint(arena, "{s}\\Mostty-{d}-{d}-{d}.dmp", .{
        dump_dir, win32.GetCurrentProcessId(), win32.GetCurrentThreadId(), win32.GetTickCount64(),
    });
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(arena, path);
    const file = win32.CreateFileW(path_w, @bitCast(win32.GENERIC_WRITE), .{ .READ = 1 }, null, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, null);
    if (file == win32.INVALID_HANDLE_VALUE) return error.CreateCrashDumpFailed;
    var complete = false;
    defer {
        win32.closeHandle(file);
        if (!complete) _ = win32.DeleteFileW(path_w);
    }

    // An explicit context keeps the calling panic thread's stack usable in cdb.
    var context: win32.CONTEXT = undefined;
    win32.RtlCaptureContext(&context);
    var exception = std.mem.zeroes(win32.EXCEPTION_RECORD);
    exception.ExceptionCode = @bitCast(@as(u32, 0xe04d5354)); // Mostty software panic, not an access violation.
    exception.ExceptionAddress = @ptrFromInt(ret_addr);
    var pointers: win32.EXCEPTION_POINTERS = .{ .ExceptionRecord = &exception, .ContextRecord = &context };
    var info: win32.MINIDUMP_EXCEPTION_INFORMATION = .{
        .ThreadId = win32.GetCurrentThreadId(),
        .ExceptionPointers = &pointers,
        .ClientPointers = 0,
    };
    const comment = try arena.dupeSentinel(u8, report, 0);
    var stream: win32.MINIDUMP_USER_STREAM = .{
        .Type = @backingInt(win32.CommentStreamA),
        .BufferSize = @intCast(comment.len + 1),
        .Buffer = comment.ptr,
    };
    var streams: win32.MINIDUMP_USER_STREAM_INFORMATION = .{ .UserStreamCount = 1, .UserStreamArray = &stream };
    // shortcut: in-process dumps are best effort; use an external writer if panic-time deadlocks occur.
    if (win32.MiniDumpWriteDump(win32.GetCurrentProcess(), win32.GetCurrentProcessId(), file, .{
        .WithIndirectlyReferencedMemory = 1,
        .WithThreadInfo = 1,
    }, &info, &streams, null) == 0) {
        return error.WriteCrashDumpFailed;
    }
    complete = true;
    return path;
}

test "only the first panic entry on a thread reports the crash" {
    const Probe = struct {
        first: bool = false,
        nested: bool = false,

        fn run(self: *@This()) void {
            self.first = enterPanic();
            self.nested = enterPanic();
        }
    };

    var probe: Probe = .{};
    const thread = try std.Thread.spawn(.{}, Probe.run, .{&probe});
    thread.join();

    try std.testing.expect(probe.first);
    // A re-entrant panic must not report again, so the crash the user sees stays
    // the first one.
    try std.testing.expect(!probe.nested);
    try std.testing.expect(!threadIsPanicking());
}
