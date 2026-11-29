const std = @import("std");

fn allocLate(x: u32, gpa: std.mem.Allocator) void {
    _ = .{ x, gpa };
}

fn retTry() !u32 {
    return try getU32();
}

fn catchRet() !u32 {
    return getU32() catch |e| return e;
}

fn emptyCatch() void {
    _ = getU32() catch {};
}

fn redAs() void {
    const x: u32 = @as(u32, 5);
    _ = x;
}

fn getU32() !u32 {
    return 42;
}

pub fn main() void {}
