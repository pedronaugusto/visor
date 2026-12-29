//! The README's drawing examples: text that comes with its escapes, runs in the widgets, panels that
//! share a line, a line of input, a canvas in cells and as a picture, and Markdown. Each draws into a
//! grid, with no terminal involved; the two that need one are compiled and not run.

const std = @import("std");
const visor = @import("visor");
const widgets = @import("visor").widgets;
const Markdown = @import("visor.markdown").Markdown;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    _ = &fullScreen;
    _ = &editing;

    var screen: visor.Screen = try .init(gpa, .{ .cols = 80, .rows = 24 });
    defer screen.deinit();
    const window = screen.window();

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try escaped(gpa, &screen, "\x1b[1;31merror\x1b[0m: no such file", &out.writer);
    std.debug.assert(std.mem.find(u8, out.written(), "error") != null);

    try paragraph(window, 0);
    try table(window);
    try panels(window);
    try input(gpa, window);
    try pictures(gpa, window, .{}, &out.writer);
    try notes(gpa, &screen);
}

fn quit(event: visor.morse.Event) bool {
    return event == .key and event.key.matches(.escape, .{});
}

fn paint(window: visor.Window) !void {
    window.clear();
    _ = try window.print(&.{.{ .text = "Escape leaves." }}, .{});
}

fn fullScreen(gpa: std.mem.Allocator, io: std.Io) !void {
    // --- README:loop ---
    const terminal = try visor.Terminal.open(gpa, io, .{});
    defer terminal.close(io);
    while (true) {
        try paint((try terminal.begin()).window());
        _ = try terminal.present(io);
        const event = (try terminal.next(io, .none)).?;
        if (quit(event)) return;
    }
    // --- README:loop ---
}

fn edit(io: std.Io, path: []const u8) !void {
    var child = try std.process.spawn(io, .{ .argv = &.{ "vi", path } });
    _ = try child.wait(io);
}

fn editing(io: std.Io, terminal: *visor.Terminal, path: []const u8) !void {
    // --- README:lend ---
    try terminal.lend(io);
    const edited = edit(io, path); // spawns $EDITOR and waits for it
    try terminal.takeBack(io);
    try edited;
    _ = try terminal.begin(); // at the size the terminal has now
    _ = try terminal.present(io);
    // --- README:lend ---
}

fn escaped(gpa: std.mem.Allocator, screen: *visor.Screen, output: []const u8, stdout: *std.Io.Writer) !void {
    const window = screen.window();
    // --- README:escaped ---
    const line: visor.EscapedText = .init(output); // "\x1b[1;31merror\x1b[0m: no such file"
    const columns = line.width(screen.measure);

    // In a window or a paragraph, as runs.
    const segments = try line.segments(gpa, screen);
    defer gpa.free(segments);
    _ = try window.print(segments, .{ .wrap = .word });

    // Or with no screen at all: cut to the width and written again.
    try line.fit(80, "", .unicode).write(stdout);
    // --- README:escaped ---
    std.debug.assert(columns == 19);
}

fn paragraph(window: visor.Window, scroll: usize) !void {
    // --- README:paragraph ---
    try (widgets.Paragraph{
        .lines = &.{
            .{ .text = "building" },
            .{ .segments = &.{
                .{ .text = "error", .style = .{ .bold = true, .fg = .ansi(.red) } },
                .{ .text = ": no such file: main.zig" },
            } },
        },
        .wrap = .word,
        .scroll = scroll,
    }).draw(window);
    // --- README:paragraph ---
}

fn table(window: visor.Window) !void {
    var table_state: widgets.Table.State = .{};
    // --- README:table ---
    try (widgets.Table{
        .rows = &.{
            .{ .cells = &.{ "parse", "12" } },
            .{ .segments = &.{
                &.{ .{ .text = "link", .style = .{ .bold = true } }, .{ .text = " (cold)" } },
                &.{.{ .text = "940", .style = .{ .fg = .ansi(.red) } }},
            } },
        },
        .widths = &.{ .{ .fill = 1 }, .{ .fixed = 6 } },
        .aligns = &.{ .left, .right },
        .footer = .{ .cells = &.{ "total", "952" } },
    }).draw(window, &table_state);
    // --- README:table ---
}

fn panels(window: visor.Window) !void {
    // --- README:joined ---
    const panel: widgets.Block = .{ .borders = .all, .join = true };
    const left = try panel.draw(window.child(.{ .cols = 21 }));
    const right = try panel.draw(window.child(.{ .col = 20 }));
    // --- README:joined ---
    _ = try left.print(&.{.{ .text = "files" }}, .{});
    _ = try right.print(&.{.{ .text = "text" }}, .{});
}

fn input(gpa: std.mem.Allocator, window: visor.Window) !void {
    var buffer: widgets.TextInput.Buffer = .init(gpa);
    defer buffer.deinit();
    try buffer.insert("secret");
    var line_state: widgets.LineInput.State = .{};
    // --- README:line-input ---
    try (widgets.LineInput{
        .input = buffer.input(),
        .placeholder = &.{.{ .text = "password", .style = .{ .dim = true } }},
        .mask = "*",
    }).draw(window, &line_state);
    // --- README:line-input ---
}

fn pictures(gpa: std.mem.Allocator, window: visor.Window, caps: visor.Caps, writer: *std.Io.Writer) !void {
    var layers: visor.Layers = .init(gpa);
    defer layers.deinit();
    const image_id: visor.ImageId = .fromRaw(1);
    // --- README:canvas ---
    const canvas: widgets.Canvas = .{ .x_bounds = .{ 0, 100 }, .y_bounds = .{ 0, 100 }, .marker = .sextant };
    const shapes: []const widgets.Canvas.Shape = &.{
        .{ .geometry = .{ .circle = .{ 50, 50, 30 } }, .paint = .{ .rgba = .{ 255, 200, 0, 255 } } },
        .{ .geometry = .{ .line = .{ 0, 0, 100, 100 } }, .paint = .{ .blend = .additive } },
    };
    try canvas.draw(window, shapes, .{}); // cells

    var surface = try widgets.Canvas.Surface.init(gpa, 640, 320);
    defer surface.deinit();
    try canvas.draw(window, shapes, .{
        .caps = caps,
        .picture = .{ .surface = &surface, .layers = &layers, .writer = writer, .image = image_id },
    });
    // --- README:canvas ---
}

fn notes(gpa: std.mem.Allocator, screen: *visor.Screen) !void {
    const window = screen.window();
    // --- README:markdown ---
    var document = try Markdown.Document.init(
        gpa,
        "# Notes\n> A **strong** point, a ~~struck~~ one and [a link](https://ziglang.org).\n" ++
            "\n- first item\n- second item\n\n```zig\nconst x = 1;\n```",
    );
    defer document.deinit();
    const markdown: Markdown = .{
        .document = &document,
        .theme = .{
            .heading = @splat(.{ .bold = true }),
            .strong = .{ .bold = true },
            .emphasis = .{ .italic = true },
            .strikethrough = .{ .strikethrough = true },
            .code = .{ .dim = true },
            .inline_code = .{ .reverse = true },
            .link = .{ .underline = .single },
            .quote = .{ .dim = true },
        },
        .scroll = 0,
    };
    try markdown.draw(window);
    const rows = markdown.rowCount(window.cols(), screen.measure);
    // --- README:markdown ---
    std.debug.assert(rows > 0);

    var highlighting: Highlighting = .{ .spans = .{.{ .start = 0, .end = 5, .style = .{ .bold = true } }} };
    try coloured(&document, &highlighting).draw(window);
    std.debug.assert(highlighting.asked);
}

/// Stands for a highlighter: every run of code is bold for its first word.
const Highlighting = struct {
    spans: [1]Markdown.CodeSpan,
    asked: bool = false,

    fn spansOf(h: *Highlighting, code: []const u8, info: []const u8) []const Markdown.CodeSpan {
        h.asked = std.mem.eql(u8, info, "zig");
        return if (code.len < h.spans[0].end) &.{} else &h.spans;
    }
};

// --- README:highlighter ---
fn colours(context: ?*anyopaque, code: []const u8, info: []const u8) []const Markdown.CodeSpan {
    const mine: *Highlighting = @ptrCast(@alignCast(context.?));
    return mine.spansOf(code, info); // kept between frames
}

fn coloured(document: *const Markdown.Document, highlighting: *Highlighting) Markdown {
    return .{
        .document = document,
        .theme = .{},
        .highlighter = .{ .context = highlighting, .spans = &colours },
    };
}
// --- README:highlighter ---
