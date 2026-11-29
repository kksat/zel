const std = @import("std");
const other = @import("other.zig");
const duplicate_std = @import("std");
const debug = std.debug;

fn BadFunctionName() void {}

const camelCaseVar = 1;
const point = struct { x: i32 };
const my_errors = error{Bad};
const _result = compute();
const XMLParser = struct {};
const UserData = struct { name: []const u8 };
const unused_import = @import("missing.zig");
const annotated = point{ .x = 1 };

fn compute() u32 {
    return 1;
}

pub fn main() void {
    debug.print("hello\n", .{});
    std.debug.print("x\n", .{});
    _ = .{ other, duplicate_std, camelCaseVar, my_errors, XMLParser, UserData, _result, annotated };
}
