//! Lines of text, wrapped, aligned and scrolled.
//!
//! Each line is wrapped on its own and drawn in its own style, so a log with
//! a colour per severity is a slice of `Line`. A line of mixed styles is a
//! line of runs, wrapped as the one text they make. The wrap is the base's, so
//! a wide cluster never straddles the right edge and a word break is where the
//! base puts it.
//!
//! Nothing is measured twice: the rows are produced one at a time from a
//! buffer on the stack. Producing rows allocates nothing; drawing them can
//! allocate for previously unseen graphemes longer than six bytes, as
//! `Window.print` does.

const std = @import("std");
const corpus = @import("shakedown").corpus;
const visor = @import("base.zig");

const layout = @import("layout.zig");
const runs = @import("runs.zig");
const Align = layout.Align;
const Style = visor.Style;

/// One line of a paragraph: its text, and the style and link it draws in.
pub const Line = struct {
    /// The text. A newline inside it always ends a row. Ignored when
    /// `segments` has any.
    text: []const u8 = "",
    /// The style every cluster of `text` draws in.
    style: Style = .{},
    /// The OSC 8 target every cluster of `text` belongs to.
    link: visor.Link = .none,
    /// The line as runs in styles of their own, in place of `text`. They wrap
    /// as the one text they make: a word that goes on in the next run is not
    /// broken where the runs meet.
    segments: []const visor.Window.Segment = &.{},

    /// `text` as the one run it is, for a line without `segments`.
    fn plain(line: Line) [1]visor.Window.Segment {
        return .{.{ .text = line.text, .style = line.style, .link = line.link }};
    }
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
    /// fit, and the line's first word starts the row after. A word longer than
    /// the window begins where it stands and goes on in the rows after. A cluster
    /// wider than the window is a row on its own, clipped where it is drawn.
    wrap: visor.Wrap = .none,
    /// Where each row sits in the window's width.
    where: Align = .left,
    /// How many rows are skipped before the first one drawn.
    scroll: usize = 0,
    /// How many columns are skipped off the left of every row. Meaningful
    /// when nothing is wrapped, which is when a row can be wider than the
    /// window. A wide character that goes only in part leaves its columns
    /// still in view blank, so rows stand under each other as they did.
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
            const plain = line.plain();
            const segments: []const visor.Window.Segment = if (line.segments.len != 0) line.segments else &plain;
            // Unwrapped, a piece is one row whatever is in it.
            if (p.wrap == .none) {
                for (segments) |segment| total += std.mem.countScalar(u8, segment.text, '\n');
                total += 1;
                continue;
            }
            var pieces: runs.Pieces = .init(segments);
            while (pieces.next()) |piece| {
                var it: runs.Scrolled = .init(segments, piece, p.scroll_columns, cols, p.wrap, measure);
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
            const plain = line.plain();
            const segments: []const visor.Window.Segment = if (line.segments.len != 0) line.segments else &plain;
            var pieces: runs.Pieces = .init(segments);
            while (pieces.next()) |piece| {
                // Unwrapped, a piece is one row whatever is in it, so one
                // above the window is passed without being read.
                if (p.wrap == .none and produced < p.scroll) {
                    produced += 1;
                    continue;
                }
                var it: runs.Scrolled = .init(segments, piece, p.scroll_columns, win.cols(), p.wrap, measure);
                var place = it.left.piece.place;
                while (it.next()) |r| {
                    if (produced < p.scroll) {
                        produced += 1;
                        continue;
                    }
                    produced += 1;
                    const taken = @min(r.columns, win.cols());
                    const at = layout.offset(win.cols(), taken, p.where);
                    for (0..r.blanks) |blank| try win.write(@intCast(at + blank), row, " ", it.left.style, .none);
                    try runs.draw(segments, &place, r.start, r.end, win, at + r.blanks, row);
                    row += 1;
                    if (row >= win.rows()) return;
                }
            }
        }
    }
};

/// The rows one text breaks into, one at a time, as ranges of it.
pub const RowIterator = struct {
    /// Private: the base's rows over the text.
    own_rows: visor.RowsOf(visor.TextClusters),

    /// Break `text` into rows `cols` wide, the way `Paragraph.draw` does.
    pub fn init(text: []const u8, cols: u16, mode: visor.Wrap, measure: visor.Measure) RowIterator {
        return .{ .own_rows = .init(.init(text), 0, cols, mode, measure) };
    }

    /// The next row, as a range of the whole text, or null after the last.
    pub fn next(it: *RowIterator) ?visor.Row {
        return it.own_rows.next();
    }
};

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

test "a paragraph scrolled sideways keeps under each other what stood so" {
    const lines = [_]Line{
        .{ .text = "\u{4e2d}a\u{6587}b" },
        .{ .segments = &.{ .{ .text = "a\u{4e2d}", .style = .{ .bg = .ansi(.red) } }, .{ .text = "b\u{6587}" } } },
        .{ .text = "abcdef" },
    };
    for ([_]visor.Measure{ .unicode, .wcwidth }) |measure| {
        var whole: Harness = try .initMeasured(testing.allocator, 8, 3, measure);
        defer whole.deinit();
        try (Paragraph{ .lines = &lines }).draw(whole.window());
        _ = try whole.frame();
        for (0..8) |n| {
            var h: Harness = try .initMeasured(testing.allocator, 8, 3, measure);
            defer h.deinit();
            try (Paragraph{ .lines = &lines, .scroll_columns = @intCast(n) }).draw(h.window());
            _ = try h.frame();
            for (0..3) |row| for (0..8 - n) |col| {
                const was = whole.term.screen().readCell(@intCast(col + n), @intCast(row)).?;
                const now = h.term.screen().readCell(@intCast(col), @intCast(row)).?;
                try expect.equal(was.style.bg, now.style.bg);
                // The second half of a wide character has its first beside it
                // or is blank.
                if (col == 0 and was.isTail()) {
                    try testing.expectEqualStrings(" ", h.term.screen().textAt(0, @intCast(row)));
                    continue;
                }
                try expect.equal(was.isTail(), now.isTail());
                try testing.expectEqualStrings(
                    whole.term.screen().textAt(@intCast(col + n), @intCast(row)),
                    h.term.screen().textAt(@intCast(col), @intCast(row)),
                );
            };
        }
    }
}

test "the blank of a wide character scrolled away in part is counted and aligned with its row" {
    var h: Harness = try .init(testing.allocator, 4, 2);
    defer h.deinit();
    const p: Paragraph = .{ .lines = &.{ .{ .text = "\u{4e2d}x" }, .{ .text = "abx" } }, .where = .right, .scroll_columns = 1 };
    try p.draw(h.window());
    try h.expectFrame("   x\n  bx\n");

    const wrapped: Paragraph = .{ .lines = &.{.{ .text = "\u{4e2d}abcdef" }}, .wrap = .grapheme, .scroll_columns = 1 };
    try expect.equal(@as(usize, 2), wrapped.rowCount(4, .unicode));
    h.screen.clear();
    try wrapped.draw(h.window());
    try h.expectFrame(" abc\ndef\n");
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

test "horizontal scrolling blanks what is left of a wide cluster crossing the u16 edge" {
    const text = corpus.repeat("a", std.math.maxInt(u16) - 1) ++ "一x";
    const segments = [_]visor.Window.Segment{.{ .text = text }};
    var pieces: runs.Pieces = .init(&segments);
    const left = runs.skip(&segments, pieces.next().?, std.math.maxInt(u16), .unicode);
    try testing.expectEqualStrings("x", text[left.piece.start..left.piece.end]);
    try expect.equal(@as(u16, 1), left.blanks);
    var h = try Harness.init(testing.allocator, 2, 1);
    defer h.deinit();
    const paragraph: Paragraph = .{ .lines = &.{.{ .text = text }}, .scroll_columns = std.math.maxInt(u16) };
    try paragraph.draw(h.window());
    try h.expectFrame(" x\n");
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

/// `the quick brown fox` with `quick brown` in red, `ick` of it linked.
fn mixed(link: visor.Link) [4]visor.Window.Segment {
    const red: Style = .{ .fg = .ansi(.red) };
    return .{
        .{ .text = "the " },
        .{ .text = "qu", .style = red },
        .{ .text = "ick", .style = red, .link = link },
        .{ .text = " brown fox", .style = .{ .bold = true } },
    };
}

test "a line of runs wraps as the text they make, each run in its own style and link" {
    var h: Harness = try .init(testing.allocator, 9, 3);
    defer h.deinit();
    const link = try h.screen.link("https://ziglang.org", "");
    const segments = mixed(link);
    const p: Paragraph = .{ .lines = &.{ .{ .segments = &segments }, .{ .text = "end" } }, .wrap = .word };
    try expect.equal(@as(usize, 3), p.rowCount(9, .unicode));
    try p.draw(h.window());
    try h.expectFrame(
        \\the quick
        \\brown fox
        \\end
        \\
    );
    try expect.equal(visor.Color.default, h.styleAt(0, 0).fg);
    try expect.equal(visor.Color.ansi(.red), h.styleAt(4, 0).fg);
    try expect.equal(visor.Color.ansi(.red), h.styleAt(8, 0).fg);
    try testing.expect(h.styleAt(0, 1).bold);
    try testing.expect(h.term.screen().readCell(5, 0).?.link == .none);
    try testing.expect(h.term.screen().readCell(6, 0).?.link != .none);
}

test "a line of runs is scrolled, aligned and skipped as its text is" {
    const whole = "the quick brown fox";
    const segments = mixed(.none);
    for ([_]visor.Wrap{ .none, .grapheme, .word }) |wrap| for ([_]Align{ .left, .center, .right }) |where| {
        for (0..4) |scroll| for (0..6) |columns| {
            var one: Harness = try .init(testing.allocator, 7, 2);
            defer one.deinit();
            var many: Harness = try .init(testing.allocator, 7, 2);
            defer many.deinit();
            var p: Paragraph = .{ .lines = &.{.{ .text = whole }}, .wrap = wrap, .where = where, .scroll = scroll, .scroll_columns = @intCast(columns) };
            const rows = p.rowCount(7, .unicode);
            try p.draw(one.window());
            p.lines = &.{.{ .segments = &segments }};
            try expect.equal(rows, p.rowCount(7, .unicode));
            try p.draw(many.window());
            try testing.expectEqualStrings(try one.frame(), try many.frame());
        };
    };
}

test "runs above an unwrapped window are passed without being read" {
    const above = corpus.repeat(corpus.repeat("a", 100) ++ "\n", 100);
    const p: Paragraph = .{ .lines = &.{.{ .segments = &.{ .{ .text = above }, .{ .text = above }, .{ .text = "b" } } }}, .scroll = 200 };
    var h: Harness = try .init(testing.allocator, 4, 1);
    defer h.deinit();
    const before = text_access.reads();
    try expect.equal(@as(usize, 201), p.rowCount(4, .unicode));
    try p.draw(h.window());
    try testing.expect(text_access.since(before).steps < 10);
    try h.expectFrame("b\n");
}
