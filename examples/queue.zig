//! A program with a loop of its own, on `visor.Terminal`: one task reads the
//! terminal onto a queue, another puts the time on it, and the loop takes
//! whatever has arrived and presents one frame for it. `zig build queue` runs
//! it in a terminal; `--check` runs the queue and the frame without one.
//!
//! `read` belongs to the reading task and everything else to the loop's.
//! What an event borrows is good only until the next `read`, so an event that
//! waits on a queue is copied first, with `morse.Event.copy`.
const std = @import("std");
const visor = @import("visor");
const morse = visor.morse;

const Io = std.Io;
const Queue = Io.Queue(Message);

pub const panic = visor.Panic;

/// An event and its own copy of what it borrowed.
const Kept = struct {
    event: morse.Event,
    bytes: []u8,

    fn init(gpa: std.mem.Allocator, event: morse.Event) !Kept {
        const bytes = try gpa.alloc(u8, event.copySize().raw());
        errdefer gpa.free(bytes);
        return .{ .event = try event.copy(bytes), .bytes = bytes };
    }
};

/// What the loop waits for.
const Message = union(enum) {
    event: Kept,
    /// The terminal can be read no more.
    ended: anyerror,
    second,

    fn deinit(message: Message, gpa: std.mem.Allocator) void {
        switch (message) {
            .event => |kept| gpa.free(kept.bytes),
            .ended, .second => {},
        }
    }
};

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    if (args.next()) |arg| if (std.mem.eql(u8, arg, "--check")) return check(init.gpa, init.io);
    const gpa = init.gpa;
    const io = init.io;

    const terminal = try visor.Terminal.open(gpa, io, .{});
    defer terminal.close(io);
    var room: [64]Message = undefined;
    var queue: Queue = .init(&room);
    defer empty(gpa, io, &queue);
    var tasks: Io.Group = .init;
    // Cancelled and awaited before the terminal is closed.
    defer tasks.cancel(io);
    try tasks.concurrent(io, readEvents, .{ gpa, io, terminal, &queue });
    try tasks.concurrent(io, countSeconds, .{ io, &queue });

    var shown: Shown = .{};
    while (true) {
        try paint(try terminal.begin(), shown);
        _ = try terminal.present(io);
        // Waits for one message, and takes the others that are there already.
        var batch: [16]Message = undefined;
        const count = try queue.get(io, &batch, 1);
        defer for (batch[0..count]) |message| message.deinit(gpa);
        for (batch[0..count]) |message| {
            if (message == .event) _ = try terminal.handle(io, message.event.event);
            if (try shown.take(message)) return;
        }
    }
}

/// The reading task: every event, copied, onto the queue.
fn readEvents(gpa: std.mem.Allocator, io: Io, terminal: *visor.Terminal, queue: *Queue) Io.Cancelable!void {
    while (true) {
        const message = readOne(gpa, io, terminal) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            return put(gpa, io, queue, .{ .ended = err });
        };
        try put(gpa, io, queue, message);
    }
}

fn readOne(gpa: std.mem.Allocator, io: Io, terminal: *visor.Terminal) !Message {
    const event = (try terminal.read(io, .none)).?;
    return .{ .event = try .init(gpa, event) };
}

/// Another source of the loop's messages: here a clock, in a real program a
/// socket or a job.
fn countSeconds(io: Io, queue: *Queue) Io.Cancelable!void {
    while (true) {
        try io.sleep(.fromSeconds(1), .awake);
        queue.putOne(io, .second) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };
    }
}

/// Puts `message` on the queue, or frees it.
fn put(gpa: std.mem.Allocator, io: Io, queue: *Queue, message: Message) Io.Cancelable!void {
    queue.putOne(io, message) catch |err| {
        message.deinit(gpa);
        switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        }
    };
}

/// Frees what was never taken, once nothing puts any more.
fn empty(gpa: std.mem.Allocator, io: Io, queue: *Queue) void {
    queue.close(io);
    while (queue.getOneUncancelable(io) catch |err| switch (err) {
        // A closed queue still gives what is on it: now there is nothing.
        error.Closed => null,
    }) |message| message.deinit(gpa);
}

/// What the frame shows.
const Shown = struct {
    events: usize = 0,
    seconds: usize = 0,

    /// Folds one message in, and returns whether it asks to leave.
    fn take(shown: *Shown, message: Message) !bool {
        switch (message) {
            .second => shown.seconds += 1,
            .ended => |err| return err,
            .event => |kept| {
                if (quit(kept.event)) return true;
                if (kept.event == .key or kept.event == .text) shown.events += 1;
            },
        }
        return false;
    }
};

fn quit(event: morse.Event) bool {
    if (event != .key or event.key.kind == .release) return false;
    return event.key.matches(.{ .char = 'q' }, .{}) or event.key.matches(.escape, .{}) or
        event.key.matches(.{ .char = 'c' }, .{ .ctrl = true });
}

fn paint(screen: *visor.Screen, shown: Shown) !void {
    const win = screen.window();
    win.clear();
    var line: [128]u8 = undefined;
    const text = try std.mem.print(&line, "Seconds: {d}\nInput events: {d}\nq, Escape or Ctrl+C leaves.", .{ shown.seconds, shown.events });
    _ = try win.printSegment(.{ .text = text }, .{});
}

fn check(gpa: std.mem.Allocator, io: Io) !void {
    var room: [4]Message = undefined;
    var queue: Queue = .init(&room);
    defer empty(gpa, io, &queue);
    var typed = "hi".*;
    try put(gpa, io, &queue, .{ .event = try .init(gpa, .{ .text = &typed }) });
    // The next read lands where the last one did.
    @memset(&typed, 0);
    try put(gpa, io, &queue, .second);

    var shown: Shown = .{};
    var batch: [4]Message = undefined;
    const count = try queue.get(io, &batch, 1);
    defer for (batch[0..count]) |message| message.deinit(gpa);
    for (batch[0..count]) |message| if (try shown.take(message)) return error.ExampleFailed;
    if (count != 2 or shown.events != 1 or shown.seconds != 1) return error.ExampleFailed;
    if (!std.mem.eql(u8, batch[0].event.event.text, "hi")) return error.ExampleFailed;

    var screen: visor.Screen = try .init(gpa, .{ .cols = 40, .rows = 3 });
    defer screen.deinit();
    try paint(&screen, shown);
    if (!std.mem.eql(u8, screen.textAt(0, 0), "S")) return error.ExampleFailed;
}
