//! Text that carries its own escape sequences, as another program's coloured
//! output does: measured, cut, wrapped and shown.
//!
//! Everywhere else in this package a string is text and a control in it is
//! skipped. Here the caller says otherwise, by the type. Of what the bytes
//! hold, two kinds of sequence say how the text looks and are read: SGR
//! (ECMA-48, 8.3.117), and OSC 8, the hyperlink. Every other sequence is
//! passed over whole, and every control but a newline is drawn as nothing, so a
//! stranger's text can colour itself and link, and do nothing else to the
//! terminal. The sequences are framed and read by morse.
//!
//! What this file will never hold: a terminal. A sequence that moves the
//! cursor or erases is passed over, not followed; `Term` follows them.

const std = @import("std");
const corpus = @import("shakedown").corpus;
const morse = @import("dependencies.zig").morse;
const aegis = @import("dependencies.zig").aegis;

const cellmod = @import("cell.zig");
const pool = @import("pool.zig");
const textmod = @import("text.zig");
const screen_mod = @import("screen.zig");
const Screen = screen_mod.Screen;
const Segment = screen_mod.window_api.Window.Segment;

const Allocator = std.mem.Allocator;
const Style = cellmod.Style;
const Measure = textmod.Measure;
const Writer = std.Io.Writer;

const esc = 0x1b;

/// Text with escape sequences in it, and the style and link it begins in.
///
/// Its answers are the plain text's, by the same names, with the sequences
/// taking no column. A part of one is an `EscapedText` too, which begins in the
/// style and the link the whole had there, so it is cut again or written alone
/// as it is.
pub const EscapedText = struct {
    /// The bytes, sequences and all. Borrowed.
    bytes: []const u8,
    /// The style the first byte is written in.
    style: Style = .{},
    /// The link the first byte belongs to, borrowed as `bytes` is.
    link: ?morse.Hyperlink = null,

    /// `bytes` as a program that begins in the default style writes them.
    pub fn init(bytes: []const u8) EscapedText {
        return .{ .bytes = bytes };
    }

    /// A stretch of the text between two sequences.
    pub const Run = struct {
        /// The text, which may hold newlines, and controls nothing draws.
        text: []const u8,
        /// The style it is written in.
        style: Style,
        /// The link it belongs to. One with a control in it, or too long for a
        /// screen to hold, is none.
        link: ?morse.Hyperlink,
    };

    /// The runs, in order. Reading them allocates nothing.
    pub fn runs(t: EscapedText) Runs {
        return .{ .bytes = t.bytes, .style = t.style, .link = t.link };
    }

    /// The runs of a text, one at a time.
    pub const Runs = struct {
        /// Private: the text read.
        bytes: []const u8,
        /// Private: where reading goes on.
        at: usize = 0,
        /// Private: the style in force there.
        style: Style = .{},
        /// Private: the link in force there.
        link: ?morse.Hyperlink = null,

        /// The next run, or null at the end. A sequence the end of the text
        /// cuts is passed over with the rest.
        pub fn next(r: *Runs) ?Run {
            while (r.at < r.bytes.len) {
                if (r.bytes[r.at] == esc) {
                    r.at += r.sequence(r.bytes[r.at..]);
                    continue;
                }
                const start = r.at;
                r.at = std.mem.findScalarPos(u8, r.bytes, start, esc) orelse r.bytes.len;
                return .{ .text = r.bytes[start..r.at], .style = r.style, .link = r.link };
            }
            return null;
        }

        /// Reads the sequence `rest` begins with. Returns how long it is.
        fn sequence(r: *Runs, rest: []const u8) usize {
            if (rest.len < 2) return rest.len;
            switch (rest[1]) {
                '[' => {
                    const csi = morse.parseCsi(rest) orelse return rest.len;
                    if (csi.final == 'm' and csi.marker == 0 and csi.intermediates.len == 0) morse.applySgr(&r.style, csi.params);
                    return csi.len.raw();
                },
                ']', 'P', 'X', '^', '_' => {
                    const string = morse.parseControlString(rest) orelse return rest.len;
                    if (string.introducer == ']' and string.terminated) {
                        if (morse.parseHyperlink(string.body)) |link| r.link = usable(link);
                    }
                    return string.len.raw();
                },
                else => {
                    // Not a sequence: what follows is read as what it is.
                    if (rest[1] < 0x20 or rest[1] > 0x7e) return 1;
                    // A short escape, intermediates and a final byte (ECMA-35,
                    // 13.2): `ESC ( B` is what `tput sgr0` ends with.
                    var i: usize = 1;
                    while (i < rest.len and rest[i] >= 0x20 and rest[i] <= 0x2f) i += 1;
                    if (i == rest.len) return i;
                    return if (rest[i] >= 0x30 and rest[i] <= 0x7e) i + 1 else i;
                },
            }
        }

        /// The link a screen and `write` can take, or none.
        fn usable(link: morse.Hyperlink) ?morse.Hyperlink {
            if (link.uri.len == 0 or link.uri.len > pool.max_len or link.params.len > pool.max_len) return null;
            morse.checkText(link.uri) catch return null;
            morse.checkText(link.params) catch return null;
            return link;
        }
    };

    /// The clusters of the text as `RowsOf` walks them, its own: the type of a
    /// private field. An offset is one into `bytes`.
    pub const Clusters = struct {
        /// Private: the text walked.
        bytes: []const u8,
        /// Private: where the run being walked starts.
        run_start: usize = 0,
        /// Private: where it ends.
        run_end: usize = 0,
        /// Private: where in it the iterator's string starts.
        base: usize = 0,
        /// Private: the clusters from there to the run's end.
        it: textmod.Graphemes = .init(""),

        /// The offset the text ends at.
        pub fn end(c: *const Clusters) usize {
            return c.bytes.len;
        }

        /// The next cluster, or null at the end.
        pub fn next(c: *Clusters) ?textmod.Cluster {
            while (true) {
                if (c.it.nextAt()) |found| return .{ .bytes = found.bytes, .start = c.base + found.start };
                var after: Runs = .{ .bytes = c.bytes, .at = c.run_end };
                const run = after.next() orelse {
                    // No run is walked now: sequences may lie after the last
                    // one, so a `seek` back frames the text again.
                    c.run_start = c.bytes.len;
                    c.run_end = c.bytes.len;
                    return null;
                };
                c.run_start = after.at - run.text.len;
                c.run_end = after.at;
                c.begin(c.run_start);
            }
        }

        /// Goes to `at`, which begins a cluster, follows a newline or is the
        /// end, and so is inside no sequence.
        pub fn seek(c: *Clusters, at: usize) void {
            if (at < c.run_start or at > c.run_end) {
                // Framed again from here by the next `next`.
                c.run_start = at;
                c.run_end = at;
            }
            c.begin(at);
        }

        /// Where the first newline of the text at or after `from` is.
        pub fn newline(c: *const Clusters, from: usize) ?usize {
            var at = from;
            if (from >= c.run_start and from < c.run_end) {
                if (std.mem.findScalar(u8, c.bytes[from..c.run_end], '\n')) |found| return from + found;
                at = c.run_end;
            }
            var rest: Runs = .{ .bytes = c.bytes, .at = at };
            while (rest.next()) |run| {
                if (std.mem.findScalar(u8, run.text, '\n')) |found| return rest.at - run.text.len + found;
            }
            return null;
        }

        fn begin(c: *Clusters, at: usize) void {
            c.base = at;
            c.it = .init(c.bytes[at..c.run_end]);
        }
    };

    /// The columns the text takes, by `measure`.
    pub fn width(t: EscapedText, measure: Measure) u16 {
        var total: usize = 0;
        var it: Clusters = .{ .bytes = t.bytes };
        while (it.next()) |found| total += textmod.graphemeWidth(found.bytes, measure);
        return @intCast(@min(total, std.math.maxInt(u16)));
    }

    /// The start of the text that fits in `cols` columns, with room for
    /// `ellipsis` when something was dropped, as `visor.fit` cuts a string. It
    /// was cut when its `bytes` are fewer; the caller writes the ellipsis.
    pub fn fit(t: EscapedText, cols: u16, ellipsis: []const u8, measure: Measure) EscapedText {
        const shown = t.prefix(cols, measure);
        if (shown == t.bytes.len) return t;
        const room = cols -| textmod.width(ellipsis, measure);
        const kept: EscapedText = .{ .bytes = t.bytes[0..shown], .style = t.style, .link = t.link };
        return .{ .bytes = t.bytes[0..kept.prefix(room, measure)], .style = t.style, .link = t.link };
    }

    /// Where the clusters that fit in `cols` columns end. Reads no further
    /// than the first that does not.
    fn prefix(t: EscapedText, cols: u16, measure: Measure) usize {
        var columns: u32 = 0;
        var end: usize = 0;
        var it: Clusters = .{ .bytes = t.bytes };
        while (it.next()) |found| {
            columns += textmod.graphemeWidth(found.bytes, measure);
            if (columns > cols) return end;
            end = found.start + found.bytes.len;
        }
        return t.bytes.len;
    }

    /// What is left of the text once `cols` columns are taken off its left, in
    /// the style and link it has there. A wide cluster the edge falls inside
    /// goes too.
    pub fn skip(t: EscapedText, cols: u16, measure: Measure) EscapedText {
        if (cols == 0) return t;
        var used: u32 = 0;
        var it: Clusters = .{ .bytes = t.bytes };
        while (it.next()) |found| {
            if (used >= cols) return t.tail(found.start);
            used += textmod.graphemeWidth(found.bytes, measure);
        }
        return t.tail(t.bytes.len);
    }

    /// The text from `at` on, which is inside no sequence.
    fn tail(t: EscapedText, at: usize) EscapedText {
        var before = (EscapedText{ .bytes = t.bytes[0..at], .style = t.style, .link = t.link }).runs();
        while (before.next()) |_| {}
        return .{ .bytes = t.bytes[at..], .style = before.style, .link = before.link };
    }

    /// The rows the text breaks into, where `visor.wrap` breaks the text
    /// without its sequences: a word that changes colour is one word.
    pub fn rows(t: EscapedText, cols: u16, mode: textmod.Wrap, measure: Measure) Rows {
        return .{ .rest = t, .own_rows = .init(.{ .bytes = t.bytes }, 0, cols, mode, measure) };
    }

    /// The rows of a text, one at a time.
    pub const Rows = struct {
        /// Private: the text from the last row's start on.
        rest: EscapedText,
        /// Private: where that is in the text.
        at: usize = 0,
        /// Private: the ranges of the rows.
        own_rows: textmod.RowsOf(Clusters),

        /// The next row, in the style and link it begins in, or null after the
        /// last.
        pub fn next(it: *Rows) ?EscapedText {
            const row = it.own_rows.next() orelse return null;
            it.rest = it.rest.tail(row.start - it.at);
            it.at = row.start;
            return .{ .bytes = it.rest.bytes[0 .. row.end - row.start], .style = it.rest.style, .link = it.rest.link };
        }
    };

    /// The runs for a window of `screen`, or a paragraph's line, with their
    /// links in its link table. The slice is the caller's to free; the text in
    /// it borrows `bytes`.
    ///
    /// `OutOfMemory` is also a link table that is full, which text with 65534
    /// links of its own can bring about.
    pub fn segments(t: EscapedText, gpa: Allocator, screen: *Screen) Allocator.Error![]Segment {
        var list: std.ArrayList(Segment) = .empty;
        errdefer list.deinit(gpa);
        var it = t.runs();
        while (it.next()) |run| {
            const link: cellmod.Link = if (run.link) |to| screen.link(to.uri, to.params) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ControlInText, error.TooLong => aegis.assert.never("a run's link was checked when it was read"),
            } else .none;
            try list.append(gpa, .{ .text = run.text, .style = run.style, .link = link });
        }
        return list.toOwnedSlice(gpa);
    }

    /// Writes the text for a terminal that is in the default style, with no
    /// link open, and leaves it so.
    ///
    /// Nothing is copied through: the styles and links are spelled again from
    /// what was read, and the text is what a screen would draw of it. So the
    /// sequences written are SGR and OSC 8, whatever `bytes` held. A newline
    /// is a line feed. The colours are the text's own, not fitted to what a
    /// terminal can show.
    pub fn write(t: EscapedText, w: *Writer) Writer.Error!void {
        var style: Style = .{};
        var link: ?morse.Hyperlink = null;
        var it = t.runs();
        while (it.next()) |run| {
            var clusters: textmod.Graphemes = .init(run.text);
            while (clusters.next()) |cluster| {
                const drawn: []const u8 = if (textmod.isLineBreak(cluster)) "\n" else screen_mod.internal.sanitized(cluster) orelse continue;
                // Once something is drawn in them: a run of controls alone
                // needs neither.
                if (!sameLink(link, run.link)) try writeLink(w, run.link);
                link = run.link;
                try morse.diffStyle(w, style, run.style);
                style = run.style;
                try w.writeAll(drawn);
            }
        }
        if (link != null) try morse.hyperlinkEnd(w);
        try morse.diffStyle(w, style, .{});
    }

    /// Opens `link`, or closes the one that is open.
    fn writeLink(w: *Writer, link: ?morse.Hyperlink) Writer.Error!void {
        const to = link orelse return morse.hyperlinkEnd(w);
        morse.hyperlinkStart(w, to.uri, to.params) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.ControlInText => aegis.assert.never("a run's link was checked when it was read"),
        };
    }

    fn sameLink(a: ?morse.Hyperlink, b: ?morse.Hyperlink) bool {
        const one = a orelse return b == null;
        const other = b orelse return false;
        return std.mem.eql(u8, one.uri, other.uri) and std.mem.eql(u8, one.params, other.params);
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;
const Term = @import("term.zig").Term;

const red: Style = .{ .fg = .ansi(.red) };
const bold_red: Style = .{ .fg = .ansi(.red), .bold = true };

/// `the quick brown fox`, `quick` in bold red with its last three letters
/// linked and `brown` in red. SGR 1 is bold, 22 neither bold nor faint, 31 red
/// and 0 the default (ECMA-48, 8.3.117); `OSC 8 ; params ; URI ST` opens a link
/// and one with no URI closes it.
const fox = "the \x1b[1;31mqu\x1b]8;id=a;https://ziglang.org\x1b\\ick\x1b]8;;\x1b\\ \x1b[22mbrown\x1b[0m fox";
const fox_text = "the quick brown fox";

/// What `t` writes, in `buffer`.
fn written(t: EscapedText, buffer: []u8) ![]const u8 {
    var w: Writer = .fixed(buffer);
    try t.write(&w);
    return w.buffered();
}

test "the runs hold the style and the link their sequences say" {
    const Want = struct { []const u8, Style, bool };
    var it = EscapedText.init(fox).runs();
    for ([_]Want{
        .{ "the ", .{}, false },
        .{ "qu", bold_red, false },
        .{ "ick", bold_red, true },
        .{ " ", bold_red, false },
        .{ "brown", red, false },
        .{ " fox", .{}, false },
    }) |want| {
        const run = it.next().?;
        try testing.expectEqualStrings(want[0], run.text);
        try expect.equal(want[1], run.style);
        try expect.equal(want[2], run.link != null);
        if (run.link) |link| {
            try testing.expectEqualStrings("https://ziglang.org", link.uri);
            try testing.expectEqualStrings("id=a", link.params);
        }
    }
    try testing.expect(it.next() == null);
}

test "every other sequence is passed over, and one cut short with what follows it" {
    const cases = [_]struct { []const u8, []const u8 }{
        // A move, an erase, a private mode, a title, a charset, a reset, a
        // string of each other kind.
        .{ "a\x1b[2;3Hb\x1b[2Jc\x1b[?1049hd\x1b]0;title\x07e\x1b(Bf\x1bcg\x1bPq\x1b\\h\x1b_G\x1b\\i\x1b^x\x1b\\j\x1bXx\x1b\\k", "abcdefghijk" },
        // SGR with a private marker or an intermediate is another sequence.
        .{ "\x1b[>4;1ma\x1b[1 mb", "ab" },
        .{ "a\x1b", "a" },
        .{ "a\x1b[3", "a" },
        .{ "a\x1b]8;;http://x", "a" },
        .{ "a\x1b(", "a" },
        // An escape before what begins no sequence is only itself.
        .{ "a\x1b\x1b[1mb", "ab" },
        .{ "a\x1b\u{e9}", "a\u{e9}" },
        // A link with a control in it is none, one that is not ended too.
        .{ "\x1b]8;;http://x\x01y\x1b\\a", "a" },
        .{ "\x1b]8;;http://x\x18a", "\x18a" },
    };
    for (cases) |case| {
        var text: [64]u8 = undefined;
        var len: usize = 0;
        var it = EscapedText.init(case[0]).runs();
        while (it.next()) |run| {
            @memcpy(text[len..][0..run.text.len], run.text);
            len += run.text.len;
            try testing.expect(run.link == null);
            if (std.mem.find(u8, case[0], "\x1b\x1b[1m") == null) try expect.equal(Style{}, run.style);
        }
        try testing.expectEqualStrings(case[1], text[0..len]);
    }
}

test "the width, the fit and the rows are those of the text without its sequences" {
    const t: EscapedText = .init(fox);
    try expect.equal(@as(u16, fox_text.len), t.width(.unicode));
    var buffer: [512]u8 = undefined;
    for (0..fox_text.len + 2) |cols| {
        const columns: u16 = @intCast(cols);
        const want = textmod.fit(fox_text, columns, "\u{2026}", .unicode);
        const got = t.fit(columns, "\u{2026}", .unicode);
        try expect.equal(want.len, got.width(.unicode));
        try expect.equal(want.len == fox_text.len, got.bytes.len == fox.len);
        const left = t.skip(columns, .unicode);
        try expect.equal(fox_text.len -| cols, left.width(.unicode));
    }
    for ([_]textmod.Wrap{ .none, .grapheme, .word }) |mode| for (1..fox_text.len + 1) |cols| {
        var want: [fox_text.len + 1]textmod.Row = undefined;
        const count = textmod.wrap(fox_text, @intCast(cols), mode, .unicode, &want);
        var it = t.rows(@intCast(cols), mode, .unicode);
        for (want[0..count]) |row| {
            try testing.expectEqualStrings(fox_text[row.start..row.end], try morse.strip(&buffer, it.next().?.bytes));
        }
        try testing.expect(it.next() == null);
    };
}

test "a sequence after the last row is not text when the rows before it are read again" {
    // `RowsOf` reads 32 rows at a time and the last of them twice, the second
    // time once the end of the text was seen.
    const text = corpus.repeat("ab", 32) ++ "\x1b[0m";
    var rows = EscapedText.init(text).rows(2, .grapheme, .unicode);
    var buffer: [8]u8 = undefined;
    for (0..32) |_| try testing.expectEqualStrings("ab", try written(rows.next().?, &buffer));
    try testing.expect(rows.next() == null);
}

test "a part begins in the style and the link the whole has there, and leaves neither behind" {
    var buffer: [256]u8 = undefined;
    const link = "\x1b]8;id=a;https://ziglang.org\x1b\\";
    const end = "\x1b]8;;\x1b\\";
    // `ick brow`, from inside the link into the word after it.
    const part = EscapedText.init(fox).skip(6, .unicode).fit(8, "", .unicode);
    try testing.expectEqualStrings(link ++ "\x1b[1;31mick" ++ end ++ " \x1b[22mbrow\x1b[0m", try written(part, &buffer));
    // Rows of nine: `the quick` and `brown fox`.
    var rows = EscapedText.init(fox).rows(9, .word, .unicode);
    try testing.expectEqualStrings("the \x1b[1;31mqu" ++ link ++ "ick" ++ end ++ "\x1b[0m", try written(rows.next().?, &buffer));
    const second = rows.next().?;
    try testing.expectEqualStrings("\x1b[31mbrown\x1b[0m fox", try written(second, &buffer));
    try testing.expect(rows.next() == null);
}

test "rows of text with newlines, and lines cut at the edge, keep the style going" {
    var buffer: [128]u8 = undefined;
    const t: EscapedText = .init("ab\x1b[31mcd\r\nef\x1b[0mgh\n\nij");
    var cut = t.rows(3, .none, .unicode);
    for ([_][]const u8{ "ab\x1b[31mc\x1b[0m", "\x1b[31mef\x1b[0mg", "", "ij" }) |want| {
        try testing.expectEqualStrings(want, try written(cut.next().?, &buffer));
    }
    try testing.expect(cut.next() == null);
}

test "the segments draw in a window what the text says, and memory running out leaves nothing" {
    const Draw = struct {
        fn run(gpa: Allocator) !void {
            var screen: Screen = try .init(gpa, .{ .cols = 19, .rows = 1 });
            defer screen.deinit();
            const segments = try EscapedText.init(fox).segments(gpa, &screen);
            defer gpa.free(segments);
            _ = try screen.window().print(segments, .{});
            try testing.expectEqualStrings("b", screen.textAt(10, 0));
            try expect.equal(red, screen.readCell(10, 0).?.style);
            try testing.expectEqualStrings("https://ziglang.org", screen.window().linkAt(6, 0).?.uri);
            try testing.expect(screen.window().linkAt(5, 0) == null);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Draw.run, .{});
}

test "what a stranger's text writes is its styles and links and nothing else" {
    var prng: std.Random.DefaultPrng = .init(0xe5c);
    const random = prng.random();
    const pieces = [_][]const u8{
        "a",             "b ",             "\n",                 "\r\n",                  "\t",        "\u{4e2d}", "\u{301}",
        "\u{9b}31m",     "\xff",           "\xe4\xb8",           "\x1b",                  "\x1b[",     "\x1b[31m", "\x1b[0m",
        "\x1b[2J",       "\x1b[?25l",      "\x1b[38;5;300m",     "\x1b[4:3;58:2::1:2:3m", "\x1b[9;1H", "\x1b]0;t", "\x07",
        "\x1b]8;;u\x07", "\x1b]8;;\x1b\\", "\x1b]52;c;AAAA\x07", "\x1bP$q",               "\x1b\\",    "\x18",     "\x1bc",
    };
    for (0..400) |_| {
        var buf: [96]u8 = undefined;
        var n: usize = 0;
        while (true) {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            if (n + piece.len > buf.len) break;
            @memcpy(buf[n..][0..piece.len], piece);
            n += piece.len;
        }
        const t: EscapedText = .init(buf[0..n]);
        for ([_]Measure{ .wcwidth, .unicode, .explicit }) |measure| {
            const cols = 1 + random.uintLessThan(u16, 9);
            try testing.expect(t.fit(cols, "", measure).width(measure) <= cols);
            var rows = t.rows(cols, if (random.boolean()) .word else .grapheme, measure);
            while (rows.next()) |row| try expectOnlyLook(row, measure);
        }
        try expectOnlyLook(t, .unicode);
        try expectOnlyLook(t.skip(random.uintLessThan(u16, 9), .unicode), .unicode);
    }
}

/// What `t` writes frames into SGR, OSC 8 and text without a control, reads
/// back as the same runs, and leaves a terminal in the default style.
fn expectOnlyLook(t: EscapedText, measure: Measure) !void {
    var buffer: [4096]u8 = undefined;
    const out = try written(t, &buffer);
    var rest = out;
    while (rest.len > 0) {
        if (rest[0] != esc) {
            try testing.expect(rest[0] == '\n' or (rest[0] >= 0x20 and rest[0] != 0x7f));
            rest = rest[1..];
        } else if (morse.parseCsi(rest)) |csi| {
            try expect.equal(@as(u8, 'm'), csi.final);
            rest = rest[csi.len.raw()..];
        } else {
            const string = morse.parseControlString(rest).?;
            try testing.expect(string.terminated and morse.parseHyperlink(string.body) != null);
            rest = rest[string.len.raw()..];
        }
    }
    const again: EscapedText = .init(out);
    // A mark a dropped control kept from its base is measured with it now,
    // and only a terminal told the widths gives a mark alone a column.
    if (measure.method != .explicit) try expect.equal(t.width(measure), again.width(measure));
    var buffer_again: [4096]u8 = undefined;
    try testing.expectEqualStrings(out, try written(again, &buffer_again));
    var last = again.runs();
    while (last.next()) |_| {}
    try expect.equal(Style{}, last.style);
    try testing.expect(last.link == null);
}

test "a terminal shows what the text says" {
    var term: Term = try .init(testing.allocator, .{ .cols = 19, .rows = 1 });
    defer term.deinit();
    var buffer: [256]u8 = undefined;
    try term.feed(try written(.init(fox), &buffer));
    try expect.equal(bold_red, term.screen().readCell(4, 0).?.style);
    try expect.equal(red, term.screen().readCell(10, 0).?.style);
    try expect.equal(Style{}, term.screen().readCell(16, 0).?.style);
    try testing.expect(term.screen().readCell(8, 0).?.link != .none);
}

test "a long text without a sequence is not read again for each of its rows" {
    const t: EscapedText = .init(corpus.repeat("word ", 4096));
    const before = textmod.test_access.reads();
    var rows = t.rows(10, .word, .unicode);
    var count: usize = 0;
    while (rows.next()) |_| count += 1;
    // Two words and the space between them: the space after them is broken at.
    try expect.equal(@as(usize, 2048), count);
    // Each cluster once, the one that did not fit again, and the row a refill
    // begins at again.
    try testing.expect(textmod.test_access.since(before).steps < 2 * t.bytes.len);
}
