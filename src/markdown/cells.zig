//! The lines a table cell's text wraps into: how many there are, and each in
//! turn as the lines of its row are drawn.
const std = @import("std");
const builtin = @import("builtin");
const visor = @import("visor");

/// The lines of one cell's text, wrapped by word, each read from where the
/// one before it ended.
pub const Lines = struct {
    /// Where in the text the next line starts, or null after the last.
    at: ?usize = 0,

    /// The next line of `text` wrapped at `cols`, as a range of the whole
    /// text, or null after the last. The text, the columns and the measure
    /// are the same at every call.
    pub fn next(l: *Lines, text: []const u8, cols: u16, measure: visor.Measure) ?visor.Row {
        if (cols == 0) return null;
        const base = l.at orelse return null;
        // The row after this one says where it starts, past the spaces the
        // break between them swallowed.
        var rows: [2]visor.Row = undefined;
        const n = visor.wrap(text[base..], cols, .word, measure, &rows);
        count(n);
        l.at = if (n == rows.len) base + rows[1].start else null;
        return .{ .start = base + rows[0].start, .end = base + rows[0].end, .columns = rows[0].columns };
    }
};

/// How many lines a cell's text takes wrapped at `cols`: one at least.
pub fn height(text: []const u8, cols: u16, measure: visor.Measure) usize {
    if (cols == 0) return 1;
    var rows: visor.widgets.Paragraph.Rows = .init(text, cols, .word, measure);
    var n: usize = 0;
    while (rows.next()) |_| n += 1;
    count(n);
    return @max(n, 1);
}

fn count(rows: usize) void {
    if (builtin.is_test) test_access.wrapped += rows;
}

pub const test_access = if (builtin.is_test) struct {
    /// Rows cells have been wrapped into, for the tests that bound how often
    /// a cell is read again.
    pub threadlocal var wrapped: usize = 0;
} else struct {};

const testing = std.testing;
const expect = @import("shakedown").expect;

test "the lines of a cell taken in turn are the rows its text wraps into" {
    const texts = [_][]const u8{
        "",
        " ",
        "one",
        "a fairly long sentence that wraps",
        "  indented   with   wide   gaps   ",
        "unbreakable-word-longer-than-the-column and more",
        "\u{4e2d}\u{6587}\u{4e2d}\u{6587} \u{4e2d}\u{6587}",
        "one\ntwo\n\nthree \n four",
        "three  \nfour ",
        "\n",
    };
    for (texts) |text| for ([_]visor.Measure{ .wcwidth, .unicode }) |measure| for (1..20) |cols| {
        var rows: visor.widgets.Paragraph.Rows = .init(text, @intCast(cols), .word, measure);
        var lines: Lines = .{};
        var n: usize = 0;
        while (rows.next()) |row| : (n += 1) try expect.equal(row, lines.next(text, @intCast(cols), measure).?);
        try testing.expect(lines.next(text, @intCast(cols), measure) == null);
        try expect.equal(n, height(text, @intCast(cols), measure));
    };
}
