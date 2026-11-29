const Named = struct {
    const Self = @This();
    fn method() void {}
};

fn MakeCounter() type {
    return struct {
        const Counter = @This();
        count: u32 = 0,
    };
}

const Stats = struct {
    const PI = 3.14;
    fn use() void {
        const s = Stats{};
        _ = s.PI;
    }
};

fn dupSwitch(x: u32) u32 {
    return switch (x) {
        1 => 1,
        1 => 2,
        else => 0,
    };
}

fn asserts(x: u32, y: u32) void {
    std.debug.assert(x == 1 and y == 2);
    std.testing.expect(std.mem.eql(u8, "a", "b"));
}

const std = @import("std");

/// Deprecated: use newThing instead
fn oldThing() void {}

fn callsOld() void {
    oldThing();
}

pub fn main() void {
    _ = .{ Named, MakeCounter, Stats, dupSwitch, asserts, callsOld };
}
