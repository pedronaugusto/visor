//! The terminal's input, read: bytes off the `Tty`, framed by
//! `morse.KeyParser`, and handed back one event at a time.
//!
//! What a program needed and did not have is the pump around the parser:
//! the read, the wait for the rest of a sequence, the lone `ESC` settled on
//! the program's own timeout, and a resize woken out of that wait. This is
//! that pump and nothing more. The events are morse's own, as the parser
//! produces them — keys, text, paste, focus, resizes, colour-scheme reports,
//! the mouse, and every answer to a question read as a typed `reply`: a
//! colour, a size, a mode, a graphics acknowledgement. A program never
//! parses what it is handed a second time, and a value it has to keep is a
//! value, not bytes to copy under a cap. No reply is dropped and there is no
//! second event type to translate into.
//!
//! It starts no thread and keeps no clock. `next` blocks on the caller's
//! `std.Io`, so a program runs it wherever it likes — on its main loop, or
//! as a task in an `Io.Group` feeding a queue — and stops it by cancelling
//! that task: the wait is a cancellation point, so nothing has to be written
//! to the terminal to wake it. Its timeout is for a wait that ends on
//! silence, such as a startup probe's quiet period, with nothing cancelled
//! and nothing lost.
//!
//! What this file will never hold: a thread, a queue, a timer of its own, or
//! a decision about what an event means.

const std = @import("std");
const aegis = @import("dependencies.zig").aegis;
/// A span of std's clock, in aegis's units.
const Span = aegis.units.Duration(.nanosecond, i96);
/// A reading of the clock the escape timeout runs on.
const Reading = aegis.units.Instant(.awake, .nanosecond, i96);
const builtin = @import("builtin");
const morse = @import("dependencies.zig").morse;

const tty_mod = @import("tty.zig");
const intake = @import("intake.zig");
const system = @import("system.zig");
const Tty = tty_mod.Tty;

const Io = std.Io;
const is_windows = builtin.target.os.tag == .windows;

// Cooperation inside the package; this namespace is not exported by visor.
pub const internal = struct {
    /// Reads the mouse reports parsed from now on in pixels, or in cells. Any
    /// task may, while another is in `Input.next`.
    pub fn setMousePixels(in: *Input, pixels: bool) void {
        in.pixels.store(if (pixels) .pixels else .cells, .monotonic);
    }

    /// Throws away what was read and not handed over, and a resize noted: the
    /// terminal was another program's since. No task may be in `Input.next`.
    pub fn forget(in: *Input) void {
        in.parser.reset();
        in.fresh = &.{};
        in.settles = null;
        in.resize_due = false;
    }
};

/// What a mouse report's place counts.
const MouseUnit = enum(u8) { cells, pixels };

/// The terminal's input, read and framed, one event at a time.
pub const Input = struct {
    /// Private: the terminal read from.
    tty: *Tty,
    /// Private: the parser, over the caller's buffer. Only `next` touches it.
    parser: morse.KeyParser,
    /// Private: whether SGR mouse reports are in pixels. Atomic, because the
    /// task that changes the terminal's modes need not be the one that reads;
    /// `next` copies it into the parser.
    pixels: aegis.Atomic(MouseUnit) = .init(.cells),
    /// Private: where each read lands, the caller's.
    read_buffer: []u8,
    /// Private: what was read and not yet handed to the parser.
    fresh: []const u8 = &.{},
    /// Private: how long a lone `ESC` waits for the rest of a sequence before it is
    /// the Escape key.
    escape: Io.Duration,
    /// Private: when what the parser holds undecided is the key it also is, set at the
    /// first wait that finds it held and kept across calls; null while nothing is.
    settles: ?Reading = null,
    /// Private: the stream ended with this call's events still to hand over.
    ended: bool = false,
    /// Private: the resize pipe woke a wait, and the size has not been handed over.
    resize_due: bool = false,

    /// The buffers and the one timeout.
    pub const Options = struct {
        /// Where a sequence is held while the rest of it arrives. At least
        /// `morse.KeyParser.min_buffer`, and as long as the longest reply the
        /// program asks for: a clipboard reply is as long as what was
        /// copied.
        parser_buffer: []u8,
        /// Where each read lands. At least one byte; a larger one reads a paste in
        /// fewer calls.
        read_buffer: []u8,
        /// How long a lone `ESC` — or `ESC [`, or `ESC O` — waits for the
        /// rest of a sequence before it is the key it also is. A terminal
        /// asked for `KittyFlags.disambiguate_escape_codes` spells Escape as
        /// a sequence of its own, and then this is never waited out.
        escape: Io.Duration = .fromMilliseconds(20),
    };

    /// Anything reading can fail with, cancellation included.
    /// `error.EndOfStream` is the terminal gone.
    pub const Error = Io.File.ReadStreamingError || error{
        /// Windows: the `Io` is `conduit.testing`'s, a simulation, whose
        /// console input the system cannot be asked about.
        Unsupported,
    };

    /// What `init` refuses.
    pub const InitError = error{EmptyReadBuffer};

    /// A reader over `tty`, with the caller's buffers and timeout.
    /// An empty read buffer is refused with `error.EmptyReadBuffer`.
    pub fn init(tty: *Tty, options: Options) InitError!Input {
        if (options.read_buffer.len == 0) return error.EmptyReadBuffer;
        return .{
            .tty = tty,
            .parser = .init(options.parser_buffer),
            .read_buffer = options.read_buffer,
            .escape = options.escape,
        };
    }

    /// The next event, or null when `timeout` passes before one is framed.
    /// With `.none` it waits as long as it takes and never returns null.
    ///
    /// What was read already is handed over first, even past the deadline,
    /// so a deadline that has gone by still empties what is buffered. A lone
    /// `ESC` whose own timeout ends first is the key it also is; one still
    /// waiting at the caller's deadline stays held for the next call, which
    /// waits only what is left of that timeout.
    ///
    /// Anything the event borrows — `text`, `unhandled`, the bytes a reply
    /// carries — is valid until the next call. SGR mouse reports are read in
    /// cells, or in pixels once `Session.enter` or `Session.setModes` has
    /// asked the terminal for them with this input: a report parsed after
    /// that call is in the new unit, whichever task the call was made on.
    /// A resize, when `Tty.watchResize` is on,
    /// comes back as the same `resize` event an in-band report is, with the
    /// size and the pixels the operating system has now.
    pub fn next(in: *Input, io: Io, timeout: Io.Timeout) Error!?morse.Event {
        const until = timeout.toDeadline(io);
        while (true) {
            in.parser.mouse_pixels = in.pixels.load(.monotonic) == .pixels;
            // What was read already comes first, including the repeats a
            // console sequence can stand for.
            var events = in.parser.feed(in.fresh);
            const event = events.next();
            in.fresh = events.remainder();
            if (event) |e| return e;

            // Then a resize, asked of the operating system now rather than
            // when the signal came, because another may have followed it.
            if (in.resize_due) {
                in.resize_due = false;
                // A size the terminal will not tell is no resize to report; the next read goes on.
                if (in.tty.size(io) catch null) |ws| if (!ws.cells.isEmpty()) return .{ .resize = .{
                    .rows = ws.cells.rows,
                    .cols = ws.cells.cols,
                    .ypixels = ws.area.height,
                    .xpixels = ws.area.width,
                } };
            }

            if (in.ended) {
                if (in.parser.flush()) |e| return e;
                return error.EndOfStream;
            }

            switch (try in.wait(io, until)) {
                .bytes => |n| {
                    in.fresh = in.read_buffer[0..n];
                    // What is held after these is timed from here.
                    in.settles = null;
                },
                .ended => in.ended = true,
                .quiet => if (in.parser.flush()) |e| return e,
                .expired => return null,
                .resized => {},
            }
        }
    }

    /// What one wait came back with.
    const Woke = union(enum) {
        /// Bytes, into the read buffer.
        bytes: usize,
        /// The stream ended.
        ended,
        /// Nothing arrived within the escape timeout.
        quiet,
        /// Nothing arrived before the caller's deadline.
        expired,
        /// The resize signal, and nothing else.
        resized,
    };

    /// Waits for the terminal, the resize signal, the escape timeout or the
    /// caller's deadline, whichever comes first.
    const wait = if (is_windows) waitWindows else waitPosix;

    /// Which timeout a wait runs under: the escape's, while what the parser
    /// holds is undecided, or the caller's, whichever ends first. `expires`
    /// says a timeout is the caller's deadline, not the escape's.
    const Limit = struct { timeout: Io.Timeout, expires: bool };

    fn limit(in: *Input, io: Io, until: Io.Timeout) Limit {
        const left = until.toDurationFromNow(io);
        // What the parser holds is a key as well as the start of a
        // sequence: the one case the escape timeout settles, by `flush`.
        if (in.parser.undecided()) {
            const now: Reading = .fromTimestamp(.now(io, .awake), .exact);
            const settles = in.settles orelse now.saturatingAdd(.fromIoDuration(in.escape, .exact));
            in.settles = settles;
            const escape = now.saturatingDurationTo(settles);
            // Once its time has passed it is the key, however short the
            // caller's deadline; the wait still looks for bytes first.
            if (escape.compare(.fromRaw(0)) == .gt) {
                if (left) |l| if (Span.fromIoDuration(l.raw, .exact).compare(escape) == .lt) return .{ .timeout = .{ .duration = l }, .expires = true };
            }
            return .{ .timeout = .{ .duration = .{ .raw = escape.toIoDuration(), .clock = .awake } }, .expires = false };
        }
        in.settles = null;
        const l = left orelse return .{ .timeout = .none, .expires = false };
        return .{ .timeout = .{ .duration = l }, .expires = true };
    }

    /// The console has no resize signal and its handles take no part in a
    /// poll, so the wait is the read -- except for the lone `ESC`, which
    /// waits on the console's input handle for the caller's timeout first.
    /// The handle is signalled by any input record, and a read in terminal
    /// input mode passes over the ones that are not keys (focus, menu,
    /// buffer size), so those are taken off the queue and the wait begun
    /// again rather than left to a read that would block on them.
    ///
    /// Nor does the console say when its window changes, in the mode raw
    /// input leaves it, so while the terminal watches for that the wait is
    /// cut in pieces and the size looked at between them.
    fn waitWindows(in: *Input, io: Io, until: Io.Timeout) Error!Woke {
        const file = in.tty.inputFile();
        const watches = in.tty.seen != null;
        while (true) {
            if (in.tty.resized(io)) {
                in.resize_due = true;
                return .resized;
            }
            const lim = in.limit(io, until);
            if (lim.timeout == .none and !watches) return in.readBlocking(io, file);
            const cut = watches and outlasts(lim.timeout, io, size_period);
            const timeout: Io.Timeout = if (cut) .{ .duration = .{ .raw = size_period.toIoDuration(), .clock = .awake } } else lim.timeout;
            const woke = try console.waitInput(io, file.handle, timeout);
            switch (woke) {
                .ready => {},
                .timed_out => if (cut) continue else return if (lim.expires) .expired else .quiet,
            }
            var records: [16]console.InputRecord = undefined;
            const n = try console.peekInput(io, file.handle, &records);
            if (keyWaiting(records[0..n])) return in.readBlocking(io, file);
            // Nothing a read would return: take those records off and wait
            // again.
            _ = try console.readInput(io, file.handle, records[0..n]);
        }
    }

    fn waitPosix(in: *Input, io: Io, until: Io.Timeout) Error!Woke {
        const tty_file = in.tty.inputFile();
        const lim = in.limit(io, until);
        const timeout = lim.timeout;
        const resize = in.tty.resizeWake();

        if (timeout == .none and resize == null) return in.readBlocking(io, tty_file);

        // The terminal first: bytes that came with a resize are handed over
        // before it, and the wake stays set for the next wait.
        var set: [2]reactor.Waitable = .{ .{ .readable = tty_file.handle }, undefined };
        if (resize) |wake| set[1] = .{ .wake = wake };
        const ready = reactor.waitAny(io, set[0..if (resize == null) 1 else 2], timeout) catch |err| switch (err) {
            error.Timeout => return if (lim.expires) .expired else .quiet,
            error.Canceled => return error.Canceled,
            error.Unsupported, error.Unexpected => |e| {
                try readsAfter(e);
                return in.readBlocking(io, tty_file);
            },
        };
        if (ready == 0) return in.readBlocking(io, tty_file);
        // Whatever was delivered is taken here, so the next wait does not
        // wake for it again.
        in.tty.drainResize(io);
        in.resize_due = true;
        return .resized;
    }

    /// One read with nothing beside it.
    fn readBlocking(in: *Input, io: Io, file: Io.File) Error!Woke {
        const n = intake.readStreaming(file, io, &.{in.read_buffer}) catch |err| switch (err) {
            error.EndOfStream => return .ended,
            else => |e| return e,
        };
        return if (n == 0) .ended else .{ .bytes = n };
    }
};

/// What a failed wait leaves to the read. A wait this system cannot have
/// leaves the read alone to wait, which is all it can do; any other failure
/// is the caller's, never a read that would drop the timeout and the resize
/// wake.
fn readsAfter(err: error{ Unsupported, Unexpected }) error{Unexpected}!void {
    return switch (err) {
        error.Unsupported => {},
        error.Unexpected => error.Unexpected,
    };
}

test "a wait that fails reads only when it cannot be had" {
    try readsAfter(error.Unsupported);
    try expect.failure(error.Unexpected, readsAfter(error.Unexpected));
}

/// How long a console's window may have changed before a wait notices.
const size_period: Span = .literal("250ms");

/// Whether `timeout` ends after `span` from now, or never.
fn outlasts(timeout: Io.Timeout, io: Io, span: Span) bool {
    const left = timeout.toDurationFromNow(io) orelse return true;
    return Span.fromIoDuration(left.raw, .exact).compare(span) == .gt;
}

/// Whether a console's queued input holds a key going down that a read in
/// terminal input mode returns bytes for. A modifier or a lock pressed alone
/// has none, and the read would wait on past it.
fn keyWaiting(records: []const console.InputRecord) bool {
    for (records) |r| {
        if (r.keyDown() and !(r.event.key.character == 0 and isModifier(r.event.key.virtual_key))) return true;
    }
    return false;
}

/// Whether a virtual key is one that only changes others: shift, control,
/// alt and Windows, on either side, and the three locks.
fn isModifier(virtual_key: u16) bool {
    return switch (virtual_key) {
        0x10...0x12, 0x14, 0x5b, 0x5c, 0x90, 0x91, 0xa0...0xa5 => true,
        else => false,
    };
}

/// The console's input records and waits are conduit's.
const console = @import("dependencies.zig").tty.console;
const reactor = @import("dependencies.zig").reactor;

const testing = std.testing;
const expect = @import("shakedown").expect;
const conduit = @import("dependencies.zig").conduit;
const Spread = @import("spread").Spread;
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const Source = shakedown.Source;

/// A `Tty` over the read end of a pipe, and the write end to type into.
const Piped = struct {
    tty: Tty,
    write_end: std.posix.fd_t,
    open_write: bool = true,

    fn init() !Piped {
        const fds = try tty_mod.pipe();
        return .{
            .tty = .adopt(.{ .handle = fds[0], .flags = .{ .nonblocking = false } }),
            .write_end = fds[1],
        };
    }

    fn deinit(p: *Piped) void {
        p.hangUp();
        p.tty.close(testing.io);
        p.* = undefined;
    }

    fn send(p: *Piped, bytes: []const u8) void {
        var left = bytes;
        while (left.len > 0) switch (system.writeOnce(p.write_end, left)) {
            .bytes => |n| left = left[n..],
            .interrupted, .failed => return,
        };
    }

    fn hangUp(p: *Piped) void {
        if (!p.open_write) return;
        system.close(p.write_end);
        p.open_write = false;
    }
};

fn inputOver(tty: *Tty, parser: []u8, read: []u8, escape_ms: i64) error{EmptyReadBuffer}!Input {
    return .init(tty, .{
        .parser_buffer = parser,
        .read_buffer = read,
        .escape = aegis.units.Duration(.millisecond, i64).fromRaw(escape_ms).toIoDuration(),
    });
}

test "input refuses an empty read buffer before reading the terminal" {
    var tty = Tty.adopt(.{ .handle = system.none, .flags = .{ .nonblocking = false } });
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    const result: error{EmptyReadBuffer}!Input = Input.init(&tty, .{
        .parser_buffer = &parser,
        .read_buffer = &.{},
        .escape = .fromMilliseconds(20),
    });
    try expect.failure(error.EmptyReadBuffer, result);
}

test "input accepts a single byte of read storage" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [1]u8 = undefined;
    var in = try Input.init(&p.tty, .{
        .parser_buffer = &parser,
        .read_buffer = &read,
        .escape = .fromMilliseconds(20),
    });
    p.send("\x1b[A");
    p.hangUp();
    try expect.equal(morse.Key.up, (try in.next(testing.io, .none)).?.key.key);
    try expect.failure(error.EndOfStream, in.next(testing.io, .none));
}

test "keys, text and replies come through as the parser makes them" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var parser: [256]u8 = undefined;
    var read: [64]u8 = undefined;
    var in = try inputOver(&p.tty, &parser, &read, 25);

    p.send("a\x1b[A\x1b_Gi=5;OK\x1b\\hello\x1b[I");
    p.hangUp();

    const a = (try in.next(testing.io, .none)).?;
    try expect.equal(morse.Key{ .char = 'a' }, a.key.key);
    try expect.equal(morse.Key.up, (try in.next(testing.io, .none)).?.key.key);
    // A reply is handed over read.
    const reply = (try in.next(testing.io, .none)).?.reply.graphics;
    try expect.equal(5, reply.id.?.raw());
    try testing.expect(reply.ok());
    try testing.expectEqualStrings("hello", (try in.next(testing.io, .none)).?.text);
    try testing.expect((try in.next(testing.io, .none)).? == .focus_in);
    try expect.failure(error.EndOfStream, in.next(testing.io, .none));
}

test "a lone escape is the Escape key once the caller's timeout has passed" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    var in = try inputOver(&p.tty, &parser, &read, 10);

    p.send("\x1b");
    const e = (try in.next(testing.io, .none)).?;
    try expect.equal(morse.Key.escape, e.key.key);
    // And `ESC [` is alt and a bracket, the other string that is both.
    p.send("\x1b[");
    const b = (try in.next(testing.io, .none)).?;
    try expect.equal(morse.Key{ .char = '[' }, b.key.key);
    try testing.expect(b.key.mods.alt);
}

test "an escape followed within the timeout is the start of a sequence" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    // A long timeout, and the rest of the sequence well inside it.
    var in = try inputOver(&p.tty, &parser, &read, 5_000);

    p.send("\x1b");
    const later = try std.Thread.spawn(.{}, struct {
        fn run(pp: *Piped) void {
            std.Io.sleep(testing.io, .fromMilliseconds(30), .awake) catch {};
            pp.send("[A");
        }
    }.run, .{&p});
    defer later.join();
    try expect.equal(morse.Key.up, (try in.next(testing.io, .none)).?.key.key);
}

test "the end of the stream settles what was pending, then says so" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    var in = try inputOver(&p.tty, &parser, &read, 5_000);

    p.send("x\x1b");
    p.hangUp();
    try expect.equal(morse.Key{ .char = 'x' }, (try in.next(testing.io, .none)).?.key.key);
    try expect.equal(morse.Key.escape, (try in.next(testing.io, .none)).?.key.key);
    try expect.failure(error.EndOfStream, in.next(testing.io, .none));
    try expect.failure(error.EndOfStream, in.next(testing.io, .none));
}

test "a read within a deadline hands over what came, and null once the deadline passes in silence" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    var in = try inputOver(&p.tty, &parser, &read, 5_000);

    // Nothing typed: the deadline ends the wait, and nothing is lost.
    try expect.equal(null, try in.next(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(30), .clock = .awake } }));

    // What is typed is handed over, and what is buffered comes first even
    // with a deadline already gone by.
    p.send("a\x1b[B");
    try expect.equal(morse.Key{ .char = 'a' }, (try in.next(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(1_000), .clock = .awake } })).?.key.key);
    try expect.equal(morse.Key.down, (try in.next(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(-1), .clock = .awake } })).?.key.key);

    // A lone escape with a long timeout of its own is still held at a
    // short deadline, and the rest of its sequence makes it the key it
    // starts on the next read.
    p.send("\x1b");
    try expect.equal(null, try in.next(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }));
    p.send("[A");
    try expect.equal(morse.Key.up, (try in.next(testing.io, .none)).?.key.key);

    // And one whose own timeout ends first is the Escape key.
    var quick = try inputOver(&p.tty, &parser, &read, 10);
    p.send("\x1b");
    try expect.equal(morse.Key.escape, (try quick.next(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(2_000), .clock = .awake } })).?.key.key);
}

test "a lone escape polled at deadlines shorter than its own timeout is the Escape key once that has passed" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    var in = try inputOver(&p.tty, &parser, &read, 25);
    const tick: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } };

    // Every poll is shorter than the timeout, which runs across them.
    p.send("\x1b");
    const e = for (0..100) |_| {
        if (try in.next(testing.io, tick)) |event| break event;
    } else return error.TestUnexpectedResult;
    try expect.equal(morse.Key.escape, e.key.key);

    // A poll that waits for nothing settles it as well.
    p.send("\x1b[");
    const none: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };
    const b = for (0..100) |_| {
        if (try in.next(testing.io, none)) |event| break event;
        try Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    } else return error.TestUnexpectedResult;
    try expect.equal(morse.Key{ .char = '[' }, b.key.key);
    try testing.expect(b.key.mods.alt);

    // The rest of a sequence that came between two polls is read before the
    // timeout settles anything, however long the caller was away.
    p.send("\x1b");
    try expect.equal(null, try in.next(testing.io, tick));
    p.send("[A");
    try Io.sleep(testing.io, .fromMilliseconds(40), .awake);
    try expect.equal(morse.Key.up, (try in.next(testing.io, tick)).?.key.key);
}

test "a resize wakes the wait and carries the size and pixels the system has now" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{ .rows = 30, .cols = 100, .x_pixel = 900, .y_pixel = 600 });
    defer pair.close(testing.io);
    var t: Tty = .adopt(pair.slaveFile());
    try t.watchResize(testing.io);
    defer t.unwatchResize(testing.io);

    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    var in = try inputOver(&t, &parser, &read, 25);

    try std.posix.raise(.WINCH);
    const e = (try in.next(testing.io, .none)).?;
    try expect.equal(morse.Resize{ .rows = 30, .cols = 100, .ypixels = 600, .xpixels = 900 }, e.resize);

    // Several signals before the reader looks are one wake and one event,
    // with the size as it is by then.
    try pair.resize(testing.io, .{ .rows = 20, .cols = 80, .x_pixel = 720, .y_pixel = 400 });
    try std.posix.raise(.WINCH);
    try std.posix.raise(.WINCH);
    const again = (try in.next(testing.io, .none)).?;
    try expect.equal(@as(u32, 80), again.resize.cols);
    try expect.equal(@as(u32, 720), again.resize.xpixels);
    try testing.expect(!t.resized(testing.io));

    // A size nobody knows is no event.
    try pair.resize(testing.io, .{ .rows = 0, .cols = 0 });
    try std.posix.raise(.WINCH);
    try expect.equal(@as(?morse.Event, null), try in.next(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }));

    // For a loop of its own: the same wake, asked without blocking.
    try std.posix.raise(.WINCH);
    try testing.expect(t.resized(testing.io));
    try testing.expect(!t.resized(testing.io));
}

test "watching a resize puts back the handler it found" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(.WINCH, null, &before);
    try p.tty.watchResize(testing.io);
    try testing.expect(p.tty.resizeWake() != null);
    p.tty.unwatchResize(testing.io);
    try testing.expect(p.tty.resizeWake() == null);
    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(.WINCH, null, &after);
    try expect.equal(before.handler.handler, after.handler.handler);
}

test "two terminals watching each hear a resize, and one stopping leaves the other" {
    if (is_windows) return error.SkipZigTest;
    var a: Piped = try .init();
    defer a.deinit();
    var b: Piped = try .init();
    defer b.deinit();
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(.WINCH, null, &before);

    try a.tty.watchResize(testing.io);
    try b.tty.watchResize(testing.io);
    try testing.expect(a.tty.resizeWake().? != b.tty.resizeWake().?);
    try std.posix.raise(.WINCH);
    try testing.expect(a.tty.resized(testing.io));
    try testing.expect(b.tty.resized(testing.io));

    // The first stops: the second still hears, and the handler stays.
    a.tty.unwatchResize(testing.io);
    try testing.expect(a.tty.resizeWake() == null);
    try std.posix.raise(.WINCH);
    try testing.expect(!a.tty.resized(testing.io));
    try testing.expect(b.tty.resized(testing.io));

    // The last stops: the handler found before the first is back.
    b.tty.unwatchResize(testing.io);
    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(.WINCH, null, &after);
    try expect.equal(before.handler.handler, after.handler.handler);
}

test "cancelling the task that reads stops the wait, with nothing written to wake it" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    var in = try inputOver(&p.tty, &parser, &read, 25);

    var task = try testing.io.concurrent(Input.next, .{ &in, testing.io, .none });
    try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    try expect.failure(error.Canceled, task.cancel(testing.io));

    // The same with a lone escape held, where the wait has a timeout.
    p.send("\x1b");
    var slow = try inputOver(&p.tty, &parser, &read, 60_000);
    var held = try testing.io.concurrent(Input.next, .{ &slow, testing.io, .none });
    try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    try expect.failure(error.Canceled, held.cancel(testing.io));
}

test "a task cancelled just before it asks after a resize still stops at its next wait" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    try p.tty.watchResize(testing.io);
    defer p.tty.unwatchResize(testing.io);
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    var in = try inputOver(&p.tty, &parser, &read, 25);

    const Reader = struct {
        fn run(input: *Input, asked: *const std.atomic.Value(bool)) Input.Error!?morse.Event {
            // No wait of its own, so the cancellation is still to be told.
            while (!asked.load(.acquire)) std.atomic.spinLoopHint();
            _ = input.tty.resized(testing.io);
            // Bounded, so a cancellation that is lost fails the test and does not hang it.
            return input.next(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        }

        fn cancel(task: *Io.Future(Input.Error!?morse.Event)) Input.Error!?morse.Event {
            return task.cancel(testing.io);
        }
    };
    var asked: std.atomic.Value(bool) = .init(false);
    var reading = try testing.io.concurrent(Reader.run, .{ &in, &asked });
    var cancelling = try testing.io.concurrent(Reader.cancel, .{&reading});
    // The request is made by then; one made later stops the same wait.
    try Io.sleep(testing.io, .fromMilliseconds(50), .awake);
    asked.store(true, .release);
    try expect.failure(error.Canceled, cancelling.await(testing.io));
}

test "modes change while another task reads" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    var in = try inputOver(&p.tty, &parser, &read, 5_000);

    // One task reads the reports while this one changes the unit between
    // them. The thread sanitizer is what fails this when the unit is shared
    // as a plain bool.
    const reports = 256;
    var reader = try testing.io.concurrent(struct {
        fn run(input: *Input) Input.Error!usize {
            var seen: usize = 0;
            while (seen < reports) : (seen += 1) {
                const event = (try input.next(testing.io, .none)).?;
                if (event != .mouse) break;
            }
            return seen;
        }
    }.run, .{&in});
    for (0..reports) |i| {
        internal.setMousePixels(&in, i % 2 == 0);
        p.send("\x1b[<0;10;5M");
    }
    try expect.equal(@as(usize, reports), try reader.await(testing.io));

    // What was set last is the unit the next report is read in.
    for ([_]bool{ true, false }) |pixels| {
        internal.setMousePixels(&in, pixels);
        p.send("\x1b[<0;10;5M");
        try expect.equal(pixels, (try in.next(testing.io, .none)).?.mouse.pixels);
    }
}

test "a lone escape waits 20 ms unless the program says otherwise" {
    var tty = Tty.adopt(.{ .handle = system.none, .flags = .{ .nonblocking = false } });
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [1]u8 = undefined;
    const in: Input = try .init(&tty, .{ .parser_buffer = &parser, .read_buffer = &read });
    try expect.equal(@as(i64, 20), in.escape.toMilliseconds());
}

//=========================================================================
// The pump loses nothing and adds nothing: whatever the bytes, and however
// the reads cut them, the events are the parser's over the whole stream.
//=========================================================================

/// Pieces a terminal's input is made of, whole and cut short.
const fragments = [_][]const u8{
    "\x1b",                           "[",                  "O",                      "A",
    "a",
    "é",
    "hello",                          "\x1b[A",             "\x1b[97;5u",             "\x1b[200~",
    "\x1b[201~",                      "\x1b[I",             "\x1b[O",                 "\x1b_Gi=7;OK\x1b\\",
    "\x1b]11;rgb:1e1e/1e1e/2e2e\x07", "\x1b[<0;10;5M",      "\x1b[48;24;80;480;720t", "\x1b[?997;1n",
    "\x1b[6;20;9t",                   "\x1bP1+r5463\x1b\\", "\x1b[?2026;1$y",         "\r",
    "\x7f",                           "\x1b\x1b",           "\x1b[1;5",               "\x1b]52;c;",
    "\x1bOP",                         "\x00",
};

/// What a stream of events says, with the one thing the reads may change
/// taken out: where a run of typed text is cut.
fn describe(log: *std.Io.Writer.Allocating, text: *std.Io.Writer.Allocating, event: morse.Event) !void {
    switch (event) {
        .text => |t| return text.writer.writeAll(t),
        .key => |k| if (k.key == .char and !k.mods.any() and k.kind == .press and k.text().len > 0 and
            k.shifted == null and k.base == null)
        {
            return text.writer.writeAll(k.text());
        },
        else => {},
    }
    if (text.written().len > 0) {
        try log.writer.print("T:{s}\n", .{text.written()});
        text.clearRetainingCapacity();
    }
    switch (event) {
        .unhandled => |u| try log.writer.print("U:{s}\n", .{u}),
        .reply => |r| try log.writer.print("Y:{any}\n", .{r}),
        .mouse => |m| try log.writer.print("M:{any}\n", .{m}),
        .key => |k| try log.writer.print("K:{any}\n", .{k}),
        .resize => |r| try log.writer.print("R:{any}\n", .{r}),
        .color_scheme => |c| try log.writer.print("C:{t}\n", .{c}),
        .overflow => |n| try log.writer.print("O:{d}\n", .{n}),
        else => try log.writer.print("E:{t}\n", .{event}),
    }
}

/// What the pump property drew over its cases, for the test that proves
/// it explores.
const Tally = struct {
    /// How long each stream was, in bytes.
    bytes: Spread = .{},
    /// Which fragment each piece took; a raw piece is `fragments.len`.
    pieces: Spread = .{},
    /// How many bytes each read took at most.
    read_len: Spread = .{},
};

fn pumpMatchesParser(gpa: std.mem.Allocator, src: *Source, tally: ?*Tally) !void {
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    const count = gen.intRange(src, u16, 0, 256);
    var piece: u16 = 0;
    while (piece < count and stream.items.len < 2048) : (piece += 1) {
        if (gen.intRange(src, u8, 0, 7) == 0) {
            var raw: [8]u8 = undefined;
            const n = gen.intRange(src, usize, 0, raw.len);
            src.bytes(raw[0..n]);
            try stream.appendSlice(gpa, raw[0..n]);
            if (tally) |t| t.pieces.add(fragments.len);
        } else {
            const which = gen.intRange(src, usize, 0, fragments.len - 1);
            try stream.appendSlice(gpa, fragments[which]);
            if (tally) |t| t.pieces.add(which);
        }
    }
    const read_len: usize = gen.intRange(src, u8, 1, 32);
    if (tally) |t| {
        t.bytes.add(stream.items.len);
        t.read_len.add(read_len);
    }

    // The parser over the whole stream, and what is left settled at its end.
    var want_log: std.Io.Writer.Allocating = .init(gpa);
    defer want_log.deinit();
    var want_text: std.Io.Writer.Allocating = .init(gpa);
    defer want_text.deinit();
    {
        var buffer: [128]u8 = undefined;
        var parser: morse.KeyParser = .init(&buffer);
        var events = parser.feed(stream.items);
        while (events.next()) |e| try describe(&want_log, &want_text, e);
        if (parser.flush()) |e| try describe(&want_log, &want_text, e);
    }

    // The same stream through a pipe, read in pieces.
    var got_log: std.Io.Writer.Allocating = .init(gpa);
    defer got_log.deinit();
    var got_text: std.Io.Writer.Allocating = .init(gpa);
    defer got_text.deinit();
    {
        var p: Piped = try .init();
        defer p.deinit();
        p.send(stream.items);
        p.hangUp();
        var parser: [128]u8 = undefined;
        var read: [32]u8 = undefined;
        var in = try inputOver(&p.tty, &parser, read[0..read_len], 1);
        while (true) {
            const e = in.next(testing.io, .none) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            try describe(&got_log, &got_text, e.?);
        }
    }
    try describe(&want_log, &want_text, .paste_end);
    try describe(&got_log, &got_text, .paste_end);
    try testing.expectEqualStrings(want_log.written(), got_log.written());
}

test "the pump hands over what the parser makes of the whole stream, however it is read" {
    if (is_windows) return error.SkipZigTest;
    try shakedown.check(testing.allocator, {}, struct {
        fn body(_: void, case: *shakedown.Case) !void {
            try pumpMatchesParser(testing.allocator, case.source, null);
        }
    }.body, .{});
}

test "the pump's cases draw every fragment, raw bytes, every read size and long streams" {
    if (is_windows) return error.SkipZigTest;
    var t: Tally = .{};
    try shakedown.check(testing.allocator, &t, struct {
        fn body(tally: *Tally, case: *shakedown.Case) !void {
            try pumpMatchesParser(testing.allocator, case.source, tally);
        }
    }.body, .{ .seed = 0x5eed, .cases = 1024, .fuzz = false });
    try testing.expect(t.pieces.covers(0, fragments.len));
    try testing.expect(t.read_len.covers(1, 32));
    try testing.expect(t.bytes.least == 0);
    try testing.expect(t.bytes.most > 1024);
}

test "a console queue with a key going down is one a read returns for, and one with only other records is not" {
    var focus: console.InputRecord = .{ .event_type = 0x0010, .event = .{ .raw = @splat(0) } };
    var up: console.InputRecord = .{ .event_type = console.key_event, .event = .{ .key = .{
        .down = 0,
        .repeat_count = 1,
        .virtual_key = 0x41,
        .scan_code = 0,
        .character = 'a',
        .control_keys = 0,
    } } };
    try testing.expect(!keyWaiting(&.{ focus, up }));
    var down = up;
    down.event.key.down = 1;
    try testing.expect(keyWaiting(&.{ focus, down }));
    try testing.expect(!keyWaiting(&.{}));
    // Shift alone, then with the letter it was held for.
    var shift = down;
    shift.event.key.virtual_key = 0x10;
    shift.event.key.character = 0;
    try testing.expect(!keyWaiting(&.{shift}));
    try testing.expect(keyWaiting(&.{ shift, down }));
    // An arrow has no character either, and has bytes.
    var arrow = shift;
    arrow.event.key.virtual_key = 0x26;
    try testing.expect(keyWaiting(&.{arrow}));
    _ = &focus;
    _ = &up;
}

test "a wait is cut only where it would outlast the look at the size" {
    const io = testing.io;
    const awake = struct {
        fn in(ms: i64) Io.Timeout {
            return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
        }
    };
    try testing.expect(outlasts(.none, io, size_period));
    try testing.expect(outlasts(awake.in(60_000), io, size_period));
    try testing.expect(outlasts(awake.in(60_000).toDeadline(io), io, size_period));
    try testing.expect(!outlasts(awake.in(250), io, size_period));
    try testing.expect(!outlasts(awake.in(-1), io, size_period));
}

test "a console whose window changed is a resize event, with nothing typed" {
    if (!is_windows) return error.SkipZigTest;
    const io = testing.io;
    var t = Tty.open(io) catch |err| switch (err) {
        // A process with no console has no window.
        error.NotATerminal => return error.SkipZigTest,
        else => return err,
    };
    defer t.close(io);
    try testing.expect(!t.resized(io));
    try t.watchResize(io);
    // A console with no window tells no size.
    const size = t.seen orelse return error.SkipZigTest;
    try testing.expect(!t.resized(io));

    // The window was another size when it was last looked at.
    t.seen.?.cols = size.cols +% 1;
    try testing.expect(t.resized(io));
    try testing.expect(!t.resized(io));

    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    var in = try inputOver(&t, &parser, &read, 25);
    t.seen.?.rows = size.rows +% 1;
    const event = (try in.next(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } })).?;
    try expect.equal(@as(u32, size.cols), event.resize.cols);
    try expect.equal(@as(u32, size.rows), event.resize.rows);
    // And in silence the whole timeout is waited out, piece by piece.
    const started: Io.Timestamp = .now(io, .awake);
    try expect.equal(null, try in.next(io, .{ .duration = .{ .raw = .fromMilliseconds(600), .clock = .awake } }));
    try testing.expect(started.durationTo(.now(io, .awake)).toMilliseconds() >= 550);
    t.unwatchResize(io);
    try testing.expect(!t.resized(io));
}

test "the pump is compiled for every target, the Windows wait included" {
    // Every other test here is skipped on Windows before it reaches `next`,
    // so this is what makes the cross-compiled check analyse the wait there.
    _ = &Input.next;
}

test "a silent deadline ends the wait at the caller's deadline, not at a fresh timeout" {
    if (is_windows) return error.SkipZigTest;
    var p: Piped = try .init();
    defer p.deinit();
    var parser: [morse.KeyParser.min_buffer]u8 = undefined;
    var read: [16]u8 = undefined;
    // An escape timeout far past the deadline: only the deadline can end it.
    var in = try inputOver(&p.tty, &parser, &read, 60_000);
    const io = testing.io;
    const until = (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(40), .clock = .awake } }).toDeadline(io);
    const started: Io.Timestamp = .now(io, .awake);
    try expect.equal(Input.Woke.expired, try in.waitPosix(io, until));
    const took = started.durationTo(.now(io, .awake));
    try testing.expect(took.toMilliseconds() >= 30);
    try testing.expect(took.toMilliseconds() < 5_000);
}
