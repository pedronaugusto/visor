//! A frame around a window: its border, its titles and its padding.
//!
//! `Block` is the widget every other widget is usually drawn inside, so it
//! gives back the window that is left: the caller draws into what `draw`
//! returns and never has to know whether there was a frame around it.

const std = @import("std");
const visor = @import("base.zig");

const layout = @import("layout.zig");
const runs = @import("runs.zig");
const Align = layout.Align;
const Padding = layout.Padding;
const Style = visor.Style;

/// A frame, a title and padding around a window.
pub const Block = struct {
    /// Which sides carry a line.
    borders: visor.Window.Border.Where = .none,
    /// The six glyphs the frame is drawn with.
    glyphs: visor.Window.Border.Glyphs = .single,
    /// The style the frame is drawn in.
    border_style: Style = .{},
    /// Whether the frame joins the lines it is drawn over, as
    /// `Window.Border.join` says: blocks that overlap by a row or a column
    /// share it.
    join: bool = false,
    /// A title on the top row.
    title: ?Title = null,
    /// More titles on the top row. Those of one alignment stand side by side
    /// in order, `title` first, a column between them; where there is no room
    /// for all three alignments, the middle is drawn over the left and the
    /// right over both.
    titles: []const Title = &.{},
    /// A title on the bottom row.
    title_bottom: ?Title = null,
    /// More titles on the bottom row, as `titles` is of the top.
    titles_bottom: []const Title = &.{},
    /// Cells taken off the inside of the frame.
    padding: Padding = .{},
    /// A style every cell inside the frame, the frame included, is blanked
    /// to first. Null leaves what is already there, which is what a block
    /// drawn over a background wants. With `join` the sides that carry a line
    /// are not blanked, or there would be nothing left to join.
    style: ?Style = null,
    /// Corners marked with the frame's corner glyphs and no line between
    /// them: a reticle, or a pair of brackets at opposite corners. They take
    /// no room from the inside, and need a window at least two cells each
    /// way.
    corners: Corners = .{},

    /// Which corners carry a mark.
    pub const Corners = packed struct(u4) {
        top_left: bool = false,
        top_right: bool = false,
        bottom_left: bool = false,
        bottom_right: bool = false,

        /// All four.
        pub const all: Corners = .{ .top_left = true, .top_right = true, .bottom_left = true, .bottom_right = true };
        /// The top-left and the bottom-right: a frame implied, never drawn.
        pub const diagonal: Corners = .{ .top_left = true, .bottom_right = true };
    };

    /// Text on one of the frame's rows.
    pub const Title = struct {
        /// The text, drawn on one row and cut where it does not fit. Ignored
        /// when `segments` has any.
        text: []const u8 = "",
        /// The style `text` is drawn in.
        style: Style = .{},
        /// The title as runs in styles and links of their own, in place of
        /// `text`.
        segments: []const visor.Window.Segment = &.{},
        /// Where along the row it sits.
        where: Align = .left,

        fn widthWithin(t: *const Title, most: u16, measure: visor.Measure) u16 {
            if (t.segments.len != 0) return runs.widthWithin(t.segments, most, measure);
            return visor.widthWithin(t.text, most, measure);
        }

        /// Draws it from `col`, and returns the column after it.
        fn draw(t: *const Title, line: visor.Window, col: u16) visor.DrawError!u16 {
            if (t.segments.len != 0) return runs.drawAcross(t.segments, line, col, 0, null);
            return runs.drawAcross(&.{.{ .text = t.text, .style = t.style }}, line, col, 0, null);
        }
    };

    /// Draws the frame and gives back the window inside it.
    ///
    /// The window that comes back is the inside of the border, less the
    /// padding, and is empty when there is nothing left — so a caller draws
    /// into it without checking, and a block in a window two cells tall
    /// writes its frame and nothing else.
    pub fn draw(b: Block, win: visor.Window) visor.DrawError!visor.Window {
        if (win.rect().isEmpty()) return win;
        if (b.style) |s| try win.fill(b.blanked(win.size()), .blank(s));

        const inner = win.child(.{ .border = .{
            .where = b.borders,
            .glyphs = b.glyphs,
            .style = b.border_style,
            .join = b.join,
        } });

        if (win.cols() >= 2 and win.rows() >= 2) {
            const right = win.cols() - 1;
            const bottom = win.rows() - 1;
            const glyphs = visor.borderGlyphs(b.glyphs, win.screen().measure);
            if (b.corners.top_left) try win.write(0, 0, glyphs.top_left, b.border_style, .none);
            if (b.corners.top_right) try win.write(right, 0, glyphs.top_right, b.border_style, .none);
            if (b.corners.bottom_left) try win.write(0, bottom, glyphs.bottom_left, b.border_style, .none);
            if (b.corners.bottom_right) try win.write(right, bottom, glyphs.bottom_right, b.border_style, .none);
        }

        try b.drawTitles(win, 0, b.title, b.titles);
        try b.drawTitles(win, win.rows() - 1, b.title_bottom, b.titles_bottom);

        return inner.child(.{
            .col = b.padding.left,
            .row = b.padding.top,
            .cols = inner.cols() -| b.padding.left -| b.padding.right,
            .rows = inner.rows() -| b.padding.top -| b.padding.bottom,
        });
    }

    /// The cells `style` blanks: all of them, but for the lines that join what
    /// they are drawn over.
    fn blanked(b: Block, size: visor.Size) visor.Rect {
        // A window of one row or one column joins nothing.
        if (!b.join or size.cols < 2 or size.rows < 2) return .fromSize(size);
        const left: u16 = if (b.borders.left) 1 else 0;
        const right: u16 = if (b.borders.right) 1 else 0;
        const top: u16 = if (b.borders.top) 1 else 0;
        const bottom: u16 = if (b.borders.bottom) 1 else 0;
        return .{ .col = left, .row = top, .cols = size.cols - left - right, .rows = size.rows - top - bottom };
    }

    /// The titles of one row, between the two vertical sides of the frame.
    fn drawTitles(b: Block, win: visor.Window, row: u16, first: ?Title, more: []const Title) visor.DrawError!void {
        if (first == null and more.len == 0) return;
        const left: u16 = if (b.borders.left) 1 else 0;
        const right: u16 = if (b.borders.right) 1 else 0;
        const room = win.cols() -| left -| right;
        if (room == 0) return;
        const line = win.child(.{ .col = left, .row = row, .cols = room, .rows = 1 });
        const measure = win.screen().measure;
        const alone: []const Title = if (first) |*t| t[0..1] else &.{};
        for ([_]Align{ .left, .center, .right }) |where| {
            var taken: u16 = 0;
            var some = false;
            for ([_][]const Title{ alone, more }) |titles| for (titles) |*t| {
                if (t.where != where) continue;
                if (some) taken = @min(taken +| 1, room);
                taken += t.widthWithin(room - taken, measure);
                some = true;
            };
            if (!some) continue;
            var col = layout.offset(room, taken, where);
            for ([_][]const Title{ alone, more }) |titles| for (titles) |*t| {
                if (t.where != where) continue;
                col = try t.draw(line, col) +| 1;
            };
        }
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;
const corpus = @import("shakedown").corpus;
const Harness = @import("../testing/widget_harness.zig").Harness;
const text_access = @import("../testing/widget_harness.zig").text_access;

test "a block draws its frame and gives back the inside" {
    var h: Harness = try .init(testing.allocator, 10, 4);
    defer h.deinit();

    const inner = try (Block{ .borders = .all }).draw(h.window());
    try expect.equal(@as(u16, 8), inner.cols());
    try expect.equal(@as(u16, 2), inner.rows());
    _ = try inner.printSegment(.{ .text = "hello" }, .{});

    try h.expectFrame(
        \\┌────────┐
        \\│hello   │
        \\│        │
        \\└────────┘
        \\
    );
}

test "a title sits where it is told between the frame's sides" {
    var h: Harness = try .init(testing.allocator, 12, 3);
    defer h.deinit();
    _ = try (Block{
        .borders = .all,
        .glyphs = .rounded,
        .title = .{ .text = "one", .where = .center },
        .title_bottom = .{ .text = "two", .where = .right },
    }).draw(h.window());
    try h.expectFrame(
        \\╭───one────╮
        \\│          │
        \\╰───────two╯
        \\
    );
}

test "long block titles stay between the frame sides" {
    for ([_]Align{ .left, .center, .right }) |where| {
        var h: Harness = try .init(testing.allocator, 5, 3);
        defer h.deinit();
        _ = try (Block{
            .borders = .all,
            .title = .{ .text = "abcdef", .where = where },
            .title_bottom = .{ .text = "界界", .where = where },
        }).draw(h.window());
        try h.expectFrame(
            \\┌abc┐
            \\│   │
            \\└界─┘
            \\
        );
    }
}

test "a title is read as far as the frame's side, however long it is" {
    var reads: [2]text_access.Reads = undefined;
    for ([_][]const u8{ corpus.repeat("\u{e9}", 5), corpus.repeat("\u{e9}", 4096) }, &reads) |text, *read| {
        var h: Harness = try .init(testing.allocator, 5, 2);
        defer h.deinit();
        const before = text_access.reads();
        _ = try (Block{ .borders = .all, .title = .{ .text = text, .where = .center } }).draw(h.window());
        read.* = text_access.since(before);
    }
    try expect.equal(reads[0], reads[1]);
}

test "padding takes cells off the inside and nothing off the frame" {
    var h: Harness = try .init(testing.allocator, 9, 5);
    defer h.deinit();
    const inner = try (Block{ .borders = .all, .padding = .all(1) }).draw(h.window());
    try expect.equal(visor.Rect{ .col = 2, .row = 2, .cols = 5, .rows = 1 }, inner.rect());
    _ = try inner.printSegment(.{ .text = "abcdefgh" }, .{ .wrap = .none });
    try h.expectFrame(
        \\┌───────┐
        \\│       │
        \\│ abcde │
        \\│       │
        \\└───────┘
        \\
    );
}

test "a block with no room left gives back an empty window" {
    var h: Harness = try .init(testing.allocator, 4, 2);
    defer h.deinit();
    const inner = try (Block{ .borders = .all, .padding = .all(2) }).draw(h.window());
    try testing.expect(inner.rect().isEmpty());
    try h.expectFrame(
        \\┌──┐
        \\└──┘
        \\
    );
}

test "a block's own style blanks what was under it" {
    var h: Harness = try .init(testing.allocator, 6, 2);
    defer h.deinit();
    _ = try h.window().printSegment(.{ .text = "xxxxxx" }, .{});
    _ = try (Block{ .style = .{ .bg = .ansi(.blue) } }).draw(h.window());
    try h.expectFrame(
        \\
        \\
        \\
    );
    try expect.equal(visor.Color.ansi(.blue), h.styleAt(0, 0).bg);
}

test "corners mark a frame without drawing it, and take no room from the inside" {
    var h: Harness = try .init(testing.allocator, 8, 4);
    defer h.deinit();
    const inner = try (Block{
        .corners = .diagonal,
        .border_style = .{ .dim = true },
        .padding = .{ .left = 2, .right = 2, .top = 1, .bottom = 1 },
    }).draw(h.window());
    try expect.equal(visor.Rect{ .col = 2, .row = 1, .cols = 4, .rows = 2 }, inner.rect());
    _ = try inner.printSegment(.{ .text = "abcd" }, .{});
    try h.expectFrame(
        \\┌
        \\  abcd
        \\
        \\       ┘
        \\
    );
    try testing.expect(h.styleAt(0, 0).dim);

    h.window().clear();
    _ = try (Block{ .corners = .all, .glyphs = .rounded }).draw(h.window().child(.{ .cols = 3, .rows = 2 }));
    try h.expectFrame(
        \\╭ ╮
        \\╰ ╯
        \\
        \\
        \\
    );
}

test "blocks that overlap share the line between them, and one on another's side is a tee" {
    var h: Harness = try .init(testing.allocator, 9, 5);
    defer h.deinit();
    const block: Block = .{ .borders = .all, .join = true, .glyphs = .rounded };
    const win = h.window();
    _ = try block.draw(win.child(.{ .cols = 5 }));
    _ = try block.draw(win.child(.{ .col = 4, .rows = 3 }));
    _ = try block.draw(win.child(.{ .col = 4, .row = 2 }));
    try h.expectFrame(
        \\╭───┬───╮
        \\│   │   │
        \\│   ├───┤
        \\│   │   │
        \\╰───┴───╯
        \\
    );
    // The same boxes again are the same frame.
    _ = try block.draw(win.child(.{ .cols = 5 }));
    _ = try block.draw(win.child(.{ .col = 4, .rows = 3 }));
    _ = try block.draw(win.child(.{ .col = 4, .row = 2 }));
    try h.expectFrame(
        \\╭───┬───╮
        \\│   │   │
        \\│   ├───┤
        \\│   │   │
        \\╰───┴───╯
        \\
    );
    // And without the option a corner is a corner.
    _ = try (Block{ .borders = .all }).draw(win.child(.{ .col = 4, .rows = 3 }));
    try testing.expectEqualStrings("\u{250c}", h.screen.textAt(4, 0));
}

test "blocks with a style of their own share a line too" {
    var h: Harness = try .init(testing.allocator, 5, 3);
    defer h.deinit();
    const block: Block = .{ .borders = .all, .join = true, .style = .{ .bg = .ansi(.blue) } };
    try h.window().write(1, 1, "x", .{}, .none);
    _ = try block.draw(h.window().child(.{ .cols = 3 }));
    _ = try block.draw(h.window().child(.{ .col = 2 }));
    try h.expectFrame("┌─┬─┐\n│ │ │\n└─┴─┘\n");
    try expect.equal(visor.Color.ansi(.blue), h.styleAt(1, 1).bg);
}

test "a line joins where a block has only some of its sides" {
    var h: Harness = try .init(testing.allocator, 5, 3);
    defer h.deinit();
    _ = try (Block{ .borders = .all }).draw(h.window());
    _ = try (Block{ .borders = .{ .top = true }, .glyphs = .heavy, .join = true }).draw(h.window().child(.{ .row = 1, .rows = 2 }));
    // The line goes to both edges of its window, over the sides it joins.
    try h.expectFrame("┌───┐\n┿━━━┿\n└───┘\n");
    // A window of one row is drawn as it always is.
    h.screen.clear();
    _ = try (Block{ .borders = .all, .join = true }).draw(h.window().child(.{ .rows = 1 }));
    var plain: Harness = try .init(testing.allocator, 5, 3);
    defer plain.deinit();
    _ = try (Block{ .borders = .all }).draw(plain.window().child(.{ .rows = 1 }));
    try visor.expectScreensEqual(&plain.screen, &h.screen);
}

test "borders join in ASCII where that is what they are drawn in" {
    var h: Harness = try .initMeasured(testing.allocator, 5, 3, .{ .method = .unicode, .ambiguous = .wide });
    defer h.deinit();
    _ = try (Block{ .borders = .all, .join = true }).draw(h.window().child(.{ .cols = 3 }));
    _ = try (Block{ .borders = .all, .join = true }).draw(h.window().child(.{ .col = 2 }));
    try h.expectFrame("+-+-+\n| | |\n+-+-+\n");
}

test "several titles stand side by side, and one can be runs" {
    var h: Harness = try .init(testing.allocator, 18, 3);
    defer h.deinit();
    const block: Block = .{
        .borders = .all,
        .title = .{ .text = "a" },
        .titles = &.{
            .{ .text = "x", .where = .right },
            .{ .segments = &.{ .{ .text = "b", .style = .{ .bold = true } }, .{ .text = "c" } }, .text = "unread" },
            .{ .text = "yz", .where = .right },
        },
        .titles_bottom = &.{ .{ .text = "mid", .where = .center }, .{ .text = "dle\nx", .where = .center } },
    };
    _ = try block.draw(h.window());
    // 16 between the sides: `x yz` ends at the last of them, and `mid dle` is
    // measured with what its line break hides.
    try h.expectFrame(
        \\┌a─bc────────x─yz┐
        \\│                │
        \\└────mid─dle─────┘
        \\
    );
    try testing.expect(h.styleAt(3, 0).bold);
    try testing.expect(!h.styleAt(4, 0).bold);
    // What follows one that a line break ends is still beside it.
    h.screen.clear();
    _ = try (Block{ .borders = .all, .titles = &.{ .{ .text = "mid\nx" }, .{ .text = "dle" } } }).draw(h.window());
    try h.expectFrame(
        \\┌mid─dle─────────┐
        \\│                │
        \\└────────────────┘
        \\
    );
    // Cut at the frame, where they do not fit.
    h.screen.clear();
    _ = try block.draw(h.window().child(.{ .cols = 5, .rows = 2 }));
    try h.expectFrame("┌x─y┐\n└mid┘\n\n");
}
