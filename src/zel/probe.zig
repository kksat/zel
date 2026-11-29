//! Temporary engine probe: lints files given as argv, printing diagnostics.
//! Standalone driver of the zel engine (no ZLS); doubles as the seed of
//! the headless CLI.

const std = @import("std");
const zel = @import("zel");

pub fn main(init: std.process.Init.Minimal) !u8 {
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{
        .environ = init.environ,
        .argv0 = .init(init.args),
    });
    defer threaded.deinit();
    zel.fsio.set(threaded.io());
    const gpa = std.heap.smp_allocator;

    var args_it = try std.process.Args.Iterator.initAllocator(init.args, gpa);
    _ = args_it.next(); // program name

    const rs = try zel.lint.RuleSet.init(gpa);
    var had_diags = false;
    while (args_it.next()) |path| {
        const abs = try zel.fsio.realpathAlloc(gpa, path);
        const diags = try zel.lint.lintFile(gpa, gpa, rs, abs, path);
        for (diags) |d| {
            std.debug.print("{s}:{d}:{d}: {s}: {s}\n", .{ d.path, d.line, d.column, d.rule_id, d.message });
            had_diags = true;
        }
    }
    for (rs.errors.items) |e| {
        std.debug.print("rule file error at {s}:{d}:{d}: {s}\n", .{ e.file_path, e.line, e.column, e.message });
    }
    return if (had_diags) 1 else 0;
}
