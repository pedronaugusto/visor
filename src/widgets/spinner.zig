//! A mark that turns while something is under way.
//!
//! Which frame shows is a number the program gives, so the spinner has no
//! clock and nothing to remember: a program adds one to it when its own timer
//! says, or takes it from the time or from the bytes that came in, and one
//! that stops stops the mark.

const std = @import("std");
const visor = @import("base.zig");

const Style = visor.Style;

/// A mark that turns while something is under way.
pub const Spinner = struct {
    /// What it shows, one after another, and then from the first again. None
    /// draws nothing.
    frames: []const []const u8 = &dots,
    /// Which frame is shown. Any number: past the last it starts again.
    step: usize,
    /// The style it draws in.
    style: Style = .{},

    /// Six dots of eight going round, one column wide on every terminal.
    pub const dots = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    /// A line going round, in ASCII.
    pub const line = [_][]const u8{ "|", "/", "-", "\\" };

    /// The columns the widest frame takes: where what stands beside the
    /// spinner starts, so that it does not move.
    pub fn width(s: Spinner, measure: visor.Measure) u16 {
        var most: u16 = 0;
        for (s.frames) |frame| most = @max(most, visor.width(frame, measure));
        return most;
    }

    /// Draws the frame in the window's first columns, over what the frame
    /// before it left there.
    pub fn draw(s: Spinner, win: visor.Window) visor.DrawError!void {
        if (win.rect().isEmpty() or s.frames.len == 0) return;
        try win.fill(.{ .col = 0, .row = 0, .cols = s.width(win.screen().measure), .rows = 1 }, .blank(s.style));
        _ = try win.child(.{ .rows = 1 }).printSegment(.{ .text = s.frames[s.step % s.frames.len], .style = s.style }, .{ .wrap = .none });
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;
const Harness = @import("../testing/widget_harness.zig").Harness;

test "a spinner shows the frame of its step and goes round" {
    var h: Harness = try .init(testing.allocator, 4, 2);
    defer h.deinit();
    for ([_]usize{ 0, 1, 3, 4, std.math.maxInt(usize) }, [_][]const u8{ "|\n\n", "/\n\n", "\\\n\n", "|\n\n", "\\\n\n" }) |step, want| {
        try (Spinner{ .frames = &Spinner.line, .step = step }).draw(h.window());
        try h.expectFrame(want);
    }
    for (Spinner.dots) |frame| for ([_]visor.Measure{ .unicode, .{ .method = .unicode, .ambiguous = .wide } }) |measure| {
        try expect.equal(@as(u16, 1), visor.width(frame, measure));
    };
}

test "a narrow frame leaves nothing of a wide one, and what is beside it stays" {
    var h: Harness = try .init(testing.allocator, 5, 1);
    defer h.deinit();
    const frames = [_][]const u8{ "...", ".\n" };
    try h.window().write(3, 0, "x", .{}, .none);
    try expect.equal(@as(u16, 3), (Spinner{ .frames = &frames, .step = 0 }).width(.unicode));
    try (Spinner{ .frames = &frames, .step = 0 }).draw(h.window());
    try h.expectFrame("...x\n");
    try (Spinner{ .frames = &frames, .step = 1 }).draw(h.window());
    try h.expectFrame(".  x\n");
    // None is nothing.
    try (Spinner{ .frames = &.{}, .step = 9 }).draw(h.window());
    try h.expectFrame(".  x\n");
}
