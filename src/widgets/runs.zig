//! A line of styled runs read as one text: the pieces its newlines cut it
//! into, its clusters in order for the base's wrap, and a part of it drawn.
//!
//! A run is a `Window.Segment`. An offset counts the bytes of the runs as if
//! they were one string, so a row the wrap gives may begin in one run and end
//! in another. A run is measured alone, as the window draws it: a cluster ends
//! where its run ends, and a word does not.
//!
//! Everything here walks forward and carries where it is, so a line of many
//! runs and many newlines is read once.

const std = @import("std");
const visor = @import("base.zig");

/// One run: a text, its style and its link.
pub const Segment = visor.Window.Segment;

/// Which run an offset is in.
pub const Place = struct {
    /// The run.
    index: usize = 0,
    /// The offset of its first byte.
    base: usize = 0,

    /// Goes forward to the run `offset` is in; the end of a run that another
    /// follows is the start of that one.
    fn forward(p: *Place, segments: []const Segment, offset: usize) void {
        while (p.index + 1 < segments.len and offset >= p.base + segments[p.index].text.len) {
            p.base += segments[p.index].text.len;
            p.index += 1;
        }
    }
};

/// A part of a line, from `start` up to `end`, and the run it starts in.
pub const Piece = struct {
    /// The offset of its first byte.
    start: usize,
    /// The offset it ends at.
    end: usize,
    /// The run `start` is in.
    place: Place,
};

/// A line cut at the newlines in its runs, each piece without its line break.
/// Never empty: a line with no newline is one piece, and so is an empty one.
pub const Pieces = struct {
    /// The line's runs.
    segments: []const Segment,
    /// Where the next piece starts, or null after the last.
    from: ?usize = 0,
    /// The run that is in.
    place: Place = .{},

    /// The pieces of `segments`.
    pub fn init(segments: []const Segment) Pieces {
        return .{ .segments = segments };
    }

    /// The next piece, or null after the last.
    pub fn next(p: *Pieces) ?Piece {
        const start = p.from orelse return null;
        p.place.forward(p.segments, start);
        const first = p.place;
        var at = first;
        while (at.index < p.segments.len) {
            const text = p.segments[at.index].text;
            const begin = start -| at.base;
            const newline = std.mem.findScalarPos(u8, text, begin, '\n') orelse {
                at.base += text.len;
                at.index += 1;
                continue;
            };
            p.place = at;
            p.from = at.base + newline + 1;
            // A carriage return before the newline is part of the line break.
            const end = if (newline > begin and text[newline - 1] == '\r') newline - 1 else newline;
            return .{ .start = start, .end = at.base + end, .place = first };
        }
        p.from = null;
        return .{ .start = start, .end = at.base, .place = first };
    }
};

/// The clusters of one piece of a line, as the base's wrap walks them.
pub const Clusters = struct {
    /// The line's runs.
    segments: []const Segment,
    /// The offset the piece ends at.
    limit: usize,
    /// The run being walked.
    place: Place,
    /// Where in that run the iterator's string starts.
    at: usize = 0,
    /// The clusters from there to the run's end.
    it: visor.Graphemes,

    /// The clusters of `piece` of `segments`, from its first.
    pub fn init(segments: []const Segment, piece: Piece) Clusters {
        var c: Clusters = .{ .segments = segments, .limit = piece.end, .place = piece.place, .it = .init("") };
        c.seek(piece.start);
        return c;
    }

    /// The offset the piece ends at.
    pub fn end(c: *const Clusters) usize {
        return c.limit;
    }

    /// The next cluster, or null at the end.
    pub fn next(c: *Clusters) ?visor.Cluster {
        while (true) {
            if (c.it.nextAt()) |found| return .{ .bytes = found.bytes, .start = c.place.base + c.at + found.start };
            if (c.place.index >= c.segments.len) return null;
            const after = c.place.base + c.segments[c.place.index].text.len;
            if (after >= c.limit or c.place.index + 1 == c.segments.len) return null;
            c.place = .{ .index = c.place.index + 1, .base = after };
            c.begin(0);
        }
    }

    /// Goes to `offset`, which begins a cluster of the piece or is its end.
    pub fn seek(c: *Clusters, offset: usize) void {
        while (offset < c.place.base) {
            c.place.index -= 1;
            c.place.base -= c.segments[c.place.index].text.len;
        }
        c.place.forward(c.segments, offset);
        c.begin(offset - c.place.base);
    }

    /// Where the first newline at or after `from` is: a piece holds none.
    pub fn newline(c: *const Clusters, from: usize) ?usize {
        _ = c;
        _ = from;
        return null;
    }

    /// Begins the iterator at `from` in the run, which ends at the piece's
    /// end if that comes first.
    fn begin(c: *Clusters, from: usize) void {
        const text = if (c.place.index < c.segments.len) c.segments[c.place.index].text else "";
        c.at = from;
        c.it = .init(text[from..@min(text.len, c.limit - c.place.base)]);
    }
};

/// The rows of one piece of a line.
pub const Rows = visor.RowsOf(Clusters);

/// What is left of a piece once columns are skipped off its left.
pub const Left = struct {
    /// The clusters that are whole.
    piece: Piece,
    /// The columns before them of a cluster that went only in part, which are
    /// blank: what comes after it stays where it was beside other rows.
    blanks: u16 = 0,
    /// The style of that cluster.
    style: visor.Style = .{},
};

/// What is left of `piece` after `n` columns are skipped off its left.
pub fn skip(segments: []const Segment, piece: Piece, n: u16, measure: visor.Measure) Left {
    if (n == 0) return .{ .piece = piece };
    var used: u32 = 0;
    var style: visor.Style = .{};
    var it: Clusters = .init(segments, piece);
    while (it.next()) |found| {
        if (used >= n) return .{
            .piece = .{ .start = found.start, .end = piece.end, .place = it.place },
            .blanks = @intCast(used - n),
            .style = style,
        };
        used += visor.graphemeWidth(found.bytes, measure);
        style = segments[it.place.index].style;
    }
    return .{
        .piece = .{ .start = piece.end, .end = piece.end, .place = it.place },
        .blanks = @intCast(used -| n),
        .style = style,
    };
}

/// The rows of a piece whose left is scrolled away. The columns come off
/// before the wrap, because a row that was cut to the window's width and then
/// shifted left would be a window on a window. The first row begins with the
/// blanks of a cluster scrolled away in part.
pub const Scrolled = struct {
    /// The line's runs.
    segments: []const Segment,
    /// What of the piece is broken into rows.
    left: Left,
    /// The width the rows are wrapped to.
    cols: u16,
    /// Where a row may break.
    mode: visor.Wrap,
    /// How clusters are measured.
    measure: visor.Measure,
    /// The rows after the blanks, or all of them where there are none.
    rows: Rows,
    /// Whether the row with the blanks is still to come.
    blank_first: bool,
    /// Whether that row was the last.
    done: bool = false,

    /// One row: the range it covers, after `blanks` columns that show
    /// nothing. `columns` counts both.
    pub const Row = struct { start: usize, end: usize, blanks: u16 = 0, columns: u16 };

    /// The rows of `piece`, at most `cols` columns wide, once `n` columns are
    /// skipped off its left.
    pub fn init(segments: []const Segment, piece: Piece, n: u16, cols: u16, mode: visor.Wrap, measure: visor.Measure) Scrolled {
        const left = skip(segments, piece, n, measure);
        return .{
            .segments = segments,
            .left = left,
            .cols = cols,
            .mode = mode,
            .measure = measure,
            .rows = .init(.init(segments, left.piece), left.piece.start, cols, mode, measure),
            .blank_first = left.blanks != 0,
        };
    }

    /// The next row, or null after the last.
    pub fn next(it: *Scrolled) ?Row {
        if (it.done) return null;
        if (it.blank_first) {
            it.blank_first = false;
            return it.besideBlanks();
        }
        const row = it.rows.next() orelse return null;
        return .{ .start = row.start, .end = row.end, .columns = row.columns };
    }

    /// The first row, what fits of it beside the blanks. Where nothing does
    /// it is the blanks alone, and the row after it begins the text.
    fn besideBlanks(it: *Scrolled) Row {
        const piece = it.left.piece;
        const blanks = @min(it.left.blanks, it.cols);
        const room = it.cols - blanks;
        var clusters: Clusters = .init(it.segments, piece);
        // The second says where the row after this one starts.
        var found: [2]visor.Row = undefined;
        const n = visor.wrapClusters(&clusters, piece.start, room, it.mode, it.measure, &found);
        if (n == 0 or found[0].columns > room) {
            it.done = it.mode == .none or piece.start == piece.end;
            return .{ .start = piece.start, .end = piece.start, .blanks = blanks, .columns = blanks };
        }
        if (n == 1) it.done = true else it.rows = .init(clusters, found[1].start, it.cols, it.mode, it.measure);
        return .{ .start = found[0].start, .end = found[0].end, .blanks = blanks, .columns = blanks + found[0].columns };
    }
};

/// Draws what lies from `start` up to `end`, one row of a piece, along `row`
/// of the window from `col`. `place` is at or before `start` and is moved to it, so
/// rows are drawn in order.
pub fn draw(segments: []const Segment, place: *Place, start: usize, end: usize, win: visor.Window, col: u16, row: u16) visor.DrawError!void {
    place.forward(segments, start);
    // The next row may begin in this run again.
    var at = place.*;
    var from = start;
    var printed: visor.Window.Print = .{ .col = col, .row = row };
    while (at.index < segments.len) {
        const run = segments[at.index];
        const after = at.base + run.text.len;
        printed = try win.printSegment(.{
            .text = run.text[from - at.base .. @min(run.text.len, end - at.base)],
            .style = run.style,
            .link = run.link,
        }, .{ .col = printed.col, .row = row, .wrap = .none });
        if (after >= end or printed.overflow) return;
        at = .{ .index = at.index + 1, .base = after };
        from = after;
    }
}

/// The columns `segments` take side by side, or `most` when they take more.
/// Reads no further than the cluster that passes `most`.
pub fn widthWithin(segments: []const Segment, most: u16, measure: visor.Measure) u16 {
    var at: u16 = 0;
    for (segments) |run| {
        if (at == most) break;
        at += visor.widthWithin(run.text, most - at, measure);
    }
    return at;
}

/// Draws `segments` side by side on `row` of the window from `col`, up to its
/// edge or a newline, each in `over` when there is one and in its own style
/// when there is not. Returns the column after them.
pub fn drawAcross(segments: []const Segment, win: visor.Window, col: u16, row: u16, over: ?visor.Style) visor.DrawError!u16 {
    var at = col;
    for (segments) |run| {
        const line = run.text[0 .. std.mem.findScalar(u8, run.text, '\n') orelse run.text.len];
        const printed = try win.printSegment(
            .{ .text = line, .style = over orelse run.style, .link = run.link },
            .{ .col = at, .row = row, .wrap = .none },
        );
        at = printed.col;
        // The rest of a row that was cut is cut too, and what follows a
        // newline is on no row of this one.
        if (printed.overflow or line.len != run.text.len) return at;
    }
    return at;
}

const testing = std.testing;
const expect = @import("shakedown").expect;

/// The runs of `texts`, in the default style.
fn plain(comptime texts: []const []const u8) [texts.len]Segment {
    var segments: [texts.len]Segment = undefined;
    for (texts, &segments) |text, *segment| segment.* = .{ .text = text };
    return segments;
}

test "a line's pieces end at its newlines, whichever run they are in" {
    const segments = plain(&.{ "ab", "", "c\r\nd", "e\n", "" });
    var it: Pieces = .init(&segments);
    // As one text: `abc`, `de` and nothing, with the breaks at 3..5 and 7..8.
    for ([_][2]usize{ .{ 0, 3 }, .{ 5, 7 }, .{ 8, 8 } }) |want| {
        const piece = it.next().?;
        try expect.equal(want[0], piece.start);
        try expect.equal(want[1], piece.end);
    }
    try testing.expect(it.next() == null);

    var none: Pieces = .init(&.{});
    try expect.equal(@as(usize, 0), none.next().?.end);
    try testing.expect(none.next() == null);
}

test "runs wrap where the same text in one run does" {
    const whole = "the quick  brown fox jumps";
    // Every way to cut it in three.
    for (0..whole.len + 1) |first| for (first..whole.len + 1) |second| {
        const segments = [_]Segment{
            .{ .text = whole[0..first] },
            .{ .text = whole[first..second] },
            .{ .text = whole[second..] },
        };
        for ([_]visor.Wrap{ .none, .grapheme, .word }) |mode| for (1..8) |cols| {
            var want: [whole.len + 1]visor.Row = undefined;
            const count = visor.wrap(whole, @intCast(cols), mode, .unicode, &want);
            var pieces: Pieces = .init(&segments);
            const piece = pieces.next().?;
            var it: Rows = .init(.init(&segments, piece), piece.start, @intCast(cols), mode, .unicode);
            for (want[0..count]) |row| try expect.equal(row, it.next().?);
            try testing.expect(it.next() == null);
        };
    };
}

test "columns are skipped across runs, and a wide cluster cut in half leaves a blank in its style" {
    var segments = plain(&.{ "a\u{4e2d}", "bc" });
    segments[0].style = .{ .bold = true };
    var pieces: Pieces = .init(&segments);
    const whole = pieces.next().?;
    // `a` is a byte and a column, the ideograph three bytes and two columns.
    for ([_]usize{ 0, 1, 4, 4, 5, 6, 6 }, 0..) |want, n| {
        const left = skip(&segments, whole, @intCast(n), .unicode);
        try expect.equal(want, left.piece.start);
        try expect.equal(@as(u16, @intFromBool(n == 2)), left.blanks);
        if (n == 2) try testing.expect(left.style.bold);
    }
    // It is blank with nothing after it as well.
    const last = plain(&.{"a\u{4e2d}"});
    pieces = .init(&last);
    try expect.equal(@as(u16, 1), skip(&last, pieces.next().?, 2, .unicode).blanks);
}

test "the first row of a scrolled piece holds its blanks, and the rest are as wide as ever" {
    const Case = struct { text: []const u8, cols: u16, mode: visor.Wrap, blanks: u16 = 1, rows: []const []const u8 };
    const cases = [_]Case{
        .{ .text = "\u{4e2d}abcd", .cols = 3, .mode = .grapheme, .rows = &.{ "ab", "cd" } },
        .{ .text = "\u{4e2d}abcd", .cols = 3, .mode = .none, .rows = &.{"ab"} },
        .{ .text = "\u{4e2d}a bcd", .cols = 4, .mode = .word, .rows = &.{ "a", "bcd" } },
        // No room beside them: the text begins on the row after.
        .{ .text = "\u{4e2d}ab", .cols = 1, .mode = .grapheme, .rows = &.{ "", "a", "b" } },
        .{ .text = "\u{4e2d}\u{6587}a", .cols = 2, .mode = .grapheme, .rows = &.{ "", "\u{6587}", "a" } },
        .{ .text = "\u{4e2d}\u{6587}a", .cols = 2, .mode = .none, .rows = &.{""} },
        // Nothing after them, and nothing cut.
        .{ .text = "\u{4e2d}", .cols = 3, .mode = .word, .rows = &.{""} },
        .{ .text = "\u{4e2d}", .cols = 1, .mode = .grapheme, .rows = &.{""} },
        .{ .text = "abcd", .cols = 2, .mode = .grapheme, .blanks = 0, .rows = &.{ "bc", "d" } },
    };
    for (cases) |case| {
        const segments = [_]Segment{.{ .text = case.text }};
        var pieces: Pieces = .init(&segments);
        var it: Scrolled = .init(&segments, pieces.next().?, 1, case.cols, case.mode, .unicode);
        for (case.rows, 0..) |want, i| {
            const row = it.next().?;
            const blanks = if (i == 0) case.blanks else 0;
            try testing.expectEqualStrings(want, case.text[row.start..row.end]);
            try expect.equal(blanks, row.blanks);
            try expect.equal(blanks + visor.width(want, .unicode), row.columns);
        }
        try testing.expect(it.next() == null);
    }
}
