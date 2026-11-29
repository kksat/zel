//! Example of a file that violates several builtin and custom rules.
//!
//! Run `zel example` from the repository root to see the diagnostics.

const std = @import("std");
const util = @import("util.zig");
const std_again = @import("std");

// TODO: rename this function
fn DoEverything() void {
    var _status = util.compute();
    _status += 1;

    const result = util.compute() catch |err| return err;

    const ignored = util.compute() catch {};

    std.debug.print("status: {d} {d}\n", .{ _status, result + ignored }); // noqa: no-debug-print

    _ = std_again;
}

pub fn exported() void {
    // TODO: implement
    DoEverything();
}
