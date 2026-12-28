//! The keys that work here, each beside what it does: in one row, `Keys`, or
//! all of them in columns, `KeyHelp`.
//!
//! The strip is the one widget nearly every full-screen program draws and
//! every one draws by hand. How wide each is is public, so a program can decide
//! what to show before it draws. Given an ellipsis, both leave out from the end
//! what does not fit; which keys come first is the program's call, not this
//! file's.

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
    /// Drawn after the last key that fits, in `label_style`, when others are
    /// left out for want of room. Null leaves none out: the strip is cut at the
    /// window's edge.
    ellipsis: ?[]const u8 = null,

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
        for (k.keys, 0..) |_, i| {
            total +|= k.partWidth(i, measure);
            if (i + 1 < k.keys.len) total +|= k.gap;
        }
        return total;
    }

    fn partWidth(k: Keys, i: usize, measure: visor.Measure) u16 {
        return visor.width(k.keys[i].key, measure) +| k.space +| visor.width(k.keys[i].label, measure);
    }

    /// Draws the strip on the window's first row. The columns between the
    /// keys are left as they are, so a strip drawn over a background keeps
    /// it.
    pub fn draw(k: Keys, whole: visor.Window) visor.DrawError!void {
        const win = whole.child(.{ .rows = 1 });
        if (win.rect().isEmpty()) return;
        const measure = win.screen().measure;
        const shown = kept(k, k.keys.len, win.cols() -| if (k.where == .center) 0 else k.margin, measure);
        const w = shown.width;
        var col: u16 = switch (k.where) {
            .left => k.margin,
            .right => win.cols() -| w -| k.margin,
            .center => layout.offset(win.cols(), w, .center),
        };
        for (k.keys[0..shown.count], 0..) |key, i| {
            _ = try win.printSegment(.{ .text = key.key, .style = k.key_style }, .{ .col = col, .wrap = .none });
            col +|= visor.width(key.key, measure) +| k.space;
            _ = try win.printSegment(.{ .text = key.label, .style = k.label_style }, .{ .col = col, .wrap = .none });
            col +|= visor.width(key.label, measure);
            if (i + 1 < k.keys.len) col +|= k.gap;
        }
        if (shown.count < k.keys.len) {
            _ = try win.printSegment(.{ .text = k.ellipsis.?, .style = k.label_style }, .{ .col = col, .wrap = .none });
        }
    }
};

/// Every key that works here, in columns: a group a column, what the keys do
/// lined up in each.
pub const KeyHelp = struct {
    /// The groups, from the left, each its keys from the top.
    groups: []const []const Keys.Key,
    /// The style a key draws in.
    key_style: Style = .{ .bold = true },
    /// The style what it does draws in.
    label_style: Style = .{},
    /// Columns between a group's widest key and what the keys do.
    space: u16 = 1,
    /// Columns between one group and the next.
    gap: u16 = 3,
    /// Drawn on the first row after the last group that fits, in
    /// `label_style`, when others are left out for want of room. Null leaves
    /// none out: the columns are cut at the window's edge.
    ellipsis: ?[]const u8 = null,

    /// How many rows the longest group takes.
    pub fn rows(h: KeyHelp) usize {
        var most: usize = 0;
        for (h.groups) |group| most = @max(most, group.len);
        return most;
    }

    /// How many columns all the groups take, gaps included.
    pub fn width(h: KeyHelp, measure: visor.Measure) u16 {
        var total: u16 = 0;
        for (h.groups, 0..) |_, i| {
            total +|= h.partWidth(i, measure);
            if (i + 1 < h.groups.len) total +|= h.gap;
        }
        return total;
    }

    fn partWidth(h: KeyHelp, i: usize, measure: visor.Measure) u16 {
        var labels: u16 = 0;
        for (h.groups[i]) |key| labels = @max(labels, visor.width(key.label, measure));
        return keyWidth(h.groups[i], measure) +| h.space +| labels;
    }

    /// The columns the widest key of a group takes.
    fn keyWidth(group: []const Keys.Key, measure: visor.Measure) u16 {
        var most: u16 = 0;
        for (group) |key| most = @max(most, visor.width(key.key, measure));
        return most;
    }

    /// Draws the groups from the window's first column, as many keys of each
    /// as it has rows. The columns between are left as they are.
    pub fn draw(h: KeyHelp, win: visor.Window) visor.DrawError!void {
        if (win.rect().isEmpty()) return;
        const measure = win.screen().measure;
        const shown = kept(h, h.groups.len, win.cols(), measure);
        var col: u16 = 0;
        for (h.groups[0..shown.count], 0..) |group, i| {
            const labels = col +| keyWidth(group, measure) +| h.space;
            for (group[0..@min(group.len, win.rows())], 0..) |key, row| {
                // safe: a row of the window
                const line = win.child(.{ .row = @intCast(row), .rows = 1 });
                _ = try line.printSegment(.{ .text = key.key, .style = h.key_style }, .{ .col = col, .wrap = .none });
                _ = try line.printSegment(.{ .text = key.label, .style = h.label_style }, .{ .col = labels, .wrap = .none });
            }
            col +|= h.partWidth(i, measure) +| h.gap;
        }
        if (shown.count < h.groups.len) {
            _ = try win.child(.{ .rows = 1 }).printSegment(.{ .text = h.ellipsis.?, .style = h.label_style }, .{ .col = col, .wrap = .none });
        }
    }
};

/// How many parts are drawn, and the columns they take with the ellipsis when
/// it is drawn.
const Kept = struct { count: usize, width: u16 };

/// The parts of `strip`, `count` of them, that fit in `room` columns with the
/// ellipsis after them when some do not: all of them when it has none.
fn kept(strip: anytype, count: usize, room: u16, measure: visor.Measure) Kept {
    const mark = visor.width(strip.ellipsis orelse return .{ .count = count, .width = strip.width(measure) }, measure);
    var best: Kept = .{ .count = 0, .width = mark };
    var used: u16 = 0;
    for (0..count) |i| {
        used +|= strip.partWidth(i, measure);
        if (used > room) return best;
        if (i + 1 == count) return .{ .count = count, .width = used };
        const marked = used +| strip.gap +| mark;
        if (marked <= room) best = .{ .count = i + 1, .width = marked };
        used +|= strip.gap;
    }
    return .{ .count = 0, .width = 0 };
}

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

test "keys that do not fit are left out whole, and the ellipsis says so" {
    var h: Harness = try .init(testing.allocator, 20, 1);
    defer h.deinit();
    const keys = [_]Keys.Key{ .{ .key = "q", .label = "quit" }, .{ .key = "s", .label = "save" }, .{ .key = "f", .label = "find" } };
    var strip: Keys = .{ .keys = &keys, .where = .left, .margin = 0, .gap = 2, .ellipsis = "..." };
    // Three of six columns and two gaps are 22; two with the mark are 19.
    try strip.draw(h.window());
    try h.expectFrame("q quit  s save  ...\n");
    // The margin is kept too, and the strip sits where it is told.
    strip.margin = 2;
    strip.where = .right;
    h.screen.clear();
    try strip.draw(h.window());
    try h.expectFrame("       q quit  ...\n");
    // Exactly enough is enough: no room is held for a mark that is not drawn.
    var wide: Harness = try .init(testing.allocator, 22, 1);
    defer wide.deinit();
    strip.margin = 0;
    try strip.draw(wide.window());
    try wide.expectFrame("q quit  s save  f find\n");
    // Not even one.
    var narrow: Harness = try .init(testing.allocator, 5, 1);
    defer narrow.deinit();
    strip.where = .left;
    try strip.draw(narrow.window());
    try narrow.expectFrame("...\n");
    strip.keys = &.{};
    narrow.screen.clear();
    try strip.draw(narrow.window());
    try narrow.expectFrame("\n");
}

test "the help is a group a column, what the keys do lined up" {
    var h: Harness = try .init(testing.allocator, 30, 3);
    defer h.deinit();
    var help: KeyHelp = .{ .groups = &.{
        &.{ .{ .key = "up", .label = "back" }, .{ .key = "j\nx", .label = "on\nx" }, .{ .key = "g", .label = "top" }, .{ .key = "G", .label = "end" } },
        &.{},
        &.{ .{ .key = "?", .label = "help" }, .{ .key = "esc", .label = "leave" } },
    }, .gap = 1 };
    try expect.equal(@as(usize, 4), help.rows());
    // 7, an empty group's one column, 9, and two gaps.
    try expect.equal(@as(u16, 19), help.width(.unicode));
    try help.draw(h.window());
    try h.expectFrame(
        \\up back   ?   help
        \\j  on     esc leave
        \\g  top
        \\
    );
    try testing.expect(h.styleAt(0, 0).bold);
    try testing.expect(!h.styleAt(3, 0).bold);
    // A column that does not fit is left out whole.
    help.ellipsis = "+";
    h.screen.clear();
    try help.draw(h.window().child(.{ .cols = 18 }));
    try h.expectFrame(
        \\up back   +
        \\j  on
        \\g  top
        \\
    );
}
