//! Rows in columns, with a header and a selection.
//!
//! The column widths are the layout solver's constraints, so a table is a
//! horizontal split repeated down the window and nothing else: `fixed` for a
//! date, `fill` for a name, `max` for a number that is usually short.

const std = @import("std");
const selection = @import("selection.zig");
const visor = @import("base.zig");

const layout = @import("layout.zig");
const runs = @import("runs.zig");
const Align = layout.Align;
const Constraint = layout.Constraint;
const Style = visor.Style;

/// One row of a table: one string a column, or one line of runs a column.
/// Named `Table.Row` outside this file.
const TableRow = struct {
    /// The cells, left to right. A row with fewer than the table has
    /// columns leaves the rest blank. Ignored when `segments` has any.
    cells: []const []const u8 = &.{},
    /// The cells as runs in styles and links of their own, one slice a
    /// column, in place of `cells`. The style of a selected row, column or
    /// cell is drawn over the runs' own.
    segments: []const []const visor.Window.Segment = &.{},
    /// The style `cells` draw in.
    style: Style = .{},

    /// The runs of the cell in column `i`, through `one` for a plain string,
    /// or null past the row's last.
    fn cell(r: *const TableRow, i: usize, one: *[1]visor.Window.Segment, style: Style) ?[]const visor.Window.Segment {
        if (r.segments.len != 0) return if (i < r.segments.len) r.segments[i] else null;
        if (i >= r.cells.len) return null;
        one[0] = .{ .text = r.cells[i], .style = style };
        return one;
    }
};

/// The most columns a table can have.
///
/// The column rectangles are worked out on the stack once a frame, so the
/// number has to be fixed somewhere; sixty-four columns is four times what
/// fits across the widest terminal anyone uses.
pub const max_columns = 64;

/// Rows in columns, with a header and a selection.
pub const Table = struct {
    /// One row: a string or a line of runs a column.
    pub const Row = TableRow;

    /// The rows, in order.
    rows: []const Row,
    /// How wide each column is. One constraint a column.
    widths: []const Constraint,
    /// A row above the others that does not scroll.
    header: ?Row = null,
    /// The style the header draws in.
    header_style: Style = .{ .bold = true },
    /// A row on the window's last, under the others, that does not scroll:
    /// a total. A window with one row has none left for it beside a header.
    footer: ?Row = null,
    /// The style the footer draws in.
    footer_style: Style = .{ .bold = true },
    /// The style every row is blanked to first.
    style: Style = .{},
    /// The style the selected row draws in.
    selected_style: Style = .{ .reverse = true },
    /// The style the selected column draws in, down every row that is not
    /// selected, or null to leave it as it is. The header and the footer keep
    /// their own.
    column_style: ?Style = null,
    /// The style the cell in the selected row and the selected column draws
    /// in, or null for the row's.
    cell_style: ?Style = null,
    /// Rows kept in view on both sides of the selected one, where there are any
    /// and the window has the room.
    margin: u16 = 0,
    /// Drawn before the selected row.
    marker: []const u8 = "",
    /// The style the marker draws in, and the blank before every other row,
    /// or null for the row's own: the selected style beside the selected
    /// row and the table's style beside the rest.
    marker_style: ?Style = null,
    /// Cells left empty between two columns.
    column_spacing: u16 = 1,
    /// Where the text sits in each column that `aligns` says nothing of.
    where: Align = .left,
    /// Where the text sits column by column, from the first: a number to the
    /// right of its column and a name to the left. The header and the footer
    /// follow it.
    aligns: []const Align = &.{},

    /// What a table remembers between frames.
    pub const State = struct {
        /// Which row is selected, or none.
        selected: ?usize = null,
        /// The first row drawn under the header.
        offset: usize = 0,
        /// Which column is selected, or none. `Table.column_style` and
        /// `Table.cell_style` say how it shows.
        column: ?usize = null,

        /// Selects a row, or nothing.
        pub fn select(s: *State, which: ?usize) void {
            s.selected = which;
            if (which == null) s.offset = 0;
        }

        /// The row after this one, stopping at the last.
        pub fn next(s: *State, count: usize) void {
            s.select(selection.move(.next, s.selected, count));
        }

        /// The row before this one, stopping at the first.
        pub fn previous(s: *State, count: usize) void {
            s.select(selection.move(.previous, s.selected, count));
        }

        /// The column after this one, of `count`, stopping at the last.
        pub fn nextColumn(s: *State, count: usize) void {
            s.column = selection.move(.next, s.column, count);
        }

        /// The column before this one, stopping at the first.
        pub fn previousColumn(s: *State, count: usize) void {
            s.column = selection.move(.previous, s.column, count);
        }
    };

    /// Which rows a window so many rows tall shows under the header.
    pub const Visible = struct {
        /// The first row shown.
        first: usize,
        /// How many are shown.
        count: usize,
        /// How many are not: what a head saying "N more" counts.
        hidden: usize,
    };

    /// The rows a window `height` rows tall shows between its header and its
    /// footer, the offset moved as `draw` moves it to keep the selection on screen. A
    /// program asks before it draws, to say how many more there are.
    pub fn visible(t: Table, height: u16, state: *State) Visible {
        const room = height -| @intFromBool(t.header != null) -| @intFromBool(t.footer != null);
        // One past the last is where the last is, as a table that lost rows.
        const selected = if (state.selected) |at| @min(at, t.rows.len -| 1) else null;
        state.offset = selection.scroll(selection.OneRow{}, t.rows.len, state.offset, selected, room, t.margin);
        const count = @min(t.rows.len -| state.offset, room);
        return .{ .first = state.offset, .count = count, .hidden = t.rows.len - count };
    }

    /// Draws the header, the footer and as many rows as are left, moving the
    /// offset when the selection would otherwise be off screen.
    pub fn draw(t: Table, win: visor.Window, state: *State) visor.DrawError!void {
        if (win.rect().isEmpty() or t.widths.len == 0) return;

        const marker_width = win.width(t.marker);
        const body = win.child(.{ .col = marker_width, .cols = win.cols() -| marker_width });

        var columns: [max_columns]visor.Rect = undefined;
        const n = @min(t.widths.len, max_columns);
        const cells = (layout.Layout{
            .direction = .horizontal,
            .constraints = t.widths[0..n],
            .spacing = t.column_spacing,
        }).split(.fromSize(body.size()), columns[0..n]);

        var row: u16 = 0;
        if (t.header) |h| {
            try win.fill(.{ .col = 0, .row = 0, .cols = win.cols(), .rows = 1 }, .blank(t.header_style));
            try t.drawRow(body, cells, 0, h, .{ .plain = t.header_style });
            row = 1;
        }
        if (t.footer) |f| if (win.rows() > row) {
            const last = win.rows() - 1;
            try win.fill(.{ .col = 0, .row = last, .cols = win.cols(), .rows = 1 }, .blank(t.footer_style));
            try t.drawRow(body, cells, last, f, .{ .plain = t.footer_style });
        };

        const shown = t.visible(win.rows(), state);
        for (shown.first..shown.first + shown.count) |which| {
            const chosen = state.selected == which;
            const style = if (chosen) t.selected_style else t.rows[which].style;
            try win.fill(
                .{ .col = 0, .row = row, .cols = win.cols(), .rows = 1 },
                .blank(if (chosen) style else t.style),
            );
            if (marker_width != 0) {
                const mark_style = t.marker_style orelse if (chosen) style else t.style;
                if (chosen) {
                    _ = try win.printSegment(
                        .{ .text = t.marker, .style = mark_style },
                        .{ .col = 0, .row = row, .wrap = .none },
                    );
                } else if (t.marker_style) |blank| {
                    try win.fill(.{ .col = 0, .row = row, .cols = marker_width, .rows = 1 }, .blank(blank));
                }
            }
            try t.drawRow(body, cells, row, t.rows[which], .{
                .plain = style,
                .over = if (chosen) style else null,
                .column = state.column,
                .column_over = if (chosen) t.cell_style else t.column_style,
            });
            row += 1;
        }
    }

    /// The styles one row's cells draw in.
    const Look = struct {
        /// What a plain string draws in.
        plain: Style,
        /// What every cell draws in whatever its runs say, or null.
        over: ?Style = null,
        /// The selected column.
        column: ?usize = null,
        /// What the cell in it draws in, or null for what the others do.
        column_over: ?Style = null,
    };

    /// One row's cells, each in its own column.
    fn drawRow(
        t: Table,
        body: visor.Window,
        cells: []const visor.Rect,
        row: u16,
        r: Row,
        look: Look,
    ) visor.DrawError!void {
        for (cells, 0..) |rect, i| {
            if (rect.cols == 0) continue;
            const over = if (look.column == i) look.column_over else null;
            if (over) |ground| try body.fill(.{ .col = rect.col, .row = row, .cols = rect.cols, .rows = 1 }, .blank(ground));
            var one: [1]visor.Window.Segment = undefined;
            const segments = r.cell(i, &one, look.plain) orelse continue;
            // Its own window, so text longer than the column is cut by the
            // clip rather than written over the next column.
            const cell = body.child(.{
                .col = rect.col,
                .row = row,
                .cols = rect.cols,
                .rows = 1,
            });
            const taken = runs.widthWithin(segments, rect.cols, body.screen().measure);
            const where = if (i < t.aligns.len) t.aligns[i] else t.where;
            _ = try runs.drawAcross(segments, cell, layout.offset(rect.cols, taken, where), 0, over orelse look.over);
        }
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;
const corpus = @import("shakedown").corpus;
const Harness = @import("../testing/widget_harness.zig").Harness;
const text_access = @import("../testing/widget_harness.zig").text_access;

const rows = [_]Table.Row{
    .{ .cells = &.{ "one", "1" } },
    .{ .cells = &.{ "two", "22" } },
    .{ .cells = &.{ "three", "333" } },
};

test "a table draws its header and its rows in their columns" {
    var h: Harness = try .init(testing.allocator, 12, 4);
    defer h.deinit();
    var state: Table.State = .{};
    try (Table{
        .rows = &rows,
        .widths = &.{ .{ .fill = 1 }, .{ .fixed = 3 } },
        .header = .{ .cells = &.{ "name", "n" } },
    }).draw(h.window(), &state);
    try h.expectFrame(
        \\name     n
        \\one      1
        \\two      22
        \\three    333
        \\
    );
}

test "a column too narrow for its text cuts it rather than spilling" {
    var h: Harness = try .init(testing.allocator, 9, 2);
    defer h.deinit();
    var state: Table.State = .{};
    try (Table{
        .rows = &.{.{ .cells = &.{ "abcdefgh", "xy" } }},
        .widths = &.{ .{ .fixed = 4 }, .{ .fixed = 2 } },
    }).draw(h.window(), &state);
    try h.expectFrame(
        \\abcd xy
        \\
        \\
    );
}

test "a cell is read as far as its column's edge, however long its text is" {
    for ([_]Align{ .left, .center, .right }) |where| {
        var reads: [2]text_access.Reads = undefined;
        for ([_][]const u8{ corpus.repeat("\u{e9}", 12), corpus.repeat("\u{e9}", 4096) }, &reads) |text, *read| {
            var h: Harness = try .init(testing.allocator, 10, 1);
            defer h.deinit();
            var state: Table.State = .{};
            const before = text_access.reads();
            try (Table{
                .rows = &.{.{ .cells = &.{text} }},
                .widths = &.{.{ .fixed = 10 }},
                .where = where,
            }).draw(h.window(), &state);
            read.* = text_access.since(before);
            try h.expectFrame(corpus.repeat("\u{e9}", 10) ++ "\n");
        }
        try expect.equal(reads[0], reads[1]);
    }
}

test "the selection scrolls under a header that does not move" {
    var h: Harness = try .init(testing.allocator, 12, 3);
    defer h.deinit();
    var state: Table.State = .{ .selected = 2 };
    try (Table{
        .rows = &rows,
        .widths = &.{ .{ .fill = 1 }, .{ .fixed = 3 } },
        .header = .{ .cells = &.{ "name", "n" } },
        .marker = "> ",
        .selected_style = .{ .bold = true },
    }).draw(h.window(), &state);
    try expect.equal(@as(usize, 1), state.offset);
    try h.expectFrame(
        \\  name   n
        \\  two    22
        \\> three  333
        \\
    );
}

test "the columns are aligned where the table says" {
    var h: Harness = try .init(testing.allocator, 11, 1);
    defer h.deinit();
    var state: Table.State = .{};
    try (Table{
        .rows = &.{.{ .cells = &.{ "ab", "cd" } }},
        .widths = &.{ .{ .fixed = 5 }, .{ .fixed = 5 } },
        .where = .right,
    }).draw(h.window(), &state);
    try h.expectFrame(
        \\   ab    cd
        \\
    );
}

test "whatever the window, the selected row is under the header and on screen" {
    const many = [_]Table.Row{
        .{ .cells = &.{"0"} }, .{ .cells = &.{"1"} }, .{ .cells = &.{"2"} },
        .{ .cells = &.{"3"} }, .{ .cells = &.{"4"} }, .{ .cells = &.{"5"} },
    };
    const t: Table = .{
        .rows = &many,
        .widths = &.{.{ .fill = 1 }},
        .header = .{ .cells = &.{"n"} },
    };
    var window_rows: u16 = 2;
    while (window_rows <= many.len + 2) : (window_rows += 1) {
        var state: Table.State = .{};
        for (0..many.len) |chosen| {
            var h: Harness = try .init(testing.allocator, 4, window_rows);
            defer h.deinit();
            state.select(chosen);
            try t.draw(h.window(), &state);
            _ = try h.frame();

            // The header keeps its row whatever the selection is.
            try testing.expectEqualStrings("n", h.term.screen().textAt(0, 0));
            try testing.expect(chosen >= state.offset);
            try testing.expect(chosen < state.offset + window_rows - 1);
            const row: u16 = @intCast(chosen - state.offset + 1);
            try testing.expectEqualStrings(
                many[chosen].cells[0],
                h.term.screen().textAt(0, row),
            );
        }
    }
}

test "a column's text is measured the way the screen measures" {
    var h: Harness = try .initMeasured(testing.allocator, 4, 1, .wcwidth);
    defer h.deinit();
    var state: Table.State = .{};
    try (Table{
        .rows = &.{.{ .cells = &.{sign ++ "x"} }},
        .widths = &.{.{ .fixed = 4 }},
        .where = .right,
    }).draw(h.window(), &state);
    _ = try h.frame();
    // Two columns measured by codepoint, so two to the left of it.
    try testing.expectEqualStrings(sign, h.term.screen().textAt(2, 0));
}

const sign = "\u{26a0}\u{fe0f}";

test "what is shown under the header and how many are not, for a head that says so" {
    var many: [12]Table.Row = undefined;
    for (&many) |*r| r.* = .{ .cells = &.{"x"} };
    const t: Table = .{ .rows = &many, .widths = &.{.{ .fill = 1 }}, .header = .{ .cells = &.{"n"} } };
    // Six rows of window: the header and five rows, the selection at the
    // bottom once it passes them.
    var state: Table.State = .{ .selected = 9 };
    try expect.equal(Table.Visible{ .first = 5, .count = 5, .hidden = 7 }, t.visible(6, &state));
    var fresh: Table.State = .{ .selected = 2 };
    try expect.equal(Table.Visible{ .first = 0, .count = 5, .hidden = 7 }, t.visible(6, &fresh));
    // Without a header every row of the window is a row of the table.
    const bare: Table = .{ .rows = &many, .widths = &.{.{ .fill = 1 }} };
    var top: Table.State = .{};
    try expect.equal(Table.Visible{ .first = 0, .count = 6, .hidden = 6 }, bare.visible(6, &top));
    // A window with room for the header alone shows no rows.
    var none: Table.State = .{};
    try expect.equal(Table.Visible{ .first = 0, .count = 0, .hidden = 12 }, t.visible(1, &none));
    var empty: Table.State = .{};
    try expect.equal(Table.Visible{ .first = 0, .count = 0, .hidden = 0 }, (Table{ .rows = &.{}, .widths = &.{.{ .fill = 1 }} }).visible(5, &empty));
}

test "what visible says is what draw draws" {
    var many: [9]Table.Row = undefined;
    const names = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8" };
    var cells: [names.len][1][]const u8 = undefined;
    for (&many, &cells, names) |*r, *c, name| {
        c.* = .{name};
        r.* = .{ .cells = c };
    }
    const t: Table = .{ .rows = &many, .widths = &.{.{ .fill = 1 }}, .header = .{ .cells = &.{"n"} } };
    var window_rows: u16 = 1;
    while (window_rows <= many.len + 2) : (window_rows += 1) {
        for (0..many.len) |chosen| {
            var asked: Table.State = .{ .selected = chosen };
            const shown = t.visible(window_rows, &asked);
            var h: Harness = try .init(testing.allocator, 3, window_rows);
            defer h.deinit();
            var drawn: Table.State = .{ .selected = chosen };
            try t.draw(h.window(), &drawn);
            _ = try h.frame();
            try expect.equal(asked, drawn);
            for (0..shown.count) |k| {
                try testing.expectEqualStrings(names[shown.first + k], h.term.screen().textAt(0, @intCast(k + 1)));
            }
            // And nothing under the last of them.
            if (shown.count + 1 < window_rows) {
                try testing.expectEqualStrings(" ", h.term.screen().textAt(0, @intCast(shown.count + 1)));
            }
        }
    }
}

test "a table drawn by hand at worked-out columns and the same table drawn by Table are the same cells" {
    // The shape a program hand-rolls: a bold header, a marker in its own
    // style and a blank in that style beside the other rows, the chosen row
    // reversed, and a size in a column after the names.
    const hot: Style = .{ .fg = .ansi(.yellow), .bold = true };
    const head: Style = .{ .bold = true };
    const chosen_style: Style = .{ .reverse = true };
    const cols: u16 = 14;
    const names = [_][]const u8{ "alpha", "beta", "gamma" };
    const sizes = [_][]const u8{ "12k", "3.4M", "7" };
    const sel: usize = 1;
    // The marker takes two columns; the name fills what the size's five
    // and one of spacing leave.
    const name_cols: u16 = cols - 2 - 1 - 5;

    var by_hand: Harness = try .init(testing.allocator, cols, names.len + 1);
    defer by_hand.deinit();
    const w = by_hand.window();
    try w.fill(.{ .row = 0, .cols = cols, .rows = 1 }, .blank(head));
    _ = try w.printSegment(.{ .text = "name", .style = head }, .{ .col = 2, .wrap = .none });
    _ = try w.printSegment(.{ .text = "size", .style = head }, .{ .col = 2 + name_cols + 1, .wrap = .none });
    for (names, sizes, 0..) |name, size, i| {
        const row: u16 = @intCast(i + 1);
        const on = i == sel;
        const style: Style = if (on) chosen_style else .{};
        try w.fill(.{ .row = row, .cols = cols, .rows = 1 }, .blank(style));
        if (on) {
            _ = try w.printSegment(.{ .text = "\u{25b8} ", .style = hot }, .{ .row = row, .wrap = .none });
        } else {
            try w.fill(.{ .row = row, .cols = 2, .rows = 1 }, .blank(hot));
        }
        _ = try w.printSegment(.{ .text = name, .style = style }, .{ .col = 2, .row = row, .wrap = .none });
        _ = try w.printSegment(.{ .text = size, .style = style }, .{ .col = 2 + name_cols + 1, .row = row, .wrap = .none });
    }

    var by_table: Harness = try .init(testing.allocator, cols, names.len + 1);
    defer by_table.deinit();
    var rows_buf: [names.len]Table.Row = undefined;
    var cells: [names.len][2][]const u8 = undefined;
    for (names, sizes, 0..) |name, size, i| {
        cells[i] = .{ name, size };
        rows_buf[i] = .{ .cells = &cells[i] };
    }
    var state: Table.State = .{ .selected = sel };
    try (Table{
        .rows = &rows_buf,
        .widths = &.{ .{ .fixed = name_cols }, .{ .fixed = 5 } },
        .header = .{ .cells = &.{ "name", "size" } },
        .header_style = head,
        .selected_style = chosen_style,
        .marker = "\u{25b8} ",
        .marker_style = hot,
    }).draw(by_table.window(), &state);
    _ = try by_hand.frame();
    _ = try by_table.frame();
    try visor.expectScreensEqual(&by_hand.screen, &by_table.screen);
}

test "navigation and scrolling clamp state at the usize edge" {
    var state: Table.State = .{ .selected = std.math.maxInt(usize), .offset = std.math.maxInt(usize) };
    const table: Table = .{ .rows = &.{}, .widths = &.{} };
    _ = table.visible(2, &state);
    try expect.equal(@as(usize, 0), state.offset);
    state.next(3);
    try expect.equal(@as(?usize, 2), state.selected);
}

test "previous navigation clamps a table selection after its rows shrink" {
    for ([_]?usize{ null, 0, 1, 2, 3, std.math.maxInt(usize) }) |selected| {
        var state: Table.State = .{ .selected = selected, .offset = 7 };
        state.previous(3);
        const expected: usize = if (selected) |i| @min(i -| 1, 2) else 2;
        try expect.equal(@as(?usize, expected), state.selected);
        state.previous(0);
        try expect.equal(@as(?usize, null), state.selected);
        try expect.equal(@as(usize, 0), state.offset);
    }
}

test "a table with no body viewport still returns a bounded visible range" {
    for ([_]u16{ 0, 1 }) |height| {
        var state: Table.State = .{ .offset = std.math.maxInt(usize) };
        const table: Table = .{ .rows = &rows, .widths = &.{.{ .fill = 1 }}, .header = rows[0] };
        const shown = table.visible(height, &state);
        try testing.expect(shown.first <= rows.len);
        try expect.equal(@as(usize, 0), shown.count);
        try expect.equal(rows.len, shown.hidden);
        const empty: Table = .{ .rows = &.{}, .widths = table.widths, .header = table.header };
        try expect.equal(@as(usize, 0), empty.visible(height, &state).first);
        try expect.equal(@as(usize, 0), state.offset);
    }
}

/// A name and a count, the count in red with a link on its unit.
fn counted(link: visor.Link) [2][2]visor.Window.Segment {
    return .{
        .{ .{ .text = "cp", .style = .{ .bold = true } }, .{ .text = "u" } },
        .{ .{ .text = "12", .style = .{ .fg = .ansi(.red) } }, .{ .text = "ms", .link = link } },
    };
}

test "a row of runs draws each in its own style and link, cut at its column" {
    var h: Harness = try .init(testing.allocator, 9, 3);
    defer h.deinit();
    const cells = counted(try h.screen.link("https://ziglang.org", ""));
    var state: Table.State = .{ .selected = 1 };
    try (Table{
        .rows = &.{
            .{ .segments = &.{ &cells[0], &cells[1] } },
            .{ .segments = &.{ &cells[0], &cells[1] } },
            .{ .segments = &.{&cells[0]} },
        },
        .widths = &.{ .{ .fixed = 5 }, .{ .fixed = 3 } },
    }).draw(h.window(), &state);
    try h.expectFrame(
        \\cpu   12m
        \\cpu   12m
        \\cpu
        \\
    );
    try testing.expect(h.styleAt(0, 0).bold);
    try testing.expect(!h.styleAt(2, 0).bold);
    try expect.equal(visor.Color.ansi(.red), h.styleAt(6, 0).fg);
    try testing.expect(h.term.screen().readCell(8, 0).?.link != .none);
    // The selected row is drawn in its style over the runs' own, and keeps
    // their links.
    try expect.equal(Style{ .reverse = true }, h.styleAt(0, 1));
    try expect.equal(Style{ .reverse = true }, h.styleAt(6, 1));
    try testing.expect(h.term.screen().readCell(8, 1).?.link != .none);
}

test "a footer keeps the last row, and each column its own alignment" {
    var h: Harness = try .init(testing.allocator, 10, 4);
    defer h.deinit();
    var state: Table.State = .{ .selected = 2 };
    const t: Table = .{
        .rows = &rows,
        .widths = &.{ .{ .fixed = 5 }, .{ .fixed = 4 } },
        .header = .{ .cells = &.{ "name", "n" } },
        .footer = .{ .cells = &.{ "all", "356" } },
        .aligns = &.{ .left, .right },
    };
    try t.draw(h.window(), &state);
    try h.expectFrame(
        \\name     n
        \\two     22
        \\three  333
        \\all    356
        \\
    );
    try testing.expect(h.styleAt(9, 3).bold);
    try expect.equal(Table.Visible{ .first = 1, .count = 2, .hidden = 1 }, t.visible(4, &state));

    // No room for both: the header stays.
    var one: Harness = try .init(testing.allocator, 10, 1);
    defer one.deinit();
    try t.draw(one.window(), &state);
    try one.expectFrame("name     n\n");
}

test "a selected column shows down the rows, and the cell where it meets the selected row" {
    var h: Harness = try .init(testing.allocator, 9, 4);
    defer h.deinit();
    const column: Style = .{ .bg = .ansi(.blue) };
    const cell: Style = .{ .bg = .ansi(.green) };
    var state: Table.State = .{ .selected = 1 };
    state.nextColumn(2);
    state.nextColumn(2);
    state.nextColumn(2);
    try expect.equal(@as(?usize, 1), state.column);
    try (Table{
        .rows = &rows,
        .widths = &.{ .{ .fixed = 5 }, .{ .fixed = 3 } },
        .header = .{ .cells = &.{ "name", "n" } },
        .column_style = column,
        .cell_style = cell,
    }).draw(h.window(), &state);
    _ = try h.frame();
    // The whole column, past its text too, and nothing of the one beside it.
    for ([_]u16{ 6, 8 }) |col| {
        try expect.equal(Style{ .bold = true }, h.styleAt(col, 0));
        try expect.equal(column, h.styleAt(col, 1));
        try expect.equal(cell, h.styleAt(col, 2));
        try expect.equal(column, h.styleAt(col, 3));
    }
    try expect.equal(Style{}, h.styleAt(0, 1));
    try expect.equal(Style{ .reverse = true }, h.styleAt(0, 2));
    state.previousColumn(2);
    state.previousColumn(2);
    try expect.equal(@as(?usize, 0), state.column);
}

test "a table keeps a margin around the selection" {
    var h: Harness = try .init(testing.allocator, 5, 4);
    defer h.deinit();
    const five = [_]Table.Row{ .{ .cells = &.{"a"} }, .{ .cells = &.{"b"} }, .{ .cells = &.{"c"} }, .{ .cells = &.{"d"} }, .{ .cells = &.{"e"} } };
    const table: Table = .{ .rows = &five, .widths = &.{.{ .fill = 1 }}, .header = .{ .cells = &.{"head"} }, .margin = 1 };
    var state: Table.State = .{ .selected = 2 };
    try table.draw(h.window(), &state);
    try h.expectFrame("head\nb\nc\nd\n");
    state.selected = 1;
    try table.draw(h.window(), &state);
    try h.expectFrame("head\na\nb\nc\n");
}
