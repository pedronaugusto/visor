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

/// What is left of `piece` after `n` columns are skipped off its left.
pub fn skip(segments: []const Segment, piece: Piece, n: u16, measure: visor.Measure) Piece {
    if (n == 0) return piece;
    var used: u32 = 0;
    var it: Clusters = .init(segments, piece);
    while (it.next()) |found| {
        if (used >= n) return .{ .start = found.start, .end = piece.end, .place = it.place };
        used += visor.graphemeWidth(found.bytes, measure);
    }
    return .{ .start = piece.end, .end = piece.end, .place = it.place };
}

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

test "columns are skipped across runs, and a wide cluster goes whole" {
    const segments = plain(&.{ "a\u{4e2d}", "bc" });
    var pieces: Pieces = .init(&segments);
    const whole = pieces.next().?;
    // `a` is a byte and a column, the ideograph three bytes and two columns.
    for ([_]usize{ 0, 1, 4, 4, 5, 6, 6 }, 0..) |want, n| {
        try expect.equal(want, skip(&segments, whole, @intCast(n), .unicode).start);
    }
}
