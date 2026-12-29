const std = @import("std");
const NoResize = @import("shakedown").alloc.NoResize;
const Counting = @import("shakedown").alloc.Counting;
const morse = @import("dependencies.zig").morse;
const geom = @import("geom.zig");
const Caps = @import("caps.zig").Caps;
const shm = @import("layer/shm.zig");
const term = @import("term.zig");
const Allocator = std.mem.Allocator;
const Rect = geom.Rect;
const Writer = std.Io.Writer;
const Image = @import("layer.zig").Image;
const ImageId = @import("layer.zig").ImageId;
const Pixels = @import("layer.zig").Pixels;
const Layer = @import("layer.zig").Layer;
const ImageIds = @import("layer.zig").ImageIds;
const Replacement = @import("layer.zig").Replacement;
const Layers = @import("layer.zig").Layers;
const SharedMemory = @import("layer.zig").SharedMemory;
const Transmit = @import("layer.zig").Transmit;
const layer_access = @import("layer.zig").test_access;
const testing = std.testing;
const expect = @import("shakedown").expect;

const Screen = @import("screen.zig").Screen;
const Renderer = @import("render.zig").Renderer;

/// A screen with pictures, a renderer, and a terminal that can say what it
/// was sent.
const Fixture = struct {
    gpa: Allocator,
    screen: Screen,
    renderer: Renderer,
    out: std.Io.Writer.Allocating,
    layers: Layers,

    fn init(gpa: Allocator, cols: u16, rows: u16) !Fixture {
        const size: geom.Size = .{ .cols = cols, .rows = rows };
        var s: Screen = try .init(gpa, size);
        errdefer s.deinit();
        s.measure = .unicode;
        var r: Renderer = try .init(gpa, size, .{ .width_method = .unicode, .osc8 = true, .kitty_graphics = true });
        errdefer r.deinit();
        r.shown = false;
        r.own_cursor = .{ .col = 0, .row = 0 };
        return .{
            .gpa = gpa,
            .layers = .init(gpa),
            .screen = s,
            .renderer = r,
            .out = .init(gpa),
        };
    }

    fn deinit(f: *Fixture) void {
        f.screen.deinit();
        f.layers.deinit();
        f.renderer.deinit();
        f.out.deinit();
        f.* = undefined;
    }

    fn draw(f: *Fixture) !Renderer.Stats {
        f.out.clearRetainingCapacity();
        return f.renderer.draw(&f.out.writer, &f.screen, &f.layers);
    }

    fn written(f: *Fixture) []const u8 {
        return f.out.written();
    }
};

test "the order tuple sorts left to right so a child never escapes its parent" {
    const Order = Layer.Order;
    try testing.expect(Order.before(.{ .layer = 0 }, .{ .layer = 1 }));
    try testing.expect(Order.before(.{ .layer = 1, .z = 0 }, .{ .layer = 1, .z = 1 }));
    try testing.expect(Order.before(.{ .layer = 1, .z = 1, .sibling = 0 }, .{ .layer = 1, .z = 1, .sibling = 1 }));
    // A deep child of an early parent still comes first.
    try testing.expect(Order.before(.{ .layer = 0, .z = 99 }, .{ .layer = 1, .z = -99 }));
    try testing.expect(!Order.before(.{ .layer = 1 }, .{ .layer = 1 }));
}

test "a layer is placed by the id the program chose, with no round trip" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();

    try f.layers.declare(.{
        .image = .fromRaw(13),
        .rect = .{ .col = 2, .row = 1, .cols = 8, .rows = 4 },
    });
    const stats = try f.draw();
    try expect.equal(@as(u32, 1), stats.placements);
    const bytes = f.written();
    try testing.expect(std.mem.find(u8, bytes, "i=13") != null);
    try testing.expect(std.mem.find(u8, bytes, "a=p") != null);
    try testing.expect(std.mem.find(u8, bytes, "q=2") != null);
    try testing.expect(std.mem.find(u8, bytes, "C=1") != null);
    try testing.expect(std.mem.find(u8, bytes, "z=-1000000") != null);
    // Placed from the cell it belongs at.
    try testing.expect(std.mem.find(u8, bytes, "\x1b[2;3H") != null);
}

test "the same layer declared again writes nothing" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    const layer: Layer = .{ .image = .fromRaw(1), .rect = .{ .col = 0, .row = 0, .cols = 4, .rows = 2 } };
    try f.layers.declare(layer);
    _ = try f.draw();
    try f.layers.declare(layer);
    const stats = try f.draw();
    try expect.equal(@as(u32, 0), stats.placements);
    try expect.equal(@as(usize, 0), stats.bytes);
}

test "a layer that moved is replaced rather than deleted and placed again" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();

    try f.layers.declare(.{
        .image = .fromRaw(1),
        .rect = .{ .col = 0, .row = 0, .cols = 4, .rows = 2 },
    });
    _ = try f.draw();
    try f.layers.declare(.{
        .image = .fromRaw(1),
        .rect = .{ .col = 6, .row = 2, .cols = 4, .rows = 2 },
    });
    const stats = try f.draw();
    try expect.equal(@as(u32, 1), stats.placements);
    try testing.expect(std.mem.find(u8, f.written(), "a=d") == null);
    try testing.expect(std.mem.find(u8, f.written(), "a=p") != null);
}

test "a layer that begins outside the grid is not placed, and one that went there is deleted" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    const above: Layer = .{ .image = .fromRaw(2), .rect = .{ .cols = 2, .rows = 1 }, .order = .{ .z = 1 } };
    var layer: Layer = .{ .image = .fromRaw(1), .rect = .{ .col = 0, .row = 9, .cols = 4, .rows = 2 } };

    // Past the last row, and past the last column.
    for ([_]Rect{ .{ .row = 9, .cols = 4, .rows = 2 }, .{ .row = 6, .cols = 4, .rows = 2 }, .{ .col = 20, .cols = 4, .rows = 2 } }) |rect| {
        layer.rect = rect;
        try f.layers.declare(layer);
        try expect.equal(@as(u32, 0), (try f.draw()).placements);
        try expect.equal(@as(usize, 0), f.layers.count());
    }

    // On the grid, away from it, and nothing more to say while it stays.
    layer.rect = .{ .row = 2, .cols = 4, .rows = 2 };
    try f.layers.declare(layer);
    try f.layers.declare(above);
    try expect.equal(@as(u32, 2), (try f.draw()).placements);
    layer.rect.row = 6;
    try f.layers.declare(layer);
    try f.layers.declare(above);
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "a=d,q=2,d=i,i=1,p=1") != null);
    try testing.expect(std.mem.find(u8, f.written(), "a=p,q=2,i=1,") == null);
    try expect.equal(@as(usize, 1), f.layers.count());
    try f.layers.declare(layer);
    try f.layers.declare(above);
    try expect.equal(@as(usize, 0), (try f.draw()).bytes);
}

test "a layer that left is deleted by name and its bytes are kept" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();

    try f.layers.declare(.{
        .image = .fromRaw(5),
        .placement = .fromRaw(3),
        .rect = .{ .col = 0, .row = 0, .cols = 4, .rows = 2 },
    });
    _ = try f.draw();
    const stats = try f.draw();
    try expect.equal(@as(u32, 1), stats.placements);
    const bytes = f.written();
    try testing.expect(std.mem.find(u8, bytes, "a=d") != null);
    // The narrow form: this image, this placement, lowercase so the pixels
    // stay on the terminal.
    try testing.expect(std.mem.find(u8, bytes, "d=i") != null);
    try testing.expect(std.mem.find(u8, bytes, "i=5") != null);
    try testing.expect(std.mem.find(u8, bytes, "p=3") != null);
    try testing.expect(std.mem.find(u8, bytes, "d=I") == null);
    try testing.expect(std.mem.find(u8, bytes, "d=a") == null);
}

test "after a resize every picture is placed again, and one that left is still deleted" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    const stays: Layer = .{ .image = .fromRaw(1), .rect = .{ .col = 0, .row = 4, .cols = 4, .rows = 2 } };
    const leaves: Layer = .{ .image = .fromRaw(2), .rect = .{ .col = 8, .row = 0, .cols = 4, .rows = 2 } };
    try f.layers.declare(stays);
    try f.layers.declare(leaves);
    _ = try f.draw();

    // The terminal took a new size and may have moved or dropped either;
    // the one the layout keeps in the same cells is placed there again.
    const size: geom.Size = .{ .cols = 24, .rows = 6 };
    try f.screen.resize(size);
    try f.renderer.resize(size);
    try f.layers.declare(stays);
    const stats = try f.draw();
    try expect.equal(@as(u32, 2), stats.placements);
    const bytes = f.written();
    try testing.expect(std.mem.find(u8, bytes, "a=p") != null);
    try testing.expect(std.mem.find(u8, bytes, "i=1") != null);
    try testing.expect(std.mem.find(u8, bytes, "a=d") != null);
    try testing.expect(std.mem.find(u8, bytes, "i=2") != null);

    // And once placed, it is known where it is again.
    try f.layers.declare(stays);
    try expect.equal(@as(u32, 0), (try f.draw()).placements);
}

test "a frame written as a scroll places every picture again, after the scroll that moved them" {
    var f: Fixture = try .init(testing.allocator, 10, 12);
    defer f.deinit();
    f.renderer.caps.scroll_detection = true;
    f.renderer.caps.su = true;
    f.renderer.caps.decstbm = true;
    const inside: Layer = .{ .image = .fromRaw(1), .rect = .{ .col = 5, .row = 4, .cols = 2, .rows = 2 } };
    const above: Layer = .{ .image = .fromRaw(2), .rect = .{ .col = 5, .row = 0, .cols = 2, .rows = 1 } };
    for (0..12) |row| {
        var buf: [8]u8 = undefined;
        const text = try std.mem.print(&buf, "r{d:0>2}", .{row});
        for (text, 0..) |c, i| try f.screen.write(@intCast(i), @intCast(row), &.{c}, .{}, .none);
    }
    try f.layers.declare(inside);
    try f.layers.declare(above);
    _ = try f.draw();

    // The whole screen, up and down, and a band inside it: each time the
    // program keeps its pictures where they were.
    const whole: Rect = .fromSize(f.screen.dimensions());
    const band: Rect = .{ .col = 0, .row = 2, .cols = 10, .rows = 8 };
    for ([_]struct { rect: Rect, rows: i32, bytes: []const u8 }{
        .{ .rect = whole, .rows = 1, .bytes = "\x1b[1S" },
        .{ .rect = whole, .rows = -1, .bytes = "\x1b[1T" },
        .{ .rect = band, .rows = 1, .bytes = "\x1b[1S" },
    }) |case| {
        f.screen.scroll(case.rect, case.rows);
        try f.layers.declare(inside);
        try f.layers.declare(above);
        const stats = try f.draw();
        try testing.expect(stats.scrolled > 0);
        try expect.equal(@as(u32, 2), stats.placements);
        const scrolled = std.mem.find(u8, f.written(), case.bytes).?;
        const placed = std.mem.find(u8, f.written(), "\x1b_Ga=p").?;
        try testing.expect(scrolled < placed);

        // And once placed, they are known where they are again.
        try f.layers.declare(inside);
        try f.layers.declare(above);
        try expect.equal(@as(usize, 0), (try f.draw()).bytes);
    }
}

test "a picture swapped for another is placed before the old one goes" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    const at: Rect = .{ .col = 1, .row = 1, .cols = 6, .rows = 3 };
    try f.layers.declare(.{ .image = .fromRaw(6), .rect = at });
    _ = try f.draw();
    try f.layers.declare(.{ .image = .fromRaw(7), .rect = at });
    _ = try f.draw();
    const bytes = f.written();
    const placed = std.mem.find(u8, bytes, "a=p,q=2,i=7").?;
    const dropped = std.mem.find(u8, bytes, "a=d,q=2,d=i,i=6").?;
    try testing.expect(placed < dropped);
}

test "an image sent quietly is ready at once, compressed when that is smaller" {
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    // A dark picture, the kind that deflates to nothing.
    var pixels: [64 * 64 * 4]u8 = @splat(0);
    const sent = try l.transmit(&out.writer, .fromRaw(9), &pixels, .{ .width = .fromRaw(64), .height = .fromRaw(64) });
    try testing.expect(sent < pixels.len / 10);
    const bytes = out.written();
    try testing.expect(std.mem.startsWith(u8, bytes, "\x1b_Gq=2,i=9,"));
    try testing.expect(std.mem.find(u8, bytes, "o=z") != null);
    try testing.expect(l.ready(.fromRaw(9), ms(0), .fromMilliseconds(250)));
    try expect.equal(Image.State.ready, l.image(.fromRaw(9)).?.state());

    // Noise does not deflate, and goes as it is.
    out.clearRetainingCapacity();
    var noise: [256]u8 = undefined;
    var x: u32 = 0x12345678;
    for (&noise) |*b| {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        b.* = @truncate(x);
    }
    const raw = try l.transmit(&out.writer, .fromRaw(10), &noise, .{ .width = .fromRaw(8), .height = .fromRaw(8) });
    try expect.equal(noise.len, raw);
    try testing.expect(std.mem.find(u8, out.written(), "o=z") == null);
}

test "the pixels decompress to what was sent, chunk after chunk" {
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var pixels: [96 * 96 * 4]u8 = undefined;
    // Smooth with some noise: it compresses, but not to a single chunk.
    for (&pixels, 0..) |*b, i| b.* = @truncate((i / 7) ^ ((i *% 2654435761) >> 29));
    _ = try l.transmit(&out.writer, .fromRaw(4), &pixels, .{ .width = .fromRaw(96), .height = .fromRaw(96) });

    // Join the chunks' payloads, undo the base64, then the deflate.
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(testing.allocator);
    var chunks: usize = 0;
    var rest = out.written();
    while (std.mem.find(u8, rest, "\x1b_G")) |at| {
        const semi = std.mem.findScalarPos(u8, rest, at, ';').?;
        const end = std.mem.findPos(u8, rest, semi, "\x1b\\").?;
        try joined.appendSlice(testing.allocator, rest[semi + 1 .. end]);
        rest = rest[end + 2 ..];
        chunks += 1;
    }
    try testing.expect(chunks > 1);
    const decoded = try testing.allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(joined.items));
    defer testing.allocator.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, joined.items);
    var reader: std.Io.Reader = .fixed(decoded);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&reader, .zlib, &window);
    var back: std.Io.Writer.Allocating = .init(testing.allocator);
    defer back.deinit();
    _ = try inflate.reader.streamRemaining(&back.writer);
    try expect.equalSlices(u8, &pixels, back.written());
}

test "an image sent asking for an answer is ready on the word, or when the grace runs out" {
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const px = [_]u8{ 1, 2, 3, 4 };

    _ = try l.transmit(&out.writer, .fromRaw(6), &px, .{ .width = .fromRaw(1), .height = .fromRaw(1), .answer = true, .now = ms(1000) });
    try testing.expect(std.mem.find(u8, out.written(), "q=") == null);
    try testing.expect(!l.ready(.fromRaw(6), ms(1100), .fromMilliseconds(250)));
    l.ack(.{ .id = .fromRaw(6), .message = "OK" });
    try testing.expect(l.ready(.fromRaw(6), ms(1101), .fromMilliseconds(250)));
    try expect.equal(@as(?bool, true), l.answers);

    // A refusal: not ready, and the program sends again.
    _ = try l.transmit(&out.writer, .fromRaw(7), &px, .{ .width = .fromRaw(1), .height = .fromRaw(1), .answer = true, .now = ms(2000) });
    l.ack(.{ .id = .fromRaw(7), .message = "EBADPNG: bad data" });
    try testing.expect(!l.ready(.fromRaw(7), ms(5000), .fromMilliseconds(250)));
    try expect.equal(Image.State.failed, l.image(.fromRaw(7)).?.state());

    // An answer about an id never sent here -- a probe's -- changes nothing.
    l.ack(.{ .id = .fromRaw(31), .message = "OK" });
    try testing.expect(l.image(.fromRaw(31)) == null);
}

test "a terminal that never answers is given the grace once, and then not waited for" {
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const px = [_]u8{ 1, 2, 3, 4 };

    _ = try l.transmit(&out.writer, .fromRaw(2), &px, .{ .width = .fromRaw(1), .height = .fromRaw(1), .answer = true, .now = ms(1000) });
    try testing.expect(!l.ready(.fromRaw(2), ms(1249), .fromMilliseconds(250)));
    try testing.expect(l.ready(.fromRaw(2), ms(1250), .fromMilliseconds(250)));
    try expect.equal(@as(u32, 1), l.fallbacks);
    try expect.equal(@as(?bool, false), l.answers);

    _ = try l.transmit(&out.writer, .fromRaw(3), &px, .{ .width = .fromRaw(1), .height = .fromRaw(1), .answer = true, .now = ms(2000) });
    try testing.expect(l.ready(.fromRaw(3), ms(2000), .fromMilliseconds(250)));
    try expect.equal(@as(u32, 1), l.fallbacks);
}

test "sending to an id on screen places it again, and freeing takes it all away" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    var sent: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sent.deinit();
    const px = [_]u8{ 1, 2, 3, 4 };
    const layer: Layer = .{ .image = .fromRaw(8), .rect = .{ .col = 0, .row = 0, .cols = 4, .rows = 2 } };

    _ = try f.layers.transmit(&sent.writer, .fromRaw(8), &px, .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    try f.layers.declare(layer);
    _ = try f.draw();
    try expect.equal(@as(usize, 1), f.layers.count());

    // New pixels under the same id: the terminal took the placement down,
    // so the next frame puts it back though the layer did not move.
    _ = try f.layers.transmit(&sent.writer, .fromRaw(8), &px, .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    try expect.equal(@as(usize, 1), f.layers.own_images.items.len);
    try f.layers.declare(layer);
    const again = try f.draw();
    try expect.equal(@as(u32, 1), again.placements);
    try testing.expect(std.mem.find(u8, f.written(), "a=p") != null);

    // Freed: the pixels and the placements, in one command the program
    // wrote, and nothing for the next frame to delete.
    sent.clearRetainingCapacity();
    try f.layers.deleteImage(&sent.writer, .fromRaw(8));
    try testing.expectEqualStrings("\x1b_Ga=d,q=2,d=I,i=8\x1b\\", sent.written());
    try testing.expect(f.layers.image(.fromRaw(8)) == null);
    try expect.equal(@as(usize, 0), f.layers.count());
    const after = try f.draw();
    try expect.equal(@as(u32, 0), after.placements);
    try expect.equal(@as(usize, 0), after.bytes);
}

test "a layer at its own size names no columns or rows" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    try f.layers.declare(.{
        .image = .fromRaw(16),
        .placement = .fromRaw(9),
        .rect = .{ .col = 3, .row = 2 },
        .x_offset = .fromRaw(6),
        .y_offset = .fromRaw(10),
    });
    _ = try f.draw();
    const bytes = f.written();
    try testing.expect(std.mem.find(u8, bytes, "i=16,p=9,X=6,Y=10,z=") != null);
    try testing.expect(std.mem.find(u8, bytes, "c=") == null);
    try testing.expect(std.mem.find(u8, bytes, "r=") == null);
}

test "the images list is as long as the pictures alive" {
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const px = [_]u8{ 1, 2, 3, 4 };
    for (0..100) |i| {
        const id: ImageId = .fromRaw(@intCast(2 + i % 4));
        _ = try l.transmit(&out.writer, id, &px, .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    }
    try expect.equal(@as(usize, 4), l.own_images.items.len);
    try l.deleteAll(&out.writer);
    try expect.equal(@as(usize, 0), l.own_images.items.len);
}

test "layers are stacked in the order their tuples give" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();

    try f.layers.declare(.{
        .image = .fromRaw(2),
        .rect = .{ .col = 0, .row = 0, .cols = 2, .rows = 2 },
        .order = .{ .layer = 1 },
    });
    try f.layers.declare(.{
        .image = .fromRaw(1),
        .rect = .{ .col = 4, .row = 0, .cols = 2, .rows = 2 },
        .order = .{ .layer = 0 },
    });
    _ = try f.draw();
    const bytes = f.written();
    const first = std.mem.find(u8, bytes, "i=1,").?;
    const second = std.mem.find(u8, bytes, "i=2,").?;
    try testing.expect(first < second);
    try testing.expect(std.mem.find(u8, bytes, "z=-1000000") != null);
    try testing.expect(std.mem.find(u8, bytes, "z=-999999") != null);
}

test "inserting a layer re-places unchanged layers at their new z positions" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();

    const a: Layer = .{ .image = .fromRaw(1), .rect = .{ .cols = 2, .rows = 2 }, .order = .{ .layer = 1 } };
    const b: Layer = .{ .image = .fromRaw(2), .rect = .{ .col = 3, .cols = 2, .rows = 2 }, .order = .{ .layer = 2 } };
    try f.layers.declare(a);
    try f.layers.declare(b);
    _ = try f.draw();

    try f.layers.declare(.{
        .image = .fromRaw(3),
        .rect = .{ .col = 6, .cols = 2, .rows = 2 },
        .order = .{ .layer = 0 },
    });
    try f.layers.declare(a);
    try f.layers.declare(b);
    const stats = try f.draw();
    try expect.equal(@as(u32, 3), stats.placements);
}

/// The z of the last placement of `id` in `bytes`.
fn lastZ(bytes: []const u8, id: u32) !?i32 {
    var buf: [16]u8 = undefined;
    const named = try std.mem.print(&buf, "i={d},", .{id});
    var z: ?i32 = null;
    var commands = std.mem.splitSequence(u8, bytes, "\x1b_G");
    while (commands.next()) |command| {
        if (std.mem.find(u8, command, "a=p") == null or std.mem.find(u8, command, named) == null) continue;
        const start = (std.mem.find(u8, command, "z=") orelse continue) + 2;
        const end = std.mem.findNonePos(u8, command, start, "-0123456789") orelse command.len;
        z = try std.fmt.parseInt(i32, command[start..end], 10);
    }
    return z;
}

test "a picture above deleted ones stays under a new one above it" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    var sent: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sent.deinit();
    var layers: [4]Layer = undefined;
    for (&layers, 1..) |*layer, id| layer.* = .{ .image = .fromRaw(@intCast(id)), .rect = .{ .cols = 4, .rows = 2 }, .order = .{ .z = @intCast(id) } };
    for (layers[0..3]) |layer| try f.layers.declare(layer);
    _ = try f.draw();
    try sent.writer.writeAll(f.written());

    try f.layers.deleteImage(&sent.writer, .fromRaw(1));
    try f.layers.deleteImage(&sent.writer, .fromRaw(2));
    for (layers[2..]) |layer| try f.layers.declare(layer);
    _ = try f.draw();
    try sent.writer.writeAll(f.written());
    try testing.expect((try lastZ(sent.written(), 3)).? < (try lastZ(sent.written(), 4)).?);

    // Nothing left to say.
    for (layers[2..]) |layer| try f.layers.declare(layer);
    try expect.equal(@as(usize, 0), (try f.draw()).bytes);
}

test "a layer over the text gets a z at or above zero" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    try f.layers.declare(.{
        .image = .fromRaw(1),
        .rect = .{ .col = 0, .row = 0, .cols = 2, .rows = 2 },
        .under = false,
    });
    _ = try f.draw();
    // Zero is the protocol's own default for `z`, so it is not written;
    // what matters is that nothing put it under the text.
    try testing.expect(std.mem.find(u8, f.written(), "z=-") == null);
}

test "a terminal with no graphics gets no graphics commands" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    f.renderer.caps.kitty_graphics = false;
    try f.layers.declare(.{
        .image = .fromRaw(1),
        .rect = .{ .col = 0, .row = 0, .cols = 2, .rows = 2 },
    });
    const stats = try f.draw();
    try expect.equal(@as(u32, 0), stats.placements);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b_G") == null);
}

//=========================================================================
// The three things the layer that came before this one got wrong.
//=========================================================================

test "the text pass never deletes a placement" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();

    try f.layers.declare(.{
        .image = .fromRaw(1),
        .rect = .{ .col = 0, .row = 0, .cols = 8, .rows = 4 },
    });
    try f.screen.write(0, 5, "a", .{}, .none);
    _ = try f.draw();

    // A frame in which one cell changed and the picture did not.
    try f.layers.declare(.{
        .image = .fromRaw(1),
        .rect = .{ .col = 0, .row = 0, .cols = 8, .rows = 4 },
    });
    try f.screen.write(1, 5, "b", .{}, .none);
    const stats = try f.draw();

    try testing.expect(stats.cells > 0);
    try expect.equal(@as(u32, 0), stats.placements);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b_G") == null);
    try testing.expect(std.mem.find(u8, f.written(), "a=d") == null);
}

test "a link survives a frame in which a neighbouring cell changed" {
    var f: Fixture = try .init(testing.allocator, 20, 2);
    defer f.deinit();

    const l = try f.screen.link("https://ziglang.org", "id=1");
    try f.screen.write(0, 0, "z", .{}, l);
    try f.screen.write(1, 0, "i", .{}, l);
    try f.screen.write(2, 0, "g", .{}, l);
    _ = try f.draw();

    // The cell beside the link changes; the link's own cells do not.
    try f.screen.write(5, 0, "x", .{}, .none);
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "\x1b]8;") == null);
    for (0..3) |col| {
        try expect.equal(l, f.screen.readCell(@intCast(col), 0).?.link);
    }

    // And a link differing only in its parameters is a different link.
    const other = try f.screen.link("https://ziglang.org", "id=2");
    try testing.expect(l != other);
    try f.screen.write(1, 0, "i", .{}, other);
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "id=2") != null);
}

test "a program that asks for clicks gets clicks and no motion" {
    // Not this package's code, but this package's promise: a program that
    // asks for clicks gets clicks, and not a report for every cell the
    // pointer crosses.
    var buffer: [256]u8 = undefined;
    var out: Writer = .fixed(&buffer);
    try morse.mouse(&out, .{ .motion = .press });
    const bytes = out.buffered();
    try testing.expect(std.mem.find(u8, bytes, "\x1b[?1000h") != null);
    try testing.expect(std.mem.find(u8, bytes, "\x1b[?1006h") != null);
    try testing.expect(std.mem.find(u8, bytes, "\x1b[?1002h") == null);
    try testing.expect(std.mem.find(u8, bytes, "\x1b[?1003h") == null);
    try testing.expect(std.mem.find(u8, bytes, "\x1b[?1002l") != null);
    try testing.expect(std.mem.find(u8, bytes, "\x1b[?1003l") != null);
}

test "sending pictures again allocates nothing once the buffers have grown" {
    var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const gpa = counting.allocator();
    var layers: Layers = .init(gpa);
    defer layers.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});

    // A dark picture, which deflates to a fraction of itself.
    const pixels: [64 * 64 * 4]u8 = @splat(0);
    _ = try layers.transmit(&sink.writer, .fromRaw(7), &pixels, .{ .width = .fromRaw(64), .height = .fromRaw(64) });
    const grown = counting.allocations;
    try testing.expect(grown > 0);
    for (0..4) |_| _ = try layers.transmit(&sink.writer, .fromRaw(7), &pixels, .{ .width = .fromRaw(64), .height = .fromRaw(64) });
    try expect.equal(grown, counting.allocations);
}

test "a picture through shared memory: the name goes, the terminal's word settles the medium" {
    if (!shm.supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    const pixels = [_]u8{ 9, 8, 7, 6 };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    // tried, and read: the medium is on for good, the object gone
    var l: Layers = .init(testing.allocator);
    l.configureSharedMemory(true);
    defer l.deinit();
    const n = try l.transmit(&out.writer, .fromRaw(5), &pixels, .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    try testing.expect(std.mem.find(u8, out.written(), "t=s") != null);
    try testing.expect(std.mem.find(u8, out.written(), "S=4") != null);
    const name = l.image(.fromRaw(5)).?.shm.?;
    try expect.equal(name.len, n);
    // on trial, the terminal is asked to answer even when the caller was not
    try testing.expect(!l.ready(.fromRaw(5), ms(0), .fromMilliseconds(1000)));
    l.ack(.{ .id = .fromRaw(5), .message = "OK" });
    try testing.expect(l.ready(.fromRaw(5), ms(0), .fromMilliseconds(1000)));
    try testing.expect(l.shared_memory.?.state == .yes);
    try testing.expect(l.image(.fromRaw(5)).?.shm == null);
    // the object was released: its name can be put again
    shm.release(name, try shm.put(name, &pixels));
}

test "a picture sent again before the first answer leaves the trial of shared memory open" {
    if (!shm.supported) return error.SkipZigTest;
    const how: Transmit = .{ .width = .fromRaw(1), .height = .fromRaw(1), .compress = false };
    for ([_]struct { answer: []const u8, medium: @FieldType(SharedMemory, "state") }{
        .{ .answer = "OK", .medium = .yes },
        .{ .answer = "EBADF:no such object", .medium = .no },
    }) |case| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var l: Layers = .init(testing.allocator);
        defer l.deinit();
        l.configureSharedMemory(true);
        _ = try l.transmit(&out.writer, .fromRaw(7), "abcd", how);
        const name = l.image(.fromRaw(7)).?.shm.?;

        // The terminal may not have read the first yet, so its object stays
        // and the second goes in the escape code.
        var again = how;
        again.answer = true;
        out.clearRetainingCapacity();
        _ = try l.transmit(&out.writer, .fromRaw(7), "efgh", again);
        try testing.expect(std.mem.find(u8, out.written(), "t=s") == null);
        try expect.equal(@as(usize, 1), l.shared_objects.items.len);
        try testing.expect(l.shared_memory.?.state == .trying);

        // The first answer is about the first picture and settles the
        // medium; the second is about the one there now.
        l.ack(.{ .id = .fromRaw(7), .message = case.answer });
        try testing.expect(l.shared_memory.?.state == case.medium);
        try expect.equal(Image.State.loading, l.image(.fromRaw(7)).?.state());
        shm.release(name, try shm.put(name, "gone"));
        l.ack(.{ .id = .fromRaw(7), .message = "OK" });
        try testing.expect(l.ready(.fromRaw(7), ms(0), .fromMilliseconds(1000)));
        try testing.expect(l.shared_memory.?.state == case.medium);
    }
}

test "an answer for a picture since replaced under its id is not taken for the new one's" {
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    var sink: Writer.Discarding = .init(&.{});
    const how: Transmit = .{ .width = .fromRaw(1), .height = .fromRaw(1), .answer = true };
    _ = try l.transmit(&sink.writer, .fromRaw(7), "abcd", how);
    _ = try l.transmit(&sink.writer, .fromRaw(7), "efgh", how);
    l.ack(.{ .id = .fromRaw(7), .message = "ENODATA:cut short" });
    try expect.equal(Image.State.loading, l.image(.fromRaw(7)).?.state());
    l.ack(.{ .id = .fromRaw(7), .message = "OK" });
    try expect.equal(Image.State.ready, l.image(.fromRaw(7)).?.state());
}

test "a terminal that cannot read shared memory gets the picture again in the escape code" {
    if (!shm.supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    const pixels = [_]u8{ 1, 2, 3, 4 };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    // refused: the medium is off, the picture failed and is sent again
    var l: Layers = .init(testing.allocator);
    l.configureSharedMemory(true);
    defer l.deinit();
    _ = try l.transmit(&out.writer, .fromRaw(7), &pixels, .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    l.ack(.{ .id = .fromRaw(7), .message = "EBADF:no such object" });
    try testing.expect(l.shared_memory.?.state == .no);
    try testing.expect(!l.ready(.fromRaw(7), ms(0), .fromMilliseconds(1000)));
    out.clearRetainingCapacity();
    _ = try l.transmit(&out.writer, .fromRaw(7), &pixels, .{ .width = .fromRaw(1), .height = .fromRaw(1), .compress = false });
    try testing.expect(std.mem.find(u8, out.written(), "t=s") == null);
    try testing.expect(l.ready(.fromRaw(7), ms(0), .fromMilliseconds(1000)));

    // silence: a terminal that never answers is not trusted with another
    var q: Layers = .init(testing.allocator);
    q.configureSharedMemory(true);
    defer q.deinit();
    _ = try q.transmit(&out.writer, .fromRaw(8), &pixels, .{ .width = .fromRaw(1), .height = .fromRaw(1), .now = ms(0) });
    try testing.expect(!q.ready(.fromRaw(8), ms(10), .fromMilliseconds(1000)));
    try testing.expect(!q.ready(.fromRaw(8), ms(2000), .fromMilliseconds(1000)));
    try testing.expect(q.shared_memory.?.state == .no);
    try testing.expect(q.image(.fromRaw(8)).?.shm == null);
}

test "a picture written where it is sent from: shared memory's own bytes, nothing staged" {
    if (!shm.supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var l: Layers = .init(gpa);
    l.configureSharedMemory(true);
    defer l.deinit();
    const room = try l.prepare(.fromRaw(5), 4, .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    try expect.equal(@as(usize, 4), room.len);
    @memcpy(room, &[_]u8{ 9, 8, 7, 6 });
    // nothing reaches the terminal, and nothing is recorded, until it is sent
    try expect.equal(@as(usize, 0), out.written().len);
    try testing.expect(l.image(.fromRaw(5)) == null);
    try expect.failure(error.Busy, l.prepare(.fromRaw(6), 4, .{}));
    const n = try l.transmitPrepared(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "t=s") != null);
    try testing.expect(std.mem.find(u8, out.written(), "S=4") != null);
    const name = l.image(.fromRaw(5)).?.shm.?;
    try expect.equal(name.len, n);
    try expect.equal(@as(usize, 0), l.staged.items.len);
    // the terminal's word settles it, as for a picture copied in
    l.ack(.{ .id = .fromRaw(5), .message = "OK" });
    try testing.expect(l.shared_memory.?.state == .yes);
    shm.release(name, try shm.put(name, "gone"));
}

test "a picture written where it is sent from goes in the escape code as transmit sends it" {
    const gpa = testing.allocator;
    var pixels: [32 * 32 * 4]u8 = undefined;
    for (&pixels, 0..) |*b, i| b.* = @truncate(i *% 7);
    var direct: std.Io.Writer.Allocating = .init(gpa);
    defer direct.deinit();
    var a: Layers = .init(gpa);
    defer a.deinit();
    const sent = try a.transmit(&direct.writer, .fromRaw(3), &pixels, .{ .width = .fromRaw(32), .height = .fromRaw(32) });

    var prepared: std.Io.Writer.Allocating = .init(gpa);
    defer prepared.deinit();
    var b: Layers = .init(gpa);
    defer b.deinit();
    for (0..2) |_| {
        prepared.clearRetainingCapacity();
        @memcpy(try b.prepare(.fromRaw(3), pixels.len, .{ .width = .fromRaw(32), .height = .fromRaw(32) }), &pixels);
        try expect.equal(sent, try b.transmitPrepared(&prepared.writer));
        try testing.expectEqualStrings(direct.written(), prepared.written());
    }
    try testing.expect(b.image(.fromRaw(3)).?.state() == .ready);
}

test "a prepared picture holds its id, and taken back leaves nothing" {
    const gpa = testing.allocator;
    var l: Layers = .init(gpa);
    l.configureSharedMemory(true);
    defer l.deinit();
    var ids = try ImageIds.init(.fromRaw(1), .fromRaw(3), try morse.graphics.QueryImageId.fromRaw(3));
    _ = try l.prepare(.fromRaw(1), 8, .{ .width = .fromRaw(2), .height = .fromRaw(1) });
    const name = if (l.prepared.?.shared) |created| created.object.name else null;
    // the id is taken while it is prepared, though no image has it yet
    try expect.equal(ImageId.fromRaw(2), try ids.acquire(&l));
    l.discardPrepared();
    try testing.expect(l.prepared == null);
    try testing.expect(l.image(.fromRaw(1)) == null);
    try expect.equal(@as(usize, 0), l.shared_objects.items.len);
    // its object was released: the name can be put again
    if (name) |n| {
        shm.release(n, try shm.put(n, "gone"));
    }
    l.discardPrepared();
    // and a prepared picture that is never sent is unlinked by deinit
    _ = try l.prepare(.fromRaw(1), 8, .{ .width = .fromRaw(2), .height = .fromRaw(1) });
}

test "a medium turned off while a picture was prepared sends it in the escape code" {
    if (!shm.supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var l: Layers = .init(gpa);
    l.configureSharedMemory(true);
    defer l.deinit();
    @memcpy(try l.prepare(.fromRaw(4), 4, .{ .width = .fromRaw(1), .height = .fromRaw(1), .compress = false }), "abcd");
    const name = l.prepared.?.shared.?.object.name;
    l.configureSharedMemory(false);
    try expect.equal(@as(usize, 4), try l.transmitPrepared(&out.writer));
    try testing.expect(std.mem.find(u8, out.written(), "t=s") == null);
    try testing.expect(std.mem.find(u8, out.written(), "YWJjZA==") != null);
    try testing.expect(l.image(.fromRaw(4)).?.shm == null);
    shm.release(name, try shm.put(name, "gone"));
}

test "a replacement written where it is sent from: one in flight, a failed write asks again" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    var ids = try ImageIds.init(.fromRaw(6), .fromRaw(9), try morse.graphics.QueryImageId.fromRaw(8));
    var p: Replacement = .{};
    var sink: Writer.Discarding = .init(&.{});
    const at: Layer = .{ .image = .fromRaw(0), .rect = .{ .col = 2, .row = 1, .cols = 8, .rows = 4 } };
    @memset(try p.prepare(&f.layers, &ids, 16, .{ .width = .fromRaw(2), .height = .fromRaw(2) }), 0);
    const first = try p.sendPrepared(&f.layers, &sink.writer);
    try expect.equal(ImageId.fromRaw(6), first.id);
    try expect.failure(error.Busy, p.prepare(&f.layers, &ids, 16, .{}));
    _ = try p.declare(&f.layers, at, ms(0), .fromMilliseconds(250));
    try expect.equal(@as(?ImageId, .fromRaw(6)), p.current());
    try expect.equal(@as(u32, 1), (try f.draw()).placements);

    @memset(try p.prepare(&f.layers, &ids, 16, .{ .width = .fromRaw(2), .height = .fromRaw(2) }), 1);
    var no_room: [0]u8 = .{};
    var blocked: Writer = .fixed(&no_room);
    try expect.failure(error.WriteFailed, p.sendPrepared(&f.layers, &blocked));
    try testing.expect(p.takeDirty());
    try testing.expect(p.canSend());
    try testing.expect(f.layers.prepared == null);
    // the half-sent picture is freed at the next frame; the shown one stays
    _ = try p.declare(&f.layers, at, ms(10), .fromMilliseconds(250));
    _ = try f.draw();
    try testing.expect(f.layers.image(.fromRaw(7)) == null);
    try expect.equal(@as(?ImageId, .fromRaw(6)), p.current());
}

test "a prepared replacement waits for the one sent after it was prepared" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    var ids = try ImageIds.init(.fromRaw(6), .fromRaw(9), try morse.graphics.QueryImageId.fromRaw(8));
    var p: Replacement = .{};
    var sink: Writer.Discarding = .init(&.{});
    const at: Layer = .{ .image = .fromRaw(0), .rect = .{ .col = 2, .row = 1, .cols = 8, .rows = 4 } };
    @memset(try p.prepare(&f.layers, &ids, 16, .{ .width = .fromRaw(2), .height = .fromRaw(2) }), 0);
    const pixels: [16]u8 = @splat(1);
    const sent = try p.send(&f.layers, &sink.writer, &ids, &pixels, .{ .width = .fromRaw(2), .height = .fromRaw(2) });
    try expect.failure(error.Busy, p.sendPrepared(&f.layers, &sink.writer));
    try expect.equal(@as(?ImageId, sent.id), p.pending());
    try testing.expect(f.layers.prepared != null);
    try testing.expect(!p.takeDirty());

    // Settled, the one prepared can go.
    _ = try p.declare(&f.layers, at, ms(0), .fromMilliseconds(250));
    const last = try p.sendPrepared(&f.layers, &sink.writer);
    try testing.expect(!last.id.eql(sent.id));
    try expect.equal(@as(?ImageId, last.id), p.pending());
    try expect.equal(@as(?ImageId, sent.id), p.current());
}

test "a replacement lands over the old picture, placed before dropped before freed" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    var ids = try ImageIds.init(.fromRaw(6), .fromRaw(9), try morse.graphics.QueryImageId.fromRaw(8));
    var p: Replacement = .{};
    var sink: Writer.Discarding = .init(&.{});
    const pixels: [16]u8 = @splat(0);
    const at: Layer = .{ .image = .fromRaw(0), .rect = .{ .col = 2, .row = 1, .cols = 8, .rows = 4 } };
    const first = try p.send(&f.layers, &sink.writer, &ids, &pixels, .{ .width = .fromRaw(2), .height = .fromRaw(2), .answer = true, .now = ms(1000) });
    try expect.equal(ImageId.fromRaw(6), first.id);
    try testing.expect(!p.canSend());
    try expect.failure(error.Busy, p.send(&f.layers, &sink.writer, &ids, &pixels, .{}));
    try testing.expect(try p.declare(&f.layers, at, ms(1016), .fromMilliseconds(250)));
    try expect.equal(@as(u32, 0), (try f.draw()).placements);
    f.layers.ack(.{ .id = first.id, .message = "OK" });
    try testing.expect(!try p.declare(&f.layers, at, ms(1033), .fromMilliseconds(250)));
    try expect.equal(@as(u32, 1), (try f.draw()).placements);
    const next = try p.send(&f.layers, &sink.writer, &ids, &pixels, .{ .width = .fromRaw(2), .height = .fromRaw(2), .answer = true, .now = ms(2000) });
    try expect.equal(ImageId.fromRaw(7), next.id);
    try testing.expect(try p.declare(&f.layers, at, ms(2016), .fromMilliseconds(250)));
    try expect.equal(@as(usize, 0), (try f.draw()).bytes);
    f.layers.ack(.{ .id = next.id, .message = "OK" });
    _ = try p.declare(&f.layers, at, ms(2041), .fromMilliseconds(250));
    const swapped = try f.draw();
    try expect.equal(f.written().len, swapped.bytes);
    const placed = std.mem.find(u8, f.written(), "a=p,q=2,i=7,p=1").?;
    const dropped = std.mem.find(u8, f.written(), "a=d,q=2,d=i,i=6,p=1").?;
    const freed = std.mem.find(u8, f.written(), "a=d,q=2,d=I,i=6").?;
    try testing.expect(placed < dropped and dropped < freed);
    try testing.expect(f.layers.image(.fromRaw(6)) == null);
    _ = try p.declare(&f.layers, at, ms(2100), .fromMilliseconds(250));
    try expect.equal(@as(usize, 0), (try f.draw()).bytes);
    // Rotation skips the probe, even when it is not held by Layers.
    try expect.equal(ImageId.fromRaw(9), (try p.send(&f.layers, &sink.writer, &ids, &pixels, .{})).id);
}

test "replacement grace, refusals and failed output leave another picture due" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    var ids = try ImageIds.init(.fromRaw(1), .fromRaw(5), try morse.graphics.QueryImageId.fromRaw(1));
    var p: Replacement = .{};
    var sink: Writer.Discarding = .init(&.{});
    const at: Layer = .{ .image = .fromRaw(0), .rect = .{ .cols = 2, .rows = 2 } };
    const pixels: [16]u8 = @splat(0);
    _ = try p.send(&f.layers, &sink.writer, &ids, &pixels, .{ .answer = true, .now = ms(1000) });
    try testing.expect(try p.declare(&f.layers, at, ms(1249), .fromMilliseconds(250)));
    try testing.expect(!try p.declare(&f.layers, at, ms(1250), .fromMilliseconds(250)));
    _ = try f.draw();
    try expect.equal(@as(u32, 1), f.layers.fallbacks);
    const next = try p.send(&f.layers, &sink.writer, &ids, &pixels, .{ .answer = true, .now = ms(2000) });
    f.layers.ack(.{ .id = next.id, .message = "EBADPNG:bad" });
    _ = try p.declare(&f.layers, at, ms(2001), .fromMilliseconds(250));
    try testing.expect(p.takeDirty());
    try testing.expect(!p.takeDirty());
    try expect.equal(@as(?ImageId, .fromRaw(2)), p.current());
    _ = try f.draw();
    try testing.expect(f.layers.image(next.id) == null);
    const retry = try p.send(&f.layers, &sink.writer, &ids, &pixels, .{ .answer = true, .now = ms(3000) });
    f.layers.ack(.{ .id = retry.id, .message = "OK" });
    _ = try p.declare(&f.layers, at, ms(3001), .fromMilliseconds(250));
    var no_room: [0]u8 = .{};
    var blocked: Writer = .fixed(&no_room);
    try expect.failure(error.WriteFailed, f.renderer.draw(&blocked, &f.screen, &f.layers));
    try testing.expect(f.layers.image(.fromRaw(2)) != null);
    _ = try f.draw();
    try testing.expect(f.layers.image(.fromRaw(2)) == null);
    try testing.expect(std.mem.find(u8, f.written(), "a=p,q=2,i=4") != null);
    // A free itself can fail too; retirement and the image survive.
    try p.retire(&f.layers);
    _ = try f.layers.emit(&sink.writer, f.renderer.caps);
    try expect.failure(error.WriteFailed, f.layers.commitFrame(&blocked, f.renderer.caps));
    try testing.expect(f.layers.image(.fromRaw(4)) != null);
    _ = try f.layers.commitFrame(&sink.writer, f.renderer.caps);
    try testing.expect(f.layers.image(.fromRaw(4)) == null);
}

test "image ids stay within their range and refuse exhaustion" {
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    try expect.failure(error.InvalidIdRange, ImageIds.init(.fromRaw(0), .fromRaw(3), try morse.graphics.QueryImageId.fromRaw(1)));
    try expect.failure(error.InvalidIdRange, ImageIds.init(.fromRaw(3), .fromRaw(2), try morse.graphics.QueryImageId.fromRaw(1)));
    var ids = try ImageIds.init(.fromRaw(std.math.maxInt(u32) - 1), .fromRaw(std.math.maxInt(u32)), try morse.graphics.QueryImageId.fromRaw(1));
    const id = try ids.acquire(&l);
    try layer_access.record(&l, .{ .id = id });
    const next = try ids.acquire(&l);
    try layer_access.record(&l, .{ .id = next });
    try testing.expect(id != next);
    try expect.failure(error.NoImageId, ids.acquire(&l));
}

test "a retired first picture is freed even when the frame has no text or placements" {
    var f: Fixture = try .init(testing.allocator, 20, 6);
    defer f.deinit();
    var ids = try ImageIds.init(.fromRaw(2), .fromRaw(5), try morse.graphics.QueryImageId.fromRaw(1));
    var p: Replacement = .{};
    var sink: Writer.Discarding = .init(&.{});
    const sent = try p.send(&f.layers, &sink.writer, &ids, "pixels", .{ .answer = true });
    f.layers.ack(.{ .id = sent.id, .message = "EBADPNG:bad" });
    _ = try p.declare(&f.layers, .{ .image = .fromRaw(0), .rect = .{ .cols = 2, .rows = 2 } }, ms(0), .fromMilliseconds(250));
    try testing.expect(p.takeDirty());
    try expect.equal(@as(usize, 0), f.layers.count());
    try expect.equal(@as(usize, 0), f.layers.declared.items.len);
    try testing.expect(!f.screen.damage.any());
    const drawn = try f.draw();
    try testing.expect(f.layers.image(sent.id) == null);
    try expect.equal(@as(u32, 1), drawn.placements);
    try testing.expectEqualStrings("\x1b_Ga=d,q=2,d=I,i=2\x1b\\", f.written());
    try expect.equal(f.written().len, drawn.bytes);
    try expect.equal(@as(usize, 0), (try f.draw()).bytes);
}

test "shared memory reserves ownership before creating a name" {
    if (!shm.supported) return error.SkipZigTest;
    var fail = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var l: Layers = .init(fail.allocator());
    l.configureSharedMemory(true);
    defer l.deinit();
    const before = shm.nextSequence();
    var buf: [256]u8 = undefined;
    var out: Writer = .fixed(&buf);
    try expect.failure(error.OutOfMemory, l.transmit(&out, .fromRaw(1), &.{ 1, 2, 3, 4 }, .{ .compress = false }));
    try expect.equal(before, shm.nextSequence());
    try expect.equal(@as(usize, 0), l.own_images.items.len);
    try expect.equal(@as(usize, 0), out.buffered().len);
}

test "shared memory validates the protocol size before any ownership or output" {
    try expect.equal(std.math.maxInt(u32), try layer_access.sharedSize(std.math.maxInt(u32)));
    if (@bitSizeOf(usize) <= 32 or !shm.supported) return error.SkipZigTest;
    const oversized: usize = @as(usize, std.math.maxInt(u32)) + 1;
    try expect.failure(error.PayloadTooLarge, layer_access.sharedSize(oversized));
    var fail = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var l: Layers = .init(fail.allocator());
    l.configureSharedMemory(true);
    defer l.deinit();
    const before = shm.nextSequence();
    var out: Writer = .fixed(&.{});
    // Only the length may be inspected: there are no pixels behind this
    // pointer, and validation must precede any attempt to read or copy it.
    const pixels = @as([*]const u8, @ptrFromInt(1))[0..oversized];
    try expect.failure(error.PayloadTooLarge, l.transmit(&out, .fromRaw(1), pixels, .{ .compress = false }));
    try expect.equal(before, shm.nextSequence());
    try expect.equal(@as(usize, 0), l.own_images.capacity);
}

test "shared memory keeps its cleanup owner when configuration is cleared" {
    if (!shm.supported) return error.SkipZigTest;
    var l: Layers = .init(testing.allocator);
    l.configureSharedMemory(true);
    var sink: Writer.Discarding = .init(&.{});
    _ = try l.transmit(&sink.writer, .fromRaw(19), "data", .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    const name = l.image(.fromRaw(19)).?.shm.?;
    l.configureSharedMemory(false);
    l.deinit();
    // Cleanup must have removed the object, regardless of current policy.
    shm.release(name, try shm.put(name, "data"));
}

test "shared memory names belong to the process rather than each Layers" {
    if (!shm.supported) return error.SkipZigTest;
    var a: Layers = .init(testing.allocator);
    a.configureSharedMemory(true);
    defer a.deinit();
    var b: Layers = .init(testing.allocator);
    b.configureSharedMemory(true);
    defer b.deinit();
    var sink: Writer.Discarding = .init(&.{});
    _ = try a.transmit(&sink.writer, .fromRaw(1), "data", .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    _ = try b.transmit(&sink.writer, .fromRaw(1), "data", .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    const first = a.image(.fromRaw(1)).?.shm.?;
    try testing.expect(b.image(.fromRaw(1)).?.shm != null);
    const second = b.image(.fromRaw(1)).?.shm.?;
    try testing.expect(!std.mem.eql(u8, first.slice(), second.slice()));
    try expect.equal(Image.State.loading, b.image(.fromRaw(1)).?.state());
}

test "shared memory reconfiguration cannot lose owners or accept an old policy reply" {
    if (!shm.supported) return error.SkipZigTest;
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    l.configureSharedMemory(true);
    var sink: Writer.Discarding = .init(&.{});
    _ = try l.transmit(&sink.writer, .fromRaw(1), "old!", .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    const first = l.image(.fromRaw(1)).?.shm.?;
    l.configureSharedMemory(false);
    l.configureSharedMemory(true);
    const generation = l.shared_memory.?.generation;
    _ = try l.transmit(&sink.writer, .fromRaw(2), "new!", .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    const second = l.image(.fromRaw(2)).?.shm.?;
    l.ack(.{ .id = .fromRaw(1), .message = "EBADF:old configuration" });
    try testing.expect(l.shared_memory.?.state == .trying);
    shm.release(first, try shm.put(first, "gone"));
    l.ack(.{ .id = .fromRaw(2), .message = "OK" });
    try testing.expect(l.shared_memory.?.state == .yes);
    l.configureSharedMemory(true);
    try expect.equal(generation, l.shared_memory.?.generation);
    try testing.expect(l.shared_memory.?.state == .yes);
    shm.release(second, try shm.put(second, "gone"));
}

test "shared memory keeps ownership through every allocation and partial output failure" {
    if (!shm.supported) return error.SkipZigTest;
    var no_resize: NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn run(gpa: Allocator) !void {
            var l: Layers = .init(gpa);
            l.configureSharedMemory(true);
            var owned = true;
            defer if (owned) l.deinit();
            var out: Writer = .fixed(&.{});
            if (l.transmit(&out, .fromRaw(7), "data", .{ .width = .fromRaw(1), .height = .fromRaw(1) })) |_| return error.TestUnexpectedResult else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.WriteFailed => {},
                else => return err,
            }
            const name = l.image(.fromRaw(7)).?.shm.?;
            try expect.equal(@as(usize, 1), l.shared_objects.items.len);
            try testing.expect(l.image(.fromRaw(7)).?.state() == .failed);
            try testing.expect(!l.ready(.fromRaw(7), ms(1000), .fromMilliseconds(10)));
            l.configureSharedMemory(false);
            l.deinit();
            owned = false;
            shm.release(name, try shm.put(name, "gone"));
        }
    }.run, .{});
}

test "direct transmission silence cannot make an unread shared picture ready" {
    if (!shm.supported) return error.SkipZigTest;
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    var sink: Writer.Discarding = .init(&.{});
    _ = try l.transmit(&sink.writer, .fromRaw(1), "png", .{ .format = .png, .answer = true });
    try testing.expect(l.ready(.fromRaw(1), ms(10), .fromMilliseconds(10)));
    try expect.equal(@as(?bool, false), l.answers);
    l.configureSharedMemory(true);
    _ = try l.transmit(&sink.writer, .fromRaw(2), "data", .{ .width = .fromRaw(1), .height = .fromRaw(1), .now = ms(10) });
    const name = l.image(.fromRaw(2)).?.shm.?;
    try testing.expect(!l.ready(.fromRaw(2), ms(10), .fromMilliseconds(10)));
    try testing.expect(!l.ready(.fromRaw(2), ms(20), .fromMilliseconds(10)));
    try expect.equal(Image.State.failed, l.image(.fromRaw(2)).?.state());
    try testing.expect(l.image(.fromRaw(2)).?.shm == null);
    shm.release(name, try shm.put(name, "gone"));
}

test "a picture placement spells the one-based u16 coordinate edge without overflow" {
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    const edge = std.math.maxInt(u16);
    try l.declare(.{ .image = .fromRaw(7), .rect = .{ .col = edge, .row = edge, .cols = 1, .rows = 1 } });
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try expect.equal(@as(usize, 1), try l.emit(&out.writer, .{ .kitty_graphics = true }));
    try testing.expect(std.mem.startsWith(u8, out.written(), "\x1b[65536;65536H"));
}

test "picture grace time spans the signed clock range" {
    var layers: Layers = .init(testing.allocator);
    defer layers.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try layers.transmit(&out.writer, .fromRaw(1), &.{ 1, 2, 3, 4 }, .{ .width = .fromRaw(1), .height = .fromRaw(1), .answer = true, .now = ms(std.math.minInt(i64)) });
    try testing.expect(layers.ready(.fromRaw(1), ms(std.math.maxInt(i64)), .fromMilliseconds(50)));
    layers.answers = null;
    _ = try layers.transmit(&out.writer, .fromRaw(2), &.{ 1, 2, 3, 4 }, .{ .width = .fromRaw(1), .height = .fromRaw(1), .answer = true, .now = ms(std.math.maxInt(i64)) });
    try testing.expect(!layers.ready(.fromRaw(2), ms(std.math.minInt(i64)), .fromMilliseconds(50)));
}

test "managed layers keep one allocator through pictures placements and retirement" {
    var no_resize: NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn run(gpa: Allocator) !void {
            var layers = Layers.init(gpa);
            defer layers.deinit();
            var out: Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            var ids = try ImageIds.init(.fromRaw(1), .fromRaw(4), try morse.graphics.QueryImageId.fromRaw(9));
            var replacement: Replacement = .{};
            const sent = try replacement.send(&layers, &out.writer, &ids, "rgba", .{ .width = .fromRaw(1), .height = .fromRaw(1) });
            try expect.equal(@as(usize, 1), layers.images().len);
            _ = try replacement.declare(&layers, .{ .image = sent.id, .rect = .{ .cols = 1, .rows = 1 } }, ms(0), .fromMilliseconds(1));
            try expect.equal(@as(usize, 1), layers.declarations().len);
            _ = try layers.commitFrame(&out.writer, .{ .kitty_graphics = true });
            try replacement.retire(&layers);
            _ = try layers.commitFrame(&out.writer, .{ .kitty_graphics = true });
            try expect.equal(@as(usize, 0), layers.images().len);
        }
    }.run, .{});
}

test "a replacement settles without declaring or hiding placements" {
    const Check = struct {
        fn run(gpa: Allocator) !void {
            var layers = Layers.init(gpa);
            defer layers.deinit();
            var ids = try ImageIds.init(.fromRaw(2), .fromRaw(8), try morse.graphics.QueryImageId.fromRaw(1));
            var p: Replacement = .{};
            var sink = Writer.Discarding.init(&.{});
            const first = try p.send(&layers, &sink.writer, &ids, "rgba", .{ .answer = true, .now = ms(100) });
            try testing.expect(try p.settle(&layers, ms(109), .fromMilliseconds(10)));
            try testing.expect(!try p.settle(&layers, ms(110), .fromMilliseconds(10)));
            try expect.equal(first.id, p.current().?);
            const at: Layer = .{ .image = first.id, .rect = .{ .cols = 1, .rows = 1 } };
            try layers.declare(at);
            const next = try p.send(&layers, &sink.writer, &ids, "rgba", .{ .answer = true });
            layers.ack(.{ .id = next.id, .message = "refused" });
            try testing.expect(!try p.settle(&layers, ms(0), .fromMilliseconds(10)));
            try testing.expect(p.takeDirty());
            try expect.equal(first.id, p.current().?);
            try expect.equalDeep(at, layers.declarations()[0]);
            const last = try p.send(&layers, &sink.writer, &ids, "rgba", .{ .answer = true });
            layers.ack(.{ .id = last.id, .message = "OK" });
            try testing.expect(!try p.settle(&layers, ms(0), .fromMilliseconds(10)));
            try expect.equal(last.id, p.current().?);
            try expect.equalDeep(at, layers.declarations()[0]);
            layers.ack(.{ .id = last.id, .message = "refused" });
            try testing.expect(!try p.settle(&layers, ms(0), .fromMilliseconds(10)));
            try expect.equal(null, p.current());
            try testing.expect(p.takeDirty());
        }
    };
    var no_resize: NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{});
}

test "a late graphics answer cannot revive a failed transmission" {
    var l = Layers.init(testing.allocator);
    defer l.deinit();
    var blocked: Writer = .fixed(&.{});
    try expect.failure(error.WriteFailed, l.transmit(&blocked, .fromRaw(7), "pixels", .{ .compress = false, .answer = true }));
    l.ack(.{ .id = .fromRaw(7), .message = "OK" });
    try expect.equal(Image.State.failed, l.image(.fromRaw(7)).?.state());
    try testing.expect(!l.ready(.fromRaw(7), ms(1000), .fromMilliseconds(10)));
    var sink: Writer.Discarding = .init(&.{});
    _ = try l.transmit(&sink.writer, .fromRaw(7), "pixels", .{ .compress = false, .answer = true });
    try expect.equal(Image.State.loading, l.image(.fromRaw(7)).?.state());
    l.ack(.{ .id = .fromRaw(7), .message = "OK" });
    try testing.expect(l.ready(.fromRaw(7), ms(1000), .fromMilliseconds(10)));
    // A terminal refusal also requires a new transmission before readiness.
    l.ack(.{ .id = .fromRaw(7), .message = "EBADPNG:bad data" });
    l.ack(.{ .id = .fromRaw(7), .message = "OK" });
    try expect.equal(Image.State.failed, l.image(.fromRaw(7)).?.state());
    try l.deleteImage(&sink.writer, .fromRaw(7));
    try testing.expect(l.image(.fromRaw(7)) == null);
}

test "a picture that finds no memory leaves nothing of itself in it" {
    var pixels: [12_000]u8 = undefined;
    for (&pixels, 0..) |*byte, i| byte.* = @truncate(i);
    const how: Transmit = .{ .width = .fromRaw(60), .height = .fromRaw(50), .compress = false };
    // The first allocation is for what was there before.
    var fail_index: usize = 1;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        var out: Writer.Allocating = .init(failing.allocator());
        defer out.deinit();
        var l: Layers = .init(testing.allocator);
        defer l.deinit();
        try out.writer.writeAll("before");
        if (l.transmit(&out.writer, .fromRaw(7), &pixels, how)) |_| break else |err| try testing.expect(err == error.WriteFailed);
        try testing.expectEqualStrings("before", out.written());
        try expect.equal(Image.State.failed, l.image(.fromRaw(7)).?.state());

        // Nor does freeing it, which can be asked for again.
        failing.fail_index = std.math.maxInt(usize);
        try out.writer.splatByteAll(' ', out.writer.buffer.len - out.writer.end);
        const held = out.written().len;
        failing.fail_index = failing.alloc_index;
        try expect.failure(error.WriteFailed, l.deleteImage(&out.writer, .fromRaw(7)));
        try expect.equal(held, out.written().len);
        failing.fail_index = std.math.maxInt(usize);
        try l.deleteImage(&out.writer, .fromRaw(7));
        try testing.expectEqualStrings("\x1b_Ga=d,q=2,d=I,i=7\x1b\\", out.written()[held..]);
    }
    try testing.expect(fail_index > 2);
}

test "a picture on screen whose replacement is not sent is deleted by name, or placed again" {
    for ([_]bool{ true, false }) |in_memory| for ([_]bool{ false, true }) |declared| {
        var f: Fixture = try .init(testing.allocator, 20, 6);
        defer f.deinit();
        var sink: Writer.Discarding = .init(&.{});
        const at: Layer = .{ .image = .fromRaw(7), .rect = .{ .cols = 2, .rows = 2 } };
        _ = try f.layers.transmit(&sink.writer, .fromRaw(7), "pixels", .{});
        try f.layers.declare(at);
        try expect.equal(@as(u32, 1), (try f.draw()).placements);

        // One writer collects in memory and finds none, the other fails.
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
        var memory: Writer.Allocating = .init(failing.allocator());
        defer memory.deinit();
        var blocked: Writer = .failing;
        const w = if (in_memory) &memory.writer else &blocked;
        try expect.failure(error.WriteFailed, f.layers.transmit(w, .fromRaw(7), "pixels", .{}));
        try expect.equal(Image.State.failed, f.layers.image(.fromRaw(7)).?.state());

        if (declared) try f.layers.declare(at);
        try expect.equal(@as(u32, 1), (try f.draw()).placements);
        try expect.equal(@as(usize, @intFromBool(!declared)), std.mem.count(u8, f.written(), "a=d"));
        try expect.equal(@as(usize, @intFromBool(declared)), std.mem.count(u8, f.written(), "a=p"));
        try expect.equal(@as(usize, @intFromBool(declared)), f.layers.count());
        // And that settles it.
        if (declared) try f.layers.declare(at);
        try expect.equal(@as(usize, 0), (try f.draw()).bytes);
    };
}

test "a frame that finds no memory leaves nothing of itself in it, and the next has all of it" {
    var fail_index: usize = 1;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        var out: Writer.Allocating = .init(failing.allocator());
        defer out.deinit();
        try out.writer.writeAll("before");
        var f: Fixture = try .init(testing.allocator, 80, 6);
        defer f.deinit();
        f.renderer.caps.truecolor = true;
        var sink: Writer.Discarding = .init(&.{});
        _ = try f.layers.transmit(&sink.writer, .fromRaw(7), "pixels", .{});
        // A colour a cell is more than the renderer's own buffer holds.
        for (0..6) |row| for (0..80) |col| {
            try f.screen.write(@intCast(col), @intCast(row), "x", .{ .fg = .rgb(@intCast(col), @intCast(row), 9) }, .none);
        };
        const at: Layer = .{ .image = .fromRaw(7), .rect = .{ .cols = 2, .rows = 2 } };
        try f.layers.declare(at);
        if (f.renderer.draw(&out.writer, &f.screen, &f.layers)) |_| break else |err| try testing.expect(err == error.WriteFailed);
        try testing.expectEqualStrings("before", out.written());
        const drawn = try f.draw();
        try expect.equal(@as(u32, 1), drawn.placements);
        try expect.equal(@as(u32, 80 * 6), drawn.cells);
    }
    try testing.expect(fail_index > 2);
}

test "a command cut on its way to the terminal is ended by the next one" {
    const end = "\x1b\\";
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    var sent: [20]u8 = undefined;
    var blocked: Writer = .fixed(&sent);
    try expect.failure(error.WriteFailed, l.transmit(&blocked, .fromRaw(7), "pixels", .{ .compress = false }));
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try l.transmit(&out.writer, .fromRaw(7), "pixels", .{ .compress = false });
    try testing.expect(std.mem.startsWith(u8, out.written(), end ++ "\x1b_G"));
    // Once.
    out.clearRetainingCapacity();
    try l.deleteImage(&out.writer, .fromRaw(7));
    try testing.expect(std.mem.startsWith(u8, out.written(), "\x1b_G"));

    // Or by the next frame, which has the link's end with it.
    var f: Fixture = try .init(testing.allocator, 4, 1);
    defer f.deinit();
    blocked = .fixed(&sent);
    try expect.failure(error.WriteFailed, f.layers.transmit(&blocked, .fromRaw(7), "pixels", .{ .compress = false }));
    try f.screen.write(0, 0, "x", .{}, .none);
    const drawn = try f.draw();
    try testing.expectEqualStrings(end ++ "\x1b]8;;\x1b\\x", f.written());
    try expect.equal(f.written().len, drawn.bytes);
}

test "failed direct transmission stays refused through grace and can be retried" {
    for ([_]bool{ false, true }) |answer| {
        for ([_]usize{ 0, 12 }) |prefix| {
            var layers: Layers = .init(testing.allocator);
            defer layers.deinit();
            var bytes: [12]u8 = undefined;
            var blocked: Writer = .fixed(bytes[0..prefix]);
            try expect.failure(error.WriteFailed, layers.transmit(&blocked, .fromRaw(42), "rgba", .{ .answer = answer, .compress = false }));
            try testing.expect(layers.image(.fromRaw(42)) != null);
            try testing.expect(!layers.ready(.fromRaw(42), ms(1000), .fromMilliseconds(10)));
            try testing.expect(layers.image(.fromRaw(42)).?.state() == .failed);
            var sink: Writer.Discarding = .init(&.{});
            _ = try layers.transmit(&sink.writer, .fromRaw(42), "rgba", .{ .compress = false });
            try testing.expect(layers.ready(.fromRaw(42), ms(1000), .fromMilliseconds(10)));
        }
    }
}

const inline_palette = [_]morse.Rgb{ .{ .r = 0, .g = 0, .b = 0 }, .{ .r = 255, .g = 0, .b = 0 } };
const inline_pixels = [_]u8{ 1, 1, 1, 1 };

fn inlineFixture(protocol: Caps.Pictures) !Fixture {
    var f = try Fixture.init(testing.allocator, 8, 4);
    f.renderer.caps.picture_protocol = protocol;
    f.layers.configureSize(.{ .cells = .{ .cols = 8, .rows = 4 }, .cell = .{ .width = 1, .height = 1 } });
    if (protocol == .sixel) try f.layers.storeSixel(.fromRaw(7), .{ .width = 2, .height = 2, .pixels = .{ .indexed = &inline_pixels }, .palette = &inline_palette }) else try f.layers.storeIterm(.fromRaw(7), "PNG", 0);
    return f;
}

test "inline pictures redraw after text damage, moves, removals and repaint, but an identical frame writes nothing" {
    inline for (.{ Caps.Pictures.sixel, Caps.Pictures.iterm }) |protocol| {
        var f = try inlineFixture(protocol);
        defer f.deinit();
        var picture: Layer = .{ .image = .fromRaw(7), .rect = .{ .col = 1, .row = 0, .cols = 2, .rows = 2 } };
        try f.layers.declare(picture);
        try expect.equal(@as(u32, 1), (try f.draw()).placements);
        const marker = if (protocol == .sixel) "\x1bP0;1;0q" else "\x1b]1337;File=";
        try testing.expect(std.mem.find(u8, f.written(), marker) != null);
        try f.layers.declare(picture);
        try expect.equal(@as(usize, 0), (try f.draw()).bytes);
        _ = try f.screen.write(0, 0, "x", .{}, .none);
        try f.layers.declare(picture);
        try expect.equal(@as(u32, 1), (try f.draw()).placements);
        picture.rect.col = 3;
        try f.layers.declare(picture);
        try expect.equal(@as(u32, 1), (try f.draw()).placements);
        try testing.expect(std.mem.find(u8, f.written(), "\x1b[1;4H") != null);
        try testing.expect((try f.draw()).bytes > 0);
        try testing.expect(std.mem.find(u8, f.written(), marker) == null);
        try expect.equal(@as(usize, 0), f.layers.count());
        try f.layers.declare(picture);
        _ = try f.draw();
        f.renderer.repaint();
        try f.layers.declare(picture);
        try expect.equal(@as(u32, 1), (try f.draw()).placements);
        try f.layers.retire(.fromRaw(7));
        _ = try f.draw();
        try expect.equal(@as(usize, 0), f.layers.images().len);
        try testing.expect(std.mem.find(u8, f.written(), "\x1b_G") == null);
    }
}

test "inline pictures declared in another order are painted in it" {
    inline for (.{ Caps.Pictures.sixel, Caps.Pictures.iterm }) |protocol| {
        var f = try inlineFixture(protocol);
        defer f.deinit();
        if (protocol == .sixel) {
            try f.layers.storeSixel(.fromRaw(8), .{ .width = 1, .height = 1, .pixels = .{ .indexed = &.{1} }, .palette = &inline_palette });
        } else {
            try f.layers.storeIterm(.fromRaw(8), "another", 0);
        }
        const one: Layer = .{ .image = .fromRaw(7), .rect = .{ .cols = 2, .rows = 2 } };
        const two: Layer = .{ .image = .fromRaw(8), .rect = .{ .cols = 2, .rows = 2 } };
        // How each picture begins on the wire.
        const first: []const u8 = if (protocol == .sixel) "q\"1;1;2;2" else ":UE5H";
        const second: []const u8 = if (protocol == .sixel) "q\"1;1;1;1" else ":YW5vdGhlcg==";

        try f.layers.declare(one);
        try f.layers.declare(two);
        try expect.equal(@as(u32, 2), (try f.draw()).placements);
        try testing.expect(std.mem.find(u8, f.written(), first).? < std.mem.find(u8, f.written(), second).?);

        try f.layers.declare(two);
        try f.layers.declare(one);
        try expect.equal(@as(u32, 2), (try f.draw()).placements);
        try testing.expect(std.mem.find(u8, f.written(), second).? < std.mem.find(u8, f.written(), first).?);

        // An order that says the same as the one shown changes nothing,
        // whichever is declared first.
        try f.layers.declare(two);
        try f.layers.declare(one);
        try expect.equal(@as(usize, 0), (try f.draw()).bytes);
        var under = two;
        under.order.z = -1;
        try f.layers.declare(one);
        try f.layers.declare(under);
        _ = try f.draw();
        try f.layers.declare(under);
        try f.layers.declare(one);
        try expect.equal(@as(usize, 0), (try f.draw()).bytes);
    }
}

test "a frame cleared and drawn the same sends no inline picture, and one changed cell sends it" {
    inline for (.{ Caps.Pictures.sixel, Caps.Pictures.iterm }) |protocol| {
        var f = try inlineFixture(protocol);
        defer f.deinit();
        const picture: Layer = .{ .image = .fromRaw(7), .rect = .{ .col = 1, .row = 0, .cols = 2, .rows = 2 } };
        for (0..3) |frame| {
            f.screen.window().clear();
            try f.screen.write(5, 1, "a", .{ .bold = true }, .none);
            try f.screen.write(0, 3, "\u{4e2d}", .{}, .none);
            try f.layers.declare(picture);
            const stats = try f.draw();
            try expect.equal(@as(u32, if (frame == 0) 1 else 0), stats.placements);
            if (frame != 0) try expect.equal(@as(usize, 0), stats.bytes);
            try testing.expect(!f.screen.damage.any());
        }
        f.screen.window().clear();
        try f.screen.write(5, 1, "b", .{ .bold = true }, .none);
        try f.screen.write(0, 3, "\u{4e2d}", .{}, .none);
        try f.layers.declare(picture);
        try expect.equal(@as(u32, 1), (try f.draw()).placements);
    }
}

test "a frame with an inline picture reads back as the screen it drew" {
    inline for (.{ Caps.Pictures.sixel, Caps.Pictures.iterm }) |protocol| {
        var f = try inlineFixture(protocol);
        defer f.deinit();
        var t: term.Term = try .init(testing.allocator, f.screen.dimensions());
        defer t.deinit();
        t.setMeasure(.unicode);
        f.renderer.shown = null;
        const picture: Layer = .{ .image = .fromRaw(7), .rect = .{ .col = 1, .row = 0, .cols = 2, .rows = 2 } };
        try f.screen.write(0, 1, "a", .{ .bold = true }, .none);
        try f.screen.write(5, 1, "b", .{}, .none);
        for (0..2) |_| {
            try f.layers.declare(picture);
            try expect.equal(@as(u32, 1), (try f.draw()).placements);
            try t.feed(f.written());
            try term.expectScreensEqual(&f.screen, t.screen());
            try f.screen.write(0, 0, "c", .{}, .none);
        }
    }
}

test "inline pictures golden bytes use morse's single writers with clipped cells and pixels" {
    var f = try inlineFixture(.sixel);
    defer f.deinit();
    try f.layers.declare(.{ .image = .fromRaw(7), .rect = .{ .col = 7, .row = 2, .cols = 2, .rows = 2 } });
    f.out.clearRetainingCapacity();
    try expect.equal(@as(usize, 1), try f.layers.emit(&f.out.writer, f.renderer.caps));
    try testing.expectEqualStrings("\x1b[3;8H\x1bP0;1;0q\"1;1;1;1#0;2;0;0;0#1;2;100;0;0#1@\x1b\\", f.written());
    _ = try f.layers.commitFrame(&f.out.writer, f.renderer.caps);
    try f.layers.storeIterm(.fromRaw(7), "PNG", 0);
    f.renderer.caps.picture_protocol = .iterm;
    try f.layers.declare(.{ .image = .fromRaw(7), .rect = .{ .col = 7, .row = 2, .cols = 2, .rows = 2 } });
    f.out.clearRetainingCapacity();
    _ = try f.layers.emit(&f.out.writer, f.renderer.caps);
    try testing.expectEqualStrings("\x1b[3;8H\x1b]1337;File=size=3;width=1;height=2;preserveAspectRatio=0;inline=1;doNotMoveCursor=1:UE5H\x1b\\", f.written());
    try f.layers.storeIterm(.fromRaw(7), "PNGmore", 3);
    f.out.clearRetainingCapacity();
    _ = try f.layers.emit(&f.out.writer, f.renderer.caps);
    try testing.expectEqualStrings("\x1b[3;8H\x1b]1337;MultipartFile=size=7;width=1;height=2;preserveAspectRatio=0;inline=1;doNotMoveCursor=1\x1b\\\x1b]1337;FilePart=UE5H\x1b\\\x1b]1337;FilePart=bW9y\x1b\\\x1b]1337;FilePart=ZQ==\x1b\\\x1b]1337;FileEnd\x1b\\", f.written());
}

test "clearing inline pictures blanks their cells, erased where the terminal has ECH" {
    for ([_]struct { ech: bool, bytes: []const u8 }{
        .{ .ech = true, .bytes = "\x1b[0m\x1b[1;2H\x1b[2X\x1b[2;2H\x1b[2X" },
        .{ .ech = false, .bytes = "\x1b[0m\x1b[1;2H  \x1b[2;2H  " },
    }) |case| {
        var f = try inlineFixture(.sixel);
        defer f.deinit();
        f.renderer.caps.ech = case.ech;
        try f.layers.declare(.{ .image = .fromRaw(7), .rect = .{ .col = 1, .row = 0, .cols = 2, .rows = 2 } });
        _ = try f.draw();
        f.out.clearRetainingCapacity();
        try f.layers.clear(&f.out.writer, f.renderer.caps);
        try testing.expectEqualStrings(case.bytes, f.written());
    }
}

test "clearing goes by the protocol the pictures were placed with, whatever the capabilities say since" {
    const layer: Layer = .{ .image = .fromRaw(7), .placement = .fromRaw(3), .rect = .{ .col = 1, .row = 0, .cols = 2, .rows = 2 } };
    // Placed by id, they are deleted by id.
    for ([_]Caps.Pictures{ .cells, .sixel, .iterm }) |since| {
        var f: Fixture = try .init(testing.allocator, 8, 4);
        defer f.deinit();
        try f.layers.declare(layer);
        _ = try f.draw();
        var caps = f.renderer.capabilities();
        caps.picture_protocol = since;
        try f.renderer.setCaps(&f.out.writer, caps);
        f.out.clearRetainingCapacity();
        try f.layers.clear(&f.out.writer, f.renderer.capabilities());
        try expect.equal(@as(usize, 1), std.mem.count(u8, f.written(), "a=d"));
        try testing.expect(std.mem.find(u8, f.written(), "i=7") != null);
        try testing.expect(std.mem.find(u8, f.written(), "p=3") != null);
        try expect.equal(@as(usize, 0), f.layers.count());
        // Deleted once.
        _ = try f.draw();
        try testing.expect(std.mem.find(u8, f.written(), "a=d") == null);
    }
    // Painted into cells, they are erased from them.
    for ([_]Caps.Pictures{ .cells, .kitty }) |since| {
        var f = try inlineFixture(.sixel);
        defer f.deinit();
        try f.layers.declare(layer);
        _ = try f.draw();
        var caps = f.renderer.capabilities();
        caps.picture_protocol = since;
        caps.ech = true;
        try f.renderer.setCaps(&f.out.writer, caps);
        f.out.clearRetainingCapacity();
        try f.layers.clear(&f.out.writer, f.renderer.capabilities());
        try testing.expectEqualStrings("\x1b[0m\x1b[1;2H\x1b[2X\x1b[2;2H\x1b[2X", f.written());
    }
}

test "inline pictures reject malformed pixels before replacing a usable image" {
    var f = try inlineFixture(.sixel);
    defer f.deinit();
    try expect.failure(error.InvalidImage, f.layers.storeSixel(.fromRaw(7), .{ .width = 3, .height = 2, .pixels = .{ .indexed = &inline_pixels }, .palette = &inline_palette }));
    try expect.failure(error.InvalidImage, f.layers.storeSixel(.fromRaw(7), .{ .width = 1, .height = 1, .pixels = .{ .indexed = &.{2} }, .palette = &inline_palette }));
    try expect.equal(Pixels.fromRaw(2), f.layers.image(.fromRaw(7)).?.width);
}

test "inline pictures recover after a refused frame and restore the screen cursor" {
    inline for (.{ Caps.Pictures.sixel, Caps.Pictures.iterm }) |protocol| {
        var f = try inlineFixture(protocol);
        defer f.deinit();
        const picture: Layer = .{ .image = .fromRaw(7), .rect = .{ .col = 1, .row = 0, .cols = 2, .rows = 2 } };
        try f.layers.declare(picture);
        var blocked: Writer = .failing;
        try expect.failure(error.WriteFailed, f.renderer.draw(&blocked, &f.screen, &f.layers));
        try expect.equal(@as(usize, 0), f.layers.count());
        try expect.equal(@as(u32, 1), (try f.draw()).placements);
        try f.layers.declare(picture);
        try expect.equal(@as(usize, 0), (try f.draw()).bytes);
        var caps = f.renderer.capabilities();
        caps.picture_protocol = .cells;
        try f.renderer.setCaps(&f.out.writer, caps);
        try f.layers.declare(picture);
        try testing.expect((try f.draw()).bytes > 0);
        try expect.equal(@as(usize, 0), f.layers.count());
    }
}

test "inline pictures use source cropping, probe geometry and palette limits" {
    var f = try inlineFixture(.sixel);
    defer f.deinit();
    f.renderer.caps.sixel_max_width = 1;
    f.renderer.caps.sixel_max_height = 1;
    f.renderer.caps.sixel_registers = 1;
    try f.layers.declare(.{ .image = .fromRaw(7), .rect = .{ .col = 0, .row = 0, .cols = 4, .rows = 2 }, .source = .{ .x = .fromRaw(1), .y = .fromRaw(1), .width = .fromRaw(1), .height = .fromRaw(1) } });
    _ = try f.draw();
    try testing.expect(std.mem.find(u8, f.written(), "q\"1;1;1;1#0;2;0;0;0#0@") != null);
    f.layers.configureSize(.{ .cells = .{ .cols = 8, .rows = 4 } });
    try f.layers.declare(.{ .image = .fromRaw(7), .rect = .{ .col = 0, .row = 0, .cols = 2, .rows = 2 } });
    try expect.equal(@as(u32, 0), (try f.draw()).placements);
}

test "sixel pictures are kept as their own pixels and one more of the largest, and a frame allocates nothing" {
    var counting: Counting = .init(testing.allocator);
    var layers: Layers = .init(counting.allocator());
    defer layers.deinit();
    layers.configureSize(.{ .cells = .{ .cols = 80, .rows = 40 }, .cell = .{ .width = 1, .height = 1 } });
    const pixels: [64 * 32 * 4]u8 = @splat(255);
    const picture: morse.Sixel = .{ .width = 64, .height = 32, .pixels = .{ .rgba = &pixels }, .palette = &inline_palette };
    for (1..5) |id| try layers.storeSixel(.fromRaw(@intCast(id)), picture);
    // The lists of images and the palettes are small beside one picture.
    try testing.expect(counting.live_bytes >= 5 * pixels.len);
    try testing.expect(counting.live_bytes < 6 * pixels.len);

    // Whole, and cut on the right by the window.
    try layers.declare(.{ .image = .fromRaw(1), .rect = .{ .col = 0, .row = 0, .cols = 64, .rows = 32 } });
    try layers.declare(.{ .image = .fromRaw(2), .rect = .{ .col = 40, .row = 0, .cols = 64, .rows = 32 } });
    var sink: Writer.Discarding = .init(&.{});
    const before = counting.allocations + counting.resizes + counting.remaps;
    try expect.equal(@as(usize, 2), try layers.emit(&sink.writer, .{ .picture_protocol = .sixel }));
    try expect.equal(before, counting.allocations + counting.resizes + counting.remaps);
}

/// Where `t`'s cursor is when the picture that starts with `marker` reaches
/// it, once all of `frame` is fed.
fn placedAt(t: *term.Term, frame: []const u8, marker: []const u8) !geom.Point {
    const at = std.mem.find(u8, frame, marker) orelse return error.TestUnexpectedResult;
    try t.feed(frame[0..at]);
    const found = t.position();
    try t.feed(frame[at..]);
    return found;
}

test "a picture on an inline screen is placed on the screen's own rows, wherever the terminal has them" {
    inline for (.{ Caps.Pictures.kitty, Caps.Pictures.sixel, Caps.Pictures.iterm }) |protocol| {
        const gpa = testing.allocator;
        const size: geom.Size = .{ .cols = 20, .rows = 3 };
        const caps: Caps = .{ .width_method = .unicode, .picture_protocol = protocol, .ech = true };
        const marker = switch (protocol) {
            .kitty => "\x1b_G",
            .sixel => "\x1bP",
            .iterm => "\x1b]1337;",
            .cells => comptime unreachable,
        };
        var screen: Screen = try .init(gpa, size);
        defer screen.deinit();
        screen.measure = .unicode;
        var layers: Layers = .init(gpa);
        defer layers.deinit();
        layers.configureSize(.{ .cells = size, .cell = .{ .width = 1, .height = 1 } });
        var renderer: Renderer = try .init(gpa, size, caps);
        defer renderer.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var t: term.Term = try .init(gpa, .{ .cols = 20, .rows = 24 });
        defer t.deinit();
        t.setMeasure(.unicode);

        // A shell's earlier output, and the prompt on the sixteenth row.
        try t.feed("\x1b[1;1Hearlier output\x1b[2;1Hand more\x1b[16;1H");
        if (protocol == .sixel) {
            try layers.storeSixel(.fromRaw(7), .{ .width = 2, .height = 2, .pixels = .{ .indexed = &inline_pixels }, .palette = &inline_palette });
        } else if (protocol == .iterm) {
            try layers.storeIterm(.fromRaw(7), "PNG", 0);
        }
        try renderer.enter(&out.writer, .@"inline", .{});
        try t.feed(out.written());

        const picture: Layer = .{ .image = .fromRaw(7), .rect = .{ .col = 2, .row = 1, .cols = 2, .rows = 1 } };
        try screen.write(0, 0, "a", .{ .bold = true }, .none);
        try layers.declare(picture);
        out.clearRetainingCapacity();
        try expect.equal(@as(u32, 1), (try renderer.draw(&out.writer, &screen, &layers)).placements);
        try expect.equal(geom.Point{ .col = 2, .row = 16 }, try placedAt(&t, out.written(), marker));

        // Two rows printed above move the screen and its picture down two.
        var lines: Screen = try .init(gpa, .{ .cols = 20, .rows = 2 });
        defer lines.deinit();
        lines.measure = .unicode;
        for (0.., "printed") |col, *letter| try lines.write(@intCast(col), 0, letter[0..1], .{}, .none);
        try layers.declare(picture);
        out.clearRetainingCapacity();
        _ = try renderer.printAbove(&out.writer, &lines, &screen, &layers);
        try expect.equal(geom.Point{ .col = 2, .row = 18 }, try placedAt(&t, out.written(), marker));

        // Taken off, and the next text still lands in its place and its style.
        out.clearRetainingCapacity();
        try layers.clear(&out.writer, renderer.capabilities());
        try screen.write(1, 0, "b", .{ .bold = true }, .none);
        _ = try renderer.draw(&out.writer, &screen, &layers);
        try t.feed(out.written());
        const shown = t.screen();
        try testing.expectEqualStrings("e", try shown.textOf(&shown.readCell(0, 0).?));
        try testing.expectEqualStrings("d", try shown.textOf(&shown.readCell(2, 1).?));
        for ([_][]const u8{ "a", "b" }, 0..) |letter, col| {
            const cell = shown.readCell(@intCast(col), 17).?;
            try testing.expectEqualStrings(letter, try shown.textOf(&cell));
            try testing.expect(cell.style.bold);
        }
    }
}

/// What `emit` writes for `picture` placed over cells enough for all of it,
/// from `source`, on a sixel terminal of so many registers.
fn sixelWritten(gpa: Allocator, picture: morse.Sixel, source: morse.graphics.Rect, registers: u16) ![]u8 {
    var layers: Layers = .init(gpa);
    defer layers.deinit();
    layers.configureSize(.{ .cells = .{ .cols = 40, .rows = 40 }, .cell = .{ .width = 1, .height = 1 } });
    try layers.storeSixel(.fromRaw(1), picture);
    try layers.declare(.{ .image = .fromRaw(1), .rect = .{ .col = 0, .row = 0, .cols = 39, .rows = 39 }, .source = source });
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.equal(@as(usize, 1), try layers.emit(&out.writer, .{ .picture_protocol = .sixel, .sixel_registers = registers }));
    return out.toOwnedSlice();
}

test "an indexed picture is drawn in the registers its pixels name" {
    // Two registers of one colour: each pixel keeps its own.
    const palette = [_]morse.Rgb{ .{ .r = 9, .g = 9, .b = 9 }, .{ .r = 9, .g = 9, .b = 9 } };
    const picture: morse.Sixel = .{ .width = 2, .height = 1, .pixels = .{ .indexed = &.{ 1, 0 } }, .palette = &palette };
    const written = try sixelWritten(testing.allocator, picture, .{}, 256);
    defer testing.allocator.free(written);
    try testing.expect(std.mem.endsWith(u8, written, "#0?@$#1@\x1b\\"));
}

test "a picture's part is drawn in the colors of its pixels, whatever shape they are kept in and however many registers there are" {
    const width = 7;
    const height = 9;
    // Every colour its own, so the nearest register is the pixel's.
    var palette: [256]morse.Rgb = undefined;
    for (&palette, 0..) |*color, i| color.* = .{ .r = @intCast(i), .g = @intCast((i * 7) % 256), .b = @intCast(255 - i) };
    var indexed: [width * height]u8 = undefined;
    var rgba: [width * height * 4]u8 = undefined;
    const clear: u8 = 200;
    for (&indexed, 0..) |*index, i| {
        index.* = if (i % 5 == 0) clear else @intCast((i * 37) % 256);
        const color = palette[index.*];
        rgba[i * 4 ..][0..4].* = .{ color.r, color.g, color.b, if (index.* == clear) 0 else 255 };
    }
    for ([_]morse.graphics.Rect{
        .{},
        .{ .y = .fromRaw(3) },
        .{ .y = .fromRaw(2), .height = .fromRaw(4) },
        .{ .x = .fromRaw(2) },
        .{ .x = .fromRaw(1), .y = .fromRaw(1), .width = .fromRaw(5), .height = .fromRaw(7) },
    }) |source| for ([_]u16{ 256, 255, 16, 2, 1, 0 }) |registers| {
        const kept: morse.Sixel = .{ .width = width, .height = height, .pixels = .{ .indexed = &indexed }, .palette = &palette, .transparent = clear };
        var colors = kept;
        colors.pixels = .{ .rgba = &rgba };
        colors.transparent = null;
        const from_indexed = try sixelWritten(testing.allocator, kept, source, registers);
        defer testing.allocator.free(from_indexed);
        const from_rgba = try sixelWritten(testing.allocator, colors, source, registers);
        defer testing.allocator.free(from_rgba);
        try testing.expectEqualStrings(from_rgba, from_indexed);
    };
}

test "inline pictures cursor-right mode is enabled on entry and undone on leave" {
    var f = try inlineFixture(.sixel);
    defer f.deinit();
    f.renderer.caps.sixel_cursor_right = true;
    try f.renderer.enter(&f.out.writer, .alt, .{});
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?8452h") != null);
    try f.layers.declare(.{ .image = .fromRaw(7), .rect = .{ .col = 0, .row = 3, .cols = 2, .rows = 1 } });
    try expect.equal(@as(u32, 1), (try f.draw()).placements);
    try f.renderer.leave(&f.out.writer);
    try testing.expect(std.mem.find(u8, f.written(), "\x1b[?8452l") != null);
}

fn retainInlineImages(gpa: Allocator) !void {
    var layers: Layers = .init(gpa);
    defer layers.deinit();
    try layers.storeSixel(.fromRaw(7), .{ .width = 2, .height = 2, .pixels = .{ .indexed = &inline_pixels }, .palette = &inline_palette });
    try layers.storeIterm(.fromRaw(7), "PNG", 3);
    try layers.storeIterm(.fromRaw(8), "PNG", 0);
}

test "inline pictures retain and replace transactionally at every allocation failure" {
    var no_resize: NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), retainInlineImages, .{});
}

/// A test's clock reading, in milliseconds.
fn ms(n: i64) std.Io.Timestamp {
    return .{ .nanoseconds = @as(i96, n) * std.time.ns_per_ms };
}

test "an answer for a deleted picture says nothing about the next one under its id" {
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    var sink: Writer.Discarding = .init(&.{});
    const w = &sink.writer;
    const id: ImageId = .fromRaw(5);
    const how: Transmit = .{ .width = .fromRaw(1), .height = .fromRaw(1), .answer = true };
    // Two pictures under the id, the second in place of the first, both deleted unanswered.
    for (0..2) |_| _ = try l.transmit(w, id, "data", how);
    try l.deleteImage(w, id);
    // One of their answers comes while the id names nothing, and one after it does again.
    l.ack(.{ .id = id, .message = "EBADF:gone" });
    _ = try l.transmit(w, id, "data", how);
    l.ack(.{ .id = id, .message = "EBADF:gone" });
    try expect.equal(Image.State.loading, l.image(id).?.state());
    l.ack(.{ .id = id, .message = "OK" });
    try expect.equal(Image.State.ready, l.image(id).?.state());
    // Nothing is kept once every answer has come.
    try l.deleteImage(w, id);
    try expect.equal(@as(usize, 0), l.departed.items.len);
}

test "an answer for a deleted picture does not settle shared memory's trial" {
    if (!shm.supported) return error.SkipZigTest;
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    l.configureSharedMemory(true);
    var sink: Writer.Discarding = .init(&.{});
    const w = &sink.writer;
    const id: ImageId = .fromRaw(5);
    _ = try l.transmit(w, id, "data", .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    try l.deleteImage(w, id);
    _ = try l.transmit(w, id, "data", .{ .width = .fromRaw(1), .height = .fromRaw(1) });
    try testing.expect(l.image(id).?.shm != null);
    l.ack(.{ .id = id, .message = "EBADF:gone" });
    try testing.expect(l.shared_memory.?.state == .trying);
    try expect.equal(Image.State.loading, l.image(id).?.state());
    l.ack(.{ .id = id, .message = "OK" });
    try testing.expect(l.shared_memory.?.state == .yes);
    try expect.equal(Image.State.ready, l.image(id).?.state());
}

test "nothing is kept for pictures deleted on a terminal that never answers" {
    var l: Layers = .init(testing.allocator);
    defer l.deinit();
    var sink: Writer.Discarding = .init(&.{});
    const w = &sink.writer;
    const how: Transmit = .{ .width = .fromRaw(1), .height = .fromRaw(1), .answer = true };
    _ = try l.transmit(w, .fromRaw(1), "data", how);
    try l.deleteImage(w, .fromRaw(1));
    try expect.equal(@as(usize, 1), l.departed.items.len);
    _ = try l.transmit(w, .fromRaw(2), "data", how);
    try testing.expect(l.ready(.fromRaw(2), ms(10), .fromMilliseconds(10)));
    try expect.equal(@as(usize, 0), l.departed.items.len);
    _ = try l.transmit(w, .fromRaw(3), "data", how);
    try l.deleteImage(w, .fromRaw(3));
    try expect.equal(@as(usize, 0), l.departed.items.len);
}
