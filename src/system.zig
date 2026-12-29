//! The calls visor makes past std's checked layer, each one call with what its caller must hold: a
//! descriptor's status flags, one raw write to a descriptor or to Windows' console (for a panic
//! handler, which has no `Io` to write through), the process stopped as its terminal would stop it,
//! and a pipe and its close for a terminal a test types into. glint's P007 seam with the
//! shared-memory layer (glint.json).
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.target.os.tag == .windows;
const windows = std.os.windows;

/// Where a raw write goes: a descriptor, or on Windows a console handle.
pub const Handle = if (is_windows) windows.HANDLE else std.posix.fd_t;

/// A handle that names nothing open, for a terminal nothing is read from.
pub const none: Handle = if (is_windows) windows.INVALID_HANDLE_VALUE else -1;

/// The status flags of the open descriptor `fd` (F_GETFL), or null where the system refuses.
pub fn statusFlags(fd: std.posix.fd_t) ?u32 {
    const rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(u32, 0));
    if (std.posix.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

/// Sets the status flags of the open descriptor `fd` (F_SETFL).
pub fn setStatusFlags(fd: std.posix.fd_t, flags: u32) error{Unexpected}!void {
    const rc = std.posix.system.fcntl(fd, std.posix.F.SETFL, @as(usize, flags));
    if (std.posix.errno(rc) != .SUCCESS) return error.Unexpected;
}

/// What one raw write did.
pub const Wrote = union(enum) {
    /// This many of the bytes went, at most all of them; zero is a handle that takes none.
    bytes: usize,
    /// A signal cut the write short before any byte went.
    interrupted,
    /// The system refused the write.
    failed,
};

/// One write of `bytes` to the open `handle`, with no `Io` and no buffer between: a descriptor's
/// `write`, or one synchronous `NtWriteFile` as the console takes it. The caller keeps `handle`
/// open for the call.
pub fn writeOnce(handle: Handle, bytes: []const u8) Wrote {
    if (is_windows) {
        var status_block: windows.IO_STATUS_BLOCK = undefined;
        const n: u32 = @intCast(@min(bytes.len, std.math.maxInt(u32)));
        // NtWriteFile fills the status block where it succeeds, and it is read only then.
        const status = windows.ntdll.NtWriteFile(handle, null, null, null, &status_block, bytes.ptr, n, null, null);
        if (status != .SUCCESS) return .failed;
        return .{ .bytes = status_block.Information };
    }
    const rc = std.posix.system.write(handle, bytes.ptr, bytes.len);
    return switch (std.posix.errno(rc)) {
        .SUCCESS => .{ .bytes = @intCast(rc) },
        .INTR => .interrupted,
        else => .failed,
    };
}

/// Stops this process and the rest of its process group, as a terminal in its usual mode does at
/// Ctrl+Z (POSIX.1-2024, 11.1.9: SIGTSTP to the foreground process group), and returns once it is
/// continued. At once where nothing would continue it: the system discards the signal for a group
/// with no shell above it (2.4.3). Whatever handler the program has for the signal is not called and
/// is there again afterwards. `error.Unexpected` is a system that refuses the signal, to the group or
/// to this process, which then was not stopped.
pub fn stopJob() error{Unexpected}!void {
    const posix = std.posix;
    var action: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    var found: posix.Sigaction = undefined;
    // Ignored here while the others are told, so that this thread is the one that stops, below, and
    // knows when it goes on.
    posix.sigaction(.TSTP, &action, &found);
    defer posix.sigaction(.TSTP, &found, null);
    posix.kill(0, .TSTP) catch |err| return switch (err) {
        // The group holds this process, which may signal itself: each is the system's refusal.
        error.PermissionDenied, error.ProcessNotFound, error.Unexpected => error.Unexpected,
    };
    action.handler = .{ .handler = posix.SIG.DFL };
    posix.sigaction(.TSTP, &action, null);
    try posix.raise(.TSTP);
}

/// A pipe: its read end, then its write end.
pub fn pipe() error{Unexpected}![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    // pipe fills both descriptors where it succeeds.
    if (std.posix.errno(std.posix.system.pipe(&fds)) != .SUCCESS) return error.Unexpected;
    return fds;
}

/// Closes the descriptor `fd`, which the caller owns and uses no more.
pub fn close(fd: std.posix.fd_t) void {
    _ = std.posix.system.close(fd);
}

const testing = std.testing;
const expect = @import("shakedown").expect;

test "a job stops, is continued, and keeps the handler it had" {
    if (is_windows or !builtin.link_libc) return error.SkipZigTest;
    const c = std.c;
    const child = c.fork();
    if (child == 0) {
        // Only what a child forked from a program with threads may call: no allocation, no lock.
        const theirs: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        // A group of its own, so that the tests' is not stopped with it.
        if (c.setpgid(0, 0) != 0) c._exit(1);
        std.posix.sigaction(.TSTP, &theirs, null);
        stopJob() catch c._exit(3);
        var after: std.posix.Sigaction = undefined;
        std.posix.sigaction(.TSTP, null, &after);
        c._exit(if (after.handler.handler == std.posix.SIG.IGN) 0 else 2);
    }
    try testing.expect(child > 0);
    var status: c_int = 0;
    while (c.waitpid(child, &status, c.W.UNTRACED) < 0) {
        if (c.errno(@as(c_int, -1)) != .INTR) return error.TestUnexpectedResult;
    }
    // A child that is not stopped has ended, and is waited for already.
    try testing.expect(c.W.IFSTOPPED(@bitCast(status)));
    try std.posix.kill(child, .CONT);
    while (c.waitpid(child, &status, 0) < 0) {
        if (c.errno(@as(c_int, -1)) != .INTR) return error.TestUnexpectedResult;
    }
    try testing.expect(c.W.IFEXITED(@bitCast(status)));
    try expect.equal(@as(u32, 0), @as(u32, c.W.EXITSTATUS(@bitCast(status))));
}
