//! Finding the frame whose rows moved, and writing it as a scroll.
//!
//! A frame in which the text scrolled by one row differs from the last one in
//! every row, so a diff repaints the whole screen for something the terminal
//! can do in a dozen bytes. This hashes the rows of both frames, looks for the
//! one offset that explains the most of them, checks the cells rather than
//! trusting the hashes, and writes a scrolling region and a scroll.
//!
//! It is conservative by construction: the offset has to explain at least two
//! rows that really changed, the band has to be longer than the distance
//! moved, and every row in it is compared cell by cell before a byte is
//! written. When any of that fails the frame is drawn the ordinary way, which
//! is correct and only costs more.
//!
//! What this file will never do: guess. A row that matches by hash and not by
//! cells is not a match.

const builtin = @import("builtin");
const std = @import("std");
const morse = @import("../dependencies.zig").morse;
const cellmod = @import("../cell.zig");
const screen = @import("../screen.zig");
const aegis = @import("../dependencies.zig").aegis;
const Caps = @import("../caps.zig").Caps;

const Cell = cellmod.internal.StoredCell;
const Profile = morse.Color.Profile;
const Screen = screen.Screen;
const Writer = std.Io.Writer;
const assert = aegis.assert.invariant;

/// The fewest rows an offset must explain before a scroll is worth writing.
const min_moved_rows = 2;
/// The fewest dirty rows before it is worth hashing the frame at all. Below
/// this a scroll cannot save more than it costs to look for one.
const min_dirty_rows = 3;

/// The scroll detection over a renderer's own frames. `render` is the file
/// that defines `Renderer`, handed in because it sits above this one.
pub fn Rows(comptime render: type) type {
    return struct {
        const Renderer = render.Renderer;

        /// Writes this frame's rows as a scroll if they are one, and tells the
        /// previous frame that they moved. Returns how many rows the terminal moved,
        /// or null when the frame is not a scroll.
        pub fn apply(r: *Renderer, comptime fit: Profile, out: *Writer, s: *Screen) Renderer.Error!?u32 {
            const found = detect(r, fit, s) orelse return null;
            const rows = r.dimensions().rows;

            // The vacated rows are filled with the terminal's current background, so
            // the style has to be the one a blank cell is in.
            try render.internal.hideForWrite(r, out);
            var ignored: Renderer.Stats = .{};
            try render.internal.setStyle(r, out, .{}, &ignored);
            try render.internal.setLink(r, out, s, .none, &ignored);

            const whole = found.top == 0 and found.bottom == rows - 1;
            if (!whole) try morse.scrollRegion(out, found.top + 1, found.bottom + 1);
            if (found.up) {
                try morse.scrollUp(out, found.distance);
            } else {
                try morse.scrollDown(out, found.distance);
            }
            if (!whole) try morse.scrollRegionReset(out);
            r.own_cursor = null;

            render.internal.shiftPrev(r, found.top, found.bottom, found.distance, found.up);
            return @as(u32, found.bottom - found.top) + 1;
        }

        /// Looks for the offset that explains the most rows, then for the longest
        /// band of rows it explains, then checks that band cell by cell.
        fn detect(r: *Renderer, comptime fit: Profile, s: *const Screen) ?Found {
            const caps = r.caps;
            const rows = r.dimensions().rows;
            // Without SU and SD there is nothing to write the scroll with.
            if (!caps.su) return null;
            if (rows < 3 or r.repaint_all) return null;
            if (s.damage.count() < min_dirty_rows) return null;
            for (r.force) |f| if (f) return null;

            // Fewer rows that changed than an offset must explain is no
            // scroll, however many were cleared and drawn the same.
            var changed: u32 = 0;
            for (0..rows) |i| {
                if (!rowsEqual(fit, screen.internal.row(s, @intCast(i)), render.internal.prevRow(r, @intCast(i)), caps)) changed += 1;
                if (changed == min_moved_rows) break;
            } else return null;

            // Two hashes a row, this frame's and the last one's, sized at resize.
            assert(r.hashes.len == @as(usize, rows) * 2, "r.hashes.len == @as(usize, rows) * 2");
            const now = r.hashes[0..rows];
            const was = r.hashes[rows..][0..rows];
            for (0..rows) |i| {
                const held = screen.internal.row(s, @intCast(i));
                const before = render.internal.prevRow(r, @intCast(i));
                now[i] = hashRow(fit, held, caps);
                was[i] = if (rowsEqual(fit, held, before, caps)) now[i] else hashRow(fit, before, caps);
            }

            const offset = bestOffset(now, was) orelse return null;
            const band = longestBand(now, was, offset) orelse return null;

            const distance: u16 = @intCast(@abs(offset));
            if (band.last - band.first + 1 <= distance) return null;

            const up = offset < 0;
            const top = if (up) band.first else band.first - distance;
            const bottom = if (up) band.last + distance else band.last;
            if (up and bottom >= rows) return null;
            if (!up and band.first < distance) return null;
            // Rows inside the screen move alone only in a region of their own.
            if (!caps.decstbm and (top > 0 or bottom + 1 < rows)) return null;

            var i = band.first;
            while (i <= band.last) : (i += 1) {
                const source: u16 = if (up) i + distance else i - distance;
                if (!rowsEqual(fit, screen.internal.row(s, i), render.internal.prevRow(r, source), caps)) return null;
            }

            // A region whose edge runs through text drawn more than one row tall
            // tears it: the rows inside move and the rest of the block does not,
            // and a terminal clears a block it no longer holds whole. Either frame
            // is enough to refuse, because the terminal holds the one and is about
            // to be given the other.
            if (top > 0 and (tallAcross(render.internal.prevRow(r, top - 1), render.internal.prevRow(r, top)) or tallAcross(screen.internal.row(s, top - 1), screen.internal.row(s, top)))) return null;
            if (bottom + 1 < rows and (tallAcross(render.internal.prevRow(r, bottom), render.internal.prevRow(r, bottom + 1)) or tallAcross(screen.internal.row(s, bottom), screen.internal.row(s, bottom + 1)))) return null;
            // The region holds the band and the rows it moves into: inside the
            // screen, and longer than the distance, or nothing would stay.
            assert(distance > 0, "distance > 0");
            assert(bottom < rows, "bottom < rows");
            assert(bottom - top + 1 > distance, "bottom - top + 1 > distance");
            return .{ .top = top, .bottom = bottom, .distance = distance, .up = up };
        }

        /// A row's contents as one number, so two frames can be compared row by row
        /// before they are compared cell by cell.
        fn hashRow(comptime fit: Profile, cells: []const Cell, caps: Caps) u64 {
            if (builtin.is_test) _ = test_access.hashes.fetchAddWrapping(.fromRaw(1), .monotonic);
            if (render.heldAs(fit, caps)) return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(cells));
            // What the terminal shows, a stretch of cells at a time: fed to the hash
            // one cell at a time, the streaming state costs more than the hashing.
            // The value is the same however the input is cut.
            var h: std.hash.Wyhash = .init(0);
            var seen: [64]Cell = undefined;
            var i: usize = 0;
            while (i < cells.len) {
                const n = @min(seen.len, cells.len - i);
                for (seen[0..n], cells[i..][0..n]) |*to, c| to.* = render.visibleAs(fit, c, caps);
                h.update(std.mem.sliceAsBytes(seen[0..n]));
                i += n;
            }
            return h.final();
        }

        /// Whether two rows hold the same thing, which is what a hash match is
        /// checked against.
        fn rowsEqual(comptime fit: Profile, a: []const Cell, b: []const Cell, caps: Caps) bool {
            if (a.len != b.len) return false;
            if (render.heldAs(fit, caps)) return std.mem.eql(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
            for (a, b) |x, y| if (!render.visibleAs(fit, x, caps).eql(y)) return false;
            return true;
        }
    };
}

/// A scroll the renderer could write instead of a repaint.
const Found = struct {
    /// The first row of the scrolling region.
    top: u16,
    /// The last row of it.
    bottom: u16,
    /// How many rows the contents move.
    distance: u16,
    /// Whether they move up, the way a terminal scrolls when something is
    /// written past the last row.
    up: bool,
};

/// Whether a block of text drawn more than one row tall may run from one
/// row into the next: both hold a cell of such a block in the same column.
/// Two blocks that only touch answer yes too, which costs a repaint and
/// never a torn block.
fn tallAcross(above: []const Cell, below: []const Cell) bool {
    for (above, below) |a, b| {
        if (a.shape.scale > 1 and b.shape.scale > 1) return true;
    }
    return false;
}

/// The row offset that explains the most rows that really changed, or null
/// when no offset explains enough of them.
fn bestOffset(now: []const u64, was: []const u64) ?i32 {
    const rows: i32 = @intCast(now.len);
    var best: i32 = 0;
    var best_count: u32 = 0;
    var d: i32 = -(rows - 1);
    while (d <= rows - 1) : (d += 1) {
        if (d == 0) continue;
        var n: u32 = 0;
        var i: i32 = 0;
        while (i < rows) : (i += 1) {
            const j = i - d;
            if (j < 0 or j >= rows) continue;
            const iu: usize = @intCast(i);
            const ju: usize = @intCast(j);
            if (now[iu] == was[ju] and now[iu] != was[iu]) n += 1;
        }
        if (n > best_count) {
            best_count = n;
            best = d;
        }
    }
    if (best_count < min_moved_rows) return null;
    return best;
}

/// The longest run of rows an offset explains, and how many of them really
/// changed.
fn longestBand(now: []const u64, was: []const u64, offset: i32) ?struct { first: u16, last: u16 } {
    const rows: i32 = @intCast(now.len);
    var best_first: i32 = -1;
    var best_last: i32 = -1;
    var best_moved: u32 = 0;

    var run_first: i32 = -1;
    var moved: u32 = 0;
    var i: i32 = 0;
    while (i <= rows) : (i += 1) {
        const j = if (i < rows) i - offset else -1;
        const ok = i < rows and j >= 0 and j < rows and
            now[@intCast(i)] == was[@intCast(j)];
        if (ok) {
            if (run_first < 0) {
                run_first = i;
                moved = 0;
            }
            if (now[@intCast(i)] != was[@intCast(i)]) moved += 1;
            continue;
        }
        if (run_first >= 0) {
            const length = i - run_first;
            const best_length = best_last - best_first + 1;
            if (moved >= min_moved_rows and (best_first < 0 or length > best_length)) {
                best_first = run_first;
                best_last = i - 1;
                best_moved = moved;
            }
            run_first = -1;
        }
    }
    if (best_first < 0) return null;
    return .{ .first = @intCast(best_first), .last = @intCast(best_last) };
}

pub const test_access = if (builtin.is_test) struct {
    const Count = aegis.units.Count(struct {}, usize);
    var hashes: aegis.Atomic(Count) = .init(.fromRaw(0));

    /// Rows hashed so far.
    pub fn hashed() usize {
        return hashes.load(.monotonic).raw();
    }
} else struct {};
