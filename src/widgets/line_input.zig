//! Text being typed on one row, which scrolls sideways to keep the cursor in
//! it.
//!
//! It draws a `TextInput` another way, so the text, the cursor, the selection
//! and the editing are the ones there: a program keeps a `TextInput.Buffer`,
//! moves and edits it, and hands its `input()` here. What a single row adds is
//! where it is scrolled to, a mask over what must not be read, and what shows
//! before anything is typed and after it.
//!
//! The text is one line whatever is in it: a line break, which a paste can
//! bring, takes one blank column, so the cursor has a place on both its sides.
//!
//! What this file will never hold: key handling, or a focus. Which row the keys
//! go to is the program's to know, and `TextInput.show_cursor` is how it says
//! this one is not it.

const std = @import("std");
const corpus = @import("shakedown").corpus;
const visor = @import("base.zig");

const runs = @import("runs.zig");
const TextInput = @import("text_input.zig").TextInput;
const Style = visor.Style;

/// Text being typed on one row.
pub const LineInput = struct {
    /// The text, the cursor, the selection and their styles.
    input: TextInput,
    /// One glyph drawn for every cluster of the text, for a password, or null
    /// to draw the text. All it tells of the text is how many clusters it has;
    /// an empty mask tells nothing, and the cursor stays in the first column.
    mask: ?[]const u8 = null,
    /// Runs drawn while the text is empty: what to type here.
    placeholder: []const visor.Window.Segment = &.{},
    /// What the text could go on as, drawn after its end while the cursor is
    /// there. Not drawn over a placeholder, nor beside a mask. Taking it is the
    /// program's: it inserts it.
    suggestion: []const u8 = "",
    /// The style the suggestion draws in.
    suggestion_style: Style = .{ .dim = true },

    /// What a line input remembers between frames.
    pub const State = struct {
        /// The byte offset of the first cluster drawn. `draw` moves it as
        /// little as it takes to keep the cursor on the row, and back when text
        /// that shrank would leave the row's end empty.
        first: usize = 0,
    };

    /// Draws the text on the window's first row, moving `state.first` to keep
    /// the cursor there, and puts the terminal's cursor at the text cursor when
    /// `input.show_cursor` is on. The cursor has a column of its own past the
    /// text's end. Columns nothing is drawn in are left as they are.
    pub fn draw(l: LineInput, whole: visor.Window, state: *State) visor.DrawError!void {
        const win = whole.child(.{ .rows = 1 });
        if (win.rect().isEmpty()) return;
        const measure = win.screen().measure;
        const text = l.input.text;
        const cursor = @min(l.input.cursor, text.len);
        l.scroll(win.cols(), measure, state);

        const selection: TextInput.Range = l.input.selection orelse .{ .start = text.len, .end = text.len };
        var col: u16 = 0;
        var cursor_col: ?u16 = null;
        var it: visor.Graphemes = .init(text[state.first..]);
        while (it.nextAt()) |found| {
            const offset = state.first + found.start;
            if (offset >= cursor and cursor_col == null) cursor_col = col;
            const taken = l.columns(found.bytes, measure);
            if (@as(u32, col) + taken > win.cols()) break;
            const selected = offset >= @min(selection.start, selection.end) and offset < @max(selection.start, selection.end);
            const style = if (selected) l.input.selected_style else l.input.style;
            if (l.mask) |glyph| {
                _ = try win.printSegment(.{ .text = glyph, .style = style }, .{ .col = col, .wrap = .none });
            } else {
                try win.write(col, 0, if (isBreak(found.bytes)) " " else found.bytes, style, .none);
            }
            col += taken;
        }
        const place = cursor_col orelse col;

        if (text.len == 0 and l.placeholder.len != 0) {
            _ = try runs.drawAcross(l.placeholder, win, 0, 0, null);
        } else if (cursor == text.len and l.mask == null) {
            _ = try win.printSegment(.{ .text = l.suggestion, .style = l.suggestion_style }, .{ .col = col, .wrap = .none });
        }
        if (l.input.show_cursor) win.showCursor(@min(place, win.cols() - 1), 0);
    }

    /// The byte offset at a column of a row `draw` last drew with `state`: the
    /// cluster there, or the text's end past it. Where a click lands, for
    /// `TextInput.Buffer.moveTo`.
    pub fn at(l: LineInput, state: State, measure: visor.Measure, col: u16) usize {
        const text = l.input.text;
        const first = @min(state.first, text.len);
        var used: usize = 0;
        var it: visor.Graphemes = .init(text[first..]);
        while (it.nextAt()) |found| {
            used += l.columns(found.bytes, measure);
            if (used > col) return first + found.start;
        }
        return text.len;
    }

    /// The columns one cluster of the text is drawn in.
    fn columns(l: LineInput, cluster: []const u8, measure: visor.Measure) u16 {
        if (l.mask) |glyph| return visor.width(glyph, measure);
        return if (isBreak(cluster)) 1 else visor.graphemeWidth(cluster, measure);
    }

    fn isBreak(cluster: []const u8) bool {
        return cluster[cluster.len - 1] == '\n';
    }

    /// Moves `state.first` to where a row `cols` wide holds the cursor.
    fn scroll(l: LineInput, cols: u16, measure: visor.Measure, state: *State) void {
        const text = l.input.text;
        const cursor = @min(l.input.cursor, text.len);
        // The cluster the cursor is on is shown whole, where there is room.
        const under = text[cursor..TextInput.next(text, cursor)];
        const needs = if (under.len == 0) 1 else std.math.clamp(l.columns(under, measure), 1, cols);
        const least = l.startFor(cursor, needs, cols, measure);
        // Past this one the end of the row would be left empty.
        const most = l.startFor(text.len, 1, cols, measure);
        const first = @min(@max(@min(state.first, cursor), least), most);
        // The offset is the caller's between frames, and the text may have
        // changed under it.
        state.first = if (first == least or first == most) first else l.boundary(first);
    }

    /// The first cluster from which the text up to `end`, and `room` columns
    /// more, fit in a row `cols` wide.
    fn startFor(l: LineInput, end: usize, room: u16, cols: u16, measure: visor.Measure) usize {
        const text = l.input.text;
        var ahead: visor.Graphemes = .init(text);
        var behind: visor.Graphemes = .init(text);
        var used: usize = 0;
        var first: usize = 0;
        while (ahead.nextAt()) |found| {
            if (found.start >= end) break;
            used += l.columns(found.bytes, measure);
            while (used + room > cols) {
                const gone = behind.nextAt() orelse break;
                used -= l.columns(gone.bytes, measure);
                first = gone.start + gone.bytes.len;
            }
        }
        return first;
    }

    /// The start of the cluster `offset` is in.
    fn boundary(l: LineInput, offset: usize) usize {
        var last: usize = 0;
        var it: visor.Graphemes = .init(l.input.text);
        while (it.nextAt()) |found| {
            if (found.start > offset) break;
            last = found.start;
        }
        return last;
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;
const Harness = @import("../testing/widget_harness.zig").Harness;

/// The columns `part`, whole clusters of a text without a mask, is drawn in.
fn drawnWidth(part: []const u8) usize {
    const l: LineInput = .{ .input = .{ .text = part } };
    var total: usize = 0;
    var it: visor.Graphemes = .init(part);
    while (it.next()) |cluster| total += l.columns(cluster, .unicode);
    return total;
}

/// Draws `l` in a row of its own as wide as `h`, over a cleared screen.
fn expectRow(h: *Harness, l: LineInput, state: *LineInput.State, want: []const u8, cursor: u16) !void {
    h.screen.clear();
    try l.draw(h.window(), state);
    try h.expectFrame(want);
    try expect.equal(cursor, h.screen.cursor.col);
}

test "the row follows the cursor to the end, back, and when the text shrinks" {
    var h: Harness = try .init(testing.allocator, 5, 1);
    defer h.deinit();
    var state: LineInput.State = .{};
    const text = "abcdefgh";
    // Past the end the cursor has a column of its own.
    try expectRow(&h, .{ .input = .{ .text = text, .cursor = 8 } }, &state, "efgh\n", 4);
    try expect.equal(@as(usize, 4), state.first);
    // Back within the row nothing scrolls, and before it the least does.
    try expectRow(&h, .{ .input = .{ .text = text, .cursor = 5 } }, &state, "efgh\n", 1);
    try expectRow(&h, .{ .input = .{ .text = text, .cursor = 2 } }, &state, "cdefg\n", 0);
    try expectRow(&h, .{ .input = .{ .text = text, .cursor = 6 } }, &state, "cdefg\n", 4);
    try expectRow(&h, .{ .input = .{ .text = text, .cursor = 7 } }, &state, "defgh\n", 4);
    // Three letters left leave no reason to be scrolled.
    try expectRow(&h, .{ .input = .{ .text = "abc", .cursor = 3 } }, &state, "abc\n", 3);
    try expect.equal(@as(usize, 0), state.first);
}

test "a wide cluster is on the row whole, and a click finds what is under it" {
    var h: Harness = try .init(testing.allocator, 5, 1);
    defer h.deinit();
    var state: LineInput.State = .{};
    const text = "ab\u{4e2d}\u{6587}cd";
    // The second ideograph starts at byte 5: `b` and the two take five.
    const on: LineInput = .{ .input = .{ .text = text, .cursor = 5 } };
    try expectRow(&h, on, &state, "b\u{4e2d}\u{6587}\n", 3);
    for ([_]usize{ 1, 2, 2, 5, 5 }, 0..) |want, col| {
        try expect.equal(want, on.at(state, .unicode, @intCast(col)));
    }
    try expect.equal(text.len, on.at(state, .unicode, 9));
    // One column cannot hold it, and the row goes on.
    var narrow: Harness = try .init(testing.allocator, 1, 1);
    defer narrow.deinit();
    try on.draw(narrow.window(), &state);
    _ = try narrow.frame();
    try expect.equal(@as(u16, 0), narrow.screen.cursor.col);
}

test "a mask shows how many clusters there are and nothing of them" {
    var h: Harness = try .init(testing.allocator, 8, 1);
    defer h.deinit();
    var state: LineInput.State = .{};
    // A wide cluster, a letter with its mark and a line break are one each.
    const secret = "p\u{4e2d}e\u{301}\n";
    try expectRow(&h, .{ .input = .{ .text = secret, .cursor = secret.len }, .mask = "*", .suggestion = "word" }, &state, "****\n", 4);
    try expectRow(&h, .{ .input = .{ .text = secret, .cursor = 1 }, .mask = "*" }, &state, "****\n", 1);
    // Told not even that.
    try expectRow(&h, .{ .input = .{ .text = secret, .cursor = 1 }, .mask = "" }, &state, "\n", 0);
}

test "a placeholder shows until something is typed, and a suggestion past its end" {
    var h: Harness = try .init(testing.allocator, 9, 1);
    defer h.deinit();
    var state: LineInput.State = .{};
    const placeholder = [_]visor.Window.Segment{ .{ .text = "name", .style = .{ .dim = true } }, .{ .text = " or id" } };
    try expectRow(&h, .{ .input = .{ .text = "" }, .placeholder = &placeholder, .suggestion = "x" }, &state, "name or i\n", 0);
    try testing.expect(h.styleAt(0, 0).dim);
    try testing.expect(!h.styleAt(5, 0).dim);

    const typed: LineInput = .{ .input = .{ .text = "git", .cursor = 3 }, .placeholder = &placeholder, .suggestion = " status\n-s" };
    try expectRow(&h, typed, &state, "git statu\n", 3);
    try testing.expect(!h.styleAt(2, 0).dim);
    try testing.expect(h.styleAt(4, 0).dim);
    // Only where the text would go on.
    var inside = typed;
    inside.input.cursor = 1;
    try expectRow(&h, inside, &state, "git\n", 1);
}

test "the selection is drawn, a line break is a blank, and the cursor can be the program's" {
    var h: Harness = try .init(testing.allocator, 8, 1);
    defer h.deinit();
    var state: LineInput.State = .{};
    const l: LineInput = .{ .input = .{ .text = "one\r\ntwo", .cursor = 5, .selection = .{ .start = 2, .end = 5 }, .show_cursor = false } };
    try l.draw(h.window(), &state);
    try h.expectFrame("one two\n");
    try testing.expect(!h.screen.cursor.visible);
    for ([_]bool{ false, false, true, true, false }, 0..) |want, col| {
        try expect.equal(want, h.styleAt(@intCast(col), 0).reverse);
    }
}

test "wherever the cursor is, it is on the row with the cluster under it" {
    const texts = [_][]const u8{
        "",                            "a",                                   "hello world",
        "\u{4e2d}\u{6587}\u{5b57}x",   "e\u{301}\u{301}xyz\u{200b}\u{200b}w", "a\nb\r\nc\td",
        corpus.repeat("\u{4e2d}a", 9),
    };
    for (texts) |text| for (1..7) |cols| {
        var h: Harness = try .init(testing.allocator, @intCast(cols), 1);
        defer h.deinit();
        // From any row it was scrolled to before, one inside a cluster too.
        for (0..text.len + 2) |from| {
            var cursor: usize = 0;
            while (true) : (cursor = TextInput.next(text, cursor)) {
                var state: LineInput.State = .{ .first = from };
                const l: LineInput = .{ .input = .{ .text = text, .cursor = cursor } };
                h.screen.clear();
                try l.draw(h.window(), &state);
                try testing.expect(state.first <= cursor);
                const before = drawnWidth(text[state.first..cursor]);
                try expect.equal(before, @as(usize, h.screen.cursor.col));
                const under = drawnWidth(text[cursor..TextInput.next(text, cursor)]);
                try testing.expect(before + under <= @max(cols, under));
                // Drawn again from there, nothing moves.
                const settled = state.first;
                try l.draw(h.window(), &state);
                try expect.equal(settled, state.first);
                if (cursor == text.len) break;
            }
        }
        _ = try h.frame();
    };
}
