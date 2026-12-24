//! Shapes in plot coordinates, drawn into cells or a caller-owned RGBA surface.
//! The cell painter writes immediately. The raster painter allocates nothing;
//! Layers owns transmission and placement of its pixels.

const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("../dependencies.zig").aegis;
const visor = @import("base.zig");

const raster_mod = @import("canvas/raster.zig");
const sextants = @import("sextants.zig");

/// What a canvas draws its marks with. Where ambiguous characters are wide a
/// block would take two columns: the marks made of blocks are drawn as the
/// braille dots over the same part of the cell, and a dot as `*`.
pub const Marker = enum {
    /// Eight marks a cell, two across and four down. The sharpest, and the
    /// one that needs a font with braille in it.
    braille,
    /// Six marks a cell, two across and three down, as block sextants: solid
    /// where braille is dotted, so a filled shape reads as filled.
    sextant,
    /// One mark a cell, a full block.
    block,
    /// Two marks a cell, one above the other.
    half_block,
    /// One mark a cell, a round dot.
    dot,
    /// One mark a cell, a bar along the bottom.
    bar,

    /// How many marks fit across a cell.
    pub fn across(m: Marker) u8 {
        return switch (m) {
            .braille, .sextant => 2,
            .block, .half_block, .dot, .bar => 1,
        };
    }

    /// How many marks fit down a cell.
    pub fn down(m: Marker) u8 {
        return switch (m) {
            .braille => 4,
            .sextant => 3,
            .half_block => 2,
            .block, .dot, .bar => 1,
        };
    }
};

/// Which braille dot a place inside a cell is, as the bit that turns it on.
const braille_bits = [4][2]u8{
    .{ 0x01, 0x08 },
    .{ 0x02, 0x10 },
    .{ 0x04, 0x20 },
    .{ 0x40, 0x80 },
};

/// The dots over the top half of a cell, the bottom half, and all of it.
const upper_dots = 0x1b;
const lower_dots = 0xe4;
const all_dots = 0xff;

const bullet = "\u{2022}";

/// The first braille cell, the one with no dots in it.
const braille_base: u21 = 0x2800;

/// A plane to draw shapes on, in the caller's own coordinates.
pub const Canvas = struct {
    pub const Surface = raster_mod.Surface;
    pub const Paint = raster_mod.Paint;
    pub const Blend = raster_mod.Blend;

    /// One terminal plotting shape. Maps borrow separate contours in plot
    /// coordinates; longitude and latitude fit bounds [-180,180], [-90,90].
    pub const Shape = struct {
        geometry: union(enum) {
            point: [2]f64,
            line: [4]f64,
            rectangle: [4]f64,
            circle: [3]f64,
            disc: [3]f64,
            points: []const [2]f64,
            polyline: []const [2]f64,
            map: []const []const [2]f64,
        },
        paint: Paint = .{},
        /// Cell attributes; foreground comes from paint.rgba.
        style: visor.Style = .{},
    };

    /// Borrowed picture resources. The caller chooses ids and retires them
    /// through Layers, or uses Replacement with raster() for animated scenes.
    pub const Picture = struct {
        surface: *Surface,
        layers: *visor.Layers,
        writer: *std.Io.Writer,
        image: visor.ImageId,
        placement: visor.PlacementId = .fromRaw(1),
        order: visor.Layer.Order = .{},
        /// Palette for sixel output. The caller chooses the quantization;
        /// without a palette a sixel terminal gets cells.
        sixel_palette: []const visor.morse.Rgb = &.{},
    };
    pub const DrawOptions = struct {
        caps: visor.Caps = .{},
        picture: ?Picture = null,
    };

    /// What `draw` fails with: drawing into the window, or sending a
    /// picture -- the writer, memory, a payload too large for shared memory,
    /// pixels that do not fit their size.
    pub const DrawError = visor.DrawError || visor.Layers.TransmitError || visor.Layers.StoreSixelError;

    /// Paint to pictures when supported and supplied, a sixel with its
    /// palette; otherwise use marker.
    /// A picture surface is cleared and fitted to the window. Pixels use
    /// straight alpha; empty cell marks leave the window's contents alone.
    pub fn draw(c: Canvas, win: visor.Window, shapes: []const Shape, options: DrawOptions) DrawError!void {
        if (win.rect().isEmpty()) return;
        const protocol = options.caps.pictures();
        if (options.picture) |pic| {
            if (protocol == .kitty or (protocol == .sixel and pic.sixel_palette.len != 0)) {
                pic.surface.clear();
                const p = c.raster(pic.surface);
                for (shapes) |shape| drawShape(p, shape.geometry, shape.paint);
                if (protocol == .kitty) {
                    _ = try pic.layers.transmit(pic.writer, pic.image, pic.surface.pixels(), .{ .width = .fromRaw(pic.surface.dimensions().width), .height = .fromRaw(pic.surface.dimensions().height) });
                } else {
                    try pic.layers.storeSixel(pic.image, .{ .width = pic.surface.dimensions().width, .height = pic.surface.dimensions().height, .pixels = .{ .rgba = pic.surface.pixels() }, .palette = pic.sixel_palette });
                }
                try pic.layers.declare(.{ .image = pic.image, .placement = pic.placement, .rect = win.rect(), .order = pic.order });
                return;
            }
        }
        const p = c.painter(win);
        for (shapes) |shape| {
            if (shape.paint.rgba[3] == 0) continue;
            var style = shape.style;
            style.fg = .rgb(shape.paint.rgba[0], shape.paint.rgba[1], shape.paint.rgba[2]);
            try drawShape(p, shape.geometry, style);
        }
    }

    /// The same plot bound to RGBA storage. Borrowed for the painter's life.
    pub fn raster(c: Canvas, surface: *Surface) Raster {
        return .{ .canvas = c, .surface = surface };
    }

    /// What the left and right edges of the window are worth. The larger may
    /// be either, here and in `y_bounds`.
    x_bounds: [2]f64 = .{ 0, 1 },
    /// What the bottom and top edges are worth. The first is the bottom,
    /// because a plot's y axis counts upward and a grid's rows count down,
    /// and one of the two has to say so.
    y_bounds: [2]f64 = .{ 0, 1 },
    /// What marks are drawn with.
    marker: Marker = .braille,

    /// A canvas bound to a window, which is what shapes are drawn through.
    pub fn painter(c: Canvas, win: visor.Window) Painter {
        return .{ .canvas = c, .win = win };
    }
};

/// A canvas bound to a window.
pub const Painter = struct {
    /// The plane's coordinates and marker.
    canvas: Canvas,
    /// The window the marks land in.
    win: visor.Window,

    /// A place on the plane as a place on the mark grid, or null when it
    /// falls outside.
    pub fn locate(p: Painter, x: f64, y: f64) ?struct { x: u32, y: u32 } {
        const across = @as(u32, p.win.cols()) * p.canvas.marker.across();
        const down = @as(u32, p.win.rows()) * p.canvas.marker.down();
        if (across == 0 or down == 0) return null;

        const gx = place(x, p.canvas.x_bounds, across) orelse return null;
        const gy = place(y, p.canvas.y_bounds, down) orelse return null;
        // The plane counts upward and the grid counts down.
        return .{ .x = gx, .y = down - 1 - gy };
    }

    /// One mark.
    pub fn point(p: Painter, x: f64, y: f64, style: visor.Style) visor.DrawError!void {
        const at = p.locate(x, y) orelse return;
        try p.mark(at.x, at.y, style);
    }

    /// A straight line between two places, by the oldest algorithm there is.
    pub fn line(p: Painter, x1: f64, y1: f64, x2: f64, y2: f64, style: visor.Style) visor.DrawError!void {
        const clipped = clipSegment(x1, y1, x2, y2, p.canvas.x_bounds, p.canvas.y_bounds) orelse return;
        const a = p.locate(clipped[0], clipped[1]) orelse return;
        const b = p.locate(clipped[2], clipped[3]) orelse return;
        var x: i64 = a.x;
        var y: i64 = a.y;
        const tx: i64 = b.x;
        const ty: i64 = b.y;
        const dx = @abs(tx - x);
        const dy = @abs(ty - y);
        const sx: i64 = if (x < tx) 1 else -1;
        const sy: i64 = if (y < ty) 1 else -1;
        var err: i64 = @as(i64, @intCast(dx)) - @as(i64, @intCast(dy));
        while (true) {
            try p.mark(@intCast(x), @intCast(y), style);
            if (x == tx and y == ty) break;
            const e2 = err * 2;
            if (e2 > -@as(i64, @intCast(dy))) {
                err -= @intCast(dy);
                x += sx;
            }
            if (e2 < @as(i64, @intCast(dx))) {
                err += @intCast(dx);
                y += sy;
            }
        }
    }

    /// The outline of a rectangle, in the plane's coordinates.
    pub fn rect(
        p: Painter,
        x: f64,
        y: f64,
        cols: f64,
        rows: f64,
        style: visor.Style,
    ) visor.DrawError!void {
        try p.line(x, y, x + cols, y, style);
        try p.line(x + cols, y, x + cols, y + rows, style);
        try p.line(x + cols, y + rows, x, y + rows, style);
        try p.line(x, y + rows, x, y, style);
    }

    /// Every point of a series, joined.
    pub fn polyline(p: Painter, coords: []const [2]f64, style: visor.Style) visor.DrawError!void {
        if (coords.len == 0) return;
        if (coords.len == 1) return p.point(coords[0][0], coords[0][1], style);
        for (coords[1..], 0..) |b, i| {
            const a = coords[i];
            try p.line(a[0], a[1], b[0], b[1], style);
        }
    }

    /// Every point independently, for a scatter plot.
    pub fn points(p: Painter, coords: []const [2]f64, style: visor.Style) visor.DrawError!void {
        for (coords) |at| try p.point(at[0], at[1], style);
    }

    /// Separate contours, with no line joining one contour to the next.
    pub fn map(p: Painter, contours: []const []const [2]f64, style: visor.Style) visor.DrawError!void {
        for (contours) |path| try p.polyline(path, style);
    }

    pub fn circle(p: Painter, x: f64, y: f64, radius: f64, style: visor.Style) visor.DrawError!void {
        try p.round(x, y, radius, false, style);
    }

    pub fn disc(p: Painter, x: f64, y: f64, radius: f64, style: visor.Style) visor.DrawError!void {
        try p.round(x, y, radius, true, style);
    }

    fn round(p: Painter, x: f64, y: f64, radius: f64, filled: bool, style: visor.Style) visor.DrawError!void {
        if (!std.math.isFinite(x) or !std.math.isFinite(y) or !std.math.isFinite(radius) or radius < 0) return;
        if (radius == 0) return p.point(x, y, style);
        const across = @as(u32, p.win.cols()) * p.canvas.marker.across();
        const down = @as(u32, p.win.rows()) * p.canvas.marker.down();
        if (!boundsValid(p.canvas) or across == 0 or down == 0) return;
        const center = project(p.canvas, x, y, across, down);
        const radii = projectRadius(p.canvas, radius, across, down);
        // Cell marks are binary, so visit the marks of the grid the ellipse
        // can reach and test it there. No iteration past the grid, whatever
        // the coordinates, and no scratch grid.
        const reach: f64 = if (filled) 1 else 1 + 0.5 / @min(radii[0], radii[1]);
        const xs = marksWithin(center[0], radii[0] * reach, across);
        const ys = marksWithin(center[1], radii[1] * reach, down);
        for (ys[0]..ys[1]) |y_mark| {
            const gy: u32 = @intCast(y_mark);
            for (xs[0]..xs[1]) |x_mark| {
                const gx: u32 = @intCast(x_mark);
                if (builtin.is_test) _ = test_access.tested.fetchAddWrapping(.fromRaw(1), .monotonic);
                const nx = (@as(f64, @floatFromInt(gx)) - center[0]) / radii[0];
                const ny = (@as(f64, @floatFromInt(gy)) - center[1]) / radii[1];
                const norm = @sqrt(nx * nx + ny * ny);
                if (if (filled) norm <= 1 else @abs(norm - 1) * @min(radii[0], radii[1]) <= 0.5) try p.mark(gx, gy, style);
            }
        }
    }

    /// One mark on the grid, combined with whatever is already in its cell.
    fn mark(p: Painter, gx: u32, gy: u32, style: visor.Style) visor.DrawError!void {
        const across = p.canvas.marker.across();
        const down = p.canvas.marker.down();
        const col: u16 = @intCast(gx / across);
        const row: u16 = @intCast(gy / down);
        if (col >= p.win.cols() or row >= p.win.rows()) return;

        const measure = p.win.screen().measure;
        const blocks = visor.drawsBlocks(measure);
        switch (p.canvas.marker) {
            .braille => try p.light(col, row, braille_bits[gy % down][gx % across], style),
            .sextant => {
                if (!blocks) return p.light(col, row, braille_bits[gy % down][gx % across], style);
                const bit: u6 = @as(u6, 1) << @intCast((gy % down) * 2 + gx % across);
                const had = sextants.maskOf(existing(p.win, col, row)) orelse 0;
                try p.win.write(col, row, sextants.sextant(had | bit), style, .none);
            },
            .half_block => {
                const wants_top = gy % down == 0;
                if (!blocks) return p.light(col, row, if (wants_top) upper_dots else lower_dots, style);
                const now = existing(p.win, col, row);
                const top = std.mem.eql(u8, now, "\u{2580}") or std.mem.eql(u8, now, "\u{2588}");
                const bottom = std.mem.eql(u8, now, "\u{2584}") or std.mem.eql(u8, now, "\u{2588}");
                const glyph = glyphFor(top or wants_top, bottom or !wants_top);
                try p.win.write(col, row, glyph, style, .none);
            },
            .block => if (blocks)
                try p.win.write(col, row, "\u{2588}", style, .none)
            else
                try p.light(col, row, all_dots, style),
            .dot => try p.win.write(col, row, visor.fallback(bullet, &.{bullet}, "*", measure), style, .none),
            .bar => if (blocks)
                try p.win.write(col, row, "\u{2584}", style, .none)
            else
                try p.light(col, row, lower_dots, style),
        }
    }

    /// Lights braille dots in a cell, beside the ones already lit there.
    fn light(p: Painter, col: u16, row: u16, dots: u8, style: visor.Style) visor.DrawError!void {
        var bytes: [4]u8 = undefined;
        const cp = soleCodepoint(existing(p.win, col, row)) orelse braille_base;
        const had: u8 = if (cp >= braille_base and cp <= braille_base + 0xff)
            @intCast(cp - braille_base)
        else
            0;
        const n = std.unicode.utf8Encode(braille_base + (had | dots), &bytes) catch aegis.assert.never("braille_base plus a byte is U+2800 to U+28FF, every one a scalar value");
        try p.win.write(col, row, bytes[0..n], style, .none);
    }

    /// The half-block glyph for a cell with those halves lit.
    fn glyphFor(top: bool, bottom: bool) []const u8 {
        if (top and bottom) return "\u{2588}";
        if (top) return "\u{2580}";
        return "\u{2584}";
    }

    /// What is in a cell now, or a space when there is nothing there.
    ///
    /// Read out of the screen rather than out of a copy of the cell: a
    /// grapheme short enough to live in the cell is a slice of the cell, so
    /// a copy's bytes are gone by the time the caller looks at them.
    fn existing(win: visor.Window, col: u16, row: u16) []const u8 {
        if (col >= win.cols() or row >= win.rows()) return " ";
        return win.screen().textAt(win.rect().col + col, win.rect().row + row);
    }

    /// The one code point `bytes` spells, or null when it spells none or more.
    fn soleCodepoint(bytes: []const u8) ?u21 {
        var it = (std.unicode.Utf8View.init(bytes) catch return null).iterator();
        const cp = it.nextCodepoint() orelse return null;
        return if (it.nextCodepoint() == null) cp else null;
    }
};

/// Plot coordinates mapped to an antialiased pixel painter.
pub const Raster = struct {
    canvas: Canvas,
    surface: *Canvas.Surface,

    pub fn point(p: Raster, x: f64, y: f64, paint: Canvas.Paint) void {
        if (!boundsValid(p.canvas) or !std.math.isFinite(x) or !std.math.isFinite(y)) return;
        const at = project(p.canvas, x, y, p.surface.dimensions().width, p.surface.dimensions().height);
        p.surface.line(at, at, paint);
    }
    pub fn line(p: Raster, x1: f64, y1: f64, x2: f64, y2: f64, paint: Canvas.Paint) void {
        if (!boundsValid(p.canvas) or !std.math.isFinite(x1) or !std.math.isFinite(y1) or !std.math.isFinite(x2) or !std.math.isFinite(y2) or !std.math.isFinite(paint.width) or paint.width <= 0) return;
        const a = project(p.canvas, x1, y1, p.surface.dimensions().width, p.surface.dimensions().height);
        const b = project(p.canvas, x2, y2, p.surface.dimensions().width, p.surface.dimensions().height);
        const margin = paint.width / 2 + 0.5;
        const seg = clipSegment(a[0], a[1], b[0], b[1], .{ -margin, @as(f64, @floatFromInt(p.surface.dimensions().width - 1)) + margin }, .{ -margin, @as(f64, @floatFromInt(p.surface.dimensions().height - 1)) + margin }) orelse return;
        p.surface.line(.{ seg[0], seg[1] }, .{ seg[2], seg[3] }, paint);
    }
    pub fn rect(p: Raster, x: f64, y: f64, width: f64, height: f64, paint: Canvas.Paint) void {
        p.line(x, y, x + width, y, paint);
        p.line(x + width, y, x + width, y + height, paint);
        p.line(x + width, y + height, x, y + height, paint);
        p.line(x, y + height, x, y, paint);
    }
    pub fn circle(p: Raster, x: f64, y: f64, radius: f64, paint: Canvas.Paint) void {
        p.round(x, y, radius, false, paint);
    }
    pub fn disc(p: Raster, x: f64, y: f64, radius: f64, paint: Canvas.Paint) void {
        p.round(x, y, radius, true, paint);
    }
    fn round(p: Raster, x: f64, y: f64, radius: f64, filled: bool, paint: Canvas.Paint) void {
        if (!boundsValid(p.canvas) or !std.math.isFinite(x) or !std.math.isFinite(y) or !std.math.isFinite(radius) or radius < 0) return;
        if (radius == 0) return p.point(x, y, paint);
        p.surface.ellipse(project(p.canvas, x, y, p.surface.dimensions().width, p.surface.dimensions().height), projectRadius(p.canvas, radius, p.surface.dimensions().width, p.surface.dimensions().height), filled, paint);
    }
    pub fn points(p: Raster, coords: []const [2]f64, paint: Canvas.Paint) void {
        for (coords) |at| p.point(at[0], at[1], paint);
    }
    pub fn polyline(p: Raster, coords: []const [2]f64, paint: Canvas.Paint) void {
        if (coords.len == 1) p.point(coords[0][0], coords[0][1], paint);
        if (coords.len < 2) return;
        for (coords[1..], 0..) |b, i| p.line(coords[i][0], coords[i][1], b[0], b[1], paint);
    }
    pub fn map(p: Raster, contours: []const []const [2]f64, paint: Canvas.Paint) void {
        for (contours) |path| p.polyline(path, paint);
    }
};

fn drawShape(p: anytype, geometry: @FieldType(Canvas.Shape, "geometry"), paint: anytype) if (@TypeOf(p) == Raster) void else visor.DrawError!void {
    switch (geometry) {
        .point => |v| return p.point(v[0], v[1], paint),
        .line => |v| return p.line(v[0], v[1], v[2], v[3], paint),
        .rectangle => |v| return p.rect(v[0], v[1], v[2], v[3], paint),
        .circle => |v| return p.circle(v[0], v[1], v[2], paint),
        .disc => |v| return p.disc(v[0], v[1], v[2], paint),
        .points => |v| return p.points(v, paint),
        .polyline => |v| return p.polyline(v, paint),
        .map => |v| return p.map(v, paint),
    }
}

fn boundsValid(c: Canvas) bool {
    return std.math.isFinite(c.x_bounds[0]) and std.math.isFinite(c.x_bounds[1]) and c.x_bounds[0] != c.x_bounds[1] and
        std.math.isFinite(c.y_bounds[0]) and std.math.isFinite(c.y_bounds[1]) and c.y_bounds[0] != c.y_bounds[1];
}
fn bounded(v: f128) f64 {
    // Keep squared distances finite even for finite f64 extremes.
    return @floatCast(std.math.clamp(v, -1e100, 1e100));
}
fn project(c: Canvas, x: f64, y: f64, width: u32, height: u32) [2]f64 {
    const xs = @as(f128, c.x_bounds[1]) - c.x_bounds[0];
    const ys = @as(f128, c.y_bounds[1]) - c.y_bounds[0];
    return .{ bounded((@as(f128, x) - c.x_bounds[0]) / xs * @as(f128, @floatFromInt(width - 1))), bounded((1 - (@as(f128, y) - c.y_bounds[0]) / ys) * @as(f128, @floatFromInt(height - 1))) };
}
fn projectRadius(c: Canvas, radius: f64, width: u32, height: u32) [2]f64 {
    return .{ @max(1e-100, bounded(@as(f128, radius) / @abs(@as(f128, c.x_bounds[1]) - c.x_bounds[0]) * @as(f128, @floatFromInt(width - 1)))), @max(1e-100, bounded(@as(f128, radius) / @abs(@as(f128, c.y_bounds[1]) - c.y_bounds[0]) * @as(f128, @floatFromInt(height - 1)))) };
}

/// The marks of an axis no further than `reach` from `center`: the first, and
/// one past the last. Wider than that by more than what the arithmetic of a
/// mark's own test rounds, so no mark that passes it is left out.
fn marksWithin(center: f64, reach: f64, marks: u32) [2]u32 {
    const slack = 1 + (@abs(center) + reach) * 1e-12;
    const limit: f64 = @floatFromInt(marks);
    const first: u32 = @intFromFloat(std.math.clamp(@ceil(center - reach - slack), 0, limit));
    const end: u32 = @intFromFloat(std.math.clamp(@floor(center + reach + slack) + 1, 0, limit));
    return .{ first, @max(first, end) };
}

/// Clips a segment to the canvas rectangle before it is quantized to marks.
fn clipSegment(x1: f64, y1: f64, x2: f64, y2: f64, xb: [2]f64, yb: [2]f64) ?[4]f64 {
    if (!std.math.isFinite(x1) or !std.math.isFinite(y1) or
        !std.math.isFinite(x2) or !std.math.isFinite(y2) or
        !std.math.isFinite(xb[0]) or !std.math.isFinite(xb[1]) or
        !std.math.isFinite(yb[0]) or !std.math.isFinite(yb[1])) return null;
    const xmin = @min(xb[0], xb[1]);
    const xmax = @max(xb[0], xb[1]);
    const ymin = @min(yb[0], yb[1]);
    const ymax = @max(yb[0], yb[1]);
    if (xmax <= xmin or ymax <= ymin) return null;
    // Nothing to cut when both ends are inside, as most of a plot's are.
    if (@min(x1, x2) >= xmin and @max(x1, x2) <= xmax and @min(y1, y2) >= ymin and @max(y1, y2) <= ymax) return .{ x1, y1, x2, y2 };
    // Intermediates must hold the difference of any two finite f64 values.
    const dx = @as(f128, x2) - x1;
    const dy = @as(f128, y2) - y1;
    var interval: [2]f128 = .{ 0, 1 };
    if (!clipEdge(-dx, @as(f128, x1) - xmin, &interval)) return null;
    if (!clipEdge(dx, @as(f128, xmax) - x1, &interval)) return null;
    if (!clipEdge(-dy, @as(f128, y1) - ymin, &interval)) return null;
    if (!clipEdge(dy, @as(f128, ymax) - y1, &interval)) return null;
    return .{
        @floatCast(std.math.clamp(@as(f128, x1) + interval[0] * dx, xmin, xmax)),
        @floatCast(std.math.clamp(@as(f128, y1) + interval[0] * dy, ymin, ymax)),
        @floatCast(std.math.clamp(@as(f128, x1) + interval[1] * dx, xmin, xmax)),
        @floatCast(std.math.clamp(@as(f128, y1) + interval[1] * dy, ymin, ymax)),
    };
}

fn clipEdge(p: f128, q: f128, interval: *[2]f128) bool {
    if (builtin.is_test) _ = test_access.cuts.fetchAddWrapping(.fromRaw(1), .monotonic);
    if (p == 0) return q >= 0;
    const r = q / p;
    if (p < 0) {
        if (r > interval[1]) return false;
        interval[0] = @max(interval[0], r);
    } else {
        if (r < interval[0]) return false;
        interval[1] = @min(interval[1], r);
    }
    return true;
}

/// Where a number falls between two bounds, as a mark index counted from the
/// first, whichever is the larger, or null outside them.
fn place(value: f64, bounds: [2]f64, marks: u32) ?u32 {
    if (marks == 0 or !std.math.isFinite(value) or
        !std.math.isFinite(bounds[0]) or !std.math.isFinite(bounds[1])) return null;
    const lo = @min(bounds[0], bounds[1]);
    const hi = @max(bounds[0], bounds[1]);
    if (hi <= lo) return null;
    if (value < lo or value > hi) return null;
    const first = bounds[0];
    const span = bounds[1] - first;
    const t = if (std.math.isFinite(span)) (value - first) / span else (value / 2 - first / 2) / (bounds[1] / 2 - first / 2);
    const scaled: u32 = @intFromFloat(t * @as(f64, @floatFromInt(marks)));
    return @min(scaled, marks - 1);
}

/// How many marks have been tested against an ellipse, and segments against
/// an edge to be cut there, for the tests that bound them.
const test_access = if (builtin.is_test) struct {
    const Count = aegis.units.Count(struct {}, usize);
    var tested: aegis.Atomic(Count) = .init(.fromRaw(0));
    var cuts: aegis.Atomic(Count) = .init(.fromRaw(0));
} else struct {};

const testing = std.testing;
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const expect = shakedown.expect;
const Harness = @import("../testing/widget_harness.zig").Harness;

test "a braille cell gathers every dot that lands in it" {
    var h: Harness = try .init(testing.allocator, 1, 1);
    defer h.deinit();
    const p = (Canvas{ .x_bounds = .{ 0, 2 }, .y_bounds = .{ 0, 4 } }).painter(h.window());
    // The bottom-left and the top-right dots of the one cell.
    try p.point(0, 0, .{});
    try p.point(1.5, 3.5, .{});
    try h.expectFrame(
        \\⡈
        \\
    );
}

test "a line between two corners is drawn across the cells between them" {
    var h: Harness = try .init(testing.allocator, 4, 2);
    defer h.deinit();
    const p = (Canvas{
        .x_bounds = .{ 0, 4 },
        .y_bounds = .{ 0, 2 },
        .marker = .block,
    }).painter(h.window());
    try p.line(0, 0, 3.9, 1.9, .{});
    try h.expectFrame(
        \\  ██
        \\██
        \\
    );
}

test "bounds given the larger first turn the plane round" {
    for ([_]Canvas{
        .{ .x_bounds = .{ 0, 4 }, .y_bounds = .{ 2, 0 }, .marker = .block },
        .{ .x_bounds = .{ 4, 0 }, .y_bounds = .{ 2, 0 }, .marker = .block },
        .{ .x_bounds = .{ 4, 0 }, .y_bounds = .{ 0, 2 }, .marker = .block },
    }, [_][]const u8{ "█\n  █\n", "   █\n █\n", " █\n   █\n" }) |c, frame| {
        var h: Harness = try .init(testing.allocator, 4, 2);
        defer h.deinit();
        const p = c.painter(h.window());
        // The corner both axes are nought at, and a place off the middle.
        try p.point(0, 0, .{});
        try p.point(2.5, 1.5, .{});
        try h.expectFrame(frame);

        // The pixels of a picture lie the same way.
        try expect.equal([2]f64{
            if (c.x_bounds[0] == 0) 0 else 40,
            if (c.y_bounds[0] == 0) 20 else 0,
        }, project(c, 0, 0, 41, 21));
        try expect.equal([2]f64{ if (c.x_bounds[0] == 0) 25 else 15, if (c.y_bounds[0] == 0) 5 else 15 }, project(c, 2.5, 1.5, 41, 21));
    }
}

test "a rectangle is drawn as its four sides and nothing inside" {
    var h: Harness = try .init(testing.allocator, 5, 3);
    defer h.deinit();
    const p = (Canvas{
        .x_bounds = .{ 0, 5 },
        .y_bounds = .{ 0, 3 },
        .marker = .block,
    }).painter(h.window());
    try p.rect(0.5, 0.5, 3, 2, .{});
    try h.expectFrame(
        \\████
        \\█  █
        \\████
        \\
    );
}

test "half blocks put two marks in one cell" {
    var h: Harness = try .init(testing.allocator, 2, 1);
    defer h.deinit();
    const p = (Canvas{
        .x_bounds = .{ 0, 2 },
        .y_bounds = .{ 0, 2 },
        .marker = .half_block,
    }).painter(h.window());
    try p.point(0.5, 1.5, .{});
    try p.point(1.5, 0.5, .{});
    try h.expectFrame(
        \\▀▄
        \\
    );
    try p.point(0.5, 0.5, .{});
    try h.expectFrame(
        \\█▄
        \\
    );
}

test "a place outside the plane draws nothing" {
    var h: Harness = try .init(testing.allocator, 2, 1);
    defer h.deinit();
    const p = (Canvas{ .marker = .dot }).painter(h.window());
    try p.point(-1, 0.5, .{});
    try p.point(0.5, 9, .{});
    try h.expectFrame("\n");
    try expect.equal(@as(?@TypeOf(p.locate(0, 0).?), null), p.locate(2, 2));
}

test "a line with one end off the plane still draws the part that is on it" {
    var h: Harness = try .init(testing.allocator, 4, 1);
    defer h.deinit();
    const p = (Canvas{
        .x_bounds = .{ 0, 4 },
        .y_bounds = .{ 0, 1 },
        .marker = .block,
    }).painter(h.window());
    try p.line(-10, 0.5, 1.5, 0.5, .{});
    try h.expectFrame(
        \\██
        \\
    );
}

test "a very long line is clipped before every visible mark is rasterized" {
    var h: Harness = try .init(testing.allocator, 4, 1);
    defer h.deinit();
    const p = (Canvas{
        .x_bounds = .{ 0, 4 },
        .y_bounds = .{ 0, 1 },
        .marker = .block,
    }).painter(h.window());
    try p.line(-1e9, 0.5, 1e9, 0.5, .{});
    try h.expectFrame(
        \\████
        \\
    );
}

test "the marks a cell holds are the marker's own" {
    try expect.equal(@as(u8, 2), Marker.braille.across());
    try expect.equal(@as(u8, 4), Marker.braille.down());
    try expect.equal(@as(u8, 1), Marker.block.across());
    try expect.equal(@as(u8, 2), Marker.half_block.down());
    try expect.equal(@as(u8, 2), Marker.sextant.across());
    try expect.equal(@as(u8, 3), Marker.sextant.down());
}

test "a sextant cell gathers every mark that lands in it" {
    var h: Harness = try .init(testing.allocator, 2, 1);
    defer h.deinit();
    const p = (Canvas{ .x_bounds = .{ 0, 4 }, .y_bounds = .{ 0, 3 }, .marker = .sextant }).painter(h.window());
    // The top-left and the bottom-right of the first cell.
    try p.point(0.5, 2.5, .{});
    try p.point(1.5, 0.5, .{});
    // The whole left column of the second: the left half block.
    try p.line(2.5, 0.2, 2.5, 2.8, .{});
    try h.expectFrame("\u{1fb1f}\u{258c}\n");
}

test "every point that locates to a mark puts one in that mark's cell" {
    for ([_]Marker{ .braille, .sextant, .block, .half_block, .dot, .bar }) |marker| {
        var h: Harness = try .init(testing.allocator, 4, 3);
        defer h.deinit();
        const c: Canvas = .{ .x_bounds = .{ 0, 8 }, .y_bounds = .{ 0, 12 }, .marker = marker };
        const p = c.painter(h.window());

        var x: f64 = 0;
        while (x < 8) : (x += 0.25) {
            var y: f64 = 0;
            while (y < 12) : (y += 0.25) {
                h.screen.clear();
                const at = p.locate(x, y).?;
                try p.point(x, y, .{});
                _ = try h.frame();

                const col: u16 = @intCast(at.x / marker.across());
                const row: u16 = @intCast(at.y / marker.down());
                const drawn = h.term.screen().textAt(col, row);
                try testing.expect(!std.mem.eql(u8, drawn, " "));
                if (marker == .braille) {
                    const cp = Painter.soleCodepoint(drawn).?;
                    try testing.expect(cp > braille_base and cp <= braille_base + 0xff);
                }
            }
        }
    }
}

test "canvas coordinates reject nonfinite values and retain finite extremes" {
    var h = try Harness.init(testing.allocator, 4, 2);
    defer h.deinit();
    const ordinary = (Canvas{ .marker = .block }).painter(h.window());
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |bad| {
        try testing.expect(ordinary.locate(bad, 0) == null);
        try testing.expect(ordinary.locate(0, bad) == null);
        const invalid = (Canvas{ .x_bounds = .{ 0, bad } }).painter(h.window());
        try testing.expect(invalid.locate(0, 0) == null);
        try invalid.line(0, 0, 1, 1, .{});
    }
    const extreme = std.math.floatMax(f64);
    const wide = (Canvas{ .marker = .block, .x_bounds = .{ -extreme, extreme }, .y_bounds = .{ -extreme, extreme } }).painter(h.window());
    try expect.equal(@as(u32, 0), wide.locate(-extreme, 0).?.x);
    try expect.equal(@as(u32, 2), wide.locate(0, 0).?.x);
    try expect.equal(@as(u32, 3), wide.locate(extreme, 0).?.x);
    try wide.line(-extreme, 0, extreme, 0, .{});
    try h.expectFrame("████\n\n");
}

test "a circle and a disc test the marks around them, however large the window is" {
    var tested: [2][2]usize = undefined;
    for ([_]u16{ 40, 160 }, &tested) |side, *counts| {
        var h: Harness = try .init(testing.allocator, side, side);
        defer h.deinit();
        // A mark a unit, so the radius is the same marks at both sizes.
        const extent: f64 = @floatFromInt(side - 1);
        const p = (Canvas{ .x_bounds = .{ 0, extent }, .y_bounds = .{ 0, extent }, .marker = .block }).painter(h.window());
        for ([_]bool{ true, false }, counts) |filled, *count| {
            const before = test_access.tested.load(.monotonic).raw();
            try p.round(20, extent - 20, 3, filled, .{});
            count.* = test_access.tested.load(.monotonic).raw() - before;
            // Three marks each way, the half mark an outline has outside
            // them, and one to spare.
            try testing.expect(count.* <= 11 * 11);
        }
    }
    try expect.equal(tested[0], tested[1]);
}

test "a circle and a disc draw what a test of every mark of the window draws" {
    try shakedown.check(testing.allocator, {}, struct {
        fn body(_: void, case: *shakedown.Case) !void {
            const src = case.source;
            const size: [2]u16 = .{ gen.intRange(src, u16, 1, 12), gen.intRange(src, u16, 1, 8) };
            const c: Canvas = .{
                .x_bounds = .{ coordinate(src), coordinate(src) },
                .y_bounds = .{ coordinate(src), coordinate(src) },
                .marker = gen.oneOf(src, Marker, &.{ .braille, .sextant, .block, .half_block }),
            };
            const filled = gen.boolean(src);
            const x = coordinate(src);
            const y = coordinate(src);
            const radius = @abs(coordinate(src));
            var drawn: visor.Screen = try .init(testing.allocator, .{ .cols = size[0], .rows = size[1] });
            defer drawn.deinit();
            var want: visor.Screen = try .init(testing.allocator, .{ .cols = size[0], .rows = size[1] });
            defer want.deinit();
            try c.painter(drawn.window()).round(x, y, radius, filled, .{});
            if (!boundsValid(c) or radius == 0) return;

            const p = c.painter(want.window());
            const across = @as(u32, size[0]) * c.marker.across();
            const down = @as(u32, size[1]) * c.marker.down();
            const center = project(c, x, y, across, down);
            const radii = projectRadius(c, radius, across, down);
            for (0..down) |gy| for (0..across) |gx| {
                const nx = (@as(f64, @floatFromInt(gx)) - center[0]) / radii[0];
                const ny = (@as(f64, @floatFromInt(gy)) - center[1]) / radii[1];
                const norm = @sqrt(nx * nx + ny * ny);
                const on = if (filled) norm <= 1 else @abs(norm - 1) * @min(radii[0], radii[1]) <= 0.5;
                if (on) try p.mark(@intCast(gx), @intCast(gy), .{});
            };
            for (0..size[1]) |row| for (0..size[0]) |col| {
                try testing.expectEqualStrings(want.textAt(@intCast(col), @intCast(row)), drawn.textAt(@intCast(col), @intCast(row)));
            };
        }
    }.body, .{});
}

test "a line inside the plane is cut at none of its edges, and one that leaves it is" {
    var h: Harness = try .init(testing.allocator, 8, 4);
    defer h.deinit();
    const c: Canvas = .{ .x_bounds = .{ 0, 100 }, .y_bounds = .{ 10, 0 } };
    var series: [101][2]f64 = undefined;
    for (&series, 0..) |*at, i| at.* = .{ @floatFromInt(i), @floatFromInt(i % 11) };
    var surface: Canvas.Surface = try .init(testing.allocator, 16, 16);
    defer surface.deinit();

    const before = test_access.cuts.load(.monotonic).raw();
    // Both ends of the plane are points of the series: an edge is inside.
    try c.painter(h.window()).polyline(&series, .{});
    c.raster(&surface).polyline(&series, .{});
    try expect.equal(before, test_access.cuts.load(.monotonic).raw());

    try c.painter(h.window()).line(50, 5, 101, 5, .{});
    try testing.expect(test_access.cuts.load(.monotonic).raw() > before);
}

test "a segment inside the bounds is kept as it is, and one across them ends on them" {
    const xb: [2]f64 = .{ -1, 1 };
    const yb: [2]f64 = .{ 4, 2 };
    for ([_][4]f64{
        .{ -1, 2, 1, 4 },
        .{ 0.1, 3, 0.1, 3 },
        .{ 1, 4, 1e-30, 2.5 },
    }) |segment| try expect.equal(segment, clipSegment(segment[0], segment[1], segment[2], segment[3], xb, yb).?);
    try expect.equal([4]f64{ -1, 3, 1, 3 }, clipSegment(-3, 3, 3, 3, xb, yb).?);
    try expect.equal([4]f64{ 0, 3, 1, 4 }, clipSegment(0, 3, 2, 5, xb, yb).?);
    try testing.expect(clipSegment(-1, 5, 1, 5, xb, yb) == null);
}

/// A plot coordinate: most of the time a small one with a fraction, and
/// otherwise one of the ends the arithmetic must hold at.
fn coordinate(src: *shakedown.Source) f64 {
    if (gen.intRange(src, u8, 0, 7) == 0) return gen.oneOf(src, f64, &.{ 0, 1e-300, -1e-20, 1e-3, 1e15, -1e60, 1e100, std.math.floatMax(f64) });
    return @as(f64, @floatFromInt(gen.intRange(src, u16, 0, 800))) / 16 - 25;
}
