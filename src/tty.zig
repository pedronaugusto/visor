//! This program's own terminal.
//!
//! Separate, and optional. A program that already owns its terminal — a
//! multiplexer, a test harness, a client with a daemon behind it — needs
//! none of this terminal ownership. Picture transport separately
//! opens shared-memory objects when explicitly configured.
//!
//! What it owns is small and dangerous: the mode the terminal was found in,
//! and the way back to it. Everything else — the timeouts, the event loop,
//! when to read, when to flush — is the caller's. No thread is started, no
//! signal is listened for unless asked for (through reactor's `Signals`,
//! which owns the process's handlers), and no panic handler is installed
//! behind anyone's back.
//!
//! The registrations for raw terminals live here, so
//! `restoreGlobal` can put every terminal back from a panic handler, where
//! there is nothing to pass and nothing that may fail.
//!
//! The terminal's own calls -- opening it, raw mode and the way back, the
//! size, the device's name and its foreground group, and the console's
//! entry points on Windows -- are conduit's (`conduit.tty`), which owns them
//! for this package and for the programs that run a child on a
//! pseudo-terminal alike. What is here is what a screen needs on top: a
//! device the reader can poll, the modes a renderer entered undone on every
//! way out, and a resize woken into the input.
//!
//! What this file will never hold: a parser, a screen, a frame, a clock, or
//! a thread.

const std = @import("std");
const builtin = @import("builtin");
const intake = @import("intake.zig");
const system = @import("system.zig");
const terminal = @import("dependencies.zig").tty;
const reactor = @import("dependencies.zig").reactor;
const aegis = @import("dependencies.zig").aegis;

const Winsize = @import("winsize.zig").Winsize;
const render = @import("render.zig");
const Renderer = render.Renderer;

const Io = std.Io;
const Writer = std.Io.Writer;
const is_windows = builtin.target.os.tag == .windows;

// Cooperation inside the package; this namespace is not exported by visor.
pub const internal = struct {
    /// Has every way back (`restore`, `close`, `restoreGlobal` and `Panic`)
    /// undo the modes `r` has on at the time as well as the terminal's own
    /// mode. Armed before the first byte of entering is written, so there is
    /// no moment a panic leaves the screen taken. `t` is raw, and `r` stays
    /// alive and at the same address until `restore` or `close` releases it.
    pub fn arm(t: *Tty, r: *Renderer) void {
        aegis.assert.invariant(t.saved != null, "a renderer is armed on a raw terminal");
        aegis.assert.invariant(t.own_renderer == null, "a terminal has one renderer at a time");
        t.own_renderer = r;
    }

    /// `close`, but for the file of an adopted terminal, which is the
    /// caller's again and stays open.
    pub fn giveBack(t: *Tty, io: Io) void {
        // What failed before this is what the caller is told.
        _ = t.restore();
        t.unwatchResize(io);
        if (t.controlling) |*own| own.close(io);
        if (t.adopted) |*own| {
            var file: Io.File = undefined; // `take` fills it; the caller holds the same handle
            own.take(&file);
        }
        t.* = undefined;
    }

    /// `restore`, for a terminal that is taken again: `takeBack` goes raw from
    /// whatever mode it is in by then, and the way back stays the mode found
    /// first.
    pub fn lend(t: *Tty) Tty.Restored {
        t.found = t.saved;
        return t.restore();
    }

    /// Raw mode again after `lend`. A failure changes nothing, and may be
    /// followed by another try.
    pub fn takeBack(t: *Tty, io: Io) Tty.ModeError!void {
        try t.raw(io);
        // What it is in now is what the borrower left, which is nobody's.
        if (t.found) |found| t.saved = found;
        t.found = null;
    }

    /// One write of `bytes`, and how many of them the terminal took.
    pub fn writeSome(t: *Tty, io: Io, bytes: []const u8) Io.File.Writer.Error!usize {
        return t.outputFile().writeStreaming(io, &.{}, &.{bytes}, 1);
    }
};

/// Raw terminals registered for panic restoration. Each terminal owns its
/// saved mode and renderer association; the list only makes them reachable.
// A panic handler walks it, which can take no lock and may run on any thread; every change is on the one thread `Tty`'s contract names
var open_ttys: ?*Tty = null;

/// What the terminal was before this program touched it: the mode of each
/// handle, which on Windows is two for one `open` opened and one for one
/// adopted.
const Saved = if (is_windows) struct {
    input: system.Handle,
    output: system.Handle,
    input_mode: terminal.Saved,
    /// Null where the output is the input's own handle, whose mode as it was
    /// found is `input_mode` alone.
    output_mode: ?terminal.Saved,
} else struct {
    handle: std.posix.fd_t,
    mode: terminal.Saved,
};

/// The descriptor, the saved mode, and the way back.
/// Keep its address stable between `raw` and `restore`, and call these
/// operations, including resize registration for every terminal, from one
/// thread.
pub const Tty = struct {
    /// Private: the terminal itself when adopted, its keys and replies read from it too, which
    /// `close` closes once; null when `open` made it, whose files are borrowed from
    /// `controlling` at each use (`outputFile`, `inputFile`). So a `Tty` is a value that moves
    /// until its first use, as an aegis owner is.
    adopted: ?aegis.own.OwnedIo(Io.File, closeFile) = null,
    /// Private: what the terminal was before `raw`, or null when it has not been
    /// changed.
    saved: ?Saved = null,
    /// Private: what the terminal was before the first `raw`, while it is lent.
    found: ?Saved = null,
    /// Private: the renderer exclusively borrowed by this terminal until restoration.
    own_renderer: ?*Renderer = null,
    /// Private: the next raw terminal in the panic registrations.
    next_raw: ?*Tty = null,
    /// Private: the terminal `open` opened, which `close` closes; null for one
    /// adopted, whose file `close` closes itself.
    controlling: ?terminal.Controlling = null,
    /// Private: this terminal's listener for the resize signal, while it watches for one.
    resize: ?reactor.Signals = null,
    /// Private: on Windows, the size last taken note of while it watches for another.
    seen: ?terminal.Size = null,

    /// Anything opening the terminal can fail with.
    pub const OpenError = terminal.OpenControllingError;
    /// Anything changing its mode can fail with.
    pub const ModeError = error{
        NotATerminal,
        Unexpected,
        /// The `Io` is `conduit.testing`'s, a simulation, whose terminal has
        /// no modes of the system's.
        Unsupported,
        /// On Windows: the output would not go raw, and the input, made raw before it, would
        /// not come back: the terminal's input is left raw.
        InputLeftRaw,
    };

    /// What `restore` put back, step by step: each step is tried whatever the one before
    /// did, so a failure here is reported, never a reason to stop.
    pub const Restored = struct {
        /// The terminal's own mode is the one found before raw mode (on Windows, both the
        /// input's and the output's).
        mode: bool = true,
        /// The modes a renderer entered are undone: every byte of the sequences that do so
        /// was written, with nothing left over from a full buffer.
        screen: bool = true,
    };
    /// Anything asking its size can fail with.
    pub const SizeError = error{ NotATerminal, Unexpected };

    /// The program's controlling terminal: `/dev/tty` on POSIX (on macOS
    /// under a name `poll` can wait on), the console handles on Windows,
    /// opened by `conduit.tty.openControlling`.
    ///
    /// Not the standard streams: a program whose output is a pipe still has
    /// a terminal, and a program drawing a screen wants the terminal rather
    /// than whatever its output was redirected to.
    pub fn open(io: Io) OpenError!Tty {
        // Nothing is borrowed here: the owner binds where the caller keeps the `Tty`, at its first use.
        return .{ .controlling = try terminal.openControlling(io) };
    }

    /// A terminal the program already has open: a descriptor it was handed,
    /// or the far end of a pseudo-terminal it made. Everything `open` gives
    /// works on it, and `close` closes the file.
    pub fn adopt(file: Io.File) Tty {
        return .{ .adopted = .init(file) };
    }

    /// Gives the terminal back, restoring its mode first if it was changed.
    pub fn close(t: *Tty, io: Io) void {
        // Closing gives the terminal back whatever its restoration did; a caller that wants
        // to know calls `restore` first.
        _ = t.restore();
        t.unwatchResize(io);
        if (t.controlling) |*own| own.close(io);
        if (t.adopted) |*own| own.deinit(io);
        t.* = undefined;
    }

    /// Raw mode: no line editing, no echo, no signals from control keys, and
    /// a read that returns as soon as there is anything.
    ///
    /// The mode is remembered here, and this terminal is registered so
    /// `restoreGlobal` can put it back from a panic.
    pub fn raw(t: *Tty, io: Io) ModeError!void {
        if (t.saved != null) return;
        if (is_windows) {
            const input_mode = terminal.rawMode(io, t.inputFile().handle) catch |err| return modeError(err);
            const one = t.inputFile().handle == t.outputFile().handle;
            const output_mode: ?terminal.Saved = if (one) null else terminal.rawMode(io, t.outputFile().handle) catch |err| {
                // The output's failure is the one reported, unless the input stays raw.
                terminal.restore(io, t.inputFile().handle, input_mode) catch return error.InputLeftRaw;
                return modeError(err);
            };
            const saved: Saved = .{
                .input = t.inputFile().handle,
                .output = t.outputFile().handle,
                .input_mode = input_mode,
                .output_mode = output_mode,
            };
            t.saved = saved;
            t.register();
            return;
        }
        const was = terminal.rawMode(io, t.outputFile().handle) catch |err| return modeError(err);
        const saved: Saved = .{ .handle = t.outputFile().handle, .mode = was };
        t.saved = saved;
        t.register();
    }

    /// The mode as it was found, and the screen and input modes a `Terminal`
    /// entered undone as well. Safe to call when nothing was changed; POSIX
    /// output is best effort when the terminal is full. What was put back,
    /// step by step.
    pub fn restore(t: *Tty) Restored {
        const was = t.saved orelse return .{};
        const r = t.own_renderer;
        t.own_renderer = null;
        t.saved = null;
        t.unregister();
        return restoreSaved(was, r);
    }

    fn register(t: *Tty) void {
        t.next_raw = open_ttys;
        open_ttys = t;
    }

    fn unregister(t: *Tty) void {
        var slot = &open_ttys;
        while (slot.*) |held| {
            if (held == t) {
                slot.* = t.next_raw;
                t.next_raw = null;
                return;
            }
            slot = &held.next_raw;
        }
    }

    /// How big the terminal is, from the operating system: the grid, and
    /// the text area in pixels where the terminal filled that in. A grid of
    /// no columns or no rows is one the system was not told.
    ///
    /// The cell's own pixel size is not here, because the operating system
    /// does not know it: ask the terminal (`CSI 16 t`) and fold the answer
    /// into the `Winsize` with `update`. `Caps.in_band_resize` is the better
    /// source for the rest where the terminal has it: the report arrives on
    /// the input stream, in step with everything else, rather than out of
    /// band and after the fact.
    pub fn size(t: *Tty, io: Io) SizeError!Winsize {
        const got = terminal.winSize(io, t.outputFile().handle) catch |err| return switch (err) {
            error.NotATerminal => error.NotATerminal,
            error.Unexpected => error.Unexpected,
        };
        return .{
            .cells = .{ .cols = got.cols, .rows = got.rows },
            .area = .{ .width = got.x_pixel, .height = got.y_pixel },
        };
    }

    /// A buffered writer over the terminal, in a buffer the caller owns.
    ///
    /// A frame should reach the terminal in one write, so the buffer wants
    /// to be at least as large as `Renderer.Stats.bytes` says a frame is.
    /// Nothing in this package flushes it.
    pub fn writer(t: *Tty, io: Io, buf: []u8) Io.File.Writer {
        return .initStreaming(t.outputFile(), io, buf);
    }

    /// Anything reading from the terminal can fail with.
    pub const ReadError = Io.File.ReadStreamingError;

    /// Reads whatever is there, into a buffer the caller owns.
    pub fn read(t: *Tty, io: Io, buf: []u8) ReadError!usize {
        return intake.readStreaming(t.inputFile(), io, &.{buf});
    }

    /// What `watchResize` fails with: no listener could be had.
    pub const WatchResizeError = error{ SystemResources, Unexpected };

    /// Has a resize wake the reader: a listener for `SIGWINCH` on reactor's
    /// `Signals`, which `Input.next` waits on beside the terminal and turns
    /// into a `resize` event carrying the size and pixels the operating
    /// system has now.
    ///
    /// The listener is this `Tty`'s, so two terminals watching -- a program's
    /// own and one it drives, or two in a test -- each get their wake and
    /// neither's `unwatchResize` takes the other's away. The signal is the
    /// process's, and reactor owns its handler: it is installed when the
    /// first listener of any kind starts and the one it found is put back
    /// when the last stops, and it tells every listener, a program's own
    /// among them. A burst of signals is one wake and one event.
    ///
    /// A terminal that answers for mode 2048 makes this unnecessary: the
    /// resize arrives on the input stream, in step with everything else.
    ///
    /// On Windows there is no signal: the size is compared with the one last
    /// seen, by `resized` when it is asked and by `Input.next` four times a
    /// second while it waits. A console that will not tell its size is not
    /// watched.
    pub fn watchResize(t: *Tty, io: Io) WatchResizeError!void {
        if (is_windows) {
            if (t.seen == null) t.seen = terminal.winSize(io, t.outputFile().handle) catch null;
            return;
        }
        if (t.resize != null) return;
        t.resize = reactor.Signals.start(io, &.{.window_change}) catch |err| switch (err) {
            error.TooManyListeners => return error.SystemResources,
            error.Unsupported, error.Unexpected => return error.Unexpected,
            else => return error.SystemResources,
        };
    }

    /// Stops this terminal watching; when it was the last listener of the
    /// signal, reactor puts back the handler it found. Safe to call when
    /// nothing is being watched.
    pub fn unwatchResize(t: *Tty, io: Io) void {
        if (is_windows) {
            t.seen = null;
            return;
        }
        if (t.resize) |*listener| listener.stop(io);
        t.resize = null;
    }

    /// Whether the terminal has changed size since this was last asked, for
    /// a program with a loop of its own rather than an `Input`. Never
    /// blocks; false when nothing is being watched. A cancelled task is told
    /// by its next wait, not here.
    pub fn resized(t: *Tty, io: Io) bool {
        return t.takeResize(io);
    }

    /// Takes what a wait on `resizeWake` reported. `Input` calls this after
    /// the wake woke it.
    pub fn drainResize(t: *Tty, io: Io) void {
        _ = t.takeResize(io);
    }

    fn takeResize(t: *Tty, io: Io) bool {
        if (is_windows) {
            const seen = t.seen orelse return false;
            const now = terminal.winSize(io, t.outputFile().handle) catch return false;
            t.seen = now;
            return !std.meta.eql(seen, now);
        }
        const listener = &(t.resize orelse return false);
        var any = false;
        // The listener's error ends the drain: what was taken so far is the answer.
        while (true) {
            _ = listener.next(io, .{ .duration = .{ .raw = .zero, .clock = .awake } }) catch |err| {
                // The task was asked to stop, which the caller's next wait has to be told.
                if (err == error.Canceled) io.recancel();
                return any;
            };
            any = true;
        }
    }

    /// The wake a delivery of the resize signal sets, to wait on beside the
    /// terminal while it watches. Always null on Windows, which has no such
    /// signal: ask `resized`.
    pub fn resizeWake(t: *const Tty) ?*reactor.Wake {
        if (is_windows) return null;
        const listener = t.resize orelse return null;
        return listener.wake();
    }

    /// The file keys and replies arrive on.
    pub fn inputFile(t: *Tty) Io.File {
        if (t.controlling) |*own| return if (is_windows) own.input() else own.output();
        return t.adoptedFile();
    }

    /// The file the terminal is written to and asked its size and mode through.
    fn outputFile(t: *Tty) Io.File {
        if (t.controlling) |*own| return own.output();
        return t.adoptedFile();
    }

    /// The file `adopt` was given: a `Tty` is either opened or adopted.
    fn adoptedFile(t: *Tty) Io.File {
        if (t.adopted) |*own| return own.borrow().*;
        aegis.assert.never("a terminal `open` did not make was adopted");
    }
};

/// A primitive's failure as this file's.
fn modeError(err: terminal.RawModeError) Tty.ModeError {
    return switch (err) {
        error.NotATerminal => error.NotATerminal,
        error.Unsupported => error.Unsupported,
        error.ProcessOrphaned, error.Unexpected => error.Unexpected,
    };
}

/// Puts every registered terminal back: the modes a `Terminal` entered
/// undone — keyboard flags popped, mouse, paste, focus and
/// colour-scheme reports off, the alternate screen left, the cursor shown —
/// and the terminal's own mode. POSIX restores raw mode first. Output that
/// was cut anywhere, inside a picture or a link too, is ended before that.
///
/// Allocates nothing, fails at nothing, and is safe from a panic handler or
/// an atexit hook. A terminal that was never put in raw mode is left alone.
pub fn restoreGlobal() void {
    // From a panic nothing can be reported: each terminal's outcome is passed over.
    while (open_ttys) |t| _ = t.restore();
}

/// A panic handler that puts the terminal back — screen, input modes and
/// raw mode — and then panics.
///
/// Yours to install, and never installed behind your back:
///
/// ```zig
/// pub const panic = visor.Panic;
/// ```
///
/// Without it, a program that panics in raw mode leaves the user with a
/// terminal that does not echo, which is a worse thing to do to someone than
/// the crash itself.
pub const Panic = std.debug.FullPanic(struct {
    fn call(message: []const u8, first_trace_address: ?usize) noreturn {
        restoreGlobal();
        std.debug.defaultPanic(message, first_trace_address);
    }
}.call);

fn closeFile(file: *Io.File, io: Io) void {
    file.close(io);
}

/// Room for the longest way back: every mode, every shape, a string and a link
/// ended, from an inline screen as tall as one can be.
const way_back_bytes = 512;

/// The way back, from whatever remembered it: the string and the link a cut
/// write may have left open ended, and the modes a renderer entered undone,
/// through a buffer on the stack and output that may fail. On POSIX,
/// raw mode comes back first and the output never waits for space.
fn restoreSaved(was: Saved, renderer: ?*Renderer) Tty.Restored {
    // A mode is saved only once raw mode was had from the system, through an
    // `Io` whose terminal is the system's (under `conduit.testing`'s it is
    // `Unsupported`), so it goes back through the process's own: a panic
    // handler has no `Io` of the caller's to use.
    const system_io = Io.Threaded.global_single_threaded.io();
    // Raw mode must come back even when output cannot accept a byte. Every
    // step is tried and its outcome kept: the caller may be a panic handler,
    // and a step that fails must not stop the next.
    var done: Tty.Restored = .{};
    if (!is_windows) done.mode = succeeded(terminal.restore(system_io, was.handle, was.mode));
    if (renderer) |r| {
        var buffer: [way_back_bytes]u8 = undefined;
        var out: Writer = .fixed(&buffer);
        // A full buffer still holds the sequences that fit, which are written.
        const whole = succeeded(render.internal.leaveUnsent(r, &out));
        const wrote = writeRaw(if (is_windows) was.output else was.handle, out.buffered());
        done.screen = whole and wrote.all and wrote.flags_back;
    }
    if (is_windows) {
        const input = succeeded(terminal.restore(system_io, was.input, was.input_mode));
        const output = if (was.output_mode) |mode| succeeded(terminal.restore(system_io, was.output, mode)) else true;
        done.mode = input and output;
    }
    return done;
}

/// Whether a step of the way back did what it was asked.
fn succeeded(result: anytype) bool {
    return if (result) |_| true else |_| false;
}

/// What `writeRaw` did: whether every byte went, and whether the descriptor's flags are as it
/// found them.
const Wrote = struct { all: bool, flags_back: bool };

/// Bytes to a descriptor with nothing in between: no `Io`, no buffer, no
/// error, because the caller may be a panic handler with a broken `Io` and
/// nothing to report a failure to.
fn writeRaw(handle: system.Handle, bytes: []const u8) Wrote {
    // Best effort: a full terminal must never hold up panic restoration.
    const flags: u32 = if (is_windows) 0 else system.statusFlags(handle) orelse return .{ .all = false, .flags_back = true };
    if (!is_windows) {
        // A write that could block on a full terminal is skipped: nothing may hold up panic
        // restoration.
        const nonblock = @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
        system.setStatusFlags(handle, flags | nonblock) catch return .{ .all = false, .flags_back = true };
    }
    const all = writeAll(handle, bytes);
    // The flags go back after the write has finished or failed.
    const flags_back = is_windows or succeeded(system.setStatusFlags(handle, flags));
    return .{ .all = all, .flags_back = flags_back };
}

/// `bytes` to `handle` until written, the descriptor full, or a failure: whether every one went.
fn writeAll(handle: system.Handle, bytes: []const u8) bool {
    var left = bytes;
    while (left.len != 0) switch (system.writeOnce(handle, left)) {
        .bytes => |n| {
            if (n == 0) return false;
            left = left[n..];
        },
        .interrupted => continue,
        .failed => return false,
    };
    return true;
}

const testing = std.testing;
const expect = @import("shakedown").expect;

test "the global restore does nothing when no terminal was taken" {
    try testing.expect(open_ttys == null);
    restoreGlobal();
    try testing.expect(open_ttys == null);
}

test "the panic handler is a type to install, not something installed" {
    // Installing it is the caller's line of code, never this package's.
    try testing.expect(@TypeOf(Panic) == type);
    try testing.expect(@hasDecl(Panic, "call"));
}

/// Everything the master end has been sent, until `want` bytes have come.
fn readAtLeast(io: Io, file: Io.File, buf: []u8, want: usize) ![]const u8 {
    var got: usize = 0;
    while (got < want) {
        const n = try intake.readStreaming(file, io, &.{buf[got..]});
        if (n == 0) break;
        got += n;
    }
    return buf[0..got];
}

/// Everything the master end has been sent, until `part` is in it: a
/// write may arrive in more than one read.
fn readUntil(io: Io, file: Io.File, buf: []u8, part: []const u8) ![]const u8 {
    var got: usize = 0;
    while (std.mem.find(u8, buf[0..got], part) == null) {
        if (got == buf.len) return error.NoSpaceLeft;
        const n = try intake.readStreaming(file, io, &.{buf[got..]});
        if (n == 0) break;
        got += n;
    }
    return buf[0..got];
}

/// The attributes a terminal has, read through conduit: its raw mode hands
/// back what it found, and `restore` puts that back at once. Never
/// `std.posix.tcgetattr`: with a C library linked on Linux it writes the C
/// library's `struct termios` over std's kernel-layout one, which is
/// smaller, and the stack under it is overwritten.
fn attributesOf(io: Io, handle: terminal.Handle) !std.posix.termios {
    const found = try terminal.rawMode(io, handle);
    try terminal.restore(io, handle, found);
    return found.termios;
}

/// A screen taken as `Terminal` takes one: raw, the way back armed, and then
/// what the renderer writes.
fn take(t: *Tty, io: Io, r: *Renderer, modes: render.Modes) !void {
    try t.raw(io);
    internal.arm(t, r);
    var buffer: [256]u8 = undefined;
    var out = t.writer(io, &buffer);
    try r.enter(&out.interface, .alt, modes);
    try out.interface.flush();
}

test "an armed renderer is undone on the panic path, exactly as it was entered" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    var t: Tty = .adopt(pair.slaveFile());
    const before = try attributesOf(std.testing.io, t.adoptedFile().handle);

    var r: Renderer = try .init(testing.allocator, .{ .cols = 4, .rows = 2 }, .{});
    defer r.deinit();
    const modes: render.Modes = .{
        .keyboard = .{ .report_event_types = true },
        .mouse = .{ .motion = .press },
        .paste = true,
    };
    try take(&t, testing.io, &r, modes);
    try testing.expect(t.own_renderer == &r);
    try testing.expect(t.saved != null);

    // What the renderer would write on the way out, worked out on a copy so
    // the real one is still entered.
    var copy = r;
    var want_buf: [512]u8 = undefined;
    var want: Writer = .fixed(&want_buf);
    try copy.leave(&want);

    var seen: [1024]u8 = undefined;
    const entered = try readAtLeast(testing.io, pair.readFile(), &seen, 1);
    try testing.expect(std.mem.startsWith(u8, entered, "\x1b[?1049h\x1b[>2u"));

    // The panic path: no argument, no allocation, no failure, and no wait
    // on a terminal that is not reading: nothing reads the master until
    // the mode is back.
    restoreGlobal();
    try testing.expect(t.own_renderer == null);
    try testing.expect(open_ttys == null);
    // what is left of the way in, then the way out, whole
    var out: [1024]u8 = undefined;
    const undone = try readUntil(testing.io, pair.readFile(), &out, "\x1b[<u\x1b[?1049l");
    try testing.expect(std.mem.endsWith(u8, undone, want.buffered()));
    try testing.expect(std.mem.endsWith(u8, undone, "\x1b[<u\x1b[?1049l"));
    var after = try attributesOf(std.testing.io, t.adoptedFile().handle);
    // A BSD kernel marks input for retyping whenever canonical mode comes
    // back without a flush that waits on the output; it clears on the next
    // read and is not part of the mode that was found.
    if (@hasField(@TypeOf(after.lflag), "PENDIN")) after.lflag.PENDIN = before.lflag.PENDIN;
    try expect.equal(before.lflag, after.lflag);
    try expect.equal(before.iflag, after.iflag);
    try testing.expect(t.saved == null);
    _ = t.restore();
}

test "the longest way back fits the memory a panic has for it" {
    for ([_]render.Mode{ .alt, .@"inline" }) |mode| {
        var r: Renderer = try .init(testing.allocator, .{ .cols = 1, .rows = 1 }, .{ .osc8 = true, .width_method = .unicode });
        defer r.deinit();
        r.own_entered = .{ .mode = mode, .in_band_resize = true, .unicode_core = true };
        r.region = if (mode == .@"inline") std.math.maxInt(u16) else null;
        // Everything a way out can owe, more than any program has on at once.
        inline for (@typeInfo(render.ModeCleanup).@"struct".field_names) |name| {
            const owed = &@field(r.cleanup, name);
            owed.* = if (@TypeOf(owed.*) == bool) true else .full;
        }
        r.switched = true;
        r.wrapping = .off;
        var buffer: [way_back_bytes]u8 = undefined;
        var out: Writer = .fixed(&buffer);
        try render.internal.leaveUnsent(&r, &out);
        const last: []const u8 = if (mode == .alt) "\x1b[?1049l" else "\x1b8\x1b[65534B\n\r";
        try testing.expect(std.mem.endsWith(u8, out.buffered(), last));
        inline for (@typeInfo(render.ModeCleanup).@"struct".field_names) |name| {
            const owed = @field(r.cleanup, name);
            try testing.expect(if (@TypeOf(owed) == bool) !owed else owed.count() == 0);
        }
    }
}

test "this program's terminal opens as a value that moves until its first use, and fails cleanly without one" {
    // `open` is analysed only where it is called, and nothing else in the
    // suite calls it: a platform it did not compile on went unnoticed.
    if (Tty.open(testing.io)) |opened| {
        // Moved twice before any use, as a value returned and kept is: nothing was borrowed in
        // `open`, so the owner binds here, where it is used and closed (Windows' runner has a
        // console, where `open` once bound inside itself and `close` stopped the program).
        var first = opened;
        var t = first;
        first = undefined;
        _ = t.size(std.testing.io) catch {};
        _ = t.inputFile();
        t.close(testing.io);
    } else |_| {}
}

test "an adopted console handle gets back the mode it was found in" {
    if (!is_windows) return error.SkipZigTest;
    const io = testing.io;
    var own = Tty.open(io) catch |err| switch (err) {
        // A process with no console has none to adopt.
        error.NotATerminal => return error.SkipZigTest,
        else => return err,
    };
    defer own.close(io);
    for ([_]Io.File{ own.inputFile(), own.outputFile() }) |file| {
        const found = try consoleMode(io, file.handle);
        // The handles stay `own`'s to close.
        var t: Tty = .adopt(file);
        try t.raw(io);
        // A console that already takes escape sequences writes them as raw
        // mode does, so only reading is sure to have changed.
        if (file.handle == own.inputFile().handle) try testing.expect(try consoleMode(io, file.handle) != found);
        try testing.expect(t.restore().mode);
        try expect.equal(found, try consoleMode(io, file.handle));

        // The panic's way back too.
        try t.raw(io);
        restoreGlobal();
        try expect.equal(found, try consoleMode(io, file.handle));
    }
    // And both handles of one `open` opened.
    const input = try consoleMode(io, own.inputFile().handle);
    const output = try consoleMode(io, own.outputFile().handle);
    try own.raw(io);
    try testing.expect(own.restore().mode);
    try expect.equal(input, try consoleMode(io, own.inputFile().handle));
    try expect.equal(output, try consoleMode(io, own.outputFile().handle));
}

/// The mode a console handle is in, read through conduit: its raw mode hands
/// back what it found, and `restore` puts that back at once.
fn consoleMode(io: Io, handle: terminal.Handle) !u32 {
    const found = try terminal.rawMode(io, handle);
    try terminal.restore(io, handle, found);
    return found.mode;
}

test "the size carries the text area in pixels where the terminal set it" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{ .rows = 40, .cols = 132, .x_pixel = 1188, .y_pixel = 800 });
    defer pair.close(testing.io);

    var t: Tty = .adopt(pair.slaveFile());
    const ws = try t.size(std.testing.io);
    try expect.equal(@as(u16, 132), ws.cells.cols);
    try expect.equal(@as(u16, 40), ws.cells.rows);
    try expect.equal(@as(u32, 1188), ws.area.width);
    try expect.equal(@as(u32, 800), ws.area.height);
    // The operating system knows the area, never the cell.
    try testing.expect(!ws.cell.known());
    try testing.expect(!ws.cellSize().?.reported);
}

test "a file that is not a terminal has no size" {
    if (is_windows) return error.SkipZigTest;
    const fds = try pipe();
    defer {
        _ = std.posix.system.close(fds[0]);
        _ = std.posix.system.close(fds[1]);
    }
    var t: Tty = .adopt(.{ .handle = fds[0], .flags = .{ .nonblocking = false } });
    try expect.failure(error.NotATerminal, t.size(std.testing.io));
}

/// The pseudo-terminal the suite runs against is conduit's, as the
/// terminal primitives are.
const conduit = @import("dependencies.zig").conduit;

/// What `pipe` fails with.
pub const PipeError = error{Unexpected};

/// A pipe, for a test that wants a file that is not a terminal.
pub fn pipe() PipeError![2]std.posix.fd_t {
    return system.pipe();
}

test "restoring one entered terminal leaves the other renderer armed" {
    if (is_windows) return error.SkipZigTest;
    var first = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer first.close(testing.io);
    var second = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer second.close(testing.io);
    var a: Tty = .adopt(first.slaveFile());
    var b: Tty = .adopt(second.slaveFile());
    var ra = try Renderer.init(testing.allocator, .{ .cols = 4, .rows = 2 }, .{});
    defer ra.deinit();
    var rb = try Renderer.init(testing.allocator, .{ .cols = 4, .rows = 2 }, .{});
    defer rb.deinit();
    defer _ = a.restore();
    defer _ = b.restore();
    try take(&a, testing.io, &ra, .{ .paste = true });
    try take(&b, testing.io, &rb, .{ .focus = true });
    var seen: [1024]u8 = undefined;
    _ = try readUntil(testing.io, first.readFile(), &seen, "\x1b[?2004h");
    _ = try readUntil(testing.io, second.readFile(), &seen, "\x1b[?1004h");
    _ = a.restore();
    try testing.expect(ra.own_entered == null);
    try testing.expect(rb.own_entered != null);
    const left = try readUntil(testing.io, first.readFile(), &seen, "\x1b[?1049l");
    try testing.expect(std.mem.find(u8, left, "\x1b[?2004l") != null);
    try testing.expect(std.mem.find(u8, left, "\x1b[?1004l") == null);
    restoreGlobal();
    try testing.expect(rb.own_entered == null);
    try testing.expect(b.saved == null);
    const restored = try readUntil(testing.io, second.readFile(), &seen, "\x1b[?1049l");
    try testing.expect(std.mem.find(u8, restored, "\x1b[?1004l") != null);
}

test "panic restoration restores every raw terminal and clears its registration" {
    if (is_windows) return error.SkipZigTest;
    var first = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer first.close(testing.io);
    var second = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer second.close(testing.io);
    var a: Tty = .adopt(first.slaveFile());
    var b: Tty = .adopt(second.slaveFile());
    defer _ = a.restore();
    defer _ = b.restore();
    try a.raw(std.testing.io);
    try b.raw(std.testing.io);
    restoreGlobal();
    try testing.expect(a.saved == null);
    try testing.expect(b.saved == null);
}

test "giving a terminal back leaves an adopted file open and in the mode it was found in" {
    if (is_windows) return error.SkipZigTest;
    var pair = try conduit.Pty.open(testing.allocator, testing.io, .{});
    defer pair.close(testing.io);
    const before = try attributesOf(testing.io, pair.slaveFile().handle);
    var t: Tty = .adopt(pair.slaveFile());
    try t.raw(testing.io);
    try t.watchResize(testing.io);
    internal.giveBack(&t, testing.io);
    try testing.expect(open_ttys == null);
    // A closed file has no attributes to read.
    const after = try attributesOf(testing.io, pair.slaveFile().handle);
    try expect.equal(before.oflag, after.oflag);
    try expect.equal(before.iflag, after.iflag);
}

test "primitive restoration output does not wait for a full descriptor" {
    if (is_windows) return error.SkipZigTest;
    const fds = try pipe();
    defer for (fds) |fd| {
        _ = std.posix.system.close(fd);
    };
    const flags = std.posix.system.fcntl(fds[1], std.posix.F.GETFL, @as(u32, 0));
    try testing.expect(std.posix.errno(flags) == .SUCCESS);
    const nonblock = @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
    try system.setStatusFlags(fds[1], @as(u32, @intCast(flags)) | nonblock);
    var bytes: [4096]u8 = @splat('x');
    while (true) {
        const rc = std.posix.system.write(fds[1], &bytes, bytes.len);
        if (std.posix.errno(rc) == .SUCCESS) continue;
        try testing.expect(std.posix.errno(rc) == .AGAIN);
        break;
    }
    try system.setStatusFlags(fds[1], @intCast(flags));
    const before = std.posix.system.fcntl(fds[1], std.posix.F.GETFL, @as(u32, 0));
    try testing.expect(std.posix.errno(before) == .SUCCESS);
    var started: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(fd: std.posix.fd_t, began: *std.atomic.Value(bool), finished: *std.atomic.Value(bool)) void {
            began.store(true, .release);
            _ = writeRaw(fd, "restoring");
            finished.store(true, .release);
        }
    }.run, .{ fds[1], &started, &done });
    defer {
        // Release even the unfixed blocking writer before joining it.
        if (!done.load(.acquire)) _ = std.posix.system.read(fds[0], &bytes, bytes.len);
        worker.join();
    }
    while (!started.load(.acquire)) std.atomic.spinLoopHint();
    // A writer that does not block finishes at once; one that blocks never
    // does. Up to five seconds tells them apart on a loaded runner.
    var waited: u32 = 0;
    while (!done.load(.acquire) and waited < 500) : (waited += 1) try std.Io.sleep(testing.io, .fromMilliseconds(10), .awake);
    try testing.expect(done.load(.acquire));
    const after = std.posix.system.fcntl(fds[1], std.posix.F.GETFL, @as(u32, 0));
    try expect.equal(before, after);
}
