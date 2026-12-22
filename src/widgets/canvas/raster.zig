//! RGBA storage and bounded, antialiased terminal drawing primitives.
//! Pixels are straight alpha. No palette, glow, transport or clock lives here.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("../../dependencies.zig").aegis;
const visor = @import("../base.zig");

pub const Blend = enum { normal, additive };

/// A pixel stroke. Width is in output pixels, independent of plot bounds.
pub const Paint = struct {
    rgba: [4]u8 = .{ 255, 255, 255, 255 },
    blend: Blend = .normal,
    width: f64 = 1,
};

/// Owned RGBA storage. Borrow pixels until resize or deinit; drawing never reallocates.
pub const Surface = struct {
    /// Private: the allocator the pixels come from.
    gpa: std.mem.Allocator,
    /// Private: the width in pixels.
    width: u32,
    /// Private: the height in pixels.
    height: u32,
    /// Private: the RGBA bytes, four a pixel, row after row.
    own_pixels: []u8,

    /// What `init` and `resize` fail with: memory, or a size that is zero or
    /// too many bytes to address.
    pub const InitError = std.mem.Allocator.Error || error{InvalidSize};
    /// The same as `InitError`.
    pub const ResizeError = InitError;

    pub fn init(gpa: std.mem.Allocator, width: u32, height: u32) InitError!Surface {
        if (width == 0 or height == 0 or @as(u64, width) * height > std.math.maxInt(usize) / 4) return error.InvalidSize;
        const storage = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(storage, 0);
        return .{ .gpa = gpa, .width = width, .height = height, .own_pixels = storage };
    }

    /// Dimensions copied from the geometry this allocation owns.
    pub fn dimensions(s: *const Surface) visor.Pixels {
        return .{ .width = s.width, .height = s.height };
    }

    /// Straight-alpha RGBA bytes borrowed read-only until resize or deinit.
    pub fn pixels(s: *const Surface) []const u8 {
        return s.own_pixels;
    }

    /// Straight-alpha RGBA bytes borrowed for editing until resize or deinit.
    /// The slice's descriptor is a copy; storage and bounds stay with Surface.
    pub fn pixelsMut(s: *Surface) []u8 {
        return s.own_pixels;
    }

    /// Replaces geometry and storage together with a cleared surface.
    /// An unchanged size keeps pixels and borrows; failure leaves them intact.
    pub fn resize(s: *Surface, width: u32, height: u32) ResizeError!void {
        if (s.width == width and s.height == height) return;
        const prepared = try Surface.init(s.gpa, width, height);
        s.gpa.free(s.own_pixels);
        s.* = prepared;
    }

    pub fn deinit(s: *Surface) void {
        s.gpa.free(s.own_pixels);
        s.* = undefined;
    }

    pub fn clear(s: *Surface) void {
        @memset(s.own_pixels, 0);
    }

    fn blend(s: *Surface, x: u32, y: u32, paint: Paint, coverage: f64) void {
        const a = coverage * @as(f64, @floatFromInt(paint.rgba[3])) / 255;
        if (a <= 0) return;
        const i = (@as(usize, y) * s.width + x) * 4;
        const old = @as(f64, @floatFromInt(s.own_pixels[i + 3])) / 255;
        const alpha = switch (paint.blend) {
            .normal => a + old * (1 - a),
            .additive => @min(1, a + old),
        };
        for (0..3) |k| {
            const src: f64 = @floatFromInt(paint.rgba[k]);
            const dst: f64 = @floatFromInt(s.own_pixels[i + k]);
            const value = switch (paint.blend) {
                .normal => (src * a + dst * old * (1 - a)) / alpha,
                .additive => dst + src * a,
            };
            s.own_pixels[i + k] = @intFromFloat(@round(std.math.clamp(value, 0, 255)));
        }
        s.own_pixels[i + 3] = @intFromFloat(@round(alpha * 255));
    }

    /// A round-ended stroke, clipped to the output before visiting pixels.
    pub fn line(s: *Surface, a: [2]f64, b: [2]f64, paint: Paint) void {
        if (!valid(a) or !valid(b) or !std.math.isFinite(paint.width) or paint.width <= 0) return;
        const r = paint.width / 2;
        const area = s.box(.{ @min(a[0], b[0]) - r - 0.5, @min(a[1], b[1]) - r - 0.5 }, .{ @max(a[0], b[0]) + r + 0.5, @max(a[1], b[1]) + r + 0.5 });
        if (needsWide(a) or needsWide(b) or paint.width > 1e50) {
            s.lineWide(a, b, paint, area);
            return;
        }
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const length = dx * dx + dy * dy;
        var y = area[1];
        while (y < area[3]) : (y += 1) {
            const py: f64 = @floatFromInt(y);
            const across = s.reached(a, b, r, py);
            var x = @max(area[0], across[0]);
            const end = @min(area[2], across[1]);
            while (x < end) : (x += 1) {
                if (builtin.is_test) _ = test_access.visited.fetchAddWrapping(.fromRaw(1), .monotonic);
                const px: f64 = @floatFromInt(x);
                const t = if (length == 0) 0 else std.math.clamp(((px - a[0]) * dx + (py - a[1]) * dy) / length, 0, 1);
                const ex = px - a[0] - t * dx;
                const ey = py - a[1] - t * dy;
                s.blend(x, y, paint, std.math.clamp(r + 0.5 - @sqrt(ex * ex + ey * ey), 0, 1));
            }
        }
    }

    /// The pixels of row `py` a stroke of half width `r` from `a` to `b` can
    /// cover: the first, and one past the last. A pixel is covered from no
    /// further than `r` and a half, so only the part of the segment whose
    /// height is that near the row counts, and that much to its sides.
    /// Widened by more than what the arithmetic here and of a pixel's own
    /// distance rounds, so no pixel with any coverage is left out.
    fn reached(s: *const Surface, a: [2]f64, b: [2]f64, r: f64, py: f64) [2]u32 {
        const extent = @abs(a[0]) + @abs(a[1]) + @abs(b[0]) + @abs(b[1]) + r + @as(f64, @floatFromInt(s.width)) + @as(f64, @floatFromInt(s.height));
        const reach = r + 0.5 + extent * 1e-12;
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        // Where along the segment it enters and leaves the row's reach.
        var from = a[0];
        var to = b[0];
        if (dy != 0) {
            from = a[0] + std.math.clamp((py - reach - a[1]) / dy, 0, 1) * dx;
            to = a[0] + std.math.clamp((py + reach - a[1]) / dy, 0, 1) * dx;
        }
        return .{ edge(@ceil(@min(from, to) - reach), s.width), edge(@floor(@max(from, to) + reach) + 1, s.width) };
    }

    /// A circle transformed into an ellipse by the plot's axes.
    pub fn ellipse(s: *Surface, center: [2]f64, radii: [2]f64, filled: bool, paint: Paint) void {
        if (!valid(center) or !valid(radii) or radii[0] <= 0 or radii[1] <= 0 or !std.math.isFinite(paint.width) or paint.width <= 0) return;
        const half = if (filled) 0 else paint.width / 2;
        const area = s.box(.{ center[0] - radii[0] - half - 0.5, center[1] - radii[1] - half - 0.5 }, .{ center[0] + radii[0] + half + 0.5, center[1] + radii[1] + half + 0.5 });
        if (needsWide(center) or needsWide(radii) or @min(radii[0], radii[1]) < 1e-50 or paint.width > 1e50) {
            s.ellipseWith(f128, center, radii, filled, paint, area);
        } else {
            s.ellipseWith(f64, center, radii, filled, paint, area);
        }
    }

    // Normal form avoids subtracting enormous endpoint-relative projections
    // to recover a small pixel distance. f128 holds every product of f64 inputs.
    fn lineWide(s: *Surface, a: [2]f64, b: [2]f64, paint: Paint, area: [4]u32) void {
        const ax: f128 = a[0];
        const ay: f128 = a[1];
        const bx: f128 = b[0];
        const by: f128 = b[1];
        const dx = bx - ax;
        const dy = by - ay;
        const length = @sqrt(dx * dx + dy * dy);
        const ux = if (length == 0) 0 else dx / length;
        const uy = if (length == 0) 0 else dy / length;
        const first = ax * ux + ay * uy;
        const last = bx * ux + by * uy;
        const offset = if (length == 0) 0 else (ax * by - ay * bx) / length;
        const r = @as(f128, paint.width) / 2;
        var y = area[1];
        while (y < area[3]) : (y += 1) {
            var x = area[0];
            while (x < area[2]) : (x += 1) {
                const px: f128 = @floatFromInt(x);
                const py: f128 = @floatFromInt(y);
                const projection = px * ux + py * uy;
                const ex = px - (if (projection <= first) ax else bx);
                const ey = py - (if (projection <= first) ay else by);
                const distance = if (length == 0 or projection <= first or projection >= last)
                    @sqrt(ex * ex + ey * ey)
                else
                    @abs(px * uy - py * ux - offset);
                s.blend(x, y, paint, @floatCast(std.math.clamp(r + 0.5 - distance, 0, 1)));
            }
        }
    }

    fn ellipseWith(s: *Surface, comptime Float: type, center: [2]f64, radii: [2]f64, filled: bool, paint: Paint, area: [4]u32) void {
        const rx: Float = radii[0];
        const ry: Float = radii[1];
        const half = if (filled) 0 else @as(Float, paint.width) / 2;
        var y = area[1];
        while (y < area[3]) : (y += 1) {
            var x = area[0];
            while (x < area[2]) : (x += 1) {
                const nx = (@as(Float, @floatFromInt(x)) - @as(Float, center[0])) / rx;
                const ny = (@as(Float, @floatFromInt(y)) - @as(Float, center[1])) / ry;
                const norm = @sqrt(nx * nx + ny * ny);
                // The gradient converts the implicit ellipse to pixel distance.
                const gx = nx / rx;
                const gy = ny / ry;
                const gradient = if (norm == 0) 1 / @min(rx, ry) else @sqrt(gx * gx + gy * gy) / norm;
                const distance = (norm - 1) / gradient;
                const coverage = if (filled) 0.5 - distance else half + 0.5 - @abs(distance);
                s.blend(x, y, paint, @floatCast(std.math.clamp(coverage, 0, 1)));
            }
        }
    }

    fn box(s: Surface, low: [2]f64, high: [2]f64) [4]u32 {
        return .{
            edge(@ceil(low[0]), s.width),       edge(@ceil(low[1]), s.height),
            edge(@floor(high[0]) + 1, s.width), edge(@floor(high[1]) + 1, s.height),
        };
    }
};

fn edge(v: f64, limit: u32) u32 {
    return @intFromFloat(std.math.clamp(v, 0, @as(f64, @floatFromInt(limit))));
}
fn valid(p: [2]f64) bool {
    return std.math.isFinite(p[0]) and std.math.isFinite(p[1]);
}

// Squared distances and ellipse gradients stay within f64 in this range.
fn needsWide(p: [2]f64) bool {
    return @abs(p[0]) > 1e50 or @abs(p[1]) > 1e50;
}

/// How many pixels strokes have visited, for the test that bounds it.
const test_access = if (builtin.is_test) struct {
    const Count = aegis.units.Count(struct {}, usize);
    var visited: aegis.Atomic(Count) = .init(.fromRaw(0));
} else struct {};

const testing = std.testing;
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const expect = shakedown.expect;

test "a slanted stroke visits the pixels beside it in each row, and not the box around it" {
    for ([_]u32{ 50, 200 }) |side| {
        var s: Surface = try .init(testing.allocator, side, side);
        defer s.deinit();
        const last: f64 = @floatFromInt(side - 1);
        const before = test_access.visited.load(.monotonic).raw();
        s.line(.{ 0, 0 }, .{ last, last }, .{});
        const visited = test_access.visited.load(.monotonic).raw() - before;
        // One pixel wide: two columns either way of the row's own, no more.
        try testing.expect(visited >= side);
        try testing.expect(visited <= 5 * side);
    }
}

test "a stroke is the pixels a visit to every pixel of its box gives" {
    try shakedown.check(testing.allocator, {}, struct {
        fn body(_: void, case: *shakedown.Case) !void {
            const src = case.source;
            const width = gen.intRange(src, u32, 1, 24);
            const height = gen.intRange(src, u32, 1, 24);
            const a: [2]f64 = .{ coordinate(src), coordinate(src) };
            // Level and upright strokes, and ones a hair off either, are
            // where the row's part of the segment is hardest to find.
            const near = gen.oneOf(src, f64, &.{ 0, 1e-300, -1e-14, 1e-9, -1e-3 });
            const b: [2]f64 = switch (gen.intRange(src, u8, 0, 3)) {
                0 => .{ coordinate(src), a[1] + near },
                1 => .{ a[0] + near, coordinate(src) },
                else => .{ coordinate(src), coordinate(src) },
            };
            const paint: Paint = .{
                .rgba = .{ 200, 100, 50, gen.oneOf(src, u8, &.{ 255, 128, 1 }) },
                .blend = gen.oneOf(src, Blend, &.{ .normal, .additive }),
                .width = gen.oneOf(src, f64, &.{ 1e-3, 0.5, 1, 1.75, 6, 80, 1e20 }),
            };
            var drawn: Surface = try .init(testing.allocator, width, height);
            defer drawn.deinit();
            var want: Surface = try .init(testing.allocator, width, height);
            defer want.deinit();
            drawn.line(a, b, paint);

            const r = paint.width / 2;
            const dx = b[0] - a[0];
            const dy = b[1] - a[1];
            const length = dx * dx + dy * dy;
            const area = want.box(.{ @min(a[0], b[0]) - r - 0.5, @min(a[1], b[1]) - r - 0.5 }, .{ @max(a[0], b[0]) + r + 0.5, @max(a[1], b[1]) + r + 0.5 });
            for (0..height) |y| for (0..width) |x| {
                if (x < area[0] or x >= area[2] or y < area[1] or y >= area[3]) continue;
                const px: f64 = @floatFromInt(x);
                const py: f64 = @floatFromInt(y);
                const t = if (length == 0) 0 else std.math.clamp(((px - a[0]) * dx + (py - a[1]) * dy) / length, 0, 1);
                const ex = px - a[0] - t * dx;
                const ey = py - a[1] - t * dy;
                want.blend(@intCast(x), @intCast(y), paint, std.math.clamp(r + 0.5 - @sqrt(ex * ex + ey * ey), 0, 1));
            };
            try expect.equalSlices(u8, want.pixels(), drawn.pixels());
        }
    }.body, .{});
}

/// A pixel coordinate: most of the time one in or near a small surface, a
/// fraction of a pixel included, and otherwise one far outside it.
fn coordinate(src: *shakedown.Source) f64 {
    if (gen.intRange(src, u8, 0, 7) == 0) return gen.oneOf(src, f64, &.{ 0, 1e-300, 1e6, -1e6, 1e13, -1e30, 1e49 });
    return @as(f64, @floatFromInt(gen.intRange(src, u16, 0, 800))) / 16 - 12;
}
