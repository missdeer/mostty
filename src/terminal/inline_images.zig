const InlineImages = @This();
const std = @import("std");
const vt = @import("vt");
const Sixel = @import("sixel.zig");

// Platforms install a file decoder separately from Kitty's PNG-only hook.
pub var decode_image: ?vt.sys.DecodePngFn = null;

allocator: std.mem.Allocator,
enabled: bool = true,
state: enum { normal, prefix, payload, escape } = .normal,
kind: enum { sixel, iterm, iterm_begin, iterm_part, iterm_end, status, program_resume } = .sixel,
prefix: [64]u8 = undefined,
prefix_len: usize = 0,
payload: std.ArrayList(u8) = .empty,
discard: bool = false,
transparent: bool = false,
transfer: std.ArrayList(u8) = .empty,
transferring: bool = false,

// Keep common small transfers warm without retaining a one-off large encoded
// image for the lifetime of every pane. This is not a payload size limit.
pub const retained_scratch_limit = 1024 * 1024;

fn clearScratch(self: *InlineImages, buffer: *std.ArrayList(u8)) void {
    if (buffer.capacity > retained_scratch_limit) {
        buffer.deinit(self.allocator);
        buffer.* = .empty;
    } else buffer.clearRetainingCapacity();
}

pub fn discardTransfer(self: *InlineImages) void {
    self.transferring = false;
    self.clearScratch(&self.transfer);
    self.clearScratch(&self.payload);
}

pub fn deinit(self: *InlineImages) void {
    self.payload.deinit(self.allocator);
    self.transfer.deinit(self.allocator);
}

pub fn feed(self: *InlineImages, stream: anytype, bytes: []const u8) void {
    var i: usize = 0;
    while (i < bytes.len) {
        if (self.state == .normal and stream.parser.state != .escape) {
            // Preserve the upstream bulk text/APC path between escapes.
            const end = if (std.mem.indexOfScalar(u8, bytes[i..], 0x1b)) |n| i + n + 1 else bytes.len;
            stream.nextSlice(bytes[i..end]);
            i = end;
            continue;
        }
        if (self.state == .payload) {
            // Image bodies are usually long runs without protocol controls.
            // Preserve the state machine at every terminator, but append the
            // ordinary bytes in one operation instead of one grow/check each.
            var count = bytes.len - i;
            // Scalar-byte searches use std's vectorized implementation. Bound
            // each subsequent search by the earliest control already found.
            inline for (.{ 0x07, 0x18, 0x1a, 0x1b }) |control| {
                count = std.mem.indexOfScalar(u8, bytes[i..][0..count], control) orelse count;
            }
            if (count > 0) {
                if (!self.discard) {
                    const available = self.payloadLimit() -| self.payload.items.len;
                    self.payload.appendSlice(self.allocator, bytes[i..][0..@min(count, available)]) catch {
                        self.discard = true;
                    };
                    if (count > available) self.discard = true;
                }
                i += count;
                continue;
            }
        }
        self.next(stream, bytes[i]);
        i += 1;
    }
}

fn next(self: *InlineImages, stream: anytype, ch: u8) void {
    switch (self.state) {
        .normal => {
            if (stream.parser.state == .escape and (ch == 'P' or ch == ']')) {
                self.kind = if (ch == 'P') .sixel else .iterm;
                self.prefix[0] = ch;
                self.prefix_len = 1;
                self.state = .prefix;
            } else stream.nextSlice(&.{ch});
        },
        .prefix => {
            if (self.prefix_len == self.prefix.len) {
                self.forwardPrefix(stream, ch);
                return;
            }
            self.prefix[self.prefix_len] = ch;
            self.prefix_len += 1;
            const prefix = self.prefix[0..self.prefix_len];
            const matched = switch (self.kind) {
                .iterm, .iterm_begin, .iterm_part, .iterm_end, .status, .program_resume => blk: {
                    inline for (.{
                        .{ "]1337;File=", .iterm },
                        .{ "]1337;MultipartFile=", .iterm_begin },
                        .{ "]1337;FilePart=", .iterm_part },
                        .{ "]1337;FileEnd", .iterm_end },
                        .{ "]7501;", .status },
                        .{ "]7577;", .program_resume },
                    }) |entry| {
                        if (std.mem.startsWith(u8, entry[0], prefix)) {
                            if (prefix.len == entry[0].len) self.kind = entry[1];
                            break :blk prefix.len == entry[0].len;
                        }
                    }
                    stream.nextSlice(prefix);
                    self.state = .normal;
                    return;
                },
                .sixel => blk: {
                    if (ch != 'q' and ch != ';' and !std.ascii.isDigit(ch)) {
                        stream.nextSlice(prefix);
                        self.state = .normal;
                        return;
                    }
                    break :blk ch == 'q';
                },
            };
            if (matched) {
                // The held introducer belongs to us; cancel upstream's ESC.
                stream.nextSlice("\x18");
                self.state = .payload;
                self.discard = !self.enabled and self.kind != .status and self.kind != .program_resume;
                self.transparent = false;
                self.payload.clearRetainingCapacity();
                if (self.kind == .sixel) {
                    var params = std.mem.splitScalar(u8, prefix[1 .. prefix.len - 1], ';');
                    _ = params.next();
                    self.transparent = std.mem.eql(u8, params.next() orelse "", "1");
                }
            }
        },
        .payload => switch (ch) {
            0x18, 0x1a => {
                self.transferring = false;
                self.reset();
            },
            0x1b => self.state = .escape,
            0x07 => if (self.kind != .sixel) {
                self.finishStream(stream);
            },
            else => {
                if (!self.discard) {
                    if (self.payload.items.len == self.payloadLimit()) {
                        self.discard = true;
                    } else self.payload.append(self.allocator, ch) catch {
                        self.discard = true;
                    };
                }
            },
        },
        .escape => {
            if (ch == '\\') {
                self.finishStream(stream);
            } else {
                self.transferring = false;
                self.reset();
                stream.nextSlice("\x1b");
                self.next(stream, ch);
            }
        },
    }
}

fn payloadLimit(self: *const InlineImages) usize {
    return if (self.kind == .status or self.kind == .program_resume) 4087 else Sixel.max_bytes;
}

fn finishStream(self: *InlineImages, stream: anytype) void {
    if (self.kind == .status or self.kind == .program_resume) {
        defer self.reset();
        if (!self.discard) stream.handler.programReport(self.kind == .program_resume, self.payload.items);
    } else self.finish(stream.handler.terminal);
}

fn forwardPrefix(self: *InlineImages, stream: anytype, ch: u8) void {
    stream.nextSlice(self.prefix[0..self.prefix_len]);
    stream.nextSlice(&.{ch});
    self.state = .normal;
}

fn reset(self: *InlineImages) void {
    self.state = .normal;
    self.clearScratch(&self.payload);
    // FilePart resets the OSC parser but still owns an unfinished transfer.
    if (!self.transferring) self.clearScratch(&self.transfer);
}

fn finish(self: *InlineImages, term: *vt.Terminal) void {
    defer self.reset();
    if (!self.enabled or self.discard) {
        self.transferring = false;
        return;
    }
    self.complete(term) catch |err| {
        self.transferring = false;
        std.log.warn("inline image rejected: {s}", .{@errorName(err)});
    };
}

fn complete(self: *InlineImages, term: *vt.Terminal) !void {
    switch (self.kind) {
        .status, .program_resume => unreachable,
        .sixel, .iterm => try self.display(term, self.payload.items),
        .iterm_begin => {
            self.transferring = false;
            // A replacement cancels the old transfer, but payload already
            // contains the new header and must survive until it is copied.
            self.clearScratch(&self.transfer);
            try self.transfer.appendSlice(self.allocator, self.payload.items);
            try self.transfer.append(self.allocator, ':');
            self.transferring = true;
        },
        .iterm_part => {
            if (!self.transferring) return;
            if (self.payload.items.len > Sixel.max_bytes -| self.transfer.items.len) return error.InvalidData;
            try self.transfer.appendSlice(self.allocator, self.payload.items);
        },
        .iterm_end => {
            if (!self.transferring) return;
            self.transferring = false;
            if (self.payload.items.len != 0) return error.InvalidData;
            try self.display(term, self.transfer.items);
            self.transfer.clearRetainingCapacity();
        },
    }
}

fn display(self: *InlineImages, term: *vt.Terminal, payload: []const u8) !void {
    const cell_width = term.width_px / term.cols;
    const cell_height = term.height_px / term.rows;
    if (cell_width == 0 or cell_height == 0) return error.InvalidSize;
    const alloc = term.gpa();
    const bg: vt.color.RGB = term.colors.background.get() orelse .{ .r = 0, .g = 0, .b = 0 };
    const image = switch (self.kind) {
        .sixel => try Sixel.decode(alloc, payload, self.transparent, .{ bg.r, bg.g, bg.b, 255 }),
        else => try decodeFile(alloc, payload, term.width_px, term.height_px, cell_width, cell_height),
    };
    var owned = true;
    defer if (owned) alloc.free(image.data);
    const screen = term.screens.active;
    const storage = &screen.kitty_images;
    // Allocate from upstream's implicit-ID range, skipping resident IDs.
    var id = storage.next_image_id;
    while (id == 0 or storage.imageById(id) != null) id +%= 1;
    storage.next_image_id = id +% 1;
    const pin = try screen.pages.trackPin(screen.cursor.page_pin.*);
    var pin_owned = true;
    defer if (pin_owned) screen.pages.untrackPin(pin);
    try storage.addImage(term.io(), alloc, screen, .{
        .id = id,
        .width = image.width,
        .height = image.height,
        .format = .rgba,
        .data = .{ .complete = image.data },
        .metadata = .{ .implicit_id = true },
    });
    owned = false;
    try storage.addPlacement(term.io(), alloc, screen, id, 0, .{ .location = .{ .pin = pin } });
    pin_owned = false;
    // A following prompt starts on the first complete row below the image.
    const rows = std.math.divCeil(u32, image.height, cell_height) catch unreachable;
    term.carriageReturn();
    for (0..rows) |_| try term.index();
}

fn decodeFile(allocator: std.mem.Allocator, payload: []const u8, viewport_width: u32, viewport_height: u32, cell_width: u32, cell_height: u32) !vt.sys.Image {
    const colon = std.mem.indexOfScalar(u8, payload, ':') orelse return error.InvalidData;
    var inline_image = false;
    var preserve_aspect = true;
    var width: ?u32 = null;
    var height: ?u32 = null;
    var options = std.mem.splitScalar(u8, payload[0..colon], ';');
    while (options.next()) |option| {
        const equals = std.mem.indexOfScalar(u8, option, '=') orelse continue;
        const key = option[0..equals];
        const value = option[equals + 1 ..];
        if (std.mem.eql(u8, key, "inline")) {
            inline_image = std.mem.eql(u8, value, "1");
        } else if (std.mem.eql(u8, key, "width")) {
            width = try dimension(value, viewport_width, cell_width);
        } else if (std.mem.eql(u8, key, "height")) {
            height = try dimension(value, viewport_height, cell_height);
        } else if (std.mem.eql(u8, key, "preserveAspectRatio")) {
            preserve_aspect = !std.mem.eql(u8, value, "0");
        }
    }
    if (!inline_image) return error.InvalidData;
    const decoder = std.base64.standard.Decoder;
    const encoded = payload[colon + 1 ..];
    const data = try allocator.alloc(u8, try decoder.calcSizeForSlice(encoded));
    defer allocator.free(data);
    try decoder.decode(data, encoded);
    const decode = decode_image orelse vt.sys.decode_png orelse return error.UnsupportedFormat;
    const image = try decode(allocator, data);
    var image_owned = true;
    defer if (image_owned) allocator.free(image.data);
    if (image.width == 0 or image.height == 0) return error.InvalidData;
    const source_count = try std.math.mul(usize, image.width, image.height);
    if (image.data.len != try std.math.mul(usize, source_count, 4)) return error.InvalidData;
    var w = width orelse image.width;
    var h = height orelse image.height;
    if (preserve_aspect) {
        const sx = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(image.width));
        const sy = @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(image.height));
        const scale = if (width == null and height != null) sy else if (height == null and width != null) sx else @min(sx, sy);
        w = @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(image.width)) * scale)));
        h = @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(image.height)) * scale)));
    }
    if (w == 0 or h == 0 or w > Sixel.max_dimension or h > Sixel.max_dimension or @as(usize, w) * h * 4 > Sixel.max_bytes) return error.InvalidSize;
    if (w == image.width and h == image.height) {
        image_owned = false;
        return image;
    }
    const pixels = try allocator.alloc(u8, @as(usize, w) * h * 4);
    for (0..h) |y| {
        for (0..w) |x| {
            const source = ((y * image.height / h) * image.width + x * image.width / w) * 4;
            @memcpy(pixels[(y * w + x) * 4 ..][0..4], image.data[source..][0..4]);
        }
    }
    return .{ .width = w, .height = h, .data = pixels };
}

fn dimension(value: []const u8, viewport: u32, cell: u32) !?u32 {
    if (std.mem.eql(u8, value, "auto")) return null;
    const pixels = std.mem.endsWith(u8, value, "px");
    const percent = std.mem.endsWith(u8, value, "%");
    const digits = value[0 .. value.len - @as(usize, if (pixels) 2 else if (percent) 1 else 0)];
    const n = std.fmt.parseInt(u32, digits, 10) catch return error.InvalidSize;
    const result: u64 = if (pixels) n else if (percent) @as(u64, n) * viewport / 100 else @as(u64, n) * cell;
    if (result == 0 or result > Sixel.max_dimension) return error.InvalidSize;
    return @intCast(result);
}

test "iTerm dimensions interpret pixels, cells, percent and auto" {
    try std.testing.expectEqual(@as(?u32, 17), try dimension("17px", 800, 8));
    try std.testing.expectEqual(@as(?u32, 80), try dimension("10", 800, 8));
    try std.testing.expectEqual(@as(?u32, 400), try dimension("50%", 800, 8));
    try std.testing.expectEqual(@as(?u32, null), try dimension("auto", 800, 8));
    try std.testing.expectError(error.InvalidSize, dimension("0", 800, 8));
    try std.testing.expectError(error.InvalidSize, dimension("4294967295", 800, 8));
}

test "image decode releases compressed and original pixels before returning scaled data" {
    const Decoder = struct {
        fn decode(allocator: std.mem.Allocator, _: []const u8) vt.sys.DecodeError!vt.sys.Image {
            const pixels = try allocator.alloc(u8, 4);
            @memset(pixels, 255);
            return .{ .width = 1, .height = 1, .data = pixels };
        }
    };
    const previous = decode_image;
    decode_image = Decoder.decode;
    defer decode_image = previous;
    var counted: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;
    defer std.testing.expect(counted.deinit() == .ok) catch @panic("image scratch leaked");
    for (0..16) |_| {
        const image = try decodeFile(counted.allocator(), "inline=1;width=2px;height=2px:AAAA", 800, 600, 8, 16);
        try std.testing.expectEqual(@as(usize, 16), counted.total_requested_bytes);
        counted.allocator().free(image.data);
        try std.testing.expectEqual(@as(usize, 0), counted.total_requested_bytes);
    }
}

test "same-size image transfers decoder pixels without an output allocation or copy" {
    const Decoder = struct {
        var original: [*]u8 = undefined;
        const pixels = [_]u8{ 11, 22, 33, 0, 44, 55, 66, 127 };
        fn decode(allocator: std.mem.Allocator, _: []const u8) vt.sys.DecodeError!vt.sys.Image {
            const data = try allocator.dupe(u8, &pixels);
            original = data.ptr;
            return .{ .width = 2, .height = 1, .data = data };
        }
    };
    const previous = decode_image;
    decode_image = Decoder.decode;
    defer decode_image = previous;
    for ([_][]const u8{
        "inline=1:AAAA",
        "inline=1;width=2px;height=1px:AAAA",
        "inline=1;width=2px;height=2px:AAAA", // Aspect fit is still the original size.
        "inline=1;width=2px;height=1px;preserveAspectRatio=0:AAAA",
    }) |payload| {
        // Only base64 scratch + decoder pixels may allocate. A third allocation fails.
        var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
        const image = try decodeFile(counted.allocator(), payload, 800, 600, 8, 16);
        try std.testing.expectEqual(@as(usize, 2), counted.allocations);
        try std.testing.expectEqual(Decoder.original, image.data.ptr);
        try std.testing.expectEqual(std.hash.Wyhash.hash(0, &Decoder.pixels), std.hash.Wyhash.hash(0, image.data));
        try std.testing.expectEqual(@as(usize, 8), counted.allocated_bytes - counted.freed_bytes);
        counted.allocator().free(image.data);
        try std.testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
    }
}

test "image decode failures release scratch and decoder pixels" {
    const Decoder = struct {
        var malformed = false;
        fn decode(allocator: std.mem.Allocator, _: []const u8) vt.sys.DecodeError!vt.sys.Image {
            const pixels = try allocator.alloc(u8, if (malformed) 3 else 4);
            @memset(pixels, 255);
            return .{ .width = 1, .height = 1, .data = pixels };
        }
    };
    const previous = decode_image;
    decode_image = Decoder.decode;
    defer decode_image = previous;
    for (0..3) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, decodeFile(failing.allocator(), "inline=1;width=2px;height=2px:AAAA", 800, 600, 8, 16));
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    Decoder.malformed = true;
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    try std.testing.expectError(error.InvalidData, decodeFile(counted.allocator(), "inline=1:AAAA", 800, 600, 8, 16));
    try std.testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}
