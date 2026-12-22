//! The Markdown widget fed text no one cleaned: marks that begin a segment,
//! C1 controls, bytes that are not UTF-8, zero-width codepoints, wide and
//! joining clusters, and Markdown's own marks among them. Every draw
//! succeeds, under every width method, and the frame round-trips through the
//! emulator as every widget frame does.

const std = @import("std");
const widgets = @import("markdown.zig");
const visor = @import("visor");
const Harness = @import("harness.zig").Harness;
const t = std.testing;
const expect = @import("shakedown").expect;

const pieces = [_][]const u8{
    "a",                "b",        " ",         "  ",       "\n",        "\r\n",     "\t",
    "\u{301}",          "\u{85}",   "\u{9b}",    "\xff",     "\xe4\xb8",  "\u{200b}", "\u{feff}",
    "\u{1161}",         "\u{4e2d}", "\u{1f1e6}", "\u{200d}", "\u{1f469}", "\u{600}",  "\u{903}",
    "\u{26a0}\u{fe0f}", "**",       "*",         "`",        "[x](h)",    "# ",       "> ",
    "- ",               "|",        "\x1b[31m",  "~~",       "&amp;",     "\\",       "www.x.y",
};

fn hostile(random: std.Random, buf: []u8) []const u8 {
    var n: usize = 0;
    while (true) {
        const piece: []const u8 = if (random.uintLessThan(u8, 8) == 0) &.{random.int(u8)} else pieces[random.uintLessThan(usize, pieces.len)];
        if (n + piece.len > buf.len) return buf[0..n];
        @memcpy(buf[n..][0..piece.len], piece);
        n += piece.len;
    }
}

test "markdown draws any text under every width method" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    for (0..150) |_| {
        var buf: [72]u8 = undefined;
        const text = hostile(random, buf[0..random.uintAtMost(usize, buf.len)]);
        for ([_]visor.Measure{ .wcwidth, .unicode, .explicit }) |measure| {
            var h = try Harness.initMeasured(t.allocator, 9, 5, measure);
            defer h.deinit();
            // Measuring by what the terminal was told needs it told.
            h.renderer.caps.explicit_width = measure.method == .explicit;
            var doc = try widgets.Markdown.Document.init(t.allocator, text);
            defer doc.deinit();
            try (widgets.Markdown{ .document = &doc, .theme = .{} }).draw(h.window());
            _ = try h.frame();
        }
    }
}
test "a markdown link too long for the link table stays text" {
    const gpa = t.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    try source.appendSlice(gpa, "[ab](h");
    try source.appendNTimes(gpa, 'x', 70_000);
    try source.appendSlice(gpa, ")");
    var doc = try widgets.Markdown.Document.init(gpa, source.items);
    defer doc.deinit();
    var h = try Harness.init(gpa, 4, 1);
    defer h.deinit();
    try (widgets.Markdown{ .document = &doc, .theme = .{} }).draw(h.window());
    try h.expectFrame("ab\n");
    try expect.equal(visor.Link.none, h.screen.readCell(0, 0).?.link);
}
