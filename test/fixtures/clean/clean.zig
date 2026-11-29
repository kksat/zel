const std = @import("std");

pub const Point = struct {
    x: i32,
    y: i32,

    pub fn origin() Point {
        return .{ .x = 0, .y = 0 };
    }

    pub fn deinit(self: *Point) void {
        self.* = undefined;
    }
};

pub fn main() void {
    const p: Point = .{ .x = 1, .y = 2 };
    std.log.info("sum: {d}", .{p.x + p.y});
}
