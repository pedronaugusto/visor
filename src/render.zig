//! The diff: two grids in, the fewest bytes that move the terminal from one
//! to the other out.
//!
//! The renderer holds the only state the render pass keeps — the frame the
//! terminal was last shown, and the style, link and cursor it was left in.
//! It also holds the only copy of the capabilities a frame is drawn for.
//! `draw` is a function of that state and the screen, to bytes on a
//! `*std.Io.Writer`. It allocates nothing, flushes nothing, and can be
//! asserted on without a terminal, which is the whole reason the bytes and
//! the grid are two packages.
//!
//! Three rules run the emit path, and each of them is a measurement rather
//! than a preference. Changed cells go out as **runs**, one cursor move and
//! one style pen apiece, because a move per cell costs more than repainting
//! the screen. A row whose diff would cost more than writing it whole is
//! written whole, and both are priced exactly rather than guessed at. And a
//! row holding a grapheme the terminal might measure differently is never
//! diffed at all.
//!
//! Every sequence written here comes from `morse`. There is no string
//! literal of escape bytes in this file, and a reviewer can check that with
//! `grep`.
//!
//! The writer belongs to the caller. Between frames, one-off sequences
//! must not paint, move the cursor, change SGR or a link, or change tracked
//! modes. `untrustCursor` makes a cursor move safe; painting or changing
//! SGR or a link also needs `repaint`. Use `setModes` and `setCaps` for
//! tracked modes so `leave` can undo them. `draw` never flushes.
//!
//! What this file will never hold: a widget, a layout, an event, a thread, a
//! timeout, a flush of the caller's writer, or an allocation on the frame
//! path.

const builtin = @import("builtin");
const std = @import("std");
const morse = @import("dependencies.zig").morse;

const cellmod = @import("cell.zig");
const geom = @import("geom.zig");
const moved_rows_mod = @import("render/moved_rows.zig");
const moved_rows = moved_rows_mod.Rows(@This());
const Layer = @import("layer.zig").Layer;
const Layers = @import("layer.zig").Layers;
const layer_internal = @import("layer.zig").internal;
const textmod = @import("text.zig");
const Caps = @import("caps.zig").Caps;
const Profile = morse.Color.Profile;
const Screen = @import("screen.zig").Screen;
const stored = @import("screen.zig").internal;

const Allocator = std.mem.Allocator;
const Cell = cellmod.internal.StoredCell;
const Link = @TypeOf(@as(Cell, .{}).link);
const Point = geom.Point;
const Size = geom.Size;
pub const Style = cellmod.Style;
const Writer = std.Io.Writer;

/// Where a program's screen goes on the way in.
pub const Mode = enum {
    /// The alternate screen: the whole terminal, and the user's scrollback
    /// untouched underneath.
    alt,
    /// The main screen, at the cursor. The screen's rows are taken from the
    /// row the cursor is on, the terminal scrolling to make room for the
    /// ones that do not fit, and on the way out the last frame is left
    /// showing with the cursor on the row below it. Growing takes more rows
    /// the same way; shrinking gives them back blank.
    ///
    /// No row of the terminal is known by number here, so every move is
    /// relative: to the cursor, or to an origin saved with `DECSC` at the
    /// first row and restored when the cursor is not trusted. Scroll
    /// detection is off, because a scrolling region is an absolute thing.
    /// After the terminal itself is resized the origin is wherever the
    /// terminal put the saved cursor, which is the most anything can know
    /// without asking.
    @"inline",
};

/// The input a program asks the terminal for, beside the screen it takes.
///
/// Every field is off by default, and whatever `enter` turns on `leave` turns
/// off again, and nothing else: a mode the program never asked for is left as
/// the terminal had it.
pub const Modes = struct {
    /// Keys in the kitty protocol, with these flags. Pushed onto the
    /// terminal's keyboard stack on the way in and popped on the way out, so
    /// the flags the shell had come back. The stack is per screen, which is
    /// why the push comes after the switch to the alternate screen and the
    /// pop before the switch back.
    keyboard: ?morse.KittyFlags = null,
    /// Which mouse reports to send, or null for none: one motion and one
    /// encoding, as the terminal keeps them. `enter` puts the terminal's
    /// mouse in exactly this state, whatever was on before, and the way out
    /// turns this motion and this encoding off.
    mouse: ?morse.Mouse = null,
    /// Focus in and out reports, mode 1004.
    focus: bool = false,
    /// Pasted text bracketed, mode 2004, so it can be told from typing.
    paste: bool = false,
    /// Unprompted reports when the palette turns light or dark, mode 2031.
    color_scheme: bool = false,
};

/// Turns off the mouse `m` put on: its motion and its encoding. On a
/// terminal that keeps each as one setting, either `l` resets the whole
/// setting; on one that keeps a flag per mode, these are the only two flags
/// `morse.mouse` left on. Either way the mouse is off and nothing else was
/// touched.
fn mouseOff(w: *Writer, m: morse.Mouse) Writer.Error!void {
    try morse.setMode(w, m.motion.number(), false);
    try morse.setMode(w, m.encoding.number(), false);
}

/// The modes a command may have turned on and the shapes it may have set,
/// which the way out turns off and resets, kept apart from the configuration
/// requested and only by `Renderer`: its fields are internal. An off command
/// clears its obligation only after the writer accepts it. Keyboard pops
/// must never be repeated after success; DEC mode resets are idempotent.
pub const ModeCleanup = struct {
    keyboard: bool = false,
    motion: std.enums.EnumSet(morse.Mouse.Motion) = .{},
    encoding: std.enums.EnumSet(morse.Mouse.Encoding) = .{},
    focus: bool = false,
    paste: bool = false,
    color_scheme: bool = false,
    in_band_resize: bool = false,
    unicode_core: bool = false,
    sixel_cursor_right: bool = false,
    cursor_shape: bool = false,
    pointer_shape: bool = false,

    fn init(caps: Caps, modes: Modes) ModeCleanup {
        var held: ModeCleanup = .{
            .keyboard = modes.keyboard != null,
            .focus = modes.focus,
            .paste = modes.paste,
            .color_scheme = modes.color_scheme,
            .in_band_resize = caps.in_band_resize,
            .unicode_core = caps.width_method == .unicode,
            .sixel_cursor_right = caps.pictures() == .sixel and caps.sixel_cursor_right,
        };
        if (modes.mouse) |m| {
            held.motion.insert(m.motion);
            held.encoding.insert(m.encoding);
        }
        return held;
    }

    /// Everything `other` holds, held here too.
    fn add(held: *ModeCleanup, other: ModeCleanup) void {
        inline for (@typeInfo(ModeCleanup).@"struct".field_names) |name| {
            const field = &@field(held, name);
            if (@TypeOf(field.*) == bool) field.* = field.* or @field(other, name) else field.setUnion(@field(other, name));
        }
    }

    fn set(w: *Writer, held: *bool, number: u16, on: bool) Writer.Error!void {
        if (on) held.* = true;
        try morse.setMode(w, number, on);
        held.* = on;
    }

    fn mouseChange(held: *ModeCleanup, w: *Writer, was: ?morse.Mouse, now: ?morse.Mouse) Writer.Error!void {
        if (was == null) {
            if (now) |m| {
                held.motion.insert(m.motion);
                held.encoding.insert(m.encoding);
                try morse.mouse(w, m);
                held.motion = .{};
                held.encoding = .{};
                held.motion.insert(m.motion);
                held.encoding.insert(m.encoding);
                return;
            }
        }
        var motions = held.motion.iterator();
        while (motions.next()) |motion| {
            if (now != null and now.?.motion == motion) continue;
            try morse.setMode(w, motion.number(), false);
            held.motion.remove(motion);
        }
        if (now) |m| {
            if (was == null or was.?.motion != m.motion or std.meta.eql(was, now)) {
                held.motion.insert(m.motion);
                try morse.setMode(w, m.motion.number(), true);
            }
        }
        var encodings = held.encoding.iterator();
        while (encodings.next()) |encoding| {
            if (now != null and now.?.encoding == encoding) continue;
            try morse.setMode(w, encoding.number(), false);
            held.encoding.remove(encoding);
        }
        if (now) |m| {
            if (was == null or was.?.encoding != m.encoding or std.meta.eql(was, now)) {
                held.encoding.insert(m.encoding);
                try morse.setMode(w, m.encoding.number(), true);
            }
        }
    }
};

/// The mode commands the writer accepted, kept only by `Renderer`: its fields
/// are internal. The configuration requested lives in `Entered`. Uncertain
/// commands are retried even if the next request returns to the old value.
/// Mouse and DEC resets can repeat; keyboard stack commands advance their
/// accepted state before later commands are attempted.
pub const ModeWrites = struct {
    modes: Modes = .{},
    in_band_resize: bool = false,
    unicode_core: bool = false,
    sixel_cursor_right: bool = false,
    uncertain: std.EnumSet(Command) = .empty,

    const Command = enum { keyboard, mouse, focus, paste, color_scheme, in_band_resize, unicode_core, sixel_cursor_right };
};

/// What the previous frame holds where the renderer does not know what the
/// terminal shows: a cell with no grapheme at all, which no write puts on a
/// screen. No row of a screen is ever equal to it or blank beside it, so a
/// row of it is always written whole, blanks erased rather than skipped.
const unknown: Cell = .{ .text = .{ .buf = @splat(0), .len = 0 }, .style = .{}, .link = .none, .shape = .{} };

/// The frame size at or below which the synchronised-output bracket is not
/// worth its sixteen bytes.
///
/// A frame small enough for the terminal to take in one read does not tear,
/// and the bracket costs more than the frame saves. What decides "one read"
/// is the pseudo-terminal between the program and the terminal, not either
/// end's buffer: macOS hands the terminal a program's write 1024 bytes at a
/// time, however large the write, so a frame past that arrives in pieces a
/// terminal can draw between.
pub const sync_gate = 1024;

/// The last frame, and the style, link and cursor the terminal is currently
/// in.
pub const Renderer = struct {
    /// Anything `draw`, `enter` or `leave` can fail with.
    pub const Error = morse.TextError || error{
        /// The screen is not the size the renderer was made or resized to.
        SizeMismatch,
        /// The screen measures text otherwise than the capabilities it is
        /// drawn for: set `Screen.measure` to `Caps.measure`.
        MeasureMismatch,
        /// Entry is still live, including after a partial write; leave it first.
        AlreadyEntered,
    };

    // Fields documented Private: belong to the owner; use methods for terminal state.
    /// Requested terminal configuration, including a partial entry or change.
    /// A copy: changing it cannot change output or cleanup obligations.
    pub fn entered(owner: *const Renderer) ?Entered {
        return owner.own_entered;
    }

    /// What every frame is drawn for, by value: what `init` was given, or
    /// the last `setCaps` that succeeded. Entering and leaving do not change it.
    pub fn capabilities(r: *const Renderer) Caps {
        return r.caps;
    }

    /// The current grid dimensions, copied rather than borrowed storage.
    pub fn dimensions(owner: *const Renderer) Size {
        return owner.size;
    }

    /// Private: the allocator `init` was given.
    gpa: Allocator,
    /// Private: the size both the previous frame and the screen must be.
    size: Size,
    /// Private: what the terminal can do, and the only copy a frame is drawn
    /// for. The default is only in the storage `resize` prepares, which
    /// never draws.
    caps: Caps = .{},
    /// Private: what the terminal was last shown.
    prev: []Cell,
    /// Private: the pool generation whose identities the previous frame records.
    pool_generation: ?cellmod.PoolGeneration = null,
    /// Private: rows the renderer has its own reason to write whole.
    force: []bool,
    /// Private: rows of `prev` a cell diff cannot safely cross: they hold a wide
    /// grapheme, or one the terminal might measure otherwise. This follows
    /// scrolling content and is cleared when the row becomes safe again.
    untrusted: []bool,
    /// Private: A hash of each row of `prev` and of the screen, for finding a frame
    /// whose rows moved.
    hashes: []u64,
    /// Private: the renderer's own write buffer. A frame that fits in it is written
    /// to the caller in one go, which is what lets the synchronised-output
    /// bracket be decided after the frame's size is known.
    buf: []u8,
    /// Private: SGR spellings already constructed for style pairs this renderer has
    /// seen. A collision only rebuilds one spelling. On the heap, taken by
    /// `init` with the rest: it is most of what a renderer weighs, and the
    /// value is returned and moved. Null only in the storage `resize`
    /// prepares, which never draws and hands over everything but this.
    style_sequences: ?*StyleSequenceCache = null,

    /// Private: the style the terminal is in.
    style: Style = .{},
    /// Private: the link the terminal has open.
    link: Link = .none,
    /// Private: whether a link was begun since the terminal was last known to
    /// have everything written, so that a cut may have left it open whatever
    /// the capabilities say of links by then (`endCut`).
    linked: bool = false,
    /// Private: where the terminal's cursor is, or null when the renderer does not
    /// know — after a scroll, after a repaint, after a row whose width the
    /// terminal may have disagreed about, and after a write into the last
    /// column, where a terminal holds a wrap pending.
    own_cursor: ?Point = null,
    /// Private: whether the terminal is showing its cursor, or null when unknown.
    shown: ?bool = null,
    /// Private: the shape the terminal is drawing its cursor as, or null when
    /// unknown.
    shape: ?morse.CursorShape = null,
    /// Private: the shape the terminal is drawing the mouse pointer as, null
    /// for the user's own, or `.unknown`.
    pointer: PointerState = .{ .known = null },
    /// Private: what the last frame's colours were fitted to.
    colors: ?ColorFit = null,
    /// Private: whether the next draw writes every cell.
    repaint_all: bool = false,
    /// Private: the session configuration requested, including a partially written change.
    own_entered: ?Entered = null,
    /// Private: the modes a command may have turned on, which the way out turns off.
    cleanup: ModeCleanup = .{},
    /// Private: what `cleanup` held before commands that may still wait in
    /// the caller's memory, for the way back of a terminal that never gets
    /// them (`internal.hold`).
    unsent: ModeCleanup = .{},
    /// Private: the mode commands the writer accepted.
    own_written: ModeWrites = .{},
    /// Private: whether the terminal may have got a part of a frame, or of
    /// the way out, that ended anywhere, in a control string too (`endCut`).
    cut: bool = false,
    /// Private: whether the last frame turned mode 2027 off around a cluster
    /// (`writeByCodepoint`), so that one cut may have left it off.
    switched: bool = false,
    /// Private: whether the terminal wraps at the end of a row, mode 7, as far
    /// as what was written says (`wrap`).
    wrapping: Wrapping = .on,
    /// Private: whether a complete frame has been written through this renderer.
    drawn: bool = false,
    /// Private: in inline mode, how many rows of the terminal are the screen's,
    /// counted from the saved origin; null in the alternate screen. The next
    /// repaint takes or gives back rows when this and `size.rows` differ.
    region: ?u16 = null,

    /// The requested session configuration; cleanup separately tracks accepted commands.
    pub const Entered = struct {
        /// Which screen the program took.
        mode: Mode,
        /// Whether in-band resize reports were requested.
        in_band_resize: bool,
        /// Whether the terminal was asked to measure clusters, mode 2027.
        unicode_core: bool,
        /// Input modes last requested by `enter` or `setModes`.
        modes: Modes = .{},
    };

    /// What one `draw` cost, so a budget can be a test rather than a
    /// comment.
    ///
    /// The counters come in pairs: what the diff did not have to write
    /// against what it did. A renderer that gets worse moves them, and a
    /// test that pins them says so.
    pub const Stats = struct {
        /// Cells whose grapheme was written out.
        cells: u32 = 0,
        /// Cells the diff looked at and did not write.
        skipped: u32 = 0,
        /// Runs of cells written, each of which cost a cursor move.
        runs: u32 = 0,
        /// Bytes written to the caller's writer.
        bytes: usize = 0,
        /// Rows the diff looked at.
        rows: u32 = 0,
        /// Rows written whole because the diff would have cost more, or
        /// because their widths could not be trusted.
        repainted: u32 = 0,
        /// Rows the terminal moved for us, rather than rows repainted.
        scrolled: u32 = 0,
        /// Cells erased with one sequence rather than painted as spaces.
        erased: u32 = 0,
        /// Cells drawn by repeating the one before them rather than written
        /// out, where the terminal has `REP`.
        repeated: u32 = 0,
        /// Cells whose width was told to the terminal rather than agreed
        /// with it, through the text sizing protocol.
        told: u32 = 0,
        /// Graphemes drawn at more than one cell's size.
        scaled: u32 = 0,
        /// Clusters a terminal measuring clusters would have joined to the
        /// cell on their left, written before that cell and it after them
        /// (`writeApart`).
        rejoined: u32 = 0,
        /// Style changes written.
        styles: u32 = 0,
        /// Link changes written.
        links: u32 = 0,
        /// Cursor moves written.
        moves: u32 = 0,
        /// Graphics commands written, after the text pass.
        placements: u32 = 0,
        /// Rows printed above an inline screen by `printAbove`.
        printed: u32 = 0,
    };

    /// Allocates the previous frame. Every frame is drawn for `caps` until
    /// `setCaps` changes them, whether or not a screen is entered.
    pub fn init(gpa: Allocator, size: Size, caps: Caps) Allocator.Error!Renderer {
        var r = try prepare(gpa, size);
        errdefer r.release();
        r.caps = caps;
        const cache = try gpa.create(StyleSequenceCache);
        cache.* = .{};
        r.style_sequences = cache;
        return r;
    }

    /// The storage of one size, without the style cache a size does not
    /// change: what `resize` swaps in.
    fn prepare(gpa: Allocator, size: Size) Allocator.Error!Renderer {
        var r: Renderer = .{
            .gpa = gpa,
            .size = size,
            .prev = &.{},
            .force = &.{},
            .untrusted = &.{},
            .hashes = &.{},
            .buf = &.{},
        };
        try r.allocate(size);
        return r;
    }

    /// Gives the previous frame back.
    ///
    /// The terminal it is entered on is left or restored before this call.
    pub fn deinit(r: *Renderer) void {
        r.release();
        r.* = undefined;
    }

    /// A new size. The next draw writes every cell of every row, blank ones
    /// included: what the terminal did to its rows on the way -- kept what
    /// fitted, cut it, moved it up with the cursor, or took in a frame drawn
    /// at the old size after it had changed -- is its own business, and
    /// nothing about what it now shows is known.
    pub fn resize(r: *Renderer, size: Size) Allocator.Error!void {
        var prepared = try prepare(r.gpa, size);
        defer prepared.deinit();
        r.resizePrepared(&prepared);
    }

    // Moves only storage. Terminal mode intent and the renderer's stable
    // address stay with their owner; the prepared value frees the old storage.
    fn resizePrepared(r: *Renderer, prepared: *Renderer) void {
        aegis.assert.invariant(r.gpa.ptr == prepared.gpa.ptr, "r.gpa.ptr == prepared.gpa.ptr");
        aegis.assert.invariant(r.gpa.vtable == prepared.gpa.vtable, "r.gpa.vtable == prepared.gpa.vtable");
        inline for (.{ "size", "prev", "force", "untrusted", "hashes", "buf" }) |field| {
            std.mem.swap(@TypeOf(@field(r.*, field)), &@field(r.*, field), &@field(prepared.*, field));
        }
        r.repaint();
    }

    /// The next `draw` writes every cell, as though the terminal could be
    /// showing anything: the previous frame is forgotten, so a row the
    /// screen holds blank is erased rather than taken to be blank already.
    pub fn repaint(r: *Renderer) void {
        r.repaint_all = true;
        r.own_cursor = null;
        @memset(r.prev, unknown);
    }

    /// Forgets the cursor's position after a one-off sequence moved it.
    /// The next needed move is absolute (or from the saved inline origin).
    /// Does not forget cells or pen state; call `repaint` as well after
    /// painting or changing SGR or an open link outside the renderer.
    pub fn untrustCursor(r: *Renderer) void {
        r.own_cursor = null;
    }

    /// One row written whole, absolutely positioned, as though the terminal
    /// could be showing anything on it. What a caller that suspects one row
    /// gives it.
    pub fn repaintRow(r: *Renderer, row: u16) void {
        if (row >= r.force.len) return;
        r.force[row] = true;
        @memset(r.prev[@as(usize, row) * r.dimensions().cols ..][0..r.dimensions().cols], unknown);
    }

    /// Writes the difference between the last frame and this one: the grid,
    /// then the pictures in `layers` when the program shows any. Allocates
    /// nothing. Never flushes the caller's writer.
    ///
    /// The grid is text and nothing else, and the pictures beside it are the
    /// program's to keep; the renderer takes both because it is the one
    /// that orders them, the text pass whole before the first graphics
    /// command. A program that shows no pictures passes null.
    ///
    /// What the frame is made of follows `capabilities`. A screen of another
    /// size, or measured otherwise than they are, is refused before anything
    /// is written.
    ///
    /// When a write fails, the next frame is written whole. A `w` that
    /// collects in memory, an `Io.Writer.Allocating`, keeps nothing of the
    /// frame that failed; after any other, the next frame first ends what
    /// that one may have been cut in.
    pub fn draw(r: *Renderer, w: *Writer, s: *Screen, layers: ?*Layers) Error!Stats {
        return r.drawFrame(w, null, s, layers);
    }

    /// Anything `printAbove` can fail with.
    pub const PrintError = Error || error{
        /// The renderer is not in inline mode, where there is a terminal
        /// above the screen to print into.
        NotInline,
    };

    /// In inline mode, prints the rows of `lines` above the screen and
    /// draws the screen under them, in one frame: what a program that shows
    /// a live view at the prompt does with a line of log, a finished task
    /// or a message that is done changing.
    ///
    /// The rows go where the screen was, from its first row down, and the
    /// screen moves down under them. Rows that reach the bottom of the
    /// terminal scroll it, so what is printed goes up into the terminal's
    /// scrollback like any other output and stays there after `leave`; on a
    /// terminal with room below, the rows sit above the screen and the
    /// screen takes the rows under them. `lines` is a grid as wide as the
    /// screen and as tall as there are rows to print, drawn the way any
    /// screen is drawn, with any window or widget; its trailing blanks are
    /// not written.
    ///
    /// The screen is then drawn against the blank rows it now stands on,
    /// priced cell by cell as any frame is, and pictures in `layers` are
    /// placed again where the screen now is. Nothing in `lines` is kept: a
    /// row printed is the terminal's.
    ///
    /// Outside inline mode there is nowhere above the screen, and this
    /// returns `NotInline` before writing anything.
    pub fn printAbove(r: *Renderer, w: *Writer, lines: *Screen, s: *Screen, layers: ?*Layers) PrintError!Stats {
        if (r.region == null) return error.NotInline;
        if (lines.dimensions().cols != r.dimensions().cols) return error.SizeMismatch;
        if (!std.meta.eql(lines.measure, r.caps.measure())) return error.MeasureMismatch;
        return r.drawFrame(w, lines, s, layers);
    }

    /// A frame failed, and how much of it the terminal took is not known:
    /// neither what it shows nor how its cursor looks is.
    fn undrawn(r: *Renderer) void {
        r.repaint();
        r.shown = null;
        r.shape = null;
        // Where none was ever set, the pointer is still the user's.
        if (r.cleanup.pointer_shape) r.pointer = .unknown;
        r.cut = true;
    }

    /// Ends what a write that failed may have left the terminal in the middle
    /// of: a control string, such as a picture's, and a link. A terminal
    /// reads whatever follows an unfinished string as more of it, up to the
    /// string's end, so that comes before anything else. Where no string is
    /// open the end of one does nothing. Modes 2027 and 7 go back on where the
    /// frame may have ended with them off. After no failure it writes nothing.
    fn endCut(r: *Renderer, w: *Writer) Writer.Error!void {
        if (!r.cut) return;
        try w.writeAll(layer_internal.string_end);
        if (r.caps.osc8 or r.linked) {
            try morse.hyperlinkEnd(w);
            r.link = .none;
        }
        if (r.switched) try morse.unicodeCore.set(w, true);
        r.switched = false;
        if (r.wrapping != .on) {
            try morse.autoWrap.set(w, true);
            r.wrapping = .unsent;
        }
        r.cut = false;
    }

    /// Every colour on the terminal was fitted to what the last frame was
    /// drawn under; fitted to something else, any of them may be wrong.
    /// The slots are borrowed, so their colours can change where they are.
    fn fitColors(r: *Renderer, colors: ColorFit) void {
        if (r.colors) |was| {
            if (!was.eql(colors)) @memset(r.force, true);
        }
        r.colors = colors;
    }

    fn drawFrame(r: *Renderer, w: *Writer, above: ?*Screen, s: *Screen, layers: ?*Layers) Error!Stats {
        const caps = r.caps;
        if (!std.meta.eql(r.dimensions(), s.dimensions())) return error.SizeMismatch;
        if (!std.meta.eql(s.measure, caps.measure())) return error.MeasureMismatch;
        // The emit path updates its model while it constructs the frame. If
        // any write fails, none of those updates describe what the terminal
        // received, so the next attempt must establish the whole frame from
        // an absolute position again. Damage and layers are committed only
        // after the caller accepted every byte below.
        errdefer r.undrawn();
        var stats: Stats = .{};

        // Damage cannot distinguish a reused pool identity from the old
        // bytes it named. Forget the whole baseline before comparing it.
        if (r.pool_generation) |generation| {
            if (generation != s.pool_generation) r.repaint();
        }
        r.pool_generation = s.pool_generation;

        const colors: ColorFit = .of(caps);
        r.fitColors(colors);

        const printing: ?*Screen = if (above) |lines| (if (lines.dimensions().rows != 0) lines else null) else null;
        if (layers) |l| r.takePictures(l, s, printing != null);
        const pictures = if (layers) |l| l.hasFrameWork() else false;
        const text = printing != null or r.repaint_all or s.damage.any() or r.anyForced();
        const body = text or pictures;
        const tail = r.cursorWork(s);
        if (!body and !tail) {
            s.damage.clear();
            return stats;
        }

        var frame: Frame = .init(w, r.buf, caps.sync and !caps.sync_unwanted);
        const out = &frame.writer;
        // In memory, a frame that fails is taken back whole: the terminal
        // never gets half of it, and has the rows it had.
        const before = layer_internal.mark(w);
        const region = r.region;
        var accepted = false;
        errdefer if (!accepted) if (before) |end| {
            w.end = end;
            r.region = region;
        };
        // Ahead of the frame's own bracket, and counted with it.
        var ending: Frame = .init(w, &.{}, false);
        try r.endCut(&ending.writer);
        r.switched = false;

        // The text pass is compiled once per colour profile, so a terminal
        // with direct colour runs exactly the pass it ran before colours
        // were fitted.
        switch (colors.profile) {
            inline else => |fit| {
                if (printing) |lines| {
                    try r.printLines(fit, out, lines, s, &stats);
                    // The screen moved down; its pictures go with it.
                    if (layers) |l| l.repaint();
                } else if (r.repaint_all) {
                    try r.beginRepaint(out);
                    // The terminal's pictures are as unknown as its text.
                    if (layers) |l| l.repaint();
                }
                if (text) {
                    if (caps.scroll_detection and r.region == null) {
                        if (try moved_rows.apply(r, fit, out, s)) |moved| {
                            stats.scrolled = moved;
                            // The terminal moved its pictures with the rows.
                            if (layers) |l| l.repaint();
                        }
                    }
                    try r.drawRows(fit, out, s, &stats);
                }
            },
        }
        // Between frames the terminal carries no open link. It costs the
        // seven bytes that close one on the frame that opened it, and it
        // means a cell written next frame never pays for a link it has
        // nothing to do with.
        if (text) {
            var ignored: Stats = .{};
            try r.setLink(out, s, .none, &ignored);
        }
        // After the text pass, never inside it: the rule this package exists
        // to keep is that redrawing a cell cannot disturb a picture.
        if (layers) |l| stats.placements = @intCast(try l.emit(out, caps));
        if (stats.placements != 0) {
            // Inline, a picture is reached over the saved origin, which
            // resets the style; from there both are known again.
            if (r.region != null) try r.home(out) else r.own_cursor = null;
        }
        try r.finishCursor(out, s);

        try frame.finish();
        accepted = true;
        if (text) {
            s.damage.clear();
            @memset(r.force, false);
            r.repaint_all = false;
        }
        // Retirement goes directly to the accepted writer, after the frame.
        // An empty buffer counts the bytes without delaying a free command.
        var retirement: Frame = .init(w, &.{}, false);
        if (layers) |l| stats.placements += @intCast(try l.commitFrame(&retirement.writer, caps));
        r.drawn = true;
        stats.bytes = ending.n + frame.n + retirement.n;
        return stats;
    }

    /// Tells the pictures where the frame draws, and takes over what they
    /// did to the terminal since the last one.
    fn takePictures(r: *Renderer, l: *Layers, s: *const Screen, printing: bool) void {
        const caps = r.caps;
        l.size.cells = s.dimensions();
        l.grid = s.dimensions();
        l.from_origin = r.region != null;
        if (l.pen_moved) {
            r.own_cursor = null;
            r.style = .{};
            l.pen_moved = false;
        }
        if (l.cut) {
            r.cut = true;
            l.cut = false;
        }
        l.sixel_cursor_right = r.own_written.sixel_cursor_right;
        const protocol_changed = l.protocol != null and l.protocol != caps.pictures();
        const inline_pictures = caps.pictures() == .sixel or caps.pictures() == .iterm or protocol_changed;
        if (inline_pictures and (l.hasFrameWork() or l.inline_dirty)) {
            // Inline images have no ids. Repaint the old text before
            // their new placements; a cell written can erase any image
            // pixel, and a damaged row that shows what it did writes none.
            if (protocol_changed or l.inlineChanged() or r.repaint_all or r.anyForced() or printing or r.anyChanged(s)) {
                @memset(r.force, true);
                @memset(r.prev, unknown);
                l.repaint();
            }
        }
    }

    /// What a full-screen program writes on the way in, in one call: the
    /// screen it takes and the input it wants.
    ///
    /// Synchronised output is deliberately not here. Mode 2026 is a bracket
    /// around one frame, not a mode a session sits in: left on, every
    /// terminal that invented a timeout for it repaints at that timeout
    /// instead of when the program asks, which is ten frames a second on the
    /// tightest of them. `draw` writes the bracket, and only when the frame
    /// is large enough to be worth it.
    /// A live entry, including a partial one, returns `AlreadyEntered`
    /// before changing state or writing. Leave before entering again.
    /// Re-entering after leave repaints every row and picture on its next
    /// draw if a frame was drawn. The modes the capabilities call for go on
    /// with it; `setCaps` changes them, before entering or in place.
    ///
    /// After a frame that failed, drawn without entering, what it may have
    /// been cut in is ended first. When that fails nothing was entered.
    pub fn enter(r: *Renderer, w: *Writer, mode: Mode, modes: Modes) Error!void {
        if (r.own_entered != null) return error.AlreadyEntered;
        try r.endCut(w);
        // Record every mode before it may have reached a partially failing
        // writer. Disabling a mode that never arrived is harmless; omitting
        // one that did arrive leaves the caller's terminal changed.
        errdefer r.repaint();
        const caps = r.caps;
        r.cleanup = .init(caps, modes);
        r.unsent = .{};
        r.own_written = .{};
        r.own_entered = .{
            .mode = mode,
            .in_band_resize = caps.in_band_resize,
            .unicode_core = caps.width_method == .unicode,
            .modes = modes,
        };
        r.region = if (mode == .@"inline") r.dimensions().rows else null;
        if (mode == .alt) try morse.altScreen.set(w, true);
        // After the switch: the alternate screen has a keyboard stack of its
        // own, and this push belongs on it.
        try r.writeModes(w, modes);
        try r.writeCaps(w, caps);
        try morse.resetStyle(w);
        switch (mode) {
            .alt => {
                try morse.clearScreen(w, .all);
                try morse.cursorTo(w, .{ .row = 1, .col = 1 });
            },
            .@"inline" => {
                // From the start of the row the prompt left the cursor on.
                try w.writeByte('\r');
                try r.reserve(w, r.dimensions().rows);
            },
        }
        try morse.cursorVisible.set(w, false);

        @memset(r.prev, .blank(.{}));
        @memset(r.force, false);
        @memset(r.untrusted, false);
        r.style = .{};
        r.link = .none;
        r.own_cursor = .{ .col = 0, .row = 0 };
        r.shown = false;
        r.shape = null;
        r.pointer = .{ .known = null };
        r.repaint_all = false;
        if (r.drawn) r.repaint();
    }

    /// Anything `setModes` can fail with.
    pub const ModesError = Writer.Error || error{
        /// The renderer has not entered a screen, so there is nothing to
        /// change and nothing that would undo the change.
        NotEntered,
    };

    /// Changes the capabilities every later frame is drawn for, without
    /// leaving or clearing the screen. The next draw repaints text and
    /// pictures under them, and needs a screen measured by their `measure`.
    ///
    /// Before entering it writes nothing. While entered it writes the
    /// differences in modes 2048, 2027 and 8452, after the end of what a
    /// frame that failed may have been cut in. When that fails the
    /// capabilities stay as they were, the same call again writes what is
    /// missing, and `leave` remembers every mode that may remain enabled.
    pub fn setCaps(r: *Renderer, w: *Writer, caps: Caps) Writer.Error!void {
        if (r.own_entered) |*now| {
            try r.endCut(w);
            now.in_band_resize = caps.in_band_resize;
            now.unicode_core = caps.width_method == .unicode;
            errdefer r.repaint();
            try r.writeCaps(w, caps);
        }
        if (std.meta.eql(r.caps, caps)) return;
        r.caps = caps;
        r.repaint();
    }

    fn writeCaps(r: *Renderer, w: *Writer, caps: Caps) Writer.Error!void {
        inline for (.{ .{ "in_band_resize", morse.inBandResize.number }, .{ "unicode_core", morse.unicodeCore.number }, .{ "sixel_cursor_right", morse.sixelCursorRight.number } }) |command| {
            const name = command[0];
            const which = @field(ModeWrites.Command, name);
            const on = if (comptime std.mem.eql(u8, name, "in_band_resize")) caps.in_band_resize else if (comptime std.mem.eql(u8, name, "unicode_core")) caps.width_method == .unicode else caps.pictures() == .sixel and caps.sixel_cursor_right;
            if (@field(r.own_written, name) != on or r.own_written.uncertain.contains(which)) {
                r.own_written.uncertain.insert(which);
                try ModeCleanup.set(w, &@field(r.cleanup, name), command[1], on);
                @field(r.own_written, name) = on;
                r.own_written.uncertain.remove(which);
            }
        }
    }

    /// Changes the requested input modes and writes commands not yet accepted,
    /// after the end of what a frame that failed may have been cut in.
    /// Leave remembers every mode that may remain enabled after a failed write.
    pub fn setModes(r: *Renderer, w: *Writer, modes: Modes) ModesError!void {
        if (r.own_entered == null) return error.NotEntered;
        try r.endCut(w);
        r.own_entered.?.modes = modes;
        try r.writeModes(w, modes);
    }

    fn writeModes(r: *Renderer, w: *Writer, modes: Modes) Writer.Error!void {
        const was = r.own_written.modes;
        if (!std.meta.eql(was.keyboard, modes.keyboard) or r.own_written.uncertain.contains(.keyboard)) {
            r.own_written.uncertain.insert(.keyboard);
            if (was.keyboard != null) {
                if (modes.keyboard) |new| {
                    try morse.kittyKeyboardSet(w, new, .replace);
                } else {
                    try morse.kittyKeyboardPop(w);
                    r.cleanup.keyboard = false;
                }
            } else if (modes.keyboard) |new| {
                r.cleanup.keyboard = true;
                try morse.kittyKeyboardPush(w, new);
            } else if (r.cleanup.keyboard) {
                try morse.kittyKeyboardPop(w);
                r.cleanup.keyboard = false;
            }
            r.own_written.modes.keyboard = modes.keyboard;
            r.own_written.uncertain.remove(.keyboard);
        }
        if (!std.meta.eql(was.mouse, modes.mouse) or r.own_written.uncertain.contains(.mouse)) {
            r.own_written.uncertain.insert(.mouse);
            try r.cleanup.mouseChange(w, was.mouse, modes.mouse);
            r.own_written.modes.mouse = modes.mouse;
            r.own_written.uncertain.remove(.mouse);
        }
        inline for (.{ .{ "focus", morse.focusEvents.number }, .{ "paste", morse.bracketedPaste.number }, .{ "color_scheme", morse.colorScheme.number } }) |command| {
            const name = command[0];
            const which = @field(ModeWrites.Command, name);
            const on = @field(modes, name);
            if (@field(was, name) != on or r.own_written.uncertain.contains(which)) {
                r.own_written.uncertain.insert(which);
                try ModeCleanup.set(w, &@field(r.cleanup, name), command[1], on);
                @field(r.own_written.modes, name) = on;
                r.own_written.uncertain.remove(which);
            }
        }
    }

    /// Turns off modes that may remain enabled, including a partially
    /// written change. Accepted cleanup commands are not repeated on retry.
    ///
    /// Synchronised output goes off unconditionally: a program that died
    /// between the bracket's two halves has left the terminal holding the
    /// screen still, and the only way out is to say so. After a frame or a
    /// `leave` that failed, the control string and the link it may have ended
    /// in are ended first.
    pub fn leave(r: *Renderer, w: *Writer) Error!void {
        errdefer r.cut = true;
        try r.endCut(w);
        try morse.syncOutput.set(w, false);
        const was = r.own_entered orelse return;
        if (r.link != .none) {
            try morse.hyperlinkEnd(w);
            r.link = .none;
        }
        try morse.resetStyle(w);
        r.style = .{};
        if (r.cleanup.cursor_shape) {
            try morse.cursorShape(w, .default);
            r.cleanup.cursor_shape = false;
            r.shape = null;
        }
        if (r.cleanup.pointer_shape) {
            try morse.pointerShapeReset(w);
            r.cleanup.pointer_shape = false;
            r.pointer = .{ .known = null };
        }
        try morse.cursorVisible.set(w, true);
        r.shown = true;
        if (r.cleanup.sixel_cursor_right) try ModeCleanup.set(w, &r.cleanup.sixel_cursor_right, morse.sixelCursorRight.number, false);
        if (r.cleanup.unicode_core) try ModeCleanup.set(w, &r.cleanup.unicode_core, morse.unicodeCore.number, false);
        if (r.cleanup.in_band_resize) try ModeCleanup.set(w, &r.cleanup.in_band_resize, morse.inBandResize.number, false);
        if (r.cleanup.color_scheme) try ModeCleanup.set(w, &r.cleanup.color_scheme, morse.colorScheme.number, false);
        if (r.cleanup.paste) try ModeCleanup.set(w, &r.cleanup.paste, morse.bracketedPaste.number, false);
        if (r.cleanup.focus) try ModeCleanup.set(w, &r.cleanup.focus, morse.focusEvents.number, false);
        var motion = r.cleanup.motion.iterator();
        while (motion.next()) |m| {
            try morse.setMode(w, m.number(), false);
            r.cleanup.motion.remove(m);
        }
        var encoding = r.cleanup.encoding.iterator();
        while (encoding.next()) |e| {
            try morse.setMode(w, e.number(), false);
            r.cleanup.encoding.remove(e);
        }
        // Before the switch back: the stack this pops is the alternate
        // screen's own.
        if (r.cleanup.keyboard) {
            try morse.kittyKeyboardPop(w);
            r.cleanup.keyboard = false;
        }
        switch (was.mode) {
            .alt => try morse.altScreen.set(w, false),
            .@"inline" => {
                // The last frame stays. The cursor goes to the origin, down
                // the screen's rows, and one line feed further, which is the
                // row below when there is one and a scroll when there is not.
                try morse.cursorRestore(w);
                const rows = r.region orelse r.dimensions().rows;
                if (rows > 1) try morse.cursorDown(w, rows - 1);
                try w.writeByte('\n');
                try w.writeByte('\r');
            },
        }
        r.region = null;
        r.own_entered = null;
        r.own_written = .{};
        r.switched = false;
    }

    /// In inline mode, makes the rows from the cursor's row the screen's,
    /// `rows` of them: the terminal scrolls for the ones that do not fit, the
    /// origin is saved on the first, and everything from there down is
    /// erased. The cursor is at the start of a row when this is called and
    /// at the origin when it returns.
    fn reserve(r: *Renderer, w: *Writer, rows: u16) Error!void {
        if (rows > 1) {
            try w.splatByteAll('\n', rows - 1);
            try morse.cursorUp(w, rows - 1);
        }
        try morse.cursorSave(w);
        if (rows > 0) try morse.clearScreen(w, .to_end);
        r.region = rows;
        r.own_cursor = .{ .col = 0, .row = 0 };
    }

    /// The rows of `lines` written from the inline origin down, each ended
    /// by a carriage return and a line feed, which scrolls the terminal when
    /// the row was its last; then the screen's rows taken again under them.
    ///
    /// Everything from the origin down is erased first, so a row is written
    /// only to its last cell that is not blank, and the screen is left
    /// standing on blank rows that the previous frame then says it holds.
    /// Every row of the screen is then damaged, so the text pass that follows
    /// writes what differs from blank at the price it would pay anywhere.
    fn printLines(r: *Renderer, comptime fit: Profile, out: *Writer, lines: *Screen, s: *Screen, stats: *Stats) Error!void {
        const caps = r.caps;
        try r.hideForWrite(out);
        // After a failed write the terminal may hold a link open; the origin
        // restore resets the style but not that.
        if (r.repaint_all and caps.osc8) try morse.hyperlinkEnd(out);
        r.link = .none;
        try r.home(out);
        try morse.clearScreen(out, .to_end);
        var row: u16 = 0;
        while (row < lines.dimensions().rows) : (row += 1) {
            // The cursor is at the start of a row of its own. Every move
            // within the row is along it, which a relative move does without
            // the origin.
            r.own_cursor = .{ .col = 0, .row = row };
            try r.wrap(out, !mayOverrun(fit, lines, caps, row));
            const end = trailingBlank(fit, stored.row(lines, row), caps);
            if (end != 0) {
                stats.runs += 1;
                try r.writeCells(fit, out, lines, row, 0, end - 1, stats, false);
            }
            // A row the line feed scrolls in is blanked in the current
            // background, which has to be the default.
            try r.setStyle(out, .{}, stats);
            try r.setLink(out, lines, .none, stats);
            try out.writeAll("\r\n");
            stats.printed += 1;
        }
        try r.wrap(out, true);
        try r.reserve(out, r.dimensions().rows);
        @memset(r.prev, .blank(.{}));
        @memset(r.untrusted, false);
        @memset(r.force, false);
        r.repaint_all = false;
        s.damageAll();
    }

    /// Whether the terminal wraps from here on. Off around the rows it may
    /// give more columns than they have (`mayOverrun`): what runs over then
    /// goes over the last column, where wrapping it would write on the next
    /// row, or scroll the screen from the last one. On again before any other
    /// row and before the origin is saved. Written only where it changes.
    fn wrap(r: *Renderer, out: *Writer, on: bool) Error!void {
        if (on == (r.wrapping != .off)) return;
        // Off before it is written: a write that fails may have gone out.
        if (!on) r.wrapping = .off;
        try morse.autoWrap.set(out, on);
        if (on) r.wrapping = .unsent;
    }

    /// Back to the saved origin, which also puts the style back to the
    /// default it was saved in. So may a terminal put back whether it wraps,
    /// which DEC's own did, and it was saved wrapping.
    fn home(r: *Renderer, out: *Writer) Error!void {
        try morse.cursorRestore(out);
        if (r.wrapping == .off) try morse.autoWrap.set(out, false);
        r.own_cursor = .{ .col = 0, .row = 0 };
        r.style = .{};
    }

    //=====================================================================
    // What the scroll detector reaches for.
    //=====================================================================

    /// One row of the previous frame.
    fn prevRow(r: *const Renderer, row: u16) []const Cell {
        return r.prev[@as(usize, row) * r.dimensions().cols ..][0..r.dimensions().cols];
    }

    /// Moves the previous frame's rows the way the terminal just moved the
    /// real ones, and marks the rows it vacated to be written whole.
    fn shiftPrev(r: *Renderer, top: u16, bottom: u16, distance: u16, up: bool) void {
        const cols = r.dimensions().cols;
        const blank: Cell = .blank(.{});
        const region = r.prev[@as(usize, top) * cols ..][0 .. @as(usize, bottom - top + 1) * cols];
        const untrusted = r.untrusted[top .. @as(usize, bottom) + 1];
        const moved = @as(usize, distance) * cols;
        if (up) {
            @memmove(region[0 .. region.len - moved], region[moved..]);
            @memset(region[region.len - moved ..], blank);
            @memmove(untrusted[0 .. untrusted.len - distance], untrusted[distance..]);
            @memset(untrusted[untrusted.len - distance ..], false);
            for (bottom + 1 - distance..bottom + 1) |row| r.force[row] = true;
        } else {
            @memmove(region[moved..], region[0 .. region.len - moved]);
            @memset(region[0..moved], blank);
            @memmove(untrusted[distance..], untrusted[0 .. untrusted.len - distance]);
            @memset(untrusted[0..distance], false);
            for (top..top + distance) |row| r.force[row] = true;
        }
    }

    //=====================================================================
    // The frame, row by row.
    //=====================================================================

    /// Takes the memory the renderer needs, all of it at once.
    fn allocate(r: *Renderer, size: Size) Allocator.Error!void {
        const gpa = r.gpa;
        r.prev = try gpa.alloc(Cell, size.area());
        errdefer gpa.free(r.prev);
        @memset(r.prev, .blank(.{}));
        r.force = try gpa.alloc(bool, size.rows);
        errdefer gpa.free(r.force);
        @memset(r.force, false);
        r.untrusted = try gpa.alloc(bool, size.rows);
        errdefer gpa.free(r.untrusted);
        @memset(r.untrusted, false);
        r.hashes = try gpa.alloc(u64, @as(usize, size.rows) * 2);
        errdefer gpa.free(r.hashes);
        r.buf = try gpa.alloc(u8, sync_gate);
        // The last frame is one cell for each place on the grid; every
        // per-row record is one a row, and the scroll search two.
        aegis.assert.invariant(r.prev.len == size.area(), "r.prev.len == size.area()");
        aegis.assert.invariant(r.force.len == size.rows, "r.force.len == size.rows");
        aegis.assert.invariant(r.hashes.len == 2 * @as(usize, size.rows), "r.hashes.len == 2 * @as(usize, size.rows)");
    }

    /// Gives all of it back.
    fn release(r: *Renderer) void {
        const gpa = r.gpa;
        gpa.free(r.prev);
        gpa.free(r.force);
        gpa.free(r.untrusted);
        gpa.free(r.hashes);
        gpa.free(r.buf);
        if (r.style_sequences) |cache| gpa.destroy(cache);
    }

    /// The style cache of a renderer `init` made; only those draw.
    fn styleCache(r: *Renderer) *StyleSequenceCache {
        return r.style_sequences.?;
    }

    /// Whether any row carries the renderer's own reason to be written.
    fn anyForced(r: *const Renderer) bool {
        for (r.force) |f| if (f) return true;
        return false;
    }

    /// Whether any damaged row holds what the terminal is not showing, by the
    /// comparison `drawRows` skips a row on.
    fn anyChanged(r: *const Renderer, s: *const Screen) bool {
        switch (r.caps.colorProfile()) {
            inline else => |fit| for (0..r.dimensions().rows) |row| {
                const span = s.damage.row(@intCast(row)) orelse continue;
                if (!r.rowUnchanged(fit, s, @intCast(row), span.first, span.last)) return true;
            },
        }
        return false;
    }

    /// Whether the cursor's place, visibility or shape, or the mouse
    /// pointer's shape, needs a sequence.
    fn cursorWork(r: *const Renderer, s: *const Screen) bool {
        if (!r.pointer.is(s.pointer)) return true;
        if (s.cursor.visible) {
            if (r.shown != true) return true;
            if (r.shape != s.cursor.shape) return true;
            const at = r.own_cursor orelse return true;
            return at.col != s.cursor.col or at.row != s.cursor.row;
        }
        return r.shown != false;
    }

    /// The cursor is hidden before the first byte a frame writes, and not
    /// before.
    ///
    /// A frame that turns out to have nothing to write must write nothing at
    /// all, and a damage map that named a row whose contents did not change
    /// is the ordinary case rather than the odd one -- a program that marks
    /// what it redrew rather than what it changed produces one every frame.
    /// Hiding the cursor up front and showing it again at the end costs
    /// twelve bytes on every one of them, and breaks the property the whole
    /// package is checked against.
    ///
    /// Called by the render pass, including from the scroll detector; not
    /// part of what a program using this package calls.
    fn hideForWrite(r: *Renderer, out: *Writer) Error!void {
        if (r.shown == false) return;
        try morse.cursorVisible.set(out, false);
        r.shown = false;
    }

    /// The terminal is in a state the renderer does not know, so it is put
    /// into one it does: the style, the link and the cursor reset, and every
    /// row written whole over whatever the previous frame, now `unknown`,
    /// could not say.
    ///
    /// On the alternate screen there is no erase first. An erase of the
    /// display takes every picture on it down with it, and the rule this
    /// package keeps is that drawing text never disturbs a picture. Every
    /// row written whole, its blanks erased to the end of the line, leaves
    /// no cell of the terminal's grid unwritten without it.
    fn beginRepaint(r: *Renderer, out: *Writer) Error!void {
        try r.hideForWrite(out);
        if (r.caps.osc8) try morse.hyperlinkEnd(out);
        r.link = .none;
        try morse.resetStyle(out);
        r.style = .{};
        r.own_cursor = null;
        @memset(r.force, true);
        // Inline, a repaint starts from the origin with the screen's rows
        // taken or given back if the size changed, and everything from the
        // origin down erased: the previous frame is then exactly blank,
        // which is the one state a repaint can be sure of.
        if (r.region) |had| {
            try r.home(out);
            if (had != r.dimensions().rows) {
                // `reserve` erases the rows it takes, and here there are
                // none, only the last ones to give back.
                if (r.dimensions().rows == 0) try morse.clearScreen(out, .to_end);
                try r.reserve(out, r.dimensions().rows);
            } else if (had != 0) {
                try morse.clearScreen(out, .to_end);
            }
            @memset(r.prev, .blank(.{}));
            @memset(r.untrusted, false);
        }
    }

    /// Every row that changed, in order.
    fn drawRows(r: *Renderer, comptime fit: Profile, out: *Writer, s: *Screen, stats: *Stats) Error!void {
        const caps = r.caps;
        const cols = r.dimensions().cols;
        if (cols == 0) return;
        var row: u16 = 0;
        while (row < r.dimensions().rows) : (row += 1) {
            const span = s.damage.row(row);
            const forced = r.force[row];
            if (span == null and !forced) continue;
            const first = if (forced) 0 else span.?.first;
            const last = if (forced) cols - 1 else span.?.last;

            // A row the damage map named but nothing really changed in is
            // one whole-row comparison away from costing nothing.
            if (!forced and r.rowUnchanged(fit, s, row, first, last)) {
                stats.skipped += cols;
                continue;
            }
            const scan_first = if (r.untrusted[row]) 0 else first;
            const scan_last = if (r.untrusted[row]) cols - 1 else last;
            const current_untrusted = rowDrifts(fit, s, caps, row, scan_first, scan_last);
            const drift = r.untrusted[row] or current_untrusted;
            stats.rows += 1;

            const whole = forced or drift or try r.paintIsCheaper(fit, s, row, first, last);
            if (whole) stats.repainted += 1;
            try r.hideForWrite(out);
            const overrun = current_untrusted and mayOverrun(fit, s, caps, row);
            // The row is written whole, from here.
            if (overrun) try r.moveTo(out, 0, row, stats);
            try r.wrap(out, !overrun);
            try r.emitRow(fit, out, s, row, first, last, whole, stats);
            // The terminal may have given a cluster other columns than it was
            // written in, so after a drifted row the cursor may be off by
            // them. Nothing but an absolute move is safe.
            if (drift and !widthsAgree(caps)) r.own_cursor = null;
            r.commitRow(fit, s, row, first, last);
            r.untrusted[row] = current_untrusted;
        }
        try r.wrap(out, true);
    }

    /// Whether a row holds what the terminal is already showing.
    ///
    /// One `memcmp` over the conservative damage span where every cell is
    /// shown as it is held, because the previous frame then holds the cells
    /// as they were written. Where the terminal has no OSC 8 or no scaled
    /// text, a link or a scale is not a difference it can show and the
    /// previous frame does not record one, so the comparison has to strip it
    /// rather than find a difference nothing could write.
    fn rowUnchanged(r: *const Renderer, comptime fit: Profile, s: *const Screen, row: u16, first: u16, last: u16) bool {
        const caps = r.caps;
        const now = stored.row(s, row)[first .. @as(usize, last) + 1];
        const was = r.prevRow(row)[first .. @as(usize, last) + 1];
        if (storedRowsEqual(now, was)) return true;
        if (heldAs(fit, caps)) return false;
        for (now, was) |current, previous| {
            if (!visibleAs(fit, current, caps).eql(previous)) return false;
        }
        return true;
    }

    /// Whether a row holds a grapheme whose width the terminal might not
    /// agree with, or a wide one at all.
    ///
    /// A cell diff cannot safely step across a glyph whose width the two ends
    /// measure differently, and it cannot land on a covered column at all.
    /// The disagreement is worked out once, when the cell is written, so this
    /// is a scan of one bit per cell. The caller scans only damage while the
    /// previous row is trusted, and the whole row while it is not. Where the
    /// terminal measures clusters the way this package does, or is told the
    /// width of every cluster it could disagree about, only wide cells matter,
    /// and the narrow ones that cover the next column while they are written
    /// (`outgrows`).
    fn rowDrifts(comptime fit: Profile, s: *const Screen, caps: Caps, row: u16, first: u16, last: u16) bool {
        const agree = widthsAgree(caps);
        for (stored.row(s, row)[first .. @as(usize, last) + 1]) |*raw| {
            const c = visibleAs(fit, raw.*, caps);
            if (c.width() != 1) return true;
            if (c.shape.drift and (!agree or outgrows(c, stored.shownText(s, raw), caps))) return true;
        }
        return false;
    }

    /// Whether the terminal may give a row more columns than it has here, and
    /// so write past its end: where it holds a cluster whose width the two
    /// ends may count differently. Not asked of a screen one column wide: a
    /// cluster there has no cell beside it to go out from
    /// (`landingUnwrapped`), and is written as it is measured.
    fn mayOverrun(comptime fit: Profile, s: *const Screen, caps: Caps, row: u16) bool {
        if (widthsAgree(caps) or s.dimensions().cols == 1) return false;
        for (stored.row(s, row)) |raw| {
            if (visibleAs(fit, raw, caps).shape.drift) return true;
        }
        return false;
    }

    /// Whether writing the row whole costs fewer bytes than diffing it.
    ///
    /// Both are counted with the same state transitions as emission, so the
    /// answer is the exact byte count and not an estimate. A narrow span
    /// cannot lose, so it is not priced.
    fn paintIsCheaper(
        r: *Renderer,
        comptime fit: Profile,
        s: *Screen,
        row: u16,
        first: u16,
        last: u16,
    ) Error!bool {
        const cols = r.dimensions().cols;
        if (@as(u32, last - first) + 1 <= cols / 2) return false;
        if (first == 0 and last == cols - 1) {
            if (r.allChanged(fit, s, row)) return true;
            if (r.firstRunEnd(fit, s, row)) |run_end| {
                if (run_end == cols - 1) return true;
                if (r.diffIsPaintWithoutErase(fit, s, row, run_end)) return false;
            }
        }
        const floor = r.paintTextFloor(fit, s, row);
        if (r.isolatedDiffCost(fit, s, row, first, last, floor)) |diff| {
            if (diff < floor) return false;
        }
        const diff = try r.price(fit, s, row, first, last, false);
        const paint = try r.price(fit, s, row, 0, cols - 1, true);
        return paint <= diff;
    }

    /// Whether every cell in a row differs from what the terminal shows.
    /// In that case diffing and painting emit the same row, so the tie goes
    /// to painting without pricing either one.
    fn allChanged(r: *const Renderer, comptime fit: Profile, s: *const Screen, row: u16) bool {
        const caps = r.caps;
        for (stored.row(s, row), r.prevRow(row)) |now, was| {
            if (visibleAs(fit, now, caps).eql(was)) return false;
        }
        return true;
    }

    /// Whether the diff would write the row as one run from the first
    /// column to the last: the first cell changed, and the planner bridges
    /// every unchanged gap after it.
    ///
    /// That run is the paint, byte for byte. Both move to the first column,
    /// write up to the row's trailing blanks and erase from there, so
    /// `diffRowCost` and `paintRowCost` add the same terms -- except on a
    /// row that is blank from the first column, where the paint also writes
    /// nothing over a row the terminal already shows blank and the diff
    /// cannot. The paint is never dearer, the tie goes to it, and neither
    /// needs pricing. The planning is `runEnd`'s, which writes nothing and
    /// prices only the cells either side of a gap.
    fn diffIsOneRun(r: *Renderer, comptime fit: Profile, s: *Screen, row: u16) bool {
        return r.firstRunEnd(fit, s, row) == r.dimensions().cols - 1;
    }

    /// Where the planner's first run ends when the row's first cell changed,
    /// or null when it did not.
    fn firstRunEnd(r: *Renderer, comptime fit: Profile, s: *Screen, row: u16) ?u16 {
        const cols = r.dimensions().cols;
        if (visibleAs(fit, stored.row(s, row)[0], r.caps).eql(r.prevRow(row)[0])) return null;
        const state: CostState = .{ .style = r.style, .link = r.link, .cursor = r.own_cursor };
        return r.runEndCost(fit, state, s, row, 0, cols - 1);
    }

    /// Whether the diff, its first run ending at `run_end`, is the paint
    /// without the paint's erase: the run reaches the row's trailing blanks
    /// and the terminal already shows every cell after it.
    ///
    /// Both then move to the first column and write the same cells up to
    /// the trailing blanks; the paint goes on to erase the rest of the row,
    /// which the diff leaves as it is. So the diff is the cheaper by that
    /// erase, without pricing either. A row repainted over blank rows, as
    /// after `printAbove`, is this row.
    fn diffIsPaintWithoutErase(r: *const Renderer, comptime fit: Profile, s: *const Screen, row: u16, run_end: u16) bool {
        const caps = r.caps;
        const cells = stored.row(s, row);
        const end = trailingBlank(fit, cells, caps);
        if (end == 0 or run_end != end - 1) return false;
        for (cells[end..], r.prevRow(row)[end..]) |now, was| {
            if (!visibleAs(fit, now, caps).eql(was)) return false;
        }
        return true;
    }

    /// A valid, deliberately unbridged diff. The real planner can only make
    /// it shorter, so beating the unavoidable text in a whole row proves the
    /// diff wins without pricing either candidate in full.
    fn isolatedDiffCost(
        r: *Renderer,
        comptime fit: Profile,
        s: *Screen,
        row: u16,
        first: u16,
        last: u16,
        limit: usize,
    ) ?usize {
        const caps = r.caps;
        const cells = stored.row(s, row);
        const old = r.prevRow(row);
        var state: CostState = .{ .style = r.style, .link = r.link, .cursor = r.own_cursor };
        var cost: usize = 0;
        var col = first;
        while (col <= last) {
            if (visibleAs(fit, cells[col], caps).eql(old[col])) {
                col += 1;
                continue;
            }
            const from = col;
            while (col < last and !visibleAs(fit, cells[col + 1], caps).eql(old[col + 1])) col += 1;
            cost += r.moveCost(&state, from, row);
            cost += r.writeCellsCost(fit, &state, s, row, from, col, false);
            if (cost >= limit) return null;
            col += 1;
        }
        return cost;
    }

    /// Bytes a whole-row paint cannot avoid. Pen, link, cursor and erase
    /// sequences are omitted; text sizing and REP are retained because they
    /// change how many text bytes the paint actually needs.
    fn paintTextFloor(r: *Renderer, comptime fit: Profile, s: *Screen, row: u16) usize {
        const caps = r.caps;
        const cells = stored.row(s, row);
        const end = trailingBlank(fit, cells, caps);
        var cost: usize = 0;
        var col: u16 = 0;
        while (col < end) {
            const c = visibleAs(fit, cells[col], caps);
            if (c.isTail()) {
                col += 1;
                continue;
            }
            const text = stored.shownText(s, &cells[col]);
            cost += sizedTextCost(c, text, caps);
            col += c.width();
            if (caps.rep and repeatable(c, text, caps)) {
                const same = sameRunLen(fit, cells, col, end - 1, visibleAs(fit, c, caps), caps);
                if (repeats(same)) {
                    cost += morse.cost.repeatChar(same);
                    col += same;
                }
            }
        }
        return cost;
    }

    /// What one way of writing a row costs, in bytes, without emitting it or
    /// changing the renderer.
    fn price(
        r: *Renderer,
        comptime fit: Profile,
        s: *Screen,
        row: u16,
        first: u16,
        last: u16,
        whole: bool,
    ) Error!u64 {
        var state: CostState = .{
            .style = r.style,
            .link = r.link,
            .cursor = r.own_cursor,
        };
        return if (whole)
            r.paintRowCost(fit, &state, s, row)
        else
            r.diffRowCost(fit, &state, s, row, first, last);
    }

    /// The arithmetic counterpart of `paintRow`.
    fn paintRowCost(r: *Renderer, comptime fit: Profile, state: *CostState, s: *Screen, row: u16) usize {
        const cols = r.dimensions().cols;
        const cells = stored.row(s, row);
        const erase_from = trailingBlank(fit, cells, r.caps);

        if (erase_from == 0) {
            if (r.rowIsBlank(row)) return 0;
            return r.moveCost(state, 0, row) + r.eraseToEndCost(state, s);
        }
        var cost = r.moveCost(state, 0, row);
        cost += r.writeCellsCost(fit, state, s, row, 0, erase_from - 1, true);
        if (erase_from < cols) {
            cost += r.moveCost(state, erase_from, row);
            cost += r.eraseToEndCost(state, s);
        }
        return cost;
    }

    /// The arithmetic counterpart of `diffRow`.
    fn diffRowCost(
        r: *Renderer,
        comptime fit: Profile,
        state: *CostState,
        s: *Screen,
        row: u16,
        first: u16,
        last: u16,
    ) usize {
        const caps = r.caps;
        const cols = r.dimensions().cols;
        const cells = stored.row(s, row);
        const old = r.prevRow(row);

        var cost: usize = 0;
        var col = first;
        while (col <= last) {
            if (visibleAs(fit, cells[col], caps).eql(old[col])) {
                col += 1;
                continue;
            }
            const run_end = r.runEndCost(fit, state.*, s, row, col, last);
            const erase_from = if (run_end == cols - 1) @max(col, trailingBlank(fit, cells, caps)) else cols;
            const paint_to = if (erase_from <= run_end) erase_from else run_end + 1;

            cost += r.moveCost(state, col, row);
            if (paint_to > col) {
                cost += r.writeCellsCost(fit, state, s, row, col, paint_to - 1, true);
            }
            if (erase_from <= run_end) {
                cost += r.moveCost(state, erase_from, row);
                cost += r.eraseToEndCost(state, s);
            }
            col = run_end + 1;
        }
        return cost;
    }

    /// The arithmetic counterpart of `eraseToEnd`.
    fn eraseToEndCost(r: *Renderer, state: *CostState, s: *Screen) usize {
        return setStyleCost(r, state, .{}) + setLinkCost(state, s, .none, r.caps) + morse.cost.clearLine(.to_end);
    }

    /// The arithmetic counterpart of `writeCells`.
    fn writeCellsCost(
        r: *Renderer,
        comptime fit: Profile,
        state: *CostState,
        s: *Screen,
        row: u16,
        from: u16,
        to: u16,
        erase_tail: bool,
    ) usize {
        const caps = r.caps;
        const cells = stored.row(s, row);
        const erase_from = if (erase_tail)
            @max(from, trailingBlank(fit, cells[0 .. @as(usize, to) + 1], caps))
        else
            to + 1;
        var cost: usize = 0;
        var col = from;
        var end = to;
        while (col <= end) {
            const c = visibleAs(fit, cells[col], caps);
            if (c.isTail()) {
                col += 1;
                continue;
            }
            cost += r.moveCost(state, col, row);
            if (erase_tail and col == erase_from) {
                const blanks = end - col + 1;
                if (erases(blanks, caps)) {
                    cost += setStyleCost(r, state, .{});
                    cost += setLinkCost(state, s, .none, caps);
                    return cost + morse.cost.eraseChars(blanks);
                }
            }
            cost += setStyleCost(r, state, c.style);
            cost += setLinkCost(state, s, c.link, caps);
            const text = stored.shownText(s, &cells[col]);
            if (c.isScaled() or toldWidth(c, caps)) {
                cost += sizedTextCost(c, text, caps);
            } else cost += switch (r.landing(fit, s, row, col, c, text, caps)) {
                .plain => text.len,
                .wrapping => aegis.assert.never("a row written with wrapping off is not priced, and `landing` alone never says so"),
                .blank => 1,
                .by_codepoint => apartCost(text),
                .apart_from => |left| {
                    const at = r.apartStretch(fit, s, row, left, col, end);
                    cost += r.writeApartCost(fit, state, s, row, at);
                    col = at.past;
                    continue;
                },
                .pushed => |at| {
                    cost += r.writePushedCost(fit, state, s, row, at, col);
                    col = at.from;
                    end = at.first - 1;
                    continue;
                },
            };
            col += c.width();
            if (caps.rep and repeatable(c, text, caps)) {
                const same = sameRunLen(fit, cells, col, end, visibleAs(fit, c, caps), caps);
                if (repeats(same)) {
                    cost += morse.cost.repeatChar(same);
                    col += same;
                }
            }
            r.advanceCost(state, col, row);
        }
        return cost;
    }

    /// Advances the priced terminal state past a non-empty changed stretch.
    /// Diffable rows contain only one-column visible cells, so the last cell
    /// determines the pen and the cursor without pricing the stretch whose
    /// bytes the caller does not use.
    fn writeCellsState(r: *Renderer, comptime fit: Profile, state: *CostState, s: *Screen, row: u16, from: u16, to: u16) void {
        const caps = r.caps;
        const cells = stored.row(s, row);
        const c = visibleAs(fit, cells[to], caps);
        state.style = c.style;
        if (caps.osc8) {
            for (cells[from .. @as(usize, to) + 1]) |raw| {
                const link = visibleAs(fit, raw, caps).link;
                if (state.link != link) {
                    state.link = if (link == .none or stored.target(s, link) != null) link else .none;
                }
            }
        }
        r.advanceCost(state, to + 1, row);
    }

    /// Whether text alone already makes a bridge dearer than `limit`.
    /// Styles, links and moves can only add bytes, so this can reject a long
    /// gap before pricing any of them. REP is handled by the caller because
    /// it can make repeated text shorter than its byte lengths.
    fn textCostExceeds(comptime fit: Profile, s: *Screen, caps: Caps, row: u16, from: u16, to: u16, limit: usize) bool {
        const cells = stored.row(s, row);
        var cost: usize = 0;
        var col = from;
        while (col <= to) {
            const c = visibleAs(fit, cells[col], caps);
            if (c.isTail()) {
                col += 1;
                continue;
            }
            const text = stored.shownText(s, &cells[col]);
            cost += sizedTextCost(c, text, caps);
            if (cost > limit) return true;
            col += c.width();
        }
        return false;
    }

    /// Plans a run exactly as `runEnd` does, while counting instead of
    /// writing the candidate bridge and move.
    fn runEndCost(
        r: *Renderer,
        comptime fit: Profile,
        initial: CostState,
        s: *Screen,
        row: u16,
        col: u16,
        last: u16,
    ) u16 {
        const caps = r.caps;
        const cells = stored.row(s, row);
        const old = r.prevRow(row);
        var state = initial;

        var end = col;
        var scan: u32 = @as(u32, col) + 1;
        while (scan <= last and !visibleAs(fit, cells[scan], caps).eql(old[scan])) : (scan += 1) end = @intCast(scan);
        r.writeCellsState(fit, &state, s, row, col, end);

        while (scan <= last) {
            const gap: u16 = @intCast(scan);
            while (scan <= last and visibleAs(fit, cells[scan], caps).eql(old[scan])) : (scan += 1) {}
            if (scan > last) break;
            const next: u16 = @intCast(scan);

            var moved = state;
            var move_cost = r.moveCost(&moved, next, row);
            move_cost += r.writeCellsCost(fit, &moved, s, row, next, next, false);
            if (!caps.rep and textCostExceeds(fit, s, caps, row, gap, next, move_cost)) return end;

            var bridged = state;
            const bridge_cost = r.writeCellsCost(fit, &bridged, s, row, gap, next, false);

            if (bridge_cost > move_cost) return end;
            state = bridged;
            end = next;
            if (next == last) return end;
            scan = @as(u32, next) + 1;

            const more: u16 = @intCast(scan);
            while (scan <= last and !visibleAs(fit, cells[scan], caps).eql(old[scan])) : (scan += 1) end = @intCast(scan);
            if (scan > more) r.writeCellsState(fit, &state, s, row, more, end);
        }
        return end;
    }

    /// One row, either whole or only where it changed.
    fn emitRow(
        r: *Renderer,
        comptime fit: Profile,
        out: *Writer,
        s: *Screen,
        row: u16,
        first: u16,
        last: u16,
        whole: bool,
        stats: *Stats,
    ) Error!void {
        if (whole) return r.paintRow(fit, out, s, row, stats);
        return r.diffRow(fit, out, s, row, first, last, stats);
    }

    /// A whole row, written from an absolute position.
    fn paintRow(r: *Renderer, comptime fit: Profile, out: *Writer, s: *Screen, row: u16, stats: *Stats) Error!void {
        const cols = r.dimensions().cols;
        const cells = stored.row(s, row);
        const erase_from = trailingBlank(fit, cells, r.caps);

        if (erase_from == 0) {
            if (r.rowIsBlank(row)) return;
            try r.moveTo(out, 0, row, stats);
            try r.eraseToEnd(out, s, stats, cols);
            return;
        }
        try r.moveTo(out, 0, row, stats);
        stats.runs += 1;
        try r.writeCells(fit, out, s, row, 0, erase_from - 1, stats, true);
        if (erase_from < cols) {
            try r.moveTo(out, erase_from, row, stats);
            try r.eraseToEnd(out, s, stats, cols - erase_from);
        }
    }

    /// The cells of a row that changed, in as few runs as the cursor moves
    /// make worthwhile.
    fn diffRow(
        r: *Renderer,
        comptime fit: Profile,
        out: *Writer,
        s: *Screen,
        row: u16,
        first: u16,
        last: u16,
        stats: *Stats,
    ) Error!void {
        const caps = r.caps;
        const cols = r.dimensions().cols;
        const cells = stored.row(s, row);
        const old = r.prevRow(row);

        var col = first;
        while (col <= last) {
            if (visibleAs(fit, cells[col], caps).eql(old[col])) {
                stats.skipped += 1;
                col += 1;
                continue;
            }
            const run_end = r.runEnd(fit, s, row, col, last);

            // A run that reaches the end of the row and ends in default
            // blanks is erased rather than painted.
            const erase_from = if (run_end == cols - 1) @max(col, trailingBlank(fit, cells, caps)) else cols;
            const paint_to = if (erase_from <= run_end) erase_from else run_end + 1;

            try r.moveTo(out, col, row, stats);
            if (paint_to > col) {
                stats.runs += 1;
                try r.writeCells(fit, out, s, row, col, paint_to - 1, stats, true);
            }
            if (erase_from <= run_end) {
                try r.moveTo(out, erase_from, row, stats);
                try r.eraseToEnd(out, s, stats, cols - erase_from);
            }
            col = run_end + 1;
        }
    }

    /// Erases from the cursor to the end of the row, which is four bytes
    /// however many cells it covers.
    fn eraseToEnd(r: *Renderer, out: *Writer, s: *Screen, stats: *Stats, cells: u16) Error!void {
        try r.setStyle(out, .{}, stats);
        try r.setLink(out, s, .none, stats);
        try morse.clearLine(out, .to_end);
        stats.erased += cells;
    }

    /// Writes cells `from` to `to`, both ends inside, assuming the cursor is
    /// already at `from`.
    ///
    /// With `erase_tail`, a run of default blanks at the end of the range is
    /// erased rather than painted: it costs fewer bytes and leaves the cursor
    /// where it is, which the next move knows. Run planning turns that off so
    /// both ways across an unchanged gap arrive at the first changed cell in
    /// the same terminal state.
    ///
    /// Where the terminal has `REP`, a run of one narrow single-codepoint
    /// glyph in one style is the glyph once and a repeat count. The count
    /// has to save more than its own bytes, and it never spans a grapheme
    /// that is more than one codepoint, because what a terminal repeats
    /// after one of those is the last codepoint and not the cluster.
    fn writeCells(
        r: *Renderer,
        comptime fit: Profile,
        out: *Writer,
        s: *Screen,
        row: u16,
        from: u16,
        to: u16,
        stats: *Stats,
        erase_tail: bool,
    ) Error!void {
        const caps = r.caps;
        const cells = stored.row(s, row);
        const erase_from = if (erase_tail)
            @max(from, trailingBlank(fit, cells[0 .. @as(usize, to) + 1], caps))
        else
            to + 1;
        var col = from;
        var end = to;
        while (col <= end) {
            const c = visibleAs(fit, cells[col], caps);
            if (c.isTail()) {
                // Covered by a grapheme written elsewhere: the cell is never
                // written, and the cursor has to be put past it by hand when
                // that grapheme is on another row.
                col += 1;
                continue;
            }
            try r.moveTo(out, col, row, stats);
            if (erase_tail and col == erase_from) {
                const blanks = end - col + 1;
                if (erases(blanks, caps)) {
                    try r.setStyle(out, .{}, stats);
                    try r.setLink(out, s, .none, stats);
                    try morse.eraseChars(out, blanks);
                    stats.erased += blanks;
                    return;
                }
            }
            try r.setStyle(out, c.style, stats);
            try r.setLink(out, s, c.link, stats);
            // ASCII cells break from one another. Check the first one's
            // boundary, then send its style run together. REP keeps its own path.
            if (!caps.rep and c.shape.kind == .narrow and !c.isScaled() and c.text.isAscii() and
                joinedTo(fit, s, row, col, c, c.text.buf[0..1], caps) == null)
            {
                var bytes: [256]u8 = undefined;
                var n: usize = 0;
                while (col <= end and n < bytes.len) {
                    if (erase_tail and col == erase_from and erases(end - col + 1, caps)) break;
                    const next = visibleAs(fit, cells[col], caps);
                    if (next.shape.kind != .narrow or next.isScaled() or !next.text.isAscii() or
                        next.link != c.link or !cellmod.sameBytes(Style, &next.style, &c.style)) break;
                    bytes[n] = next.text.buf[0];
                    n += 1;
                    col += 1;
                }
                try out.writeAll(bytes[0..n]);
                stats.cells += @intCast(n);
                r.advance(col, row);
                continue;
            }
            const text = stored.shownText(s, &cells[col]);
            if (c.isScaled()) {
                try morse.textSize(out, textSizeOf(c), text);
                stats.scaled += 1;
            } else if (toldWidth(c, caps)) {
                try morse.textSize(out, textSizeOf(c), text);
                stats.told += 1;
            } else switch (r.landingUnwrapped(fit, s, row, col, c, text, caps)) {
                .plain => try out.writeAll(text),
                .wrapping => {
                    try r.wrap(out, true);
                    try out.writeAll(text);
                    try r.wrap(out, false);
                },
                .blank => try out.writeByte(' '),
                .by_codepoint => try r.writeByCodepoint(out, text),
                .apart_from => |left| {
                    const at = r.apartStretch(fit, s, row, left, col, end);
                    try r.writeApart(fit, out, s, row, at, stats);
                    col = at.past;
                    continue;
                },
                .pushed => |at| {
                    try r.writePushed(fit, out, s, row, at, col, stats);
                    // What is left of the clusters is then the last to go out.
                    col = at.from;
                    end = at.first - 1;
                    continue;
                },
            }
            stats.cells += 1;
            col += c.width();
            if (caps.rep and repeatable(c, text, caps)) {
                const same = sameRunLen(fit, cells, col, end, visibleAs(fit, c, caps), caps);
                if (repeats(same)) {
                    try morse.repeatChar(out, same);
                    stats.cells += same;
                    stats.repeated += same;
                    col += same;
                }
            }
            r.advance(col, row);
        }
    }

    /// A cluster with mode 2027 off around it (`Landing.by_codepoint`).
    fn writeByCodepoint(r: *Renderer, out: *Writer, text: []const u8) Error!void {
        r.switched = true;
        try morse.unicodeCore.set(out, false);
        try out.writeAll(text);
        try morse.unicodeCore.set(out, true);
    }

    /// Cells a terminal measuring clusters would each join to the one on its
    /// left (`Landing.apart_from`), but for the first: they are written from
    /// the last to the first. Their columns but the last one's are written
    /// blank, so nothing is left there to join; then each cell, to the left of
    /// the one before it, which joins nothing to it; and the cursor is put past
    /// them. The first goes out as it went the first time, mode 2027 off
    /// around it when that kept it from its own left neighbour. One that covers
    /// the next column while it is written (`outgrows`) would take the cell
    /// there with it, and but for the last is left blank.
    fn writeApart(r: *Renderer, comptime fit: Profile, out: *Writer, s: *Screen, row: u16, at: Stretch, stats: *Stats) Error!void {
        const caps = r.caps;
        const cells = stored.row(s, row);
        try r.moveTo(out, at.first, row, stats);
        try r.setStyle(out, visibleAs(fit, cells[at.first], caps).style, stats);
        try r.setLink(out, s, .none, stats);
        try out.splatByteAll(' ', at.last - at.first);
        r.advance(at.last, row);
        var col = at.last;
        while (true) {
            const c = visibleAs(fit, cells[col], caps);
            const text = apartText(s, at, col, c, &cells[col], caps);
            try r.moveTo(out, col, row, stats);
            try r.setStyle(out, c.style, stats);
            try r.setLink(out, s, c.link, stats);
            if (col == at.first and joinsApart(fit, s, row, col, c, text, caps)) {
                try r.writeByCodepoint(out, text);
            } else try out.writeAll(text);
            r.advance(col + c.width(), row);
            if (col == at.first) break;
            stats.cells += 1;
            stats.rejoined += 1;
            col = besideLeft(fit, cells, col, caps);
        }
        if (at.past < r.dimensions().cols) try r.moveTo(out, at.past, row, stats) else r.own_cursor = null;
    }

    /// The counted twin of `writeApart`: the same moves, pens and text from
    /// the same priced state, leaving that state where `writeApart` leaves
    /// the renderer.
    fn writeApartCost(r: *Renderer, comptime fit: Profile, state: *CostState, s: *Screen, row: u16, at: Stretch) usize {
        const caps = r.caps;
        const cells = stored.row(s, row);
        var cost = r.moveCost(state, at.first, row);
        cost += setStyleCost(r, state, visibleAs(fit, cells[at.first], caps).style);
        cost += setLinkCost(state, s, .none, caps);
        cost += at.last - at.first;
        r.advanceCost(state, at.last, row);
        var col = at.last;
        while (true) {
            const c = visibleAs(fit, cells[col], caps);
            const text = apartText(s, at, col, c, &cells[col], caps);
            cost += r.moveCost(state, col, row);
            cost += setStyleCost(r, state, c.style);
            cost += setLinkCost(state, s, c.link, caps);
            cost += if (col == at.first and joinsApart(fit, s, row, col, c, text, caps)) apartCost(text) else text.len;
            r.advanceCost(state, col + c.width(), row);
            if (col == at.first) break;
            col = besideLeft(fit, cells, col, caps);
        }
        if (at.past < r.dimensions().cols) cost += r.moveCost(state, at.past, row) else state.cursor = null;
        return cost;
    }

    /// The cells to write together with the one at `col`, which is written
    /// apart from the cell at `left`: on the left as far as each is itself
    /// written apart from the one before it, and on the right as far as the
    /// next one is, up to `end`.
    fn apartStretch(r: *const Renderer, comptime fit: Profile, s: *Screen, row: u16, left: u16, col: u16, end: u16) Stretch {
        const cells = stored.row(s, row);
        var at: Stretch = .{ .first = left, .last = col, .past = col + visibleAs(fit, cells[col], r.caps).width() };
        while (r.partedFrom(fit, s, row, at.first)) |before| at.first = before;
        while (at.past <= end and r.partedFrom(fit, s, row, at.past) != null) {
            at.last = at.past;
            at.past += visibleAs(fit, cells[at.last], r.caps).width();
        }
        return at;
    }

    /// Where the cell begins that the one at `col` is written apart from, when
    /// that is how it goes out.
    fn partedFrom(r: *const Renderer, comptime fit: Profile, s: *Screen, row: u16, col: u16) ?u16 {
        const raw = &stored.row(s, row)[col];
        return switch (r.landing(fit, s, row, col, visibleAs(fit, raw.*, r.caps), stored.shownText(s, raw), r.caps)) {
            .apart_from => |left| left,
            .plain, .wrapping, .blank, .by_codepoint, .pushed => null,
        };
    }

    /// The clusters from `at.first` to the last column, `col`, each of which
    /// is wider while it is written than its cell (`outgrows`): written one
    /// column to the left, where the last of them has the room, and then
    /// pushed right by a character inserted before them. The cells from
    /// `at.from` to `at.first` were written over, and the caller writes them
    /// again; the cursor is left at the inserted column.
    ///
    /// A terminal that keeps the cluster in two columns, selector or not,
    /// pushes half of it out of the row, and shows the column blank. None
    /// wraps, so no other row is touched.
    fn writePushed(r: *Renderer, comptime fit: Profile, out: *Writer, s: *Screen, row: u16, at: Landing.Pushed, col: u16, stats: *Stats) Error!void {
        const caps = r.caps;
        const cells = stored.row(s, row);
        const start = at.first - 1;
        if (at.from != start) {
            // Nothing is left there for the first of them to join.
            try r.moveTo(out, at.from, row, stats);
            try r.setStyle(out, .{}, stats);
            try r.setLink(out, s, .none, stats);
            try out.splatByteAll(' ', start - at.from);
            r.advance(start, row);
        }
        try r.moveTo(out, start, row, stats);
        for (cells[at.first .. @as(usize, col) + 1]) |*raw| {
            const c = visibleAs(fit, raw.*, caps);
            try r.setStyle(out, c.style, stats);
            try r.setLink(out, s, c.link, stats);
            try out.writeAll(stored.textOf(s, raw));
            stats.cells += 1;
        }
        // Where the widths may differ, the cursor may be waiting to wrap.
        r.own_cursor = if (widthsAgree(caps)) .{ .col = col, .row = row } else null;
        try r.moveTo(out, start, row, stats);
        try morse.insertChars(out, 1);
    }

    /// The counted twin of `writePushed`.
    fn writePushedCost(r: *Renderer, comptime fit: Profile, state: *CostState, s: *Screen, row: u16, at: Landing.Pushed, col: u16) usize {
        const caps = r.caps;
        const cells = stored.row(s, row);
        const start = at.first - 1;
        var cost: usize = 0;
        if (at.from != start) {
            cost += r.moveCost(state, at.from, row);
            cost += setStyleCost(r, state, .{});
            cost += setLinkCost(state, s, .none, caps);
            cost += start - at.from;
            r.advanceCost(state, start, row);
        }
        cost += r.moveCost(state, start, row);
        for (cells[at.first .. @as(usize, col) + 1]) |*raw| {
            const c = visibleAs(fit, raw.*, caps);
            cost += setStyleCost(r, state, c.style);
            cost += setLinkCost(state, s, c.link, caps);
            cost += stored.textOf(s, raw).len;
        }
        state.cursor = if (widthsAgree(caps)) .{ .col = col, .row = row } else null;
        cost += r.moveCost(state, start, row);
        return cost + morse.cost.insertChars(1);
    }

    /// How the clusters that end in the last column, `col`, go out when the
    /// one there is wider while it is written than its cell (`outgrows`), or
    /// may be on the terminal (`landingUnwrapped`):
    /// pushed there from the left, together with every such cluster beside
    /// it, or left blank where that cannot be done.
    ///
    /// It takes a column to the left that can be written after them, so a row
    /// that is nothing but such clusters, a screen one column wide among
    /// them, has none. Nor has one whose cell there is scaled, which other
    /// rows hold too, nor one where two of them would join. And where the
    /// terminal keeps such a cluster in two columns, more than one of them
    /// would run past the end of the row.
    fn pushedTo(comptime fit: Profile, s: *Screen, row: u16, col: u16, caps: Caps) Landing {
        const cells = stored.row(s, row);
        var first = col;
        while (first > 0) : (first -= 1) {
            const c = visibleAs(fit, cells[first - 1], caps);
            if (!outgrows(c, stored.shownText(s, &cells[first - 1]), caps)) break;
            if (textmod.joinsCell(stored.textOf(s, &cells[first - 1]), stored.textOf(s, &cells[first]))) return .blank;
        }
        if (first == 0 or (first != col and !widthsAgree(caps))) return .blank;
        var from = headAt(fit, cells, first - 1, caps) orelse return .blank;
        if (from == first - 1 and from > 0) {
            // They go out beside the cell before that one, and must not join it.
            if (headAt(fit, cells, from - 1, caps)) |before| {
                if (textmod.joinsCell(stored.shownText(s, &cells[before]), stored.textOf(s, &cells[first]))) from = before;
            }
        }
        return .{ .pushed = .{ .from = from, .first = first } };
    }

    /// How the cluster at `col` goes out as the terminal wraps now: as
    /// `landing` says, and in the last column of a row written with wrapping
    /// off so that its marks land there too. A terminal prints codepoint by
    /// codepoint, and the marks and selectors after the first go to the cell
    /// the cursor is waiting past. Not wrapping there is none, and one of them
    /// may give them to the cell before the last, as Ghostty does.
    fn landingUnwrapped(r: *const Renderer, comptime fit: Profile, s: *Screen, row: u16, col: u16, c: Cell, text: []const u8, caps: Caps) Landing {
        const how = r.landing(fit, s, row, col, c, text, caps);
        if (how != .plain or r.wrapping != .off or col + 1 != r.dimensions().cols or c.width() != 1) return how;
        const first = std.unicode.utf8ByteSequenceLength(text[0]) catch return how;
        if (first == text.len) return how;
        // One column for every terminal: it has the room, and wraps nothing.
        if (!c.shape.drift) return .wrapping;
        // Where it cannot be pushed there, it goes without its marks at worst.
        const pushed = pushedTo(fit, s, row, col, caps);
        return if (pushed == .blank) .plain else pushed;
    }

    /// How the cluster at `col` goes out so that it lands in its own cell.
    fn landing(r: *const Renderer, comptime fit: Profile, s: *Screen, row: u16, col: u16, c: Cell, text: []const u8, caps: Caps) Landing {
        if (col + 1 == r.dimensions().cols and outgrows(c, text, caps)) return pushedTo(fit, s, row, col, caps);
        if (r.marksApart(c, text)) return .by_codepoint;
        const left = joinedTo(fit, s, row, col, c, text, caps) orelse return .plain;
        if (apartFits(c, text, caps)) return .by_codepoint;
        // One that would join a blank as well: no order of writing keeps it
        // apart.
        if (textmod.joinsCell(" ", text)) return .plain;
        const lc = visibleAs(fit, stored.row(s, row)[left], caps);
        if (lc.isTail() or lc.isScaled()) return .plain;
        return .{ .apart_from = left };
    }

    /// Whether a cluster goes out with mode 2027 off around it: a base and
    /// the marks that combine with it, in the one column of a screen one
    /// column wide, on a terminal measuring clusters.
    ///
    /// A terminal measuring clusters decides whether a codepoint joins the
    /// cell before the cursor or the one under it, and the one under it is
    /// only taken when the cursor is past the first column: after the base
    /// fills the only column, the cursor waits there to wrap, and one such
    /// terminal (Ghostty, whose grid the conformance build reads) drops the
    /// mark that follows rather than join it. Measuring by codepoint, a
    /// terminal joins a codepoint of no width to the cell under a cursor
    /// waiting to wrap, so the cluster is written that way. Only clusters
    /// that are nothing but a base and codepoints of no width to either
    /// measure qualify: anything else would take a cell of its own measured
    /// by codepoint, and wrap.
    fn marksApart(r: *const Renderer, c: Cell, text: []const u8) bool {
        const caps = r.caps;
        if (r.dimensions().cols != 1 or caps.width_method != .unicode) return false;
        if (c.isScaled() or c.width() != 1 or text.len < 2) return false;
        const codepoints = std.unicode.utf8CountCodepoints(text) catch return false;
        if (codepoints < 2) return false;
        return textmod.combinesOnly(text) and codepointsWidth(text, caps) == 1;
    }

    /// The last column of the run starting at `col`.
    ///
    /// At every unchanged gap, both continuing the run and moving to the
    /// next changed cell are counted exactly. Including that changed cell
    /// makes the two candidates meet with the same style, link and cursor,
    /// so the cheaper choice cannot make a later choice dearer.
    fn runEnd(
        r: *Renderer,
        comptime fit: Profile,
        s: *Screen,
        row: u16,
        col: u16,
        last: u16,
    ) u16 {
        const state: CostState = .{ .style = r.style, .link = r.link, .cursor = r.own_cursor };
        return r.runEndCost(fit, state, s, row, col, last);
    }

    /// Copies a row's conservative damage span into the previous frame.
    fn commitRow(r: *Renderer, comptime fit: Profile, s: *const Screen, row: u16, first: u16, last: u16) void {
        const caps = r.caps;
        const cells = stored.row(s, row)[first .. @as(usize, last) + 1];
        const row_start = @as(usize, row) * r.dimensions().cols;
        const old = r.prev[row_start + first .. row_start + @as(usize, last) + 1];
        if (heldAs(fit, caps)) {
            @memcpy(old, cells);
            return;
        }
        for (cells, old) |c, *o| o.* = visibleAs(fit, c, caps);
    }

    /// Whether the previous frame's row is already blank in the default
    /// style, in which case erasing it writes nothing.
    fn rowIsBlank(r: *const Renderer, row: u16) bool {
        for (r.prevRow(row)) |c| if (!c.isBlankIn(.{})) return false;
        return true;
    }

    //=====================================================================
    // The terminal's state: style, link, cursor.
    //=====================================================================

    /// Writes the shortest SGR between the style the terminal is in and the
    /// one it should be in.
    fn setStyle(r: *Renderer, out: *Writer, to: Style, stats: *Stats) Error!void {
        if (cellmod.sameBytes(Style, &r.style, &to)) return;
        const from = r.style;
        const at = r.styleCache().lookup(from, to);
        if (at.sequence()) |sequence| {
            try out.writeAll(sequence);
        } else {
            var bytes: [StyleSequenceCache.max_len]u8 = undefined;
            var fixed: Writer = .fixed(&bytes);
            morse.diffStyle(&fixed, from, to) catch {
                try morse.diffStyle(out, from, to);
                r.style = to;
                stats.styles += 1;
                return;
            };
            const sequence = fixed.buffered();
            r.styleCache().put(at, from, to, sequence);
            try out.writeAll(sequence);
        }
        r.style = to;
        stats.styles += 1;
    }

    /// Opens, closes or swaps the OSC 8 link the terminal has open.
    fn setLink(
        r: *Renderer,
        out: *Writer,
        s: *const Screen,
        to: Link,
        stats: *Stats,
    ) Error!void {
        if (!r.caps.osc8 or r.link == to) return;
        if (to == .none) {
            try morse.hyperlinkEnd(out);
        } else {
            const t = stored.target(s, to) orelse {
                try morse.hyperlinkEnd(out);
                r.link = .none;
                stats.links += 1;
                return;
            };
            r.linked = true;
            try morse.hyperlinkStart(out, t.uri, if (t.params.len == 0) null else t.params);
        }
        r.link = to;
        stats.links += 1;
    }

    /// Records that the cursor moved to `col` by having written a cell. A
    /// write that filled the last column leaves the terminal holding a wrap,
    /// which is a state no arithmetic should be done from.
    fn advance(r: *Renderer, col: u16, row: u16) void {
        if (col >= r.dimensions().cols) {
            r.own_cursor = null;
        } else {
            r.own_cursor = .{ .col = col, .row = row };
        }
    }

    /// The arithmetic counterpart of `advance`.
    fn advanceCost(r: *Renderer, state: *CostState, col: u16, row: u16) void {
        if (col >= r.dimensions().cols) {
            state.cursor = null;
        } else {
            state.cursor = .{ .col = col, .row = row };
        }
    }

    /// The arithmetic counterpart of `moveTo`, including the style reset a
    /// saved-origin restore performs in inline mode.
    fn moveCost(r: *Renderer, state: *CostState, col: u16, row: u16) usize {
        const there: Point = .{ .col = col, .row = row };
        if (state.cursor) |at| {
            if (at.col == col and at.row == row) return 0;
        }

        const cost: usize = if (r.region != null) region: {
            const origin: Point = .{ .col = 0, .row = 0 };
            const from_origin = plan(origin, there, .region, r.caps.hpa);
            const via_origin = morse.cost.cursorRestore() + if (col == 0 and row == 0) 0 else from_origin.cost;
            if (state.cursor) |at| {
                const direct = plan(at, there, .region, r.caps.hpa);
                if (direct.cost <= via_origin) break :region direct.cost;
            }
            state.style = .{};
            break :region via_origin;
        } else if (state.cursor) |at|
            plan(at, there, .screen, r.caps.hpa).cost
        else
            absoluteCost(there);
        state.cursor = there;
        return cost;
    }

    /// Puts the cursor at a place in the fewest bytes.
    fn moveTo(r: *Renderer, out: *Writer, col: u16, row: u16, stats: *Stats) Error!void {
        const there: Point = .{ .col = col, .row = row };
        if (r.own_cursor) |at| {
            if (at.col == col and at.row == row) return;
        }
        if (r.region != null) {
            try r.moveWithin(out, there);
        } else if (r.own_cursor) |at| {
            try writeMove(out, at, there, r.caps.hpa);
        } else {
            try morse.cursorTo(out, .{ .row = row + 1, .col = col + 1 });
        }
        r.own_cursor = there;
        stats.moves += 1;
    }

    /// A move in inline mode, where no row of the terminal is known by
    /// number: the cheaper of a relative move from where the cursor is and a
    /// restore to the saved origin followed by a relative move from there.
    fn moveWithin(r: *Renderer, out: *Writer, to: Point) Error!void {
        const origin: Point = .{ .col = 0, .row = 0 };
        const from_origin = plan(origin, to, .region, r.caps.hpa);
        const via_origin = morse.cost.cursorRestore() + if (to.col == 0 and to.row == 0) 0 else from_origin.cost;
        if (r.own_cursor) |at| {
            const direct = plan(at, to, .region, r.caps.hpa);
            if (direct.cost <= via_origin) {
                try emitMove(out, at, to, direct.choice);
                return;
            }
        }
        try r.home(out);
        if (to.col == 0 and to.row == 0) return;
        try emitMove(out, origin, to, from_origin.choice);
    }

    /// The mouse pointer's shape, and the cursor, its shape and its
    /// visibility, settled at the end of the frame.
    fn finishCursor(r: *Renderer, out: *Writer, s: *const Screen) Error!void {
        var ignored: Stats = .{};
        if (!r.pointer.is(s.pointer)) {
            if (s.pointer) |shape| {
                r.cleanup.pointer_shape = true;
                try morse.pointerShape(out, shape);
            } else try morse.pointerShapeReset(out);
            r.pointer = .{ .known = s.pointer };
        }
        if (!s.cursor.visible) {
            if (r.shown != false) {
                try morse.cursorVisible.set(out, false);
                r.shown = false;
            }
            return;
        }
        if (r.shape != s.cursor.shape) {
            r.cleanup.cursor_shape = true;
            try morse.cursorShape(out, s.cursor.shape);
            r.shape = s.cursor.shape;
        }
        try r.moveTo(
            out,
            @min(s.cursor.col, r.dimensions().cols -| 1),
            @min(s.cursor.row, r.dimensions().rows -| 1),
            &ignored,
        );
        if (r.shown != true) {
            try morse.cursorVisible.set(out, true);
            r.shown = true;
        }
    }
};

//=========================================================================
// The pieces the renderer's methods are made of.
//=========================================================================

/// What a renderer knows of the mouse pointer: the shape a frame gave it,
/// null for the one the user has, or nothing, after a frame that failed. Kept
/// only by `Renderer`.
pub const PointerState = union(enum) {
    known: ?morse.PointerShape,
    unknown,

    fn is(state: PointerState, shape: ?morse.PointerShape) bool {
        return switch (state) {
            .known => |known| std.meta.eql(known, shape),
            .unknown => false,
        };
    }
};

/// What a renderer knows of mode 7, whether the terminal wraps. Kept only by
/// `Renderer` (`Renderer.wrap`).
pub const Wrapping = enum {
    /// Never turned off, or on again in bytes the terminal has.
    on,
    /// Off, while a row that may run over is written.
    off,
    /// On again, in bytes the terminal may not have got: one cut before them
    /// is off, and `Renderer.endCut` turns it on.
    unsent,
};

/// The terminal state carried through an arithmetic price.
const CostState = struct {
    style: Style,
    link: Link,
    cursor: ?Point,
};

/// Constructed SGR transitions. Formatting colour parameters is much more
/// work than copying the result, and real interfaces draw from a small style
/// vocabulary even when adjacent pairs are varied. Several transitions share
/// each bucket so recurring RGB pairs do not evict one another on a collision.
/// Kept only by `Renderer`: its fields are internal.
pub const StyleSequenceCache = struct {
    const count = 1024;
    const ways = 16;
    const max_len = 128;
    /// One constructed transition, from one style to another.
    pub const Entry = struct {
        from: Style = .{},
        to: Style = .{},
        bytes: [max_len]u8 = undefined,
        len: u8 = 0,
        cost: u8 = 0,
        valid: bool = false,
        cost_valid: bool = false,
    };

    entries: [count]Entry = @splat(.{}),

    victims: [count / ways]u4 = @splat(0),

    fn bucket(from: Style, to: Style) usize {
        var hash = (styleHash(from) *% 0x9e3779b185ebca87) ^ (styleHash(to) *% 0xc2b2ae3d27d4eb4f);
        hash ^= hash >> 33;
        hash *%= 0xff51afd7ed558ccd;
        hash ^= hash >> 33;
        return @intCast(hash & (count / ways - 1));
    }

    /// Where a transition is kept, or where it is to be: what one look
    /// through its bucket finds, good until the cache is next filled.
    const Slot = struct {
        entry: *Entry,
        /// Whether the entry is this transition's already.
        found: bool,

        /// The bytes of the transition, when they are kept.
        fn sequence(at: Slot) ?[]const u8 {
            if (!at.found or !at.entry.valid) return null;
            return at.entry.bytes[0..at.entry.len];
        }

        /// What the transition costs, when that is kept.
        fn price(at: Slot) ?usize {
            if (!at.found or !at.entry.cost_valid) return null;
            return at.entry.cost;
        }
    };

    /// The entry holding a transition, or the one it goes in: the bucket's
    /// first empty one, or its next to be given up. Entries are filled in
    /// order and never emptied, so nothing is kept past an empty one.
    fn lookup(cache: *StyleSequenceCache, from: Style, to: Style) Slot {
        const index = bucket(from, to);
        const entries = cache.entries[index * ways ..][0..ways];
        for (entries) |*held| {
            if (builtin.is_test) _ = test_access.styles_visited.fetchAddWrapping(.fromRaw(1), .monotonic);
            if (!held.valid and !held.cost_valid) return .{ .entry = held, .found = false };
            if (matches(held, from, to)) return .{ .entry = held, .found = true };
        }
        return .{ .entry = &entries[cache.victims[index]], .found = false };
    }

    /// The entry of `at` for a transition to be written in. One that held
    /// another is given up, and the bucket's next is the next to be.
    fn take(cache: *StyleSequenceCache, at: Slot, from: Style, to: Style) *Entry {
        if (!at.found and (at.entry.valid or at.entry.cost_valid)) cache.victims[bucket(at.entry.from, at.entry.to)] +%= 1;
        at.entry.from = from;
        at.entry.to = to;
        return at.entry;
    }

    /// A cheap index for the fixed-layout style. Equality is still checked
    /// on every hit, so a collision changes only how often a cost is rebuilt.
    fn styleHash(style: Style) u64 {
        const bytes = std.mem.asBytes(&style);
        comptime aegis.assert.invariant(@sizeOf(Style) == 22, "@sizeOf(Style) == 22");
        return (std.mem.readInt(u64, bytes[0..8], .little) *% 0x9e3779b185ebca87) ^
            (std.mem.readInt(u64, bytes[8..16], .little) *% 0xc2b2ae3d27d4eb4f) ^
            (@as(u64, std.mem.readInt(u32, bytes[16..20], .little)) *% 0x165667b19e3779f9) ^
            (@as(u64, std.mem.readInt(u16, bytes[20..22], .little)) *% 0x85ebca77c2b2ae63);
    }

    fn put(cache: *StyleSequenceCache, at: Slot, from: Style, to: Style, sequence: []const u8) void {
        aegis.assert.invariant(sequence.len <= max_len, "sequence.len <= max_len");
        const held = cache.take(at, from, to);
        @memcpy(held.bytes[0..sequence.len], sequence);
        held.len = @intCast(sequence.len);
        held.cost = @intCast(sequence.len);
        held.valid = true;
        held.cost_valid = true;
    }

    fn putCost(cache: *StyleSequenceCache, at: Slot, from: Style, to: Style, cost: usize) void {
        aegis.assert.invariant(cost <= max_len, "cost <= max_len");
        const held = cache.take(at, from, to);
        held.cost = @intCast(cost);
        held.valid = false;
        held.cost_valid = true;
    }

    fn matches(found: *const Entry, from: Style, to: Style) bool {
        return cellmod.sameBytes(Style, &found.from, &from) and cellmod.sameBytes(Style, &found.to, &to);
    }
};

fn setStyleCost(r: *Renderer, state: *CostState, to: Style) usize {
    if (cellmod.sameBytes(Style, &state.style, &to)) return 0;
    const from = state.style;
    const at = r.styleCache().lookup(from, to);
    const n = at.price() orelse cost: {
        const computed = morse.cost.diffStyle(from, to);
        r.styleCache().putCost(at, from, to, computed);
        break :cost computed;
    };
    state.style = to;
    return n;
}

/// The OSC 8 transition cost, including the target strings for an open.
fn setLinkCost(state: *CostState, s: *const Screen, to: Link, caps: Caps) usize {
    if (!caps.osc8 or state.link == to) return 0;
    if (to == .none) {
        state.link = .none;
        return morse.cost.hyperlinkEnd();
    }
    const target = stored.target(s, to) orelse {
        state.link = .none;
        return morse.cost.hyperlinkEnd();
    };
    state.link = to;
    return morse.cost.hyperlinkStart(target.uri, linkParams(target.params));
}

/// The params an OSC 8 open is written with: none rather than an empty
/// list.
fn linkParams(params: []const u8) ?[]const u8 {
    return if (params.len == 0) null else params;
}

/// Whether a run of `blanks` default blanks goes out erased, `CSI n X`: the
/// terminal has it, and it is shorter than a byte a blank.
fn erases(blanks: u32, caps: Caps) bool {
    return caps.ech and blanks > morse.cost.eraseChars(blanks);
}

/// Whether `same` more copies of a one-byte-or-more glyph are shorter as
/// `CSI n b` than as the cells themselves, counted at a byte a cell.
fn repeats(same: u16) bool {
    return same > morse.cost.repeatChar(same);
}

/// The OSC 66 metadata a scaled or width-told cell is written with.
fn textSizeOf(c: Cell) morse.TextSize {
    return if (c.isScaled())
        .{ .scale = c.shape.scale, .width = c.glyphWidth() }
    else
        .{ .width = c.glyphWidth() };
}

/// The bytes a cell's text goes out in: inside OSC 66 when it is scaled or
/// its width is told, and as itself otherwise.
fn sizedTextCost(c: Cell, text: []const u8, caps: Caps) usize {
    if (c.isScaled() or toldWidth(c, caps)) return morse.cost.textSize(textSizeOf(c), text);
    return text.len;
}

/// A cluster with mode 2027 off and on again around it.
fn apartCost(text: []const u8) usize {
    const core = morse.unicodeCore.number;
    return morse.cost.setMode(core, false) + text.len + morse.cost.setMode(core, true);
}

/// What the scroll detection needs of a renderer, and
/// nothing a program reaches: `Renderer` is re-exported, this file's own
/// declarations are not, so these are the package's and not its API.
pub const internal = struct {
    /// `Renderer.leave`, flushed. A failure leaves the renderer entered, so
    /// that `Tty.restore` can undo it still.
    pub fn leaveFlushed(r: *Renderer, out: *Writer) Renderer.Error!void {
        const entered = r.own_entered;
        const region = r.region;
        const shape = r.shape;
        const pointer = r.pointer;
        const cleanup = r.cleanup;
        const written = r.own_written;
        errdefer {
            r.own_entered = entered;
            r.region = region;
            r.shape = shape;
            r.pointer = pointer;
            r.cleanup = cleanup;
            r.own_written = written;
        }
        try r.leave(out);
        try out.flush();
    }

    /// Before modes are changed through a writer that only collects: what the
    /// way out undoes now, it undoes until `sent` says the terminal has the
    /// change. A mode turned off in memory is on in the terminal until then.
    pub fn hold(r: *Renderer) void {
        r.unsent.add(r.cleanup);
    }

    /// The terminal has everything the renderer wrote.
    pub fn sent(r: *Renderer) void {
        r.unsent = .{};
        if (r.wrapping == .unsent) r.wrapping = .on;
        if (!r.cut) r.linked = false;
    }

    /// The terminal may have got a part of something this renderer did not
    /// see fail: `endUnfinished`, `leave` and the next frame end it.
    pub fn noteCut(r: *Renderer) void {
        r.cut = true;
    }

    /// Ends what the terminal may have got only a part of (`Renderer.endCut`),
    /// for one who writes before the next frame or `leave` does.
    pub fn endUnfinished(r: *Renderer, out: *Writer) Writer.Error!void {
        return r.endCut(out);
    }

    /// `Renderer.leave` for a terminal that may have got only a part of what
    /// was written, cut anywhere: it undoes what the terminal may have on,
    /// whether or not the command that turned it off was written since `hold`.
    pub fn leaveUnsent(r: *Renderer, out: *Writer) Renderer.Error!void {
        r.cleanup.add(r.unsent);
        r.unsent = .{};
        r.cut = true;
        return r.leave(out);
    }

    pub fn resizePrepared(r: *Renderer, prepared: *Renderer) void {
        r.resizePrepared(prepared);
    }
    pub fn prepare(gpa: Allocator, size: Size) Allocator.Error!Renderer {
        return Renderer.prepare(gpa, size);
    }

    pub fn prevRow(r: *const Renderer, row: u16) []const Cell {
        return r.prevRow(row);
    }
    pub fn shiftPrev(r: *Renderer, top: u16, bottom: u16, distance: u16, up: bool) void {
        r.shiftPrev(top, bottom, distance, up);
    }
    pub fn hideForWrite(r: *Renderer, out: *Writer) Renderer.Error!void {
        return r.hideForWrite(out);
    }
    pub fn setStyle(r: *Renderer, out: *Writer, to: Style, stats: *Renderer.Stats) Renderer.Error!void {
        return r.setStyle(out, to, stats);
    }
    pub fn setLink(r: *Renderer, out: *Writer, s: *Screen, to: Link, stats: *Renderer.Stats) Renderer.Error!void {
        return r.setLink(out, s, to, stats);
    }
};

/// Whether every cell is shown exactly as the grid holds it, so a row can be
/// compared and remembered as memory rather than cell by cell through
/// `visible`.
pub fn shownAsHeld(caps: Caps) bool {
    return switch (caps.colorProfile()) {
        inline else => |fit| heldAs(fit, caps),
    };
}

/// `shownAsHeld` for a colour profile fixed at compile time: a fitted colour
/// is not shown as it is held.
pub fn heldAs(comptime fit: Profile, caps: Caps) bool {
    return fit == .rgb and caps.osc8 and caps.scaled_text and !caps.legacy_sgr;
}

/// What a frame's colours are fitted to: the profile, and the slots only
/// where the profile matches against them.
/// Kept only by `Renderer`: its fields are internal.
pub const ColorFit = struct {
    profile: morse.Color.Profile,
    slots: ?morse.Color.Slots,

    fn of(caps: Caps) ColorFit {
        const profile = caps.colorProfile();
        const slots = if (profile == .ansi) caps.slot_colors else null;
        return .{ .profile = profile, .slots = if (slots) |known| known.* else null };
    }

    fn eql(a: ColorFit, b: ColorFit) bool {
        if (a.profile != b.profile) return false;
        const x = a.slots orelse return b.slots == null;
        const y = b.slots orelse return false;
        return std.mem.eql(u8, std.mem.asBytes(&x), std.mem.asBytes(&y));
    }
};

/// A cell as the terminal will actually show it.
///
/// A link on a terminal with no OSC 8 is not a difference worth a byte, so
/// it is not one the previous frame records either. On a terminal without
/// the text sizing protocol a scaled grapheme is drawn at its own size and
/// the rest of its block is blank, so that is what the cells become. And a
/// colour is the one the terminal shows, fitted to `Caps.colorProfile`: two
/// colours it shows the same are the same cell, and the fitted one is what
/// is written. So with an underline on a terminal that has only the plain one
/// (`Caps.legacy_sgr`).
pub fn visible(c: Cell, caps: Caps) Cell {
    return switch (caps.colorProfile()) {
        inline else => |fit| visibleAs(fit, c, caps),
    };
}

/// `visible` for a colour profile fixed at compile time, which is how the
/// render pass calls it: the profile is worked out once a frame and the pass
/// is compiled once per profile, so under `.rgb` this is the comparison it
/// was before colours were fitted, with nothing added.
pub fn visibleAs(comptime fit: Profile, c: Cell, caps: Caps) Cell {
    var out = c;
    if (fit != .rgb) out.style = c.style.fit(fit, caps.slot_colors);
    if (caps.legacy_sgr) {
        if (out.style.underline != .none) out.style.underline = .single;
        out.style.underline_color = .default;
    }
    if (!caps.osc8) out.link = .none;
    if (!caps.scaled_text and c.isScaled()) {
        if (c.isTail()) return .blank(out.style);
        out.shape.scale = 0;
    }
    return out;
}

/// Where the run of default blanks at the end of a row starts, or the row's
/// width when it does not end in one.
fn trailingBlank(comptime fit: Profile, cells: []const Cell, caps: Caps) u16 {
    var i: u16 = @intCast(cells.len);
    while (i > 0 and visibleAs(fit, cells[i - 1], caps).isBlankIn(.{})) i -= 1;
    return i;
}

/// Whether the terminal and this package cannot disagree about a cluster's
/// width: because the terminal measures clusters the way this package does,
/// or because every cluster they could disagree about is written with its
/// width stated.
fn widthsAgree(caps: Caps) bool {
    return switch (caps.width_method) {
        .unicode => true,
        .wcwidth, .explicit => caps.explicit_width,
    };
}

/// Whether a cell goes out through the text sizing protocol with its width
/// stated.
///
/// Under `.explicit` that is every cluster a width model could measure at
/// all differently, which is everything but printable ASCII. Under
/// `.wcwidth` it is only the clusters the two models disagree about, since
/// the rest the terminal measures the way this package did. Under
/// `.unicode` the terminal already agrees, and stating a width would cost
/// eleven bytes a cluster for nothing.
fn toldWidth(c: Cell, caps: Caps) bool {
    if (!caps.explicit_width) return false;
    return switch (caps.width_method) {
        .unicode => false,
        .wcwidth => c.shape.drift,
        .explicit => !c.text.isAscii(),
    };
}

/// Whether `REP` may stand in for further copies of a cell: one column, one
/// codepoint, and measured the same way by every width model. Not one whose
/// width is told: its text goes inside a control string, and what `REP` does
/// after a part of a control function ECMA-48 (8.3.103) leaves undefined.
fn repeatable(c: Cell, text: []const u8, caps: Caps) bool {
    if (c.width() != 1 or c.shape.drift or toldWidth(c, caps)) return false;
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return false;
    if (len != text.len) return false;
    // A repeat prints the codepoint again, and a terminal measuring clusters
    // would join a spacing mark, say, to the copy before it.
    return caps.width_method != .unicode or !textmod.joinsCell(text, text);
}

/// Whether a cluster goes out with mode 2027 off around it because a
/// terminal measuring clusters would join it to the cell on its left.
///
/// Such a terminal joins by position: printing a codepoint, it runs the
/// break rules over what the cell to the left of the cursor holds, and
/// where there is no break the codepoint goes into that cell
/// (`textmod.joinsCell`). A regional indicator beside another, a skin-tone
/// modifier beside the emoji it modifies, a spacing mark beside anything:
/// cells this package keeps apart would be one on the terminal. With mode
/// 2027 off the terminal measures by codepoint and joins only codepoints of
/// no width, so the cluster lands in a cell of its own -- the same cell,
/// for the clusters that qualify: nothing after the first codepoint takes a
/// column measured by codepoint, and the width comes out the same either
/// way. The left cell is what the terminal holds there: this row is written
/// from left to right, so it is the cell as this frame has it.
fn joinsApart(comptime fit: Profile, s: *Screen, row: u16, col: u16, c: Cell, text: []const u8, caps: Caps) bool {
    _ = joinedTo(fit, s, row, col, c, text, caps) orelse return false;
    return apartFits(c, text, caps);
}

/// Whether a cluster keeps its cell measured by codepoint: nothing after
/// its first codepoint takes a column, so mode 2027 off leaves it where it
/// is (`joinsApart`).
fn apartFits(c: Cell, text: []const u8, caps: Caps) bool {
    return textmod.combinesOnly(text) and codepointsWidth(text, caps) == c.width();
}

/// The columns the terminal gives a cluster with mode 2027 off.
fn codepointsWidth(text: []const u8, caps: Caps) u16 {
    return textmod.graphemeWidth(text, .{ .method = .wcwidth, .ambiguous = caps.ambiguous });
}

/// Whether a cluster of one column begins with a codepoint of two: a
/// character with both presentations and the selector for its text one, a
/// watch and U+FE0E. A terminal prints codepoint by codepoint, so the
/// character covers the next column, or wraps from the last one, before the
/// selector narrows it. Where the width is told, none does.
fn outgrows(c: Cell, text: []const u8, caps: Caps) bool {
    if (!c.shape.drift or c.width() != 1 or c.isScaled() or toldWidth(c, caps)) return false;
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return false;
    return len < text.len and codepointsWidth(text[0..len], caps) > 1;
}

/// Cells written together from the last to the first (`Renderer.writeApart`):
/// the columns the first and the last begin at, and the one after them.
const Stretch = struct { first: u16, last: u16, past: u16 };

/// What the cell at `col` of such a stretch is written with: its text, or a
/// space for one that would cover the column of the cell after it.
fn apartText(s: *Screen, at: Stretch, col: u16, c: Cell, raw: *const Cell, caps: Caps) []const u8 {
    if (col == at.last) return stored.shownText(s, raw);
    const text = stored.textOf(s, raw);
    return if (outgrows(c, text, caps)) " " else text;
}

/// Where the cell begins that is beside the one at `col`, in a stretch of
/// which `col` is not the first.
fn besideLeft(comptime fit: Profile, cells: []const Cell, col: u16, caps: Caps) u16 {
    return headAt(fit, cells, col - 1, caps) orelse aegis.assert.never("a cell is not written apart from a scaled one");
}

/// Where the cell that covers `col` begins, or null when it is a scaled one.
fn headAt(comptime fit: Profile, cells: []const Cell, col: u16, caps: Caps) ?u16 {
    const c = visibleAs(fit, cells[col], caps);
    if (c.isScaled()) return null;
    return if (c.isTail()) col - 1 else col;
}

/// Where the cell begins that a terminal measuring clusters would join the
/// cluster at `col` to, when it would.
fn joinedTo(comptime fit: Profile, s: *Screen, row: u16, col: u16, c: Cell, text: []const u8, caps: Caps) ?u16 {
    if (caps.width_method != .unicode or col == 0) return null;
    if (c.isScaled() or c.width() == 0) return null;
    const cells = stored.row(s, row);
    var left = col - 1;
    // The covered column of a wide cluster: the cluster is in its head.
    if (visibleAs(fit, cells[left], caps).isTail() and left > 0) left -= 1;
    const held = stored.shownText(s, &cells[left]);
    if (!textmod.joinsCell(held, text)) return null;
    return left;
}

/// How a cluster is written so that the terminal shows it in a cell of its
/// own.
const Landing = union(enum) {
    /// As it is.
    plain,
    /// With wrapping on around it, in a row written with it off
    /// (`Renderer.landingUnwrapped`).
    wrapping,
    /// As a space: a cluster in the last column that no order of writing
    /// lands there (`Renderer.pushedTo`).
    blank,
    /// With mode 2027 off around it (`Renderer.marksApart`, `joinsApart`).
    by_codepoint,
    /// Where nothing is left of it to join, and the cell on its left, which
    /// begins at this column, after it (`Renderer.writeApart`), with the cells
    /// beside them that go out so too: a flag beside
    /// a lone indicator. Measured by codepoint, such a cluster takes more
    /// columns than its cell, so mode 2027 off cannot keep the two apart. A
    /// left cell written with a scale joins nothing.
    apart_from: u16,
    /// One column to the left and then pushed right
    /// (`Renderer.writePushed`): a cluster in the last column that is wider
    /// while it is written, or may be.
    pushed: Pushed,

    const Pushed = struct {
        /// The first column to write again after them.
        from: u16,
        /// The first of the clusters that end in the last column.
        first: u16,
    };
};

/// How many cells from `col` show exactly `same`, stopping at `to`.
fn sameRunLen(comptime fit: Profile, cells: []const Cell, col: u16, to: u16, same: Cell, caps: Caps) u16 {
    var n: u16 = 0;
    var i: u32 = col;
    while (i <= to and visibleAs(fit, cells[i], caps).eql(same)) : (i += 1) n += 1;
    return n;
}

/// The bytes an absolute move costs: `CSI row ; col H`.
fn absoluteCost(to: Point) usize {
    return morse.cost.cursorTo(.{ .row = @as(u32, to.row) + 1, .col = @as(u32, to.col) + 1 });
}

/// Writes the cheapest sequence that moves the cursor from `at` to `to` on
/// a screen whose rows are known by number.
///
/// Every candidate is costed in bytes and the shortest wins; an absolute move
/// is the tie-break, because it is the one that is right whatever the
/// terminal did with the last one. `hpa` says a move may name a column alone.
fn writeMove(out: *Writer, at: Point, to: Point, hpa: bool) Writer.Error!void {
    try emitMove(out, at, to, plan(at, to, .screen, hpa).choice);
}

/// What the cursor's rows are counted against.
const Addressing = enum {
    /// The terminal's own rows, so an absolute move is available.
    screen,
    /// A saved origin, so only relative moves, and absolute columns where
    /// the terminal has them.
    region,
};

/// The cheapest move from `at` to `to`, and what it costs. Without `hpa` no
/// move names a column alone, and every pair of places still has one that
/// does not.
fn plan(at: Point, to: Point, addressing: Addressing, hpa: bool) struct { choice: Move, cost: usize } {
    var best: usize = std.math.maxInt(usize);
    var choice: Move = .absolute;
    if (addressing == .screen) best = absoluteCost(to);

    if (at.row == to.row) {
        if (to.col == 0) best = pick(&choice, .carriage_return, 1, best);
        if (hpa) best = pick(&choice, .column, morse.cost.cursorColumn(@as(u32, to.col) + 1), best);
        if (to.col > at.col) {
            best = pick(&choice, .right, morse.cost.cursorRight(to.col - at.col), best);
        } else if (to.col < at.col) {
            best = pick(&choice, .left, morse.cost.cursorLeft(at.col - to.col), best);
            best = pick(&choice, .backspace, at.col - to.col, best);
        }
    } else if (at.col == to.col) {
        if (addressing == .screen) {
            best = pick(&choice, .row, morse.cost.cursorRow(@as(u32, to.row) + 1), best);
        }
        if (to.row > at.row) {
            best = pick(&choice, .down, morse.cost.cursorDown(to.row - at.row), best);
        } else {
            best = pick(&choice, .up, morse.cost.cursorUp(at.row - to.row), best);
        }
    } else if (to.col == 0) {
        if (to.row > at.row) {
            best = pick(&choice, .next_line, morse.cost.cursorNextLine(to.row - at.row), best);
        } else {
            best = pick(&choice, .prev_line, morse.cost.cursorPrevLine(at.row - to.row), best);
        }
    } else if (addressing == .region) {
        // No absolute move to fall back on, so the move is two: the row,
        // then the column, by whichever pair is shorter.
        const down = to.row > at.row;
        const vertical = if (down) morse.cost.cursorDown(to.row - at.row) else morse.cost.cursorUp(at.row - to.row);
        const next = if (down) morse.cost.cursorNextLine(to.row - at.row) else morse.cost.cursorPrevLine(at.row - to.row);
        const column = morse.cost.cursorColumn(@as(u32, to.col) + 1);
        const right = morse.cost.cursorRight(to.col);
        if (hpa) best = pick(&choice, if (down) .down_then_column else .up_then_column, vertical + column, best);
        best = pick(&choice, if (down) .next_line_then_right else .prev_line_then_right, next + right, best);
    }
    return .{ .choice = choice, .cost = best };
}

/// Writes one planned move.
fn emitMove(out: *Writer, at: Point, to: Point, choice: Move) Writer.Error!void {
    switch (choice) {
        .absolute => try morse.cursorTo(out, .{ .row = to.row + 1, .col = to.col + 1 }),
        .carriage_return => try out.writeByte('\r'),
        .column => try morse.cursorColumn(out, to.col + 1),
        .row => try morse.cursorRow(out, to.row + 1),
        .right => try morse.cursorRight(out, to.col - at.col),
        .left => try morse.cursorLeft(out, at.col - to.col),
        .backspace => try out.splatByteAll(8, at.col - to.col),
        .up => try morse.cursorUp(out, at.row - to.row),
        .down => try morse.cursorDown(out, to.row - at.row),
        .next_line => try morse.cursorNextLine(out, to.row - at.row),
        .prev_line => try morse.cursorPrevLine(out, at.row - to.row),
        .down_then_column => {
            try morse.cursorDown(out, to.row - at.row);
            try morse.cursorColumn(out, to.col + 1);
        },
        .up_then_column => {
            try morse.cursorUp(out, at.row - to.row);
            try morse.cursorColumn(out, to.col + 1);
        },
        .next_line_then_right => {
            try morse.cursorNextLine(out, to.row - at.row);
            try morse.cursorRight(out, to.col);
        },
        .prev_line_then_right => {
            try morse.cursorPrevLine(out, at.row - to.row);
            try morse.cursorRight(out, to.col);
        },
    }
}

/// The ways the cursor can be moved, each costed before one is chosen.
const Move = enum {
    absolute,
    carriage_return,
    column,
    row,
    right,
    left,
    backspace,
    up,
    down,
    next_line,
    prev_line,
    down_then_column,
    up_then_column,
    next_line_then_right,
    prev_line_then_right,
};

/// Takes `candidate` when it is strictly cheaper than what is held.
fn pick(choice: *Move, candidate: Move, cost: usize, best: usize) usize {
    if (cost >= best) return best;
    choice.* = candidate;
    return cost;
}

/// One frame's bytes: counted, and bracketed with synchronised output only
/// when the frame turns out to be big enough to be worth it.
///
/// The bracket is decided after the fact without a second pass. The frame is
/// written into the renderer's own buffer; a frame that fits is small enough
/// for the terminal to take in one read, so it cannot tear and the sixteen
/// bytes would buy nothing. A frame that overruns the buffer opens the
/// bracket at the moment it overruns and closes it at the end. Either way
/// there is no branch in the emit path and nothing is copied twice.
const Frame = struct {
    out: *Writer,
    n: usize,
    /// Whether the terminal takes mode 2026 and wants it.
    sync: bool,
    /// Whether the bracket has been opened.
    opened: bool,
    writer: Writer,

    fn init(out: *Writer, buf: []u8, sync: bool) Frame {
        return .{
            .out = out,
            .n = 0,
            .sync = sync,
            .opened = false,
            .writer = .{ .buffer = buf, .vtable = &.{ .drain = drain } },
        };
    }

    /// The frame overran the buffer, so it is large enough to be worth
    /// bracketing and the bracket has to open now.
    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const f: *Frame = @alignCast(@fieldParentPtr("writer", w)); // safe: this vtable is installed only on a Frame's writer
        if (f.sync and !f.opened) {
            f.opened = true;
            try morse.syncOutput.set(f.out, true);
            f.n += morse.cost.setMode(morse.syncOutput.number, true);
        }
        const aux = w.buffered();
        const aux_n = try f.out.writeSplatHeader(aux, data, splat);
        f.n += aux_n;
        if (aux_n < w.end) {
            const remaining = w.buffer[aux_n..w.end];
            @memmove(w.buffer[0..remaining.len], remaining);
            w.end = remaining.len;
            return 0;
        }
        const written = aux_n - w.end;
        w.end = 0;
        return written;
    }

    /// Pushes the frame to the caller's writer, bracketing it if it was
    /// bracketed. Never flushes the caller's writer.
    fn finish(f: *Frame) Writer.Error!void {
        if (!f.opened) {
            const body = f.writer.buffered();
            if (body.len != 0) {
                try f.out.writeAll(body);
                f.n += body.len;
            }
            f.writer.end = 0;
            return;
        }
        try f.writer.flush();
        try morse.syncOutput.set(f.out, false);
        f.n += morse.cost.setMode(morse.syncOutput.number, false);
    }
};

/// How many kept style transitions have been looked at, for the test that
/// bounds a lookup.
const test_access = if (builtin.is_test) struct {
    const Count = aegis.units.Count(struct {}, usize);
    var styles_visited: aegis.Atomic(Count) = .init(.fromRaw(0));
} else struct {};

const testing = std.testing;
const expect = @import("shakedown").expect;

/// A screen, a renderer and a writer, so a test can say what a frame writes.
const Fixture = struct {
    gpa: Allocator,
    screen: Screen,
    renderer: Renderer,
    out: std.Io.Writer.Allocating,

    fn init(gpa: Allocator, cols: u16, rows: u16) !Fixture {
        const size: Size = .{ .cols = cols, .rows = rows };
        var s: Screen = try .init(gpa, size);
        errdefer s.deinit();
        s.measure = .unicode;
        var r: Renderer = try .init(gpa, size, .{ .width_method = .unicode, .osc8 = true, .truecolor = true });
        errdefer r.deinit();
        // The renderer starts where `enter` leaves the terminal: blank,
        // cursor hidden and at the top-left, no style and no link.
        r.shown = false;
        r.own_cursor = .{ .col = 0, .row = 0 };
        return .{
            .gpa = gpa,
            .screen = s,
            .renderer = r,
            .out = .init(gpa),
        };
    }

    fn deinit(f: *Fixture) void {
        f.screen.deinit();
        f.renderer.deinit();
        f.out.deinit();
        f.* = undefined;
    }

    /// Draws and gives back what was written.
    fn draw(f: *Fixture) !Renderer.Stats {
        f.out.clearRetainingCapacity();
        return f.renderer.draw(&f.out.writer, &f.screen, null);
    }

    fn written(f: *Fixture) []const u8 {
        return f.out.written();
    }

    /// Asserts on what the last draw wrote.
    fn expectBytesAgain(f: *Fixture, want: []const u8) !void {
        try testing.expectEqualStrings(want, f.written());
    }

    /// Draws and asserts on the exact bytes.
    fn expectBytes(f: *Fixture, want: []const u8) !void {
        const stats = try f.draw();
        try testing.expectEqualStrings(want, f.written());
        try expect.equal(want.len, stats.bytes);
    }
};

test "a frame with nothing in it writes nothing at all" {
    var f: Fixture = try .init(testing.allocator, 10, 3);
    defer f.deinit();
    try f.expectBytes("");
}

test "one cell changed is one move and one grapheme" {
    var f: Fixture = try .init(testing.allocator, 10, 3);
    defer f.deinit();

    try f.screen.write(4, 1, "x", .{}, .none);
    try f.expectBytes("\x1b[2;5Hx");
}

test "a run of cells is one move and the run" {
    var f: Fixture = try .init(testing.allocator, 10, 2);
    defer f.deinit();

    for ("hello", 0..) |c, i| try f.screen.write(@intCast(i + 2), 0, &.{c}, .{}, .none);
    // The cursor is already on this row, so the column alone is the move.
    try f.expectBytes("\x1b[3Ghello");
}

test "a style change mid-run writes only what changed" {
    var f: Fixture = try .init(testing.allocator, 10, 1);
    defer f.deinit();

    try f.screen.write(0, 0, "a", .{ .bold = true }, .none);
    try f.screen.write(1, 0, "b", .{ .bold = true }, .none);
    try f.screen.write(2, 0, "c", .{ .bold = true, .fg = .ansi(.red) }, .none);
    // Nothing beyond column two changed, so nothing beyond it is written:
    // the rest of the row was already blank on the terminal.
    try f.expectBytes("\x1b[1mab\x1b[31mc");
}

/// Four cells of colour: two direct colours one palette entry apart, a
/// palette background, and a theme slot with bold.
fn paintColours(s: *Screen) !void {
    try s.write(0, 0, "a", .{ .fg = .rgb(255, 128, 0) }, .none);
    try s.write(1, 0, "b", .{ .fg = .rgb(255, 135, 0) }, .none);
    try s.write(2, 0, "c", .{ .bg = .palette(196) }, .none);
    try s.write(3, 0, "d", .{ .fg = .ansi(.red), .bold = true }, .none);
}

test "each colour profile writes the colours it shows" {
    const cases = [_]struct { profile: morse.Color.Profile, bytes: []const u8 }{
        .{ .profile = .rgb, .bytes = "\x1b[38;2;255;128;0ma\x1b[38;2;255;135;0mb\x1b[0;48;5;196mc\x1b[0;1;31md" },
        .{ .profile = .palette, .bytes = "\x1b[38;5;208mab\x1b[0;48;5;196mc\x1b[0;1;31md" },
        .{ .profile = .ansi, .bytes = "\x1b[33mab\x1b[0;101mc\x1b[0;1;31md" },
        .{ .profile = .none, .bytes = "abc\x1b[1md" },
    };
    for (cases) |case| {
        var f: Fixture = try .init(testing.allocator, 6, 1);
        defer f.deinit();
        f.renderer.caps.color_profile = case.profile;
        try paintColours(&f.screen);
        try f.expectBytes(case.bytes);
    }
}

test "colours fit to the terminal's own slots when it said what they are" {
    var slots = morse.Color.xterm_slots;
    slots[1] = .{ .r = 0xf3, .g = 0x8b, .b = 0xa8 };
    // Among xterm's sixteen this pink is nearest the white slot; among the
    // terminal's, nearest its red.
    for ([_]?*const morse.Color.Slots{ null, &slots }, [_][]const u8{ "\x1b[37mx", "\x1b[31mx" }) |known, bytes| {
        var f: Fixture = try .init(testing.allocator, 4, 1);
        defer f.deinit();
        f.renderer.caps.color_profile = .ansi;
        f.renderer.caps.slot_colors = known;
        try f.screen.write(0, 0, "x", .{ .fg = .rgb(240, 140, 170) }, .none);
        try f.expectBytes(bytes);
    }
}

test "two colours the terminal shows the same are no difference" {
    // Also where every other cell is compared as memory: a fitted colour is
    // not shown as it is held.
    for ([_]bool{ false, true }) |scaled_text| {
        var f: Fixture = try .init(testing.allocator, 4, 1);
        defer f.deinit();
        f.renderer.caps.scaled_text = scaled_text;
        f.renderer.caps.color_profile = .palette;
        try f.screen.write(0, 0, "x", .{ .fg = .rgb(255, 128, 0) }, .none);
        try f.expectBytes("\x1b[38;5;208mx");
        try f.screen.write(0, 0, "x", .{ .fg = .rgb(255, 135, 0) }, .none);
        try f.expectBytes("");
    }
}

test "a terminal that misreads colons is given plain underlines alone" {
    // With every other cell compared as memory, and without.
    for ([_]bool{ false, true }) |scaled_text| {
        var f: Fixture = try .init(testing.allocator, 4, 1);
        defer f.deinit();
        f.renderer.caps.legacy_sgr = true;
        f.renderer.caps.scaled_text = scaled_text;
        try f.screen.write(0, 0, "x", .{ .underline = .curly, .underline_color = .rgb(1, 2, 3) }, .none);
        try f.expectBytes("\x1b[4mx");
        // Another style and colour look the same there.
        try f.screen.write(0, 0, "x", .{ .underline = .dashed, .underline_color = .ansi(.red) }, .none);
        try f.expectBytes("");
    }
}

test "a colour profile changed between frames redraws the colours it changes" {
    var f: Fixture = try .init(testing.allocator, 4, 1);
    defer f.deinit();
    try f.screen.write(0, 0, "x", .{ .fg = .rgb(255, 128, 0) }, .none);
    try f.screen.write(1, 0, "y", .{ .bold = true }, .none);
    try f.expectBytes("\x1b[38;2;255;128;0mx\x1b[0;1my");
    // Every row is written whole under the new profile, as a row the
    // terminal could be showing anything on.
    var caps = f.renderer.capabilities();
    caps.color_profile = .palette;
    try f.renderer.setCaps(&f.out.writer, caps);
    try f.expectBytes("\x1b]8;;\x1b\\\x1b[0m\x1b[1;1H\x1b[38;5;208mx\x1b[0;1my\x1b[0m\x1b[0K");
    try f.expectBytes("");
}

test "slots changed where they are redraw the colours matched against them" {
    var slots = morse.Color.xterm_slots;
    for ([_]morse.Color.Profile{ .ansi, .palette }) |profile| {
        slots[1] = morse.Color.xterm_slots[1];
        var f: Fixture = try .init(testing.allocator, 4, 1);
        defer f.deinit();
        f.renderer.caps.color_profile = profile;
        f.renderer.caps.slot_colors = &slots;
        try f.screen.write(0, 0, "x", .{ .fg = .rgb(240, 140, 170) }, .none);
        _ = try f.draw();
        try f.expectBytes("");
        // The pink is nearest the terminal's red from here on. A palette
        // terminal is never matched against the slots.
        slots[1] = .{ .r = 0xf3, .g = 0x8b, .b = 0xa8 };
        const stats = try f.draw();
        try expect.equal(@as(u32, if (profile == .ansi) 1 else 0), stats.repainted);
        try expect.equal(profile == .ansi, std.mem.find(u8, f.written(), "\x1b[31mx") != null);
    }
}

test "NO_COLOR draws no colour and keeps the attributes" {
    var f: Fixture = try .init(testing.allocator, 6, 1);
    defer f.deinit();
    f.renderer.caps.guessColor("truecolor", "1");
    try paintColours(&f.screen);
    try f.expectBytes("abc\x1b[1md");
}

test "a link is opened once and closed once" {
    var f: Fixture = try .init(testing.allocator, 8, 1);
    defer f.deinit();

    const l = try f.screen.link("https://ziglang.org", "id=1");
    try f.screen.write(0, 0, "z", .{}, l);
    try f.screen.write(1, 0, "i", .{}, l);
    try f.screen.write(2, 0, "g", .{}, .none);
    try f.expectBytes(
        "\x1b]8;id=1;https://ziglang.org\x1b\\zi\x1b]8;;\x1b\\g",
    );
}

test "a link's parameters are part of it" {
    var f: Fixture = try .init(testing.allocator, 8, 1);
    defer f.deinit();

    const one = try f.screen.link("https://ziglang.org", "id=1");
    const two = try f.screen.link("https://ziglang.org", "id=2");
    try testing.expect(one != two);
    try f.screen.write(0, 0, "a", .{}, one);
    try f.screen.write(1, 0, "b", .{}, two);
    try f.expectBytes(
        "\x1b]8;id=1;https://ziglang.org\x1b\\a" ++
            "\x1b]8;id=2;https://ziglang.org\x1b\\b\x1b]8;;\x1b\\",
    );
}

test "a wide grapheme repaints its row and writes one grapheme for two columns" {
    var f: Fixture = try .init(testing.allocator, 6, 1);
    defer f.deinit();

    try f.screen.write(1, 0, "\u{4e2d}", .{}, .none);
    try f.expectBytes(" \u{4e2d}\x1b[0K");
}

test "a wide grapheme overwritten by a narrow one leaves no half behind" {
    var f: Fixture = try .init(testing.allocator, 6, 1);
    defer f.deinit();

    try f.screen.write(1, 0, "\u{4e2d}", .{}, .none);
    _ = try f.draw();
    try f.screen.write(1, 0, "a", .{}, .none);
    try f.expectBytes("\r a\x1b[0K");
}

test "a row cleared to the end is an erase and not a row of spaces" {
    var f: Fixture = try .init(testing.allocator, 40, 1);
    defer f.deinit();

    for (0..40) |i| try f.screen.write(@intCast(i), 0, "x", .{}, .none);
    _ = try f.draw();
    try f.screen.fill(.{ .col = 4, .row = 0, .cols = 36, .rows = 1 }, .blank(.{}));
    try f.expectBytes("\x1b[1;5H\x1b[0K");
}

test "an interior blank run is one erase rather than a row of spaces" {
    var f: Fixture = try .init(testing.allocator, 40, 1);
    defer f.deinit();

    for (0..40) |i| try f.screen.write(@intCast(i), 0, "x", .{}, .none);
    _ = try f.draw();
    try f.screen.fill(.{ .col = 4, .row = 0, .cols = 20, .rows = 1 }, .blank(.{}));
    const stats = try f.draw();
    try f.expectBytesAgain("\x1b[1;5H\x1b[20X");
    try expect.equal(@as(u32, 20), stats.erased);
    try testing.expect(stats.bytes < 16);
}

test "the same frame twice writes nothing the second time" {
    var f: Fixture = try .init(testing.allocator, 20, 5);
    defer f.deinit();

    try f.screen.write(3, 2, "\u{4e2d}", .{ .bold = true }, .none);
    _ = try f.draw();
    try f.expectBytes("");
    f.screen.damageAll();
    try f.expectBytes("");
}

test "a failed frame is written in full when retried" {
    var f: Fixture = try .init(testing.allocator, 10, 2);
    defer f.deinit();

    try f.screen.write(4, 1, "x", .{}, .none);
    var short: [1]u8 = undefined;
    var failing: Writer = .fixed(&short);
    try expect.failure(error.WriteFailed, f.renderer.draw(&failing, &f.screen, null));

    // The end of a string and of a link, then every row, the blank one
    // erased: what part of the failed frame got through is not known.
    try f.expectBytes("\x1b\\\x1b]8;;\x1b\\\x1b[?25l\x1b]8;;\x1b\\\x1b[0m\x1b[1;1H\x1b[0K\x1b[2d    x\x1b[0K");
    try f.expectBytes("");
}

test "a cursor hidden or shaped by a failed frame is hidden and shaped by the next" {
    var f: Fixture = try .init(testing.allocator, 10, 2);
    defer f.deinit();
    try f.renderer.enter(&f.out.writer, .alt, .{});
    f.screen.cursor = .{ .visible = true, .shape = .block };
    _ = try f.draw();

    var short: [1]u8 = undefined;
    var failing: Writer = .fixed(&short);
    f.screen.cursor.visible = false;
    try f.screen.write(4, 1, "x", .{}, .none);
    try expect.failure(error.WriteFailed, f.renderer.draw(&failing, &f.screen, null));
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?25l") != null);

    f.screen.cursor = .{ .visible = true, .shape = .bar };
    failing = .fixed(&short);
    try expect.failure(error.WriteFailed, f.renderer.draw(&failing, &f.screen, null));
    // Left now, the shape that may have arrived is put back.
    {
        var left: Fixture = try .init(testing.allocator, 10, 2);
        defer left.deinit();
        try left.renderer.enter(&left.out.writer, .alt, .{});
        left.screen.cursor = f.screen.cursor;
        failing = .fixed(&short);
        try expect.failure(error.WriteFailed, left.renderer.draw(&failing, &left.screen, null));
        left.out.clearRetainingCapacity();
        try left.renderer.leave(&left.out.writer);
        try testing.expect(std.mem.find(u8, left.written(), "\x1b[0 q") != null);
    }
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[6 q") != null);
    try testing.expect(std.mem.endsWith(u8, f.written(), "\x1b[?25h"));
    try f.expectBytes("");
}

test "the cursor is settled at the end of the frame and not before" {
    var f: Fixture = try .init(testing.allocator, 10, 2);
    defer f.deinit();

    f.screen.cursor = .{ .col = 3, .row = 1, .visible = true, .shape = .bar };
    try f.expectBytes("\x1b[6 q\x1b[2;4H\x1b[?25h");
    try f.expectBytes("");
}

test "the mouse pointer takes the screen's shape, once, and gives it back" {
    var f: Fixture = try .init(testing.allocator, 10, 2);
    defer f.deinit();
    try f.renderer.enter(&f.out.writer, .alt, .{});
    try f.expectBytes("");
    f.screen.pointer = .pointer;
    try f.expectBytes("\x1b]22;pointer\x1b\\");
    try f.expectBytes("");
    f.screen.pointer = .col_resize;
    try f.expectBytes("\x1b]22;col-resize\x1b\\");
    f.screen.pointer = null;
    try f.expectBytes("\x1b]22;\x1b\\");
    try f.expectBytes("");

    // A frame that failed may have set it, and may not.
    f.screen.pointer = .text;
    var short: [1]u8 = undefined;
    var failing: Writer = .fixed(&short);
    try expect.failure(error.WriteFailed, f.renderer.draw(&failing, &f.screen, null));
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b]22;text\x1b\\") != null);

    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b]22;\x1b\\") != null);
}

test "a pointer never given a shape is never reset" {
    var f: Fixture = try .init(testing.allocator, 10, 2);
    defer f.deinit();
    try f.renderer.enter(&f.out.writer, .alt, .{});
    var failing: Writer = .fixed(&.{});
    try f.screen.write(0, 0, "x", .{}, .none);
    try expect.failure(error.WriteFailed, f.renderer.draw(&failing, &f.screen, null));
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b]22;") == null);
    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b]22;") == null);
}

test "a frame drawn while the cursor shows hides it first and shows it last" {
    var f: Fixture = try .init(testing.allocator, 10, 2);
    defer f.deinit();

    f.screen.cursor = .{ .col = 0, .row = 0, .visible = true };
    _ = try f.draw();
    try f.screen.write(5, 0, "x", .{}, .none);
    try f.expectBytes("\x1b[?25l\x1b[6Gx\r\x1b[?25h");
}

test "entering and leaving write exactly the modes they turn on" {
    var f: Fixture = try .init(testing.allocator, 4, 2);
    defer f.deinit();

    f.out.clearRetainingCapacity();
    f.renderer.caps = .{ .in_band_resize = true };
    try f.renderer.enter(&f.out.writer, .alt, .{});
    try testing.expectEqualStrings(
        "\x1b[?1049h\x1b[?2048h\x1b[0m\x1b[2J\x1b[1;1H\x1b[?25l",
        f.written(),
    );

    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try testing.expectEqualStrings(
        "\x1b[?2026l\x1b[0m\x1b[?25h\x1b[?2048l\x1b[?1049l",
        f.written(),
    );
}

test "a second live renderer entry preserves cleanup and the keyboard stack" {
    for ([_]Mode{ .alt, .@"inline" }) |mode| {
        var r = try Renderer.init(testing.allocator, .{ .cols = 4, .rows = 2 }, .{ .in_band_resize = true });
        defer r.deinit();
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const modes: Modes = .{ .keyboard = .{ .disambiguate_escape_codes = true }, .paste = true };
        try r.enter(&out.writer, mode, modes);
        const entered = r.entered();
        const length = out.written().len;
        // Refuse both a replacement that would discard paste cleanup and
        // an identical entry that would push the keyboard stack again.
        try expect.failure(error.AlreadyEntered, r.enter(&out.writer, .alt, .{}));
        try expect.failure(error.AlreadyEntered, r.enter(&out.writer, mode, modes));
        try expect.equal(length, out.written().len);
        try expect.equalDeep(entered, r.entered());
        try r.leave(&out.writer);
        try expect.equal(@as(usize, 1), std.mem.count(u8, out.written(), "\x1b[>1u"));
        try expect.equal(@as(usize, 1), std.mem.count(u8, out.written(), "\x1b[<u"));
        try expect.equal(@as(usize, 1), std.mem.count(u8, out.written(), "\x1b[?2004l"));
        try expect.equal(@as(usize, 1), std.mem.count(u8, out.written(), "\x1b[?2048l"));
        try testing.expect(r.entered() == null);
        // Entry is available again only after cleanup finishes.
        try r.enter(&out.writer, mode, .{});
        try r.leave(&out.writer);
    }
}

test "a second renderer entry refuses every partially written entry" {
    for ([_]Mode{ .alt, .@"inline" }) |mode| {
        const modes: Modes = .{ .keyboard = .{ .disambiguate_escape_codes = true }, .paste = true };
        var expected: Writer.Allocating = .init(testing.allocator);
        defer expected.deinit();
        var r = try Renderer.init(testing.allocator, .{ .cols = 4, .rows = 2 }, .{});
        defer r.deinit();
        try r.enter(&expected.writer, mode, modes);
        const length = expected.written().len;
        expected.clearRetainingCapacity();
        try r.leave(&expected.writer);
        for (0..length) |prefix| {
            var bytes: [256]u8 = undefined;
            var blocked: Writer = .fixed(bytes[0..prefix]);
            try expect.failure(error.WriteFailed, r.enter(&blocked, mode, modes));
            const entered = r.entered();
            var out: Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            try expect.failure(error.AlreadyEntered, r.enter(&out.writer, .alt, .{}));
            try expect.failure(error.AlreadyEntered, r.enter(&out.writer, mode, modes));
            try expect.equal(@as(usize, 0), out.written().len);
            try expect.equalDeep(entered, r.entered());
            try r.leave(&out.writer);
            try testing.expectEqualStrings(expected.written(), out.written());
            try testing.expect(r.entered() == null);
        }
    }
}

test "the input modes go on after the screen and come off before it, exactly" {
    var f: Fixture = try .init(testing.allocator, 4, 2);
    defer f.deinit();

    const modes: Modes = .{
        .keyboard = .{ .disambiguate_escape_codes = true, .report_event_types = true },
        .mouse = .{ .motion = .press },
        .focus = true,
        .paste = true,
        .color_scheme = true,
    };
    f.out.clearRetainingCapacity();
    f.renderer.caps = .{};
    try f.renderer.enter(&f.out.writer, .alt, modes);
    try testing.expectEqualStrings(
        "\x1b[?1049h" ++ // the alternate screen, and its own keyboard stack
            "\x1b[>3u" ++ // pushed onto that stack
            // the mouse exactly: every other mode of both settings off,
            // whatever was on, then one motion and one encoding
            "\x1b[?9l\x1b[?1002l\x1b[?1003l\x1b[?1005l\x1b[?1015l\x1b[?1016l\x1b[?1000h\x1b[?1006h" ++
            "\x1b[?1004h" ++ // focus, a mode of its own
            "\x1b[?2004h\x1b[?2031h" ++
            "\x1b[0m\x1b[2J\x1b[1;1H\x1b[?25l",
        f.written(),
    );

    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try testing.expectEqualStrings(
        "\x1b[?2026l\x1b[0m\x1b[?25h" ++
            "\x1b[?2031l\x1b[?2004l\x1b[?1004l" ++
            // The motion and the encoding that were on, and no other: the
            // modes `enter` found on were turned off then, and are not this
            // program's to write again.
            "\x1b[?1000l\x1b[?1006l" ++
            "\x1b[<u" ++ // popped while still on the screen it was pushed on
            "\x1b[?1049l",
        f.written(),
    );
}

test "a mode never asked for is never written, either way" {
    var f: Fixture = try .init(testing.allocator, 4, 2);
    defer f.deinit();
    f.out.clearRetainingCapacity();
    f.renderer.caps = .{};
    try f.renderer.enter(&f.out.writer, .alt, .{});
    try f.renderer.leave(&f.out.writer);
    const bytes = f.written();
    for ([_][]const u8{ "\x1b[>", "\x1b[<u", "?9", "?1000", "?1002", "?1003", "?1004", "?1005", "?1006", "?1015", "?1016", "?2004", "?2031" }) |needle| {
        try testing.expect(std.mem.find(u8, bytes, needle) == null);
    }
}

test "modes changed mid-session write the difference, and leaving undoes what is on then" {
    var f: Fixture = try .init(testing.allocator, 4, 2);
    defer f.deinit();
    try expect.failure(error.NotEntered, f.renderer.setModes(&f.out.writer, .{ .paste = true }));

    f.renderer.caps = .{};
    try f.renderer.enter(&f.out.writer, .alt, .{ .mouse = .{ .motion = .press } });

    // The same modes again: nothing.
    f.out.clearRetainingCapacity();
    try f.renderer.setModes(&f.out.writer, .{ .mouse = .{ .motion = .press } });
    try testing.expectEqualStrings("", f.written());

    // Drag for a view that has one: the old motion off before the new one
    // on, so the off cannot reset the motion just set. The encoding stays.
    f.out.clearRetainingCapacity();
    try f.renderer.setModes(&f.out.writer, .{ .mouse = .{ .motion = .drag } });
    try testing.expectEqualStrings("\x1b[?1000l\x1b[?1002h", f.written());

    // Pixels: the encoding changes the same way, and the motion stays.
    f.out.clearRetainingCapacity();
    try f.renderer.setModes(&f.out.writer, .{ .mouse = .{ .motion = .drag, .encoding = .sgr_pixels } });
    try testing.expectEqualStrings("\x1b[?1006l\x1b[?1016h", f.written());

    // The mouse off for a view that does not want it, the keyboard and
    // focus on.
    f.out.clearRetainingCapacity();
    try f.renderer.setModes(&f.out.writer, .{ .keyboard = .{ .disambiguate_escape_codes = true }, .focus = true });
    try testing.expectEqualStrings("\x1b[>1u\x1b[?1002l\x1b[?1016l\x1b[?1004h", f.written());

    // New flags replace the top of the stack rather than pushing again.
    f.out.clearRetainingCapacity();
    try f.renderer.setModes(&f.out.writer, .{ .keyboard = .{ .report_event_types = true }, .paste = true });
    try testing.expectEqualStrings("\x1b[=2;1u\x1b[?1004l\x1b[?2004h", f.written());

    // The mouse back, from off: exactly, as on the way in.
    f.out.clearRetainingCapacity();
    try f.renderer.setModes(&f.out.writer, .{ .keyboard = .{ .report_event_types = true }, .paste = true, .mouse = .{ .motion = .any } });
    try testing.expectEqualStrings(
        "\x1b[?9l\x1b[?1000l\x1b[?1002l\x1b[?1005l\x1b[?1015l\x1b[?1016l\x1b[?1003h\x1b[?1006h",
        f.written(),
    );

    // And the way out pops once and turns off the paste and mouse it now
    // has on.
    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try testing.expectEqualStrings(
        "\x1b[?2026l\x1b[0m\x1b[?25h\x1b[?2004l\x1b[?1003l\x1b[?1006l\x1b[<u\x1b[?1049l",
        f.written(),
    );
}

test "entering asks the terminal to measure clusters when it was told to" {
    var f: Fixture = try .init(testing.allocator, 4, 2);
    defer f.deinit();

    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .alt, .{});
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?2027h") != null);
    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?2027l") != null);
}

test "leaving unwinds a partially written enter" {
    var f: Fixture = try .init(testing.allocator, 4, 2);
    defer f.deinit();

    var short: [8]u8 = undefined;
    var failing: Writer = .fixed(&short);
    f.renderer.caps = .{};
    try expect.failure(error.WriteFailed, f.renderer.enter(&failing, .alt, .{}));

    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?1049l") != null);
}

test "a small frame is not bracketed and a large one is" {
    var f: Fixture = try .init(testing.allocator, 120, 40);
    defer f.deinit();
    f.renderer.caps.sync = true;

    try f.screen.write(4, 1, "x", .{}, .none);
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?2026h") == null);

    for (0..40) |row| {
        for (0..120) |col| {
            try f.screen.write(@intCast(col), @intCast(row), "\u{e9}", .{
                .fg = .rgb(@intCast((col * 2) % 256), 1, 2),
            }, .none);
        }
    }
    const stats = try f.draw();
    try testing.expect(stats.bytes > sync_gate);
    try testing.expect(std.mem.startsWith(u8, f.written(), "\x1b[?2026h"));
    try testing.expect(std.mem.endsWith(u8, f.written(), "\x1b[?2026l"));
    try expect.equal(f.written().len, stats.bytes);
}

test "a terminal that does not want the bracket never gets it" {
    var f: Fixture = try .init(testing.allocator, 8, 2);
    defer f.deinit();
    f.renderer.caps.sync = true;
    f.renderer.caps.sync_unwanted = true;
    f.renderer.repaint();
    try f.screen.write(0, 0, "x", .{}, .none);
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?2026") == null);
}

test "cells changed in every other column are one run, not twenty" {
    var f: Fixture = try .init(testing.allocator, 40, 1);
    defer f.deinit();

    // A cursor move costs more than the unchanged cell it would step over,
    // so the run bridges them and the row goes out once.
    for (0..40) |i| try f.screen.write(@intCast(i), 0, "x", .{}, .none);
    _ = try f.draw();
    for (0..40) |i| {
        if (i % 2 == 0) try f.screen.write(@intCast(i), 0, "y", .{}, .none);
    }
    const stats = try f.draw();
    try expect.equal(@as(u32, 1), stats.runs);
    try expect.equal(@as(u32, 1), stats.moves);
    try testing.expect(stats.bytes <= 48);
}

test "a run of one glyph is the glyph and a repeat where the terminal has REP" {
    var f: Fixture = try .init(testing.allocator, 40, 1);
    defer f.deinit();
    f.renderer.caps.rep = true;

    for (0..40) |i| try f.screen.write(@intCast(i), 0, "x", .{ .bold = true }, .none);
    const stats = try f.draw();
    try f.expectBytesAgain("\x1b[1mx\x1b[39b");
    try expect.equal(@as(u32, 40), stats.cells);
    try expect.equal(@as(u32, 39), stats.repeated);
}

test "a terminal without REP is given every glyph" {
    var f: Fixture = try .init(testing.allocator, 12, 1);
    defer f.deinit();
    for (0..12) |i| try f.screen.write(@intCast(i), 0, "x", .{}, .none);
    try f.expectBytes("xxxxxxxxxxxx");
}

test "a repeat that would not save its own bytes is not written" {
    var f: Fixture = try .init(testing.allocator, 12, 1);
    defer f.deinit();
    f.renderer.caps.rep = true;
    // Four repeats cost four bytes and save four; five save five.
    for (0..5) |i| try f.screen.write(@intCast(i), 0, "x", .{}, .none);
    try f.expectBytes("xxxxx");
    for (0..6) |i| try f.screen.write(@intCast(i), 0, "y", .{}, .none);
    try f.expectBytes("\ry\x1b[5b");
}

test "a repeat never crosses a style change or a different glyph" {
    var f: Fixture = try .init(testing.allocator, 24, 1);
    defer f.deinit();
    f.renderer.caps.rep = true;
    for (0..8) |i| try f.screen.write(@intCast(i), 0, "x", .{}, .none);
    for (8..16) |i| try f.screen.write(@intCast(i), 0, "x", .{ .bold = true }, .none);
    for (16..24) |i| try f.screen.write(@intCast(i), 0, "y", .{ .bold = true }, .none);
    try f.expectBytes("x\x1b[7b\x1b[1mx\x1b[7by\x1b[7b");
}

test "a repeat never stands for a cluster of more than one codepoint" {
    var f: Fixture = try .init(testing.allocator, 8, 1);
    defer f.deinit();
    f.renderer.caps.rep = true;
    // What a terminal repeats after a base and a mark is the mark.
    for (0..8) |i| try f.screen.write(@intCast(i), 0, "e\u{301}", .{}, .none);
    try f.expectBytes(repeat("e\u{301}", 8));
    // A single non-ASCII codepoint is repeated like any other glyph. The
    // first row filled its last column, so the move is an absolute one.
    for (0..8) |i| try f.screen.write(@intCast(i), 0, "\u{2500}", .{}, .none);
    try f.expectBytes("\x1b[1;1H\u{2500}\x1b[7b");
}

test "a repeat stands for no cell whose width is told" {
    var f: Fixture = try .init(testing.allocator, 8, 1);
    defer f.deinit();
    f.renderer.caps.rep = true;
    f.renderer.caps.explicit_width = true;
    f.renderer.caps.width_method = .explicit;
    f.screen.measure = f.renderer.caps.measure();
    // A Georgian letter, one column by every width model.
    for (0..8) |i| try f.screen.write(@intCast(i), 0, "\u{10d0}", .{}, .none);
    var stats: Renderer.Stats = .{};
    const priced = try f.renderer.price(.rgb, &f.screen, 0, 0, 7, true);
    var emitted: Writer.Discarding = .init(&.{});
    try f.renderer.emitRow(.rgb, &emitted.writer, &f.screen, 0, 0, 7, true, &stats);
    try expect.equal(emitted.fullCount(), priced);
    f.renderer.repaint();
    stats = try f.draw();
    try expect.equal(@as(usize, 8), std.mem.count(u8, f.written(), "\x1b]66;w=1;\u{10d0}\x1b\\"));
    try expect.equal(@as(u32, 0), stats.repeated);
    // ASCII is not told, and is repeated as ever.
    for (0..8) |i| try f.screen.write(@intCast(i), 0, "x", .{}, .none);
    try f.expectBytes("\x1b[1;1Hx\x1b[7b");
}

test "a repeated run that reaches the margin leaves the cursor untrusted" {
    var f: Fixture = try .init(testing.allocator, 10, 2);
    defer f.deinit();
    f.renderer.caps.rep = true;
    for (0..10) |i| try f.screen.write(@intCast(i), 0, "x", .{}, .none);
    _ = try f.draw();
    try expect.equal(@as(?Point, null), f.renderer.own_cursor);
    try f.screen.write(0, 1, "y", .{}, .none);
    try f.expectBytes("\x1b[2;1Hy");
}

test "an expensive unchanged grapheme is moved over instead of bridged" {
    var f: Fixture = try .init(testing.allocator, 8, 1);
    defer f.deinit();

    const long = "a\u{301}\u{302}\u{303}\u{304}\u{305}\u{306}\u{307}\u{308}\u{309}\u{30a}";
    try f.screen.write(0, 0, "a", .{}, .none);
    try f.screen.write(1, 0, long, .{}, .none);
    try f.screen.write(2, 0, "a", .{}, .none);
    _ = try f.draw();

    try f.screen.write(0, 0, "b", .{}, .none);
    try f.screen.write(2, 0, "b", .{}, .none);
    const stats = try f.draw();

    try expect.equal(@as(u32, 2), stats.runs);
    try expect.equal(@as(u32, 2), stats.cells);
    try testing.expect(std.mem.find(u8, f.written(), long) == null);
}

test "both ways of writing a row are priced in the bytes they really cost" {
    var f: Fixture = try .init(testing.allocator, 40, 2);
    defer f.deinit();

    for (0..40) |i| try f.screen.write(@intCast(i), 0, "x", .{}, .none);
    _ = try f.draw();
    try f.screen.write(9, 0, "y", .{}, .none);

    const priced = try f.renderer.price(.rgb, &f.screen, 0, 9, 9, false);
    const stats = try f.draw();
    try expect.equal(priced, stats.bytes);
}

test "arithmetic style prices match every emitted transition" {
    const styles = [_]Style{
        .{},
        .{ .bold = true },
        .{ .bold = true, .dim = true, .italic = true },
        .{ .underline = .curly, .underline_color = .ansi(.green) },
        .{ .blink = true, .reverse = true, .hidden = true, .strikethrough = true },
        .{ .overline = true, .script = .superscript },
        .{ .fg = .ansi(.bright_magenta), .bg = .palette(137) },
        .{ .fg = .rgb(1, 22, 203), .bg = .rgb(255, 0, 9) },
        .{ .underline = .dashed, .underline_color = .rgb(9, 88, 7) },
    };
    for (styles) |from| {
        for (styles) |to| {
            var bytes: [128]u8 = undefined;
            var out: Writer = .fixed(&bytes);
            try morse.diffStyle(&out, from, to);
            try expect.equal(out.buffered().len, morse.cost.diffStyle(from, to));
        }
    }
}

test "arithmetic row prices match emitted rows" {
    var f: Fixture = try .init(testing.allocator, 40, 2);
    defer f.deinit();
    f.renderer.caps.rep = true;
    f.renderer.caps.scaled_text = true;

    const link = try f.screen.link("https://ziglang.org", "id=price");
    for (0..40) |col| try f.screen.write(@intCast(col), 0, "x", .{}, .none);
    _ = try f.draw();

    try f.screen.write(0, 0, "a", .{ .bold = true }, link);
    try f.screen.write(2, 0, "b", .{ .fg = .rgb(1, 22, 203) }, .none);
    for (8..20) |col| try f.screen.write(@intCast(col), 0, "y", .{ .underline = .curly }, .none);
    try f.screen.fill(.{ .col = 30, .row = 0, .cols = 10, .rows = 1 }, .blank(.{}));

    const Check = struct {
        fn row(fixture: *Fixture, whole: bool) !void {
            const r = &fixture.renderer;
            const saved = .{ .style = r.style, .link = r.link, .cursor = r.own_cursor };
            var emitted: Writer.Discarding = .init(&.{});
            var ignored: Renderer.Stats = .{};
            try r.emitRow(.rgb, &emitted.writer, &fixture.screen, 0, 0, 39, whole, &ignored);
            r.style = saved.style;
            r.link = saved.link;
            r.own_cursor = saved.cursor;

            const priced = try r.price(.rgb, &fixture.screen, 0, 0, 39, whole);
            try expect.equal(emitted.fullCount(), priced);
            if (whole) {
                try testing.expect(r.paintTextFloor(.rgb, &fixture.screen, 0) <= priced);
            } else {
                try testing.expect(r.isolatedDiffCost(.rgb, &fixture.screen, 0, 0, 39, std.math.maxInt(usize)).? >= priced);
            }
            try expect.equal(saved.style, r.style);
            try expect.equal(saved.link, r.link);
            try expect.equal(saved.cursor, r.own_cursor);
        }
    };

    try Check.row(&f, false);
    try Check.row(&f, true);
    f.renderer.region = 2;
    f.renderer.own_cursor = .{ .col = 17, .row = 1 };
    f.renderer.style = .{ .bold = true, .fg = .ansi(.cyan) };
    try Check.row(&f, false);
    try Check.row(&f, true);

    // The same on a terminal without ECH or HPA.
    f.renderer.caps.ech = false;
    f.renderer.caps.hpa = false;
    try Check.row(&f, false);
    try Check.row(&f, true);
    f.renderer.region = null;
    try Check.row(&f, false);
    try Check.row(&f, true);

    // And a run that ends in blanks inside the row, the one place ECH goes:
    // the unchanged cells after it are too many to write across.
    f.renderer.caps.rep = false;
    try f.screen.fill(.{ .col = 8, .row = 0, .cols = 12, .rows = 1 }, .blank(.{}));
    for ([_]bool{ true, false }) |ech| {
        f.renderer.caps.ech = ech;
        try Check.row(&f, false);
        try Check.row(&f, true);
    }
}

test "a terminal without ECH or HPA is given neither" {
    var f: Fixture = try .init(testing.allocator, 60, 3);
    defer f.deinit();
    var t: Term = try .init(testing.allocator, f.screen.dimensions());
    defer t.deinit();
    t.setMeasure(.unicode);
    f.renderer.caps.ech = false;
    f.renderer.caps.hpa = false;
    for (0..3) |row| {
        for (0..60) |col| try f.screen.write(@intCast(col), @intCast(row), "x", .{ .bold = true }, .none);
    }
    _ = try f.draw();
    try t.feed(f.written());

    // Twenty blanks inside a row are written as blanks, and a change far
    // along the same row is reached without naming its column.
    try f.screen.fill(.{ .col = 4, .row = 1, .cols = 20, .rows = 1 }, .blank(.{}));
    try f.screen.write(50, 1, "y", .{}, .none);
    try f.screen.write(2, 2, "z", .{}, .none);
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "X") == null);
    try testing.expect(std.mem.find(u8, f.written(), "G") == null);
    try t.feed(f.written());
    try term_mod.expectScreensEqual(&f.screen, t.screen());
}

test "a row the diff writes as one run from the first column is the paint, byte for byte" {
    // `paintIsCheaper` answers such a row without pricing it: the claim is
    // that diffing and painting it write the same bytes, or the paint fewer
    // on a row blank from the first column. Held here over rows drawn from
    // a small alphabet of glyphs, blanks, styles and links, so gaps, erases
    // and repeats all happen, from every terminal state the renderer can be
    // in when it reaches the row.
    const glyphs = [_][]const u8{ "x", "y", " ", " ", "\u{e9}" };
    const styles = [_]Style{ .{}, .{}, .{ .bold = true }, .{ .fg = .rgb(1, 22, 203) } };
    var prng: std.Random.DefaultPrng = .init(0x5eed_0f_0e_2a);
    const random = prng.random();
    var hits: usize = 0;
    var blank_hits: usize = 0;
    for (0..3000) |_| {
        const cols: u16 = random.intRangeAtMost(u16, 2, 16);
        var f: Fixture = try .init(testing.allocator, cols, 2);
        defer f.deinit();
        f.renderer.caps.rep = random.boolean();
        const link = try f.screen.link("https://ziglang.org", "id=run");
        // A cell is a glyph, a style and a link, or a blank; a row is blank
        // from some column on a quarter of the time.
        const Pick = struct { glyph: usize, style: usize, linked: bool, blank: bool };
        var picks: [16]Pick = undefined;
        for (0..2) |pass| {
            const blank_from = if (random.uintLessThan(u8, 4) == 0) random.uintAtMost(u16, cols) else cols;
            // The second frame keeps some of the first frame's cells.
            const keep = random.uintAtMost(u8, 3);
            for (0..cols) |c| {
                if (pass == 1 and random.uintLessThan(u8, 8) < keep) {} else picks[c] = .{
                    .glyph = random.uintLessThan(usize, glyphs.len),
                    .style = random.uintLessThan(usize, styles.len),
                    .linked = random.uintLessThan(u8, 5) == 0,
                    .blank = c >= blank_from,
                };
                const col: u16 = @intCast(c);
                const p = picks[c];
                if (p.blank) {
                    try f.screen.fill(.{ .col = col, .row = 0, .cols = 1, .rows = 1 }, .blank(.{}));
                } else {
                    try f.screen.write(col, 0, glyphs[p.glyph], styles[p.style], if (p.linked) link else .none);
                }
            }
            if (pass == 0) _ = try f.draw();
        }

        const r = &f.renderer;
        r.style = styles[random.uintLessThan(usize, styles.len)];
        r.link = if (random.boolean()) @fromBackingInt(@intCast(@as(u16, @truncate(@backingInt(link))))) else .none;
        r.own_cursor = switch (random.uintLessThan(u8, 3)) {
            0 => null,
            1 => .{ .col = 0, .row = 0 },
            else => .{ .col = random.uintLessThan(u16, cols), .row = random.uintLessThan(u16, 2) },
        };
        if (!r.diffIsOneRun(.rgb, &f.screen, 0)) continue;
        hits += 1;

        const saved = .{ .style = r.style, .link = r.link, .cursor = r.own_cursor };
        var bytes: [2][]u8 = undefined;
        for ([_]bool{ false, true }, 0..) |whole, i| {
            var emitted: std.Io.Writer.Allocating = .init(testing.allocator);
            defer emitted.deinit();
            var ignored: Renderer.Stats = .{};
            try r.emitRow(.rgb, &emitted.writer, &f.screen, 0, 0, cols - 1, whole, &ignored);
            bytes[i] = try testing.allocator.dupe(u8, emitted.written());
            r.style = saved.style;
            r.link = saved.link;
            r.own_cursor = saved.cursor;
        }
        defer for (bytes) |b| testing.allocator.free(b);
        const diff = try r.price(.rgb, &f.screen, 0, 0, cols - 1, false);
        const paint = try r.price(.rgb, &f.screen, 0, 0, cols - 1, true);
        try testing.expect(paint <= diff);
        try testing.expect(try r.paintIsCheaper(.rgb, &f.screen, 0, 0, cols - 1));
        if (trailingBlank(.rgb, stored.row(&f.screen, 0), f.renderer.caps) == 0) {
            blank_hits += 1;
            try testing.expect(bytes[1].len <= bytes[0].len);
        } else {
            try testing.expectEqualStrings(bytes[0], bytes[1]);
        }
    }
    // The alphabet reaches the case, and the blank one, often.
    try testing.expect(hits > 500);
    try testing.expect(blank_hits > 10);
}

test "a diff that is the paint without its erase is written for fewer bytes, and priced so" {
    // The shortcut in `paintIsCheaper` says the diff wins when its first run
    // reaches the row's trailing blanks and the terminal shows every cell
    // after them. Held against the exact prices and the bytes each way.
    const glyphs = [_][]const u8{ "x", "y", " ", " ", "\u{e9}" };
    const styles = [_]Style{ .{}, .{}, .{ .bold = true }, .{ .fg = .rgb(1, 22, 203) } };
    var prng: std.Random.DefaultPrng = .init(0x0e7a_5e);
    const random = prng.random();
    var hits: usize = 0;
    for (0..3000) |_| {
        const cols: u16 = random.intRangeAtMost(u16, 2, 16);
        var f: Fixture = try .init(testing.allocator, cols, 2);
        defer f.deinit();
        f.renderer.caps.rep = random.boolean();
        for (0..2) |pass| {
            // Rows blank from some column on, more often than not.
            const blank_from = if (random.uintLessThan(u8, 4) != 0) random.uintAtMost(u16, cols) else cols;
            for (0..cols) |c| {
                const col: u16 = @intCast(c);
                if (c >= blank_from or (pass == 1 and random.uintLessThan(u8, 4) == 0)) {
                    if (c >= blank_from) try f.screen.fill(.{ .col = col, .row = 0, .cols = 1, .rows = 1 }, .blank(.{}));
                } else {
                    try f.screen.write(col, 0, glyphs[random.uintLessThan(usize, glyphs.len)], styles[random.uintLessThan(usize, styles.len)], .none);
                }
            }
            if (pass == 0) {
                _ = try f.draw();
                // Half the time the terminal shows the row blank, as a row
                // repainted over erased rows is.
                if (random.boolean()) @memset(f.renderer.prev[0..cols], .blank(.{}));
            }
        }
        const r = &f.renderer;
        const run_end = r.firstRunEnd(.rgb, &f.screen, 0) orelse continue;
        if (run_end == cols - 1 or !r.diffIsPaintWithoutErase(.rgb, &f.screen, 0, run_end)) continue;
        hits += 1;
        const diff = try r.price(.rgb, &f.screen, 0, 0, cols - 1, false);
        const paint = try r.price(.rgb, &f.screen, 0, 0, cols - 1, true);
        try testing.expect(diff < paint);
        try testing.expect(!try r.paintIsCheaper(.rgb, &f.screen, 0, 0, cols - 1));
        const saved = .{ .style = r.style, .link = r.link, .cursor = r.own_cursor };
        var lens: [2]usize = undefined;
        for ([_]bool{ false, true }, 0..) |whole, i| {
            var emitted: std.Io.Writer.Allocating = .init(testing.allocator);
            defer emitted.deinit();
            var ignored: Renderer.Stats = .{};
            try r.emitRow(.rgb, &emitted.writer, &f.screen, 0, 0, cols - 1, whole, &ignored);
            lens[i] = emitted.written().len;
            r.style = saved.style;
            r.link = saved.link;
            r.own_cursor = saved.cursor;
        }
        try expect.equal(diff, lens[0]);
        try expect.equal(paint, lens[1]);
    }
    try testing.expect(hits > 300);
}

test "a row with one cell changed is not written whole" {
    var f: Fixture = try .init(testing.allocator, 40, 1);
    defer f.deinit();

    for (0..40) |i| try f.screen.write(@intCast(i), 0, "x", .{}, .none);
    _ = try f.draw();
    try f.screen.write(20, 0, "y", .{}, .none);
    const stats = try f.draw();
    try expect.equal(@as(u32, 0), stats.repainted);
    try expect.equal(@as(u32, 1), stats.cells);
}

test "restoring a cell leaves conservative damage but writes nothing" {
    var f: Fixture = try .init(testing.allocator, 8, 1);
    defer f.deinit();

    try f.screen.write(3, 0, "x", .{}, .none);
    try f.screen.write(3, 0, " ", .{}, .none);
    try testing.expect(f.screen.damage.any());

    const stats = try f.draw();
    try expect.equal(@as(usize, 0), stats.bytes);
    try testing.expect(!f.screen.damage.any());
}

test "a cluster the two width models disagree about makes its row drift" {
    var f: Fixture = try .init(testing.allocator, 12, 2);
    defer f.deinit();
    f.renderer.caps.width_method = .wcwidth;
    f.screen.measure = .wcwidth;

    // U+26A0 with a presentation selector: narrow to one model, wide to the
    // other. The row is repainted rather than diffed, and the cursor is not
    // trusted afterwards.
    try f.screen.write(0, 0, "\u{26a0}\u{fe0f}", .{}, .none);
    _ = try f.draw();
    try expect.equal(@as(?Point, null), f.renderer.own_cursor);
    try testing.expect(f.renderer.untrusted[0]);
    try testing.expect(!f.renderer.untrusted[1]);
}

/// A row that holds a warning sign and its selector, one column by codepoint
/// and two by cluster, for a terminal said to measure by codepoint.
fn drawOverrun(f: *Fixture, row: u16) !void {
    const cols = f.screen.dimensions().cols;
    try f.screen.write(0, row, "\u{26a0}\u{fe0f}", .{}, .none);
    for (1..cols) |col| try f.screen.write(@intCast(col), row, "a", .{}, .none);
}

fn measureByCodepoint(f: *Fixture) void {
    f.renderer.caps.width_method = .wcwidth;
    f.screen.measure = .wcwidth;
}

test "a row the terminal measures wider changes no other row" {
    const warning = "\u{26a0}\u{fe0f}";
    const family = "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}\u{200d}\u{1f466}";
    const Case = struct { method: textmod.Method = .wcwidth, terminal: textmod.Measure = .unicode, glyph: []const u8 = warning, at: u16 };
    const cases = [_]Case{
        .{ .at = 0 },
        .{ .at = 5 },
        // It grows in the last column, where there is no room for it.
        .{ .at = 9 },
        // Two columns by cluster, and more than the row has by codepoint.
        .{ .method = .explicit, .terminal = .wcwidth, .glyph = family, .at = 0 },
        .{ .method = .explicit, .terminal = .wcwidth, .glyph = family, .at = 8 },
    };
    for (cases) |case| for ([_]?Mode{ null, .alt, .@"inline" }) |mode| for (0..3) |at| {
        const row: u16 = @intCast(at);
        var f: Fixture = try .init(testing.allocator, 10, 3);
        defer f.deinit();
        f.renderer.caps.width_method = case.method;
        f.screen.measure = f.renderer.caps.measure();
        var t: Term = try .init(testing.allocator, f.screen.dimensions());
        defer t.deinit();
        t.setMeasure(case.terminal);
        if (mode) |m| {
            f.out.clearRetainingCapacity();
            try f.renderer.enter(&f.out.writer, m, .{});
            try t.feed(f.written());
        }
        for (0..3) |other| for (0..10) |col| try f.screen.write(@intCast(col), @intCast(other), "z", .{}, .none);
        _ = try f.draw();
        try t.feed(f.written());
        for (0..10) |col| try f.screen.write(@intCast(col), row, "a", .{}, .none);
        try f.screen.write(case.at, row, case.glyph, .{}, .none);
        const stats = try f.draw();
        try expect.equal(f.written().len, stats.bytes);
        try t.feed(f.written());
        try testing.expect(t.autowrap);
        for (0..3) |other| {
            if (other == row) continue;
            for (0..10) |col| try testing.expectEqualStrings("z", t.screen().textAt(@intCast(col), @intCast(other)));
        }
    };
}

test "wrapping is off around the rows a terminal may measure wider, and no others" {
    // Every width agreed on, wide characters and marks among them: the mode
    // is never named.
    var agreed: Fixture = try .init(testing.allocator, 6, 2);
    defer agreed.deinit();
    measureByCodepoint(&agreed);
    try agreed.screen.write(0, 0, "\u{4e2d}", .{}, .none);
    try agreed.screen.write(2, 0, "e\u{301}", .{}, .none);
    _ = try agreed.draw();
    try testing.expect(std.mem.find(u8, agreed.written(), "\x1b[?7") == null);

    // Told the width, or measuring as this package does, the terminal agrees.
    for ([_]Caps{ .{ .width_method = .wcwidth, .explicit_width = true }, .{ .width_method = .unicode } }) |caps| {
        var f: Fixture = try .init(testing.allocator, 6, 1);
        defer f.deinit();
        f.renderer.caps = caps;
        f.screen.measure = caps.measure();
        try f.screen.write(0, 0, "\u{26a0}\u{fe0f}", .{}, .none);
        _ = try f.draw();
        try testing.expect(std.mem.find(u8, f.written(), "\x1b[?7") == null);
    }

    // Two such rows together are one stretch, and the row after them wraps.
    var f: Fixture = try .init(testing.allocator, 3, 4);
    defer f.deinit();
    measureByCodepoint(&f);
    try f.screen.write(0, 0, "x", .{}, .none);
    try drawOverrun(&f, 1);
    try drawOverrun(&f, 2);
    try f.screen.write(0, 3, "y", .{}, .none);
    try f.expectBytes("x\x1b[1E\x1b[?7l\u{26a0}\u{fe0f}aa\x1b[3;1H\u{26a0}\u{fe0f}aa\x1b[?7h\x1b[4;1Hy");
    // Drawn over with what is agreed on, the row is one like any other.
    try f.screen.write(0, 1, "a", .{}, .none);
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?7") == null);
}

test "wrapping stays off in a row that goes back to the saved origin" {
    // A terminal may save whether it wraps with the cursor, as DEC's did,
    // and so put it back on.
    var f: Fixture = try .init(testing.allocator, 6, 2);
    defer f.deinit();
    f.renderer.caps.width_method = .explicit;
    f.screen.measure = f.renderer.caps.measure();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    for (0..5) |col| try f.screen.write(@intCast(col), 0, "abcde"[col..][0..1], .{}, .none);
    try f.screen.write(5, 0, "\u{231a}\u{fe0e}", .{}, .none);
    _ = try f.draw();
    const bytes = f.written();
    const off = std.mem.find(u8, bytes, "\x1b[?7l").?;
    const row = bytes[off..std.mem.find(u8, bytes, "\x1b[?7h").?];
    try expect.equal(@as(usize, 1), std.mem.count(u8, row, "\x1b8"));
    try expect.equal(@as(usize, 1), std.mem.count(u8, row, "\x1b8\x1b[?7l"));
}

test "a printed row the terminal measures wider changes no other row" {
    var f: Fixture = try .init(testing.allocator, 6, 1);
    defer f.deinit();
    measureByCodepoint(&f);
    var t = try promptedTerm(6, 6, 0);
    defer t.deinit();
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());
    try f.screen.write(0, 0, "v", .{}, .none);
    var lines: Screen = try .init(testing.allocator, .{ .cols = 6, .rows = 3 });
    defer lines.deinit();
    lines.measure = .wcwidth;
    for ([_][]const u8{ "first", "\u{26a0}\u{fe0f}aaaaa", "last" }, 0..) |text, row| {
        _ = try lines.window().printSegment(.{ .text = text }, .{ .row = @intCast(row), .wrap = .none });
    }
    f.out.clearRetainingCapacity();
    const stats = try f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null);
    try expect.equal(f.written().len, stats.bytes);
    try expect.equal(@as(usize, 1), std.mem.count(u8, f.written(), "\x1b[?7l"));
    try t.feed(f.written());
    try testing.expect(t.autowrap);
    try expectRowShown(&t, 0, "first");
    try expectRowShown(&t, 1, "\u{26a0}\u{fe0f}aaaa");
    try expectRowShown(&t, 2, "last");
    try expectRowShown(&t, 3, "v");
}

test "after a frame cut anywhere, the terminal wraps again for the next one and after leaving" {
    var whole: Fixture = try .init(testing.allocator, 5, 2);
    defer whole.deinit();
    measureByCodepoint(&whole);
    try drawOverrun(&whole, 0);
    for (0..5) |col| try whole.screen.write(@intCast(col), 1, "z", .{}, .none);
    try whole.renderer.enter(&whole.out.writer, .alt, .{});
    _ = try whole.draw();
    try testing.expect(std.mem.find(u8, whole.written(), "\x1b[?7l") != null);
    for (0..whole.written().len) |prefix| for ([_]bool{ true, false }) |leaving| {
        var f: Fixture = try .init(testing.allocator, 5, 2);
        defer f.deinit();
        measureByCodepoint(&f);
        var t: Term = try .init(testing.allocator, f.screen.dimensions());
        defer t.deinit();
        t.setMeasure(.unicode);
        try f.renderer.enter(&f.out.writer, .alt, .{});
        try t.feed(f.written());
        try drawOverrun(&f, 0);
        for (0..5) |col| try f.screen.write(@intCast(col), 1, "z", .{}, .none);
        var bytes: [256]u8 = undefined;
        var blocked: Writer = .fixed(bytes[0..prefix]);
        try expect.failure(error.WriteFailed, f.renderer.draw(&blocked, &f.screen, null));
        try t.feed(blocked.buffered());
        f.out.clearRetainingCapacity();
        if (leaving) {
            try f.renderer.leave(&f.out.writer);
            try t.feed(f.written());
        } else {
            const stats = try f.draw();
            try expect.equal(f.written().len, stats.bytes);
            try t.feed(f.written());
            for (0..5) |col| try testing.expectEqualStrings("z", t.screen().textAt(@intCast(col), 1));
        }
        try testing.expect(t.autowrap);
    };
}

test "a frame that turned wrapping off is made good on the way back until the terminal has all of it" {
    const back = "\x1b\\\x1b]8;;\x1b\\\x1b[?7h";
    var f: Fixture = try .init(testing.allocator, 4, 1);
    defer f.deinit();
    measureByCodepoint(&f);
    try f.renderer.enter(&f.out.writer, .alt, .{});
    try drawOverrun(&f, 0);
    _ = try f.draw();
    // A frame after it does not say the terminal has the first.
    try f.screen.fill(.{ .col = 0, .row = 0, .cols = 4, .rows = 1 }, .blank(.{}));
    _ = try f.draw();
    f.out.clearRetainingCapacity();
    try internal.leaveUnsent(&f.renderer, &f.out.writer);
    try testing.expect(std.mem.startsWith(u8, f.written(), back));

    try f.renderer.enter(&f.out.writer, .alt, .{});
    try drawOverrun(&f, 0);
    _ = try f.draw();
    internal.sent(&f.renderer);
    f.out.clearRetainingCapacity();
    try internal.leaveUnsent(&f.renderer, &f.out.writer);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?7") == null);
}

test "a cluster the models disagree about is written with its width when the terminal takes one" {
    var f: Fixture = try .init(testing.allocator, 12, 2);
    defer f.deinit();
    f.renderer.caps.width_method = .wcwidth;
    f.renderer.caps.explicit_width = true;
    f.screen.measure = .wcwidth;

    try f.screen.write(0, 0, "\u{26a0}\u{fe0f}", .{}, .none);
    try f.screen.write(1, 0, "a", .{}, .none);
    const stats = try f.draw();
    try f.expectBytesAgain("\x1b]66;w=1;\u{26a0}\u{fe0f}\x1b\\a");
    try expect.equal(@as(u32, 1), stats.told);
    // The row was diffed, not repainted, and the cursor is still trusted.
    try expect.equal(@as(u32, 0), stats.repainted);
    try expect.equal(Point{ .col = 2, .row = 0 }, f.renderer.own_cursor.?);
    try testing.expect(!f.renderer.untrusted[0]);
}

test "told every width, the terminal is told everything but ASCII" {
    var f: Fixture = try .init(testing.allocator, 12, 1);
    defer f.deinit();
    f.renderer.caps.width_method = .explicit;
    f.renderer.caps.explicit_width = true;
    f.screen.measure = .explicit;

    try f.screen.write(0, 0, "a", .{}, .none);
    try f.screen.write(1, 0, "\u{e9}", .{}, .none);
    try f.screen.write(2, 0, "\u{4e2d}", .{}, .none);
    const stats = try f.draw();
    try f.expectBytesAgain("a\x1b]66;w=1;\u{e9}\x1b\\\x1b]66;w=2;\u{4e2d}\x1b\\\x1b[0K");
    try expect.equal(@as(u32, 2), stats.told);
}

test "a terminal that measures clusters is never told a width" {
    var f: Fixture = try .init(testing.allocator, 12, 1);
    defer f.deinit();
    f.renderer.caps.explicit_width = true;
    try f.screen.write(0, 0, "\u{26a0}\u{fe0f}", .{}, .none);
    try f.screen.write(2, 0, "\u{4e2d}", .{}, .none);
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b]66") == null);
}

test "a scaled grapheme is one sequence and its block is never written" {
    var f: Fixture = try .init(testing.allocator, 8, 3);
    defer f.deinit();
    f.renderer.caps.scaled_text = true;

    try testing.expect(try f.screen.writeScaled(1, 0, "\u{4e2d}", .{ .bold = true }, .none, 2));
    try f.screen.write(5, 0, "a", .{}, .none);
    try f.screen.write(0, 1, "b", .{}, .none);
    try f.screen.write(5, 1, "c", .{}, .none);
    const stats = try f.draw();
    try f.expectBytesAgain(
        " \x1b[1m\x1b]66;s=2:w=2;\u{4e2d}\x1b\\\x1b[0ma\x1b[0K\x1b[1Eb\x1b[6Gc\x1b[0K",
    );
    try expect.equal(@as(u32, 1), stats.scaled);
    try f.expectBytes("");
    f.screen.damageAll();
    try f.expectBytes("");
}

test "on a terminal without the protocol a scaled grapheme is drawn at its own size" {
    var f: Fixture = try .init(testing.allocator, 8, 2);
    defer f.deinit();
    try testing.expect(try f.screen.writeScaled(0, 0, "a", .{ .bold = true }, .none, 2));
    try f.screen.write(2, 1, "c", .{}, .none);
    // The block's cells are blanks in the head's style, and the cursor is
    // stepped past nothing: every cell of the block is written.
    try f.expectBytes("\x1b[1ma \x1b[1E  \x1b[0mc");
    try f.expectBytes("");
}

test "a scaled grapheme on a terminal without the protocol is remembered as it was shown" {
    var f: Fixture = try .init(testing.allocator, 8, 3);
    defer f.deinit();
    try testing.expect(try f.screen.writeScaled(1, 0, "a", .{}, .none, 2));
    _ = try f.draw();
    try f.expectBytes("");
    f.screen.damageAll();
    try f.expectBytes("");
    // A change elsewhere on the row does not bring the head with it.
    try f.screen.write(6, 0, "x", .{}, .none);
    const stats = try f.draw();
    try expect.equal(@as(u32, 1), stats.cells);
    try f.expectBytesAgain("\x1b[7Gx");
}

test "a scaled grapheme reaches the emulator as the block it is" {
    var f: Fixture = try .init(testing.allocator, 8, 3);
    defer f.deinit();
    f.renderer.caps.scaled_text = true;
    var t: Term = try .init(testing.allocator, f.screen.dimensions());
    defer t.deinit();
    t.setMeasure(.unicode);

    try testing.expect(try f.screen.writeScaled(1, 0, "\u{4e2d}", .{}, .none, 2));
    try f.screen.write(5, 1, "c", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());
    try term_mod.expectScreensEqual(&f.screen, t.screen());

    // Written over, the block goes on both sides the same way.
    try f.screen.write(2, 1, "x", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());
    try term_mod.expectScreensEqual(&f.screen, t.screen());
}

test "draw follows setCaps, before and after enter" {
    var f: Fixture = try .init(testing.allocator, 8, 2);
    defer f.deinit();
    const link = try f.screen.link("https://ziglang.org", "");
    try f.screen.write(0, 0, "x", .{ .fg = .rgb(255, 128, 0) }, link);

    // Before entering nothing is written, and the frame is the new
    // capabilities': no link, and the colour from the palette.
    var caps = f.renderer.capabilities();
    caps.osc8 = false;
    caps.color_profile = .palette;
    f.out.clearRetainingCapacity();
    try f.renderer.setCaps(&f.out.writer, caps);
    try testing.expectEqualStrings("", f.written());
    try testing.expect(std.meta.eql(caps, f.renderer.capabilities()));
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[38;5;208mx") != null);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b]8;") == null);

    // Entering takes the same ones.
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .alt, .{});
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?2027h") != null);
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[38;5;208mx") != null);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b]8;") == null);

    // After entering, the modes that differ go out at once and the next
    // frame is drawn again under the new ones.
    caps.osc8 = true;
    caps.color_profile = .rgb;
    caps.width_method = .wcwidth;
    f.out.clearRetainingCapacity();
    try f.renderer.setCaps(&f.out.writer, caps);
    try testing.expectEqualStrings("\x1b[?2027l", f.written());
    // A screen still measured for the old ones is not drawn for the new.
    try expect.failure(error.MeasureMismatch, f.draw());
    f.screen.measure = caps.measure();
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[38;2;255;128;0m") != null);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b]8;;https://ziglang.org\x1b\\x") != null);
    try f.expectBytes("");

    // Leaving keeps them, for the next entry and for frames without one.
    try f.renderer.leave(&f.out.writer);
    try testing.expect(std.meta.eql(caps, f.renderer.capabilities()));
}

test "capabilities the writer refused are not drawn for" {
    var f: Fixture = try .init(testing.allocator, 4, 1);
    defer f.deinit();
    try f.renderer.enter(&f.out.writer, .alt, .{});
    const was = f.renderer.capabilities();
    var caps = was;
    caps.width_method = .wcwidth;
    var refused: Writer = .fixed(&.{});
    try expect.failure(error.WriteFailed, f.renderer.setCaps(&refused, caps));
    try testing.expect(std.meta.eql(was, f.renderer.capabilities()));
    try f.screen.write(0, 0, "a", .{}, .none);
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "a") != null);
}

test "a change of how wide ambiguous characters are repaints every row" {
    var f: Fixture = try .init(testing.allocator, 12, 3);
    defer f.deinit();
    // Both models agree about each of these, so no row drifts.
    try f.screen.write(0, 0, "\u{2502}", .{}, .none);
    try f.screen.write(1, 0, "a", .{}, .none);
    try f.screen.write(0, 2, "b", .{}, .none);
    _ = try f.draw();
    try testing.expect(!f.renderer.untrusted[0]);
    try f.expectBytes("");

    var caps = f.renderer.capabilities();
    caps.ambiguous = .wide;
    try f.renderer.setCaps(&f.out.writer, caps);
    f.screen.measure = caps.measure();
    const stats = try f.draw();
    try expect.equal(@as(u32, 3), stats.rows);
    try testing.expect(std.mem.find(u8, f.written(), "\u{2502}") != null);
    try testing.expect(std.mem.find(u8, f.written(), "b") != null);
    try f.expectBytes("");
}

test "cached row safety follows scrolled previous rows" {
    var f: Fixture = try .init(testing.allocator, 4, 4);
    defer f.deinit();

    f.renderer.untrusted[2] = true;
    f.renderer.shiftPrev(0, 3, 1, true);
    try testing.expect(f.renderer.untrusted[1]);
    try testing.expect(!f.renderer.untrusted[2]);
    try testing.expect(!f.renderer.untrusted[3]);

    f.renderer.shiftPrev(0, 3, 2, false);
    try testing.expect(f.renderer.untrusted[3]);
    try testing.expect(!f.renderer.untrusted[0]);
    try testing.expect(!f.renderer.untrusted[1]);
}

test "a screen of the wrong size is refused rather than drawn" {
    var f: Fixture = try .init(testing.allocator, 4, 2);
    defer f.deinit();
    try f.screen.resize(.{ .cols = 5, .rows = 2 });
    try expect.failure(error.SizeMismatch, f.draw());
}

test "a screen measured otherwise is refused and writes nothing" {
    var f: Fixture = try .init(testing.allocator, 6, 2);
    defer f.deinit();
    try f.screen.write(0, 0, "a", .{}, .none);
    const others = [_]textmod.Measure{ .wcwidth, .explicit, .{ .method = .unicode, .ambiguous = .wide } };
    for (others) |other| {
        f.screen.measure = other;
        try expect.failure(error.MeasureMismatch, f.draw());
        try testing.expectEqualStrings("", f.written());
        // And the other way round: the same screen, other capabilities.
        f.screen.measure = .unicode;
        const caps = f.renderer.caps;
        f.renderer.caps.width_method = other.method;
        f.renderer.caps.ambiguous = other.ambiguous;
        try expect.failure(error.MeasureMismatch, f.draw());
        try testing.expectEqualStrings("", f.written());
        f.renderer.caps = caps;
    }
    // The refusals left the damage and the renderer as they were.
    try f.expectBytes("a");

    // Printed rows are measured the same way, or refused the same way.
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    var lines = try printedLines(6, &.{"log"}, .{});
    defer lines.deinit();
    for (others) |other| {
        f.out.clearRetainingCapacity();
        lines.measure = other;
        try expect.failure(error.MeasureMismatch, f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null));
        lines.measure = .unicode;
        f.screen.measure = other;
        try expect.failure(error.MeasureMismatch, f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null));
        f.screen.measure = .unicode;
        try testing.expectEqualStrings("", f.written());
    }
    const stats = try f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null);
    try expect.equal(@as(u32, 1), stats.printed);
}

const term_mod = @import("term.zig");
const Term = term_mod.Term;

/// A terminal with a prompt's worth of lines already on it, so the cursor is
/// somewhere down the screen the way it is when a program starts.
fn promptedTerm(cols: u16, rows: u16, lines: u16) !Term {
    var t: Term = try .init(testing.allocator, .{ .cols = cols, .rows = rows });
    errdefer t.deinit();
    t.setMeasure(.unicode);
    var i: u16 = 0;
    while (i < lines) : (i += 1) {
        var buf: [16]u8 = undefined;
        try t.feed(try std.mem.print(&buf, "line {d}\r\n", .{i}));
    }
    return t;
}

fn expectRowText(t: *const Term, row: u16, want: []const u8) !void {
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    var col: u16 = 0;
    while (col < t.screen().dimensions().cols) : (col += 1) {
        const g = t.screen().textAt(col, row);
        @memcpy(buf[n..][0..g.len], g);
        n += g.len;
    }
    try testing.expectEqualStrings(want, std.mem.trimEnd(u8, buf[0..n], " "));
}

test "entering inline mode takes the rows at the cursor and leaves the prompt above" {
    var f: Fixture = try .init(testing.allocator, 10, 3);
    defer f.deinit();
    var t = try promptedTerm(10, 8, 2);
    defer t.deinit();

    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try testing.expectEqualStrings("\x1b[?2027h\x1b[0m\r\n\n\x1b[2A\x1b7\x1b[0J\x1b[?25l", f.written());
    try t.feed(f.written());
    try expect.equal(@as(u16, 2), t.position().row);
    try expect.equal(@as(u16, 2), t.savedCursor().?.row);

    try f.screen.write(0, 0, "a", .{}, .none);
    try f.screen.write(4, 2, "b", .{ .bold = true }, .none);
    _ = try f.draw();
    try t.feed(f.written());
    try expectRowText(&t, 0, "line 0");
    try expectRowText(&t, 1, "line 1");
    try expectRowText(&t, 2, "a");
    try expectRowText(&t, 4, "    b");
    try testing.expect(t.screen().readCell(4, 4).?.style.bold);

    // Nothing changed: nothing written, even with every row claimed.
    try f.expectBytes("");
    f.screen.damageAll();
    try f.expectBytes("");
}

test "an inline screen at the bottom of the terminal scrolls it to make room" {
    var f: Fixture = try .init(testing.allocator, 10, 3);
    defer f.deinit();
    var t = try promptedTerm(10, 4, 3);
    defer t.deinit();

    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());
    // Two lines scrolled off; the third is the row above the screen.
    try expectRowText(&t, 0, "line 2");
    try expect.equal(@as(u16, 1), t.savedCursor().?.row);

    try f.screen.write(0, 2, "x", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());
    try expectRowText(&t, 3, "x");
    try f.expectBytes("");
}

test "the cursor is moved relative to the saved origin in inline mode" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});

    // Down and across from the origin is two moves; there is no absolute one.
    try f.screen.write(3, 2, "x", .{}, .none);
    try f.expectBytes("\x1b[2B\x1b[4Gx");
    // Back to the origin, restoring it is two bytes and the shortest.
    try f.screen.write(0, 0, "y", .{}, .none);
    try f.expectBytes("\x1b8y");
    // Along a row, the column is absolute and allowed.
    try f.screen.write(3, 0, "w", .{}, .none);
    try f.expectBytes("\x1b[4Gw");
    // With the cursor untrusted, the origin is restored and the move made
    // from there.
    f.renderer.own_cursor = null;
    try f.screen.write(5, 5, "z", .{}, .none);
    try f.expectBytes("\x1b8\x1b[5B\x1b[6Gz");
    try testing.expect(std.mem.find(u8, f.written(), "H") == null);
}

test "growing an inline screen takes more rows and keeps what was above" {
    var f: Fixture = try .init(testing.allocator, 10, 2);
    defer f.deinit();
    var t = try promptedTerm(10, 5, 2);
    defer t.deinit();

    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());
    try f.screen.write(0, 0, "a", .{}, .none);
    try f.screen.write(0, 1, "b", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());

    // Four rows from row 2 of a five-row terminal: one row scrolls off.
    try f.screen.resize(.{ .cols = 10, .rows = 4 });
    try f.renderer.resize(.{ .cols = 10, .rows = 4 });
    try f.screen.write(0, 3, "d", .{}, .none);
    _ = try f.draw();
    try testing.expect(std.mem.startsWith(u8, f.written(), "\x1b]8;;\x1b\\\x1b[0m\x1b8\n\n\n\x1b[3A\x1b7\x1b[0J"));
    try t.feed(f.written());
    try expectRowText(&t, 0, "line 1");
    try expect.equal(@as(u16, 1), t.savedCursor().?.row);
    try expectRowText(&t, 1, "a");
    try expectRowText(&t, 2, "b");
    try expectRowText(&t, 3, "");
    try expectRowText(&t, 4, "d");
    try f.expectBytes("");
}

test "after a resize every row is written, the blank ones erased" {
    var f: Fixture = try .init(testing.allocator, 6, 3);
    defer f.deinit();
    try f.screen.write(0, 2, "x", .{}, .none);
    _ = try f.draw();

    // The window grows a row. The terminal kept the "x" where it was; the
    // new layout has nothing there, and the old frame is not what the
    // terminal is known to show, so the row is erased, not skipped.
    const size: Size = .{ .cols = 6, .rows = 4 };
    try f.screen.resize(size);
    try f.renderer.resize(size);
    f.screen.clear();
    try f.screen.write(0, 3, "y", .{}, .none);
    try f.expectBytes("\x1b]8;;\x1b\\\x1b[0m" ++
        "\x1b[1;1H\x1b[0K\x1b[2d\x1b[0K\x1b[3d\x1b[0K" ++
        "\x1b[4dy\x1b[0K");
    try f.expectBytes("");
}

test "a repaint erases a row the previous frame took to be blank" {
    var f: Fixture = try .init(testing.allocator, 6, 2);
    defer f.deinit();
    var t: Term = try .init(testing.allocator, .{ .cols = 6, .rows = 2 });
    defer t.deinit();
    t.setMeasure(.unicode);
    _ = try f.draw();

    // Something wrote to the terminal behind the renderer's back; the
    // screen has nothing on that row, and a repaint is the way back.
    try t.feed("\x1b[1;1Hjunk");
    f.renderer.repaint();
    _ = try f.draw();
    try t.feed(f.written());
    try term_mod.expectScreensEqual(&f.screen, t.screen());
}

test "a row repainted on suspicion is written whole even where it is blank" {
    var f: Fixture = try .init(testing.allocator, 6, 2);
    defer f.deinit();
    _ = try f.draw();
    f.renderer.repaintRow(1);
    try f.expectBytes("\x1b[2d\x1b[0K");
    try f.expectBytes("");
}

test "shrinking an inline screen gives its rows back blank" {
    var f: Fixture = try .init(testing.allocator, 10, 4);
    defer f.deinit();
    var t = try promptedTerm(10, 8, 1);
    defer t.deinit();

    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());
    for (0..4) |row| try f.screen.write(0, @intCast(row), "x", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());
    try expectRowText(&t, 4, "x");

    try f.screen.resize(.{ .cols = 10, .rows = 2 });
    try f.renderer.resize(.{ .cols = 10, .rows = 2 });
    _ = try f.draw();
    try t.feed(f.written());
    try expectRowText(&t, 0, "line 0");
    try expectRowText(&t, 1, "x");
    try expectRowText(&t, 2, "x");
    try expectRowText(&t, 3, "");
    try expectRowText(&t, 4, "");
    try expect.equal(@as(u16, 1), t.savedCursor().?.row);
    try f.expectBytes("");

    // To none at all, and back.
    try f.screen.resize(.{ .cols = 10, .rows = 0 });
    try f.renderer.resize(.{ .cols = 10, .rows = 0 });
    _ = try f.draw();
    try t.feed(f.written());
    try expectRowText(&t, 0, "line 0");
    for (1..8) |row| try expectRowText(&t, @intCast(row), "");
    try f.screen.resize(.{ .cols = 10, .rows = 1 });
    try f.renderer.resize(.{ .cols = 10, .rows = 1 });
    try f.screen.write(0, 0, "y", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());
    try expectRowText(&t, 0, "line 0");
    try expectRowText(&t, 1, "y");
}

test "a repaint in inline mode starts from a blank screen at the origin" {
    var f: Fixture = try .init(testing.allocator, 10, 3);
    defer f.deinit();
    var t = try promptedTerm(10, 6, 1);
    defer t.deinit();
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());
    try f.screen.write(2, 1, "x", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());

    // The terminal is written to behind the renderer's back.
    try t.feed("\x1b[3;1Hjunk");
    f.renderer.repaint();
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b8\x1b[0J") != null);
    try t.feed(f.written());
    try expectRowText(&t, 1, "");
    try expectRowText(&t, 2, "  x");
    try expectRowText(&t, 3, "");
    try f.expectBytes("");
}

test "inline mode never writes a scrolling region" {
    var f: Fixture = try .init(testing.allocator, 10, 12);
    defer f.deinit();
    f.renderer.caps.scroll_detection = true;
    f.renderer.caps.su = true;
    f.renderer.caps.decstbm = true;
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    for (0..12) |row| {
        var buf: [8]u8 = undefined;
        const text = try std.mem.print(&buf, "r{d:0>2}", .{row});
        for (text, 0..) |c, i| try f.screen.write(@intCast(i), @intCast(row), &.{c}, .{}, .none);
    }
    _ = try f.draw();
    f.screen.scroll(.fromSize(f.screen.dimensions()), 1);
    const stats = try f.draw();
    try expect.equal(@as(u32, 0), stats.scrolled);
    try testing.expect(std.mem.find(u8, f.written(), "r") == null);
    try testing.expect(std.mem.find(u8, f.written(), "S") == null);
}

test "leaving inline mode puts the cursor below the screen and keeps the frame" {
    var f: Fixture = try .init(testing.allocator, 10, 3);
    defer f.deinit();
    var t = try promptedTerm(10, 8, 1);
    defer t.deinit();
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());
    try f.screen.write(0, 2, "x", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());

    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try testing.expectEqualStrings("\x1b[?2026l\x1b[0m\x1b[?25h\x1b[?2027l\x1b8\x1b[2B\n\r", f.written());
    try t.feed(f.written());
    try expect.equal(@as(u16, 4), t.position().row);
    try expect.equal(@as(u16, 0), t.position().col);
    try expectRowText(&t, 3, "x");
    try testing.expect(t.screen().cursor.visible);

    // At the bottom of the terminal the line feed scrolls, and the frame
    // moves up with everything else.
    var g: Fixture = try .init(testing.allocator, 10, 2);
    defer g.deinit();
    var u = try promptedTerm(10, 3, 1);
    defer u.deinit();
    g.out.clearRetainingCapacity();
    try g.renderer.enter(&g.out.writer, .@"inline", .{});
    try u.feed(g.written());
    try g.screen.write(0, 1, "y", .{}, .none);
    _ = try g.draw();
    try u.feed(g.written());
    g.out.clearRetainingCapacity();
    try g.renderer.leave(&g.out.writer);
    try u.feed(g.written());
    try expect.equal(@as(u16, 2), u.position().row);
    try expectRowText(&u, 1, "y");
    try expectRowText(&u, 2, "");
}

const shakedown = @import("shakedown");
const aegis = @import("dependencies.zig").aegis;
const gen = shakedown.gen;
const Source = shakedown.Source;
const repeat = shakedown.corpus.repeat;
const Window = @import("screen.zig").window_api.Window;

/// A row of the terminal as text, each cluster once however many columns
/// it covers, trailing blanks off.
fn expectRowShown(t: *const Term, row: u16, want: []const u8) !void {
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    var col: u16 = 0;
    while (col < t.screen().dimensions().cols) : (col += 1) {
        if (t.screen().readCell(col, row).?.isTail()) continue;
        const g = t.screen().textAt(col, row);
        @memcpy(buf[n..][0..g.len], g);
        n += g.len;
    }
    try testing.expectEqualStrings(want, std.mem.trimEnd(u8, buf[0..n], " "));
}

/// A grid of printed rows, one string a row.
fn printedLines(cols: u16, rows: []const []const u8, style: Style) !Screen {
    var lines: Screen = try .init(testing.allocator, .{ .cols = cols, .rows = @intCast(rows.len) });
    errdefer lines.deinit();
    lines.measure = .unicode;
    for (rows, 0..) |text, row| {
        _ = try lines.window().printSegment(.{ .text = text, .style = style }, .{ .row = @intCast(row), .wrap = .none });
    }
    return lines;
}

test "rows printed above an inline screen sit where it was, and it moves down under them" {
    var f: Fixture = try .init(testing.allocator, 10, 2);
    defer f.deinit();
    var t = try promptedTerm(10, 8, 1);
    defer t.deinit();
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());
    try f.screen.write(0, 0, "v", .{}, .none);
    try f.screen.write(3, 1, "w", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());

    var lines = try printedLines(10, &.{ "done one", "done two" }, .{});
    defer lines.deinit();
    f.out.clearRetainingCapacity();
    const stats = try f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null);
    // Back to the origin, erased down, the two rows, the screen's rows
    // taken under them, and the screen drawn on blank rows: only the cells
    // that are not blank, and no erase of a row already blank.
    try testing.expectEqualStrings("\x1b8\x1b[0Jdone one\r\ndone two\r\n\n\x1b[1A\x1b7\x1b[0Jv\x1b[1B\x1b[4Gw", f.written());
    try expect.equal(f.written().len, stats.bytes);
    try expect.equal(@as(u32, 2), stats.printed);
    try t.feed(f.written());
    try expectRowShown(&t, 0, "line 0");
    try expectRowShown(&t, 1, "done one");
    try expectRowShown(&t, 2, "done two");
    try expectRowShown(&t, 3, "v");
    try expectRowShown(&t, 4, "   w");
    try expect.equal(@as(u16, 3), t.savedCursor().?.row);
    // The screen is where the renderer thinks it is: nothing to draw, and a
    // change lands on the right row.
    try f.expectBytes("");
    try f.screen.write(5, 1, "z", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());
    try expectRowShown(&t, 4, "   w z");

    // Leaving puts the cursor under the screen, the printed rows above it.
    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try t.feed(f.written());
    try expect.equal(@as(u16, 5), t.position().row);
}

test "rows printed at the bottom of the terminal scroll it, and the screen stays at the bottom" {
    var f: Fixture = try .init(testing.allocator, 8, 2);
    defer f.deinit();
    var t = try promptedTerm(8, 4, 3);
    defer t.deinit();
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());
    try f.screen.write(0, 1, "s", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());

    // More rows than the terminal has: the first go up past its top.
    var lines = try printedLines(8, &.{ "p0", "p1", "p2", "p3", "p4" }, .{});
    defer lines.deinit();
    f.out.clearRetainingCapacity();
    _ = try f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null);
    try t.feed(f.written());
    try expectRowShown(&t, 0, "p3");
    try expectRowShown(&t, 1, "p4");
    try expectRowShown(&t, 2, "");
    try expectRowShown(&t, 3, "s");
    try expect.equal(@as(u16, 2), t.savedCursor().?.row);
    try f.expectBytes("");

    // Printing again, one row: it goes up with the rest.
    var one = try printedLines(8, &.{"p5"}, .{});
    defer one.deinit();
    f.out.clearRetainingCapacity();
    _ = try f.renderer.printAbove(&f.out.writer, &one, &f.screen, null);
    try t.feed(f.written());
    try expectRowShown(&t, 0, "p4");
    try expectRowShown(&t, 1, "p5");
    try expectRowShown(&t, 3, "s");
}

test "printed rows keep their styles and links, and the rows scrolled in under them are blank" {
    var f: Fixture = try .init(testing.allocator, 12, 1);
    defer f.deinit();
    var t = try promptedTerm(12, 3, 2);
    defer t.deinit();
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());

    var lines: Screen = try .init(testing.allocator, .{ .cols = 12, .rows = 2 });
    defer lines.deinit();
    lines.measure = .unicode;
    const link = try lines.link("https://example.org/", "");
    _ = try lines.window().print(&.{
        .{ .text = "ok ", .style = .{ .bold = true } },
        .{ .text = "\u{4e2d}\u{6587}", .style = .{ .bg = .ansi(.red) }, .link = link },
    }, .{ .wrap = .none });
    _ = try lines.window().printSegment(.{ .text = "e\u{301}", .style = .{ .italic = true } }, .{ .row = 1, .wrap = .none });
    try f.screen.write(0, 0, "x", .{}, .none);
    f.out.clearRetainingCapacity();
    _ = try f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null);
    try t.feed(f.written());
    try expectRowShown(&t, 0, "ok \u{4e2d}\u{6587}");
    try expectRowShown(&t, 1, "e\u{301}");
    try expectRowShown(&t, 2, "x");
    const s = t.screen();
    try testing.expect(s.readCell(0, 0).?.style.bold);
    try testing.expect(s.readCell(3, 0).?.style.bg.eql(.ansi(.red)));
    try testing.expectEqualStrings("https://example.org/", s.target(s.readCell(3, 0).?.link).?.uri);
    try testing.expect(s.readCell(7, 0).?.link == .none);
    try testing.expect(s.readCell(7, 0).?.style.bg.eql(.default));
    try testing.expect(s.readCell(0, 1).?.style.italic);
    try testing.expect(std.meta.eql(s.readCell(5, 1).?.style, Style{}));
    try testing.expect(std.meta.eql(s.readCell(5, 2).?.style, Style{}));
    try f.expectBytes("");
}

test "printing above takes the rows a resized screen needs, and is refused outside inline mode" {
    var f: Fixture = try .init(testing.allocator, 6, 1);
    defer f.deinit();
    var t = try promptedTerm(6, 6, 1);
    defer t.deinit();
    var lines = try printedLines(6, &.{"log"}, .{});
    defer lines.deinit();
    var narrow = try printedLines(5, &.{"log"}, .{});
    defer narrow.deinit();

    // Before entering, and on the alternate screen, there is no above.
    try expect.failure(error.NotInline, f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null));
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .alt, .{});
    try expect.failure(error.NotInline, f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null));
    try f.renderer.leave(&f.out.writer);

    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());
    f.out.clearRetainingCapacity();
    try expect.failure(error.SizeMismatch, f.renderer.printAbove(&f.out.writer, &narrow, &f.screen, null));
    try testing.expectEqualStrings("", f.written());

    // The screen grows by two rows in the same frame as the print.
    try f.screen.resize(.{ .cols = 6, .rows = 3 });
    try f.renderer.resize(.{ .cols = 6, .rows = 3 });
    try f.screen.write(0, 2, "b", .{}, .none);
    _ = try f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null);
    try t.feed(f.written());
    try expectRowShown(&t, 1, "log");
    try expectRowShown(&t, 4, "b");
    try expect.equal(@as(u16, 2), t.savedCursor().?.row);
    try f.expectBytes("");

    // No rows to print is a frame like any other.
    var empty: Screen = try .init(testing.allocator, .{ .cols = 6, .rows = 0 });
    defer empty.deinit();
    empty.measure = .unicode;
    f.out.clearRetainingCapacity();
    const stats = try f.renderer.printAbove(&f.out.writer, &empty, &f.screen, null);
    try expect.equal(@as(usize, 0), stats.bytes);
}

/// The inline print, any rows on any screen at any place in the terminal,
/// read back through the emulator.
fn printAboveHolds(gpa: Allocator, src: *Source) !void {
    const cols = gen.intRange(src, u16, 1, 12);
    const term_rows = gen.intRange(src, u16, 2, 10);
    const view_rows = gen.intRange(src, u16, 1, term_rows - 1);
    const prompt = gen.intRange(src, u16, 0, term_rows);
    const pieces = [_][]const u8{ "a", "bc", " ", "\u{4e2d}", "e\u{301}", "\u{1f469}\u{200d}\u{1f680}" };

    var f: Fixture = try .init(gpa, cols, view_rows);
    defer f.deinit();
    var t: Term = try .init(gpa, .{ .cols = cols, .rows = term_rows });
    defer t.deinit();
    t.setMeasure(.unicode);
    for (0..prompt) |_| try t.feed("$\r\n");
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .@"inline", .{});
    try t.feed(f.written());

    // What the terminal shows from the top, the slow way: every row that
    // went out, the screen's rows last.
    var shown: std.ArrayList([]const u8) = .empty;
    defer {
        for (shown.items) |row| gpa.free(row);
        shown.deinit(gpa);
    }

    const rounds = gen.intRange(src, u8, 1, 4);
    for (0..rounds) |_| {
        f.screen.clear();
        for (0..view_rows) |row| {
            const piece = pieces[gen.intRange(src, usize, 0, pieces.len - 1)];
            _ = try f.screen.window().printSegment(.{ .text = piece, .style = .{ .bold = gen.boolean(src) } }, .{ .row = @intCast(row), .wrap = .none });
        }
        const count = gen.intRange(src, u16, 0, 2 * term_rows);
        var lines: Screen = try .init(gpa, .{ .cols = cols, .rows = count });
        defer lines.deinit();
        lines.measure = .unicode;
        for (0..count) |row| {
            var at: Window.Print = .{ .row = @intCast(row) };
            for (0..gen.intRange(src, u8, 0, 4)) |_| {
                const piece = pieces[gen.intRange(src, usize, 0, pieces.len - 1)];
                at = try lines.window().printSegment(.{ .text = piece, .style = .{ .italic = gen.boolean(src) } }, .{ .col = at.col, .row = at.row, .wrap = .none });
                at.row = @intCast(row);
            }
            var buf: std.Io.Writer.Allocating = .init(gpa);
            defer buf.deinit();
            try lines.window().copyText(&buf.writer, @intCast(row), 0, cols);
            try shown.append(gpa, try gpa.dupe(u8, std.mem.trimEnd(u8, buf.written(), " ")));
        }
        f.out.clearRetainingCapacity();
        const stats = try f.renderer.printAbove(&f.out.writer, &lines, &f.screen, null);
        try expect.equal(f.written().len, stats.bytes);
        try t.feed(f.written());

        // The screen's rows are at the bottom of what was written, and match.
        const origin = t.savedCursor().?.row;
        try testing.expect(origin + view_rows <= term_rows);
        for (0..view_rows) |row| {
            for (0..cols) |col| {
                const want = f.screen.readCell(@intCast(col), @intCast(row)).?;
                const got = t.screen().readCell(@intCast(col), @intCast(origin + row)).?;
                try testing.expectEqualStrings(f.screen.textAt(@intCast(col), @intCast(row)), t.screen().textAt(@intCast(col), @intCast(origin + row)));
                try expect.equal(want.style.bold, got.style.bold);
            }
        }
        // The printed rows are the rows just above it, the latest last.
        var above = origin;
        var k = shown.items.len;
        while (above > 0 and k > 0) {
            above -= 1;
            k -= 1;
            try expectRowShown(&t, above, shown.items[k]);
        }
        try f.expectBytes("");
    }
}

test "rows printed above any inline screen anywhere in the terminal read back above it" {
    try shakedown.check(testing.allocator, {}, struct {
        fn body(_: void, case: *shakedown.Case) !void {
            try printAboveHolds(testing.allocator, case.source);
        }
    }.body, .{});
}

test "the shortest cursor move is the one written" {
    const cases = [_]struct { from: Point, to: Point, bytes: []const u8 }{
        // Along a row: a carriage return beats everything to column one.
        .{ .from = .{ .col = 9, .row = 0 }, .to = .{ .col = 0, .row = 0 }, .bytes = "\r" },
        // Three columns back is three backspaces, not a four-byte escape.
        .{ .from = .{ .col = 9, .row = 0 }, .to = .{ .col = 6, .row = 0 }, .bytes = "\x08\x08\x08" },
        // Further than that, the escape wins.
        .{ .from = .{ .col = 9, .row = 0 }, .to = .{ .col = 1, .row = 0 }, .bytes = "\x1b[2G" },
        // Forward along a row: both spellings are five bytes, and the
        // absolute one is the tie-break.
        .{ .from = .{ .col = 1, .row = 0 }, .to = .{ .col = 40, .row = 0 }, .bytes = "\x1b[41G" },
        // Where the relative move is shorter, it wins.
        .{ .from = .{ .col = 30, .row = 0 }, .to = .{ .col = 38, .row = 0 }, .bytes = "\x1b[8C" },
        // Down a column: the relative move is a byte shorter than the
        // absolute row.
        .{ .from = .{ .col = 4, .row = 1 }, .to = .{ .col = 4, .row = 9 }, .bytes = "\x1b[8B" },
        // And where the two are the same length, the absolute row wins.
        .{ .from = .{ .col = 4, .row = 105 }, .to = .{ .col = 4, .row = 9 }, .bytes = "\x1b[10d" },
        // Nowhere near: the full move.
        .{ .from = .{ .col = 4, .row = 1 }, .to = .{ .col = 40, .row = 9 }, .bytes = "\x1b[10;41H" },
        // To the start of another row.
        .{ .from = .{ .col = 40, .row = 1 }, .to = .{ .col = 0, .row = 3 }, .bytes = "\x1b[2E" },
    };
    for (cases) |case| {
        var buffer: [32]u8 = undefined;
        var out: Writer = .fixed(&buffer);
        try writeMove(&out, case.from, case.to, true);
        try testing.expectEqualStrings(case.bytes, out.buffered());
    }
}

test "without HPA no move names a column alone, and every move still lands" {
    // The bytes on a screen whose rows are known by number.
    const cases = [_]struct { from: Point, to: Point, bytes: []const u8 }{
        .{ .from = .{ .col = 9, .row = 0 }, .to = .{ .col = 1, .row = 0 }, .bytes = "\x1b[8D" },
        .{ .from = .{ .col = 1, .row = 0 }, .to = .{ .col = 40, .row = 0 }, .bytes = "\x1b[39C" },
        .{ .from = .{ .col = 4, .row = 1 }, .to = .{ .col = 40, .row = 9 }, .bytes = "\x1b[10;41H" },
    };
    for (cases) |case| {
        var buffer: [32]u8 = undefined;
        var out: Writer = .fixed(&buffer);
        try writeMove(&out, case.from, case.to, false);
        try testing.expectEqualStrings(case.bytes, out.buffered());
    }

    // Every pair of places, from a saved origin too: written, priced and
    // read back.
    const size: Size = .{ .cols = 12, .rows = 5 };
    for ([_]Addressing{ .screen, .region }) |addressing| {
        for (0..size.area()) |a| for (0..size.area()) |b| {
            if (a == b) continue;
            const at: Point = .{ .col = @intCast(a % size.cols), .row = @intCast(a / size.cols) };
            const to: Point = .{ .col = @intCast(b % size.cols), .row = @intCast(b / size.cols) };
            var buffer: [32]u8 = undefined;
            var out: Writer = .fixed(&buffer);
            try morse.cursorTo(&out, .{ .row = @as(u32, at.row) + 1, .col = @as(u32, at.col) + 1 });
            const start = out.buffered().len;
            const planned = plan(at, to, addressing, false);
            try emitMove(&out, at, to, planned.choice);
            const move = out.buffered()[start..];
            try expect.equal(planned.cost, move.len);
            try testing.expect(std.mem.find(u8, move, "G") == null);
            var t: Term = try .init(testing.allocator, size);
            defer t.deinit();
            try t.feed(out.buffered());
            try expect.equal(to, t.position());
        };
    }
}

/// Tests only. Every allocation-failure check runs over it: each growth is then an
/// allocation in every run, so the count of allocations to fail repeats.
const NoResize = @import("shakedown").alloc.NoResize;

test "the renderer gives its memory back under a failing allocator" {
    var no_resize: NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn run(gpa: Allocator) !void {
            var r: Renderer = try .init(gpa, .{ .cols = 20, .rows = 8 }, .{});
            defer r.deinit();
            try r.resize(.{ .cols = 40, .rows = 12 });
            try r.resize(.{ .cols = 10, .rows = 4 });
        }
    }.run, .{});
}

test "a cell a clustering terminal would join to the one beside it goes out with cluster measuring off" {
    // Two regional indicators, a thumb and its skin tone, a letter and a
    // spacing mark: cells apart here, one cell on a terminal that joins by
    // the break rules. Each second one is written with mode 2027 off.
    const joined = [_][2][]const u8{
        .{ "\u{1f1e6}", "\u{1f1e7}" },
        .{ "\u{1f44d}", "\u{1f3fb}" },
        .{ "\u{915}", "\u{903}" },
    };
    for (joined) |pair| {
        var f: Fixture = try .init(testing.allocator, 6, 1);
        defer f.deinit();
        try f.screen.write(0, 0, pair[0], .{}, .none);
        try f.screen.write(textmod.graphemeWidth(pair[0], .unicode), 0, pair[1], .{}, .none);
        const stats = try f.draw();
        const bytes = f.written();
        try expect.equal(bytes.len, stats.bytes);
        var want: [32]u8 = undefined;
        const around = try std.mem.print(&want, "\x1b[?2027l{s}\x1b[?2027h", .{pair[1]});
        try testing.expect(std.mem.find(u8, bytes, around) != null);
        try expect.equal(@as(usize, 1), std.mem.count(u8, bytes, "2027l"));
    }
    // Apart already: a letter and a skin tone, a regional indicator and a
    // letter, two letters. Nothing is switched.
    const apart = [_][2][]const u8{
        .{ "a", "\u{1f3fb}" },
        .{ "\u{1f1e6}", "a" },
        .{ "a", "b" },
    };
    for (apart) |pair| {
        var f: Fixture = try .init(testing.allocator, 6, 1);
        defer f.deinit();
        try f.screen.write(0, 0, pair[0], .{}, .none);
        try f.screen.write(textmod.graphemeWidth(pair[0], .unicode), 0, pair[1], .{}, .none);
        _ = try f.draw();
        try testing.expect(std.mem.find(u8, f.written(), "2027") == null);
    }
    // A row of spacing marks is never a repeat: each copy would join the one
    // before it.
    var marks: Fixture = try .init(testing.allocator, 12, 1);
    defer marks.deinit();
    marks.renderer.caps.rep = true;
    for (0..12) |col| try marks.screen.write(@intCast(col), 0, "\u{903}", .{}, .none);
    _ = try marks.draw();
    try expect.equal(@as(usize, 0), std.mem.count(u8, marks.written(), "b"));
    // Measured by codepoint the terminal joins nothing of the kind.
    var narrow: Fixture = try .init(testing.allocator, 6, 1);
    defer narrow.deinit();
    narrow.renderer.caps.width_method = .wcwidth;
    narrow.screen.measure = .wcwidth;
    try narrow.screen.write(0, 0, "\u{1f1e6}", .{}, .none);
    try narrow.screen.write(2, 0, "\u{1f1e7}", .{}, .none);
    _ = try narrow.draw();
    try testing.expect(std.mem.find(u8, narrow.written(), "2027") == null);
}

test "a base and its marks in the only column go out with cluster measuring off around them" {
    var f: Fixture = try .init(testing.allocator, 1, 2);
    defer f.deinit();
    try f.screen.write(0, 0, "e\u{301}", .{}, .none);
    try f.screen.write(0, 1, "a", .{}, .none);
    const stats = try f.draw();
    const bytes = f.written();
    try expect.equal(bytes.len, stats.bytes);
    try testing.expect(std.mem.find(u8, bytes, "\x1b[?2027le\u{301}\x1b[?2027h") != null);
    // Only there: a plain letter, and the same cluster where there is room
    // for the cursor to move past it, go out as they are.
    try expect.equal(@as(usize, 1), std.mem.count(u8, bytes, "2027l"));
    var wide: Fixture = try .init(testing.allocator, 3, 1);
    defer wide.deinit();
    try wide.screen.write(2, 0, "e\u{301}", .{}, .none);
    _ = try wide.draw();
    try testing.expect(std.mem.find(u8, wide.written(), "2027") == null);
    // Nor measured by codepoint, where the terminal joins the mark anyway.
    var narrow: Fixture = try .init(testing.allocator, 1, 1);
    defer narrow.deinit();
    narrow.renderer.caps.width_method = .wcwidth;
    narrow.screen.measure = .wcwidth;
    try narrow.screen.write(0, 0, "e\u{301}", .{}, .none);
    _ = try narrow.draw();
    try testing.expect(std.mem.find(u8, narrow.written(), "2027") == null);
}

test "a cluster that would join the cell on its left, and is more than marks, reaches a clustering terminal in a cell of its own" {
    // A lone regional indicator, and beside it a flag: a terminal measuring
    // clusters joins the flag's first indicator to the lone one, and with
    // cluster measuring off the flag measures four columns. Neither is the
    // screen; the cells are written so that nothing is left of the cluster
    // to join, and the left cell after it.
    const pairs = [_][2][]const u8{
        .{ "\u{1f1e6}", "\u{1f1e7}\u{1f1e8}" },
        .{ "\u{1f1fa}", "\u{1f1f8}\u{1f1e6}" },
    };
    for (pairs) |pair| {
        var f: Fixture = try .init(testing.allocator, 8, 1);
        defer f.deinit();
        var t: Term = try .init(testing.allocator, f.screen.dimensions());
        defer t.deinit();
        t.setMeasure(.unicode);
        try f.screen.write(0, 0, pair[0], .{ .bold = true, .fg = .ansi(.red) }, .none);
        try f.screen.write(textmod.graphemeWidth(pair[0], .unicode), 0, pair[1], .{}, .none);
        try f.screen.write(6, 0, "z", .{}, .none);
        const stats = try f.draw();
        try expect.equal(f.written().len, stats.bytes);
        try t.feed(f.written());
        try term_mod.expectScreensEqual(&f.screen, t.screen());
        try expect.equal(@as(u32, 1), stats.rejoined);
        // and drawn again unchanged, nothing
        try f.expectBytes("");
    }
}

test "cells that each join the one before reach a clustering terminal in cells of their own" {
    // An emoji after a joiner goes into the cell that ends in one.
    const open = "\u{1f469}\u{200d}";
    const both = open ++ open;
    const last = open ++ "\u{1f469}";
    const watch = "\u{231a}\u{fe0e}";
    const rows = [_][]const []const u8{
        &.{ open, both, last, "z" },
        &.{ "z", " ", open, both, both, last },
        &.{ open, both, both, both, last },
        // The first of them is kept from its own neighbour by codepoint.
        &.{ open, open, both, last, "z" },
        // What is pushed into the last column covers one of them first.
        &.{ "a", open, both, last, " ", " ", watch },
        &.{ "a", "b", "c", open, both, last, watch },
        // Two stretches, and flags beside a lone indicator.
        &.{ open, last, "z", open, last },
        &.{ "\u{1f1e6}", "\u{1f1e7}\u{1f1e8}", open, both, last },
    };
    for (rows) |cells| {
        var f: Fixture = try .init(testing.allocator, 10, 2);
        defer f.deinit();
        var t: Term = try .init(testing.allocator, f.screen.dimensions());
        defer t.deinit();
        t.setMeasure(.unicode);
        const link = try f.screen.link("https://ziglang.org", "");
        for (0..10) |col| try f.screen.write(@intCast(col), 1, "z", .{}, .none);
        var col: u16 = 0;
        for (cells, 0..) |g, i| {
            try f.screen.write(col, 0, g, if (i % 2 == 0) .{ .bold = true } else .{}, if (i % 3 == 1) link else .none);
            col += textmod.graphemeWidth(g, .unicode);
        }
        try testing.expect(col <= 10);
        const stats = try f.draw();
        try expect.equal(f.written().len, stats.bytes);
        try t.feed(f.written());
        try term_mod.expectScreensEqual(&f.screen, t.screen());
        try f.expectBytes("");
        // Its price is its bytes.
        var ignored: Renderer.Stats = .{};
        const r = &f.renderer;
        const priced = try r.price(.rgb, &f.screen, 0, 0, 9, true);
        var emitted: Writer.Discarding = .init(&.{});
        try r.emitRow(.rgb, &emitted.writer, &f.screen, 0, 0, 9, true, &ignored);
        try expect.equal(emitted.fullCount(), priced);
    }
}

test "cells that each join the one before are each written once more at the most" {
    const open = "\u{1f469}\u{200d}";
    var f: Fixture = try .init(testing.allocator, 80, 1);
    defer f.deinit();
    try f.screen.write(0, 0, open, .{}, .none);
    for (1..40) |i| try f.screen.write(@intCast(i * 2), 0, open ++ open, .{}, .none);
    const stats = try f.draw();
    try expect.equal(@as(u32, 40), stats.cells);
    try expect.equal(@as(u32, 39), stats.rejoined);
    // The first goes out twice, and every other one once.
    try expect.equal(@as(usize, 2 + 2 * 39), std.mem.count(u8, f.written(), open));
}

test "a character its text selector narrows lands in the last column" {
    // A terminal prints codepoint by codepoint: the watch alone does not fit
    // there and would go to the next row before its selector is read.
    const watch = "\u{231a}\u{fe0e}";
    const rows = [_][]const []const u8{
        &.{ "a", "b", "c", "d", "e", watch },
        &.{ "a", "b", "c", "\u{4e2d}", watch },
        &.{ "a", "b", "c", "d", watch, "\u{2b50}\u{fe0e}" },
        &.{ " ", " ", " ", " ", " ", watch },
        // It would join the cell two before it, were it written beside that.
        &.{ "a", "b", "\u{1f469}\u{200d}", "d", watch },
        // The mark before it stays out of the watch it stands beside.
        &.{ "a", "b", "c", watch, "\u{903}", watch },
    };
    const link_uri = "https://ziglang.org";
    for (rows) |cells| {
        var f: Fixture = try .init(testing.allocator, 6, 2);
        defer f.deinit();
        var t: Term = try .init(testing.allocator, f.screen.dimensions());
        defer t.deinit();
        t.setMeasure(.unicode);
        const link = try f.screen.link(link_uri, "");
        for (0..6) |col| try f.screen.write(@intCast(col), 1, "z", .{}, .none);
        var col: u16 = 0;
        for (cells, 0..) |g, i| {
            try f.screen.write(col, 0, g, if (i % 2 == 0) .{ .bold = true } else .{}, if (i + 1 == cells.len) link else .none);
            col += textmod.graphemeWidth(g, .unicode);
        }
        try expect.equal(@as(u16, 6), col);
        const stats = try f.draw();
        try expect.equal(f.written().len, stats.bytes);
        try t.feed(f.written());
        try term_mod.expectScreensEqual(&f.screen, t.screen());
        try f.expectBytes("");
        // The row under it holds, drawn again on its own as well.
        try f.screen.write(0, 0, "x", .{}, .none);
        _ = try f.draw();
        try t.feed(f.written());
        try term_mod.expectScreensEqual(&f.screen, t.screen());
        // Both ways of writing it cost what they are priced at.
        var ignored: Renderer.Stats = .{};
        const r = &f.renderer;
        const priced = try r.price(.rgb, &f.screen, 0, 0, 5, true);
        var emitted: Writer.Discarding = .init(&.{});
        try r.emitRow(.rgb, &emitted.writer, &f.screen, 0, 0, 5, true, &ignored);
        try expect.equal(emitted.fullCount(), priced);
    }
}

test "a character its text selector narrows leaves the cell on its right" {
    var f: Fixture = try .init(testing.allocator, 8, 1);
    defer f.deinit();
    var t: Term = try .init(testing.allocator, f.screen.dimensions());
    defer t.deinit();
    t.setMeasure(.unicode);
    for ("abcdefgh", 0..) |_, col| try f.screen.write(@intCast(col), 0, "abcdefgh"[col..][0..1], .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());
    try f.screen.write(2, 0, "\u{231a}\u{fe0e}", .{}, .none);
    _ = try f.draw();
    try t.feed(f.written());
    try term_mod.expectScreensEqual(&f.screen, t.screen());
    try testing.expectEqualStrings("d", t.screen().textAt(3, 0));
}

test "a character its text selector narrows lands in a window one column wide" {
    const watch = "\u{231a}\u{fe0e}";
    var at: u16 = 0;
    while (at < 5) : (at += 1) {
        var f: Fixture = try .init(testing.allocator, 5, 3);
        defer f.deinit();
        var t: Term = try .init(testing.allocator, f.screen.dimensions());
        defer t.deinit();
        t.setMeasure(.unicode);
        for (0..15) |i| try f.screen.write(@intCast(i % 5), @intCast(i / 5), "z", .{}, .none);
        _ = try f.draw();
        try t.feed(f.written());
        const window = f.screen.window().sub(.{ .col = at, .row = 0, .cols = 1, .rows = 2 });
        _ = try window.print(&.{.{ .text = watch ++ watch }}, .{ .wrap = .grapheme });
        try testing.expectEqualStrings(watch, f.screen.textAt(at, 0));
        try testing.expectEqualStrings(watch, f.screen.textAt(at, 1));
        _ = try f.draw();
        try t.feed(f.written());
        try term_mod.expectScreensEqual(&f.screen, t.screen());
    }
}

test "a character the terminal cannot narrow in the last column leaves it blank, and the next row alone" {
    const watch = "\u{231a}\u{fe0e}";
    const cases = [_]struct { cells: []const []const u8, method: textmod.Method = .unicode, terminal: textmod.Measure = .unicode }{
        .{ .cells = &.{watch} },
        .{ .cells = &.{ watch, watch, watch } },
        // Drawn for a terminal told its widths, on one that takes none and
        // measures by codepoint: the watch keeps two columns.
        .{ .cells = &.{watch}, .method = .explicit, .terminal = .wcwidth },
        .{ .cells = &.{ "a", "b", watch }, .method = .explicit, .terminal = .wcwidth },
    };
    for (cases) |case| {
        const cols: u16 = @intCast(case.cells.len);
        var f: Fixture = try .init(testing.allocator, cols, 2);
        defer f.deinit();
        f.renderer.caps.width_method = case.method;
        f.screen.measure = f.renderer.caps.measure();
        var t: Term = try .init(testing.allocator, f.screen.dimensions());
        defer t.deinit();
        t.setMeasure(case.terminal);
        for (0..cols) |col| try f.screen.write(@intCast(col), 1, "z", .{}, .none);
        _ = try f.draw();
        try t.feed(f.written());
        for (case.cells, 0..) |g, col| try f.screen.write(@intCast(col), 0, g, .{}, .none);
        _ = try f.draw();
        try t.feed(f.written());
        for (case.cells[0 .. cols - 1], 0..) |g, col| try testing.expectEqualStrings(g, t.screen().textAt(@intCast(col), 0));
        try testing.expectEqualStrings(" ", t.screen().textAt(cols - 1, 0));
        for (0..cols) |col| try testing.expectEqualStrings("z", t.screen().textAt(@intCast(col), 1));
    }
}

test "a cluster is held against the cell on its left once as it is written" {
    var f: Fixture = try .init(testing.allocator, 80, 1);
    defer f.deinit();
    for (0..40) |i| try f.screen.write(@intCast(i * 2), 0, "\u{4e2d}", .{}, .none);
    const before = textmod.test_access.joined();
    _ = try f.draw();
    // Every one but the first, which has nothing on its left.
    try expect.equal(@as(usize, 39), textmod.test_access.joined() - before);
    try expect.equal(@as(usize, 40), std.mem.count(u8, f.written(), "\u{4e2d}"));
}

test "changing caps keeps the screen, and re-entering repaints every row and picture" {
    var f: Fixture = try .init(testing.allocator, 8, 3);
    defer f.deinit();
    var layers: Layers = .init(testing.allocator);
    defer layers.deinit();
    var c = f.renderer.capabilities();
    c.kitty_graphics = true;
    try f.renderer.setCaps(&f.out.writer, c);
    try f.renderer.enter(&f.out.writer, .alt, .{});
    for ("row one", 0..) |_, col| try f.screen.write(@intCast(col), 0, "row one"[col..][0..1], .{}, .none);
    for ("row two", 0..) |_, col| try f.screen.write(@intCast(col), 1, "row two"[col..][0..1], .{}, .none);
    const picture: Layer = .{ .image = .fromRaw(7), .rect = .{ .col = 0, .row = 0, .cols = 2, .rows = 2 } };
    try layers.declare(picture);
    _ = try f.renderer.draw(&f.out.writer, &f.screen, &layers);
    f.out.clearRetainingCapacity();
    c.in_band_resize = true;
    c.width_method = .wcwidth;
    try f.renderer.setCaps(&f.out.writer, c);
    try testing.expectEqualStrings("\x1b[?2048h\x1b[?2027l", f.out.written());
    f.out.clearRetainingCapacity();
    f.screen.measure = c.measure();
    try layers.declare(picture);
    const changed = try f.renderer.draw(&f.out.writer, &f.screen, &layers);
    try expect.equal(@as(u32, 3), changed.rows);
    try testing.expect(changed.cells >= 14);
    try expect.equal(@as(u32, 1), changed.placements);
    try f.renderer.leave(&f.out.writer);
    try f.renderer.enter(&f.out.writer, .alt, .{});
    f.out.clearRetainingCapacity();
    try layers.declare(picture);
    const entered = try f.renderer.draw(&f.out.writer, &f.screen, &layers);
    try expect.equal(@as(u32, 3), entered.rows);
    try testing.expect(entered.cells >= 14);
    try expect.equal(@as(u32, 1), entered.placements);
    f.out.clearRetainingCapacity();
    try f.renderer.setCaps(&f.out.writer, c);
    try expect.equal(@as(usize, 0), f.out.written().len);
    try testing.expect(!f.renderer.repaint_all);
}

test "untrustCursor settles a cursor moved between otherwise unchanged frames" {
    var f: Fixture = try .init(testing.allocator, 10, 3);
    defer f.deinit();
    f.screen.cursor = .{ .col = 4, .row = 1, .visible = true };
    _ = try f.draw();
    try f.expectBytes("");
    // This query changes no tracked state; the next frame remains empty.
    try morse.requestCursorPosition(&f.out.writer);
    try f.expectBytes("");
    try morse.cursorTo(&f.out.writer, .{ .row = 3, .col = 9 });
    f.renderer.untrustCursor();
    try f.expectBytes("\x1b[2;5H");
    try f.expectBytes("");
}

test "pool compaction repaints reused text and link identities, including through resize" {
    for ([_]bool{ false, true }) |resize| {
        var f: Fixture = try .init(testing.allocator, 8, 1);
        defer f.deinit();
        const old = "a\u{301}\u{302}\u{303}";
        const new = "b\u{301}\u{302}\u{303}";
        const old_link = try f.screen.link("https://old.invalid", "");
        try f.screen.write(0, 0, old, .{}, old_link);
        _ = try f.draw();
        const previous = f.screen.readCell(0, 0).?;

        const new_link = try f.screen.link("https://new.invalid", "");
        try f.screen.write(0, 0, new, .{}, new_link);
        if (resize) {
            // A resize can compact even when the renderer next sees its
            // original size again.
            try f.screen.resize(.{ .cols = 9, .rows = 1 });
            try f.screen.resize(f.renderer.dimensions());
        } else try f.screen.compactPool();
        try expect.equal(previous.text.offset(), f.screen.own_cells[0].text.offset());
        try expect.equal(previous.link.index(), f.screen.own_cells[0].link.index());
        try testing.expect(!previous.eql(f.screen.readCell(0, 0).?));
        const stats = try f.draw();
        try expect.equal(@as(u32, 1), stats.repainted);
        try testing.expect(std.mem.find(u8, f.written(), new) != null);
        try testing.expect(std.mem.find(u8, f.written(), "https://new.invalid") != null);
        try expect.equal(@as(usize, 0), (try f.draw()).bytes);
    }
}

test "a renderer keeps pool identities apart across screens and a reused screen address" {
    for ([_]bool{ false, true }) |reuse_address| {
        var f: Fixture = try .init(testing.allocator, 8, 1);
        defer f.deinit();
        const old_link = try f.screen.link("https://old.invalid", "");
        try f.screen.write(0, 0, "a\u{301}\u{302}\u{303}", .{}, old_link);
        _ = try f.draw();
        var next = try Screen.init(testing.allocator, f.screen.dimensions());
        var next_owned = true;
        defer if (next_owned) next.deinit();
        next.measure = .unicode;
        const new_link = try next.link("https://new.invalid", "");
        const new = "b\u{301}\u{302}\u{303}";
        try next.write(0, 0, new, .{}, new_link);
        try expect.equal(f.renderer.prev[0].text.offset(), next.own_cells[0].text.offset());
        try expect.equal(f.renderer.prev[0].link.index(), next.own_cells[0].link.index());
        try testing.expect(!f.screen.readCell(0, 0).?.eql(next.readCell(0, 0).?));
        // Damage belongs to the grid's writes; it says nothing about which
        // grid the terminal was previously shown.
        next.damage.clear();
        f.out.clearRetainingCapacity();
        const screen = if (reuse_address) screen: {
            f.screen.deinit();
            f.screen = next;
            next_owned = false;
            break :screen &f.screen;
        } else &next;
        const stats = try f.renderer.draw(&f.out.writer, screen, null);
        try expect.equal(@as(u32, 1), stats.repainted);
        try testing.expect(std.mem.find(u8, f.written(), new) != null);
        try testing.expect(std.mem.find(u8, f.written(), "https://new.invalid") != null);
    }
}

fn storedRowsEqual(a: []const Cell, b: []const Cell) bool {
    if (a.len != b.len) return false;
    return std.mem.eql(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
}

test "an ASCII batch keeps its first cell apart from a Unicode prepend" {
    for ([_][]const u8{"\u{d4e}"}) |prepend| {
        var f = try Fixture.init(testing.allocator, 5, 1);
        defer f.deinit();
        var term = try Term.init(testing.allocator, f.screen.dimensions());
        defer term.deinit();
        term.setMeasure(.unicode);
        f.renderer.caps.width_method = .unicode;
        f.renderer.caps.rep = false;
        try f.screen.write(0, 0, prepend, .{}, .none);
        try f.screen.write(1, 0, "a", .{}, .none);
        try f.screen.write(2, 0, "b", .{}, .none);
        _ = try f.draw();
        try term.feed(f.written());
        try term_mod.expectScreensEqual(&f.screen, term.screen());
        try f.screen.write(1, 0, "c", .{}, .none);
        _ = try f.draw();
        try term.feed(f.written());
        try term_mod.expectScreensEqual(&f.screen, term.screen());
    }
}

test "leaving remembers each mode until its disabling command succeeds" {
    const modes: Modes = .{
        .keyboard = .{ .disambiguate_escape_codes = true },
        .mouse = .{ .motion = .drag, .encoding = .sgr_pixels },
        .focus = true,
        .paste = true,
        .color_scheme = true,
    };
    const disabled = [_][]const u8{ "\x1b[<u", "\x1b[?1002l", "\x1b[?1016l", "\x1b[?1004l", "\x1b[?2004l", "\x1b[?2031l" };
    var expected: Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    try morse.kittyKeyboardPop(&expected.writer);
    try mouseOff(&expected.writer, modes.mouse.?);
    try morse.focusEvents.set(&expected.writer, false);
    try morse.bracketedPaste.set(&expected.writer, false);
    try morse.colorScheme.set(&expected.writer, false);
    for (0..expected.written().len) |prefix| {
        var f: Fixture = try .init(testing.allocator, 4, 2);
        defer f.deinit();
        f.renderer.caps = .{};
        try f.renderer.enter(&f.out.writer, .alt, modes);
        var bytes: [128]u8 = undefined;
        var blocked: Writer = .fixed(bytes[0..prefix]);
        try expect.failure(error.WriteFailed, f.renderer.setModes(&blocked, .{}));
        f.out.clearRetainingCapacity();
        try f.renderer.leave(&f.out.writer);
        for (disabled) |sequence| {
            const accepted = std.mem.find(u8, blocked.buffered(), sequence) != null;
            const cleanup = std.mem.find(u8, f.written(), sequence) != null;
            try testing.expect(accepted or cleanup);
            // A keyboard pop is not idempotent: the shell's stack frame
            // must not be popped a second time after the first succeeded.
            if (std.mem.eql(u8, sequence, "\x1b[<u")) try testing.expect(accepted != cleanup);
        }
    }
}

test "leaving remembers capabilities until their disabling commands succeed" {
    for (0..16) |prefix| {
        var f: Fixture = try .init(testing.allocator, 4, 2);
        defer f.deinit();
        f.renderer.caps = .{ .in_band_resize = true, .width_method = .unicode };
        try f.renderer.enter(&f.out.writer, .alt, .{});
        var bytes: [16]u8 = undefined;
        var blocked: Writer = .fixed(bytes[0..prefix]);
        try expect.failure(error.WriteFailed, f.renderer.setCaps(&blocked, .{ .width_method = .wcwidth }));
        f.out.clearRetainingCapacity();
        try f.renderer.leave(&f.out.writer);
        for ([_][]const u8{ "\x1b[?2048l", "\x1b[?2027l" }) |sequence| {
            try testing.expect(std.mem.find(u8, blocked.buffered(), sequence) != null or std.mem.find(u8, f.written(), sequence) != null);
        }
    }
}

test "retrying a partial leave does not pop the keyboard stack twice" {
    var f: Fixture = try .init(testing.allocator, 4, 2);
    defer f.deinit();
    f.renderer.caps = .{};
    try f.renderer.enter(&f.out.writer, .alt, .{ .keyboard = .{ .disambiguate_escape_codes = true } });
    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    const length = f.written().len;
    for (0..length) |prefix| {
        try f.renderer.enter(&f.out.writer, .alt, .{ .keyboard = .{ .disambiguate_escape_codes = true } });
        var bytes: [128]u8 = undefined;
        var blocked: Writer = .fixed(bytes[0..prefix]);
        try expect.failure(error.WriteFailed, f.renderer.leave(&blocked));
        f.out.clearRetainingCapacity();
        try f.renderer.leave(&f.out.writer);
        const accepted = std.mem.count(u8, blocked.buffered(), "\x1b[<u");
        const cleanup = std.mem.count(u8, f.written(), "\x1b[<u");
        try expect.equal(@as(usize, 1), accepted + cleanup);
    }
}

test "an inline frame that finds no memory takes no rows" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var out: Writer.Allocating = .init(failing.allocator());
    defer out.deinit();
    var f: Fixture = try .init(testing.allocator, 6, 2);
    defer f.deinit();
    try f.renderer.enter(&out.writer, .@"inline", .{});
    try f.renderer.resize(.{ .cols = 6, .rows = 3 });
    try f.screen.resize(.{ .cols = 6, .rows = 3 });
    try f.screen.write(0, 2, "x", .{}, .none);
    try out.writer.splatByteAll(' ', out.writer.buffer.len - out.writer.end);
    const held = out.written().len;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try expect.failure(error.WriteFailed, f.renderer.draw(&out.writer, &f.screen, null));
    try expect.equal(held, out.written().len);
    try expect.equal(@as(?u16, 2), f.renderer.region);
    // The next one takes them.
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\n\n\x1b[2A\x1b7") != null);
    try expect.equal(@as(?u16, 3), f.renderer.region);
}

test "leaving after a frame or a leave that failed ends what they were cut in" {
    var f: Fixture = try .init(testing.allocator, 4, 1);
    defer f.deinit();
    try f.renderer.enter(&f.out.writer, .alt, .{});
    f.screen.pointer = .pointer;
    // The pointer's name is half written.
    var frame: [6]u8 = undefined;
    var blocked: Writer = .fixed(&frame);
    try expect.failure(error.WriteFailed, f.renderer.draw(&blocked, &f.screen, null));
    try testing.expectEqualStrings("\x1b]22;p", blocked.buffered());
    // And so is the way out, in the same string's reset.
    const ended = "\x1b\\\x1b]8;;\x1b\\";
    var way_out: [ended.len + "\x1b[?2026l\x1b[0m\x1b]22".len]u8 = undefined;
    blocked = .fixed(&way_out);
    try expect.failure(error.WriteFailed, f.renderer.leave(&blocked));
    try testing.expectEqualStrings(ended ++ "\x1b[?2026l\x1b[0m\x1b]22", blocked.buffered());
    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try testing.expect(std.mem.startsWith(u8, f.written(), ended ++ "\x1b[?2026l"));

    // What did not fail is not ended.
    f.out.clearRetainingCapacity();
    try f.renderer.enter(&f.out.writer, .alt, .{});
    _ = try f.draw();
    f.out.clearRetainingCapacity();
    try f.renderer.leave(&f.out.writer);
    try testing.expect(std.mem.startsWith(u8, f.written(), "\x1b[?2026l"));
}

/// Two halves of a flag drawn apart, which a terminal measuring clusters
/// keeps so only with mode 2027 off around the second.
fn drawApart(f: *Fixture) !void {
    try f.screen.write(0, 0, "\u{1f1e6}", .{}, .none);
    try f.screen.write(2, 0, "\u{1f1e7}", .{}, .none);
}

test "after a frame cut anywhere, mode 2027 is on for the next one and as it was found after leaving" {
    for ([_]bool{ true, false }) |entered| {
        var whole: Fixture = try .init(testing.allocator, 6, 1);
        defer whole.deinit();
        if (entered) try whole.renderer.enter(&whole.out.writer, .alt, .{});
        try drawApart(&whole);
        _ = try whole.draw();
        try testing.expect(std.mem.find(u8, whole.written(), "\x1b[?2027l") != null);
        for (0..whole.written().len) |prefix| for ([_]bool{ true, false }) |leaving| {
            var f: Fixture = try .init(testing.allocator, 6, 1);
            defer f.deinit();
            var t: Term = try .init(testing.allocator, f.screen.dimensions());
            defer t.deinit();
            t.setMeasure(.unicode);
            if (entered) try f.renderer.enter(&f.out.writer, .alt, .{});
            try t.feed(f.written());
            try drawApart(&f);
            var bytes: [256]u8 = undefined;
            var blocked: Writer = .fixed(bytes[0..prefix]);
            try expect.failure(error.WriteFailed, f.renderer.draw(&blocked, &f.screen, null));
            try expect.equal(prefix, blocked.end);
            try t.feed(blocked.buffered());
            f.out.clearRetainingCapacity();
            if (leaving) {
                try f.renderer.leave(&f.out.writer);
                try t.feed(f.written());
                // One the renderer turned on goes off, and one that was on
                // without it stays.
                try expect.equal(entered, t.clusters_off);
                continue;
            }
            const stats = try f.draw();
            try expect.equal(f.written().len, stats.bytes);
            try t.feed(f.written());
            try testing.expect(!t.clusters_off);
            try term_mod.expectScreensEqual(&f.screen, t.screen());
        };
    }
}

test "a frame kept in memory and cut on its way out leaves mode 2027 on as well" {
    var f: Fixture = try .init(testing.allocator, 6, 1);
    defer f.deinit();
    try drawApart(&f);
    _ = try f.draw();
    internal.noteCut(&f.renderer);
    f.out.clearRetainingCapacity();
    try internal.endUnfinished(&f.renderer, &f.out.writer);
    try testing.expectEqualStrings("\x1b\\\x1b]8;;\x1b\\\x1b[?2027h", f.written());
    // A frame that left the mode alone cannot have left it off.
    f.screen.clear();
    _ = try f.draw();
    internal.noteCut(&f.renderer);
    f.out.clearRetainingCapacity();
    try internal.endUnfinished(&f.renderer, &f.out.writer);
    try testing.expectEqualStrings("\x1b\\\x1b]8;;\x1b\\", f.written());
}

test "what comes after a frame that failed ends what it was cut in, whatever that is" {
    const ended = "\x1b\\\x1b]8;;\x1b\\";
    const After = enum { enter, modes, caps };
    for ([_]After{ .enter, .modes, .caps }) |after| {
        var f: Fixture = try .init(testing.allocator, 4, 1);
        defer f.deinit();
        if (after != .enter) try f.renderer.enter(&f.out.writer, .alt, .{});
        f.screen.pointer = .pointer;
        // The pointer's name is half written.
        var frame: [6]u8 = undefined;
        var blocked: Writer = .fixed(&frame);
        try expect.failure(error.WriteFailed, f.renderer.draw(&blocked, &f.screen, null));
        try testing.expectEqualStrings("\x1b]22;p", blocked.buffered());
        // Refused, it is still to be ended.
        var refused: Writer = .fixed(&.{});
        for ([_]*Writer{ &refused, &f.out.writer }) |w| {
            f.out.clearRetainingCapacity();
            const result = switch (after) {
                .enter => f.renderer.enter(w, .alt, .{}),
                .modes => f.renderer.setModes(w, .{ .paste = true }),
                .caps => caps: {
                    var caps = f.renderer.capabilities();
                    caps.in_band_resize = true;
                    break :caps f.renderer.setCaps(w, caps);
                },
            };
            if (w == &refused) {
                try expect.failure(error.WriteFailed, result);
                try expect.equal(after == .enter, f.renderer.entered() == null);
            } else try result;
        }
        const next = switch (after) {
            .enter => "\x1b[?1049h",
            .modes => "\x1b[?2004h",
            .caps => "\x1b[?2048h",
        };
        try testing.expect(std.mem.startsWith(u8, f.written(), ended));
        try testing.expect(std.mem.startsWith(u8, f.written()[ended.len..], next));
        // Once.
        f.out.clearRetainingCapacity();
        _ = try f.draw();
        try testing.expect(!std.mem.startsWith(u8, f.written(), ended));
    }
}

test "leaving past a cut frame ends its string and its link first" {
    for ([_]Mode{ .alt, .@"inline" }) |mode| for ([_]bool{ true, false }) |osc8| {
        var f: Fixture = try .init(testing.allocator, 8, 2);
        defer f.deinit();
        try f.renderer.setCaps(&f.out.writer, .{ .osc8 = osc8 });
        f.screen.measure = f.renderer.capabilities().measure();
        try f.renderer.enter(&f.out.writer, mode, .{});
        // The frame closes its link, in bytes the terminal may never get.
        try f.screen.write(0, 0, "z", .{}, try f.screen.link("https://ziglang.org", ""));
        f.out.clearRetainingCapacity();
        _ = try f.renderer.draw(&f.out.writer, &f.screen, null);
        try expect.equal(osc8, std.mem.endsWith(u8, f.written(), "\x1b]8;;\x1b\\"));
        try testing.expect(f.renderer.link == .none);
        internal.hold(&f.renderer);
        f.out.clearRetainingCapacity();
        try internal.leaveUnsent(&f.renderer, &f.out.writer);
        const first: []const u8 = if (osc8) "\x1b\\\x1b]8;;\x1b\\\x1b[?2026l" else "\x1b\\\x1b[?2026l";
        try testing.expect(std.mem.startsWith(u8, f.written(), first));
    };
}

test "what a cut frame left open is ended under the capabilities of any later one" {
    const link_end = "\x1b\\\x1b]8;;\x1b\\";
    for ([_]bool{ true, false }) |leaving| {
        var f: Fixture = try .init(testing.allocator, 8, 2);
        defer f.deinit();
        try f.screen.write(0, 0, "z", .{}, try f.screen.link("https://ziglang.org", ""));
        var some: [16]u8 = undefined;
        var cut: Writer = .fixed(&some);
        try expect.failure(error.WriteFailed, f.renderer.draw(&cut, &f.screen, null));
        var caps = f.renderer.capabilities();
        caps.osc8 = false;
        try f.renderer.setCaps(&f.out.writer, caps);
        try expect.equal(@as(usize, 0), f.written().len);
        if (leaving) try f.renderer.leave(&f.out.writer) else _ = try f.draw();
        try testing.expect(std.mem.startsWith(u8, f.written(), link_end));
        try expect.equal(@as(usize, 1), std.mem.count(u8, f.written(), "\x1b]8;"));
    }
    // A frame the terminal may not have got, and then once it has it all.
    for ([_]bool{ false, true }) |sent| {
        var f: Fixture = try .init(testing.allocator, 8, 2);
        defer f.deinit();
        try f.renderer.enter(&f.out.writer, .alt, .{});
        try f.screen.write(0, 0, "z", .{}, try f.screen.link("https://ziglang.org", ""));
        _ = try f.draw();
        if (sent) internal.sent(&f.renderer);
        var caps = f.renderer.capabilities();
        caps.osc8 = false;
        try f.renderer.setCaps(&f.out.writer, caps);
        f.out.clearRetainingCapacity();
        try internal.leaveUnsent(&f.renderer, &f.out.writer);
        try expect.equal(!sent, std.mem.startsWith(u8, f.written(), link_end));
    }
    // Mode 2027 goes back on where the frame had it off.
    var f: Fixture = try .init(testing.allocator, 8, 2);
    defer f.deinit();
    f.renderer.switched = true;
    internal.noteCut(&f.renderer);
    var caps = f.renderer.capabilities();
    caps.width_method = .wcwidth;
    try f.renderer.setCaps(&f.out.writer, caps);
    try f.renderer.leave(&f.out.writer);
    try expect.equal(@as(usize, 1), std.mem.count(u8, f.written(), "\x1b[?2027h"));
}

test "renderer terminal state stays behind its owner" {
    var r = try Renderer.init(testing.allocator, .{ .cols = 1, .rows = 1 }, .{});
    defer r.deinit();
    var bytes: [1024]u8 = undefined;
    var out: Writer = .fixed(&bytes);
    try testing.expect(r.entered() == null);
    try r.enter(&out, .alt, .{ .paste = true });
    var config = r.entered().?;
    config.modes.paste = false;
    try testing.expect(r.entered().?.modes.paste);
    try r.setModes(&out, config.modes);
    try testing.expect(!r.entered().?.modes.paste);
    try r.leave(&out);
    try testing.expect(r.entered() == null);
}

test "retrying capability changes writes modes the first attempt did not accept" {
    var r = try Renderer.init(testing.allocator, .{ .cols = 1, .rows = 1 }, .{});
    defer r.deinit();
    var initial: [1024]u8 = undefined;
    var enter_out: Writer = .fixed(&initial);
    try r.enter(&enter_out, .alt, .{});
    var refused: Writer = .fixed(&.{});
    const caps: Caps = .{ .in_band_resize = true, .width_method = .unicode };
    try expect.failure(error.WriteFailed, r.setCaps(&refused, caps));
    var accepted: [128]u8 = undefined;
    var retry: Writer = .fixed(&accepted);
    try r.setCaps(&retry, caps);
    try testing.expectEqualStrings("\x1b[?2048h\x1b[?2027h", retry.buffered());
    retry.end = 0;
    try r.setCaps(&retry, caps);
    try expect.equal(@as(usize, 0), retry.buffered().len);
}

test "retrying input modes resumes after an accepted keyboard push" {
    var r = try Renderer.init(testing.allocator, .{ .cols = 1, .rows = 1 }, .{});
    defer r.deinit();
    var initial: [1024]u8 = undefined;
    var enter_out: Writer = .fixed(&initial);
    try r.enter(&enter_out, .alt, .{});
    const modes: Modes = .{ .keyboard = .{ .disambiguate_escape_codes = true }, .focus = true, .paste = true };
    var partial: [5]u8 = undefined;
    var first: Writer = .fixed(&partial);
    try expect.failure(error.WriteFailed, r.setModes(&first, modes));
    try testing.expectEqualStrings("\x1b[>1u", first.buffered());
    var accepted: [128]u8 = undefined;
    var retry: Writer = .fixed(&accepted);
    try r.setModes(&retry, modes);
    try testing.expectEqualStrings("\x1b[?1004h\x1b[?2004h", retry.buffered());
    retry.end = 0;
    try r.setModes(&retry, modes);
    try expect.equal(@as(usize, 0), retry.buffered().len);
}

test "retrying capabilities resumes after an accepted resize mode and can cancel uncertainty" {
    var r = try Renderer.init(testing.allocator, .{ .cols = 1, .rows = 1 }, .{});
    defer r.deinit();
    var initial: [1024]u8 = undefined;
    var out: Writer = .fixed(&initial);
    try r.enter(&out, .alt, .{});
    const caps: Caps = .{ .in_band_resize = true, .width_method = .unicode };
    var prefix: [8]u8 = undefined;
    var first: Writer = .fixed(&prefix);
    try expect.failure(error.WriteFailed, r.setCaps(&first, caps));
    try testing.expectEqualStrings("\x1b[?2048h", first.buffered());
    out.end = 0;
    try r.setCaps(&out, caps);
    try testing.expectEqualStrings("\x1b[?2027h", out.buffered());
    var refused: Writer = .fixed(&.{});
    try expect.failure(error.WriteFailed, r.setCaps(&refused, .{}));
    out.end = 0;
    try r.setCaps(&out, caps);
    try testing.expectEqualStrings("\x1b[?2048h", out.buffered());
}

test "retrying input modes can cancel an uncertain change without repeating a pop" {
    var r = try Renderer.init(testing.allocator, .{ .cols = 1, .rows = 1 }, .{});
    defer r.deinit();
    var initial: [1024]u8 = undefined;
    var out: Writer = .fixed(&initial);
    try r.enter(&out, .alt, .{});
    var prefix: [5]u8 = undefined;
    var first: Writer = .fixed(&prefix);
    try expect.failure(error.WriteFailed, r.setModes(&first, .{ .keyboard = .{ .disambiguate_escape_codes = true }, .focus = true, .paste = true }));
    out.end = 0;
    try r.setModes(&out, .{});
    try testing.expectEqualStrings("\x1b[<u\x1b[?1004l", out.buffered());
    out.end = 0;
    try r.setModes(&out, .{});
    try expect.equal(@as(usize, 0), out.buffered().len);
}

test "picture frames keep cursor work and forced text rows" {
    var f: Fixture = try .init(testing.allocator, 8, 3);
    defer f.deinit();
    var layers: Layers = .init(testing.allocator);
    defer layers.deinit();
    f.renderer.caps.kitty_graphics = true;
    const picture: Layer = .{ .image = .fromRaw(7), .rect = .{ .col = 0, .row = 0, .cols = 2, .rows = 2 } };
    for ("text", 0..) |_, col| try f.screen.write(@intCast(col), 1, "text"[col..][0..1], .{}, .none);
    try layers.declare(picture);
    _ = try f.renderer.draw(&f.out.writer, &f.screen, &layers);
    f.out.clearRetainingCapacity();
    try layers.declare(picture);
    const still = try f.renderer.draw(&f.out.writer, &f.screen, &layers);
    try expect.equal(@as(usize, 0), still.bytes);
    try expect.equal(@as(u32, 0), still.rows);
    f.screen.cursor = .{ .col = 3, .row = 2, .visible = true };
    try layers.declare(picture);
    const cursor = try f.renderer.draw(&f.out.writer, &f.screen, &layers);
    try expect.equal(@as(u32, 0), cursor.rows);
    try testing.expect(std.mem.find(u8, f.out.written(), "\x1b[3;4H") != null);
    f.out.clearRetainingCapacity();
    f.renderer.repaintRow(1);
    try layers.declare(picture);
    const forced = try f.renderer.draw(&f.out.writer, &f.screen, &layers);
    try expect.equal(@as(u32, 1), forced.repainted);
    try testing.expect(std.mem.find(u8, f.out.written(), "text") != null);
    f.out.clearRetainingCapacity();
    for ("new", 0..) |_, col| try f.screen.write(@intCast(col), 1, "new"[col..][0..1], .{}, .none);
    try layers.declare(picture);
    const changed = try f.renderer.draw(&f.out.writer, &f.screen, &layers);
    try expect.equal(@as(u32, 1), changed.rows);
    try testing.expect(std.mem.find(u8, f.out.written(), "new") != null);
}

fn testRgbStyle(i: usize, salt: usize) Style {
    return .{
        .fg = .rgb(@truncate(i *% 13 +% salt *% 17), @truncate(i *% 7 +% 31), @truncate(i *% 3 +% 53)),
        .bold = (i +% salt) % 2 == 0,
    };
}

// The two alternating frames repeat 512 adjacent style transitions.
test "style cache retains recurring RGB transitions across frames" {
    var cache: StyleSequenceCache = .{};
    for (0..2) |salt| {
        for (0..256) |i| {
            const from = testRgbStyle(i -% 1, salt);
            const to = testRgbStyle(i, salt);
            var bytes: [128]u8 = undefined;
            var out: Writer = .fixed(&bytes);
            try morse.diffStyle(&out, from, to);
            cache.put(cache.lookup(from, to), from, to, out.buffered());
        }
    }
    for (0..2) |salt| {
        for (0..256) |i| {
            const from = testRgbStyle(i -% 1, salt);
            const to = testRgbStyle(i, salt);
            var bytes: [128]u8 = undefined;
            var out: Writer = .fixed(&bytes);
            try morse.diffStyle(&out, from, to);
            const cached = cache.lookup(from, to).sequence();
            try testing.expect(cached != null);
            try expect.equalSlices(u8, out.buffered(), cached.?);
            try expect.equal(out.buffered().len, cache.lookup(from, to).price().?);
        }
    }
}

test "style cache collisions never substitute a different transition" {
    var cache: StyleSequenceCache = .{};
    var prng: std.Random.DefaultPrng = .init(1977);
    const random = prng.random();
    const styles = [_]Style{
        .{},
        .{ .bold = true, .dim = true },
        .{ .italic = true, .underline = .curly },
        .{ .fg = .palette(137), .bg = .ansi(.red) },
        .{ .underline_color = .rgb(13, 41, 255), .overline = true, .script = .subscript },
    };
    for (0..4096) |_| {
        var from = styles[random.uintLessThan(usize, styles.len)];
        var to = styles[random.uintLessThan(usize, styles.len)];
        from.fg = .rgb(random.int(u8), random.int(u8), random.int(u8));
        to.fg = .rgb(random.int(u8), random.int(u8), random.int(u8));
        var bytes: [128]u8 = undefined;
        var out: Writer = .fixed(&bytes);
        try morse.diffStyle(&out, from, to);
        const sequence = out.buffered();
        if (cache.lookup(from, to).sequence()) |hit| try expect.equalSlices(u8, sequence, hit);
        if (cache.lookup(from, to).price()) |hit| try expect.equal(sequence.len, hit);
        cache.putCost(cache.lookup(from, to), from, to, morse.cost.diffStyle(from, to));
        try expect.equal(sequence.len, cache.lookup(from, to).price().?);
        try testing.expect(cache.lookup(from, to).sequence() == null);
        cache.put(cache.lookup(from, to), from, to, sequence);
        try expect.equalSlices(u8, sequence, cache.lookup(from, to).sequence().?);
        try expect.equal(sequence.len, cache.lookup(from, to).price().?);
        if (cache.lookup(to, from).sequence()) |hit| {
            var reverse_bytes: [128]u8 = undefined;
            var reverse: Writer = .fixed(&reverse_bytes);
            try morse.diffStyle(&reverse, to, from);
            try expect.equalSlices(u8, reverse.buffered(), hit);
        }
    }
}

test "a style transition that is not kept is looked for once, and the oldest of a full bucket goes for it" {
    var r: Renderer = try .init(testing.allocator, .{ .cols = 4, .rows = 2 }, .{});
    defer r.deinit();
    const ways = StyleSequenceCache.ways;
    // One more transition of one bucket than it has room for.
    var same: [ways + 1]Style = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (n < same.len) : (i += 1) {
        const to: Style = .{ .fg = .rgb(@truncate(i), @truncate(i >> 8), 1) };
        if (StyleSequenceCache.bucket(.{}, to) != 0) continue;
        same[n] = to;
        n += 1;
    }
    for (same, 0..) |to, held| {
        const before = test_access.styles_visited.load(.monotonic).raw();
        var state: CostState = .{ .style = .{}, .link = .none, .cursor = null };
        try expect.equal(morse.cost.diffStyle(.{}, to), setStyleCost(&r, &state, to));
        // The transitions kept, and the empty entry after them.
        try expect.equal(@as(usize, @min(held + 1, ways)), test_access.styles_visited.load(.monotonic).raw() - before);
    }
    const cache = r.styleCache();
    try testing.expect(cache.lookup(.{}, same[0]).price() == null);
    for (same[1..]) |to| try testing.expect(cache.lookup(.{}, to).price() != null);
}

test "a renderer is small enough to return and hold by value" {
    // The style cache is on the heap, and a resize keeps it.
    try testing.expect(@sizeOf(Renderer) < 2048);
    var r: Renderer = try .init(testing.allocator, .{ .cols = 4, .rows = 2 }, .{});
    defer r.deinit();
    const cache = r.style_sequences;
    try r.resize(.{ .cols = 6, .rows = 3 });
    try expect.equal(cache, r.style_sequences);
}
