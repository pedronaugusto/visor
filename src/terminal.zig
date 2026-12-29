//! This program's terminal, whole: opened, made raw, entered, asked what it
//! can do, read, drawn to, and given back as it was found.
//!
//! It puts `Tty`, `Input` and `Session` together in the one order that works
//! and adds what falls between them: the startup probe's wait, the events
//! that arrive during it, the modes fitted again when more is known, and the
//! output on its way out. A program that needs another order has the parts,
//! which are public.
//!
//! No thread is started and no `std.Io` is kept: every call that waits or
//! writes takes the caller's. Output collects in memory and `flush` sends
//! it, so a frame is one write, and what a failed write left goes out first
//! the next time.
//!
//! What this file will never hold: a queue, a task, or a decision about what
//! an event means.

const std = @import("std");
const morse = @import("dependencies.zig").morse;
const aegis = @import("dependencies.zig").aegis;
const Caps = @import("caps.zig").Caps;
const input_mod = @import("input.zig");
const Input = input_mod.Input;
const Layers = @import("layer.zig").Layers;
const render = @import("render.zig");
const Renderer = render.Renderer;
const Screen = @import("screen.zig").Screen;
const builtin = @import("builtin");
const session_mod = @import("session.zig");
const Session = session_mod.Session;
const ProbeWait = session_mod.ProbeWait;
const system = @import("system.zig");
const tty_mod = @import("tty.zig");
const Tty = tty_mod.Tty;
const Winsize = @import("winsize.zig").Winsize;

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The most memory the output keeps once everything in it is sent.
const kept_output = 1024 * 1024;

/// How many bytes one read of the terminal takes.
const read_bytes = 4096;

/// The size a grid starts at on a terminal that will not say its own.
const unknown_size: Winsize = .{ .cells = .{ .cols = 80, .rows = 24 } };

/// This program's terminal, whole. `open` takes it and `close` gives it back.
///
/// One task calls `next`. A program with a loop of its own calls `read` on
/// its reading task and everything else on the loop's: `read` touches only
/// the input, the rest never does, and the mouse's unit, which they share, is
/// atomic. Such a reading task is cancelled and awaited before `close`. A
/// program uses `next`, or `read` and `handle`, not both.
///
/// What `begin`, `layers`, `session` and `writer` lend lives until `close`.
pub const Terminal = struct {
    /// Private: the allocator `open` was given.
    gpa: Allocator,
    /// Private: the terminal, its mode and the way back.
    own_tty: Tty,
    /// Private: the reader over it. Only the reading half touches it, but for
    /// the mouse's unit.
    own_input: Input,
    /// Private: the reader's sequence buffer.
    parser_buffer: []u8,
    /// Private: where the reader's reads land.
    read_buffer: []u8,
    /// Private: the grid, renderer, size, probe and pictures.
    own_session: Session,
    /// Private: what is written and not yet accepted by the terminal.
    own_out: Io.Writer.Allocating,
    /// Private: the screen `open` took, which `takeBack` takes again.
    own_mode: render.Mode,
    /// Private: the modes the program asked for, whatever the terminal has.
    asked: render.Modes,
    /// Private: the terminal is known to have more or less than the modes
    /// were last fitted to.
    fit_due: bool,
    /// Private: the events that arrived while `open` waited, copied into
    /// `early_memory`. Only the reading half touches them after `open`.
    early: std.ArrayList(morse.Event),
    /// Private: how many of `early` were handed over.
    early_read: usize,
    /// Private: what `early` and its events are stored in.
    early_memory: std.heap.ArenaAllocator,
    /// Private: an event `next` read and could not fold in for want of
    /// memory, which the next call takes up again.
    unhandled: ?morse.Event,
    /// Private: whose the terminal is now.
    held: enum { ours, lent, given_back },

    /// What `open` and `adopt` take. Every field has a default a full-screen program
    /// can live with.
    pub const Options = struct {
        /// The alternate screen, or rows at the prompt.
        mode: render.Mode = .alt,
        /// Rows an inline screen takes, at most the terminal's. Null is all
        /// of them. Not read in `.alt`.
        rows: ?u16 = null,
        /// The input asked for: by default pastes told from typing, and an
        /// Escape known at once. No mouse, which takes the terminal's own
        /// selection away. What the terminal lacks is left out, and asked
        /// for once it turns out to have it.
        modes: render.Modes = .{ .paste = true, .keyboard = .{ .disambiguate_escape_codes = true } },
        /// What the program knows before asking: `osc8`, `ambiguous`, the
        /// answer of `Caps.guessColor`. The probe changes only what it learns.
        caps: Caps = .{},
        /// The questions put to the terminal and how long they may take.
        /// Null asks nothing and waits for nothing.
        probe: ?Probe = .{},
        /// How long a lone `ESC` waits for the rest of a sequence before it
        /// is the Escape key. Negative is zero.
        escape: Io.Duration = .fromMilliseconds(20),
        /// Room for the longest reply the program asks for; a clipboard's is
        /// as long as what was copied. Below `morse.KeyParser.min_buffer` it
        /// is that.
        reply_bytes: usize = 8192,
        /// The most cells a size may have to be taken; the terminal stays at
        /// its last size when it reports more. `Session.setMaxCells` says
        /// what they cost.
        max_cells: usize = Session.max_cells,

        /// The startup probe. Negative spans are zero.
        pub const Probe = struct {
            /// The longest `open` waits for answers. Only a terminal that
            /// answers nothing takes all of it.
            timeout: Io.Duration = .fromSeconds(1),
            /// How long nothing more may arrive, once the last question is
            /// answered, before the probe is over: a multiplexer answers
            /// some questions late.
            quiet: Io.Duration = .fromMilliseconds(50),
            /// Which questions, and the image id the graphics one carries.
            questions: morse.Probe = .{ .graphics_id = probe_id },
        };
    };

    /// The image id the probe's graphics question carries: the largest there
    /// is, since programs number their pictures from one. Never send a
    /// picture under it, and give it to `ImageIds.init`.
    pub const probe_id: morse.graphics.QueryImageId = morse.graphics.QueryImageId.fromRaw(std.math.maxInt(u32)) catch aegis.assert.never("the largest id is not zero");

    /// Anything writing to the terminal can fail with, cancellation included.
    pub const WriteError = Io.File.Writer.Error;
    /// Anything reading from it can fail with, cancellation included.
    /// `error.EndOfStream` is the terminal gone.
    pub const ReadError = Input.Error || Allocator.Error;
    /// Anything `open` can fail with.
    pub const OpenError = Tty.OpenError || Tty.ModeError || Tty.WatchResizeError || ReadError || WriteError;
    /// Anything a frame can fail with: `Renderer.Error`'s for the screen
    /// painted, and the write's own.
    pub const FrameError = WriteError || Allocator.Error || error{ ControlInText, SizeMismatch, MeasureMismatch };
    /// Anything `printAbove` can fail with. `NotInline`: the screen is the
    /// alternate one, with nothing above it.
    pub const PrintError = FrameError || error{NotInline};
    /// Anything `leave` can fail with. `Unexpected` is also the terminal's
    /// mode not coming back.
    pub const LeaveError = WriteError || Allocator.Error;
    /// Anything `takeBack` can fail with.
    pub const TakeBackError = Tty.ModeError || WriteError || Allocator.Error;
    /// Anything `stop` can fail with. `Unsupported` is Windows, where a
    /// program is not stopped by its terminal.
    pub const StopError = LeaveError || TakeBackError;

    /// Takes the program's controlling terminal: raw mode, the screen, the
    /// input modes, and what the terminal said it can do.
    ///
    /// It waits for the probe's answers, at most `Options.Probe.timeout`. An
    /// event that arrives meanwhile is kept, and `read` and `next` give those
    /// first, in the order they came. An answer that comes later is folded in
    /// by `next` or `handle`, whenever it comes.
    ///
    /// A size of zero, one of more cells than `Options.max_cells`, or one the
    /// system will not tell, starts the grid at 80 columns by 24 rows until the
    /// terminal says otherwise.
    ///
    /// A failure undoes what was done: the terminal is in the mode it was
    /// found in, off the screen, with nothing left allocated.
    pub fn open(gpa: Allocator, io: Io, options: Options) OpenError!*Terminal {
        return take(gpa, io, null, options);
    }

    /// `open` for a terminal the program already has open, such as the far
    /// end of a pseudo-terminal. `file` is this terminal's, and closed by
    /// `close`, from the moment `adopt` succeeds; after an error it is still
    /// the caller's, and open.
    pub fn adopt(gpa: Allocator, io: Io, file: Io.File, options: Options) OpenError!*Terminal {
        return take(gpa, io, file, options);
    }

    /// `adopt`, and with no `file` `open`.
    fn take(gpa: Allocator, io: Io, given: ?Io.File, options: Options) OpenError!*Terminal {
        const asking = options.probe orelse Options.Probe{};
        const t = try gpa.create(Terminal);
        errdefer gpa.destroy(t);
        const parser_buffer = try gpa.alloc(u8, @max(options.reply_bytes, morse.KeyParser.min_buffer));
        errdefer gpa.free(parser_buffer);
        const read_buffer = try gpa.alloc(u8, read_bytes);
        errdefer gpa.free(read_buffer);

        t.own_tty = if (given) |file| .adopt(file) else try .open(io);
        errdefer tty_mod.internal.giveBack(&t.own_tty, io);
        t.own_session = try .init(gpa, startSize(t.own_tty.size(io), options.max_cells), asking.questions);
        errdefer t.own_session.deinit();
        t.own_session.setMaxCells(options.max_cells);
        // Undone before the session goes: the way back uses its renderer.
        errdefer _ = t.own_tty.restore();

        // Field by field: the terminal and the session are in place already,
        // and an owner is not copied.
        t.gpa = gpa;
        t.own_input = Input.init(&t.own_tty, .{
            .parser_buffer = parser_buffer,
            .read_buffer = read_buffer,
            .escape = aegis.units.clampSpan(options.escape),
        }) catch aegis.assert.never("the read buffer has room");
        t.parser_buffer = parser_buffer;
        t.read_buffer = read_buffer;
        t.own_mode = options.mode;
        t.asked = options.modes;
        t.fit_due = false;
        t.early = .empty;
        t.early_read = 0;
        t.unhandled = null;
        t.held = .ours;
        t.own_out = .init(gpa);
        errdefer t.own_out.deinit();
        t.early_memory = .init(gpa);
        errdefer t.early_memory.deinit();

        try t.own_tty.raw(io);
        try t.own_tty.watchResize(io);
        try t.enter(io, options.caps, options.rows);
        if (options.probe != null) try t.ask(io, asking);
        return t;
    }

    /// The size the grid starts at.
    fn startSize(told: Tty.SizeError!Winsize, max_cells: usize) Winsize {
        // One it will not tell is corrected by the probe's answer; a file that
        // is no terminal is refused by raw mode, next.
        const ws = told catch return unknown_size;
        return if (ws.cells.isEmpty() or ws.cells.area() > max_cells) unknown_size else ws;
    }

    /// Takes the screen with what the program knows of the terminal.
    fn enter(t: *Terminal, io: Io, caps: Caps, rows: ?u16) OpenError!void {
        const w = &t.own_out.writer;
        const s = &t.own_session;
        // Before the first byte: from here a panic gives the screen back.
        tty_mod.internal.arm(&t.own_tty, s.renderer());
        _ = s.setCaps(w, caps) catch |err| return outOfMemory(err);
        if (t.own_mode == .@"inline") s.setRows(rows);
        try t.takeScreen();
        try t.flush(io);
    }

    /// Writes what takes the screen, at the size that is known, and turns on
    /// the modes asked for.
    fn takeScreen(t: *Terminal) Allocator.Error!void {
        const w = &t.own_out.writer;
        const s = &t.own_session;
        // An inline screen takes its rows as it enters; the alternate one is
        // there whole, and `begin` sizes the grid.
        if (t.own_mode == .@"inline") _ = s.resize(w) catch |err| return outOfMemory(err);
        s.enter(w, &t.own_input, t.own_mode, t.asked) catch |err| return outOfMemory(err);
    }

    /// Puts the probe's questions and folds the answers in until they are all
    /// here or the time is up, then fits the modes to what was learned.
    fn ask(t: *Terminal, io: Io, asking: Options.Probe) OpenError!void {
        const s = &t.own_session;
        s.probe().write(&t.own_out.writer) catch |err| return outOfMemory(err);
        try t.flush(io);
        const wait: ProbeWait = .init(now(io), asking.timeout, asking.quiet);
        while (wait.remaining(s.probe(), now(io))) |budget| {
            const event = try t.own_input.next(io, .{ .duration = .{ .raw = budget, .clock = .awake } }) orelse continue;
            try t.keep(event);
            _ = s.handle(&t.own_out.writer, event, now(io)) catch |err| return outOfMemory(err);
        }
        try t.fit();
        try t.flush(io);
    }

    /// Keeps `event` for `read`, with a copy of what it borrows.
    fn keep(t: *Terminal, event: morse.Event) Allocator.Error!void {
        const arena = t.early_memory.allocator();
        const bytes = try arena.alloc(u8, event.copySize().raw());
        const copy = event.copy(bytes) catch aegis.assert.never("the bytes are as many as copySize asks for");
        try t.early.append(arena, copy);
    }

    /// Leaves the screen, gives the terminal its mode back, closes it and
    /// frees everything. Never fails: a program that wants to know what went
    /// wrong calls `leave` first. A cancel that comes meanwhile is still the
    /// task's to see, at its next wait.
    pub fn close(t: *Terminal, io: Io) void {
        // Whatever failed, the mode and the screen were put back as far as the
        // terminal took it.
        const canceled = if (t.held != .ours) false else if (t.leave(io)) false else |err| switch (err) {
            error.Canceled => true,
            // Told by `leave`, to who asks.
            else => false,
        };
        // Last, so that nothing the clean-up waits on takes it.
        defer if (canceled) io.recancel();
        t.own_tty.close(io);
        t.own_session.deinit();
        t.own_out.deinit();
        t.early_memory.deinit();
        const gpa = t.gpa;
        gpa.free(t.parser_buffer);
        gpa.free(t.read_buffer);
        gpa.destroy(t);
    }

    /// What `close` does to the terminal, for a program that wants the error:
    /// what is waiting to go out is sent, pictures are deleted, the screen is
    /// left and the mode is as it was found. When the terminal does not take
    /// all of it, the screen and the mode are put back as `Tty.restore` puts
    /// them, and the first failure is returned. A terminal that is lent has
    /// all of that behind it, and nothing is written. Only `close` may follow.
    pub fn leave(t: *Terminal, io: Io) LeaveError!void {
        aegis.assert.invariant(t.held != .given_back, "a terminal is left once");
        const was = t.held;
        t.held = .given_back;
        if (was == .lent) return;
        const sent = t.sendLeave(io);
        // Undoes the renderer's modes too where the sequences did not go.
        const restored = t.own_tty.restore();
        try sent;
        if (!restored.mode) return error.Unexpected;
    }

    /// Everything that leaves the screen. The renderer stays entered until
    /// the terminal took it, so that `Tty.restore` can try again.
    fn sendLeave(t: *Terminal, io: Io) LeaveError!void {
        try t.flush(io);
        t.own_session.layers().deleteAll(&t.own_out.writer) catch |err| return outOfMemory(err);
        try t.flush(io);
        var buffer: [256]u8 = undefined;
        var out = t.own_tty.writer(io, &buffer);
        render.internal.leaveFlushed(t.own_session.renderer(), &out.interface) catch |err| switch (err) {
            error.WriteFailed => return out.err orelse error.Unexpected,
            error.ControlInText, error.SizeMismatch, error.MeasureMismatch, error.AlreadyEntered => aegis.assert.never("leaving a screen draws nothing"),
        };
    }

    /// Hands the terminal to another program, an editor or a shell, as this
    /// one found it: what is waiting to go out is sent, pictures are deleted,
    /// the screen is left, every mode is off and the terminal's own mode is
    /// back. `takeBack` takes it again; the program runs in between.
    ///
    /// Until then only `takeBack`, `close` and `leave` may be called, and no
    /// task may be in `read` or `next`, which would take the other program's
    /// keys. A program that ends or panics meanwhile writes nothing to a
    /// terminal that is not its own.
    ///
    /// After an error the terminal is lent all the same: the screen and the
    /// modes were put back as `Tty.restore` puts them, and what the terminal
    /// did not take is dropped.
    pub fn lend(t: *Terminal, io: Io) LeaveError!void {
        aegis.assert.invariant(t.held == .ours, "a terminal is lent by who has it");
        const left = t.sendLeave(io);
        const restored = tty_mod.internal.lend(&t.own_tty);
        t.held = .lent;
        t.dropUnsent();
        try left;
        if (!restored.mode) return error.Unexpected;
    }

    /// Takes the terminal back after `lend`: raw mode, the screen, and the
    /// input modes as `setModes` last asked for them. The next frame is drawn
    /// whole, at the size the terminal has by then, so what follows is `begin`
    /// and `present`.
    ///
    /// Nothing is taken as the other program found it. Reports it left on are
    /// turned off, its scrolling region is undone, a control string or a link
    /// it left unfinished is ended, and what was typed and not read is thrown
    /// away. The mode `close` puts back is still the one `open` found. The
    /// pictures went with the screen and `layers` holds none: the program
    /// transmits them again.
    ///
    /// After an error the terminal is still lent, and this may be tried again.
    pub fn takeBack(t: *Terminal, io: Io) TakeBackError!void {
        aegis.assert.invariant(t.held == .lent, "only a terminal that is lent is taken back");
        try tty_mod.internal.takeBack(&t.own_tty, io);
        // Before the first byte, as when it was opened.
        tty_mod.internal.arm(&t.own_tty, t.own_session.renderer());
        t.held = .ours;
        errdefer {
            _ = tty_mod.internal.lend(&t.own_tty);
            t.held = .lent;
            t.dropUnsent();
        }
        input_mod.internal.forget(&t.own_input);
        // What came while `open` waited, and what `next` could not fold in,
        // was typed before the terminal was lent.
        t.early_read = t.early.items.len;
        t.unhandled = null;
        const w = &t.own_out.writer;
        t.undoStranger(w) catch return error.OutOfMemory;
        // A size it will not tell leaves the last one, as `open` does.
        const ws = t.own_tty.size(io) catch Winsize{ .cells = .{ .cols = 0, .rows = 0 } };
        if (!ws.cells.isEmpty()) {
            _ = t.own_session.handle(w, .{ .resize = .{
                .rows = ws.cells.rows,
                .cols = ws.cells.cols,
                .ypixels = ws.area.height,
                .xpixels = ws.area.width,
            } }, now(io)) catch |err| return outOfMemory(err);
        }
        try t.takeScreen();
        t.fit_due = false;
        try t.flush(io);
    }

    /// Stops the program as Ctrl+Z at a shell does, and takes the terminal back
    /// when it is continued: `lend`, SIGTSTP to the process group, `takeBack`.
    /// In raw mode Ctrl+Z is a key like any other, and this is what a program
    /// calls for it. A handler of the program's own for SIGTSTP is not called.
    ///
    /// Where no shell is there to continue it the system does not stop it, and
    /// the terminal is taken back at once. On Windows it is
    /// `error.Unsupported`, and nothing was done. After any other error the
    /// terminal is lent, as after one of `lend` or `takeBack`, and `takeBack`
    /// is what may be called next: `error.Unexpected` is also a system that
    /// refused the signal, and then the program was not stopped.
    pub fn stop(t: *Terminal, io: Io) StopError!void {
        if (builtin.target.os.tag == .windows) return error.Unsupported;
        try t.lend(io);
        try system.stopJob();
        try t.takeBack(io);
    }

    /// Drops what the terminal did not take, and the pictures with it: the
    /// screen they were on is gone.
    fn dropUnsent(t: *Terminal) void {
        t.own_out.writer.end = 0;
        var nowhere: Io.Writer.Discarding = .init(&.{});
        t.own_session.layers().deleteAll(&nowhere.writer) catch aegis.assert.never("a writer that discards takes everything");
    }

    /// Turns off what another program may have left on that would reach this
    /// one's input or move its rows. Modes the renderer turns on itself follow.
    fn undoStranger(t: *Terminal, w: *Io.Writer) Io.Writer.Error!void {
        // A program that was killed may have been in the middle of a write.
        render.internal.noteCut(t.own_session.renderer());
        try render.internal.endUnfinished(t.own_session.renderer(), w);
        try morse.mouseOff(w);
        inline for (.{ morse.focusEvents, morse.bracketedPaste, morse.colorScheme }) |mode| try mode.set(w, false);
        try morse.autoWrap.set(w, true);
        // Setting the region homes the cursor (DEC STD 070, DECSTBM), which an
        // inline screen starts from and the alternate one goes back to.
        try morse.cursorSave(w);
        try morse.scrollRegionReset(w);
        try morse.cursorRestore(w);
    }

    /// The next event, folded in as `handle` does, or null when `timeout`
    /// passes first. With `.none` it waits as long as it takes and never
    /// returns null.
    ///
    /// Every event is returned, the ones folded in too. What it borrows
    /// (`text`, `unhandled`, a reply's bytes) is good until the next call. A
    /// program that wants one frame for many events calls this with a zero
    /// timeout until it gives null, and then `begin`.
    ///
    /// After `OutOfMemory` the same event comes again.
    pub fn next(t: *Terminal, io: Io, timeout: Io.Timeout) ReadError!?morse.Event {
        const event = t.unhandled orelse try t.read(io, timeout) orelse return null;
        t.unhandled = event;
        _ = try t.handle(io, event);
        t.unhandled = null;
        return event;
    }

    /// The next event and nothing else, for a reading task: `handle` folds it
    /// in on the loop's. Null when `timeout` passes first, never with `.none`.
    ///
    /// Stopped by cancelling the task, with nothing lost. What the event
    /// borrows is good until the next call, so one that is queued is copied
    /// with `morse.Event.copySize` and `copy`.
    pub fn read(t: *Terminal, io: Io, timeout: Io.Timeout) ReadError!?morse.Event {
        if (t.early_read < t.early.items.len) {
            defer t.early_read += 1;
            return t.early.items[t.early_read];
        }
        return t.own_input.next(io, timeout);
    }

    /// Folds in what an event says of the terminal: its size, what it can do,
    /// a picture it has. The modes are fitted again when it turns out to have
    /// more or less than was known. Returns whether a frame is due, for the
    /// screen or for what was written meanwhile. Keys, text and the mouse are
    /// the program's.
    ///
    /// After `OutOfMemory` the next call does what is missing, whatever its
    /// event.
    pub fn handle(t: *Terminal, io: Io, event: morse.Event) Allocator.Error!bool {
        const waiting = t.own_out.writer.end;
        const known = t.own_session.capabilities();
        render.internal.hold(t.own_session.renderer());
        // Reports in pixels need the cell's size as well as the capability.
        if (event == .reply and event.reply == .window_size) t.fit_due = true;
        const due = t.own_session.handle(&t.own_out.writer, event, now(io)) catch |err| return outOfMemory(err);
        if (!std.meta.eql(known, t.own_session.capabilities())) t.fit_due = true;
        if (t.fit_due) try t.fit();
        return due or t.own_out.writer.end != waiting;
    }

    /// Fits the modes the program asked for to the terminal as it is known.
    fn fit(t: *Terminal) Allocator.Error!void {
        t.fit_due = true;
        render.internal.hold(t.own_session.renderer());
        t.own_session.setModes(&t.own_out.writer, &t.own_input, t.asked) catch |err| return outOfMemory(err);
        t.fit_due = false;
    }

    /// The screen to paint, at the terminal's last size. It is not cleared:
    /// what was painted before is still there unless the size changed, or the
    /// terminal turned out to measure it another way (`Session.setCaps`).
    ///
    /// Its cells are the program's to paint until the next `begin`.
    pub fn begin(t: *Terminal) Allocator.Error!*Screen {
        _ = t.own_session.resize(&t.own_out.writer) catch |err| return outOfMemory(err);
        return t.own_session.screen();
    }

    /// Draws the screen and flushes: what changed since the last frame, after
    /// everything written before it.
    ///
    /// When the write fails the frame is drawn, and what the terminal did not
    /// take goes out first in the next `present` or `flush`. After
    /// `OutOfMemory` the next `present` draws the frame whole.
    pub fn present(t: *Terminal, io: Io) FrameError!Renderer.Stats {
        const stats = t.own_session.draw(&t.own_out.writer) catch |err| return frameError(err);
        try t.flush(io);
        return stats;
    }

    /// Prints the rows of `lines` above an inline screen, in the frame that
    /// draws the screen under them, and flushes. `Renderer.printAbove` says
    /// what `lines` must be.
    pub fn printAbove(t: *Terminal, io: Io, lines: *Screen) PrintError!Renderer.Stats {
        const s = &t.own_session;
        const stats = s.renderer().printAbove(&t.own_out.writer, lines, s.screen(), s.layers()) catch |err| switch (err) {
            error.NotInline => return error.NotInline,
            else => |e| return frameError(e),
        };
        try t.flush(io);
        return stats;
    }

    /// Changes the input modes asked for. What the terminal lacks is left
    /// out, and asked for once it turns out to have it. Only what differs is
    /// written, with the next frame, so a program may call this for every
    /// frame. A program that ends before it is sent still leaves the terminal
    /// with every mode off.
    pub fn setModes(t: *Terminal, modes: render.Modes) Allocator.Error!void {
        t.asked = modes;
        try t.fit();
    }

    /// Sets what the terminal can do, whole: start from `capabilities` to
    /// change one field. The modes are fitted to it. Returns whether it
    /// changed anything, and so whether a frame is due.
    pub fn setCaps(t: *Terminal, caps: Caps) Allocator.Error!bool {
        render.internal.hold(t.own_session.renderer());
        const changed = t.own_session.setCaps(&t.own_out.writer, caps) catch |err| return outOfMemory(err);
        if (changed or t.fit_due) try t.fit();
        return changed;
    }

    /// How many rows an inline screen takes from the next `begin`, at most
    /// the terminal's; null for all of them. Not read in `.alt`.
    pub fn setRows(t: *Terminal, rows: ?u16) void {
        t.own_session.setRows(rows);
    }

    /// For the program's own sequences: a title, the clipboard. They go out
    /// in order with the next frame, or with `flush`. The writer collects in
    /// memory, so its `WriteFailed` is a failed allocation. `Layers` and the
    /// frames then take back what they wrote of a command; a program that goes
    /// on after one of its own does the same, by setting `end` to what it was
    /// before the call.
    pub fn writer(t: *Terminal) *Io.Writer {
        return &t.own_out.writer;
    }

    /// Sends what was written. Exactly what the terminal accepted is taken
    /// off, so after an error or a cancellation the rest goes out next time:
    /// no byte is lost and none is sent twice.
    pub fn flush(t: *Terminal, io: Io) WriteError!void {
        aegis.assert.invariant(t.held != .lent, "nothing is sent to a terminal that is lent");
        const w = &t.own_out.writer;
        var sent: usize = 0;
        defer {
            const rest = w.end - sent;
            @memmove(w.buffer[0..rest], w.buffer[sent..w.end]);
            w.end = rest;
        }
        while (sent < w.end) sent += try tty_mod.internal.writeSome(&t.own_tty, io, w.buffer[sent..w.end]);
        render.internal.sent(t.own_session.renderer());
        if (w.buffer.len > kept_output) {
            t.own_out.deinit();
            t.own_out = .init(t.gpa);
            sent = 0;
        }
    }

    /// What the terminal can do, by value, as far as it is known.
    pub fn capabilities(t: *const Terminal) Caps {
        return t.own_session.capabilities();
    }

    /// How big the terminal was at the last `begin`, by value. An inline
    /// screen may have fewer rows.
    pub fn windowSize(t: *const Terminal) Winsize {
        return t.own_session.windowSize();
    }

    /// The pictures: what they are and which of them each frame shows.
    pub fn layers(t: *Terminal) *Layers {
        return t.own_session.layers();
    }

    /// The session underneath, for what has no name here: the probe's
    /// answers, the renderer. Its modes, capabilities and size are this
    /// value's to change.
    pub fn session(t: *Terminal) *Session {
        return &t.own_session;
    }
};

/// The clock the probe is timed on.
fn now(io: Io) Io.Timestamp {
    return .now(io, .awake);
}

/// What writing to memory can fail with, by its name: `WriteFailed` there is
/// a failed allocation. The rest of a session's errors are for a screen drawn
/// and for a session entered twice or not at all, which no call mapped here
/// does.
fn outOfMemory(err: Session.Error) Allocator.Error {
    return switch (err) {
        error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
        error.ControlInText, error.SizeMismatch, error.MeasureMismatch => aegis.assert.never("no screen is drawn here"),
        error.AlreadyEntered => aegis.assert.never("a terminal is entered by open, and by takeBack once lend has left it"),
        error.NotEntered => aegis.assert.never("a terminal is entered but for while it is lent, when only takeBack, leave and close may be called"),
    };
}

/// What drawing into memory can fail with.
fn frameError(err: Renderer.Error) Terminal.FrameError {
    return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        error.ControlInText, error.SizeMismatch, error.MeasureMismatch => |e| e,
        error.AlreadyEntered => aegis.assert.never("drawing does not enter"),
    };
}
