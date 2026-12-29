//! A terminal session as a value: the grid, renderer, size, probe and
//! pictures. The capabilities are the renderer's. The caller owns input,
//! output, time and the loop.
const std = @import("std");
const morse = @import("dependencies.zig").morse;
const aegis = @import("dependencies.zig").aegis;
const screen_mod = @import("screen.zig");
const Screen = screen_mod.Screen;
const render = @import("render.zig");
const Renderer = render.Renderer;
const input_mod = @import("input.zig");
const Input = input_mod.Input;
const Caps = @import("caps.zig").Caps;
const layer_mod = @import("layer.zig");
const Layers = layer_mod.Layers;
const geom = @import("geom.zig");
const winsize = @import("winsize.zig");
const textmod = @import("text.zig");
const Winsize = winsize.Winsize;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Io = std.Io;

/// A probe's wait budget on the caller's clock. No read, clock or queue is
/// owned here. Hand early input to the application, and fold answers into
/// the session before asking for the next wait.
pub const ProbeWait = struct {
    /// Private: when the whole probe gives up.
    end: Span,
    /// Private: how long after the last answer the probe counts as settled.
    quiet: Span,

    /// Time on the caller's clock as aegis carries it: an instant is the
    /// span since the clock's zero, and the probe's sums saturate.
    const Span = aegis.units.Duration(.nanosecond, i96);

    /// A wait from `now` that gives up after `timeout`, and settles once the
    /// device attributes are in and `quiet` passes with nothing more.
    pub fn init(now: Io.Timestamp, timeout: Io.Duration, quiet: Io.Duration) ProbeWait {
        return .{
            .end = sinceZero(now).saturatingAdd(noneBelow(.fromIoDuration(timeout, .exact))),
            .quiet = noneBelow(.fromIoDuration(quiet, .exact)),
        };
    }

    /// The next read's budget, or null once complete, quiet after DA1, or
    /// at the overall deadline. DA1 alone does not end the probe.
    pub fn remaining(wait: ProbeWait, probe: *const Caps.Probe, now: Io.Timestamp) ?Io.Duration {
        const at = sinceZero(now);
        if (at.compare(wait.end) != .lt or probe.settled(now, wait.quiet.toIoDuration())) return null;
        var until = wait.end;
        if (probe.hasAnswered(.device_attributes)) {
            const settles = sinceZero(probe.lastAnswer() orelse now).saturatingAdd(wait.quiet);
            if (settles.compare(until) == .lt) until = settles;
        }
        return noneBelow(until.saturatingSub(at)).toIoDuration();
    }

    fn sinceZero(t: Io.Timestamp) Span {
        return .fromIoDuration(Io.Timestamp.zero.durationTo(t), .exact);
    }

    /// `span`, or none where it is negative.
    fn noneBelow(span: Span) Span {
        return if (span.compare(.fromRaw(0)) == .lt) .fromRaw(0) else span;
    }
};

/// Coordinates component owners, terminal geometry and capability policy.
/// Drain input through `handle`, call `resize` once, paint `screen()`, then
/// `draw`. Neither this value nor any of its writes flushes output.
pub const Session = struct {
    /// Private: the allocator `init` was given.
    gpa: Allocator,
    /// Private: the grid the program paints.
    own_screen: Screen,
    /// Private: the renderer that writes the grid's changes.
    own_renderer: Renderer,
    /// Private: the size the screen and renderer are at.
    ws: Winsize,
    /// Private: learned policy waiting for the renderer to accept its mode commands.
    pending_caps: ?Caps = null,
    /// Private: the questions put to the terminal and the answers so far.
    own_probe: Caps.Probe,
    /// Private: the pictures and what each frame shows of them.
    own_layers: Layers,
    /// Private: last size of a drained batch, applied by `resize` before painting.
    own_pending: ?Winsize = null,
    /// Private: how many rows the program asked an inline screen to take, or
    /// null for all of the terminal's.
    own_rows: ?u16 = null,
    /// Private: an in-band report also confirms a size already seen by a signal.
    resize_report: bool = false,
    /// Private: the most cells a reported size may have.
    own_max_cells: usize = max_cells,

    /// The most cells a terminal may report until `setMaxCells` says
    /// otherwise: 1048576, some forty times a large window's.
    pub const max_cells: usize = 1 << 20;

    /// The grid borrowed for painting. Its storage lives until resize or deinit.
    /// Resize this session through `resize` and `setRows`, so both grids
    /// follow the same size.
    pub fn screen(s: *Session) *Screen {
        return &s.own_screen;
    }

    /// The renderer borrowed for terminal entry. Change modes and
    /// capabilities through `setModes` and `setCaps`, which keep the rest of
    /// the session in step with it.
    /// Keep its address stable while a Tty holds it; the session owns deinit.
    pub fn renderer(s: *Session) *Renderer {
        return &s.own_renderer;
    }

    /// The picture owner borrowed for transmission and frame declarations.
    pub fn layers(s: *Session) *Layers {
        s.own_layers.configureSize(s.ws);
        return &s.own_layers;
    }

    /// Current terminal geometry, by value; reports are applied by resize.
    /// The screen has fewer rows when `setRows` asked for fewer.
    pub fn windowSize(s: *const Session) Winsize {
        return s.ws;
    }

    /// Current capability policy, by value: the renderer's, and there is no
    /// other. Change it through setCaps.
    pub fn capabilities(s: *const Session) Caps {
        return s.own_renderer.capabilities();
    }

    /// Probe progress borrowed read-only; handle folds its answers in.
    pub fn probe(s: *const Session) *const Caps.Probe {
        return &s.own_probe;
    }

    pub const Error = Allocator.Error || Renderer.Error || Renderer.ModesError;

    /// Allocates the screen and renderer at the same size. The probe id
    /// belongs to the caller and must be excluded from its image ids.
    pub fn init(gpa: Allocator, ws: Winsize, questions: morse.Probe) Allocator.Error!Session {
        var grid = try Screen.init(gpa, ws.cells);
        errdefer grid.deinit();
        return .{
            .gpa = gpa,
            .own_layers = .init(gpa),
            .own_screen = grid,
            .own_renderer = try Renderer.init(gpa, ws.cells, .{}),
            .ws = ws,
            .own_probe = .init(questions),
        };
    }

    /// Gives memory back. Leave the terminal first when this value entered
    /// it; freeing memory writes nothing.
    pub fn deinit(s: *Session) void {
        s.own_layers.deinit();
        s.own_renderer.deinit();
        s.own_screen.deinit();
        s.* = undefined;
    }

    /// Applies the caller's capability policy, whole.
    /// What the probe learns later is merged into it field by field (see
    /// `handle`), so an override set here outlives a late answer.
    /// Success supersedes pending learned policy; failure keeps it retryable.
    ///
    /// Where text is measured another way by it, so is what `screen` holds: a
    /// grapheme that takes another width keeps its place if it fits there,
    /// over a blank to its right if it needs one, and becomes a blank if not.
    pub fn setCaps(s: *Session, w: *Writer, caps: Caps) Error!bool {
        const changed = !std.meta.eql(s.capabilities(), caps);
        if (s.own_renderer.entered() != null) try s.endUnfinished(w);
        try s.own_renderer.setCaps(w, caps);
        // A successful explicit policy also supersedes a queued probe change.
        s.pending_caps = null;
        if (!changed) return false;
        if (!std.meta.eql(s.own_screen.measure, caps.measure())) screen_mod.internal.remeasure(&s.own_screen, caps.measure());
        s.own_layers.repaint();
        return true;
    }

    /// Takes a screen and the input modes this terminal has, and sets the
    /// unit `input` reads the mouse in, in the one call.
    ///
    /// A mode the terminal lacks is not asked for: keyboard flags need
    /// `Caps.kitty_keyboard`, and mouse reports in pixels need
    /// `Caps.sgr_pixels` and a known cell size, and are in cells otherwise.
    /// Call `setModes` with the same modes when more is known.
    ///
    /// `input` is null for a program that feeds a `morse.KeyParser` of its
    /// own, which sets `parser.mouse_pixels = session.mousePixels()` after
    /// this call and after `setModes`.
    ///
    /// Raw mode and restoration are the caller's; `Terminal` does both.
    /// A live or partial entry returns `AlreadyEntered` and changes nothing,
    /// the unit included.
    pub fn enter(s: *Session, w: *Writer, input: ?*Input, mode: render.Mode, modes: render.Modes) Error!void {
        if (s.own_renderer.entered() != null) return error.AlreadyEntered;
        try s.endUnfinished(w);
        const had = s.fitted(modes);
        if (input) |in| input_mod.internal.setMousePixels(in, pixelMouse(had));
        try s.own_renderer.enter(w, mode, had);
    }

    /// Changes the input modes, fitted to the terminal as `enter` fits them,
    /// and the unit `input` reads the mouse in. Only what differs is written,
    /// so asking again for the same modes once the terminal has answered
    /// turns on what it turned out to have. When the write fails the same
    /// call again writes what is missing.
    pub fn setModes(s: *Session, w: *Writer, input: ?*Input, modes: render.Modes) Renderer.ModesError!void {
        if (s.own_renderer.entered() == null) return error.NotEntered;
        try s.endUnfinished(w);
        const had = s.fitted(modes);
        if (input) |in| input_mod.internal.setMousePixels(in, pixelMouse(had));
        try s.own_renderer.setModes(w, had);
    }

    /// Whether the terminal was asked for mouse reports in pixels, which are
    /// byte for byte what reports in cells are. False until entered.
    pub fn mousePixels(s: *const Session) bool {
        const now = s.own_renderer.entered() orelse return false;
        return pixelMouse(now.modes);
    }

    /// `modes` without what this terminal lacks. An encoding asked for in
    /// vain would turn off the one that works, so pixels fall back to cells.
    fn fitted(s: *const Session, modes: render.Modes) render.Modes {
        const caps = s.capabilities();
        var had = modes;
        if (!caps.kitty_keyboard) had.keyboard = null;
        if (had.mouse) |*mouse| if (mouse.encoding == .sgr_pixels) {
            const cell = (s.own_pending orelse s.ws).cellSize();
            if (!caps.sgr_pixels or cell == null) mouse.encoding = .sgr;
        };
        return had;
    }

    fn pixelMouse(modes: render.Modes) bool {
        return if (modes.mouse) |mouse| mouse.encoding == .sgr_pixels else false;
    }

    /// How many rows an inline screen takes, at most the terminal's; null for
    /// all of them. The next `resize` applies it. The alternate screen is the
    /// whole terminal, and while it is entered this is not read.
    pub fn setRows(s: *Session, rows: ?u16) void {
        s.own_rows = rows;
    }

    /// The most cells a size reported from now on may have. The session keeps
    /// two grids of 32 bytes a cell, so what the other end of a connection can
    /// make it allocate is 64 bytes times this. A larger size is taken as not
    /// reported: the grids stay as they are. The size `init` is given is the
    /// caller's and is not held to it.
    pub fn setMaxCells(s: *Session, cells: usize) void {
        s.own_max_cells = cells;
    }

    /// Notes a size the terminal reported for the next `resize`. False when
    /// it says there is no grid, which is not to know its size, or has more
    /// cells than the session takes.
    fn takeSize(s: *Session, event: morse.Event) bool {
        if (winsize.saysNoGrid(event)) return false;
        var next = s.own_pending orelse s.ws;
        _ = next.update(event);
        if (next.cells.area() > s.own_max_cells) return false;
        s.own_pending = next;
        s.resize_report = true;
        return true;
    }

    /// The size both grids take on a terminal `terminal` cells big.
    fn gridSize(s: *const Session, terminal: geom.Size) geom.Size {
        const asked = s.own_rows orelse return terminal;
        if (s.own_renderer.entered()) |now| if (now.mode == .alt) return terminal;
        return .{ .cols = terminal.cols, .rows = @min(asked, terminal.rows) };
    }

    /// Ends what a frame or a picture whose write failed may have been cut
    /// in, ahead of any other command: it would be read as more of that.
    fn endUnfinished(s: *Session, w: *Writer) Writer.Error!void {
        try render.internal.endUnfinished(&s.own_renderer, w);
        try layer_mod.internal.endCut(&s.own_layers, w);
    }

    /// Frees pictures and gives the screen back. Raw mode is the caller's.
    pub fn leave(s: *Session, w: *Writer) Error!void {
        try s.endUnfinished(w);
        try s.own_layers.deleteAll(w);
        try s.own_renderer.leave(w);
    }

    /// Folds terminal housekeeping in, returning whether another frame is
    /// due. Size reports are coalesced until `resize`, those of more cells
    /// than `setMaxCells` allows left out, and those of no columns or no
    /// rows, which say that the size is not known; caps and graphics
    /// replies are applied now. Keys, text and application policy stay with
    /// the caller. `now` comes from the caller's clock for the probe.
    /// A probe answer changes only the capabilities it changed in the probe:
    /// every other field of the policy -- whatever the caller set through
    /// `setCaps`, such as `osc8` or a colour guess -- is kept, however late
    /// the answer arrives.
    /// Housekeeping is retained even when capability output fails; the next
    /// event retries that output without replaying the consumed input.
    pub fn handle(s: *Session, w: *Writer, event: morse.Event, now: Io.Timestamp) Error!bool {
        const was = s.own_probe.capabilities();
        s.own_probe.feed(event, now);
        const learned = s.own_probe.capabilities();
        if (!std.meta.eql(was, learned)) s.pending_caps = merged(s.pending_caps orelse s.capabilities(), was, learned);
        // Consume the input before writing: the terminal cannot replay a
        // resize or acknowledgement when capability output needs a retry.
        var redraw = false;
        switch (event) {
            .resize => redraw = s.takeSize(event),
            .reply => |reply| switch (reply) {
                .window_size => |report| {
                    if (report.what == .text_area_cells) {
                        redraw = s.takeSize(event);
                    } else if (s.own_pending) |*next| redraw = next.update(event) or redraw else redraw = s.ws.update(event) or redraw;
                },
                .graphics => |response| {
                    const held = if (response.id) |id| s.own_layers.image(id) != null else false;
                    s.own_layers.ack(response);
                    redraw = held or redraw;
                },
                else => {},
            },
            else => {},
        }
        const policy_changed = if (s.pending_caps) |caps| try s.setCaps(w, caps) else false;
        return policy_changed or redraw;
    }

    /// `policy` with every field the probe changed from `was` to `learned`
    /// taken from `learned`, and every other field left as the policy has it.
    fn merged(policy: Caps, was: Caps, learned: Caps) Caps {
        var next = policy;
        inline for (@typeInfo(Caps).@"struct".field_names) |name| {
            if (!std.meta.eql(@field(was, name), @field(learned, name)))
                @field(next, name) = @field(learned, name);
        }
        return next;
    }

    /// Applies the last size, and the rows `setRows` asked for, once, before
    /// the caller paints. Both grids follow them. An unchanged report with in-band resize enabled repaints:
    /// the signal may have drawn before the terminal's own size changed.
    /// Either report asks for the cell's pixel size again, since a font
    /// change also looks like a resize. Returns whether a repaint is due.
    pub fn resize(s: *Session, w: *Writer) Error!bool {
        const next = s.own_pending orelse s.ws;
        const grid = s.gridSize(next.cells);
        const regrid = !std.meta.eql(s.own_screen.dimensions(), grid) or !std.meta.eql(s.own_renderer.dimensions(), grid);
        if (s.own_pending == null and !regrid) return false;
        const changed = !std.meta.eql(s.ws.cells, next.cells) or !std.meta.eql(s.ws.area, next.area);
        const confirmed = s.resize_report and s.capabilities().in_band_resize;
        if (regrid) {
            // Reserve the renderer first, then let Screen's atomic resize
            // commit. The remaining storage swap cannot fail, so allocation
            // failure cannot split the two grids or invalidate old borrows.
            var prepared: ?Renderer = if (!std.meta.eql(s.own_renderer.dimensions(), grid))
                try render.internal.prepare(s.gpa, grid)
            else
                null;
            defer if (prepared) |*r| r.deinit();
            if (!std.meta.eql(s.own_screen.dimensions(), grid)) try s.own_screen.resize(grid);
            if (prepared) |*r| render.internal.resizePrepared(&s.own_renderer, r);
        }
        if (changed or confirmed or regrid) {
            s.own_renderer.repaint();
            s.own_layers.repaint();
        }
        if (changed or confirmed) try morse.queryWindowSize(w, .cell_pixels);
        s.ws = next;
        s.own_pending = null;
        s.resize_report = false;
        return changed or confirmed or regrid;
    }

    /// Writes one frame, after `resize` and application painting. No flush.
    pub fn draw(s: *Session, w: *Writer) Renderer.Error!Renderer.Stats {
        s.own_layers.configureSize(s.ws);
        return s.own_renderer.draw(w, &s.own_screen, &s.own_layers);
    }
};

const testing = std.testing;
const system = @import("system.zig");
const Tty = @import("tty.zig").Tty;
const Term = @import("term.zig").Term;
const expectScreensEqual = @import("term.zig").expectScreensEqual;
const expect = @import("shakedown").expect;

test "a session coalesces sizes, resizes both grids, and asks for cell pixels again" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 8, .rows = 3 }, .cell = .{ .width = 9, .height = 20 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(try s.handle(&out.writer, .{ .resize = .{ .cols = 10, .rows = 4 } }, ms(0)));
    try testing.expect(try s.handle(&out.writer, .{ .resize = .{ .cols = 12, .rows = 5 } }, ms(1)));
    try expect.equal(@as(u16, 8), s.own_screen.dimensions().cols);
    try expect.equal(@as(usize, 0), out.written().len);
    try testing.expect(try s.resize(&out.writer));
    try expect.equal(s.ws.cells, s.own_screen.dimensions());
    try expect.equal(s.ws.cells, s.own_renderer.dimensions());
    try expect.equal(@as(u16, 12), s.ws.cells.cols);
    try testing.expect(!s.ws.cell.known());
    try testing.expectEqualStrings("\x1b[16t", out.written());
    try testing.expect(!try s.resize(&out.writer));
    out.clearRetainingCapacity();
    try testing.expect(try s.handle(&out.writer, .{ .reply = morse.Reply.parse("\x1b[8;6;14t").? }, ms(2)));
    _ = try s.resize(&out.writer);
    try expect.equal(@as(u16, 14), s.own_screen.dimensions().cols);
    try expect.equal(s.own_screen.dimensions(), s.own_renderer.dimensions());
}

test "a session repaints an unchanged in-band size, including pictures" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 8, .rows = 3 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    s.own_probe.caps.in_band_resize = true;
    s.own_probe.caps.kitty_graphics = true;
    _ = try s.setCaps(&out.writer, s.own_probe.capabilities());
    try s.own_screen.write(0, 0, "x", .{}, .none);
    const layer: layer_mod.Layer = .{ .image = .fromRaw(7), .rect = .{ .cols = 2, .rows = 2 } };
    try s.own_layers.declare(layer);
    _ = try s.draw(&out.writer);
    out.clearRetainingCapacity();
    _ = try s.handle(&out.writer, .{ .resize = .{ .cols = 8, .rows = 3 } }, ms(1));
    try testing.expect(try s.resize(&out.writer));
    try testing.expectEqualStrings("\x1b[16t", out.written());
    try s.own_layers.declare(layer);
    const drawn = try s.draw(&out.writer);
    try expect.equal(@as(u32, 3), drawn.rows);
    try expect.equal(@as(u32, 1), drawn.placements);
}

/// A mouse report, whose unit is not in its bytes.
const mouse_report = "\x1b[<0;36;51M";

/// A terminal nothing is read from: what these tests read is in the input already.
fn unreadable() Tty {
    return .adopt(.{ .handle = system.none, .flags = .{ .nonblocking = false } });
}

/// Whether `in` reads a mouse report in pixels.
fn readsPixels(in: *Input) !bool {
    in.fresh = mouse_report;
    return (try in.next(testing.io, .none)).?.mouse.pixels;
}

test "the mouse unit follows the modes, with an input and without" {
    var tty = unreadable();
    var parser_buffer: [256]u8 = undefined;
    var read_buffer: [1]u8 = undefined;
    var in: Input = try .init(&tty, .{ .parser_buffer = &parser_buffer, .read_buffer = &read_buffer });
    var own_buffer: [256]u8 = undefined;
    var own: morse.KeyParser = .init(&own_buffer);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const cells: render.Modes = .{ .mouse = .{ .motion = .press } };
    const pixels: render.Modes = .{ .mouse = .{ .motion = .drag, .encoding = .sgr_pixels } };
    for ([_]?*Input{ &in, null }) |input| {
        var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 8, .rows = 3 }, .cell = .{ .width = 9, .height = 20 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
        defer s.deinit();
        _ = try s.setCaps(&out.writer, .{ .sgr_pixels = true });
        try testing.expect(!s.mousePixels());
        try s.enter(&out.writer, input, .alt, pixels);
        for ([_]render.Modes{ pixels, cells, pixels, .{} }, 0..) |modes, i| {
            // The first is what was entered with.
            if (i != 0) try s.setModes(&out.writer, input, modes);
            const want = std.meta.eql(modes, pixels);
            try expect.equal(want, s.mousePixels());
            if (input) |given| {
                try expect.equal(want, try readsPixels(given));
            } else {
                own.mouse_pixels = s.mousePixels();
                var events = own.feed(mouse_report);
                try expect.equal(want, events.next().?.mouse.pixels);
            }
        }
        try s.setModes(&out.writer, input, pixels);
        try s.leave(&out.writer);
        try testing.expect(!s.mousePixels());
    }
}

test "a mode the terminal lacks is not asked for, and is once it is learned" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 8, .rows = 3 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const flags = "\x1b[>1u";
    const in_cells = "\x1b[?1006h";
    const in_pixels = "\x1b[?1016h";
    const modes: render.Modes = .{
        .keyboard = .{ .disambiguate_escape_codes = true },
        .mouse = .{ .motion = .drag, .encoding = .sgr_pixels },
    };
    try s.enter(&out.writer, null, .alt, modes);
    try testing.expect(std.mem.find(u8, out.written(), flags) == null);
    try testing.expect(std.mem.find(u8, out.written(), in_pixels) == null);
    try testing.expect(std.mem.find(u8, out.written(), in_cells) != null);
    try testing.expect(!s.mousePixels());

    // The terminal has both, but nobody has said how big a cell is, so a
    // report in pixels could not be placed.
    _ = try s.handle(&out.writer, .{ .reply = morse.Reply.parse("\x1b[?0u").? }, ms(1));
    _ = try s.handle(&out.writer, .{ .reply = morse.Reply.parse("\x1b[?1016;2$y").? }, ms(2));
    out.clearRetainingCapacity();
    try s.setModes(&out.writer, null, modes);
    try testing.expectEqualStrings(flags, out.written());
    try testing.expect(!s.mousePixels());

    _ = try s.handle(&out.writer, .{ .reply = morse.Reply.parse("\x1b[6;20;9t").? }, ms(3));
    out.clearRetainingCapacity();
    try s.setModes(&out.writer, null, modes);
    try testing.expect(std.mem.find(u8, out.written(), in_pixels) != null);
    try testing.expect(s.mousePixels());

    // Nothing more is known, so nothing more is written.
    out.clearRetainingCapacity();
    try s.setModes(&out.writer, null, modes);
    try expect.equal(@as(usize, 0), out.written().len);
}

test "leaving ends a picture that was cut before it frees it" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 4, .rows = 2 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try s.setCaps(&out.writer, .{ .kitty_graphics = true });
    try s.enter(&out.writer, null, .alt, .{});
    var sent: [20]u8 = undefined;
    // Cut as it was sent, and in a frame that placed it.
    var blocked: Writer = .fixed(&sent);
    try expect.failure(error.WriteFailed, s.layers().transmit(&blocked, .fromRaw(7), "pixels", .{ .compress = false }));
    const free = "\x1b\\\x1b_Ga=d,q=2,d=I,i=7\x1b\\";
    out.clearRetainingCapacity();
    try s.leave(&out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), free));

    try s.enter(&out.writer, null, .alt, .{});
    _ = try s.layers().transmit(&out.writer, .fromRaw(7), "pixels", .{ .compress = false });
    try s.layers().declare(.{ .image = .fromRaw(7), .rect = .{ .cols = 1, .rows = 1 } });
    blocked = .fixed(&sent);
    try expect.failure(error.WriteFailed, s.draw(&blocked));
    out.clearRetainingCapacity();
    try s.leave(&out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "\x1b\\"));
}

test "a picture that was cut is ended before the modes change" {
    for (0..3) |after| {
        var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 4, .rows = 2 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
        defer s.deinit();
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var caps = s.capabilities();
        caps.kitty_graphics = true;
        _ = try s.setCaps(&out.writer, caps);
        if (after != 0) try s.enter(&out.writer, null, .alt, .{});
        var sent: [20]u8 = undefined;
        var blocked: Writer = .fixed(&sent);
        try expect.failure(error.WriteFailed, s.layers().transmit(&blocked, .fromRaw(7), "pixels", .{ .compress = false }));
        out.clearRetainingCapacity();
        caps.in_band_resize = true;
        switch (after) {
            0 => try s.enter(&out.writer, null, .alt, .{}),
            1 => try s.setModes(&out.writer, null, .{ .paste = true }),
            else => _ = try s.setCaps(&out.writer, caps),
        }
        const next = ([_][]const u8{ "\x1b[?1049h", "\x1b[?2004h", "\x1b[?2048h" })[after];
        try testing.expect(std.mem.startsWith(u8, out.written(), "\x1b\\"));
        try testing.expect(std.mem.startsWith(u8, out.written()[2..], next));
    }
}

test "a second session entry leaves the mouse unit as it was" {
    for ([_]bool{ false, true }) |partial| {
        var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 4, .rows = 2 }, .cell = .{ .width = 9, .height = 20 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
        defer s.deinit();
        var tty = unreadable();
        var parser_buffer: [256]u8 = undefined;
        var read_buffer: [1]u8 = undefined;
        var in: Input = try .init(&tty, .{ .parser_buffer = &parser_buffer, .read_buffer = &read_buffer });
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        _ = try s.setCaps(&out.writer, .{ .sgr_pixels = true });
        const modes: render.Modes = .{ .mouse = .{ .motion = .drag, .encoding = .sgr_pixels }, .paste = true };
        if (partial) {
            var refused: Writer = .fixed(&.{});
            try expect.failure(error.WriteFailed, s.enter(&refused, &in, .alt, modes));
        } else try s.enter(&out.writer, &in, .alt, modes);
        out.clearRetainingCapacity();
        try expect.failure(error.AlreadyEntered, s.enter(&out.writer, &in, .alt, .{}));
        try expect.equal(@as(usize, 0), out.written().len);
        try testing.expect(s.mousePixels());
        try testing.expect(try readsPixels(&in));
        try s.leave(&out.writer);
        try testing.expect(std.mem.find(u8, out.written(), "\x1b[?1016l") != null);
        try testing.expect(std.mem.find(u8, out.written(), "\x1b[?2004l") != null);
    }
}

test "capabilities change without entering again" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 8, .rows = 3 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try s.enter(&out.writer, null, .alt, .{});
    out.clearRetainingCapacity();
    try testing.expect(try s.handle(&out.writer, .{ .reply = morse.Reply.parse("\x1b[?2048;2$y").? }, ms(0)));
    try testing.expectEqualStrings("\x1b[?2048h", out.written());
    try testing.expect(s.own_renderer.entered().?.in_band_resize);
    try s.leave(&out.writer);
}

test "an inline screen takes the rows asked for at the next resize, and never more than the terminal has" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 8, .rows = 6 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    s.setRows(2);
    try expect.equal(@as(u16, 6), s.screen().dimensions().rows);
    try testing.expect(try s.resize(&out.writer));
    try expect.equal(geom.Size{ .cols = 8, .rows = 2 }, s.screen().dimensions());
    try expect.equal(geom.Size{ .cols = 8, .rows = 2 }, s.renderer().dimensions());
    try expect.equal(geom.Size{ .cols = 8, .rows = 6 }, s.windowSize().cells);
    // The terminal did not change, so it is asked nothing.
    try expect.equal(@as(usize, 0), out.written().len);
    try testing.expect(!try s.resize(&out.writer));

    try s.enter(&out.writer, null, .@"inline", .{});
    _ = try s.draw(&out.writer);
    for ([_]struct { asked: ?u16, rows: u16 }{
        .{ .asked = 4, .rows = 4 },
        .{ .asked = 9, .rows = 6 },
        .{ .asked = 3, .rows = 3 },
        .{ .asked = null, .rows = 6 },
        .{ .asked = 2, .rows = 2 },
    }) |case| {
        s.setRows(case.asked);
        try testing.expect(try s.resize(&out.writer));
        try expect.equal(case.rows, s.screen().dimensions().rows);
        _ = try s.draw(&out.writer);
    }

    // A terminal that shrinks below them takes the screen with it, and the
    // rows asked for come back with its own.
    for ([_][2]u16{ .{ 1, 1 }, .{ 5, 2 } }) |case| {
        _ = try s.handle(&out.writer, .{ .resize = .{ .cols = 8, .rows = case[0] } }, ms(1));
        try testing.expect(try s.resize(&out.writer));
        try expect.equal(case[1], s.screen().dimensions().rows);
        try expect.equal(case[1], s.renderer().dimensions().rows);
        _ = try s.draw(&out.writer);
    }
    try s.leave(&out.writer);

    // The alternate screen is the whole terminal.
    try s.enter(&out.writer, null, .alt, .{});
    try testing.expect(try s.resize(&out.writer));
    try expect.equal(@as(u16, 5), s.screen().dimensions().rows);
}

test "the probe wait keeps DA1 quiet time and the overall deadline on caller time" {
    var probe: Caps.Probe = .init(.{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    const wait = ProbeWait.init(ms(1000), .fromMilliseconds(500), .fromMilliseconds(50));
    try expect.equal(@as(?std.Io.Duration, .fromMilliseconds(500)), wait.remaining(&probe, ms(1000)));
    probe.feed(.{ .reply = morse.Reply.parse("\x1b[?62c").? }, ms(1010));
    try expect.equal(@as(?std.Io.Duration, .fromMilliseconds(40)), wait.remaining(&probe, ms(1020)));
    probe.feed(.{ .reply = morse.Reply.parse("\x1b[?2048;2$y").? }, ms(1040));
    try expect.equal(@as(?std.Io.Duration, .fromMilliseconds(40)), wait.remaining(&probe, ms(1050)));
    try expect.equal(@as(?std.Io.Duration, null), wait.remaining(&probe, ms(1090)));
    probe.answered = .empty;
    try expect.equal(@as(?std.Io.Duration, null), wait.remaining(&probe, ms(1500)));
    probe.answered = .full;
    try expect.equal(@as(?std.Io.Duration, null), wait.remaining(&probe, ms(1000)));
}

/// Tests only. Every allocation-failure check runs over it: each growth is then an
/// allocation in every run, so the count of allocations to fail repeats.
const NoResize = @import("shakedown").alloc.NoResize;

test "a report of no columns or no rows leaves the size as it was" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 8, .rows = 3 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var sink: Writer.Discarding = .init(&.{});
    // With in-band reports on, a report of the size it has asks for a repaint;
    // one that says nothing does not.
    _ = try s.setCaps(&sink.writer, .{ .in_band_resize = true });
    for ([_]morse.Event{
        .{ .resize = .{ .cols = 0, .rows = 0 } },
        .{ .resize = .{ .cols = 0, .rows = 3 } },
        .{ .resize = .{ .cols = 8, .rows = 0, .xpixels = 80, .ypixels = 60 } },
        .{ .reply = morse.Reply.parse("\x1b[8;0;0t").? },
    }) |event| {
        try testing.expect(!try s.handle(&sink.writer, event, ms(0)));
        try testing.expect(!try s.resize(&sink.writer));
        try expect.equal(@as(geom.Size, .{ .cols = 8, .rows = 3 }), s.screen().dimensions());
    }
    // Nor does it lose the size that came before it.
    try testing.expect(try s.handle(&sink.writer, .{ .resize = .{ .cols = 10, .rows = 2 } }, ms(0)));
    try testing.expect(!try s.handle(&sink.writer, .{ .resize = .{ .cols = 0, .rows = 0 } }, ms(0)));
    try testing.expect(try s.resize(&sink.writer));
    try expect.equal(@as(geom.Size, .{ .cols = 10, .rows = 2 }), s.windowSize().cells);
}

test "a reported size with more cells than the session takes changes nothing" {
    // An allocator with room for the renderer's cache and the sizes taken,
    // and for no other.
    const room = try testing.allocator.alloc(u8, @sizeOf(render.StyleSequenceCache) + 64 * 1024);
    defer testing.allocator.free(room);
    var fixed: std.heap.FixedBufferAllocator = .init(room);
    var s = try Session.init(fixed.allocator(), .{ .cells = .{ .cols = 8, .rows = 3 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var sink: Writer.Discarding = .init(&.{});
    const most = std.math.maxInt(u16);
    for ([_]morse.Event{
        .{ .resize = .{ .cols = most, .rows = most } },
        .{ .resize = .{ .cols = std.math.maxInt(u32), .rows = 17 } },
        .{ .reply = morse.Reply.parse("\x1b[8;65535;65535t").? },
    }) |event| {
        try testing.expect(!try s.handle(&sink.writer, event, ms(0)));
        try testing.expect(!try s.resize(&sink.writer));
        try expect.equal(@as(geom.Size, .{ .cols = 8, .rows = 3 }), s.screen().dimensions());
    }
    // One size too many does not lose the one before it.
    s.setMaxCells(20);
    try testing.expect(try s.handle(&sink.writer, .{ .resize = .{ .cols = 10, .rows = 2 } }, ms(0)));
    try testing.expect(!try s.handle(&sink.writer, .{ .resize = .{ .cols = 7, .rows = 3 } }, ms(0)));
    try testing.expect(try s.resize(&sink.writer));
    try expect.equal(@as(geom.Size, .{ .cols = 10, .rows = 2 }), s.screen().dimensions());
    try expect.equal(s.windowSize().cells, s.screen().dimensions());
}

test "a failed session resize keeps both grids and their borrowed content together" {
    var no_resize: NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn run(gpa: Allocator) !void {
            var s = try Session.init(gpa, .{ .cells = .{ .cols = 4, .rows = 1 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
            defer s.deinit();
            var sink: Writer.Discarding = .init(&.{});
            try testing.expect(try s.setCaps(&sink.writer, .{ .width_method = .unicode }));
            const link = try s.own_screen.link("https://kept.invalid", "id=kept");
            try s.own_screen.write(0, 0, "a\u{301}\u{302}\u{303}", .{}, link);
            _ = try s.draw(&sink.writer);
            _ = try s.handle(&sink.writer, .{ .resize = .{ .cols = 5, .rows = 2 } }, ms(0));
            const size = s.own_screen.dimensions();
            const generation = s.own_screen.pool_generation;
            const cells = s.own_screen.own_cells;
            const prev = s.own_renderer.prev;
            const borrowed = s.own_screen.textAt(0, 0);
            const pending = s.own_pending;
            _ = s.resize(&sink.writer) catch |err| {
                try expect.equal(size, s.own_screen.dimensions());
                try expect.equal(size, s.own_renderer.dimensions());
                try expect.equal(size, s.ws.cells);
                try expect.equal(generation, s.own_screen.pool_generation);
                try testing.expect(s.own_screen.own_cells.ptr == cells.ptr);
                try testing.expect(s.own_renderer.prev.ptr == prev.ptr);
                try testing.expect(s.own_screen.textAt(0, 0).ptr == borrowed.ptr);
                try testing.expectEqualStrings("a\u{301}\u{302}\u{303}", borrowed);
                try expect.equal(pending, s.own_pending);
                return err;
            };
            try expect.equal(s.own_screen.dimensions(), s.own_renderer.dimensions());
            try expect.equal(s.ws.cells, s.own_screen.dimensions());
            try testing.expectEqualStrings("https://kept.invalid", s.own_screen.target(s.own_screen.readCell(0, 0).?.link).?.uri);
            _ = try s.draw(&sink.writer);
        }
    }.run, .{});
}

test "session allocation and coordinated state stay behind their owner" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 3, .rows = 2 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    try expect.equal(s.windowSize().cells, s.screen().dimensions());
    try expect.equal(s.screen().dimensions(), s.renderer().dimensions());
    var policy = s.capabilities();
    policy.osc8 = true;
    try testing.expect(!s.capabilities().osc8);
    var bytes: [1024]u8 = undefined;
    var out: Writer = .fixed(&bytes);
    _ = try s.setCaps(&out, policy);
    try testing.expect(s.capabilities().osc8);
    try expect.equal(@as(usize, 0), s.layers().images().len);
    try s.probe().write(&out);
}

test "a session retries learned capabilities after failed output" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 2, .rows = 1 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var bytes: [1024]u8 = undefined;
    var out: Writer = .fixed(&bytes);
    try s.renderer().enter(&out, .alt, .{});
    var refused: Writer = .fixed(&.{});
    const answer: morse.Event = .{ .reply = .{ .mode = .{ .mode = morse.inBandResize.number, .state = .reset } } };
    try expect.failure(error.WriteFailed, s.handle(&refused, answer, ms(10)));
    try testing.expect(s.probe().capabilities().in_band_resize);
    try testing.expect(!s.capabilities().in_band_resize);
    out.end = 0;
    try testing.expect(try s.handle(&out, .{ .key = .{ .key = .escape } }, ms(11)));
    try testing.expect(s.capabilities().in_band_resize);
    try testing.expectEqualStrings("\x1b[?2048h", out.buffered());
    var policy = s.capabilities();
    policy.osc8 = true;
    _ = try s.setCaps(&out, policy);
    out.end = 0;
    try testing.expect(!try s.handle(&out, .{ .key = .{ .key = .escape } }, ms(12)));
    try testing.expect(s.capabilities().osc8);
    try expect.equal(@as(usize, 0), out.buffered().len);
}

test "session housekeeping survives failed capability output" {
    const events = [_]morse.Event{
        .{ .resize = .{ .cols = 4, .rows = 3, .xpixels = 40, .ypixels = 60 } },
        .{ .reply = .{ .window_size = .{ .what = .text_area_cells, .width = 4, .height = 3 } } },
        .{ .reply = .{ .window_size = .{ .what = .text_area_pixels, .width = 40, .height = 60 } } },
        .{ .reply = .{ .window_size = .{ .what = .cell_pixels, .width = 10, .height = 20 } } },
        .{ .reply = .{ .graphics = .{ .id = .fromRaw(2), .message = "OK" } } },
    };
    for (events) |event| {
        var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 2, .rows = 1 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
        defer s.deinit();
        var bytes: [4096]u8 = undefined;
        var out: Writer = .fixed(&bytes);
        try s.renderer().enter(&out, .alt, .{});
        _ = try s.layers().transmit(&out, .fromRaw(2), &.{ 0, 0, 0, 255 }, .{ .width = .fromRaw(1), .height = .fromRaw(1), .answer = true });
        var refused: Writer = .fixed(&.{});
        const answer: morse.Event = .{ .reply = .{ .mode = .{ .mode = morse.inBandResize.number, .state = .reset } } };
        try expect.failure(error.WriteFailed, s.handle(&refused, answer, ms(10)));
        try expect.failure(error.WriteFailed, s.handle(&refused, event, ms(11)));

        // Output recovers on another event; the consumed input is not replayed.
        out.end = 0;
        try testing.expect(try s.handle(&out, .{ .key = .{ .key = .escape } }, ms(12)));
        _ = try s.resize(&out);
        switch (event) {
            .resize => {
                try expect.equal(@as(u16, 4), s.screen().dimensions().cols);
                try expect.equal(@as(u16, 3), s.renderer().dimensions().rows);
                try expect.equal(winsize.Pixels{ .width = 40, .height = 60 }, s.windowSize().area);
            },
            .reply => |reply| switch (reply) {
                .window_size => |report| switch (report.what) {
                    .text_area_cells => try expect.equal(@as(u16, 4), s.screen().dimensions().cols),
                    .text_area_pixels => try expect.equal(winsize.Pixels{ .width = 40, .height = 60 }, s.windowSize().area),
                    .cell_pixels => try expect.equal(winsize.Pixels{ .width = 10, .height = 20 }, s.windowSize().cell),
                    else => unreachable,
                },
                .graphics => try expect.equal(layer_mod.Image.State.ready, s.layers().image(.fromRaw(2)).?.state()),
                else => unreachable,
            },
            else => unreachable,
        }
    }
}

test "session policy can cancel pending learned capabilities at the current value" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 2, .rows = 1 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var bytes: [1024]u8 = undefined;
    var out: Writer = .fixed(&bytes);
    try s.renderer().enter(&out, .alt, .{});
    var refused: Writer = .fixed(&.{});
    const answer: morse.Event = .{ .reply = .{ .mode = .{ .mode = morse.inBandResize.number, .state = .reset } } };
    try expect.failure(error.WriteFailed, s.handle(&refused, answer, ms(10)));
    out.end = 0;
    try testing.expect(!try s.setCaps(&out, s.capabilities()));
    try testing.expectEqualStrings("\x1b[?2048l", out.buffered());
    out.end = 0;
    try testing.expect(!try s.handle(&out, .{ .key = .{ .key = .escape } }, ms(11)));
    try testing.expect(!s.capabilities().in_band_resize);
    try expect.equal(@as(usize, 0), out.buffered().len);
}

test "a late probe answer keeps the caller's capability overrides" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 2, .rows = 1 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var bytes: [1024]u8 = undefined;
    var out: Writer = .fixed(&bytes);
    var policy = s.capabilities();
    policy.osc8 = true;
    policy.truecolor = true;
    policy.rep = true;
    _ = try s.setCaps(&out, policy);
    const answer: morse.Event = .{ .reply = morse.Reply.parse("\x1b[?2026;1$y").? };
    try testing.expect(try s.handle(&out, answer, ms(5)));
    const caps = s.capabilities();
    try testing.expect(caps.sync);
    try testing.expect(caps.osc8);
    try testing.expect(caps.truecolor);
    try testing.expect(caps.rep);
    // The same answer again changes nothing the probe knows, so the
    // caller's later choice stands; a new answer changes only its field.
    policy = s.capabilities();
    policy.sync = false;
    _ = try s.setCaps(&out, policy);
    try testing.expect(!try s.handle(&out, answer, ms(6)));
    try testing.expect(!s.capabilities().sync);
    try testing.expect(try s.handle(&out, .{ .reply = morse.Reply.parse("\x1b[?2048;2$y").? }, ms(7)));
    try testing.expect(s.capabilities().in_band_resize);
    try testing.expect(!s.capabilities().sync);
    try testing.expect(s.capabilities().osc8);
}

test "learning mode 2027 keeps the program's ambiguous width" {
    var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 4, .rows = 1 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
    defer s.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var policy = s.capabilities();
    policy.ambiguous = .wide;
    try testing.expect(try s.setCaps(&out.writer, policy));
    try expect.equal(textmod.Measure{ .ambiguous = .wide }, s.screen().measure);
    try testing.expect(try s.handle(&out.writer, .{ .reply = morse.Reply.parse("\x1b[?2027;2$y").? }, ms(5)));
    const learned: textmod.Measure = .{ .method = .unicode, .ambiguous = .wide };
    try expect.equal(learned, s.capabilities().measure());
    try expect.equal(learned, s.screen().measure);
    // The next frame is measured that way: the line takes two columns.
    try s.screen().write(0, 0, "\u{2502}", .{}, .none);
    try s.screen().write(2, 0, "a", .{}, .none);
    out.clearRetainingCapacity();
    _ = try s.draw(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "\u{2502}a") != null);
}

test "what was painted before the terminal's measure was known is measured again" {
    const Case = struct { glyph: []const u8, learned: ?[]const u8, ambiguous: textmod.Ambiguous = .narrow, beside: []const u8, row: []const u8 };
    const sign = "\u{26a0}\u{fe0f}";
    for ([_]Case{
        // No room beside it: the sign goes, and the letters stay in place.
        .{ .glyph = sign, .learned = "\x1b[?2027;2$y", .beside = "ok", .row = " ok     " },
        .{ .glyph = sign, .learned = "\x1b[?2027;2$y", .beside = " k", .row = sign ++ "k     " },
        .{ .glyph = "\u{2502}", .learned = null, .ambiguous = .wide, .beside = "ok", .row = " ok     " },
        .{ .glyph = "\u{2502}", .learned = null, .ambiguous = .wide, .beside = " k", .row = "\u{2502}k     " },
    }) |case| {
        var s = try Session.init(testing.allocator, .{ .cells = .{ .cols = 8, .rows = 1 } }, .{ .graphics_id = try morse.graphics.QueryImageId.fromRaw(1) });
        defer s.deinit();
        var term: Term = try .init(testing.allocator, .{ .cols = 8, .rows = 1 });
        defer term.deinit();
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try s.screen().write(0, 0, case.glyph, .{}, .none);
        for (case.beside, 1..) |*byte, col| try s.screen().write(@intCast(col), 0, byte[0..1], .{}, .none);
        _ = try s.draw(&out.writer);
        try term.feed(out.written());
        out.clearRetainingCapacity();

        if (case.learned) |reply| {
            try testing.expect(try s.handle(&out.writer, .{ .reply = morse.Reply.parse(reply).? }, ms(5)));
        } else {
            var caps = s.capabilities();
            caps.ambiguous = case.ambiguous;
            try testing.expect(try s.setCaps(&out.writer, caps));
        }
        term.setMeasure(s.capabilities().measure());
        _ = try s.draw(&out.writer);
        try term.feed(out.written());
        try expectScreensEqual(s.screen(), term.screen());
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(testing.allocator);
        for (0..8) |col| {
            if (!s.screen().readCell(@intCast(col), 0).?.isTail()) try row.appendSlice(testing.allocator, s.screen().textAt(@intCast(col), 0));
        }
        try testing.expectEqualStrings(case.row, row.items);
    }
}

test "a session is small enough to return and hold by value" {
    try testing.expect(@sizeOf(Session) < 4096);
}

/// A test's clock reading, in milliseconds.
fn ms(n: i64) std.Io.Timestamp {
    return std.Io.Timestamp.zero.addDuration(aegis.units.Duration(.millisecond, i64).fromRaw(n).toIoDuration());
}
