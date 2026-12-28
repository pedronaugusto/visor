//! What a selection does in a column of items, whatever draws them: where it
//! moves, and what the view scrolls to around it.

const std = @import("std");

pub const Direction = enum { next, previous };

pub fn move(comptime direction: Direction, selected: ?usize, count: usize) ?usize {
    if (count == 0) return null;
    const last = count - 1;
    return if (selected) |index| switch (direction) {
        .next => @min(index +| 1, last),
        .previous => @min(index -| 1, last),
    } else switch (direction) {
        .next => 0,
        .previous => last,
    };
}

/// Items of one row each.
pub const OneRow = struct {
    pub fn height(_: OneRow, _: usize) usize {
        return 1;
    }
};

/// The first item a view `room` rows tall shows, moved from `from` as little as
/// it takes to show the item `selected` with `margin` rows on both sides of it,
/// and never past where the last items still fill the view. The margin is kept
/// where there are rows for it: fewer at either end of the items, and at most
/// half of what the selected item leaves, so that it never pushes the item out.
///
/// `heights.height(i)` is how many rows the item `i` takes, of `count` items. An
/// item is shown from its first row, so where items are of several rows the
/// margin is made of whole ones.
pub fn scroll(heights: anytype, count: usize, from: usize, selected: ?usize, room: usize, margin: usize) usize {
    var first = @min(from, count);
    if (room == 0) return first;
    if (selected) |at| if (at < count) {
        first = around(heights, count, first, at, room, margin);
    };
    // The furthest start whose items still fill the view.
    var most = count;
    var used: usize = 0;
    while (most > 0) {
        const tall = heights.height(most - 1);
        if (used + tall > room) break;
        used += tall;
        most -= 1;
    }
    // An item taller than the view is shown from its top.
    if (most == count and most > 0) most -= 1;
    return @min(first, most);
}

fn around(heights: anytype, count: usize, from: usize, selected: usize, room: usize, margin: usize) usize {
    var used = heights.height(selected);
    const kept = @min(margin, (room -| used) / 2);

    // The last start with the margin above, and the rows of the one below.
    var limit = selected;
    var above: usize = 0;
    while (limit > 0 and above < kept) {
        limit -= 1;
        above += heights.height(limit);
    }
    var after = selected + 1;
    var below: usize = 0;
    while (after < count and below < kept) : (after += 1) {
        const tall = heights.height(after);
        if (used + tall > room) break;
        used += tall;
        below += tall;
    }

    // Back from the selected item, as far as the view was and no further than
    // it has rows for.
    limit = @min(limit, from);
    var first = selected;
    while (first > limit and used < room) {
        const tall = heights.height(first - 1);
        if (tall > room - used) break;
        used += tall;
        first -= 1;
    }
    return first;
}

const testing = std.testing;
const expect = @import("shakedown").expect;

test "a distant selection reads each item height at most once" {
    const Heights = struct {
        reads: usize = 0,

        const Self = @This();

        fn height(h: *Self, at: usize) usize {
            h.reads += 1;
            return 1 + at % 3;
        }
    };
    var heights: Heights = .{};
    const first = around(&heights, 1024, 0, 1023, 7, 0);
    try expect.equal(@as(usize, 1020), first);
    try testing.expect(heights.reads <= 1024);
    heights.reads = 0;
    try expect.equal(@as(usize, 1023), around(&heights, 1024, 0, 1023, 0, 0));
    try testing.expect(heights.reads <= 1024);
}

test "a margin is kept on both sides, less at the ends, and never past half the view" {
    const Case = struct { from: usize, selected: usize, margin: usize, want: usize };
    // Ten items in a view of five.
    for ([_]Case{
        // Within the margins nothing moves.
        .{ .from = 2, .selected = 4, .margin = 1, .want = 2 },
        .{ .from = 2, .selected = 3, .margin = 1, .want = 2 },
        .{ .from = 2, .selected = 5, .margin = 1, .want = 2 },
        // Past them, by as much as is missing.
        .{ .from = 2, .selected = 6, .margin = 1, .want = 3 },
        .{ .from = 2, .selected = 2, .margin = 1, .want = 1 },
        // There is nothing over the first or under the last.
        .{ .from = 2, .selected = 0, .margin = 2, .want = 0 },
        .{ .from = 2, .selected = 9, .margin = 2, .want = 5 },
        // More than there is room for keeps it in the middle.
        .{ .from = 0, .selected = 4, .margin = 99, .want = 2 },
        .{ .from = 5, .selected = 4, .margin = 99, .want = 2 },
        // None is the edge.
        .{ .from = 2, .selected = 6, .margin = 0, .want = 2 },
        .{ .from = 2, .selected = 7, .margin = 0, .want = 3 },
    }) |case| {
        try expect.equal(case.want, scroll(OneRow{}, 10, case.from, case.selected, 5, case.margin));
    }
}

test "the selected item is whole in the view whatever the heights and the margin" {
    const Heights = struct {
        all: []const usize,

        fn height(h: @This(), at: usize) usize {
            return h.all[at];
        }
    };
    const heights: Heights = .{ .all = &.{ 1, 3, 2, 1, 1, 4, 2, 1, 3, 1 } };
    for (1..9) |room| for (0..5) |margin| for (0..10) |from| for (0..10) |selected| {
        const first = scroll(heights, 10, from, selected, room, margin);
        try testing.expect(first <= selected);
        var rows: usize = 0;
        for (first..selected + 1) |i| rows += heights.height(i);
        // One taller than the view is at its top.
        try testing.expect(rows <= room or first == selected);
        // And from there it stays.
        try expect.equal(first, scroll(heights, 10, first, selected, room, margin));
    };
}
