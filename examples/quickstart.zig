//! Two frames of a grid: the second writes only the cell that changed.
// --- README:quickstart ---
const std = @import("std");
const visor = @import("visor");

pub fn main(init: std.process.Init) !void {
    const size: visor.Size = .{ .cols = 24, .rows = 3 };
    var screen: visor.Screen = try .init(init.gpa, size);
    defer screen.deinit();
    var renderer: visor.Renderer = try .init(init.gpa, size, .{});
    defer renderer.deinit();
    var out: std.Io.Writer.Allocating = .init(init.gpa);
    defer out.deinit();

    const panel = screen.window().child(.{ .border = .{ .where = .all, .glyphs = .rounded } });
    _ = try panel.print(&.{ .{ .text = "tests: ", .style = .{ .bold = true } }, .{ .text = "1 of 9" } }, .{});
    const first = try renderer.draw(&out.writer, &screen, null);

    // What `draw` writes is the difference from the frame before.
    try panel.write(7, 0, "2", .{}, .none);
    const second = try renderer.draw(&out.writer, &screen, null);
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{d} cells, then {d}\n", .{ first.cells, second.cells });
    try stdout.interface.flush();
}
// --- README:quickstart ---
