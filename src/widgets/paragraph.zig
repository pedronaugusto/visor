//! Lines of text, wrapped, aligned and scrolled.
//!
//! Each line is wrapped on its own and drawn in its own style, so a log with
//! a colour per severity is a slice of `Line` and not a slice of spans. The
//! wrap is the base's, so a wide cluster never straddles the right edge and
//! a word break is where the base puts it.
//!
//! Nothing is measured twice: the rows are produced one at a time from a
//! buffer on the stack. Producing rows allocates nothing; drawing them can
//! allocate for previously unseen graphemes longer than six bytes, as
//! `Window.print` does.

const std = @import("std");
const corpus = @import("shakedown").corpus;
const visor = @import("base.zig");

const layout = @import("layout.zig");
const Align = layout.Align;
const Style = visor.Style;

/// One line of a paragraph: its text, and the style and link it draws in.
pub const Line = struct {
    /// The text. A newline inside it always ends a row.
    text: []const u8,
    /// The style every cluster of it draws in.
    style: Style = .{},
    /// The OSC 8 target every cluster of it belongs to.
    link: visor.Link = .none,
};

/// Lines of text, wrapped, aligned and scrolled.
pub const Paragraph = struct {
    /// Iterate the same wrapped ranges that drawing and rowCount use.
    /// A caller laying out a transcript can retain its own per-row metadata.
    pub const Rows = RowIterator;
    /// The lines, in order.
    lines: []const Line,
    /// How a line that does not fit is broken.
    ///
    /// A break swallows the spaces it broke at. Indentation is spaces like
    /// any others: wider than the window, it is a row of the spaces that
    /// fit, and the line's first word starts the row after. A cluster
    /// wider than the window is a row on its own, clipped where it is drawn.
    wrap: visor.Wrap = .none,
    /// Where each row sits in the window's width.
    where: Align = .left,
    /// How many rows are skipped before the first one drawn.
    scroll: usize = 0,
    /// How many columns are skipped off the left of every row. Meaningful
    /// when nothing is wrapped, which is when a row can be wider than the
    /// window.
    scroll_columns: u16 = 0,

    /// How many rows the text takes at this width.
    ///
    /// What a scrollbar's content length is, and what a caller clamps its
    /// own scroll against. Counts every row, which costs one pass over the
    /// text and no memory; with nothing wrapped, only its newlines are
    /// looked for.
    pub fn rowCount(p: Paragraph, cols: u16, measure: visor.Measure) usize {
        if (cols == 0) return 0;
        var total: usize = 0;
        for (p.lines) |line| {
            // Unwrapped, a piece is one row whatever is in it.
            if (p.wrap == .none) {
                total += std.mem.countScalar(u8, line.text, '\n') + 1;
                continue;
            }
            var ended: Ended = .init(line.text);
            while (ended.next()) |piece| {
                var it: Rows = .init(skipColumns(piece, p.scroll_columns, measure), cols, p.wrap, measure);
                while (it.next()) |_| total += 1;
            }
        }
        return total;
    }

    /// Draws as many rows as the window has, starting at `scroll`.
    pub fn draw(p: Paragraph, win: visor.Window) visor.DrawError!void {
        if (win.rect().isEmpty()) return;
        var produced: usize = 0;
        var row: u16 = 0;
        const measure = win.screen().measure;
        for (p.lines) |line| {
            var ended: Ended = .init(line.text);
            while (ended.next()) |piece| {
                // Unwrapped, a piece is one row whatever is in it, so one
                // above the window is passed without being read.
                if (p.wrap == .none and produced < p.scroll) {
                    produced += 1;
                    continue;
                }
                // The columns come off before the wrap, because a row that
                // was cut to the window's width and then shifted left would
                // be a window on a window.
                const body = skipColumns(piece, p.scroll_columns, measure);
                var it: Rows = .init(body, win.cols(), p.wrap, measure);
                while (it.next()) |r| {
                    if (produced < p.scroll) {
                        produced += 1;
                        continue;
                    }
                    produced += 1;
                    const text = body[r.start..r.end];
                    const taken = @min(r.columns, win.cols());
                    _ = try win.printSegment(.{
                        .text = text,
                        .style = line.style,
                        .link = line.link,
                    }, .{
                        .col = layout.offset(win.cols(), taken, p.where),
                        .row = row,
                        .wrap = .none,
                    });
                    row += 1;
                    if (row >= win.rows()) return;
                }
            }
        }
    }
};

/// A line's text cut at the newlines that end its rows, each piece without
/// its line break. Never empty: a text with no newline is one piece, and so
/// is an empty one.
const Ended = struct {
    /// What is left of the text, or null after the last piece.
    rest: ?[]const u8,

    fn init(text: []const u8) Ended {
        return .{ .rest = text };
    }

    fn next(e: *Ended) ?[]const u8 {
        const text = e.rest orelse return null;
        const newline = std.mem.findScalar(u8, text, '\n') orelse {
            e.rest = null;
            return text;
        };
        e.rest = text[newline + 1 ..];
        // A carriage return before the newline is part of the line break.
        const end = if (newline > 0 and text[newline - 1] == '\r') newline - 1 else newline;
        return text[0..end];
    }
};

/// The rows one line's text breaks into, one at a time.
///
/// The base's `wrap` fills a caller's slice and stops when it is full, so
/// this refills from the start of the last row it was given and hands back
/// absolute ranges. A paragraph of ten thousand rows therefore costs the
/// same thirty-two rows of stack as a paragraph of two.
pub const RowIterator = struct {
    /// Private: the text broken into rows.
    own_text: []const u8,
    /// Private: the width the rows are wrapped to.
    cols: u16,
    /// Private: where a row may break.
    mode: visor.Wrap,
    /// Private: how clusters are measured.
    measure: visor.Measure,
    /// Private: where in the text the buffered rows start.
    base: usize = 0,
    /// Private: the rows of the last refill, relative to `base`.
    buf: [32]visor.Row = undefined,
    /// Private: how many buffered rows can be handed out.
    have: usize = 0,
    /// Private: the next buffered row to hand out.
    own_at: usize = 0,
    /// Private: whether the last refill saw the end of the text.
    last: bool = false,

    /// Break `text` into rows `cols` wide, the way `Paragraph.draw` does.
    pub fn init(text: []const u8, cols: u16, mode: visor.Wrap, measure: visor.Measure) RowIterator {
        return .{ .own_text = text, .cols = cols, .mode = mode, .measure = measure };
    }

    /// The next row, as a range of the whole text, or null after the last.
    pub fn next(it: *RowIterator) ?visor.Row {
        if (it.own_at == it.have) {
            if (it.last) return null;
            it.have = visor.wrap(it.own_text[it.base..], it.cols, it.mode, it.measure, &it.buf);
            it.own_at = 0;
            if (it.have == 0) return null;
            if (it.have < it.buf.len) {
                it.last = true;
            } else {
                // The last row of a full buffer is where the next refill
                // starts, so it is handed out by that refill and not by
                // this one.
                it.have -= 1;
            }
        }
        const r = it.buf[it.own_at];
        const out: visor.Row = .{
            .start = it.base + r.start,
            .end = it.base + r.end,
            .columns = r.columns,
        };
        it.own_at += 1;
        // The row that was held back is where the next refill starts.
        if (it.own_at == it.have and !it.last) it.base += it.buf[it.have].start;
        return out;
    }
};

/// What is left of a row after `n` columns are skipped off its left. `text`
/// holds no newline.
fn skipColumns(text: []const u8, n: u16, measure: visor.Measure) []const u8 {
    if (n == 0) return text;
    var used: u32 = 0;
    var it: visor.Graphemes = .init(text);
    while (it.nextAt()) |found| {
        if (used >= n) return text[found.start..];
        used += visor.graphemeWidth(found.bytes, measure);
    }
    return text[text.len..];
}

const testing = std.testing;
const expect = @import("shakedown").expect;
const Harness = @import("../testing/widget_harness.zig").Harness;
const text_access = @import("../testing/widget_harness.zig").text_access;

test "a paragraph wraps by word and stops at the last row" {
    var h: Harness = try .init(testing.allocator, 12, 3);
    defer h.deinit();
    try (Paragraph{
        .lines = &.{.{ .text = "the quick brown fox jumps over" }},
        .wrap = .word,
    }).draw(h.window());
    try h.expectFrame(
        \\the quick
        \\brown fox
        \\jumps over
        \\
    );
}

test "a space past the edge at the end of a line leaves no blank row under it" {
    for ([_]visor.Wrap{ .grapheme, .word }) |wrap| {
        var h: Harness = try .init(testing.allocator, 5, 3);
        defer h.deinit();
        const p: Paragraph = .{ .lines = &.{.{ .text = "hello \nworld " }}, .wrap = wrap };
        try expect.equal(@as(usize, 2), p.rowCount(5, h.screen.measure));
        try p.draw(h.window());
        try h.expectFrame(
            \\hello
            \\world
            \\
            \\
        );
    }
}

test "a paragraph scrolls by rows and counts them" {
    var h: Harness = try .init(testing.allocator, 6, 2);
    defer h.deinit();
    const p: Paragraph = .{
        .lines = &.{ .{ .text = "one" }, .{ .text = "two" }, .{ .text = "three" }, .{ .text = "four" } },
        .scroll = 2,
    };
    try expect.equal(@as(usize, 4), p.rowCount(6, h.screen.measure));
    try p.draw(h.window());
    try h.expectFrame(
        \\three
        \\four
        \\
    );
}

test "an unwrapped paragraph reads only the rows it draws, and only as far as the window's edge" {
    const drawn = 10;
    const long = corpus.repeat(corpus.repeat("a", 100) ++ "\n", 1000);
    const short = corpus.repeat(corpus.repeat("a", 90) ++ "\n", drawn);
    for ([_]Align{ .left, .center, .right }) |where| {
        var scrolled: Harness = try .init(testing.allocator, 80, drawn);
        defer scrolled.deinit();
        var whole: Harness = try .init(testing.allocator, 80, drawn);
        defer whole.deinit();

        var before = text_access.reads();
        try (Paragraph{ .lines = &.{.{ .text = short }}, .where = where }).draw(whole.window());
        const least = text_access.since(before).steps;
        before = text_access.reads();
        try (Paragraph{ .lines = &.{.{ .text = long }}, .where = where, .scroll = 990 }).draw(scrolled.window());
        try expect.equal(least, text_access.since(before).steps);
        try testing.expectEqualStrings(try whole.frame(), try scrolled.frame());
    }

    const before = text_access.reads();
    try expect.equal(@as(usize, 1001), (Paragraph{ .lines = &.{.{ .text = long }} }).rowCount(80, .unicode));
    try expect.equal(@as(usize, 0), text_access.since(before).steps);
}

test "a paragraph aligns each row in the window's width" {
    var h: Harness = try .init(testing.allocator, 9, 2);
    defer h.deinit();
    try (Paragraph{
        .lines = &.{ .{ .text = "one" }, .{ .text = "three" } },
        .where = .right,
    }).draw(h.window());
    try h.expectFrame(
        \\      one
        \\    three
        \\
    );
}

test "a paragraph measures with its screen's measure" {
    var h: Harness = try .init(testing.allocator, 3, 1);
    defer h.deinit();
    h.screen.measure = .wcwidth;
    try (Paragraph{
        .lines = &.{.{ .text = "\u{26a0}\u{fe0f}" }},
        .where = .right,
    }).draw(h.window());
    try testing.expectEqualStrings("\u{26a0}\u{fe0f}", h.screen.textAt(2, 0));
}

test "a paragraph scrolled sideways drops the columns off its left" {
    var h: Harness = try .init(testing.allocator, 5, 1);
    defer h.deinit();
    try (Paragraph{
        .lines = &.{.{ .text = "abcdefghij" }},
        .scroll_columns = 4,
    }).draw(h.window());
    try h.expectFrame(
        \\efghi
        \\
    );
}

test "a paragraph scrolled sideways drops the columns off every row a newline begins" {
    var h: Harness = try .init(testing.allocator, 6, 4);
    defer h.deinit();
    try (Paragraph{
        .lines = &.{ .{ .text = "abcdef\nghijkl\r\nm" }, .{ .text = "nopq" } },
        .scroll_columns = 2,
    }).draw(h.window());
    try h.expectFrame(
        \\cdef
        \\ijkl
        \\
        \\pq
        \\
    );
    // However far it is scrolled, a row stays a row.
    for (0..8) |columns| {
        const p: Paragraph = .{ .lines = &.{.{ .text = "ab\ncdef\nghij" }}, .scroll_columns = @intCast(columns) };
        try expect.equal(@as(usize, 3), p.rowCount(6, .unicode));
    }
}

test "a line keeps its own style and its own link" {
    var h: Harness = try .init(testing.allocator, 6, 2);
    defer h.deinit();
    const link = try h.screen.link("https://ziglang.org", "");
    try (Paragraph{ .lines = &.{
        .{ .text = "warn", .style = .{ .fg = .ansi(.red) } },
        .{ .text = "zig", .link = link },
    } }).draw(h.window());
    try h.expectFrame(
        \\warn
        \\zig
        \\
    );
    try expect.equal(visor.Color.ansi(.red), h.styleAt(0, 0).fg);
    const shown = h.term.screen().readCell(0, 1).?.link;
    try testing.expect(shown != link);
    try testing.expectEqualStrings("https://ziglang.org", h.term.screen().target(shown).?.uri);
    try testing.expectEqualStrings("", h.term.screen().target(shown).?.params);
}

test "the rows of a long line come out in order whatever the buffer holds" {
    // Longer than the thirty-two rows the iterator refills from, so the
    // refill path is the one under test.
    const text = corpus.repeat("a ", 200);
    var it: Paragraph.Rows = .init(text, 4, .word, .unicode);
    var count: usize = 0;
    var last_end: usize = 0;
    while (it.next()) |r| {
        try testing.expect(r.start >= last_end);
        try testing.expect(r.end <= text.len);
        last_end = r.end;
        count += 1;
    }
    try expect.equal(@as(usize, 100), count);
}

test "a wide cluster never straddles the right edge of a paragraph" {
    var h: Harness = try .init(testing.allocator, 3, 2);
    defer h.deinit();
    try (Paragraph{ .lines = &.{.{ .text = "ab中" }}, .wrap = .grapheme }).draw(h.window());
    try h.expectFrame(
        \\ab
        \\中
        \\
    );
}

test "a paragraph scrolled by n shows what the whole one shows n rows down" {
    const lines = [_]Line{
        .{ .text = "the quick brown fox" },
        .{ .text = "jumps over" },
        .{ .text = "the lazy dog" },
    };
    const cols: u16 = 8;

    // The whole thing, in a window tall enough for all of it.
    const total = (Paragraph{ .lines = &lines, .wrap = .word }).rowCount(cols, .unicode);
    var whole: Harness = try .init(testing.allocator, cols, @intCast(total));
    defer whole.deinit();
    try (Paragraph{ .lines = &lines, .wrap = .word }).draw(whole.window());
    _ = try whole.frame();

    var scroll: usize = 0;
    while (scroll <= total) : (scroll += 1) {
        var window_rows: u16 = 1;
        while (window_rows <= 4) : (window_rows += 1) {
            var h: Harness = try .init(testing.allocator, cols, window_rows);
            defer h.deinit();
            try (Paragraph{ .lines = &lines, .wrap = .word, .scroll = scroll }).draw(h.window());
            _ = try h.frame();
            var row: u16 = 0;
            while (row < window_rows) : (row += 1) {
                const want = if (scroll + row < total)
                    whole.term.screen().textAt(0, @intCast(scroll + row))
                else
                    " ";
                try testing.expectEqualStrings(want, h.term.screen().textAt(0, row));
            }
        }
    }
}

test "horizontal scrolling skips a wide cluster crossing the u16 edge" {
    const text = corpus.repeat("a", std.math.maxInt(u16) - 1) ++ "一x";
    try testing.expectEqualStrings("x", skipColumns(text, std.math.maxInt(u16), .unicode));
    var h = try Harness.init(testing.allocator, 2, 1);
    defer h.deinit();
    const paragraph: Paragraph = .{ .lines = &.{.{ .text = text }}, .scroll_columns = std.math.maxInt(u16) };
    try paragraph.draw(h.window());
    try h.expectFrame("x\n");
}

test "paragraph rows and clipping treat CRLF as one line break" {
    for ([_]visor.Wrap{ .none, .word, .grapheme }) |mode| {
        const text = "long line\r\nb\r\n\r\nc";
        var rows = Paragraph.Rows.init(text, 3, mode, .unicode);
        var count: usize = 0;
        while (rows.next()) |r| {
            try testing.expect(std.mem.findAny(u8, text[r.start..r.end], "\r\n") == null);
            count += 1;
        }
        const paragraph: Paragraph = .{ .lines = &.{.{ .text = text }}, .wrap = mode };
        try expect.equal(count, paragraph.rowCount(3, .unicode));
        var h = try Harness.init(testing.allocator, 3, @intCast(count));
        defer h.deinit();
        try paragraph.draw(h.window());
        if (mode == .none) {
            try expect.equal(@as(usize, 4), count);
            try h.expectFrame("lon\nb\n\nc\n");
        } else {
            try testing.expectEqualStrings("c", h.screen.textAt(0, @intCast(count - 1)));
        }
    }
}

test "indentation wider than the window is a row of the spaces that fit" {
    const text = "    indented words";
    const want = [_][]const u8{ "  ", "in", "de", "nt", "ed", "wo", "rd", "s" };
    var it: Paragraph.Rows = .init(text, 2, .word, .unicode);
    for (want) |row| {
        const r = it.next().?;
        try testing.expectEqualStrings(row, text[r.start..r.end]);
    }
    try testing.expect(it.next() == null);

    var narrow: Paragraph.Rows = .init("   indented words", 1, .word, .unicode);
    const first = narrow.next().?;
    try expect.equal(@as(usize, 0), first.start);
    try expect.equal(@as(usize, 1), first.end);
    try expect.equal(@as(usize, 3), narrow.next().?.start);
}

test "leading spaces of any length wrap into ordered rows at every width" {
    // Spaces a break swallowed past the cluster that overflowed used to be
    // measured again into the next row, which then ended before it started.
    const bodies = [_][]const u8{ "indented words", "x", "a b", "中文 字", "word\nnext", "" };
    var buf: [64]u8 = undefined;
    for ([_]visor.Wrap{ .none, .word, .grapheme }) |mode| {
        for (bodies) |body| {
            for (0..9) |lead| {
                @memset(buf[0..lead], ' ');
                @memcpy(buf[lead..][0..body.len], body);
                const text = buf[0 .. lead + body.len];
                var cols: u16 = 1;
                while (cols <= text.len + 2) : (cols += 1) {
                    var it: Paragraph.Rows = .init(text, cols, mode, .unicode);
                    var last_end: usize = 0;
                    var count: usize = 0;
                    while (it.next()) |r| {
                        try testing.expect(r.start <= r.end);
                        try testing.expect(r.start >= last_end);
                        try testing.expect(r.end <= text.len);
                        // What lies between two rows is what a break ate:
                        // spaces, a line break, or what `.none` dropped.
                        if (mode != .none) {
                            for (text[last_end..r.start]) |c| try testing.expect(c == ' ' or c == '\n');
                        }
                        const slice = text[r.start..r.end];
                        try expect.equal(visor.width(slice, .unicode), r.columns);
                        // Only a lone cluster wider than the row overflows it.
                        if (r.columns > cols) {
                            var clusters: visor.Graphemes = .init(slice);
                            _ = clusters.next();
                            try testing.expect(clusters.next() == null);
                        }
                        last_end = r.end;
                        count += 1;
                    }
                    if (mode != .none) {
                        for (text[last_end..]) |c| try testing.expect(c == ' ' or c == '\n');
                    }
                    try testing.expect(count >= 1);
                    try expect.equal(count, (Paragraph{ .lines = &.{.{ .text = text }}, .wrap = mode }).rowCount(cols, .unicode));
                }
            }
        }
    }
}
