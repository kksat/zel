//! Process-wide IO helpers (Zig 0.17 std.Io requires an Io instance).

const std = @import("std");
const builtin = @import("builtin");

var process_io: std.Io = undefined;

pub fn set(io: std.Io) void {
    process_io = io;
}

pub fn get() std.Io {
    if (builtin.is_test) return std.testing.io;
    return process_io;
}

pub fn cwd() std.Io.Dir {
    return std.Io.Dir.cwd();
}

pub fn readFileAllocSentinel(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![:0]u8 {
    return cwd().readFileAllocOptions(get(), path, allocator, .limited(max_bytes), .of(u8), 0);
}

pub fn realpathAlloc(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    return cwd().realPathFileAlloc(get(), path, allocator);
}

pub fn getCwdAlloc(allocator: std.mem.Allocator) ![]u8 {
    return std.process.currentPathAlloc(get(), allocator);
}
