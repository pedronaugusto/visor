//! Text being typed: laid out as rows, with the cursor as a place in them.
//!
//! The arithmetic is the whole of it and is public, because the program that
//! draws the text is also the one that moves the cursor up a row or to the
//! end of one, and the two have to agree on where every row breaks. So the
//! layout is a set of functions of the text, the width and the measure,
//! and `draw` is those functions and a few writes.
//!
//! A row is a byte range of the text. Rows break at a newline, and before a
//! word that would cross the width; a word wider than the row is cut between
//! clusters. Spaces after a word that reached the edge stay in its row, past
//! the width, and are not drawn. Every byte belongs to exactly one row — the
//! spaces a break falls after and the newline a row ends on included — so a
//! cursor anywhere in the text has a row and a column. That is why this is not
//! `visor.wrap`, which swallows the spaces at a break. Nor does a word move
//! back up while it is typed: one that crossed the width stays at the start of
//! its row when it outgrows that, where `visor.wrap` begins a word longer than
//! the row beside the one before it.
//!
//! `Buffer` owns text being edited: insertion, deletion by the same motions
//! the cursor moves by, a selection, and edits to undo and redo. A motion
//! goes by whole clusters and ends where one does, also from a cursor that an
//! edit left inside one.
//!
//! What this file will never hold: key handling. Which key moves the cursor
//! where, or deletes what, is the program's; this says where "up a row" or
//! "a word back" lands, and does the edit.

const builtin = @import("builtin");
const std = @import("std");
const visor = @import("base.zig");

const Style = visor.Style;

/// Text being typed, and where the cursor is in it.
pub const TextInput = struct {
    /// The text.
    text: []const u8,
    /// Where the cursor is, as a byte offset into `text`. Clamped to its end.
    cursor: usize = 0,
    /// The style the text draws in.
    style: Style = .{},
    /// Whether the terminal's cursor is put at the text cursor. A program
    /// that draws a caret of its own leaves it off and asks `place` where.
    show_cursor: bool = true,
    /// Bytes drawn in `selected_style`, or null.
    selection: ?Range = null,
    /// The style the selection draws in.
    selected_style: Style = .{ .reverse = true },

    /// A run of the text, as byte offsets, `start` before `end`.
    pub const Range = struct {
        start: usize,
        end: usize,
    };

    /// One row: the bytes `text[from..to]`, and whether it ends on a newline
    /// the text carries, which belongs to the row but is not drawn.
    pub const Row = struct {
        /// Where the row starts.
        from: usize,
        /// Where its drawn bytes end.
        to: usize,
        /// Whether a newline follows `to` and ends the row.
        hard: bool = false,
    };

    /// A place in the layout: a row, and a column in cells.
    pub const Place = struct {
        /// Which row.
        row: usize,
        /// Which column of it, in cells. The width or more at the edge and
        /// among the spaces past it.
        col: usize,
    };

    /// What a text input remembers between frames: the first row shown.
    pub const State = struct {
        /// The first row drawn. `draw` moves it to keep the cursor's row on
        /// screen.
        first: usize = 0,
    };

    /// The rows of a text at a width, one at a time. Never empty: an empty
    /// text is one empty row.
    pub const Rows = struct {
        /// Private: the text the rows are taken from.
        own_text: []const u8,
        /// Private: the width the rows are wrapped to.
        cols: u16,
        /// Private: how clusters are measured.
        measure: visor.Measure,
        /// Private: where the next row starts.
        own_at: usize = 0,
        /// Private: whether the last row was handed out.
        done: bool = false,

        /// The next row, or null after the last.
        pub fn next(r: *Rows) ?TextInput.Row {
            if (r.done) return null;
            const start = r.own_at;
            var used: u32 = 0;
            var last_space: ?usize = null;
            var it: visor.Graphemes = .init(r.own_text[start..]);
            while (it.nextAt()) |found| {
                const i = start + found.start;
                const g = found.bytes;
                // A newline is one cluster, or two when a carriage return
                // came before it; either ends the row and belongs to it.
                if (g[g.len - 1] == '\n') {
                    r.own_at = i + g.len;
                    return .{ .from = start, .to = i, .hard = true };
                }
                const w = visor.graphemeWidth(g, r.measure);
                const space = g.len == 1 and g[0] == ' ';
                // A space never crosses the width, it is where the row may
                // break: the word before it reached the edge. A cluster wider
                // than the whole row still takes a row: the alternative is a
                // row that never ends.
                if (!space and used != 0 and used + w > r.cols) {
                    const brk = if (last_space) |sp| sp + 1 else i;
                    r.own_at = brk;
                    return .{ .from = start, .to = brk };
                }
                if (space) last_space = i;
                used += w;
            }
            r.done = true;
            r.own_at = r.own_text.len;
            return .{ .from = start, .to = r.own_text.len };
        }

        /// Whether a cursor at `c`, in no row before the last one handed
        /// out, is in that one. A row owns its bytes up to where the next
        /// one starts: its newline, when it ends on one, and nothing when it
        /// ends on a soft break, whose place is the next row's start. The
        /// last row owns the text's end.
        fn holds(r: *const Rows, c: usize) bool {
            return r.done or c < r.own_at;
        }
    };

    /// The rows of `text` at `cols` cells, measured by `measure`.
    pub fn rows(text: []const u8, cols: u16, measure: visor.Measure) Rows {
        return .{ .own_text = text, .cols = @max(cols, 1), .measure = measure };
    }

    /// How many rows `text` takes at `cols` cells.
    pub fn rowCount(text: []const u8, cols: u16, measure: visor.Measure) usize {
        var it = rows(text, cols, measure);
        var n: usize = 0;
        while (it.next()) |_| n += 1;
        return n;
    }

    /// Where a byte offset stands: its row, and the cell column in it. A
    /// cursor at a soft break belongs to the start of the next row; one at a
    /// newline, to the end of the row the newline ends.
    pub fn place(text: []const u8, cols: u16, measure: visor.Measure, cursor: usize) Place {
        const c = @min(cursor, text.len);
        var it = rows(text, cols, measure);
        var row: usize = 0;
        while (true) : (row += 1) {
            const r = it.next().?;
            if (it.holds(c)) return .{ .row = row, .col = visor.width(text[r.from..@min(c, r.to)], measure) };
        }
    }

    /// The byte offset at a row and a column: the cluster there, or the
    /// row's end when the row is shorter. Clusters that take no columns stand
    /// at the column of the one drawn after them, and the answer is the first
    /// of them: in `a`, a tab and `b`, column 1 is the tab. The end of a row
    /// that ends on a soft break is the next row's start, so past such a row
    /// it is the row's last cluster: the answer is always a place in the row.
    /// A row past the last is the last.
    pub fn at(text: []const u8, cols: u16, measure: visor.Measure, row: usize, col: usize) usize {
        var it = rows(text, cols, measure);
        var r = it.next().?;
        var n: usize = 0;
        while (n < row) : (n += 1) r = it.next() orelse break;
        var x: usize = 0;
        var last: usize = r.from;
        var g: visor.Graphemes = .init(text[r.from..r.to]);
        while (g.nextAt()) |found| {
            const w = visor.graphemeWidth(found.bytes, measure);
            // The cluster covering the column, or the first to start at it:
            // a cluster that takes no columns is somewhere a cursor can be.
            if (x + w > col or x >= col) return r.from + found.start;
            x += w;
            last = r.from + found.start;
        }
        return if (r.hard or r.to == text.len) r.to else last;
    }

    /// The start of the cluster before `cursor`, or of the one it is inside.
    pub fn prev(text: []const u8, cursor: usize) usize {
        const c = @min(cursor, text.len);
        if (c == 0) return 0;
        // Clusters never cross a newline, so the search starts at the line.
        const from = lineStart(text, c - 1);
        var g: visor.Graphemes = .init(text[from..]);
        var last: usize = from;
        while (g.nextAt()) |found| {
            if (from + found.start >= c) break;
            last = from + found.start;
        }
        return last;
    }

    /// The end of the cluster at `cursor`, or of the one it is inside.
    pub fn next(text: []const u8, cursor: usize) usize {
        const c = @min(cursor, text.len);
        if (c == text.len) return c;
        // From the line's start: read from inside a cluster, what follows
        // would be cut into others than the text has.
        const from = lineStart(text, c);
        var g: visor.Graphemes = .init(text[from..]);
        while (g.nextAt()) |found| {
            const end = from + found.start + found.bytes.len;
            if (end > c) return end;
        }
        return text.len;
    }

    /// The start of the word before `cursor`: spaces and newlines skipped,
    /// then the word. Where erasing a word back from the cursor stops.
    ///
    /// A word is a run of clusters that do not begin with a space, a tab or
    /// a line break, so the answer is always where a cluster starts.
    pub fn wordStart(text: []const u8, cursor: usize) usize {
        var c = @min(cursor, text.len);
        while (true) {
            // Clusters never cross a newline, so each line is read on its own
            // from its start, the last word in it before the cursor kept.
            const from = lineStart(text, c);
            var it: visor.Graphemes = .init(text[from..c]);
            var word: ?usize = null;
            var last: ?usize = null;
            while (it.nextAt()) |g| {
                if (spaceCluster(g.bytes)) {
                    word = null;
                } else {
                    if (word == null) word = from + g.start;
                    last = word;
                }
            }
            if (last) |w| return w;
            if (from == 0) return 0;
            c = prev(text, from);
        }
    }

    /// The end of the word after `cursor`: spaces and newlines skipped, then
    /// the word. Where a word forward lands, and where erasing one stops.
    pub fn wordEnd(text: []const u8, cursor: usize) usize {
        const c = @min(cursor, text.len);
        // From the line's start, as `next` reads.
        const from = lineStart(text, c);
        var it: visor.Graphemes = .init(text[from..]);
        var in_word = false;
        while (it.nextAt()) |g| {
            if (from + g.start + g.bytes.len <= c) continue;
            const space = spaceCluster(g.bytes);
            if (in_word and space) return from + g.start;
            if (!space) in_word = true;
        }
        return text.len;
    }

    fn spaceCluster(g: []const u8) bool {
        return isSpace(g[0]) or g[0] == '\t';
    }

    /// The start of the line the cursor is on, just after the newline
    /// before it.
    pub fn lineStart(text: []const u8, cursor: usize) usize {
        const c = @min(cursor, text.len);
        return if (std.mem.findScalarLast(u8, text[0..c], '\n')) |nl| nl + 1 else 0;
    }

    /// The end of the line the cursor is on, just before the next newline
    /// and the carriage return that may come with it.
    pub fn lineEnd(text: []const u8, cursor: usize) usize {
        const c = @min(cursor, text.len);
        const nl = std.mem.findScalarPos(u8, text, c, '\n') orelse return text.len;
        return if (nl > 0 and text[nl - 1] == '\r') nl - 1 else nl;
    }

    fn isSpace(b: u8) bool {
        return b == ' ' or b == '\n' or b == '\r';
    }

    /// Draws as many rows as the window has, moving `state.first` so the
    /// cursor's row is among them, and puts the terminal's cursor at the
    /// text cursor when `show_cursor` is on.
    pub fn draw(t: TextInput, win: visor.Window, state: *State) visor.DrawError!void {
        if (win.rect().isEmpty()) return;
        const measure = win.screen().measure;
        const cols = win.cols();
        const height: usize = win.rows();

        // The rows are read once: how many there are, where the cursor is
        // among them, and where two of them start, the first the view showed
        // and the cursor's.
        const c = @min(t.cursor, t.text.len);
        var it = rows(t.text, cols, measure);
        var total: usize = 0;
        var placed: ?Place = null;
        var shown: Start = .{};
        var cursors: Start = .{};
        while (it.next()) |r| : (total += 1) {
            if (total == state.first) shown = .{ .row = total, .from = r.from };
            if (placed == null and it.holds(c)) {
                placed = .{ .row = total, .col = visor.width(t.text[r.from..@min(c, r.to)], measure) };
                cursors = .{ .row = total, .from = r.from };
            }
        }
        const cursor = placed.?;

        if (cursor.row < state.first) state.first = cursor.row;
        if (cursor.row >= state.first + height) state.first = cursor.row + 1 - height;
        // Text that shrank does not leave the view scrolled past its end.
        state.first = @min(state.first, total -| height);

        // Drawing begins from the nearest row at or above the view's first
        // whose start is known: that row itself, unless the view had to
        // follow the cursor down or the text shrank.
        var start: Start = .{};
        for ([_]Start{ shown, cursors }) |known| {
            if (known.row <= state.first and known.row > start.row) start = known;
        }
        it = rows(t.text, cols, measure);
        it.own_at = start.from;
        var n = start.row;
        while (it.next()) |r| : (n += 1) {
            if (n < state.first) continue;
            const y = n - state.first;
            if (y >= height) break;
            // The row in up to three runs: before the selection, in it, after.
            const sel: Range = t.selection orelse .{ .start = r.to, .end = r.to };
            const a = std.math.clamp(@min(sel.start, sel.end), r.from, r.to);
            const b = std.math.clamp(@max(sel.start, sel.end), r.from, r.to);
            _ = try win.print(&.{
                .{ .text = t.text[r.from..a], .style = t.style },
                .{ .text = t.text[a..b], .style = t.selected_style },
                .{ .text = t.text[b..r.to], .style = t.style },
            }, .{ .row = @intCast(y), .wrap = .none });
        }
        if (t.show_cursor) {
            win.showCursor(@intCast(@min(cursor.col, cols -| 1)), @intCast(cursor.row - state.first));
        }
    }

    /// A row, and where in the text it starts.
    const Start = struct { row: usize = 0, from: usize = 0 };

    /// Text being edited, owned: the cursor, a selection, and the edits to
    /// undo and redo. Every operation is one a program maps a key to; none
    /// is mapped here.
    ///
    /// Every motion lands on a cluster boundary, and deleting by one from a
    /// boundary removes whole clusters. An edit leaves the cursor where it
    /// was made: after the bytes inserted, which are taken as given, or where
    /// the deleted ones stood. It can join what is then on both sides, as a
    /// letter typed before a mark does, or a space deleted between the halves
    /// of a flag. The cursor is inside that cluster until it moves: what is
    /// typed goes there, and `delete` takes the cluster's part on the side it
    /// goes to.
    ///
    /// Undo goes back an edit at a time, and typing is one edit a word:
    /// clusters typed one after another join the edit before them until a
    /// word follows a space, and a run of deletions back or forward joins
    /// the same way. Any motion, selection, paste or undo ends the edit, and
    /// `seal` ends it for a program that wants its own boundary -- on a
    /// pause, say, which needs a clock this does not have.
    pub const Buffer = struct {
        /// Private: the allocator `init` was given.
        gpa: std.mem.Allocator,
        /// Private: the text being edited.
        own_text: std.ArrayList(u8) = .empty,
        /// Private: the cursor's byte offset.
        own_cursor: usize = 0,
        /// Private: the other end of the selection, when there is one.
        anchor: ?usize = null,
        /// Private: the column vertical moves keep to, set by the first of them.
        goal: ?usize = null,
        /// Private: removed and inserted bytes of every edit kept, in order.
        bytes: std.ArrayList(u8) = .empty,
        /// Private: every edit kept, in order, for undo and redo.
        edits: std.ArrayList(Edit) = .empty,
        /// Private: how many edits are applied; the ones after are for redo.
        done: usize = 0,
        /// Private: whether the last edit may take the next one into it.
        open: bool = false,
        /// The most bytes of removed and inserted text kept for undo. The
        /// oldest edits go first; an edit larger than this is not kept.
        history_limit: usize = 1 << 20,

        /// Where a motion takes the cursor, by the same rules as the
        /// functions of `TextInput` that name it.
        pub const Motion = enum {
            /// One cluster back, or to the start of the one the cursor is
            /// inside.
            left,
            /// One cluster forward, or to the end of the one the cursor is
            /// inside.
            right,
            /// To the start of the word before the cursor.
            word_left,
            /// To the end of the word after the cursor.
            word_right,
            /// To the start of the line, after the newline before it.
            line_start,
            /// To the end of the line, before its newline.
            line_end,
            /// To the start of the text.
            start,
            /// To the end of the text.
            end,
        };

        const Kind = enum { typing, back, forward, other };

        const Edit = struct {
            at: usize,
            /// Where its bytes start in `bytes`: the removed, then the
            /// inserted.
            bytes: usize,
            removed: usize,
            inserted: usize,
            cursor_before: usize,
            anchor_before: ?usize,
            kind: Kind,
        };

        /// An empty buffer.
        pub fn init(gpa: std.mem.Allocator) TextInput.Buffer {
            return .{ .gpa = gpa };
        }

        /// A buffer holding `bytes`, the cursor at the end, nothing to undo.
        pub fn initText(gpa: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!TextInput.Buffer {
            var b: Buffer = .init(gpa);
            try b.own_text.appendSlice(gpa, bytes);
            b.own_cursor = bytes.len;
            return b;
        }

        pub fn deinit(b: *Buffer) void {
            b.own_text.deinit(b.gpa);
            b.bytes.deinit(b.gpa);
            b.edits.deinit(b.gpa);
            b.* = undefined;
        }

        /// The text, borrowed until the next call that edits, undo and redo
        /// among them, also one that fails: that leaves the text as it was,
        /// and may have moved it. The call may be given it: a part of the text
        /// can be inserted, or can replace the whole.
        pub fn text(b: *const Buffer) []const u8 {
            return b.own_text.items;
        }

        /// The cursor, as a byte offset into the text.
        pub fn cursor(b: *const Buffer) usize {
            return b.own_cursor;
        }

        /// The selected bytes, in order, or null when nothing is selected.
        pub fn selection(b: *const Buffer) ?TextInput.Range {
            const anchor = b.anchor orelse return null;
            if (anchor == b.own_cursor) return null;
            return .{ .start = @min(anchor, b.own_cursor), .end = @max(anchor, b.own_cursor) };
        }

        /// The selected text, empty when nothing is, borrowed as `text` is:
        /// what a program copies.
        pub fn selectedText(b: *const Buffer) []const u8 {
            const sel = b.selection() orelse return "";
            return b.own_text.items[sel.start..sel.end];
        }

        /// The widget for this buffer: its text, its cursor and its
        /// selection, in the default styles.
        pub fn input(b: *const Buffer) TextInput {
            return .{ .text = b.text(), .cursor = b.own_cursor, .selection = b.selection() };
        }

        /// Where a motion lands from the cursor.
        pub fn target(b: *const Buffer, motion: Motion) usize {
            const t = b.own_text.items;
            return switch (motion) {
                .left => TextInput.prev(t, b.own_cursor),
                .right => TextInput.next(t, b.own_cursor),
                .word_left => TextInput.wordStart(t, b.own_cursor),
                .word_right => TextInput.wordEnd(t, b.own_cursor),
                .line_start => TextInput.lineStart(t, b.own_cursor),
                .line_end => TextInput.lineEnd(t, b.own_cursor),
                .start => 0,
                .end => t.len,
            };
        }

        /// Moves the cursor. With `extend`, the selection runs from where it
        /// started, or from the cursor, to where the cursor lands; without,
        /// the selection goes, and a step left or right from one lands on
        /// its own edge, or past the cluster that edge is inside.
        pub fn move(b: *Buffer, motion: Motion, extend: bool) void {
            if (!extend) if (b.selection()) |sel| switch (motion) {
                .left, .right => {
                    // The start of the cluster its first byte is in, or the
                    // end of the one its last is in: its edge, on a boundary.
                    const t = b.own_text.items;
                    b.land(if (motion == .left) TextInput.prev(t, sel.start + 1) else TextInput.next(t, sel.end - 1), false);
                    return;
                },
                else => {},
            };
            b.land(b.target(motion), extend);
        }

        /// Moves the cursor `by` rows of the text laid out `cols` wide, down
        /// for a positive count, keeping to the column the first of a run of
        /// such moves started at. Past the first or last row it stops there.
        pub fn moveRows(b: *Buffer, by: isize, cols: u16, measure: visor.Measure, extend: bool) void {
            const t = b.own_text.items;
            const here = place(t, cols, measure, b.own_cursor);
            const goal = b.goal orelse here.col;
            // A row past the last is the last to `at`.
            const row = if (by < 0) here.row -| @abs(by) else here.row +| @abs(by);
            b.land(at(t, cols, measure, row, goal), extend);
            b.goal = goal;
        }

        /// Moves the cursor to a byte offset, which goes back to the start of
        /// the cluster it falls in: where a click lands, from `at`.
        pub fn moveTo(b: *Buffer, offset: usize, extend: bool) void {
            const t = b.own_text.items;
            const c = @min(offset, t.len);
            // The cluster containing `c` starts at or before it; its start is
            // the last boundary at or before `c` on its line.
            const from = lineStart(t, c);
            var it: visor.Graphemes = .init(t[from..]);
            var boundary = from;
            while (it.nextAt()) |g| {
                if (from + g.start > c) break;
                boundary = from + g.start;
            }
            b.land(if (c == t.len) c else boundary, extend);
        }

        /// Selects the whole text, the cursor at its end.
        pub fn selectAll(b: *Buffer) void {
            b.anchor = 0;
            b.own_cursor = b.own_text.items.len;
            b.endEdit();
        }

        /// Drops the selection and leaves the cursor where it is.
        pub fn selectNone(b: *Buffer) void {
            b.anchor = null;
            b.endEdit();
        }

        /// Inserts `bytes` at the cursor, in place of the selection when
        /// there is one, and puts the cursor after them.
        pub fn insert(b: *Buffer, bytes: []const u8) std.mem.Allocator.Error!void {
            if (b.selection()) |sel| return b.replace(sel.start, sel.end, bytes, .other);
            if (bytes.len == 0) return;
            var it: visor.Graphemes = .init(bytes);
            _ = it.next();
            const one = it.next() == null and bytes[0] != '\n' and bytes[0] != '\r';
            try b.replace(b.own_cursor, b.own_cursor, bytes, if (one) .typing else .other);
        }

        /// Deletes the selection when there is one, and otherwise the text
        /// between the cursor and where `motion` lands: `.left` is a
        /// backspace, `.word_left` erases a word back, `.line_end` kills to
        /// the end of the line.
        pub fn delete(b: *Buffer, motion: Motion) std.mem.Allocator.Error!void {
            if (b.selection()) |sel| return b.replace(sel.start, sel.end, "", .other);
            b.anchor = null;
            const to = b.target(motion);
            if (to == b.own_cursor) return;
            const kind: Kind = switch (motion) {
                .left => .back,
                .right => .forward,
                else => .other,
            };
            try b.replace(@min(to, b.own_cursor), @max(to, b.own_cursor), "", kind);
        }

        /// Replaces the whole text, as one edit that can be undone. An empty
        /// text replaced by nothing is no edit.
        pub fn replaceAll(b: *Buffer, bytes: []const u8) std.mem.Allocator.Error!void {
            try b.replace(0, b.own_text.items.len, bytes, .other);
        }

        /// Replaces the whole text and forgets every edit: a fresh input,
        /// after the text was sent, say. Nothing changes when the allocation
        /// fails.
        pub fn reset(b: *Buffer, bytes: []const u8) std.mem.Allocator.Error!void {
            if (visor.aliasOffset(b.own_text.items, bytes)) |own| {
                @memmove(b.own_text.items[0..bytes.len], b.own_text.items[own..][0..bytes.len]);
                b.own_text.shrinkRetainingCapacity(bytes.len);
            } else {
                try b.own_text.ensureTotalCapacity(b.gpa, bytes.len);
                b.own_text.clearRetainingCapacity();
                b.own_text.appendSliceAssumeCapacity(bytes);
            }
            b.own_cursor = bytes.len;
            b.anchor = null;
            b.goal = null;
            b.clearHistory();
            b.assertState();
        }

        /// Ends the edit being made, so the next starts an undo step of its
        /// own.
        pub fn seal(b: *Buffer) void {
            b.open = false;
        }

        /// Forgets every edit, done and undone.
        pub fn clearHistory(b: *Buffer) void {
            b.bytes.clearRetainingCapacity();
            b.edits.clearRetainingCapacity();
            b.done = 0;
            b.open = false;
        }

        /// Whether there is an edit to undo.
        pub fn canUndo(b: *const Buffer) bool {
            return b.done > 0;
        }

        /// Whether there is an undone edit to redo.
        pub fn canRedo(b: *const Buffer) bool {
            return b.done < b.edits.items.len;
        }

        /// Takes back the last edit, the cursor and selection put back as
        /// they were before it. False when there is nothing to undo.
        pub fn undo(b: *Buffer) std.mem.Allocator.Error!bool {
            if (b.done == 0) return false;
            const e = b.edits.items[b.done - 1];
            const removed = b.bytes.items[e.bytes..][0..e.removed];
            try b.own_text.ensureUnusedCapacity(b.gpa, e.removed -| e.inserted);
            b.own_text.replaceRangeAssumeCapacity(e.at, e.inserted, removed);
            b.done -= 1;
            b.own_cursor = e.cursor_before;
            b.anchor = e.anchor_before;
            b.endEdit();
            b.assertState();
            return true;
        }

        /// Makes the last edit undone again. False when there is nothing to
        /// redo.
        pub fn redo(b: *Buffer) std.mem.Allocator.Error!bool {
            if (b.done == b.edits.items.len) return false;
            const e = b.edits.items[b.done];
            const inserted = b.bytes.items[e.bytes + e.removed ..][0..e.inserted];
            try b.own_text.ensureUnusedCapacity(b.gpa, e.inserted -| e.removed);
            b.own_text.replaceRangeAssumeCapacity(e.at, e.removed, inserted);
            b.done += 1;
            b.own_cursor = e.at + e.inserted;
            b.anchor = null;
            b.endEdit();
            b.assertState();
            return true;
        }

        fn land(b: *Buffer, to: usize, extend: bool) void {
            if (extend) {
                if (b.anchor == null) b.anchor = b.own_cursor;
            } else b.anchor = null;
            b.own_cursor = to;
            b.endEdit();
            b.assertState();
        }

        /// What every change leaves true: the cursor and anchor inside the
        /// text, no more edits applied than kept, and the history's bytes
        /// the edits' own, back to back in order, which is how undo and redo
        /// read them back.
        fn assertState(b: *const Buffer) void {
            aegis.assert.invariant(b.own_cursor <= b.own_text.items.len, "b.own_cursor <= b.own_text.items.len");
            if (b.anchor) |a| aegis.assert.invariant(a <= b.own_text.items.len, "a <= b.own_text.items.len");
            aegis.assert.invariant(b.done <= b.edits.items.len, "b.done <= b.edits.items.len");
            if (!builtin.optimize.runtimeSafety()) return;
            var end: usize = 0;
            for (b.edits.items) |e| {
                aegis.assert.invariant(e.bytes == end, "e.bytes == end");
                end = e.bytes + e.removed + e.inserted;
            }
            aegis.assert.invariant(end == b.bytes.items.len, "end == b.bytes.items.len");
        }

        fn endEdit(b: *Buffer) void {
            b.open = false;
            b.goal = null;
        }

        /// `text[from..to]` replaced by `bytes`, which may be part of the
        /// text, recorded first. Nothing changes when an allocation fails.
        /// Nothing replaced by nothing is no edit, and ends the one being made.
        fn replace(b: *Buffer, from: usize, to: usize, bytes: []const u8, kind: Kind) std.mem.Allocator.Error!void {
            if (from == to and bytes.len == 0) {
                b.endEdit();
                return;
            }
            const own = visor.aliasOffset(b.own_text.items, bytes);
            try b.own_text.ensureUnusedCapacity(b.gpa, bytes.len -| (to - from));
            const put = if (own) |offset| b.own_text.items[offset..][0..bytes.len] else bytes;
            try b.record(from, b.own_text.items[from..to], put, kind);
            // From the history, which ends with them: there the text moving
            // does not move them.
            b.own_text.replaceRangeAssumeCapacity(from, to - from, b.bytes.items[b.bytes.items.len - bytes.len ..]);
            b.trim();
            b.own_cursor = from + bytes.len;
            b.anchor = null;
            b.goal = null;
            b.open = kind != .other;
            b.assertState();
        }

        /// Keeps an edit in the history, its inserted bytes last in `bytes`,
        /// before `trim` drops what is over the limit.
        fn record(b: *Buffer, at_: usize, removed: []const u8, inserted: []const u8, kind: Kind) std.mem.Allocator.Error!void {
            const gpa = b.gpa;
            // The edits that were undone go when a new one is made.
            const kept_bytes = if (b.done == 0) 0 else blk: {
                const e = b.edits.items[b.done - 1];
                break :blk e.bytes + e.removed + e.inserted;
            };
            const joined = b.open and b.done == b.edits.items.len and b.done > 0 and
                b.joins(b.edits.items[b.done - 1], at_, removed, inserted, kind);
            try b.bytes.ensureTotalCapacity(gpa, kept_bytes + removed.len + inserted.len);
            if (!joined) try b.edits.ensureTotalCapacity(gpa, b.done + 1);

            b.edits.shrinkRetainingCapacity(b.done);
            b.bytes.shrinkRetainingCapacity(kept_bytes);
            if (joined) {
                const last = &b.edits.items[b.done - 1];
                switch (kind) {
                    .typing => {
                        b.bytes.appendSliceAssumeCapacity(inserted);
                        last.inserted += inserted.len;
                    },
                    .back => {
                        b.bytes.insertSliceAssumeCapacity(last.bytes, removed);
                        last.removed += removed.len;
                        last.at = at_;
                    },
                    .forward => {
                        b.bytes.appendSliceAssumeCapacity(removed);
                        last.removed += removed.len;
                    },
                    .other => unreachable,
                }
            } else {
                const start = b.bytes.items.len;
                b.bytes.appendSliceAssumeCapacity(removed);
                b.bytes.appendSliceAssumeCapacity(inserted);
                b.edits.appendAssumeCapacity(.{
                    .at = at_,
                    .bytes = start,
                    .removed = removed.len,
                    .inserted = inserted.len,
                    .cursor_before = b.own_cursor,
                    .anchor_before = b.anchor,
                    .kind = kind,
                });
                b.done += 1;
            }
        }

        /// Whether an edit joins the last one: typing that goes on where the
        /// last typing ended, until a word follows a space; a deletion back
        /// that ends where the last began; one forward from the same place.
        fn joins(b: *const Buffer, last: Edit, at_: usize, removed: []const u8, inserted: []const u8, kind: Kind) bool {
            if (kind != last.kind) return false;
            return switch (kind) {
                .typing => typing: {
                    if (last.removed != 0 or at_ != last.at + last.inserted) break :typing false;
                    const before = b.bytes.items[last.bytes + last.removed + last.inserted - 1];
                    break :typing !(spaceCluster(&.{before}) and !spaceCluster(inserted));
                },
                .back => at_ + removed.len == last.at,
                .forward => at_ == last.at,
                .other => false,
            };
        }

        /// Drops the oldest edits until what is kept fits the limit.
        fn trim(b: *Buffer) void {
            var drop: usize = 0;
            var bytes: usize = 0;
            const total = b.bytes.items.len;
            while (drop < b.edits.items.len and total - bytes > b.history_limit) : (drop += 1) {
                const e = b.edits.items[drop];
                bytes += e.removed + e.inserted;
            }
            if (drop == 0) return;
            @memmove(b.bytes.items[0 .. total - bytes], b.bytes.items[bytes..]);
            b.bytes.shrinkRetainingCapacity(total - bytes);
            const left = b.edits.items.len - drop;
            @memmove(b.edits.items[0..left], b.edits.items[drop..]);
            b.edits.shrinkRetainingCapacity(left);
            for (b.edits.items) |*e| e.bytes -= bytes;
            b.done -= drop;
            // The last edit is gone when it alone was too large.
            if (b.done == 0) b.open = false;
            aegis.assert.invariant(b.bytes.items.len <= b.history_limit, "b.bytes.items.len <= b.history_limit");
        }
    };
};

const testing = std.testing;
const expect = @import("shakedown").expect;
const Harness = @import("../testing/widget_harness.zig").Harness;
const text_access = @import("../testing/widget_harness.zig").text_access;
const Spread = @import("spread").Spread;
const shakedown = @import("shakedown");
const aegis = @import("../dependencies.zig").aegis;
const gen = shakedown.gen;
const Source = shakedown.Source;

fn allRows(text: []const u8, cols: u16) ![]TextInput.Row {
    var list: std.ArrayList(TextInput.Row) = .empty;
    var it = TextInput.rows(text, cols, .unicode);
    while (it.next()) |r| try list.append(testing.allocator, r);
    return list.toOwnedSlice(testing.allocator);
}

test "rows break at newlines and before a word that would cross the width" {
    const text = "fix the bay filter\nthen the header of the crew bay please";
    const all = try allRows(text, 16);
    defer testing.allocator.free(all);
    try expect.equal(@as(usize, 5), all.len);
    try testing.expectEqualStrings("fix the bay ", text[all[0].from..all[0].to]);
    try testing.expectEqualStrings("filter", text[all[1].from..all[1].to]);
    try testing.expect(all[1].hard);
    try testing.expectEqualStrings("then the header ", text[all[2].from..all[2].to]);
    try testing.expectEqualStrings("of the crew bay ", text[all[3].from..all[3].to]);
    try testing.expectEqualStrings("please", text[all[4].from..all[4].to]);
    // Every byte belongs to one row, in order.
    var seen: usize = 0;
    for (all) |r| {
        try expect.equal(seen, r.from);
        seen = if (r.hard) r.to + 1 else r.to;
    }
    try expect.equal(text.len, seen);

    // An empty text is one empty row; a word wider than the row is cut.
    try expect.equal(@as(usize, 1), TextInput.rowCount("", 10, .unicode));
    const cut = try allRows("abcdefghijkl", 5);
    defer testing.allocator.free(cut);
    try expect.equal(@as(usize, 3), cut.len);
    try testing.expectEqualStrings("fghij", "abcdefghijkl"[cut[1].from..cut[1].to]);
}

test "a word that ends at the edge stays in its row, with the spaces after it" {
    for ([_][]const u8{ "hello world ", "hello world", "hello  world", "hello \nworld", "a hello b" }, [_]u16{ 11, 5, 5, 5, 7 }, [_][]const []const u8{
        &.{"hello world "}, &.{ "hello ", "world" }, &.{ "hello  ", "world" }, &.{ "hello ", "world" }, &.{ "a hello ", "b" },
    }) |text, cols, want| {
        const all = try allRows(text, cols);
        defer testing.allocator.free(all);
        try expect.equal(want.len, all.len);
        for (want, all) |row, r| try testing.expectEqualStrings(row, text[r.from..r.to]);
    }
    // The cursor after the space is past the width, and is drawn at the edge.
    try expect.equal(TextInput.Place{ .row = 0, .col = 6 }, TextInput.place("hello ", 5, .unicode, 6));
    var h: Harness = try .init(testing.allocator, 5, 2);
    defer h.deinit();
    var state: TextInput.State = .{};
    try (TextInput{ .text = "hello ", .cursor = 6 }).draw(h.window(), &state);
    try expect.equal(@as(u16, 4), h.screen.cursor.col);
    try expect.equal(@as(u16, 0), h.screen.cursor.row);
}

test "a wide cluster is two columns, and never splits or stalls a row" {
    const text = "ab\u{4e2d}\u{6587}cd";
    const two = try allRows(text, 3);
    defer testing.allocator.free(two);
    try testing.expectEqualStrings("ab", text[two[0].from..two[0].to]);
    try testing.expectEqualStrings("\u{4e2d}", text[two[1].from..two[1].to]);
    // A row one column wide still takes the wide cluster rather than
    // looping on an empty row.
    try expect.equal(@as(usize, 6), TextInput.rowCount(text, 1, .unicode));
    // A family emoji is one cluster of two columns, not five codepoints.
    const family = "\u{1f469}\u{200d}\u{1f469}\u{200d}\u{1f467}";
    try expect.equal(TextInput.Place{ .row = 0, .col = 2 }, TextInput.place(family, 10, .unicode, family.len));
    try expect.equal(@as(usize, 0), TextInput.prev(family, family.len));
    try expect.equal(family.len, TextInput.next(family, 0));
}

test "the cursor has a row and a column, and a column has a byte" {
    const text = "one two three\nfour";
    // "one two " · "three" (hard) · "four"
    try expect.equal(@as(usize, 3), TextInput.rowCount(text, 8, .unicode));
    try expect.equal(TextInput.Place{ .row = 0, .col = 4 }, TextInput.place(text, 8, .unicode, 4));
    // At the soft break the cursor stands at the next row's start.
    try expect.equal(TextInput.Place{ .row = 1, .col = 0 }, TextInput.place(text, 8, .unicode, 8));
    // At a hard break's newline it stands at the end of its row.
    try expect.equal(TextInput.Place{ .row = 1, .col = 5 }, TextInput.place(text, 8, .unicode, 13));
    try expect.equal(TextInput.Place{ .row = 2, .col = 4 }, TextInput.place(text, 8, .unicode, text.len));
    try expect.equal(@as(usize, 4), TextInput.at(text, 8, .unicode, 0, 4));
    try expect.equal(@as(usize, 13), TextInput.at(text, 8, .unicode, 1, 9));
    try expect.equal(@as(usize, 14), TextInput.at(text, 8, .unicode, 2, 0));
    try expect.equal(@as(usize, 18), TextInput.at(text, 8, .unicode, 9, 9));
    // Steps, words, lines.
    try expect.equal(@as(usize, 3), TextInput.prev(text, 4));
    try expect.equal(@as(usize, 5), TextInput.next(text, 4));
    try expect.equal(@as(usize, 4), TextInput.wordStart(text, 7));
    try expect.equal(@as(usize, 4), TextInput.wordStart(text, 8));
    try expect.equal(@as(usize, 14), TextInput.lineStart(text, 16));
    try expect.equal(@as(usize, 13), TextInput.lineEnd(text, 3));
    // A step back over a newline lands on it, and at the start stays.
    try expect.equal(@as(usize, 13), TextInput.prev(text, 14));
    try expect.equal(@as(usize, 0), TextInput.prev(text, 0));
    try expect.equal(text.len, TextInput.next(text, text.len));
}

test "a combining mark moves with the letter it sits on" {
    const text = "e\u{301}x";
    try expect.equal(@as(usize, 3), TextInput.next(text, 0));
    try expect.equal(@as(usize, 0), TextInput.prev(text, 3));
    try expect.equal(TextInput.Place{ .row = 0, .col = 1 }, TextInput.place(text, 10, .unicode, 3));
}

test "a cluster that takes no columns is still a place the cursor can be" {
    const text = "a\tb";
    // The tab and the letter after it are at one column, whose place is the
    // first of the two.
    for ([_]usize{ 1, 2 }) |cursor| {
        const p = TextInput.place(text, 8, .unicode, cursor);
        try expect.equal(TextInput.Place{ .row = 0, .col = 1 }, p);
        try expect.equal(@as(usize, 1), TextInput.at(text, 8, .unicode, p.row, p.col));
    }
    try expect.equal(@as(usize, 0), TextInput.at("\t", 8, .unicode, 0, 0));
}

test "a row too narrow for its one wide cluster keeps the clusters that take no room" {
    // A tab takes no columns here, so it shares the row with the wide
    // cluster that does not fit a one-column row anyway.
    const text = "\n\t\u{1f469}\u{200d}\u{1f680}";
    const all = try allRows(text, 1);
    defer testing.allocator.free(all);
    try expect.equal(@as(usize, 2), all.len);
    try testing.expectEqualStrings(text[1..], text[all[1].from..all[1].to]);
}

test "a malformed byte is one cell and still has a row" {
    try expect.equal(@as(usize, 1), TextInput.rowCount(&.{0xff}, 1, .unicode));
    try expect.equal(TextInput.Place{ .row = 0, .col = 1 }, TextInput.place(&.{ 0xff, 'a' }, 10, .unicode, 1));
}

test "the input draws the rows around the cursor and puts the cursor there" {
    var h: Harness = try .init(testing.allocator, 8, 2);
    defer h.deinit();
    var state: TextInput.State = .{};
    const text = "one two three four";
    try (TextInput{ .text = text, .cursor = text.len }).draw(h.window(), &state);
    // "one two " · "three " · "four": the last two, with the cursor after
    // "four".
    try expect.equal(@as(usize, 1), state.first);
    try h.expectFrame(
        \\three
        \\four
        \\
    );
    try testing.expect(h.screen.cursor.visible);
    try expect.equal(@as(u16, 4), h.screen.cursor.col);
    try expect.equal(@as(u16, 1), h.screen.cursor.row);

    // Home: the view follows the cursor back up.
    h.window().clear();
    try (TextInput{ .text = text, .cursor = 0 }).draw(h.window(), &state);
    try expect.equal(@as(usize, 0), state.first);
    try h.expectFrame(
        \\one two
        \\three
        \\
    );
}

test "a carriage return and newline end a row together" {
    const text = "ab\r\ncd";
    const all = try allRows(text, 10);
    defer testing.allocator.free(all);
    try expect.equal(@as(usize, 2), all.len);
    try testing.expectEqualStrings("ab", text[all[0].from..all[0].to]);
    try testing.expect(all[0].hard);
    try testing.expectEqualStrings("cd", text[all[1].from..all[1].to]);
    try expect.equal(@as(usize, 2), TextInput.lineEnd(text, 0));
    try expect.equal(@as(usize, 2), TextInput.prev(text, 4));
    try expect.equal(@as(usize, 4), TextInput.next(text, 2));
    // A cursor left between the two is on the first row's end, and every
    // motion from there leaves them whole.
    try expect.equal(TextInput.Place{ .row = 0, .col = 2 }, TextInput.place(text, 10, .unicode, 3));
    try expect.equal(@as(usize, 2), TextInput.lineEnd(text, 3));
    try expect.equal(@as(usize, 2), TextInput.prev(text, 3));
    try expect.equal(@as(usize, 4), TextInput.next(text, 3));
}

/// Pieces of typed and pasted text: words, spaces, newlines both ways, wide
/// and combined clusters, and bytes that are not UTF-8 at all.
const pieces = [_][]const u8{
    "a",    "word",     " ",        "  ",                         "\n",
    "\r\n", "\u{4e2d}", "e\u{301}", "\u{1f469}\u{200d}\u{1f680}", "\u{1f1e6}\u{1f1e7}",
    "\t",   "\xff",     "\xe4\xb8", "\u{26a0}\u{fe0f}",           "x.y/z",
};

/// What the layout property drew over its cases, for the test that proves
/// it explores.
const Tally = struct {
    /// Which piece each part of the text was.
    pieces: Spread = .{},
    /// How long the text was, in pieces.
    parts: Spread = .{},
    /// How wide the window was.
    cols: Spread = .{},
    /// Which way it measured, cluster (1) or codepoint (0).
    method: Spread = .{},
};

fn layoutHolds(gpa: std.mem.Allocator, src: *Source, tally: ?*Tally) !void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    const parts = gen.intRange(src, u8, 0, 60);
    var part: u8 = 0;
    while (part < parts and text.items.len < 200) : (part += 1) {
        const which = gen.intRange(src, usize, 0, pieces.len - 1);
        if (tally) |tl| tl.pieces.add(which);
        try text.appendSlice(gpa, pieces[which]);
    }
    const t = text.items;
    const cols = gen.intRange(src, u16, 1, 12);
    const measure: visor.Measure = if (gen.boolean(src)) .unicode else .wcwidth;
    if (tally) |tl| {
        tl.parts.add(part);
        tl.cols.add(cols);
        tl.method.add(@intFromBool(measure.method == .unicode));
    }

    // The rows cover the text: every byte in exactly one, in order.
    var owned: usize = 0;
    var count: usize = 0;
    var it = TextInput.rows(t, cols, measure);
    while (it.next()) |r| : (count += 1) {
        try expect.equal(owned, r.from);
        try testing.expect(r.from <= r.to);
        // No row is wider than the width, but for the spaces it ends on,
        // unless one cluster alone is: a row over the width holds one cluster
        // that takes columns, and any that take none beside it.
        const words = std.mem.trimEnd(u8, t[r.from..r.to], " ");
        if (visor.width(words, measure) > cols) {
            var g: visor.Graphemes = .init(words);
            var wide: usize = 0;
            while (g.next()) |cluster| {
                if (visor.graphemeWidth(cluster, measure) != 0) wide += 1;
            }
            try expect.equal(@as(usize, 1), wide);
        }
        owned = it.own_at;
        if (!r.hard) try expect.equal(r.to, it.own_at);
        // The spaces at a break are in the row it ends, not in the next.
        if (!r.hard and !it.done) {
            var g: visor.Graphemes = .init(t[r.to..]);
            try testing.expect(!std.mem.eql(u8, " ", g.next().?));
        }
    }
    try testing.expect(it.done);
    try expect.equal(t.len, owned);
    try expect.equal(count, TextInput.rowCount(t, cols, measure));

    // Every cluster boundary has a place, and the place leads back to it, or
    // to the first of the clusters before it that take no columns.
    var boundaries: visor.Graphemes = .init(t);
    var c: usize = 0;
    while (true) {
        const p = TextInput.place(t, cols, measure, c);
        try testing.expect(p.row < count);
        const back = TextInput.at(t, cols, measure, p.row, p.col);
        try testing.expect(back <= c);
        try expect.equal(@as(u16, 0), visor.width(t[back..c], measure));
        const n = TextInput.next(t, c);
        if (c < t.len) {
            try testing.expect(n > c);
            try expect.equal(c, TextInput.prev(t, n));
        } else try expect.equal(c, n);
        const found = boundaries.next() orelse break;
        c += found.len;
    }

    // A column of any row, past its end too, leads to a place in that row
    // and no further right.
    for (0..count) |row| {
        for ([_]usize{ 0, cols / 2, cols, cols + 1 }) |col| {
            const p = TextInput.place(t, cols, measure, TextInput.at(t, cols, measure, row, col));
            try expect.equal(row, p.row);
            try testing.expect(p.col <= col);
        }
    }

    // Drawn into a small window with the cursor anywhere, the cursor shows
    // inside it.
    var h: Harness = try .init(gpa, cols, 3);
    defer h.deinit();
    const was: usize = gen.int(src, u8);
    var state: TextInput.State = .{ .first = was };
    const cursor = gen.intRange(src, usize, 0, (t.len + 1) - 1);
    try (TextInput{ .text = t, .cursor = cursor }).draw(h.window(), &state);
    try testing.expect(h.screen.cursor.visible);
    try testing.expect(h.screen.cursor.row < 3);
    try testing.expect(h.screen.cursor.col < cols);
    _ = try h.frame();

    // The view is moved from where it was only as far as the cursor's place
    // and the number of rows ask, and shows the rows from there.
    const at = TextInput.place(t, cols, .unicode, cursor);
    const nearest = std.math.clamp(was, at.row -| 2, at.row);
    const first = @min(nearest, TextInput.rowCount(t, cols, .unicode) -| 3);
    try expect.equal(first, state.first);
    try expect.equal(at.row - first, h.screen.cursor.row);
    var want: visor.Screen = try .init(gpa, .{ .cols = cols, .rows = 3 });
    defer want.deinit();
    want.measure = .unicode;
    var all = TextInput.rows(t, cols, .unicode);
    var n: usize = 0;
    while (all.next()) |r| : (n += 1) {
        if (n < first or n >= first + 3) continue;
        _ = try want.window().printSegment(.{ .text = t[r.from..r.to] }, .{ .row = @intCast(n - first), .wrap = .none });
    }
    for (0..3) |y| for (0..cols) |x| {
        try testing.expectEqualStrings(want.textAt(@intCast(x), @intCast(y)), h.screen.textAt(@intCast(x), @intCast(y)));
    };
}

test "a frame reads the text once and the rows it shows, and a move down a row only as far as that row" {
    var frames: [2]usize = undefined;
    var passes: [2]usize = undefined;
    var moves: [2]usize = undefined;
    inline for (.{ 100, 400 }, 0..) |lines, i| {
        const text = shakedown.corpus.repeat("word word\n", lines);
        var h: Harness = try .init(testing.allocator, 12, 5);
        defer h.deinit();
        const input: TextInput = .{ .text = text, .cursor = text.len };
        var state: TextInput.State = .{};
        try input.draw(h.window(), &state);
        try expect.equal(@as(usize, lines + 1 - 5), state.first);

        var before = text_access.reads();
        try input.draw(h.window(), &state);
        frames[i] = text_access.since(before).steps;
        before = text_access.reads();
        try expect.equal(@as(usize, lines + 1), TextInput.rowCount(text, 12, .unicode));
        passes[i] = text_access.since(before).steps;

        var b: Edited = try .initText(testing.allocator, text);
        defer b.deinit();
        b.moveTo(0, false);
        before = text_access.reads();
        b.moveRows(1, 12, .unicode, false);
        moves[i] = text_access.since(before).steps;
        try expect.equal(@as(usize, 10), b.cursor());
    }
    try expect.equal(passes[1] - passes[0], frames[1] - frames[0]);
    try expect.equal(moves[0], moves[1]);
}

test "the layout covers every byte and every cluster has a place that leads back to it" {
    try shakedown.check(testing.allocator, {}, struct {
        fn body(_: void, case: *shakedown.Case) !void {
            try layoutHolds(testing.allocator, case.source, null);
        }
    }.body, .{});
}

test "the layout's cases draw every piece, every width, both methods and long texts" {
    var t: Tally = .{};
    try shakedown.check(testing.allocator, &t, struct {
        fn body(tally: *Tally, case: *shakedown.Case) !void {
            try layoutHolds(testing.allocator, case.source, tally);
        }
    }.body, .{ .seed = 0x5eed, .fuzz = false });
    try testing.expect(t.pieces.covers(0, pieces.len - 1));
    try testing.expect(t.cols.covers(1, 12));
    try testing.expect(t.method.covers(0, 1));
    try testing.expect(t.parts.least == 0 and t.parts.most >= 40);
}

test "a word starts on a cluster, not inside one a space began" {
    // A combining mark on a space makes one cluster of the two; the word
    // after it starts after the whole cluster.
    const text = "x \u{301}y";
    try expect.equal(@as(usize, 4), TextInput.wordStart(text, text.len));
}

const Edited = TextInput.Buffer;

fn typed(b: *Edited, text: []const u8) !void {
    var it: visor.Graphemes = .init(text);
    while (it.next()) |g| try b.insert(g);
}

test "a word forward ends after the word, past the spaces before it" {
    const text = "one  two\nthree";
    try expect.equal(@as(usize, 3), TextInput.wordEnd(text, 0));
    try expect.equal(@as(usize, 8), TextInput.wordEnd(text, 3));
    try expect.equal(@as(usize, 14), TextInput.wordEnd(text, 8));
    try expect.equal(text.len, TextInput.wordEnd(text, text.len));
    // Back across a line break to the word before it.
    try expect.equal(@as(usize, 5), TextInput.wordStart(text, 9));
    try expect.equal(@as(usize, 0), TextInput.wordStart("  \n ", 4));
    // From inside a space with a mark on it, the spaces go on.
    try expect.equal(@as(usize, 5), TextInput.wordEnd(" \u{301} x", 1));
    // A wide cluster and a family are words of one cluster each.
    const wide = "\u{4e2d} \u{1f469}\u{200d}\u{1f469}\u{200d}\u{1f467}";
    try expect.equal(@as(usize, 3), TextInput.wordEnd(wide, 0));
    try expect.equal(@as(usize, 4), TextInput.wordStart(wide, wide.len));
}

test "typing, moving and deleting by the motions a program maps its keys to" {
    var b: Edited = .init(testing.allocator);
    defer b.deinit();
    try typed(&b, "hello wide \u{4e2d}\u{6587} world");
    try testing.expectEqualStrings("hello wide \u{4e2d}\u{6587} world", b.text());

    b.move(.word_left, false);
    try expect.equal(@as(usize, 18), b.cursor());
    b.move(.left, false);
    b.move(.left, false);
    try expect.equal(@as(usize, 14), b.cursor());
    try b.delete(.left);
    try testing.expectEqualStrings("hello wide \u{6587} world", b.text());
    try b.delete(.word_left);
    try testing.expectEqualStrings("hello \u{6587} world", b.text());
    b.move(.line_start, false);
    try b.delete(.word_right);
    try testing.expectEqualStrings(" \u{6587} world", b.text());
    b.move(.end, false);
    try b.delete(.line_start);
    try testing.expectEqualStrings("", b.text());
    // Deleting at an edge deletes nothing and is no edit.
    try b.delete(.left);
    try b.delete(.right);

    // A mark typed after a letter joins its cluster; a backspace takes both.
    try typed(&b, "e");
    try b.insert("\u{301}");
    try expect.equal(@as(usize, 3), b.cursor());
    try b.delete(.left);
    try testing.expectEqualStrings("", b.text());
}

test "a selection is extended by moves, replaced by typing and deleted whole" {
    var b: Edited = try .initText(testing.allocator, "one two three");
    defer b.deinit();
    b.move(.start, false);
    b.move(.word_right, true);
    b.move(.word_right, true);
    try testing.expectEqualStrings("one two", b.selectedText());
    try expect.equal(TextInput.Range{ .start = 0, .end = 7 }, b.selection().?);
    try b.insert("1");
    try testing.expectEqualStrings("1 three", b.text());
    try expect.equal(@as(?TextInput.Range, null), b.selection());

    // Back over a selection's start, a step left lands on that start.
    b.move(.end, false);
    b.move(.word_left, true);
    try testing.expectEqualStrings("three", b.selectedText());
    b.move(.left, false);
    try expect.equal(@as(usize, 2), b.cursor());
    try expect.equal(@as(?TextInput.Range, null), b.selection());

    b.selectAll();
    try b.delete(.left);
    try testing.expectEqualStrings("", b.text());
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("1 three", b.text());
    try expect.equal(TextInput.Range{ .start = 0, .end = 7 }, b.selection().?);

    // A click inside a cluster lands at its start.
    try b.reset("e\u{301}x");
    b.moveTo(2, false);
    try expect.equal(@as(usize, 0), b.cursor());
    b.moveTo(99, false);
    try expect.equal(@as(usize, 4), b.cursor());
    b.selectNone();
    try testing.expect(!b.canUndo());
}

test "undo goes back a word of typing at a time, and redo forward again" {
    var b: Edited = .init(testing.allocator);
    defer b.deinit();
    try typed(&b, "fix the bay");
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("fix the ", b.text());
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("fix ", b.text());
    try testing.expect(try b.redo());
    try testing.expectEqualStrings("fix the ", b.text());
    try expect.equal(@as(usize, 8), b.cursor());

    // A run of backspaces is one edit, and so is a run of deletes forward.
    try typed(&b, "bay");
    b.seal();
    try b.delete(.left);
    try b.delete(.left);
    try b.delete(.left);
    try testing.expectEqualStrings("fix the ", b.text());
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("fix the bay", b.text());
    b.move(.start, false);
    try b.delete(.right);
    try b.delete(.right);
    try testing.expectEqualStrings("x the bay", b.text());
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("fix the bay", b.text());
    try expect.equal(@as(usize, 0), b.cursor());

    // A new edit drops what was undone.
    try testing.expect(try b.undo());
    try testing.expect(b.canRedo());
    try b.insert("!");
    try testing.expect(!b.canRedo());
    try testing.expect(!(try b.redo()));

    // A paste is an edit of its own, and a motion ends the typing before it.
    try b.reset("");
    try typed(&b, "ab");
    b.move(.left, false);
    b.move(.right, false);
    try typed(&b, "cd");
    try b.insert("pasted\ntext");
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("abcd", b.text());
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("ab", b.text());
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("", b.text());
    try testing.expect(!(try b.undo()));
}

test "the history keeps the newest edits that fit its limit" {
    var b: Edited = .init(testing.allocator);
    defer b.deinit();
    b.history_limit = 8;
    try b.insert("aaaa");
    try b.insert("bbbb");
    try b.insert("cccc");
    try testing.expect(try b.undo());
    try testing.expect(try b.undo());
    try testing.expect(!(try b.undo()));
    try testing.expectEqualStrings("aaaa", b.text());
    // An edit larger than the limit is made and not kept.
    try b.insert("0123456789");
    try testing.expect(!b.canUndo());
    try testing.expectEqualStrings("aaaa0123456789", b.text());
}

test "up and down a row keep to the column the first move started at" {
    var b: Edited = try .initText(testing.allocator, "a long first line\nab\nthe third one");
    defer b.deinit();
    b.moveTo(7, false); // "a long |first", column 7
    b.moveRows(1, 40, .unicode, false);
    try expect.equal(@as(usize, 20), b.cursor()); // end of "ab"
    b.moveRows(1, 40, .unicode, false);
    try expect.equal(@as(usize, 28), b.cursor()); // "the thi|rd", column 7
    b.moveRows(5, 40, .unicode, false);
    try expect.equal(@as(usize, 28), b.cursor());
    b.moveRows(-9, 40, .unicode, true);
    try expect.equal(@as(usize, 7), b.cursor());
    try testing.expectEqualStrings("first line\nab\nthe thi", b.selectedText());
    // Wrapped rows count as rows: "a long " · "first " · "line".
    b.moveTo(0, false);
    b.moveRows(1, 7, .unicode, false);
    try expect.equal(@as(usize, 7), b.cursor());
}

test "up and down stop on a wrapped row shorter than the column they keep to" {
    // "one two " · "three " · "abcdefgh"
    var b: Edited = try .initText(testing.allocator, "one two three abcdefgh");
    defer b.deinit();
    b.moveTo(21, false); // the last row, column 7
    b.moveRows(-1, 8, .unicode, false);
    try expect.equal(@as(usize, 13), b.cursor()); // the space "three" ends on
    b.moveRows(-1, 8, .unicode, false);
    try expect.equal(@as(usize, 7), b.cursor());
    b.moveRows(1, 8, .unicode, false);
    try expect.equal(@as(usize, 13), b.cursor());
    b.moveRows(1, 8, .unicode, false);
    try expect.equal(@as(usize, 21), b.cursor());
    // A click right of the short row is on the short row.
    try expect.equal(@as(usize, 13), TextInput.at(b.text(), 8, .unicode, 1, 7));
}

test "the input draws its selection in the selected style" {
    var b: Edited = try .initText(testing.allocator, "one two three");
    defer b.deinit();
    b.move(.word_left, false);
    b.move(.word_left, true);
    var h: Harness = try .init(testing.allocator, 8, 2);
    defer h.deinit();
    var state: TextInput.State = .{};
    try b.input().draw(h.window(), &state);
    try h.expectFrame(
        \\one two
        \\three
        \\
    );
    try testing.expect(!h.styleAt(3, 0).reverse);
    try testing.expect(h.styleAt(4, 0).reverse);
    try testing.expect(h.styleAt(6, 0).reverse);
    try testing.expect(h.styleAt(7, 0).reverse);
    try testing.expect(!h.styleAt(0, 1).reverse);
    try expect.equal(@as(u16, 4), h.screen.cursor.col);
}

/// Tests only. Every allocation-failure check runs over it: each growth is then an
/// allocation in every run, so the count of allocations to fail repeats.
const NoResize = @import("shakedown").alloc.NoResize;

test "an edit that cannot allocate changes nothing" {
    var no_resize: NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn run(a: std.mem.Allocator) !void {
            var b: Edited = try .initText(a, "one two");
            defer b.deinit();
            try typed(&b, " three");
            b.move(.word_left, true);
            try b.insert("3");
            try b.delete(.word_left);
            _ = try b.undo();
            _ = try b.undo();
            _ = try b.redo();
            try b.replaceAll("x");
        }
    }.run, .{});
}

test "a buffer takes a part of its own text" {
    var no_resize: NoResize = .init(testing.allocator);
    const long = "the quick brown fox jumps over the lazy dog, and the dog sleeps on beside the quick brown fox";
    // With the edit kept, and with one too large to keep.
    for ([_]usize{ 1 << 20, 16 }) |limit| {
        var b: Edited = try .initText(no_resize.allocator(), long);
        defer b.deinit();
        b.history_limit = limit;
        try b.insert(b.text());
        try testing.expectEqualStrings(long ++ long, b.text());
        try expect.equal(limit > 16, try b.undo());
        b.moveTo(4, false);
        if (limit > 16) {
            try b.insert(b.text()[0..9]);
            try testing.expectEqualStrings("the the quick" ++ long[4..], b.text());
            try testing.expect(try b.undo());
            try testing.expectEqualStrings(long, b.text());
        }
        const whole = try testing.allocator.dupe(u8, b.text());
        defer testing.allocator.free(whole);
        try b.replaceAll(b.text()[1..]);
        try testing.expectEqualStrings(whole[1..], b.text());
        try b.replaceAll(b.text()[0 .. b.text().len - 1]);
        try testing.expectEqualStrings(whole[1 .. whole.len - 1], b.text());
        try b.reset(b.text()[3..]);
        try testing.expectEqualStrings(whole[4 .. whole.len - 1], b.text());
        try testing.expect(!b.canUndo());
    }
}

test "a failed edit leaves the text, the cursor and the history as they were" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var b: Edited = try .initText(failing.allocator(), "abc");
    defer b.deinit();
    try b.insert("d");
    failing.fail_index = failing.alloc_index;
    const before = try testing.allocator.dupe(u8, b.text());
    defer testing.allocator.free(before);
    if (b.insert("a much longer insertion than any capacity held")) |_| {} else |_| {
        try testing.expectEqualStrings(before, b.text());
        try expect.equal(@as(usize, 4), b.cursor());
        try testing.expect(try b.undo());
        try testing.expectEqualStrings("abc", b.text());
    }
}

test "a reset or a whole replacement that cannot allocate changes nothing" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var b: Edited = try .initText(failing.allocator(), "abc");
    defer b.deinit();
    try b.insert("d");
    b.move(.left, true);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    const long = shakedown.corpus.repeat("a much longer text than any capacity held ", 100);
    for (0..2) |which| {
        try expect.failure(error.OutOfMemory, if (which == 0) b.reset(long) else b.replaceAll(long));
        try testing.expectEqualStrings("abcd", b.text());
        try expect.equal(@as(usize, 3), b.cursor());
        try testing.expectEqualStrings("d", b.selectedText());
        try testing.expect(b.canUndo());
    }
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("abc", b.text());
}

test "an empty text replaced by nothing is no edit" {
    var b: Edited = .init(testing.allocator);
    defer b.deinit();
    try b.replaceAll("");
    try testing.expect(!b.canUndo());
    // What was undone can still be redone.
    try b.insert("a");
    try testing.expect(try b.undo());
    try b.replaceAll("");
    try testing.expect(!b.canUndo());
    try testing.expect(try b.redo());
    try testing.expectEqualStrings("a", b.text());
    // Clearing a text that is not empty is an edit, once.
    try b.replaceAll("");
    try b.replaceAll("");
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("a", b.text());
}

test "undoing a whole replacement puts the selection back" {
    var b: Edited = try .initText(testing.allocator, "one two");
    defer b.deinit();
    b.move(.word_left, true);
    try b.replaceAll("three");
    try expect.equal(@as(?TextInput.Range, null), b.selection());
    try testing.expect(try b.undo());
    try testing.expectEqualStrings("two", b.selectedText());
}

/// `pieces`, and parts that join what is beside them into one cluster.
const joining = pieces ++ [_][]const u8{ "\u{1f1eb}", "\u{301}", "\u{200d}", "\u{1f680}" };

/// Whether `offset` is where a cluster of `text` starts, or its end.
fn onBoundary(text: []const u8, offset: usize) bool {
    var it: visor.Graphemes = .init(text);
    var at: usize = 0;
    while (at < offset) at += (it.next() orelse return false).len;
    return at == offset;
}

/// Edits of every kind, at random, held to what undo and redo must give
/// back, and every move to a cluster boundary.
fn bufferHolds(gpa: std.mem.Allocator, src: *Source) !void {
    var b: Edited = .init(gpa);
    defer b.deinit();
    // Every text the buffer held after an edit, in order.
    var seen: std.ArrayList([]u8) = .empty;
    defer {
        for (seen.items) |t| gpa.free(t);
        seen.deinit(gpa);
    }
    try seen.append(gpa, try gpa.dupe(u8, ""));
    const motions = std.enums.values(Edited.Motion);
    for (0..gen.intRange(src, u8, 0, 60)) |_| {
        switch (gen.intRange(src, u8, 0, 5)) {
            0, 1 => try b.insert(joining[gen.intRange(src, usize, 0, joining.len - 1)]),
            2 => try b.delete(motions[gen.intRange(src, usize, 0, motions.len - 1)]),
            3 => {
                b.move(motions[gen.intRange(src, usize, 0, motions.len - 1)], gen.boolean(src));
                try testing.expect(onBoundary(b.text(), b.cursor()));
            },
            4 => {
                b.moveRows(@as(isize, gen.intRange(src, u8, 0, 4)) - 2, gen.intRange(src, u16, 1, 12), .unicode, gen.boolean(src));
                try testing.expect(onBoundary(b.text(), b.cursor()));
            },
            else => b.seal(),
        }
        const t = b.text();
        try testing.expect(b.cursor() <= t.len);
        if (b.selection()) |sel| try testing.expect(sel.start < sel.end and sel.end <= t.len);
        if (!std.mem.eql(u8, seen.items[seen.items.len - 1], t)) try seen.append(gpa, try gpa.dupe(u8, t));
    }
    const final = try gpa.dupe(u8, b.text());
    defer gpa.free(final);

    // Each undo gives back a text the buffer held, further back each time,
    // and the last gives back the first.
    var index = seen.items.len - 1;
    while (try b.undo()) {
        // A selection replaced by the same bytes is an edit that changed
        // nothing, and undoing it changes nothing either.
        if (std.mem.eql(u8, seen.items[index], b.text())) continue;
        var found = index;
        while (found > 0 and !std.mem.eql(u8, seen.items[found - 1], b.text())) found -= 1;
        try testing.expect(found > 0);
        index = found - 1;
        try testing.expect(b.cursor() <= b.text().len);
    }
    try testing.expectEqualStrings("", b.text());
    while (try b.redo()) {}
    try testing.expectEqualStrings(final, b.text());
}

test "whatever is typed, moved and deleted, undo walks back and redo forward to the same text" {
    try shakedown.check(testing.allocator, {}, struct {
        fn body(_: void, case: *shakedown.Case) !void {
            try bufferHolds(testing.allocator, case.source);
        }
    }.body, .{});
}

test "from inside a cluster an edit joined, every motion lands on a boundary" {
    // F, a space, R D G E: with the space gone, the flags FR and DG, and E.
    const apart = "\u{1f1eb} \u{1f1f7}\u{1f1e9}\u{1f1ec}\u{1f1ea}";
    const Step = struct { Edited.Motion, bool };
    for ([_]struct { []const Step, usize }{
        .{ &.{.{ .left, false }}, 0 },
        .{ &.{.{ .right, false }}, 8 },
        .{ &.{ .{ .right, false }, .{ .right, false } }, 16 },
        .{ &.{.{ .word_left, false }}, 0 },
        .{ &.{.{ .word_right, false }}, 20 },
        .{ &.{.{ .line_start, false }}, 0 },
        .{ &.{.{ .line_end, false }}, 20 },
        // Off a selection whose one edge is where the edit left the cursor.
        .{ &.{ .{ .right, true }, .{ .left, false } }, 0 },
        .{ &.{ .{ .left, true }, .{ .right, false } }, 8 },
    }) |case| {
        var b: Edited = try .initText(testing.allocator, apart);
        defer b.deinit();
        b.moveTo(5, false);
        try b.delete(.left);
        try expect.equal(@as(usize, 4), b.cursor());
        for (case[0]) |step| b.move(step[0], step[1]);
        try expect.equal(case[1], b.cursor());
    }
    for ([_]isize{ -1, 0, 1 }) |by| {
        var b: Edited = try .initText(testing.allocator, apart);
        defer b.deinit();
        b.moveTo(5, false);
        try b.delete(.left);
        b.moveRows(by, 4, .unicode, false);
        try testing.expect(onBoundary(b.text(), b.cursor()));
    }
    // A deletion forward takes the rest of the flag the cursor is inside, and
    // nothing of the next.
    var b: Edited = try .initText(testing.allocator, apart);
    defer b.deinit();
    b.moveTo(5, false);
    try b.delete(.left);
    try b.delete(.right);
    try testing.expectEqualStrings("\u{1f1eb}\u{1f1e9}\u{1f1ec}\u{1f1ea}", b.text());
}

test "from a cluster boundary, every motion lands on one" {
    const text = "e\u{301} \u{4e2d}x\r\n\u{1f469}\u{200d}\u{1f680}  word\n\t\u{1f1e6}\u{1f1e7}";
    var boundaries: [64]bool = @splat(false);
    var it: visor.Graphemes = .init(text);
    var at: usize = 0;
    while (it.next()) |g| : (at += g.len) boundaries[at] = true;
    boundaries[text.len] = true;
    var b: Edited = try .initText(testing.allocator, text);
    defer b.deinit();
    for (0..text.len + 1) |start| {
        if (!boundaries[start]) continue;
        for (std.enums.values(Edited.Motion)) |motion| {
            b.moveTo(start, false);
            b.move(motion, false);
            try testing.expect(boundaries[b.cursor()]);
        }
        b.moveTo(start, false);
        b.moveRows(1, 5, .unicode, false);
        try testing.expect(boundaries[b.cursor()]);
    }
}
