//! The glyphs the widgets draw of their own accord, on a terminal that draws
//! ambiguous characters in one column and on one that draws them in two.

const std = @import("std");
const visor = @import("base.zig");
const widgets = @import("../widgets.zig");
const Harness = @import("../testing/widget_harness.zig").Harness;

const testing = std.testing;
const expect = @import("shakedown").expect;

/// Everything the widgets draw without being given a glyph, a window each.
const draws = [_]struct { name: []const u8, draw: *const fn (visor.Window) visor.DrawError!void }{
    .{ .name = "border", .draw = &border },
    .{ .name = "block", .draw = &block },
    .{ .name = "rules", .draw = &rules },
    .{ .name = "scrollbar", .draw = &scrollbar },
    .{ .name = "gauges", .draw = &gauges },
    .{ .name = "sparkline", .draw = &sparkline },
    .{ .name = "spinner", .draw = &spinner },
    .{ .name = "digits", .draw = &digits },
    .{ .name = "bar charts", .draw = &barCharts },
    .{ .name = "chart", .draw = &chart },
    .{ .name = "marks", .draw = &marks },
    .{ .name = "sextants", .draw = &sextants },
    .{ .name = "tabs", .draw = &tabs },
    .{ .name = "trees", .draw = &trees },
};

fn border(win: visor.Window) visor.DrawError!void {
    for ([_]visor.Window.Border.Glyphs{ .single, .rounded, .double, .heavy }, 0..) |glyphs, i| {
        _ = win.child(.{ .col = @intCast(i * 4), .cols = 3, .border = .{ .where = .all, .glyphs = glyphs } });
    }
}

fn block(win: visor.Window) visor.DrawError!void {
    _ = try (widgets.Block{ .corners = .all, .glyphs = .rounded }).draw(win.child(.{ .cols = 6 }));
    _ = try (widgets.Block{ .borders = .all, .glyphs = .heavy }).draw(win.child(.{ .col = 6 }));
    _ = try (widgets.Block{ .borders = .all, .join = true }).draw(win.child(.{ .col = 8 }));
}

fn rules(win: visor.Window) visor.DrawError!void {
    const across = [_]?[]const u8{ null, widgets.Rule.dashed, widgets.Rule.heavy, widgets.Rule.double };
    for (across, 0..) |glyph, row| {
        try (widgets.Rule{ .glyph = glyph }).draw(win.child(.{ .row = @intCast(row), .cols = 10, .rows = 1 }));
    }
    try (widgets.Rule{ .direction = .vertical }).draw(win.child(.{ .col = 12 }));
}

fn scrollbar(win: visor.Window) visor.DrawError!void {
    try (widgets.Scrollbar{}).draw(win, .{ .content = 12, .viewport = 6, .position = 3 });
}

fn gauges(win: visor.Window) visor.DrawError!void {
    try (widgets.Gauge{ .ratio = 0.27 }).draw(win.child(.{ .rows = 1 }));
    try (widgets.Gauge{ .ratio = 0.36 }).draw(win.child(.{ .row = 1, .rows = 1 }));
    try (widgets.LineGauge{ .ratio = 0.5 }).draw(win.child(.{ .row = 2, .rows = 1 }));
}

fn sparkline(win: visor.Window) visor.DrawError!void {
    try (widgets.Sparkline{ .data = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 } }).draw(win.child(.{ .rows = 1 }));
    try (widgets.Sparkline{ .data = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 }, .mode = .level }).draw(win.child(.{ .row = 2 }));
}

fn spinner(win: visor.Window) visor.DrawError!void {
    for (widgets.Spinner.dots, 0..) |_, step| {
        try (widgets.Spinner{ .step = step }).draw(win.child(.{ .col = @intCast(step) }));
    }
}

fn digits(win: visor.Window) visor.DrawError!void {
    try (widgets.Digits{ .text = "0+1%" }).draw(win);
    try (widgets.Digits{ .text = "2:.4" }).draw(win.child(.{ .row = 3 }));
}

fn barCharts(win: visor.Window) visor.DrawError!void {
    const bars = [_]widgets.Bar{ .{ .value = 3 }, .{ .value = 9 }, .{ .value = 17 } };
    try (widgets.BarChart{ .bars = &bars, .show_values = false }).draw(win.child(.{ .cols = 6 }));
    try (widgets.BarChart{ .bars = &bars, .show_values = false, .direction = .horizontal, .bar_gap = 0 }).draw(win.child(.{ .col = 7 }));
}

fn chart(win: visor.Window) visor.DrawError!void {
    try (widgets.Chart{ .datasets = &.{.{
        .name = "a",
        .points = &.{ .{ 0, 0 }, .{ 0.5, 0.5 } },
        .marker = .block,
    }} }).draw(win);
}

fn marks(win: visor.Window) visor.DrawError!void {
    for ([_]widgets.Marker{ .braille, .sextant, .block, .half_block, .dot, .bar }, 0..) |marker, row| {
        const p = (widgets.Canvas{ .marker = marker }).painter(win.child(.{ .row = @intCast(row), .rows = 1 }));
        try p.line(0, 0, 0.9, 0.9, .{});
        try p.line(0, 0.9, 0.4, 0, .{});
    }
}

fn sextants(win: visor.Window) visor.DrawError!void {
    try (widgets.Sextants{ .pixels = &halves, .width = 6, .height = 3 }).draw(win);
}

/// Three cells of sextants: the left half, the right half and the whole.
const halves = pixels: {
    var out: [6 * 3 * 4]u8 = @splat(0);
    for (0..3) |row| for ([_]usize{ 0, 3, 4, 5 }) |col| {
        for (0..4) |channel| out[(row * 6 + col) * 4 + channel] = 255;
    };
    break :pixels out;
};

fn tabs(win: visor.Window) visor.DrawError!void {
    try (widgets.Tabs{ .titles = &.{ "a", "b", "c" } }).draw(win);
}

fn trees(win: visor.Window) visor.DrawError!void {
    const nodes = [_]widgets.Tree.Node{
        .{ .open = true, .text = "a" },
        .{ .depth = 1, .open = true, .text = "b" },
        .{ .depth = 2, .text = "c" },
        .{ .depth = 1, .open = false, .text = "d" },
        .{ .depth = 2, .text = "e" },
    };
    var lines: widgets.Tree.State = .{};
    try (widgets.Tree{ .nodes = &nodes }).draw(win.child(.{ .cols = 8 }), &lines);
    var rounded: widgets.Tree.State = .{};
    try (widgets.Tree{ .nodes = &nodes, .guides = .rounded, .symbols = .{ .leaf = "" } }).draw(win.child(.{ .col = 8 }), &rounded);
}

test "every widget's default glyphs measure one column, narrow and wide" {
    const size: visor.Size = .{ .cols = 16, .rows = 6 };
    for (draws) |case| {
        errdefer std.debug.print("drawing the {s}\n", .{case.name});
        for ([_]@FieldType(visor.Measure, "method"){ .wcwidth, .unicode }) |method| {
            var narrow: Harness = try .initMeasured(testing.allocator, size.cols, size.rows, .{ .method = method });
            defer narrow.deinit();
            var wide: Harness = try .initMeasured(testing.allocator, size.cols, size.rows, .{ .method = method, .ambiguous = .wide });
            defer wide.deinit();
            for ([_]*Harness{ &narrow, &wide }) |h| {
                try case.draw(h.window());
                _ = try h.frame();
            }

            var drawn: usize = 0;
            for (0..size.rows) |r| for (0..size.cols) |c| {
                const row: u16 = @intCast(r);
                const col: u16 = @intCast(c);
                for ([_]*Harness{ &narrow, &wide }) |h| {
                    const cell = h.screen.readCell(col, row).?;
                    try testing.expect(!cell.isTail());
                    try expect.equal(@as(u4, 1), cell.width());
                }
                // The same cells are drawn in, whichever glyph is in them.
                const blank = std.mem.eql(u8, " ", narrow.screen.textAt(col, row));
                try expect.equal(blank, std.mem.eql(u8, " ", wide.screen.textAt(col, row)));
                drawn += @intFromBool(!blank);
            };
            try testing.expect(drawn != 0);
        }
    }
}

test "a default glyph is ASCII where ambiguous characters are wide, and a given one is drawn as given" {
    var h: Harness = try .initMeasured(testing.allocator, 6, 4, .{ .method = .unicode, .ambiguous = .wide });
    defer h.deinit();
    const inside = h.window().child(.{ .rows = 3, .border = .{ .where = .all, .glyphs = .rounded } });
    try (widgets.Sparkline{ .data = &.{ 0, 1, 4, 8 } }).draw(inside);
    // A black circle, which is ambiguous too.
    try (widgets.Rule{ .glyph = "\u{25cf}" }).draw(h.window().child(.{ .row = 3 }));
    try h.expectFrame("+----+\n| .##|\n+----+\n\u{25cf}\u{25cf}\u{25cf}\n");
}

test "what is made of blocks is made of braille where ambiguous characters are wide" {
    var h: Harness = try .initMeasured(testing.allocator, 4, 2, .{ .method = .unicode, .ambiguous = .wide });
    defer h.deinit();
    try sextants(h.window().child(.{ .rows = 1 }));
    // One point in the bottom half of a cell, and one above it.
    const p = (widgets.Canvas{ .marker = .half_block }).painter(h.window().child(.{ .row = 1, .cols = 1 }));
    try p.point(0, 0, .{});
    try h.expectFrame("\u{2807}\u{2838}\u{283f}\n\u{28e4}\n");
    try p.point(0, 0.9, .{});
    try h.expectFrame("\u{2807}\u{2838}\u{283f}\n\u{28ff}\n");
}
