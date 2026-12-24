//! The keys that work here, each beside what it does, in one row.
//!
//! The strip is the one widget nearly every full-screen program draws and
//! every one draws by hand. Its arithmetic is public — how wide it is — so a
//! program can decide what to drop when the row is short before it draws;
//! which keys go first is the program's call, not this file's.

const std = @import("std");
const visor = @import("base.zig");

const layout = @import("layout.zig");
const Align = layout.Align;
const Style = visor.Style;

/// The keys that work here, in one row.
pub const Keys = struct {
    /// The keys, in the order they are drawn.
    keys: []const Key,
    /// The style a key draws in.
    key_style: Style = .{ .bold = true },
    /// The style what it does draws in.
    label_style: Style = .{},
    /// Columns between a key and what it does.
    space: u16 = 1,
    /// Columns between one key and the next.
    gap: u16 = 3,
    /// Where the strip sits in the row.
    where: Align = .right,
    /// Columns kept clear between the strip and the edge it is aligned to.
    margin: u16 = 1,

    /// One key and what it does.
    pub const Key = struct {
        /// The key, as the program spells it: `q`, `esc`, `\u{21b5}`.
        key: []const u8,
        /// What it does.
        label: []const u8,
    };

    /// How many columns the strip takes, gaps included, margin not.
    pub fn width(k: Keys, measure: visor.Measure) u16 {
        var total: u16 = 0;
        for (k.keys, 0..) |key, i| {
            total +|= visor.width(key.key, measure) +| k.space +| visor.width(key.label, measure);
            if (i + 1 < k.keys.len) total +|= k.gap;
        }
        return total;
    }

    /// Draws the strip on the window's first row. The columns between the
    /// keys are left as they are, so a strip drawn over a background keeps
    /// it.
    pub fn draw(k: Keys, whole: visor.Window) visor.DrawError!void {
        const win = whole.child(.{ .rows = 1 });
        if (win.rect().isEmpty()) return;
        const measure = win.screen().measure;
        const w = k.width(measure);
        var col: u16 = switch (k.where) {
            .left => k.margin,
            .right => win.cols() -| w -| k.margin,
            .center => layout.offset(win.cols(), w, .center),
        };
        for (k.keys, 0..) |key, i| {
            _ = try win.printSegment(.{ .text = key.key, .style = k.key_style }, .{ .col = col, .wrap = .none });
            col +|= visor.width(key.key, measure) +| k.space;
            _ = try win.printSegment(.{ .text = key.label, .style = k.label_style }, .{ .col = col, .wrap = .none });
            col +|= visor.width(key.label, measure);
            if (i + 1 < k.keys.len) col +|= k.gap;
        }
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;
const Harness = @import("../testing/widget_harness.zig").Harness;

test "a widget of one row draws on that row whatever its text holds" {
    const Gauge = @import("gauge.zig").Gauge;
    const LineGauge = @import("gauge.zig").LineGauge;
    const Chart = @import("chart.zig").Chart;
    var h: Harness = try .init(testing.allocator, 12, 3);
    defer h.deinit();
    const win = h.window();
    try win.write(0, 1, "x", .{}, .none);
    try (Keys{ .keys = &.{.{ .key = "q\nz", .label = "quit\nz" }}, .where = .left, .margin = 0 }).draw(win);
    try (LineGauge{ .ratio = 1, .label = "a\nb" }).draw(win);
    // The label is over the top row of these two.
    try (Gauge{ .ratio = 0, .label = "a\nb", .style = .{ .bold = true } }).draw(win.child(.{ .rows = 1 }));
    try h.expectFrame("     a\nx\n\n");

    // The plot is the rows between the title and the axis.
    try (Chart{ .datasets = &.{}, .y = .{ .title = "MB\nz" } }).draw(win);
    try h.expectFrame("MB   a\n│\n└───────────\n");
}

test "the strip sits against the right edge, a margin in, gaps undrawn" {
    var h: Harness = try .init(testing.allocator, 24, 1);
    defer h.deinit();
    const strip: Keys = .{ .keys = &.{
        .{ .key = "q", .label = "quit" },
        .{ .key = "\u{21b5}", .label = "open" },
    } };
    try expect.equal(@as(u16, 15), strip.width(.unicode));
    try strip.draw(h.window());
    try h.expectFrame(
        \\        q quit   ↵ open
        \\
    );
    try testing.expect(h.styleAt(8, 0).bold);
    try testing.expect(!h.styleAt(10, 0).bold);
}

test "a strip wider than the row starts at the left and is cut at the right" {
    var h: Harness = try .init(testing.allocator, 10, 1);
    defer h.deinit();
    const strip: Keys = .{ .keys = &.{
        .{ .key = "a", .label = "alpha" },
        .{ .key = "b", .label = "beta" },
    }, .gap = 1 };
    try strip.draw(h.window());
    try h.expectFrame(
        \\a alpha b
        \\
    );
}

test "the strip can sit on the left or in the middle" {
    var h: Harness = try .init(testing.allocator, 12, 1);
    defer h.deinit();
    const keys = [_]Keys.Key{.{ .key = "x", .label = "go" }};
    try (Keys{ .keys = &keys, .where = .left, .margin = 0 }).draw(h.window());
    try h.expectFrame(
        \\x go
        \\
    );
    h.window().clear();
    try (Keys{ .keys = &keys, .where = .center }).draw(h.window());
    try h.expectFrame(
        \\    x go
        \\
    );
}

test "key spacing can reach the u16 edge" {
    const keys: Keys = .{ .keys = &.{.{ .key = "x", .label = "go" }}, .space = std.math.maxInt(u16), .where = .left, .margin = 0 };
    try expect.equal(std.math.maxInt(u16), keys.width(.unicode));
    var h = try Harness.init(testing.allocator, 2, 1);
    defer h.deinit();
    try keys.draw(h.window());
    try h.expectFrame("x\n");
}
