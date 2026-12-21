const std = @import("std");
const NoResize = @import("shakedown").alloc.NoResize;
const visor = @import("base.zig");
const Canvas = @import("canvas.zig").Canvas;
const Harness = @import("../testing/widget_harness.zig").Harness;
const t = std.testing;
const expect = @import("shakedown").expect;

test "canvas pixels blend straight alpha and additive light" {
    if (comptime !@hasDecl(Canvas, "Surface")) return t.expect(false);
    var s = try Canvas.Surface.init(t.allocator, 3, 3);
    defer s.deinit();
    const p = (Canvas{ .x_bounds = .{ 0, 2 }, .y_bounds = .{ 0, 2 } }).raster(&s);
    p.point(1, 1, .{ .rgba = .{ 200, 100, 0, 128 } });
    try expect.equalSlices(u8, &.{ 200, 100, 0, 128 }, s.pixels()[16..20]);
    p.point(1, 1, .{ .rgba = .{ 0, 100, 200, 128 } });
    try expect.equalSlices(u8, &.{ 66, 100, 134, 192 }, s.pixels()[16..20]);
    s.clear();
    p.point(1, 1, .{ .rgba = .{ 100, 0, 0, 255 }, .blend = .additive });
    p.point(1, 1, .{ .rgba = .{ 100, 0, 0, 255 }, .blend = .additive });
    try expect.equalSlices(u8, &.{ 200, 0, 0, 255 }, s.pixels()[16..20]);
}

test "canvas pixel golden covers shapes and clipped antialiasing" {
    if (comptime !@hasDecl(Canvas, "Surface")) return t.expect(false);
    var s = try Canvas.Surface.init(t.allocator, 5, 5);
    defer s.deinit();
    const p = (Canvas{ .x_bounds = .{ 0, 4 }, .y_bounds = .{ 0, 4 } }).raster(&s);
    p.line(-100, 2, 100, 2, .{ .rgba = .{ 255, 0, 0, 255 } });
    const alpha = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 255, 255, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    for (alpha, 0..) |a, i| try expect.equal(a, s.pixels()[i * 4 + 3]);
    s.clear();
    p.line(-100, 4.25, 100, 4.25, .{});
    try expect.equal(@as(u8, 191), s.pixels()[3]);
    s.clear();
    p.line(0, 0, 4, 4, .{});
    try t.expect(s.pixels()[(3 * 5 + 0) * 4 + 3] > 0);
    try t.expect(s.pixels()[(3 * 5 + 0) * 4 + 3] < 255);
    s.clear();
    p.disc(2, 2, 1, .{});
    try expect.equal(@as(u8, 255), s.pixels()[(2 * 5 + 2) * 4 + 3]);
    try expect.equal(@as(u8, 128), s.pixels()[(2 * 5 + 3) * 4 + 3]);
    try expect.equal(@as(u8, 0), s.pixels()[3]);
    s.clear();
    p.circle(2, 2, 1, .{});
    try expect.equal(@as(u8, 0), s.pixels()[(2 * 5 + 2) * 4 + 3]);
    try expect.equal(@as(u8, 255), s.pixels()[(2 * 5 + 3) * 4 + 3]);
    p.rect(0, 0, 4, 4, .{});
    p.points(&.{.{ 2, 2 }}, .{});
    p.map(&.{&.{ .{ 0, 0 }, .{ 1, 1 } }}, .{});
    for ([_]f64{ std.math.inf(f64), std.math.nan(f64) }) |bad| {
        const before = std.hash.Wyhash.hash(0, s.pixels());
        p.line(bad, 0, 1, 1, .{});
        p.circle(0, 0, bad, .{});
        try expect.equal(before, std.hash.Wyhash.hash(0, s.pixels()));
    }
    try expect.failure(error.InvalidSize, Canvas.Surface.init(t.allocator, std.math.maxInt(u32), std.math.maxInt(u32)));
}

test "canvas shapes use sextant and braille fallback or the picture owner" {
    if (comptime !@hasDecl(Canvas, "Surface")) return t.expect(false);
    var h = try Harness.init(t.allocator, 2, 1);
    defer h.deinit();
    const shapes: []const Canvas.Shape = &.{.{ .geometry = .{ .line = .{ 0, 0.5, 1, 0.5 } } }};
    try (Canvas{ .marker = .sextant }).draw(h.window(), shapes, .{});
    try h.expectFrame("🬋🬋\n");
    h.screen.clear();
    try (Canvas{}).draw(h.window(), shapes, .{});
    try h.expectFrame("⠒⠒\n");
    var surface = try Canvas.Surface.init(t.allocator, 8, 8);
    defer surface.deinit();
    var layers: visor.Layers = .init(t.allocator);
    defer layers.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    h.screen.clear();
    try (Canvas{}).draw(h.window(), shapes, .{ .caps = .{ .kitty_graphics = true }, .picture = .{ .surface = &surface, .layers = &layers, .writer = &out.writer, .image = .fromRaw(10) } });
    try expect.equal(visor.morse.graphics.Pixels.fromRaw(8), layers.image(.fromRaw(10)).?.width);
    _ = try layers.commitFrame(&out.writer, .{ .kitty_graphics = true });
    try expect.equal(@as(usize, 1), layers.count());
    try h.expectFrame("\n");
    const cells = (Canvas{ .marker = .block, .x_bounds = .{ 0, 4 }, .y_bounds = .{ 0, 2 } }).painter(h.window());
    try cells.circle(2, 1, 1, .{});
    try cells.disc(2, 1, 0.1, .{});
    try cells.points(&.{.{ 0, 0 }}, .{});
    try cells.map(&.{&.{ .{ -100, 2 }, .{ 100, 2 } }}, .{});
    _ = try h.frame();
}

test "raster lines keep finite extreme coordinates through their arithmetic" {
    var surface = try Canvas.Surface.init(t.allocator, 3, 3);
    defer surface.deinit();
    const extreme = std.math.floatMax(f64);
    surface.line(.{ -extreme, -extreme }, .{ extreme, extreme }, .{});
    const alpha = [_]u8{ 255, 75, 0, 75, 255, 75, 0, 75, 255 };
    for (alpha, 0..) |expected, i| try expect.equal(expected, surface.pixels()[i * 4 + 3]);
}

test "raster ellipses keep tiny finite radii through their arithmetic" {
    var surface = try Canvas.Surface.init(t.allocator, 3, 3);
    defer surface.deinit();
    surface.ellipse(.{ 0, 0 }, .{ std.math.floatMin(f64), 1 }, false, .{ .width = 2 });
    try expect.equal(@as(u8, 255), surface.pixels()[3]);
    try expect.equal(@as(u8, 128), surface.pixels()[7]);
    try expect.equal(@as(u8, 0), surface.pixels()[11]);
}

test "surface resize prepares pixels before committing geometry" {
    var no_resize: NoResize = .init(t.allocator);
    try t.checkAllAllocationFailures(no_resize.allocator(), resizeSurface, .{});
}

fn resizeSurface(gpa: std.mem.Allocator) !void {
    var surface = try Canvas.Surface.init(gpa, 2, 3);
    defer surface.deinit();
    surface.pixelsMut()[0] = 91;
    const before = surface.pixels();
    try expect.failure(error.InvalidSize, surface.resize(0, 4));
    surface.resize(4, 2) catch |err| {
        try expect.equal(visor.Pixels{ .width = 2, .height = 3 }, surface.dimensions());
        try t.expect(surface.pixels().ptr == before.ptr);
        try expect.equal(@as(u8, 91), surface.pixels()[0]);
        return err;
    };
    try expect.equal(visor.Pixels{ .width = 4, .height = 2 }, surface.dimensions());
    try expect.equal(@as(usize, 32), surface.pixels().len);
    for (surface.pixels()) |byte| try expect.equal(@as(u8, 0), byte);
}

test "canvas pictures follow the caller's sixel choice and retain the raster through Layers" {
    var h = try Harness.init(t.allocator, 2, 2);
    defer h.deinit();
    var surface = try Canvas.Surface.init(t.allocator, 8, 8);
    defer surface.deinit();
    var layers: visor.Layers = .init(t.allocator);
    defer layers.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const caps: visor.Caps = .{ .kitty_graphics = true, .picture_protocol = .sixel };
    const shapes: []const Canvas.Shape = &.{.{ .geometry = .{ .line = .{ 0, 0.5, 1, 0.5 } } }};
    try (Canvas{}).draw(h.window(), shapes, .{ .caps = caps, .picture = .{ .surface = &surface, .layers = &layers, .writer = &out.writer, .image = .fromRaw(7), .sixel_palette = &.{.{ .r = 255, .g = 255, .b = 255 }} } });
    try expect.equal(visor.Caps.Pictures.sixel, layers.image(.fromRaw(7)).?.protocol);
    try expect.equal(@as(usize, 0), out.written().len);
    layers.configureSize(.{ .cells = .{ .cols = 2, .rows = 2 }, .cell = .{ .width = 4, .height = 8 } });
    try expect.equal(@as(usize, 1), try layers.emit(&out.writer, caps));
    try t.expect(std.mem.find(u8, out.written(), "\x1bP0;1;0q") != null);
}

test "a canvas with a picture and no sixel palette draws cells on a sixel terminal" {
    var h = try Harness.init(t.allocator, 2, 1);
    defer h.deinit();
    var surface = try Canvas.Surface.init(t.allocator, 8, 8);
    defer surface.deinit();
    var layers: visor.Layers = .init(t.allocator);
    defer layers.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const caps: visor.Caps = .{ .sixel = true };
    try expect.equal(visor.Caps.Pictures.sixel, caps.pictures());
    const shapes: []const Canvas.Shape = &.{.{ .geometry = .{ .line = .{ 0, 0.5, 1, 0.5 } } }};
    try (Canvas{}).draw(h.window(), shapes, .{ .caps = caps, .picture = .{ .surface = &surface, .layers = &layers, .writer = &out.writer, .image = .fromRaw(7) } });
    try h.expectFrame("⠒⠒\n");
    try t.expect(layers.image(.fromRaw(7)) == null);
}
