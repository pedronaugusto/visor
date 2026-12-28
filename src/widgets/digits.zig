//! A number three rows tall, for the one that is read from across the room: a
//! clock, a countdown, a total.
//!
//! The shapes are three pixels by five, two pixels to a cell in half blocks,
//! so a digit is three columns by three rows. Where ambiguous characters are
//! wide a block would take two columns, and the same cells are drawn in
//! braille.

const std = @import("std");
const visor = @import("base.zig");

const layout = @import("layout.zig");
const Style = visor.Style;

/// A number in big digits.
pub const Digits = struct {
    /// What is drawn: the digits, `:`, `.`, `,`, `-`, `+`, `/`, `%` and spaces
    /// big, and anything else as it is on the last row, such as a unit.
    text: []const u8,
    /// The style it draws in.
    style: Style = .{},
    /// Columns between one character and the next.
    gap: u16 = 1,
    /// Where it sits across the window.
    where: layout.Align = .left,

    /// The rows it takes.
    pub const rows = 3;

    /// The columns the text takes, big.
    pub fn width(d: Digits, measure: visor.Measure) u16 {
        var total: u16 = 0;
        var it: visor.Graphemes = .init(d.text);
        while (it.next()) |cluster| {
            if (total != 0) total +|= d.gap;
            total +|= columns(cluster, measure);
        }
        return total;
    }

    /// Draws the text in the window's first three rows, over what was there.
    /// A window too small for all of it has the text on its first row as it is:
    /// a number with a digit missing is another number.
    pub fn draw(d: Digits, win: visor.Window) visor.DrawError!void {
        if (win.rect().isEmpty()) return;
        const measure = win.screen().measure;
        const taken = d.width(measure);
        if (taken > win.cols() or win.rows() < rows) {
            const small = visor.widthWithin(d.text, win.cols(), measure);
            _ = try win.child(.{ .rows = 1 }).printSegment(
                .{ .text = d.text, .style = d.style },
                .{ .col = layout.offset(win.cols(), small, d.where), .wrap = .none },
            );
            return;
        }
        const place = win.child(.{ .col = layout.offset(win.cols(), taken, d.where), .cols = taken, .rows = rows });
        try place.fill(.fromSize(place.size()), .blank(d.style));
        // Both halves of a cell, the upper and the lower.
        const marks: [3][]const u8 = if (visor.drawsBlocks(measure)) .{ "\u{2588}", "\u{2580}", "\u{2584}" } else .{ "\u{28ff}", "\u{281b}", "\u{28e4}" };
        var col: u16 = 0;
        var it: visor.Graphemes = .init(d.text);
        while (it.next()) |cluster| {
            if (col != 0) col +|= d.gap;
            if (shapeOf(cluster)) |shape| {
                for (0..rows) |row| for (0..shape.cols) |x| {
                    const upper = shape.has(x, row * 2);
                    const lower = shape.has(x, row * 2 + 1);
                    if (!upper and !lower) continue;
                    const mark = marks[if (upper and lower) 0 else if (upper) 1 else 2];
                    // safe: a cell of a shape of three by three
                    try place.write(col +| @as(u16, @intCast(x)), @intCast(row), mark, d.style, .none);
                };
            } else {
                try place.write(col, rows - 1, cluster, d.style, .none);
            }
            col +|= columns(cluster, measure);
        }
    }

    /// The columns one character takes.
    fn columns(cluster: []const u8, measure: visor.Measure) u16 {
        return if (shapeOf(cluster)) |shape| shape.cols else visor.graphemeWidth(cluster, measure);
    }
};

/// A character's pixels: rows from the top, the leftmost pixel the highest bit
/// of `cols`.
const Shape = struct {
    cols: u2,
    pixels: [5]u3,

    fn has(s: Shape, x: usize, y: usize) bool {
        if (y >= s.pixels.len) return false;
        // safe: `x` is under `cols`, which is at most three
        const shift: u2 = @intCast(s.cols - 1 - x);
        return (s.pixels[y] >> shift) & 1 != 0;
    }
};

fn shapeOf(cluster: []const u8) ?Shape {
    if (cluster.len != 1) return null;
    return switch (cluster[0]) {
        '0' => .{ .cols = 3, .pixels = .{ 0b111, 0b101, 0b101, 0b101, 0b111 } },
        '1' => .{ .cols = 3, .pixels = .{ 0b010, 0b110, 0b010, 0b010, 0b111 } },
        '2' => .{ .cols = 3, .pixels = .{ 0b111, 0b001, 0b111, 0b100, 0b111 } },
        '3' => .{ .cols = 3, .pixels = .{ 0b111, 0b001, 0b111, 0b001, 0b111 } },
        '4' => .{ .cols = 3, .pixels = .{ 0b101, 0b101, 0b111, 0b001, 0b001 } },
        '5' => .{ .cols = 3, .pixels = .{ 0b111, 0b100, 0b111, 0b001, 0b111 } },
        '6' => .{ .cols = 3, .pixels = .{ 0b111, 0b100, 0b111, 0b101, 0b111 } },
        '7' => .{ .cols = 3, .pixels = .{ 0b111, 0b001, 0b001, 0b001, 0b001 } },
        '8' => .{ .cols = 3, .pixels = .{ 0b111, 0b101, 0b111, 0b101, 0b111 } },
        '9' => .{ .cols = 3, .pixels = .{ 0b111, 0b101, 0b111, 0b001, 0b111 } },
        '-' => .{ .cols = 3, .pixels = .{ 0b000, 0b000, 0b111, 0b000, 0b000 } },
        '+' => .{ .cols = 3, .pixels = .{ 0b000, 0b010, 0b111, 0b010, 0b000 } },
        '/' => .{ .cols = 3, .pixels = .{ 0b001, 0b001, 0b010, 0b100, 0b100 } },
        '%' => .{ .cols = 3, .pixels = .{ 0b101, 0b001, 0b010, 0b100, 0b101 } },
        ' ' => .{ .cols = 3, .pixels = @splat(0) },
        ':' => .{ .cols = 1, .pixels = .{ 0, 1, 0, 1, 0 } },
        '.' => .{ .cols = 1, .pixels = .{ 0, 0, 0, 0, 1 } },
        ',' => .{ .cols = 1, .pixels = .{ 0, 0, 0, 1, 1 } },
        else => null,
    };
}

const testing = std.testing;
const expect = @import("shakedown").expect;
const Harness = @import("../testing/widget_harness.zig").Harness;

test "digits are drawn three rows tall, and what has no shape as it is" {
    var h: Harness = try .init(testing.allocator, 40, 3);
    defer h.deinit();
    const all: Digits = .{ .text = "0123456789" };
    try expect.equal(@as(u16, 39), all.width(.unicode));
    try all.draw(h.window());
    try h.expectFrame(
        \\█▀█ ▄█  ▀▀█ ▀▀█ █ █ █▀▀ █▀▀ ▀▀█ █▀█ █▀█
        \\█ █  █  █▀▀ ▀▀█ ▀▀█ ▀▀█ █▀█   █ █▀█ ▀▀█
        \\▀▀▀ ▀▀▀ ▀▀▀ ▀▀▀   ▀ ▀▀▀ ▀▀▀   ▀ ▀▀▀ ▀▀▀
        \\
    );
    // What was there before is gone, and the unit is on the last row.
    h.screen.clear();
    try h.window().write(1, 1, "x", .{}, .none);
    try (Digits{ .text = "0:1.5s", .gap = 0, .style = .{ .bold = true } }).draw(h.window());
    try h.expectFrame(
        \\█▀█▄▄█  █▀▀
        \\█ █▄ █  ▀▀█
        \\▀▀▀ ▀▀▀▀▀▀▀s
        \\
    );
    try testing.expect(h.styleAt(1, 1).bold);
}

test "digits a window has no room for are the text as it is" {
    var h: Harness = try .init(testing.allocator, 6, 3);
    defer h.deinit();
    try (Digits{ .text = "42", .where = .right }).draw(h.window());
    try h.expectFrame("    42\n\n\n");
    h.screen.clear();
    try (Digits{ .text = "4", .where = .right }).draw(h.window());
    try h.expectFrame("   █ █\n   ▀▀█\n     ▀\n");
    h.screen.clear();
    try (Digits{ .text = "4", .where = .center }).draw(h.window().child(.{ .rows = 2 }));
    try h.expectFrame("  4\n\n\n");
}

test "a gap wider than a window can be is drawn to the edge" {
    var screen: visor.Screen = try .init(testing.allocator, .{ .cols = std.math.maxInt(u16), .rows = 3 });
    defer screen.deinit();
    try (Digits{ .text = "444", .gap = std.math.maxInt(u16) }).draw(screen.window());
    try testing.expectEqualStrings("\u{2588}", screen.textAt(2, 0));
}

test "digits where blocks are two columns wide are braille in the same cells" {
    var h: Harness = try .initMeasured(testing.allocator, 11, 3, .{ .method = .unicode, .ambiguous = .wide });
    defer h.deinit();
    try (Digits{ .text = "2-7" }).draw(h.window());
    try h.expectFrame("⠛⠛⣿     ⠛⠛⣿\n⣿⠛⠛ ⠛⠛⠛   ⣿\n⠛⠛⠛       ⠛\n");
}
