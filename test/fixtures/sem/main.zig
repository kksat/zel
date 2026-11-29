const lib = @import("lib.zig");
const missing = @import("missing.zig");
const std = @import("std");

const Foo = struct { list: std.ArrayListUnmanaged(u32) };

fn getList(self: *Foo) std.ArrayListUnmanaged(u32) {
    return self.list;
}

fn fresh() std.ArrayListUnmanaged(u32) {
    return std.ArrayListUnmanaged(u32).empty;
}

fn dangling() *u32 {
    var x: u32 = 1;
    return &x;
}

fn danglingSlice() []u32 {
    var arr: [2]u32 = .{ 1, 2 };
    return arr[0..];
}

var uninit: u32 = undefined;

// SAFETY: fully overwritten before any read.
var excused: u32 = undefined;

var safe_array: [4]u8 = undefined;

const Conf = struct {
    good: u32,
    bad_field: u32 = undefined,
};

fn deinit(self: *Conf) void {
    var scratch: u32 = undefined;
    _ = scratch;
    self.* = undefined;
}

test "tests are exempt" {
    var t: u32 = undefined;
    _ = t;
}

pub fn main() void {
    lib.oldThing();
    _ = missing;
    _ = getList;
    _ = fresh;
    _ = dangling;
    _ = danglingSlice;
    _ = uninit;
    _ = excused;
    _ = safe_array;
    _ = deinit;
    _ = Conf{};
}
