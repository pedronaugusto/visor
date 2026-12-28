//! Which box-drawing character two of them make where they meet.
//!
//! Every one is up to four arms from the middle of its cell, each light, heavy
//! or double, and Unicode has a character for most ways of putting them
//! together. So a line meets a line by what is on the grid already, and nothing
//! has to know which boxes are neighbours.

const std = @import("std");

/// How an arm is drawn, or that there is none.
const Weight = enum(u8) { none = '.', light = 'l', heavy = 'h', double = 'd' };

/// The arms up, right, down and left.
const Arms = [4]Weight;

/// U+2500 to U+257F, the block Box Drawing, as the names in the Unicode
/// Character Database spell their arms. A dashed line is a line, an arc is its
/// corner, and a diagonal has no arm.
const arms: [128]Arms = parse(
    \\.l.l .h.h l.l. h.h. .l.l .h.h l.l. h.h.
    \\.l.l .h.h l.l. h.h. .ll. .hl. .lh. .hh.
    \\..ll ..lh ..hl ..hh ll.. lh.. hl.. hh..
    \\l..l l..h h..l h..h lll. lhl. hll. llh.
    \\hlh. hhl. lhh. hhh. l.ll l.lh h.ll l.hl
    \\h.hl h.lh l.hh h.hh .lll .llh .hll .hlh
    \\.lhl .lhh .hhl .hhh ll.l ll.h lh.l lh.h
    \\hl.l hl.h hh.l hh.h llll lllh lhll lhlh
    \\hlll llhl hlhl hllh hhll llhh lhhl hhlh
    \\lhhh hlhh hhhl hhhh .l.l .h.h l.l. h.h.
    \\.d.d d.d. .dl. .ld. .dd. ..ld ..dl ..dd
    \\ld.. dl.. dd.. l..d d..l d..d ldl. dld.
    \\ddd. l.ld d.dl d.dd .dld .ldl .ddd ld.d
    \\dl.l dd.d ldld dldl dddd .ll. ..ll l..l
    \\ll.. .... .... .... ...l l... .l.. ..l.
    \\...h h... .h.. ..h. .h.l l.h. .l.h h.l.
);

fn parse(comptime rows: []const u8) [128]Arms {
    return comptime blk: {
        @setEvalBranchQuota(10_000);
        var out: [128]Arms = undefined;
        var it = std.mem.tokenizeAny(u8, rows, " \n");
        for (&out) |*one| {
            for (it.next().?, one) |letter, *arm| arm.* = @fromBackingInt(letter);
        }
        break :blk out;
    };
}

/// The characters, spelled in UTF-8.
const glyphs: [128][3]u8 = blk: {
    var out: [128][3]u8 = undefined;
    for (&out, 0..) |*glyph, i| glyph.* = .{ 0xe2, 0x94 + i / 64, 0x80 + i % 64 };
    break :blk out;
};

/// What is drawn for `glyph`, a border's own, over `under`: the character with
/// the arms of both, those of `glyph` where they differ. `glyph` as it is where
/// it covers `under`, so that a corner stays rounded and a line dashed, and
/// where either is no box-drawing character.
///
/// Where no character has both weights, all its arms are `glyph`'s. Between
/// `-`, `|` and `+` it is `+` wherever two differ.
pub fn join(under: []const u8, glyph: []const u8) []const u8 {
    if (isAsciiLine(under) and isAsciiLine(glyph)) return if (under[0] == glyph[0]) glyph else "+";
    const old = armsOf(under) orelse return glyph;
    const new = armsOf(glyph) orelse return glyph;
    var both = new;
    var weight: Weight = .none;
    for (old, new, &both) |a, b, *arm| {
        if (b == .none) arm.* = a else weight = b;
    }
    if (std.meta.eql(both, new)) return glyph;
    if (find(both)) |joined| return joined;
    for (&both) |*arm| {
        if (arm.* != .none) arm.* = weight;
    }
    return find(both) orelse glyph;
}

fn isAsciiLine(glyph: []const u8) bool {
    return glyph.len == 1 and std.mem.findScalar(u8, "-|+", glyph[0]) != null;
}

fn armsOf(glyph: []const u8) ?Arms {
    if (glyph.len != 3 or glyph[0] != 0xe2 or glyph[1] & 0xfe != 0x94) return null;
    return arms[(@as(usize, glyph[1] & 1) << 6) | (glyph[2] & 0x3f)];
}

/// The first character with these arms, which is the plain one.
fn find(wanted: Arms) ?[]const u8 {
    for (&arms, &glyphs) |*have, *glyph| {
        if (std.meta.eql(have.*, wanted)) return glyph;
    }
    return null;
}

const testing = std.testing;

test "two lines make the character with the arms of both" {
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "│", "─", "┼" },
        .{ "┐", "┌", "┬" },
        .{ "│", "└", "├" },
        .{ "─", "┘", "┴" },
        // The arms both have are the later one's.
        .{ "│", "┏", "┢" },
        .{ "┃", "─", "╂" },
        .{ "║", "─", "╫" },
        .{ "╔", "─", "╥" },
        // An arc and a dash are the lines they are drawn as.
        .{ "╮", "╭", "┬" },
        .{ "┆", "─", "┼" },
        // What covers the other is drawn as it is.
        .{ "┌", "╭", "╭" },
        .{ "─", "┄", "┄" },
        .{ "╴", "─", "─" },
        // No character has a heavy arm and a double one.
        .{ "┃", "═", "╬" },
        .{ "═", "┃", "╋" },
        // Neither of these is a line.
        .{ " ", "─", "─" },
        .{ "a", "┌", "┌" },
        .{ "╳", "─", "─" },
        .{ "─", "x", "x" },
        .{ "▌", "─", "─" },
        .{ "|", "-", "+" },
        .{ "-", "-", "-" },
        .{ "+", "-", "+" },
        .{ "-", "─", "─" },
        .{ "", "─", "─" },
    }) |case| try testing.expectEqualStrings(case[2], join(case[0], case[1]));
}

test "a join has every arm of the line it is made of, in either order" {
    for (&glyphs, &arms) |*under, have| for (&glyphs, &arms) |*glyph, own| {
        const joined = armsOf(join(under, glyph)).?;
        const other = armsOf(join(glyph, under)).?;
        for (joined, other, have, own) |arm, back, a, b| {
            try testing.expectEqual(a != .none or b != .none, arm != .none);
            try testing.expectEqual(arm != .none, back != .none);
        }
    };
}
