//! Measuring and breaking text: how many columns a string takes, where its
//! grapheme clusters are, and where a line can be broken.
//!
//! Segmentation and widths come from xenoglyph's Unicode tables. Nothing
//! here allocates, nothing here
//! holds state, and nothing here reads an environment variable: a caller who
//! knows the terminal measures by codepoint rather than by cluster, or draws
//! ambiguous characters two columns wide, says so in `Caps.width_method` and
//! `Caps.ambiguous`, and this file obeys the `Measure` they make.
//!
//! What this file will never hold: a line-breaking algorithm with a
//! dictionary, bidirectional reordering, or shaping. A program drawing into
//! cells does not need them, and a terminal that does has its own.

const std = @import("std");
const builtin = @import("builtin");
const corpus = @import("shakedown").corpus;
const deps = @import("dependencies.zig");
const xenoglyph = deps.xenoglyph;
const aegis = deps.aegis;

/// How the terminal measures text.
pub const Method = enum {
    /// One width per codepoint, the oldest rule, and what a terminal that has
    /// not said otherwise is assumed to use.
    wcwidth,
    /// One width per grapheme cluster, which is mode 2027 and what a terminal
    /// that answered for it does.
    unicode,
    /// The terminal was told the width, so it is whatever it was told. The
    /// caller measures; this returns the cluster's cell count unchanged.
    explicit,
};

/// How many columns a terminal gives a character whose East Asian Width is
/// Ambiguous: box drawing, bullets, arrows, blocks, Greek and Cyrillic, and
/// `é`. `.narrow` is one column. `.wide` is two, which a terminal does when its
/// user or its East Asian locale says so.
pub const Ambiguous = xenoglyph.width.Options.Ambiguous;

/// How text is measured: by codepoint or by cluster, and how wide an ambiguous
/// character is. A screen and the renderer that draws it hold the same one.
///
/// The three named values are the methods with ambiguous characters narrow, so
/// `width(text, .unicode)` names one.
pub const Measure = struct {
    /// What is measured: codepoints, clusters, or clusters whose width the
    /// terminal is told.
    method: Method = .wcwidth,
    /// The columns of an ambiguous character.
    ambiguous: Ambiguous = .narrow,

    /// By codepoint, ambiguous characters narrow.
    pub const wcwidth: Measure = .{};
    /// By cluster, ambiguous characters narrow.
    pub const unicode: Measure = .{ .method = .unicode };
    /// By cluster, the terminal told each width, ambiguous characters narrow.
    pub const explicit: Measure = .{ .method = .explicit };
};

/// How a line that does not fit is broken.
pub const Wrap = enum {
    /// Not at all: what does not fit is dropped.
    none,
    /// Anywhere between two grapheme clusters.
    grapheme,
    /// Before a word that does not fit in what is left of the row, at the
    /// space there, and between the clusters of a word longer than a row,
    /// which begins where it stands.
    word,
};

/// The codepoints of a string of UTF-8, decoded the way a terminal decodes
/// them: each maximal subpart of an ill-formed sequence is one replacement
/// character and consumes only its own bytes (Unicode's "substitution of
/// maximal subparts"). A byte that ends an ill-formed sequence by not
/// continuing it is where the next codepoint starts, so `"\xe4\xb8"` before
/// a flag is one replacement character and the flag is still a flag.
const Utf8 = xenoglyph.utf8.Iterator;

/// An iterator over the grapheme clusters of a string.
///
/// The string is read as it is walked, never far ahead of the next cluster,
/// so walking a part of a long string costs that part.
///
/// Bytes that are not UTF-8 are clusters of their own, one a maximal
/// subpart, which is what a terminal draws a replacement character for.
pub const Graphemes = struct {
    /// Private: the string walked.
    bytes: []const u8,
    /// Private: where the next cluster starts.
    own_at: usize = 0,
    /// Private: every byte from `own_at` to here is a cluster of its own.
    ascii_end: usize = 0,
    /// Private: the cluster iterator for text that is not plain ASCII, put
    /// at `own_at` when a run of ASCII has passed it.
    inner: xenoglyph.grapheme.Iterator(cluster_rules),

    /// The most bytes `readAscii` looks at.
    const ascii_block = 64;

    /// The clusters of `bytes`, in order.
    pub fn init(bytes: []const u8) Graphemes {
        return .{ .bytes = bytes, .inner = .init(bytes) };
    }

    /// Finds the printable ASCII at `own_at` whose bytes are clusters of
    /// their own: all of a run but its last byte, which what follows may
    /// combine with unless the string ends there.
    fn readAscii(g: *Graphemes) void {
        const limit = @min(g.bytes.len - g.own_at, ascii_block);
        var end = g.own_at;
        for (g.bytes[g.own_at..][0..limit]) |b| {
            if (!printable(b)) break;
            end += 1;
        }
        g.ascii_end = if (end == g.bytes.len) end else @max(end, g.own_at + 1) - 1;
    }

    /// The next cluster, or null at the end.
    pub fn next(g: *Graphemes) ?[]const u8 {
        const found = g.nextAt() orelse return null;
        return found.bytes;
    }

    /// The next cluster and where it starts, or null at the end.
    pub fn nextAt(g: *Graphemes) ?struct { bytes: []const u8, start: usize } {
        if (builtin.is_test and !@inComptime()) _ = test_access.steps.fetchAddWrapping(.fromRaw(1), .monotonic);
        const at = g.own_at;
        if (at >= g.ascii_end) g.readAscii();
        if (at < g.ascii_end) {
            g.own_at = at + 1;
            return .{ .bytes = g.bytes[at .. at + 1], .start = at };
        }
        if (!g.inner.offset().eql(.fromRaw(at))) g.inner = .initAt(g.bytes, .fromRaw(at));
        const found = g.inner.nextSpan() orelse return null;
        g.own_at = found.end.raw();
        return .{ .bytes = found.of(g.bytes), .start = at };
    }
};

/// The columns one grapheme cluster takes.
///
/// Measured whole (`.unicode`, `.explicit`) that is 0, 1 or 2, which is what
/// puts a flag or a family emoji in two columns instead of eight. Measured
/// by codepoint (`.wcwidth`) it is the sum of what `wcwidth(3)` gives each
/// codepoint, because a terminal that measures that way places every
/// codepoint that takes columns in cells of its own: a mark that combines, a
/// variation selector and a joiner take none and stay with the codepoint
/// before them, and the astronaut that is a woman, a joiner and a rocket is a
/// woman in two columns and a rocket in the next two. `Parts` says where
/// those cells begin.
///
/// Measured whole, a cluster that cannot stand alone (`standsAlone`) --
/// one that begins with a combining mark, the start of a segment cut from
/// the text it combined with -- takes none: a terminal measuring clusters
/// puts it in the cell to its left, whatever that cell holds. So does one
/// that begins with a lone Hangul vowel or final, which takes no column.
///
/// An ambiguous character takes the columns `measure.ambiguous` gives it,
/// whichever way the cluster is measured.
pub fn graphemeWidth(grapheme: []const u8, measure: Measure) u16 {
    if (grapheme.len == 1 and grapheme[0] >= 0x20 and grapheme[0] < 0x7f) return 1;
    if (builtin.is_test and !@inComptime()) _ = test_access.lookups.fetchAddWrapping(.fromRaw(1), .monotonic);
    switch (measure.method) {
        .wcwidth => return codepointsWidth(grapheme, measure.ambiguous),
        .unicode => {
            const whole = clusterColumns(grapheme, measure.ambiguous);
            return if (whole != 0 and !standsAlone(grapheme, whole, measure.ambiguous)) 0 else whole;
        },
        .explicit => return toldColumns(grapheme, measure.ambiguous),
    }
}

fn codepointsWidth(grapheme: []const u8, ambiguous: Ambiguous) u16 {
    var total: usize = 0;
    var it: Utf8 = .init(grapheme);
    while (it.next()) |cp| total += codepointWidth(cp, ambiguous);
    return @intCast(@min(total, std.math.maxInt(u16)));
}

/// Whether a terminal measuring clusters can show a cluster `whole`
/// columns wide in a cell of its own, whatever is to its left.
///
/// Such a terminal joins a cluster to the cell on its left when the break
/// rules say so (`joinsCell`). Most clusters join only some neighbours,
/// and a renderer keeps them apart by writing them first. A cluster that
/// begins with a mark or a joiner joins even a blank, so order cannot help;
/// what still can is mode 2027 off, under which the terminal measures by
/// codepoint, and that keeps the cluster in its cell only when nothing
/// after its first codepoint takes a column and the width comes out the
/// same. A lone combining mark is neither: measured by codepoint it takes
/// nothing, and it lands in the cell to its left on every such terminal. Nor
/// is a Hangul vowel or final with a spacing mark after it: no rule joins the
/// vowel to a blank, but it takes no column, so no cell begins with it, and
/// the mark goes on to the cell to the left.
fn standsAlone(grapheme: []const u8, whole: u16, ambiguous: Ambiguous) bool {
    var it: Utf8 = .init(grapheme);
    const first = it.next() orelse return true;
    if (codepointWidth(first, ambiguous) == 0) return false;
    if (!joinsCellByRules(" ", grapheme)) return true;
    return combinesOnly(grapheme) and codepointsWidth(grapheme, ambiguous) == whole;
}

/// The cells a terminal measuring by codepoint puts one grapheme cluster
/// in: each codepoint that takes columns begins one, and the codepoints that
/// take none go with it. A cluster of one such codepoint, which is nearly
/// every cluster, is one part.
pub const Parts = struct {
    /// Private: the codepoints of the cluster.
    it: Utf8,
    /// Private: the columns of an ambiguous character.
    ambiguous: Ambiguous,

    /// The parts of `grapheme`, in order, on a terminal that gives an ambiguous
    /// character the columns `ambiguous` says.
    pub fn init(grapheme: []const u8, ambiguous: Ambiguous) Parts {
        return .{ .it = .init(grapheme), .ambiguous = ambiguous };
    }

    /// The next part and the columns it takes (0, 1 or 2), or null at the
    /// end. A part of no columns is only ever the first, when the cluster
    /// begins with a codepoint that takes none.
    pub fn next(p: *Parts) ?struct { bytes: []const u8, cols: u2 } {
        const bytes = p.it.bytes;
        const start = p.it.index;
        const first = p.it.next() orelse return null;
        const cols = codepointWidth(first, p.ambiguous);
        while (true) {
            const at = p.it.index;
            const cp = p.it.next() orelse break;
            if (codepointWidth(cp, p.ambiguous) != 0) {
                p.it.index = at;
                break;
            }
        }
        return .{ .bytes = bytes[start..p.it.index], .cols = @intCast(@min(cols, 2)) };
    }
};

/// Whether a terminal measuring clusters puts `next` in the cell that holds
/// `held` rather than in a cell of its own, when `next` is printed with the
/// cursor just after that cell.
///
/// Such a terminal decides by position, not by what was written with it: it
/// runs the Unicode break rules over the codepoints the cell to the left
/// already holds and the first codepoint that arrives, and joins the two when
/// there is no break. So two cells a program drew apart can meet in one: a
/// regional indicator beside another is a flag, a skin-tone modifier beside
/// an emoji it can modify is that emoji's skin tone, and a spacing mark joins
/// whatever is to its left. Ghostty, whose grid the conformance build reads,
/// does exactly this, by the rules this package measures by: xenoglyph's
/// `Rules.terminal`, controls read as Other and a skin tone joining only an
/// emoji modifier base.
pub inline fn joinsCell(held: []const u8, next: []const u8) bool {
    // Printable ASCII is Grapheme_Cluster_Break Other, and no rule joins
    // Other to Other whatever came before it (GB999), so a cell of it beside
    // a cell ending in it breaks without a table lookup. A byte below 0x80
    // is a codepoint of its own even after an ill-formed sequence, so the
    // last byte of `held` is its last codepoint. Most of every screen takes
    // this path, and the renderer asks once for every cell it writes.
    if (held.len != 0 and next.len != 0 and printable(held[held.len - 1]) and printable(next[0]))
        return false;
    return joinsCellByRules(held, next);
}

fn printable(byte: u8) bool {
    return byte >= 0x20 and byte < 0x7f;
}

/// `joinsCell` without the shortcut: the break rules, codepoint by codepoint.
fn joinsCellByRules(held: []const u8, next: []const u8) bool {
    if (builtin.is_test and !@inComptime()) _ = test_access.joins.fetchAddWrapping(.fromRaw(1), .monotonic);
    var breaker: xenoglyph.grapheme.Breaker(.terminal) = .{};
    var it: Utf8 = .init(held);
    _ = breaker.next(it.next() orelse return false);
    while (it.next()) |cp| _ = breaker.next(cp);
    var rest: Utf8 = .init(next);
    const first = rest.next() orelse return false;
    return !breaker.next(first);
}

/// What of a run of text goes into the cell on the left of the cursor: how
/// many of its bytes, and the columns the cell then takes.
pub const Joined = struct { len: usize, cols: u16 };

/// How much of `next` a terminal printing it codepoint by codepoint puts in
/// the cell that holds `held` in `held_cols` columns: the codepoints with no
/// break before them by the rules of `joinsCell`, `room` bytes at the most,
/// none when the first is not one.
///
/// By `.cluster` a codepoint that takes columns of its own makes the cell
/// wide, and a selector after a character that has both presentations makes
/// it as wide as the presentation asked for. By `.codepoint` only the ones
/// that take none join, and the cell stays as it is.
///
/// Every codepoint after the first leaves the columns as the first made
/// them, so putting all of them in the cell at once is putting them there one
/// by one. A control and a replacement character are never put with others.
pub fn joinedRun(
    held: []const u8,
    held_cols: u16,
    next: []const u8,
    room: usize,
    by: enum { cluster, codepoint },
    ambiguous: Ambiguous,
) Joined {
    var found: Joined = .{ .len = 0, .cols = held_cols };
    if (held.len == 0 or next.len == 0) return found;
    if (printable(held[held.len - 1]) and printable(next[0])) return found;
    var breaker: xenoglyph.grapheme.Breaker(.terminal) = .{};
    var last: u21 = 0;
    var before: Utf8 = .init(held);
    while (before.next()) |cp| {
        _ = breaker.next(cp);
        last = cp;
    }
    var it: Utf8 = .init(next);
    while (it.next()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) break;
        if (breaker.next(cp) or it.offset().compare(.fromRaw(room)) == .gt) break;
        const cols = switch (by) {
            .cluster => grownColumns(found.cols, last, cp, ambiguous),
            .codepoint => if (codepointWidth(cp, ambiguous) == 0) found.cols else break,
        };
        const alone = cp == xenoglyph.utf8.replacement;
        if (found.len != 0 and (alone or cols != found.cols)) break;
        found = .{ .len = it.offset().raw(), .cols = cols };
        if (alone) break;
        last = cp;
    }
    return found;
}

/// The columns of a cell of `cols` columns whose last codepoint is `last`
/// once `cp` has joined it, as xenoglyph's `width.cluster` counts a cluster
/// as it grows.
fn grownColumns(cols: u16, last: u21, cp: u21, ambiguous: Ambiguous) u16 {
    if (cp == 0xfe0e or cp == 0xfe0f) {
        if (!hasBothPresentations(last)) return cols;
        return if (cp == 0xfe0f) 2 else 1;
    }
    return if (codepointWidth(cp, ambiguous) != 0) 2 else cols;
}

/// Whether a selector changes the columns of `cp`: the two selectors give
/// such a character two columns and one, and leave any other as it is.
fn hasBothPresentations(cp: u21) bool {
    var bytes: [8]u8 = undefined;
    const len: usize = std.unicode.utf8Encode(cp, &bytes) catch aegis.assert.never("the codepoints of a cell are decoded from UTF-8, so each is a scalar value");
    @memcpy(bytes[len..][0..3], "\u{fe0f}");
    const emoji = clusterColumns(bytes[0 .. len + 3], .narrow);
    @memcpy(bytes[len..][0..3], "\u{fe0e}");
    return emoji != clusterColumns(bytes[0 .. len + 3], .narrow);
}

/// Whether every codepoint of a cluster after its first takes no column of
/// its own when measured by codepoint: a base and the marks, selectors and
/// joiners that combine with it, and nothing that a terminal measuring by
/// codepoint would put in a cell of its own. An ambiguous character takes one
/// column or two and never none, so the answer holds for both.
pub fn combinesOnly(grapheme: []const u8) bool {
    var it: Utf8 = .init(grapheme);
    _ = it.next() orelse return true;
    while (it.next()) |cp| if (codepointWidth(cp, .narrow) != 0) return false;
    return true;
}

/// One codepoint's columns as `wcwidth(3)` counts them: xenoglyph's
/// `width.codepoint`, which gives the marks, the selectors, the joiner and
/// the Hangul vowels and finals none even alone, a skin tone the two columns
/// of the emoji it is, and a prepended mark its own column.
fn codepointWidth(cp: u21, ambiguous: Ambiguous) usize {
    return switch (ambiguous) {
        inline else => |a| xenoglyph.width.codepoint(cp, .{ .ambiguous = a }).raw(),
    };
}

/// One cluster's columns measured whole, as a terminal in mode 2027 does:
/// xenoglyph's `width.cluster`, 0 to 2.
fn clusterColumns(grapheme: []const u8, ambiguous: Ambiguous) u16 {
    const found = switch (ambiguous) {
        inline else => |a| xenoglyph.width.cluster(grapheme, .{ .ambiguous = a }),
    };
    const columns = found.convert(u16) catch aegis.assert.never("a cluster takes at most two columns");
    return columns.raw();
}

/// What a terminal told the width draws a cluster in: its columns measured
/// whole, and for a lone code point that takes none there but is drawn (a
/// combining or enclosing mark, a Hangul vowel or final standing alone) one
/// column, so the terminal gives it a cell of its own. A control or an
/// invisible format character is still none.
fn toldColumns(grapheme: []const u8, ambiguous: Ambiguous) u16 {
    const whole = clusterColumns(grapheme, ambiguous);
    if (whole != 0) return whole;
    var it: Utf8 = .init(grapheme);
    const first = it.next() orelse return 0;
    if (it.next() != null or xenoglyph.core(first).default_ignorable_code_point) return 0;
    const drawn = switch (xenoglyph.generalCategory(first)) {
        .nonspacing_mark, .enclosing_mark => true,
        else => switch (xenoglyph.graphemeBreak(first)) {
            .v, .t => true,
            else => false,
        },
    };
    return if (drawn) 1 else 0;
}

/// The rules visor segments printed text by: UAX #29's, with a skin tone
/// joining only an emoji modifier base it directly follows (UTS #51), as the
/// terminal draws it.
const cluster_rules: xenoglyph.grapheme.Rules = .{ .modifiers = .after_base };

/// The columns a string takes, by `measure`.
pub fn width(str: []const u8, measure: Measure) u16 {
    if (printableAscii(str)) {
        return @intCast(@min(str.len, std.math.maxInt(u16)));
    }
    return @intCast(@min(widthWide(str, measure), std.math.maxInt(u16)));
}

/// What is drawn for `glyph` in a place whose default glyphs are `defaults`.
///
/// Lines, blocks and bullets are ambiguous characters, two columns on
/// a terminal set to draw those wide. A default that is wider than its place
/// there is replaced by `ascii`, printable ASCII exactly as wide as the
/// place. Any other glyph is one the caller chose, and is drawn as given.
pub fn fallback(glyph: []const u8, defaults: []const []const u8, ascii: []const u8, measure: Measure) []const u8 {
    if (measure.ambiguous == .narrow) return glyph;
    for (defaults) |default| {
        if (!std.mem.eql(u8, glyph, default)) continue;
        return if (width(glyph, measure) == ascii.len) glyph else ascii;
    }
    return glyph;
}

fn printableAscii(str: []const u8) bool {
    for (str) |b| if (!printable(b)) return false;
    return true;
}

fn widthWide(str: []const u8, measure: Measure) usize {
    var total: usize = 0;
    var it: Graphemes = .init(str);
    while (it.next()) |g| total += graphemeWidth(g, measure);
    return total;
}

// Package-local interpretation of a hard break. Unicode groups CRLF into
// one grapheme, so byte length alone cannot identify a newline.
pub fn isLineBreak(grapheme: []const u8) bool {
    return grapheme.len != 0 and grapheme[grapheme.len - 1] == '\n';
}

/// One row a wrap produced: the byte range of the string it covers, and the
/// columns it takes.
pub const Row = struct {
    /// Where the row starts in the string handed to `wrap`.
    start: usize,
    /// Where it ends, exclusive. Trailing spaces a word break ate are not in
    /// the range.
    end: usize,
    /// The columns the row occupies.
    columns: u16,
};

/// Breaks `str` into rows of at most `cols` columns, writing them into
/// `rows_out` and returning how many it wrote.
///
/// Stops when `rows_out` is full, so a caller that wants every row sizes the
/// slice to `str.len + 1`, the most rows there can be: one a byte, and the
/// row after a newline that ends the string. A newline in `str` always ends
/// a row, whatever the mode.
///
/// A row is never wider than `cols` unless it is one cluster wider than
/// `cols` on its own, and every row starts at or after where the one before
/// it ended. A break swallows the spaces it broke at, so they are in no row,
/// and neither is a newline that follows them, or the end of the string: the
/// row they came after has ended already.
///
/// Under `.word` a word that does not fit beside the ones before it begins the
/// next row. One longer than a whole row, which has to be cut wherever it
/// begins, goes on from where it stands, so no row is left short for it:
/// `a bcdef` in four columns is `a bc` and `def`. `Window.print` fills the
/// same rows.
/// Leading spaces are spaces like any others: under `.word` a line's
/// indentation is where its first word may break, and an indentation wider
/// than the row is a row of the spaces that fit, the rest swallowed by the
/// break before the first word.
pub fn wrap(str: []const u8, cols: u16, mode: Wrap, measure: Measure, rows_out: []Row) usize {
    var clusters: TextClusters = .init(str);
    return wrapClusters(&clusters, 0, cols, mode, measure, rows_out);
}

/// One cluster of a source `wrapClusters` breaks, and its offset in it.
pub const Cluster = struct { bytes: []const u8, start: usize };

/// The clusters of one string, as `wrapClusters` walks them.
pub const TextClusters = struct {
    /// The string.
    text: []const u8,
    /// Where in `text` the iterator's string starts.
    base: usize = 0,
    /// The clusters from `base` on.
    it: Graphemes,

    /// The clusters of `text`, from its first.
    pub fn init(text: []const u8) TextClusters {
        return .{ .text = text, .it = .init(text) };
    }

    /// The offset the source ends at.
    pub fn end(c: *const TextClusters) usize {
        return c.text.len;
    }

    /// The next cluster, or null at the end.
    pub fn next(c: *TextClusters) ?Cluster {
        const found = c.it.nextAt() orelse return null;
        return .{ .bytes = found.bytes, .start = c.base + found.start };
    }

    /// Goes to `at`, which begins a cluster or is the end.
    pub fn seek(c: *TextClusters, at: usize) void {
        c.base = at;
        c.it = .init(c.text[at..]);
    }

    /// Where the first newline at or after `from` is.
    pub fn newline(c: *const TextClusters, from: usize) ?usize {
        return std.mem.findScalarPos(u8, c.text, from, '\n');
    }
};

/// `wrap` over anything that gives clusters in order: a string, runs of
/// styled text, text with escape sequences in it. `clusters` points at a value
/// with the functions of `TextClusters`, and a row's `start` and `end` are its
/// offsets. Rows begin at `from`, which begins a cluster or is the end.
pub fn wrapClusters(clusters: anytype, from: usize, cols: u16, mode: Wrap, measure: Measure, rows_out: []Row) usize {
    if (rows_out.len == 0 or cols == 0) return 0;
    var written: usize = 0;
    var row: Row = .{ .start = from, .end = from, .columns = 0 };
    // Where the row could be cut instead of here, and how wide it was there.
    var break_at: ?usize = null;
    var break_columns: u16 = 0;
    // Whether the spaces ahead are the ones the last break swallowed.
    var swallowing = false;
    // A break, and a line cut under `.none`, seek the start of the next row.
    clusters.seek(from);

    while (clusters.next()) |found| {
        const g = found.bytes;
        const at = found.start;
        if (swallowing) {
            if (g.len == 1 and g[0] == ' ') {
                row = .{ .start = at + 1, .end = at + 1, .columns = 0 };
                continue;
            }
            swallowing = false;
            // The break came at the end of the line, whose newline ends the
            // row already written and not an empty one after it.
            if (isLineBreak(g)) {
                row = .{ .start = at + g.len, .end = at + g.len, .columns = 0 };
                continue;
            }
        }
        if (isLineBreak(g)) {
            rows_out[written] = .{ .start = row.start, .end = at, .columns = row.columns };
            written += 1;
            if (written == rows_out.len) return written;
            row = .{ .start = at + g.len, .end = at + g.len, .columns = 0 };
            break_at = null;
            continue;
        }
        const w = graphemeWidth(g, measure);
        if (@as(u32, row.columns) + w > cols) {
            if (mode == .none) {
                // Everything to the end of this line is dropped, but a
                // newline still starts a row. A newline always ends its
                // cluster, so the next row is read from the byte after it.
                rows_out[written] = .{ .start = row.start, .end = at, .columns = row.columns };
                written += 1;
                const newline = clusters.newline(at) orelse return written;
                if (written == rows_out.len) return written;
                clusters.seek(newline + 1);
                row = .{ .start = newline + 1, .end = newline + 1, .columns = 0 };
                continue;
            }
            // A cluster wider than the whole row takes a row of its own
            // rather than leave an empty one before it. A row of clusters
            // that take no column is as empty.
            if (row.columns == 0) {
                row.columns = w;
                row.end = at + g.len;
                continue;
            }
            // A space that crosses the edge is itself the break: the word
            // before it filled the row exactly. A word that does is cut here
            // when it is longer than a row, and goes whole to the next one
            // when it is not.
            var cut = at;
            var cut_columns = row.columns;
            const space = g.len == 1 and g[0] == ' ';
            if (!space) if (break_at) |before| {
                const begun = row.columns - break_columns - 1;
                if (begun == 0 or !wordOutruns(clusters, @as(u32, begun) + w, cols, measure)) {
                    cut = before;
                    cut_columns = break_columns;
                }
            };
            rows_out[written] = .{ .start = row.start, .end = cut, .columns = cut_columns };
            written += 1;
            if (written == rows_out.len) return written;
            // The next row is read again from the cut: the word between an
            // earlier break and this cluster may not fit beside it either,
            // and the spaces at the cut, however many, are swallowed.
            clusters.seek(cut);
            row = .{ .start = cut, .end = cut, .columns = 0 };
            break_at = null;
            swallowing = true;
            continue;
        }
        if (mode == .word and g.len == 1 and g[0] == ' ') {
            break_at = at;
            break_columns = row.columns;
        }
        row.columns += w;
        row.end = at + g.len;
    }
    // The break swallowed what was left: there is no row after it.
    if (swallowing) return written;
    rows_out[written] = .{ .start = row.start, .end = clusters.end(), .columns = row.columns };
    return written + 1;
}

/// Whether the word `clusters` is in the middle of, `have` columns of it
/// read, is wider than `cols`. Reads on only as far as says so.
fn wordOutruns(clusters: anytype, have: u32, cols: u16, measure: Measure) bool {
    var columns = have;
    while (columns <= cols) {
        const g = (clusters.next() orelse return false).bytes;
        if (isLineBreak(g) or (g.len == 1 and g[0] == ' ')) return false;
        columns += graphemeWidth(g, measure);
    }
    return true;
}

/// The rows `wrapClusters` breaks a source into, one at a time.
///
/// `wrapClusters` fills a slice and stops when it is full, so this refills
/// from the start of the last row it was given. Ten thousand rows cost the
/// same thirty-two rows of stack as two.
pub fn RowsOf(comptime Clusters: type) type {
    return struct {
        /// Private: what is broken into rows.
        clusters: Clusters,
        /// Private: the width the rows are wrapped to.
        cols: u16,
        /// Private: where a row may break.
        mode: Wrap,
        /// Private: how clusters are measured.
        measure: Measure,
        /// Private: where the buffered rows start.
        base: usize,
        /// Private: the rows of the last refill.
        buf: [32]Row = undefined,
        /// Private: how many buffered rows can be handed out.
        have: usize = 0,
        /// Private: the next buffered row to hand out.
        own_at: usize = 0,
        /// Private: whether the last refill saw the end.
        last: bool = false,

        const Self = @This();

        /// The rows of `clusters` from the offset `from` on.
        pub fn init(clusters: Clusters, from: usize, cols: u16, mode: Wrap, measure: Measure) Self {
            return .{ .clusters = clusters, .cols = cols, .mode = mode, .measure = measure, .base = from };
        }

        /// The next row, or null after the last.
        pub fn next(it: *Self) ?Row {
            if (it.own_at == it.have) {
                if (it.last) return null;
                it.have = wrapClusters(&it.clusters, it.base, it.cols, it.mode, it.measure, &it.buf);
                it.own_at = 0;
                if (it.have == 0) return null;
                if (it.have < it.buf.len) {
                    it.last = true;
                } else {
                    // The last row of a full buffer is where the next refill
                    // starts, so it is handed out by that refill and not by
                    // this one.
                    it.have -= 1;
                    it.base = it.buf[it.have].start;
                }
            }
            defer it.own_at += 1;
            return it.buf[it.own_at];
        }
    };
}

/// The prefix of `str` that fits in `cols` columns, with `ellipsis` written
/// in the last columns when something had to be dropped.
///
/// Returns a slice of `str` when everything fits and a slice of `str` cut at
/// a cluster boundary when it does not; the caller writes `ellipsis` itself,
/// because this allocates nothing and joins nothing.
pub fn fit(str: []const u8, cols: u16, ellipsis: []const u8, measure: Measure) []const u8 {
    const shown = prefix(str, cols, measure);
    if (shown.end == str.len) return str;
    const room = cols -| width(ellipsis, measure);
    return str[0..prefix(str[0..shown.end], room, measure).end];
}

/// `width` of a string nobody needs the whole of: its columns, or `most`
/// when it takes more. Reads no further than the cluster that passes `most`.
pub fn widthWithin(str: []const u8, most: u16, measure: Measure) u16 {
    const shown = prefix(str, most, measure);
    return if (shown.end == str.len) shown.columns else most;
}

/// Where the clusters of `str` that fit in `cols` columns end, and the
/// columns they take. Reads no further than the first that does not fit.
fn prefix(str: []const u8, cols: u16, measure: Measure) struct { end: usize, columns: u16 } {
    // Printable ASCII is a column a byte. With one byte more of it than
    // there are columns, no cluster that fits reaches past them, and what
    // follows that byte cannot make its cluster take no column.
    if (printableAscii(str[0..@min(str.len, @as(usize, cols) + 1)])) {
        const end = @min(str.len, cols);
        return .{ .end = end, .columns = @intCast(end) };
    }
    var columns: u16 = 0;
    var end: usize = 0;
    var it: Graphemes = .init(str);
    while (it.nextAt()) |found| {
        const w = graphemeWidth(found.bytes, measure);
        if (@as(u32, columns) + w > cols) break;
        columns += w;
        end = found.start + found.bytes.len;
    }
    return .{ .end = end, .columns = columns };
}

/// The suffix that fits in `cols` columns beside a leading `ellipsis`, for
/// paths and names whose end matters. Like `fit`, returns the whole string
/// when it fits, otherwise a slice cut at a grapheme boundary; the caller
/// writes the ellipsis first. No allocation and no joined string.
pub fn fitEnd(str: []const u8, cols: u16, ellipsis: []const u8, measure: Measure) []const u8 {
    var left = widthWide(str, measure);
    if (left <= cols) return str;
    const room = cols -| width(ellipsis, measure);
    var it: Graphemes = .init(str);
    while (it.nextAt()) |found| {
        if (left <= room) return str[found.start..];
        left -= graphemeWidth(found.bytes, measure);
    }
    return str[str.len..];
}

/// How much text has been read, for the tests that bound what a drawing reads.
/// What is read at compile time is not counted: there is no counter there.
pub const test_access = if (builtin.is_test) struct {
    const Count = aegis.units.Count(struct {}, usize);
    var steps: aegis.Atomic(Count) = .init(.fromRaw(0));
    var lookups: aegis.Atomic(Count) = .init(.fromRaw(0));
    var joins: aegis.Atomic(Count) = .init(.fromRaw(0));

    /// Times two cells' texts were held against the break rules.
    pub fn joined() usize {
        return joins.load(.monotonic).raw();
    }

    /// Clusters looked for by `Graphemes`, and clusters `graphemeWidth`
    /// measured from the tables, which printable ASCII never is.
    pub const Reads = struct { steps: usize, lookups: usize };

    /// Everything read so far.
    pub fn reads() Reads {
        return .{ .steps = steps.load(.monotonic).raw(), .lookups = lookups.load(.monotonic).raw() };
    }

    /// What was read after `before`.
    pub fn since(before: Reads) Reads {
        const now = reads();
        return .{ .steps = now.steps - before.steps, .lookups = now.lookups - before.lookups };
    }
} else struct {};

const testing = std.testing;
const expect = @import("shakedown").expect;

test "ascii is one column a byte" {
    try expect.equal(@as(u16, 5), width("hello", .wcwidth));
    try expect.equal(@as(u16, 5), width("hello", .unicode));
}

test "a cluster measured whole is two columns and measured per codepoint is not" {
    const astronaut = "\u{1f469}\u{200d}\u{1f680}";
    try expect.equal(@as(u16, 2), graphemeWidth(astronaut, .unicode));
    // A terminal that measures by codepoint gives the woman two columns and
    // the rocket the next two, the joiner none: four in all, and the grid
    // has to hold them where the terminal does.
    try expect.equal(@as(u16, 4), graphemeWidth(astronaut, .wcwidth));
    try expect.equal(@as(u16, 2), graphemeWidth("\u{4e2d}", .unicode));
    try expect.equal(@as(u16, 1), graphemeWidth("a", .unicode));
    try expect.equal(@as(u16, 1), graphemeWidth("\u{e9}", .unicode));
}

test "the parts of a cluster measured by codepoint are the cells a terminal gives it" {
    const cases = [_]struct { cluster: []const u8, parts: []const []const u8, cols: []const u2 }{
        .{ .cluster = "\u{1f469}\u{200d}\u{1f680}", .parts = &.{ "\u{1f469}\u{200d}", "\u{1f680}" }, .cols = &.{ 2, 2 } },
        .{ .cluster = "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", .parts = &.{ "\u{1f468}\u{200d}", "\u{1f469}\u{200d}", "\u{1f467}" }, .cols = &.{ 2, 2, 2 } },
        .{ .cluster = "e\u{301}", .parts = &.{"e\u{301}"}, .cols = &.{1} },
        .{ .cluster = "\u{26a0}\u{fe0f}", .parts = &.{"\u{26a0}\u{fe0f}"}, .cols = &.{1} },
        .{ .cluster = "\u{1f44b}\u{1f3fd}", .parts = &.{ "\u{1f44b}", "\u{1f3fd}" }, .cols = &.{ 2, 2 } },
        .{ .cluster = "\u{301}", .parts = &.{"\u{301}"}, .cols = &.{0} },
    };
    for (cases) |case| {
        var parts: Parts = .init(case.cluster, .narrow);
        var total: u16 = 0;
        for (case.parts, case.cols) |want, cols| {
            const got = parts.next().?;
            try testing.expectEqualStrings(want, got.bytes);
            try expect.equal(cols, got.cols);
            total += got.cols;
        }
        try testing.expect(parts.next() == null);
        try expect.equal(graphemeWidth(case.cluster, .wcwidth), total);
    }
    try testing.expect(combinesOnly("e\u{301}\u{302}"));
    try testing.expect(combinesOnly("a"));
    try testing.expect(!combinesOnly("\u{1f469}\u{200d}\u{1f680}"));
}

test "a combining mark adds no columns to the cluster it joins" {
    // e followed by a combining acute is one cluster of one column.
    try expect.equal(@as(u16, 1), graphemeWidth("e\u{301}", .unicode));
    try expect.equal(@as(u16, 1), width("e\u{301}", .unicode));
}

test "measured per codepoint, a mark, a selector and a joiner take no column" {
    // wcwidth(3) counts a nonspacing mark as nothing, even with no base.
    try expect.equal(@as(u16, 1), graphemeWidth("e\u{301}", .wcwidth));
    try expect.equal(@as(u16, 1), width("c\u{30e}", .wcwidth));
    try expect.equal(@as(u16, 0), graphemeWidth("\u{301}", .wcwidth));
    try expect.equal(@as(u16, 1), graphemeWidth("\u{2764}\u{fe0f}", .wcwidth));
    // a skin tone is an emoji of its own to wcwidth(3)
    try expect.equal(@as(u16, 2), graphemeWidth("\u{1f3fd}", .wcwidth));
    try expect.equal(@as(u16, 4), graphemeWidth("\u{1f44b}\u{1f3fd}", .wcwidth));
}

test "a cluster that begins with a codepoint of no column takes none where clusters are measured" {
    for ([_][]const u8{ "\u{1161}\u{903}", "\u{11a8}\u{903}", "\u{301}\u{903}" }) |cluster| {
        try expect.equal(@as(u16, 0), graphemeWidth(cluster, .unicode));
        // Told a width, a terminal draws all of it in the columns it was told.
        try testing.expect(graphemeWidth(cluster, .explicit) != 0);
        // By codepoint the mark is in a cell of its own, and what is before it in none.
        try expect.equal(@as(u16, 1), graphemeWidth(cluster, .wcwidth));
    }
    // A syllable begins with its consonant, and a prepended mark has a column.
    try expect.equal(@as(u16, 2), graphemeWidth("\u{1100}\u{1161}", .unicode));
    try expect.equal(@as(u16, 1), graphemeWidth("\u{903}", .unicode));
}

test "the clusters come out whole" {
    var it: Graphemes = .init("a\u{e9}\u{1f469}\u{200d}\u{1f680}\u{4e2d}");
    try testing.expectEqualStrings("a", it.next().?);
    try testing.expectEqualStrings("\u{e9}", it.next().?);
    try testing.expectEqualStrings("\u{1f469}\u{200d}\u{1f680}", it.next().?);
    try testing.expectEqualStrings("\u{4e2d}", it.next().?);
    try expect.equal(@as(?[]const u8, null), it.next());
}

test "the clusters are the break rules' whatever lies beside a run of ASCII" {
    // Runs of every length round the block the iterator reads ASCII by, with
    // what may combine with a run's last byte, or not, on either side.
    const beside = [_][]const u8{
        "",         "\u{301}", "\r\n", "\t",                         "\u{200d}",
        "\u{4e2d}", "\u{600}", "\xff", "\u{1f469}\u{200d}\u{1f680}", "\u{1f1e6}",
    };
    const run = corpus.repeat("a ", Graphemes.ascii_block);
    var buffer: [run.len + 32]u8 = undefined;
    for (beside) |before| for (beside) |after| for (0..run.len + 1) |len| {
        var text: std.ArrayList(u8) = .initBuffer(&buffer);
        text.appendSliceAssumeCapacity(before);
        text.appendSliceAssumeCapacity(run[0..len]);
        text.appendSliceAssumeCapacity(after);
        var it: Graphemes = .init(text.items);
        var want: xenoglyph.grapheme.Iterator(cluster_rules) = .init(text.items);
        while (want.nextSpan()) |span| {
            const found = it.nextAt().?;
            try expect.equal(span.start.raw(), found.start);
            try expect.equal(span.end.raw(), found.start + found.bytes.len);
        }
        try testing.expect(it.nextAt() == null);
        try testing.expect(it.next() == null);
    };
}

test "a string is read as its clusters are reached, not before" {
    // The string's end is written once the walk has begun: an iterator that
    // had already read it would take the mark for text of its own.
    var bytes: [1024]u8 = @splat('a');
    var it: Graphemes = .init(&bytes);
    for (0..8) |i| try expect.equal(i, it.nextAt().?.start);
    @memcpy(bytes[bytes.len - 3 ..], "e\u{301}");
    var last: []const u8 = "";
    while (it.next()) |g| last = g;
    try testing.expectEqualStrings("e\u{301}", last);
}

test "bytes that are not UTF-8 are a replacement each maximal subpart, and the next codepoint is whole" {
    // A three-byte sequence cut after two bytes, then a flag: the cut
    // sequence is one cluster and the flag is still a flag. Found by the
    // text input's fuzz, where the decoder took the flag's first byte into
    // the bad sequence and left three stray continuation bytes.
    const cases = [_]struct { text: []const u8, clusters: []const []const u8 }{
        .{ .text = "\xe4\xb8\u{1f1e6}\u{1f1e7}", .clusters = &.{ "\xe4\xb8", "\u{1f1e6}\u{1f1e7}" } },
        .{ .text = "a\xffb", .clusters = &.{ "a", "\xff", "b" } },
        .{ .text = "\xc3", .clusters = &.{"\xc3"} },
        .{ .text = "\xf0\x9f\x87e\u{301}", .clusters = &.{ "\xf0\x9f\x87", "e\u{301}" } },
        // An overlong lead and a surrogate are one byte and one subpart.
        .{ .text = "\xc0\xaf", .clusters = &.{ "\xc0", "\xaf" } },
        .{ .text = "\xed\xa0\x80x", .clusters = &.{ "\xed", "\xa0", "\x80", "x" } },
        .{ .text = "\xf4\x90\x80\x80", .clusters = &.{ "\xf4", "\x90", "\x80", "\x80" } },
    };
    for (cases) |case| {
        var it: Graphemes = .init(case.text);
        for (case.clusters) |want| try testing.expectEqualStrings(want, it.next().?);
        try expect.equal(@as(?[]const u8, null), it.next());
    }
    // A cut sequence takes the columns of its replacement character, itself
    // an ambiguous one, and what follows it is measured as itself.
    for ([_]Measure{ .wcwidth, .unicode, .{ .ambiguous = .wide }, .{ .method = .unicode, .ambiguous = .wide } }) |m| {
        try expect.equal(width("\u{fffd}", m) + width("\u{1f1e6}\u{1f1e7}", m), width("\xe4\xb8\u{1f1e6}\u{1f1e7}", m));
    }
}

test "wrapping by grapheme cuts wherever it must" {
    var rows: [8]Row = undefined;
    const n = wrap("abcdefgh", 3, .grapheme, .unicode, &rows);
    try expect.equal(@as(usize, 3), n);
    try testing.expectEqualStrings("abc", "abcdefgh"[rows[0].start..rows[0].end]);
    try testing.expectEqualStrings("def", "abcdefgh"[rows[1].start..rows[1].end]);
    try testing.expectEqualStrings("gh", "abcdefgh"[rows[2].start..rows[2].end]);
}

test "wrapping by word cuts at a space and eats it" {
    const str = "the quick brown fox";
    var rows: [8]Row = undefined;
    const n = wrap(str, 10, .word, .unicode, &rows);
    try expect.equal(@as(usize, 2), n);
    try testing.expectEqualStrings("the quick", str[rows[0].start..rows[0].end]);
    try testing.expectEqualStrings("brown fox", str[rows[1].start..rows[1].end]);
}

test "a word that fills the row exactly breaks at the space after it" {
    const str = "ab cd efg";
    var rows: [8]Row = undefined;
    const n = wrap(str, 5, .word, .unicode, &rows);
    try expect.equal(@as(usize, 2), n);
    try testing.expectEqualStrings("ab cd", str[rows[0].start..rows[0].end]);
    try expect.equal(@as(u16, 5), rows[0].columns);
    try testing.expectEqualStrings("efg", str[rows[1].start..rows[1].end]);
    // and several spaces at the edge are all eaten
    const spaced = "abcde   fg";
    const m = wrap(spaced, 5, .word, .unicode, &rows);
    try expect.equal(@as(usize, 2), m);
    try testing.expectEqualStrings("abcde", spaced[rows[0].start..rows[0].end]);
    try testing.expectEqualStrings("fg", spaced[rows[1].start..rows[1].end]);
}

test "spaces past the edge that end a line are no row of their own" {
    const Case = struct { text: []const u8, rows: []const []const u8 };
    const cases = [_]Case{
        .{ .text = "hello ", .rows = &.{"hello"} },
        .{ .text = "hello   ", .rows = &.{"hello"} },
        .{ .text = "hello \nworld", .rows = &.{ "hello", "world" } },
        .{ .text = "hello  \r\nworld", .rows = &.{ "hello", "world" } },
        .{ .text = "hello \n", .rows = &.{ "hello", "" } },
        .{ .text = "hello \n\nworld", .rows = &.{ "hello", "", "world" } },
    };
    var rows: [8]Row = undefined;
    for (cases) |case| for ([_]Wrap{ .grapheme, .word }) |mode| {
        const n = wrap(case.text, 5, mode, .unicode, &rows);
        try expect.equal(case.rows.len, n);
        for (case.rows, rows[0..n]) |want, row| try testing.expectEqualStrings(want, case.text[row.start..row.end]);
    };
}

test "a row a byte and one more hold every row a string wraps into" {
    for ([_][]const u8{ "", "\n", "\n\n", "abc", "a\nb\n", " a  b " }) |text| {
        var rows: [16]Row = undefined;
        for ([_]Wrap{ .none, .grapheme, .word }) |mode| {
            const all = wrap(text, 1, mode, .unicode, &rows);
            try testing.expect(all <= text.len + 1);
            try expect.equal(all, wrap(text, 1, mode, .unicode, rows[0 .. text.len + 1]));
        }
    }
    // An empty string and a newline alone take them all.
    var rows: [16]Row = undefined;
    try expect.equal(@as(usize, 1), wrap("", 1, .word, .unicode, &rows));
    try expect.equal(@as(usize, 3), wrap("\n\n", 1, .word, .unicode, &rows));
}

test "a cluster wider than the row takes a row of its own" {
    const str = "\u{1f680}\u{1f680}";
    var rows: [8]Row = undefined;
    for ([_]Wrap{ .grapheme, .word }) |mode| {
        const n = wrap(str, 1, mode, .unicode, &rows);
        try expect.equal(@as(usize, 2), n);
        try testing.expectEqualStrings("\u{1f680}", str[rows[0].start..rows[0].end]);
        try expect.equal(@as(u16, 2), rows[0].columns);
        try testing.expectEqualStrings("\u{1f680}", str[rows[1].start..rows[1].end]);
        // What takes no column before it is on that row too.
        const after = "\u{200b}\u{1f680}a";
        try expect.equal(@as(usize, 2), wrap(after, 1, mode, .unicode, &rows));
        try testing.expectEqualStrings("\u{200b}\u{1f680}", after[rows[0].start..rows[0].end]);
        try testing.expectEqualStrings("a", after[rows[1].start..rows[1].end]);
    }
}

test "a word longer than the row is cut anyway" {
    const str = "aaaaaaaaaaaa b";
    var rows: [8]Row = undefined;
    const n = wrap(str, 5, .word, .unicode, &rows);
    try expect.equal(@as(usize, 3), n);
    try testing.expectEqualStrings("aaaaa", str[rows[0].start..rows[0].end]);
    try testing.expectEqualStrings("aaaaa", str[rows[1].start..rows[1].end]);
    try testing.expectEqualStrings("aa b", str[rows[2].start..rows[2].end]);
}

test "word wrapping measures the prefix consumed past the previous break" {
    const str = "a abcde f";
    var rows: [8]Row = undefined;
    const n = wrap(str, 5, .word, .unicode, &rows);
    try expect.equal(@as(usize, 3), n);
    try testing.expectEqualStrings("a", str[rows[0].start..rows[0].end]);
    try expect.equal(@as(u16, 1), rows[0].columns);
    try testing.expectEqualStrings("abcde", str[rows[1].start..rows[1].end]);
    try expect.equal(@as(u16, 5), rows[1].columns);
    try testing.expectEqualStrings("f", str[rows[2].start..rows[2].end]);
    try expect.equal(@as(u16, 1), rows[2].columns);
}

test "a word longer than the row begins where it stands" {
    const Case = struct { text: []const u8, cols: u16, rows: []const []const u8 };
    const cases = [_]Case{
        .{ .text = "a bcdef", .cols = 4, .rows = &.{ "a bc", "def" } },
        .{ .text = "a bcdef g", .cols = 4, .rows = &.{ "a bc", "def", "g" } },
        // One column narrower than the word, and exactly as wide.
        .{ .text = "ab cdefg", .cols = 5, .rows = &.{ "ab", "cdefg" } },
        .{ .text = "ab cdefgh", .cols = 5, .rows = &.{ "ab cd", "efgh" } },
        // None of it fits beside the space: the row ends before the space.
        .{ .text = "abc defgh", .cols = 4, .rows = &.{ "abc", "defg", "h" } },
        .{ .text = "a \u{4e2d}\u{6587}", .cols = 3, .rows = &.{ "a", "\u{4e2d}", "\u{6587}" } },
        .{ .text = "  abcdef", .cols = 4, .rows = &.{ "  ab", "cdef" } },
        .{ .text = "a bcdef\ng", .cols = 4, .rows = &.{ "a bc", "def", "g" } },
        .{ .text = "a bcd\nefghi", .cols = 4, .rows = &.{ "a", "bcd", "efgh", "i" } },
    };
    var rows: [8]Row = undefined;
    for (cases) |case| {
        const n = wrap(case.text, case.cols, .word, .unicode, &rows);
        try expect.equal(case.rows.len, n);
        for (case.rows, rows[0..n]) |want, row| {
            try testing.expectEqualStrings(want, case.text[row.start..row.end]);
            try expect.equal(width(want, .unicode), row.columns);
        }
    }
}

test "a word is read ahead no further than a row is wide" {
    const long = "a " ++ corpus.repeat("b", 4096);
    var rows: [1]Row = undefined;
    const before = test_access.reads();
    try expect.equal(@as(usize, 1), wrap(long, 8, .word, .unicode, &rows));
    try testing.expectEqualStrings("a bbbbbb", long[rows[0].start..rows[0].end]);
    // Nine to the edge, and two more before the word is nine columns.
    try expect.equal(@as(usize, 11), test_access.since(before).steps);
}

test "a newline ends a row in every mode" {
    const str = "ab\ncd";
    var rows: [8]Row = undefined;
    for ([_]Wrap{ .none, .grapheme, .word }) |mode| {
        const n = wrap(str, 10, mode, .unicode, &rows);
        try expect.equal(@as(usize, 2), n);
        try testing.expectEqualStrings("ab", str[rows[0].start..rows[0].end]);
        try testing.expectEqualStrings("cd", str[rows[1].start..rows[1].end]);
    }
}

test "no wrapping drops the rest of the line and keeps the next" {
    const str = "abcdef\ngh";
    var rows: [8]Row = undefined;
    const n = wrap(str, 3, .none, .unicode, &rows);
    try expect.equal(@as(usize, 2), n);
    try testing.expectEqualStrings("abc", str[rows[0].start..rows[0].end]);
    try testing.expectEqualStrings("gh", str[rows[1].start..rows[1].end]);
}

test "no wrapping reads a line as far as the row's edge, however long the line is" {
    const long = corpus.repeat("a", 4096) ++ "\r\ngh";
    var rows: [8]Row = undefined;
    const before = test_access.reads();
    const n = wrap(long, 3, .none, .unicode, &rows);
    // Four clusters to the edge of the first row, and the second row's two
    // and its end.
    try expect.equal(@as(usize, 7), test_access.since(before).steps);
    try expect.equal(@as(usize, 2), n);
    try testing.expectEqualStrings("aaa", long[rows[0].start..rows[0].end]);
    try testing.expectEqualStrings("gh", long[rows[1].start..rows[1].end]);

    // A cut line whose newline ends the text is followed by an empty row,
    // and rows past what the caller has room for are left.
    try expect.equal(@as(usize, 2), wrap("abcd\n", 3, .none, .unicode, &rows));
    try expect.equal(Row{ .start = 5, .end = 5, .columns = 0 }, rows[1]);
    try expect.equal(@as(usize, 1), wrap("abcd\nef", 3, .none, .unicode, rows[0..1]));
}

test "clusters are found at compile time, where nothing is counted" {
    const second = comptime found: {
        var it: Graphemes = .init("ab");
        _ = it.next();
        break :found it.next().?;
    };
    try testing.expectEqualStrings("b", second);
}

test "a wide grapheme never straddles the end of a row" {
    const str = "a\u{4e2d}b";
    var rows: [8]Row = undefined;
    const n = wrap(str, 2, .grapheme, .unicode, &rows);
    try expect.equal(@as(usize, 3), n);
    try testing.expectEqualStrings("a", str[rows[0].start..rows[0].end]);
    try testing.expectEqualStrings("\u{4e2d}", str[rows[1].start..rows[1].end]);
    try expect.equal(@as(u16, 2), rows[1].columns);
    try testing.expectEqualStrings("b", str[rows[2].start..rows[2].end]);
}

test "fit keeps what fits and leaves room for the ellipsis" {
    try testing.expectEqualStrings("hello", fit("hello", 5, "\u{2026}", .unicode));
    try testing.expectEqualStrings("hel", fit("hello", 4, "\u{2026}", .unicode));
    try testing.expectEqualStrings("", fit("hello", 1, "\u{2026}", .unicode));
}

test "fit reads a string as far as the columns it has, however long the string is" {
    inline for (.{ "a", "\u{e9}", "\u{4e2d}" }) |glyph| {
        var reads: [2]test_access.Reads = undefined;
        for ([_][]const u8{ corpus.repeat(glyph, 42), corpus.repeat(glyph, 4096) }, &reads) |str, *read| {
            const before = test_access.reads();
            const kept = fit(str, 40, "\u{2026}", .unicode);
            read.* = test_access.since(before);
            try expect.equal(@as(u16, if (glyph.len == 3) 38 else 39), width(kept, .unicode));
        }
        try expect.equal(reads[0], reads[1]);
        // The columns there are, the ellipsis, and the room left beside it.
        try testing.expect(reads[1].steps <= 41 + 2 + 41);
    }
}

test "fit and the bounded width are the whole string measured, at every number of columns" {
    const strings = [_][]const u8{
        "",
        "hello",
        "hello\u{301}",
        "ab\u{4e2d}\u{6587}cd",
        "\u{301}a\u{200b}",
        "x#\u{fe0f}\u{20e3}y",
        "a\u{1f469}\u{200d}\u{1f680}\u{1f1e6}\u{1f1e7}\u{200b}",
        "ab\u{200b}\u{200b}cd\xff\u{301}",
    };
    for ([_]Measure{ .wcwidth, .unicode, .explicit, .{ .ambiguous = .wide } }) |measure| for (strings) |str| for ([_][]const u8{ "", "\u{2026}", "..." }) |ellipsis| for (0..14) |n| {
        const cols: u16 = @intCast(n);
        const whole = widthWide(str, measure);
        try expect.equal(@as(u16, @intCast(@min(whole, n))), widthWithin(str, cols, measure));
        const kept = fit(str, cols, ellipsis, measure);
        if (whole <= n) {
            try expect.equal(str.len, kept.len);
            continue;
        }
        // The longest run of whole clusters that fits beside the ellipsis.
        const room = n -| width(ellipsis, measure);
        var end: usize = 0;
        var used: usize = 0;
        var it: Graphemes = .init(str);
        while (it.nextAt()) |found| {
            used += graphemeWidth(found.bytes, measure);
            if (used > room) break;
            end = found.start + found.bytes.len;
        }
        try expect.equal(end, kept.len);
    };
}

test "width never overflows on a very long string" {
    const long = corpus.repeat("a", 1024);
    try expect.equal(@as(u16, 1024), width(long, .wcwidth));
}

test "saturated width does not make fit or wrap accept an overlong string" {
    const long = corpus.repeat("a", 65536);
    try expect.equal(std.math.maxInt(u16), width(long, .unicode));
    try expect.equal(@as(usize, 65534), fit(long, std.math.maxInt(u16), "…", .unicode).len);

    var rows: [2]Row = undefined;
    const n = wrap(long, std.math.maxInt(u16), .grapheme, .unicode, &rows);
    try expect.equal(@as(usize, 2), n);
    try expect.equal(@as(u16, std.math.maxInt(u16)), rows[0].columns);
    try expect.equal(@as(u16, 1), rows[1].columns);
}

/// Whether the two width models disagree about a cluster.
///
/// One printable ASCII byte is one column under every model, which is the
/// fast path and almost every cell. Beyond it, measuring by codepoint and
/// measuring by cluster are compared: a cluster they disagree about is a
/// cluster the terminal and this package may put in different columns, and a
/// row holding one is repainted rather than diffed. Both models give an
/// ambiguous character the columns `ambiguous` says.
pub fn disagrees(grapheme: []const u8, ambiguous: Ambiguous) bool {
    if (grapheme.len == 1 and grapheme[0] >= 0x20 and grapheme[0] < 0x7f) return false;
    return graphemeWidth(grapheme, .{ .method = .wcwidth, .ambiguous = ambiguous }) !=
        graphemeWidth(grapheme, .{ .method = .unicode, .ambiguous = ambiguous });
}

/// `disagrees` for a cluster already measured: `cols` is its width by
/// `measure`, so only the model that did not measure it is asked.
pub fn drifts(grapheme: []const u8, cols: u16, measure: Measure) bool {
    if (grapheme.len == 1 and grapheme[0] >= 0x20 and grapheme[0] < 0x7f) return false;
    return switch (measure.method) {
        .wcwidth => cols != graphemeWidth(grapheme, .{ .method = .unicode, .ambiguous = measure.ambiguous }),
        .unicode => cols != graphemeWidth(grapheme, .{ .method = .wcwidth, .ambiguous = measure.ambiguous }),
        // A told width is neither model's.
        .explicit => disagrees(grapheme, measure.ambiguous),
    };
}

test "a measured cluster drifts exactly when the two models disagree about it" {
    const clusters = [_][]const u8{ "a", "\u{7f}", "\u{e9}", "e\u{301}", "\u{4e2d}", "\u{301}", "\u{26a0}\u{fe0f}", "\u{200b}", "\u{1f469}\u{200d}\u{1f680}", "\u{d4e}a", "\u{1f3fd}", "\u{1f1e6}\u{1f1e7}", "\xe4\xb8", "\u{1100}\u{1161}" };
    for (clusters) |g| for ([_]Method{ .wcwidth, .unicode, .explicit }) |method| for ([_]Ambiguous{ .narrow, .wide }) |ambiguous| {
        const measure: Measure = .{ .method = method, .ambiguous = ambiguous };
        try expect.equal(disagrees(g, ambiguous), drifts(g, graphemeWidth(g, measure), measure));
    };
}

test "the canonical disagreement is the warning sign with a presentation selector" {
    // U+26A0 followed by VS16: a narrow dingbat and a zero-width combiner to
    // one model, a wide emoji to the other.
    try testing.expect(disagrees("\u{26a0}\u{fe0f}", .narrow));
    try testing.expect(!disagrees("a", .narrow));
    try testing.expect(!disagrees("\u{4e2d}", .narrow));
}

test "a clustering terminal joins a cell to the one before it by the break rules, as Ghostty does" {
    // Regional indicators pair, and only pair: a third starts a new flag.
    try testing.expect(joinsCell("\u{1f1e6}", "\u{1f1e7}"));
    try testing.expect(!joinsCell("\u{1f1e6}\u{1f1e7}", "\u{1f1e8}"));
    try testing.expect(!joinsCell("a", "\u{1f1e7}"));
    try testing.expect(!joinsCell("\u{1f1e6}", "a"));
    // A skin-tone modifier joins an emoji it modifies and nothing else.
    try testing.expect(joinsCell("\u{1f44d}", "\u{1f3fb}"));
    try testing.expect(!joinsCell("a", "\u{1f3fb}"));
    // A spacing mark joins whatever it follows, a space and a wide base
    // included.
    try testing.expect(joinsCell("\u{915}", "\u{903}"));
    try testing.expect(joinsCell("a", "\u{903}"));
    try testing.expect(joinsCell(" ", "\u{903}"));
    try testing.expect(joinsCell("\u{4e2d}", "\u{903}"));
    // And what a program writes every day joins nothing.
    try testing.expect(!joinsCell("a", "b"));
    try testing.expect(!joinsCell("\u{4e2d}", "\u{4e2d}"));
    try testing.expect(!joinsCell("", "\u{903}"));
}

test "a cell takes the text that joins it, and the columns that text gives it" {
    const cases = [_]struct { held: []const u8, cols: u16, next: []const u8, len: usize, grown: u16 }{
        // Two marks at once, and not the letter after them.
        .{ .held = "e", .cols = 1, .next = "\u{301}\u{302}x", .len = 4, .grown = 1 },
        .{ .held = "e", .cols = 1, .next = "x\u{301}", .len = 0, .grown = 1 },
        // The half that makes a flag of a half, and not the one after it.
        .{ .held = "\u{1f1e6}", .cols = 2, .next = "\u{1f1e7}\u{1f1e8}", .len = 4, .grown = 2 },
        // A spacing mark widens the cell, the mark after it does not.
        .{ .held = "a", .cols = 1, .next = "\u{903}\u{301}", .len = 5, .grown = 2 },
        // What changes the columns after the first is left for the next call.
        .{ .held = "a", .cols = 1, .next = "\u{301}\u{903}", .len = 2, .grown = 1 },
        // The selectors, after a character that has both presentations and
        // after one that has not.
        .{ .held = "\u{26a0}", .cols = 1, .next = "\u{fe0f}", .len = 3, .grown = 2 },
        .{ .held = "\u{231a}", .cols = 2, .next = "\u{fe0e}", .len = 3, .grown = 1 },
        .{ .held = "\u{4e2d}", .cols = 2, .next = "\u{fe0e}", .len = 3, .grown = 2 },
        // A control joins nothing, whatever is before it.
        .{ .held = "\u{d4e}", .cols = 1, .next = "\u{85}", .len = 0, .grown = 1 },
        .{ .held = "", .cols = 1, .next = "\u{301}", .len = 0, .grown = 1 },
    };
    for (cases) |case| {
        try expect.equal(Joined{ .len = case.len, .cols = case.grown }, joinedRun(case.held, case.cols, case.next, 64, .cluster, .narrow));
    }
    // By codepoint, only what takes no column joins.
    try expect.equal(Joined{ .len = 3, .cols = 1 }, joinedRun("\u{26a0}", 1, "\u{fe0f}", 64, .codepoint, .narrow));
    try expect.equal(Joined{ .len = 0, .cols = 1 }, joinedRun("a", 1, "\u{903}", 64, .codepoint, .narrow));
    try expect.equal(Joined{ .len = 0, .cols = 2 }, joinedRun("\u{1f1e6}", 2, "\u{1f1e7}", 64, .codepoint, .narrow));
    // No more than there is room for, and whole codepoints.
    try expect.equal(Joined{ .len = 2, .cols = 1 }, joinedRun("e", 1, "\u{301}\u{302}", 3, .cluster, .narrow));
}

test "a cell of printable ASCII beside one ending in it is answered as the break rules answer it" {
    // The shortcut, against the rules it stands for: every printable pair,
    // after every kind of cluster the state could carry into the boundary
    // -- a prepend, a flag half, a joiner, an Indic linker, a Hangul
    // syllable, an ill-formed tail.
    const heads = [_][]const u8{
        "",         "\u{600}",  "\u{1f1e6}", "\u{1f44d}\u{200d}",  "\u{915}\u{94d}",
        "\u{1100}", "\xe4\xb8", "\u{301}",   "\u{1f1e6}\u{1f1e7}", "\u{200d}",
    };
    var held: [16]u8 = undefined;
    for (heads) |head| {
        for (0x20..0x7f) |a| {
            @memcpy(held[0..head.len], head);
            held[head.len] = @intCast(a);
            const h = held[0 .. head.len + 1];
            for (0x20..0x7f) |b| {
                const next = [_]u8{@intCast(b)};
                try expect.equal(joinsCellByRules(h, &next), joinsCell(h, &next));
                // And the same before a cluster that starts with it.
                const more = [_]u8{ @intCast(b), 0xcc, 0x81 };
                try expect.equal(joinsCellByRules(h, &more), joinsCell(h, &more));
            }
        }
    }
}

test "fitEnd keeps the end with room for a leading ellipsis on cluster boundaries" {
    try testing.expectEqualStrings("path", fitEnd("long/path", 5, "…", .unicode));
    try testing.expectEqualStrings("path", fitEnd("path", 4, "…", .unicode));
    try testing.expectEqualStrings("á", fitEnd("long/á", 2, "…", .unicode));
    try testing.expectEqualStrings("👩‍🚀", fitEnd("long/👩‍🚀", 3, "…", .unicode));
    try testing.expectEqualStrings("", fitEnd("long/👩‍🚀", 3, "…", .wcwidth));
    try testing.expectEqualStrings("é🇵🇹", fitEnd("long/é🇵🇹", 4, "…", .unicode));
    try testing.expectEqualStrings("", fitEnd("long/中", 2, "…", .unicode));
    try testing.expectEqualStrings("", fitEnd("path", 0, "…", .unicode));
    try testing.expectEqualStrings("", fitEnd("path", 1, "…", .unicode));
    try testing.expectEqualStrings("", fitEnd("path", 2, "...", .unicode));
    try testing.expectEqualStrings("ath", fitEnd("path", 3, "", .unicode));
}

test "fitEnd counts beyond saturated width and keeps a very long path's suffix" {
    const long = try testing.allocator.alloc(u8, 70000);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    @memcpy(long[long.len - 4 ..], "name");
    try testing.expectEqualStrings("name", fitEnd(long, 5, "…", .unicode));
    try expect.equal(@as(usize, 65534), fitEnd(long, std.math.maxInt(u16), "…", .unicode).len);
}

test "prepend characters keep their standalone column in codepoint measurement" {
    const repha = "\u{d4e}";
    try expect.equal(@as(u16, 1), graphemeWidth(repha, .wcwidth));
    try expect.equal(@as(u16, 1), graphemeWidth(repha, .unicode));
    try expect.equal(@as(u16, 2), graphemeWidth(repha ++ "a", .wcwidth));
    // Measured whole, the prepend and the letter it joins are two columns,
    // as a terminal in mode 2027 draws them: a code point after the first
    // that takes a column of its own makes the cluster wide.
    try expect.equal(@as(u16, 2), graphemeWidth(repha ++ "a", .unicode));
    var parts = Parts.init(repha ++ "a", .narrow);
    try expect.equal(@as(u2, 1), parts.next().?.cols);
    try expect.equal(@as(u2, 1), parts.next().?.cols);
    try testing.expect(parts.next() == null);
}

test "an ambiguous character takes one column or two, as the measure says" {
    const wide = [_]Measure{
        .{ .method = .wcwidth, .ambiguous = .wide },
        .{ .method = .unicode, .ambiguous = .wide },
        .{ .method = .explicit, .ambiguous = .wide },
    };
    for ([_]Measure{ .wcwidth, .unicode, .explicit }, wide) |narrow, w| {
        try expect.equal(narrow.method, w.method);
        for ([_][]const u8{ "\u{2502}", "\u{2588}", "\u{2022}", "\u{2192}", "\u{e9}", "\u{fffd}" }) |ambiguous| {
            try expect.equal(@as(u16, 1), graphemeWidth(ambiguous, narrow));
            try expect.equal(@as(u16, 2), graphemeWidth(ambiguous, w));
        }
        // What is not ambiguous takes what it takes: ASCII, a letter and its
        // mark, a wide letter, and a mark alone, which is ambiguous in the
        // standard and still takes nothing of its own.
        for ([_][]const u8{ "a", "e\u{301}", "\u{4e2d}", "\u{2801}", "\u{301}" }) |plain| {
            try expect.equal(graphemeWidth(plain, narrow), graphemeWidth(plain, w));
        }
        try expect.equal(@as(u16, 4), width("a\u{2502}b", w));
        try testing.expectEqualStrings("a\u{2502}", fit("a\u{2502}b", 3, "", w));
        try testing.expectEqualStrings("\u{2502}b", fitEnd("a\u{2502}b", 3, "", w));
        // An ellipsis of two columns leaves room for one letter in three.
        try testing.expectEqualStrings("h", fit("hello", 3, "\u{2026}", w));
        try testing.expectEqualStrings("o", fitEnd("hello", 3, "\u{2026}", w));
        var rows: [4]Row = undefined;
        try expect.equal(@as(usize, 2), wrap("\u{2502}\u{2502}", 3, .grapheme, w, &rows));
        try expect.equal(@as(u16, 2), rows[0].columns);
    }
}

test "the parts and the drift of an ambiguous cluster follow its width" {
    // An ambiguous character and a mark on it are one part.
    var narrow: Parts = .init("\u{2502}\u{301}", .narrow);
    try expect.equal(@as(u2, 1), narrow.next().?.cols);
    try testing.expect(narrow.next() == null);
    var wide: Parts = .init("\u{2502}\u{301}", .wide);
    try expect.equal(@as(u2, 2), wide.next().?.cols);
    try testing.expect(wide.next() == null);
    // Both models give a lone ambiguous character the same columns.
    for ([_]Ambiguous{ .narrow, .wide }) |ambiguous| {
        try testing.expect(!disagrees("\u{2502}", ambiguous));
        try testing.expect(!disagrees("\u{e9}", ambiguous));
    }
    // An arrow with an emoji selector is two columns to a terminal measuring
    // clusters. Measured by codepoint it is one when ambiguous characters are
    // narrow, and two when they are wide.
    try testing.expect(disagrees("\u{2194}\u{fe0f}", .narrow));
    try testing.expect(!disagrees("\u{2194}\u{fe0f}", .wide));
    try testing.expect(combinesOnly("\u{2502}\u{301}"));
    try testing.expect(!combinesOnly("\u{2502}\u{200d}\u{2502}"));
}

test "a default glyph wider than its place is ASCII, and any other is drawn as given" {
    const defaults = [_][]const u8{ "\u{2502}", "\u{254c}" };
    const wide: Measure = .{ .ambiguous = .wide };
    try testing.expectEqualStrings("\u{2502}", fallback("\u{2502}", &defaults, "|", .wcwidth));
    try testing.expectEqualStrings("|", fallback("\u{2502}", &defaults, "|", wide));
    // A dashed line is narrow on every terminal.
    try testing.expectEqualStrings("\u{254c}", fallback("\u{254c}", &defaults, "|", wide));
    try testing.expectEqualStrings("\u{2551}", fallback("\u{2551}", &defaults, "|", wide));
}
