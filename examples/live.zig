//! A live loop on `visor.Terminal`: take every event that has arrived, then
//! paint and present one frame for them all. `zig build live` runs it in a
//! terminal; `--check` runs the same frame without one, so the ordinary
//! examples step can check it.
const std = @import("std");
const visor = @import("visor");
const morse = visor.morse;

pub const panic = visor.Panic;

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    if (args.next()) |arg| if (std.mem.eql(u8, arg, "--check")) return check(init.gpa);
    const io = init.io;
    const terminal = try visor.Terminal.open(init.gpa, io, .{});
    defer terminal.close(io);
    var count: usize = 0;
    while (true) {
        try paint(try terminal.begin(), count);
        _ = try terminal.present(io);
        // Waits for one event, then takes the rest that are there already.
        var event = (try terminal.next(io, .none)).?;
        while (true) {
            if (quit(event)) return;
            if (event == .key or event == .text) count += 1;
            event = try terminal.next(io, .{ .duration = .{ .raw = .zero, .clock = .awake } }) orelse break;
        }
    }
}

fn quit(event: morse.Event) bool {
    if (event != .key or event.key.kind == .release) return false;
    return event.key.matches(.{ .char = 'q' }, .{}) or event.key.matches(.escape, .{}) or
        event.key.matches(.{ .char = 'c' }, .{ .ctrl = true });
}

fn paint(screen: *visor.Screen, count: usize) !void {
    const win = screen.window();
    win.clear();
    var line: [128]u8 = undefined;
    const text = try std.mem.print(&line, "Input events: {d}\nResize the terminal. q, Escape or Ctrl+C leaves.", .{count});
    _ = try win.printSegment(.{ .text = text }, .{});
}

fn check(gpa: std.mem.Allocator) !void {
    var session = try visor.Session.init(gpa, .{ .cells = .{ .cols = 60, .rows = 3 } }, .{ .graphics_id = visor.Terminal.probe_id });
    defer session.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    _ = try session.handle(&out.writer, .{ .resize = .{ .cols = 50, .rows = 4 } }, .zero);
    _ = try session.resize(&out.writer);
    try paint(session.screen(), 3);
    _ = try session.draw(&out.writer);
    if (session.screen().dimensions().cols != 50 or out.written().len == 0) return error.ExampleFailed;
    if (!quit(.{ .key = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } } })) return error.ExampleFailed;
}
