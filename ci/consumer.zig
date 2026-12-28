//! What a project that depends on visor writes, built by `zig build
//! check-consumer` with fetching off and only visor's own dependencies
//! present: visor's build.zig must compile and run without any of its CI
//! dependencies. The Markdown widget and the picture encoders are the
//! modules its build functions make.
const std = @import("std");
const visor = @import("visor");
const Markdown = @import("visor.markdown").Markdown;
const pictures = @import("visor.pictures");
const widgets = visor.widgets;

pub fn main() !void {
    const gpa = std.heap.page_allocator;
    var screen: visor.Screen = try .init(gpa, .{ .cols = 8, .rows = 1 });
    defer screen.deinit();
    const text = try screen.intern("long-cluster");
    const byte_len: visor.ByteLength = text.length();
    const offset: visor.GraphemeOffset = text.offset().?;
    const generation: visor.PoolGeneration = text.generation();
    if (!byte_len.eql(.fromRaw(12)) or !offset.eql(.fromRaw(0)) or generation.eql(.fromRaw(0))) return error.InvalidPoolDomains;
    try (widgets.Paragraph{ .lines = &.{.{ .text = "visor" }} }).draw(screen.window());

    const coloured: visor.EscapedText = .init("\x1b[31mvisor\x1b[0m");
    const segments = try coloured.segments(gpa, &screen);
    defer gpa.free(segments);
    _ = try screen.window().print(segments, .{});
    var line: widgets.LineInput.State = .{};
    try (widgets.LineInput{ .input = .{ .text = "visor", .cursor = 5 } }).draw(screen.window(), &line);

    var document = try Markdown.Document.init(gpa, "# visor\n");
    defer document.deinit();
    try (Markdown{ .document = &document, .theme = .{} }).draw(screen.window());

    var layers: visor.Layers = .init(gpa);
    defer layers.deinit();
    const red: pictures.aperture.View = .{ .width = .literal(1), .height = .literal(1), .format = .rgba8, .stride = .fromRaw(4), .pixels = &.{ 255, 0, 0, 255 } };
    try pictures.storeSixel(gpa, &layers, .fromRaw(1), red, .{});
    try pictures.storeIterm(gpa, &layers, .fromRaw(2), red, 0);

    const wake: fn (*const visor.Tty) ?*visor.reactor.Wake = visor.Tty.resizeWake;
    _ = &wake;
}
