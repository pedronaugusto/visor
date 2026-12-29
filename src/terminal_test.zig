//! `Terminal` over a pseudo-terminal: what the far end is sent, and the mode
//! the near end is left in.

const std = @import("std");
const builtin = @import("builtin");
const conduit = @import("dependencies.zig").conduit;
const conduit_tty = @import("dependencies.zig").tty;
const intake = @import("intake.zig");
const morse = @import("dependencies.zig").morse;
const reactor = @import("dependencies.zig").reactor;
const system = @import("system.zig");
const Screen = @import("screen.zig").Screen;
const Terminal = @import("terminal.zig").Terminal;
const tty_mod = @import("tty.zig");
const expect = @import("shakedown").expect;

const testing = std.testing;
const Io = std.Io;
const is_windows = builtin.target.os.tag == .windows;

/// A wait long enough for a loaded machine, on what must come.
const patient: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };

/// The near end once more, for a `Terminal` to own and close: `pair` keeps
/// its own.
fn nearEnd(pair: *const conduit.Pty) !Io.File {
    const near = pair.slaveFile();
    const rc = std.posix.system.dup(near.handle);
    if (std.posix.errno(rc) != .SUCCESS) return error.Unexpected;
    return .{ .handle = @intCast(rc), .flags = near.flags };
}

/// Everything the far end is sent, until `part` is in it. A terminal that is
/// never sent it fails the test and does not hang it.
fn sent(pair: *const conduit.Pty, buf: []u8, part: []const u8) ![]const u8 {
    const far = pair.readFile();
    var got: usize = 0;
    while (std.mem.find(u8, buf[0..got], part) == null) {
        if (got == buf.len) return error.NoSpaceLeft;
        try reactor.wait(testing.io, .{ .readable = far.handle }, patient);
        const n = try intake.readStreaming(far, testing.io, &.{buf[got..]});
        if (n == 0) return error.EndOfStream;
        got += n;
    }
    return buf[0..got];
}

/// Takes what the far end was sent so far, so that its buffer never fills.
fn drain(pair: *const conduit.Pty) !void {
    const far = pair.readFile();
    var buf: [1024]u8 = undefined;
    while (true) {
        reactor.wait(testing.io, .{ .readable = far.handle }, .{ .duration = .{ .raw = .zero, .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => return,
            else => |e| return e,
        };
        if (try intake.readStreaming(far, testing.io, &.{&buf}) == 0) return;
    }
}

/// Types at the far end.
fn typed(pair: *const conduit.Pty, bytes: []const u8) !void {
    try pair.writeFile().writeStreamingAll(testing.io, bytes);
}

/// A terminal that waits for the last question and then answers in `parts`,
/// a moment apart.
fn answer(pair: *const conduit.Pty, parts: []const []const u8) anyerror!void {
    var seen: [4096]u8 = undefined;
    _ = try sent(pair, &seen, "\x1b[c");
    for (parts, 0..) |part, i| {
        if (i > 0) try testing.io.sleep(.fromMilliseconds(10), .awake);
        try typed(pair, part);
    }
}

/// The attributes the near end has, read through conduit as `tty.zig`'s
/// tests read them: raw mode hands back what it found.
fn attributesOf(pair: *const conduit.Pty) !std.posix.termios {
    const handle = pair.slaveFile().handle;
    const found = try conduit_tty.rawMode(testing.io, handle);
    try conduit_tty.restore(testing.io, handle, found);
    return found.termios;
}

fn expectMode(before: std.posix.termios, pair: *const conduit.Pty) !void {
    var after = try attributesOf(pair);
    // Not part of the mode: a BSD kernel sets it whenever canonical mode
    // comes back with input waiting.
    if (@hasField(@TypeOf(after.lflag), "PENDIN")) after.lflag.PENDIN = before.lflag.PENDIN;
    try expect.equal(before.lflag, after.lflag);
    try expect.equal(before.iflag, after.iflag);
    try expect.equal(before.oflag, after.oflag);
}

/// The tests' own `Io`, but for what the next writes do.
const Writes = struct {
    const Plan = union(enum) {
        /// The next write takes this many bytes, and the one after fails.
        part: usize,
        /// Every write fails.
        fail,
        /// The next write is where the program panics: the handler gives the
        /// terminals back, and the write never happens.
        panic,
        /// Every write is accepted and goes nowhere.
        drop,
    };

    var plan: Plan = .fail;
    var offered: [4096]u8 = undefined;
    var offered_len: usize = 0;
    var table: Io.VTable = undefined;

    /// The `Io`, until the next call.
    fn planned(what: Plan) Io {
        plan = what;
        offered_len = 0;
        table = testing.io.vtable.*;
        table.operate = &operate;
        return .{ .userdata = testing.io.userdata, .vtable = &table };
    }

    /// The bytes the write that was cut short was given.
    fn whole() []const u8 {
        return offered[0..offered_len];
    }

    fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
        if (operation != .file_write_streaming) return testing.io.vtable.operate(userdata, operation);
        const write = operation.file_write_streaming;
        switch (plan) {
            .part => |count| {
                const bytes = write.data[0];
                offered_len = @min(bytes.len, offered.len);
                @memcpy(offered[0..offered_len], bytes[0..offered_len]);
                plan = .fail;
                return testing.io.vtable.operate(userdata, .{ .file_write_streaming = .{
                    .file = write.file,
                    .data = &.{bytes[0..@min(count, bytes.len)]},
                } });
            },
            .fail => {},
            .panic => {
                plan = .fail;
                tty_mod.restoreGlobal();
            },
            .drop => {
                var count = write.header.len;
                for (write.data) |bytes| count += bytes.len;
                return .{ .file_write_streaming = count };
            },
        }
        return .{ .file_write_streaming = error.InputOutput };
    }
};

test "every Terminal function takes a pointer" {
    const offenders = comptime blk: {
        @setEvalBranchQuota(10_000);
        var names: []const u8 = "";
        for (@typeInfo(Terminal).@"struct".decl_names) |name| {
            const info = switch (@typeInfo(@TypeOf(@field(Terminal, name)))) {
                .@"fn" => |info| info,
                else => continue,
            };
            for (info.param_types) |Param| if (Param.? == Terminal) {
                names = names ++ " " ++ name;
            };
            const Returned = info.return_type.?;
            const Payload = switch (@typeInfo(Returned)) {
                .error_union => |union_info| union_info.payload,
                else => Returned,
            };
            if (Payload == Terminal) names = names ++ " " ++ name;
        }
        break :blk names;
    };
    try testing.expectEqualStrings("", offenders);
}

test "a panic between entering and the first frame restores a pseudo-terminal" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const before = try attributesOf(&pair);
    var seen: [4096]u8 = undefined;
    {
        const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null });
        defer terminal.close(testing.io);
        _ = try sent(&pair, &seen, "\x1b[?2004h");
        // What the panic handler does: no argument, no allocation, no failure.
        tty_mod.restoreGlobal();
        const undone = try sent(&pair, &seen, "\x1b[?1049l");
        try testing.expect(std.mem.find(u8, undone, "\x1b[?2004l") != null);
        try expectMode(before, &pair);
    }
    try drain(&pair);
    // The way back is there before the first byte is.
    const file = try nearEnd(&pair);
    defer system.close(file.handle);
    try expect.failure(error.InputOutput, Terminal.open(testing.allocator, Writes.planned(.panic), .{ .file = file, .probe = null }));
    _ = try sent(&pair, &seen, "\x1b[?1049l");
    try expectMode(before, &pair);
}

test "open fails at each step and the terminal is as it was" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const before = try attributesOf(&pair);
    const file = try nearEnd(&pair);

    // Every allocation in turn. The file stays the caller's until one succeeds.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        const opened = Terminal.open(failing.allocator(), testing.io, .{ .file = file, .probe = .{ .timeout = .zero } });
        if (opened) |terminal| {
            terminal.close(testing.io);
            try expectMode(before, &pair);
            break;
        } else |err| {
            try testing.expect(err == error.OutOfMemory);
            try expect.equal(failing.allocated_bytes, failing.freed_bytes);
            try testing.expect(system.statusFlags(file.handle) != null);
            try expectMode(before, &pair);
        }
        try drain(&pair);
    }
    try testing.expect(fail_index > 0);
    try drain(&pair);

    // The first write.
    const again = try nearEnd(&pair);
    defer system.close(again.handle);
    try expect.failure(error.InputOutput, Terminal.open(testing.allocator, Writes.planned(.fail), .{ .file = again }));
    try expectMode(before, &pair);

    // Raw mode, on a file that is no terminal.
    const pipe = try system.pipe();
    defer for (pipe) |end| system.close(end);
    try expect.failure(error.NotATerminal, Terminal.open(testing.allocator, testing.io, .{ .file = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } } }));
    try testing.expect(system.statusFlags(pipe[0]) != null);

    // A terminal whose far end has gone.
    pair.closeMaster(testing.io);
    if (Terminal.open(testing.allocator, testing.io, .{ .file = again })) |terminal| {
        terminal.close(testing.io);
        return error.TestUnexpectedResult;
    } else |_| {}
    try testing.expect(system.statusFlags(again.handle) != null);
}

test "keys typed while the probe waits come first, in order" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const parts = [_][]const u8{ "a\x1b[Ohi\x1b[?62;4c", "\x1b[I" };
    var answering = try testing.io.concurrent(answer, .{ &pair, &parts });
    defer if (answering.cancel(testing.io)) |_| {} else |_| {};
    const terminal = try Terminal.open(testing.allocator, testing.io, .{
        .file = try nearEnd(&pair),
        .probe = .{ .timeout = .fromSeconds(10), .quiet = .fromMilliseconds(300) },
    });
    defer terminal.close(testing.io);
    try answering.await(testing.io);
    try typed(&pair, "z");

    try testing.expect((try terminal.next(testing.io, patient)).?.key.matches(.{ .char = 'a' }, .{}));
    try testing.expect((try terminal.next(testing.io, patient)).? == .focus_out);
    try testing.expectEqualStrings("hi", (try terminal.next(testing.io, patient)).?.text);
    try testing.expect((try terminal.next(testing.io, patient)).? == .reply);
    try testing.expect((try terminal.next(testing.io, patient)).? == .focus_in);
    try testing.expect((try terminal.next(testing.io, patient)).?.key.matches(.{ .char = 'z' }, .{}));
}

test "the modes are fitted to what the probe learned, and to what is learned later" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    var seen: [4096]u8 = undefined;
    {
        const parts = [_][]const u8{"\x1b[?0u\x1b[?62;4c"};
        var answering = try testing.io.concurrent(answer, .{ &pair, &parts });
        defer if (answering.cancel(testing.io)) |_| {} else |_| {};
        const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = .{ .timeout = .fromSeconds(10) } });
        defer terminal.close(testing.io);
        try answering.await(testing.io);
        _ = try sent(&pair, &seen, "\x1b[>1u");
    }
    try drain(&pair);
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = .{ .timeout = .zero } });
    defer terminal.close(testing.io);
    const asked = try sent(&pair, &seen, "\x1b[c");
    try testing.expect(std.mem.find(u8, asked, "\x1b[>1u") == null);
    try typed(&pair, "\x1b[?0u");
    // A frame is due for the modes alone.
    try testing.expect(try terminal.handle(testing.io, (try terminal.read(testing.io, patient)).?));
    try terminal.flush(testing.io);
    _ = try sent(&pair, &seen, "\x1b[>1u");
}

test "an answer after the timeout still changes the next frame" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = .{ .timeout = .zero } });
    defer terminal.close(testing.io);
    var seen: [4096]u8 = undefined;
    _ = try sent(&pair, &seen, "\x1b[c");

    // Until the terminal says it takes direct colour, it is fitted to the palette.
    try (try terminal.begin()).write(0, 0, "x", .{ .fg = .rgb(1, 2, 3) }, .none);
    _ = try terminal.present(testing.io);
    const first = try sent(&pair, &seen, "x");
    try testing.expect(std.mem.find(u8, first, "38;2;") == null);

    // `Tc`, by XTGETTCAP.
    try typed(&pair, "\x1bP1+r5463\x1b\\");
    try testing.expect((try terminal.next(testing.io, patient)).? == .reply);
    _ = try terminal.begin();
    _ = try terminal.present(testing.io);
    _ = try sent(&pair, &seen, "38;2;1;2;3");
}

test "a write that fails half way continues where it stopped" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null });
    defer terminal.close(testing.io);
    var seen: [4096]u8 = undefined;
    try terminal.writer().writeAll("<open>");
    try terminal.flush(testing.io);
    _ = try sent(&pair, &seen, "<open>");

    try (try terminal.begin()).write(3, 1, "x", .{}, .none);
    try expect.failure(error.InputOutput, terminal.present(Writes.planned(.{ .part = 5 })));
    const frame = Writes.whole();
    try testing.expect(frame.len > 5);
    // The frame was drawn: the same screen again adds nothing to it.
    _ = try terminal.present(testing.io);
    try terminal.writer().writeAll("<end>");
    try terminal.flush(testing.io);
    const all = try sent(&pair, &seen, "<end>");
    try testing.expect(std.mem.startsWith(u8, all, frame));
    try testing.expectEqualStrings("<end>", all[frame.len..]);
}

test "leaving gives the screen and the mode back, and closing after it writes nothing" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const before = try attributesOf(&pair);
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null });
    var seen: [4096]u8 = undefined;
    {
        defer terminal.close(testing.io);
        try terminal.writer().writeAll("<last>");
        try terminal.leave(testing.io);
        const undone = try sent(&pair, &seen, "\x1b[?1049l");
        // What was waiting goes out before the screen is left.
        const last = std.mem.find(u8, undone, "<last>").?;
        try testing.expect(std.mem.find(u8, undone[last..], "\x1b[?2004l") != null);
        try expectMode(before, &pair);
        try drain(&pair);
    }
    try expect.failure(error.Timeout, reactor.wait(testing.io, .{ .readable = pair.readFile().handle }, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }));
}

test "a leave whose write fails still restores the screen and the mode" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const before = try attributesOf(&pair);
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null });
    defer terminal.close(testing.io);
    var seen: [4096]u8 = undefined;
    _ = try sent(&pair, &seen, "\x1b[?2004h");
    try expect.failure(error.InputOutput, terminal.leave(Writes.planned(.fail)));
    const undone = try sent(&pair, &seen, "\x1b[?1049l");
    try testing.expect(std.mem.find(u8, undone, "\x1b[?2004l") != null);
    try expectMode(before, &pair);
}

test "modes turned off and not yet sent are undone by a panic and by a leave that fails" {
    if (is_windows) return error.SkipZigTest;
    const off = [_][]const u8{ "\x1b[?1000l", "\x1b[?1006l", "\x1b[?1004l", "\x1b[?2004l", "\x1b[<u" };
    for ([_]bool{ true, false }) |panics| for ([_]@import("render.zig").Mode{ .alt, .@"inline" }) |mode| {
        var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
        defer pair.close(testing.io);
        const terminal = try Terminal.open(testing.allocator, testing.io, .{
            .file = try nearEnd(&pair),
            .probe = null,
            .mode = mode,
            .caps = .{ .kitty_keyboard = true },
            .modes = .{
                .keyboard = .{ .disambiguate_escape_codes = true },
                .mouse = .{ .motion = .press },
                .focus = true,
                .paste = true,
            },
        });
        defer terminal.close(testing.io);
        try terminal.writer().writeAll("<open>");
        try terminal.flush(testing.io);
        var seen: [4096]u8 = undefined;
        _ = try sent(&pair, &seen, "<open>");

        try terminal.setModes(.{});
        if (panics) {
            tty_mod.restoreGlobal();
        } else {
            try expect.failure(error.InputOutput, terminal.leave(Writes.planned(.fail)));
        }
        const undone = try sent(&pair, &seen, if (mode == .alt) "\x1b[?1049l" else "\n\r");
        for (off) |sequence| try expect.equal(@as(usize, 1), std.mem.count(u8, undone, sequence));
        // A mode is undone once: what is sent is owed no more.
        try drain(&pair);
    };

    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null, .modes = .{ .focus = true } });
    defer terminal.close(testing.io);
    try terminal.setModes(.{});
    try terminal.writer().writeAll("<off>");
    try terminal.flush(testing.io);
    var seen: [4096]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try sent(&pair, &seen, "<off>"), "\x1b[?1004l<off>"));
    tty_mod.restoreGlobal();
    try testing.expect(std.mem.find(u8, try sent(&pair, &seen, "\x1b[?1049l"), "\x1b[?1004l") == null);
}

test "a picture that went out half is ended before anything of the way back" {
    if (is_windows) return error.SkipZigTest;
    for ([_]bool{ true, false }) |panics| {
        var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
        defer pair.close(testing.io);
        const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null });
        defer terminal.close(testing.io);
        const half = "\x1b_Gi=1,m=1;AAAA";
        try terminal.writer().writeAll(half);
        try terminal.flush(testing.io);
        var seen: [4096]u8 = undefined;
        try testing.expect(std.mem.endsWith(u8, try sent(&pair, &seen, half), half));
        if (panics) {
            tty_mod.restoreGlobal();
        } else {
            try terminal.writer().writeAll("BBBB\x1b\\");
            try expect.failure(error.InputOutput, terminal.leave(Writes.planned(.fail)));
        }
        const undone = try sent(&pair, &seen, "\x1b[?1049l");
        try testing.expect(std.mem.startsWith(u8, undone, "\x1b\\"));
        try drain(&pair);
    }
}

test "an event that found no memory comes again" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    const terminal = try Terminal.open(failing.allocator(), testing.io, .{ .file = try nearEnd(&pair), .probe = .{ .timeout = .zero } });
    defer terminal.close(testing.io);
    var seen: [4096]u8 = undefined;
    _ = try sent(&pair, &seen, "\x1b[c");
    // The answer turns the keyboard flags on, which has no room to be written.
    const out = terminal.writer();
    try out.splatByteAll(' ', out.buffer.len - out.end);
    try typed(&pair, "\x1b[?0u");
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try expect.failure(error.OutOfMemory, terminal.next(testing.io, patient));
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try testing.expect((try terminal.next(testing.io, patient)).? == .reply);
    try terminal.flush(testing.io);
    _ = try sent(&pair, &seen, "\x1b[>1u");
}

test "output over a mebibyte is given back once it is sent" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null });
    defer terminal.close(testing.io);
    try terminal.writer().splatByteAll(' ', 2 * 1024 * 1024);
    try terminal.flush(Writes.planned(.drop));
    try testing.expect(terminal.writer().buffer.len <= 1024 * 1024);
    try expect.equal(@as(usize, 0), terminal.writer().end);
}

test "a terminal that will not say its size starts at 80 by 24" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{ .rows = 0, .cols = 0 });
    defer pair.close(testing.io);
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null });
    defer terminal.close(testing.io);
    try expect.equal(@as(u16, 80), terminal.windowSize().cells.cols);
    try expect.equal(@as(u16, 24), (try terminal.begin()).dimensions().rows);
}

test "a terminal of more cells than the program takes starts at 80 by 24" {
    if (is_windows) return error.SkipZigTest;
    for ([_]usize{ 100 * 40, 100 * 40 - 1 }, [_]u16{ 100, 80 }) |most, cols| {
        var pair = try conduit.Pty.open(testing.allocator, testing.io, .{ .rows = 40, .cols = 100 });
        defer pair.close(testing.io);
        const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null, .max_cells = most });
        defer terminal.close(testing.io);
        try expect.equal(cols, (try terminal.begin()).dimensions().cols);
    }
}

test "an inline terminal takes the rows asked for and prints above them" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null, .mode = .@"inline", .rows = 3 });
    defer terminal.close(testing.io);
    try expect.equal(@as(u16, 3), (try terminal.begin()).dimensions().rows);
    var lines: Screen = try .init(testing.allocator, .{ .cols = 80, .rows = 1 });
    defer lines.deinit();
    try lines.write(0, 0, "L", .{}, .none);
    _ = try terminal.printAbove(testing.io, &lines);
    var seen: [4096]u8 = undefined;
    _ = try sent(&pair, &seen, "L");
    terminal.setRows(5);
    try expect.equal(@as(u16, 5), (try terminal.begin()).dimensions().rows);
}

test "the probe's image id is one a program numbering from one never reaches" {
    try expect.equal(@as(u32, std.math.maxInt(u32)), Terminal.probe_id.raw());
    const asking: Terminal.Options.Probe = .{};
    try testing.expect(asking.questions.graphics_id.eql(Terminal.probe_id));
    try testing.expect(@TypeOf(asking.questions) == morse.Probe);
}

/// The text a terminal's frames say, painted once and left there.
fn paint(terminal: *Terminal, text: []const u8) !void {
    const screen = try terminal.begin();
    for (text, 0..) |_, i| try screen.write(@intCast(i), 0, text[i..][0..1], .{}, .none);
    _ = try terminal.present(testing.io);
}

/// `parts` in `bytes`, each after the one before it.
fn expectInOrder(bytes: []const u8, parts: []const []const u8) !void {
    var at: usize = 0;
    for (parts) |part| {
        const found = std.mem.findPos(u8, bytes, at, part) orelse {
            try testing.expectEqualStrings(part, bytes[at..]);
            unreachable; // unreachable: `part` is not in what it was just found equal to
        };
        at = found + part.len;
    }
}

test "a terminal is lent as it was found and taken back whole" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const before = try attributesOf(&pair);
    var seen: [8192]u8 = undefined;
    {
        const terminal = try Terminal.open(testing.allocator, testing.io, .{
            .file = try nearEnd(&pair),
            .probe = null,
            .modes = .{ .paste = true, .focus = true },
        });
        defer terminal.close(testing.io);
        try paint(terminal, "held");
        _ = try sent(&pair, &seen, "held");
        try terminal.writer().writeAll("<last>");
        try terminal.lend(testing.io);
        // What was written before goes out first, and the screen last.
        try expectInOrder(try sent(&pair, &seen, "\x1b[?1049l"), &.{ "<last>", "\x1b[?2004l", "\x1b[?1049l" });
        try expectMode(before, &pair);
        try drain(&pair);

        // The other program: it leaves the terminal raw, keys unread and a
        // title half written.
        _ = try conduit_tty.rawMode(testing.io, pair.slaveFile().handle);
        const cut = "\x1b]2;edi";
        try pair.slaveFile().writeStreamingAll(testing.io, cut);
        try testing.expectEqualStrings(cut, try sent(&pair, &seen, cut));
        try terminal.takeBack(testing.io);
        // Its title is ended, what it may have left on is off, and only then
        // the screen and the modes that were asked for.
        const taken = try sent(&pair, &seen, "\x1b[?25l");
        try testing.expect(std.mem.startsWith(u8, taken, "\x1b\\"));
        try expectInOrder(taken, &.{ "\x1b[?1000l", "\x1b[?2004l", "\x1b7\x1b[r\x1b8", "\x1b[?1049h", "\x1b[?2004h", "\x1b[?25l" });
        try testing.expect(std.mem.find(u8, taken, "\x1b[?1004h") != null);
        // Nothing was painted since, and the frame has all of it.
        _ = try terminal.begin();
        _ = try terminal.present(testing.io);
        _ = try sent(&pair, &seen, "held");
        // Keys are this program's again.
        try typed(&pair, "k");
        try testing.expect((try terminal.next(testing.io, patient)).?.key.matches(.{ .char = 'k' }, .{}));
    }
    // Not the mode the other program left.
    try expectMode(before, &pair);
}

test "keys typed before the terminal was lent and not read are gone when it is back" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    // One that came while `open` waited for the probe's last answer.
    const parts = [_][]const u8{"a\x1b[?62;4c"};
    var answering = try testing.io.concurrent(answer, .{ &pair, &parts });
    defer if (answering.cancel(testing.io)) |_| {} else |_| {};
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = .{ .timeout = .fromSeconds(10) } });
    defer terminal.close(testing.io);
    try answering.await(testing.io);
    try terminal.lend(testing.io);
    try terminal.takeBack(testing.io);
    try drain(&pair);
    try typed(&pair, "k");
    try testing.expect((try terminal.next(testing.io, patient)).?.key.matches(.{ .char = 'k' }, .{}));
}

test "nothing is written to a terminal that is lent" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    var seen: [4096]u8 = undefined;
    for ([_]bool{ false, true }) |leaves| {
        const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null });
        try terminal.lend(testing.io);
        _ = try sent(&pair, &seen, "\x1b[?1049l");
        try drain(&pair);
        // A panic, and the way out.
        tty_mod.restoreGlobal();
        if (leaves) try terminal.leave(testing.io);
        terminal.close(testing.io);
        try pair.slaveFile().writeStreamingAll(testing.io, "<end>");
        try testing.expectEqualStrings("<end>", try sent(&pair, &seen, "<end>"));
    }
}

test "a terminal that fails while it changes hands is lent, and can be taken back" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const before = try attributesOf(&pair);
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null });
    defer terminal.close(testing.io);
    var seen: [8192]u8 = undefined;
    _ = try sent(&pair, &seen, "\x1b[?25l");
    try terminal.writer().writeAll("<lost>");
    try expect.failure(error.InputOutput, terminal.lend(Writes.planned(.fail)));
    // The screen was given back past the write that failed.
    _ = try sent(&pair, &seen, "\x1b[?1049l");
    try expectMode(before, &pair);

    try expect.failure(error.InputOutput, terminal.takeBack(Writes.planned(.fail)));
    try expectMode(before, &pair);
    try drain(&pair);

    try terminal.takeBack(testing.io);
    const taken = try sent(&pair, &seen, "\x1b[?25l");
    try testing.expect(std.mem.find(u8, taken, "<lost>") == null);
    try expect.equal(@as(usize, 1), std.mem.count(u8, taken, "\x1b[?1049h"));
}

test "a size that changed while the terminal was lent is the next frame's" {
    if (is_windows) return error.SkipZigTest;
    for ([_]@import("render.zig").Mode{ .alt, .@"inline" }) |mode| {
        var pair = try conduit.Pty.open(testing.allocator, testing.io, .{ .rows = 10, .cols = 40 });
        defer pair.close(testing.io);
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        const terminal = try Terminal.open(failing.allocator(), testing.io, .{ .file = try nearEnd(&pair), .probe = null, .mode = mode });
        defer terminal.close(testing.io);
        try expect.equal(@as(u16, 40), (try terminal.begin()).dimensions().cols);
        try terminal.lend(testing.io);
        try pair.resize(testing.io, .{ .rows = 12, .cols = 50 });
        if (mode == .@"inline") {
            // An inline screen takes its rows at once, which needs memory.
            failing.fail_index = failing.alloc_index;
            failing.resize_fail_index = failing.resize_index;
            try expect.failure(error.OutOfMemory, terminal.takeBack(testing.io));
            failing.fail_index = std.math.maxInt(usize);
            failing.resize_fail_index = std.math.maxInt(usize);
        }
        try terminal.takeBack(testing.io);
        const size = (try terminal.begin()).dimensions();
        try expect.equal(@as(u16, 50), size.cols);
        try expect.equal(@as(u16, 12), size.rows);
        try drain(&pair);
    }
}

test "a cancel that comes while a terminal closes is still its task's to see" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const before = try attributesOf(&pair);
    const Closing = struct {
        fn run(terminal: *Terminal, io: Io) anyerror!void {
            // The cancel has come, and nothing has taken it yet.
            io.sleep(.fromSeconds(60), .awake) catch |err| switch (err) {
                error.Canceled => io.recancel(),
            };
            terminal.close(io);
            try expect.failure(error.Canceled, io.checkCancel());
        }
    };
    const terminal = try Terminal.open(testing.allocator, testing.io, .{ .file = try nearEnd(&pair), .probe = null });
    var closing = testing.io.concurrent(Closing.run, .{ terminal, testing.io }) catch |err| {
        terminal.close(testing.io);
        return err;
    };
    try closing.cancel(testing.io);
    try expectMode(before, &pair);
    try drain(&pair);
}

test "a program on Windows is not stopped by its terminal" {
    if (!is_windows) return error.SkipZigTest;
    // Refused before the terminal is looked at.
    var terminal: Terminal = undefined;
    try expect.failure(error.Unsupported, terminal.stop(testing.io));
}
