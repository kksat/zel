//! zel - a Zig linter driven by CEL rules.

const std = @import("std");
const fsio = @import("fsio.zig");
const lint = @import("lint.zig");
const report = @import("report.zig");
const cel_rule = @import("cel_rule.zig");
const builtins = @import("builtins.zig");

const usage =
    \\zel - a Zig linter driven by CEL rules
    \\
    \\Usage:
    \\  zel [options] [paths...]      lint .zig files (default: current directory)
    \\
    \\Options:
    \\  --format text|json            output format (default: text)
    \\  --list-rules                  list builtin rule ids and exit
    \\  --help                        show this help
    \\  --version                     show version
    \\
    \\Rules are CEL files. Builtins live in the zel binary; custom rules are
    \\loaded from `.zel/rules/*.cel` in the repository root and in any
    \\directory at or above each linted file. Suppress diagnostics inline
    \\with `// noqa` or `// noqa: rule-id` comments. See README.md for the
    \\full rule file format and the `node`/`location`/`document` bindings.
    \\
;

const version = "0.1.0";

const Format = enum { text, json };

pub fn main(init: std.process.Init) !void {
    fsio.set(init.io);
    const io = fsio.get();
    const gpa = init.gpa;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    var paths = std.ArrayList([]const u8).empty;
    var format: Format = .text;
    var list_rules = false;

    var arg_opt = args_it.next(); // skip program name
    arg_opt = args_it.next();
    while (arg_opt) |arg| : (arg_opt = args_it.next()) {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try std.Io.File.stdout().writeStreamingAll(io, usage);
            return;
        } else if (std.mem.eql(u8, arg, "--version")) {
            try std.Io.File.stdout().writeStreamingAll(io, version ++ "\n");
            return;
        } else if (std.mem.eql(u8, arg, "--list-rules")) {
            list_rules = true;
        } else if (std.mem.eql(u8, arg, "--format")) {
            const val = args_it.next() orelse {
                std.debug.print("zel: --format requires an argument\n", .{});
                std.process.exit(2);
            };
            format = parseFormat(val) orelse {
                std.debug.print("zel: unknown format '{s}' (expected text or json)\n", .{val});
                std.process.exit(2);
            };
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            format = parseFormat(arg["--format=".len..]) orelse {
                std.debug.print("zel: unknown format '{s}' (expected text or json)\n", .{arg["--format=".len..]});
                std.process.exit(2);
            };
        } else if (std.mem.startsWith(u8, arg, "--")) {
            std.debug.print("zel: unknown option '{s}'\n\n{s}", .{ arg, usage });
            std.process.exit(2);
        } else {
            try paths.append(alloc, arg);
        }
    }

    if (list_rules) {
        try listRules(alloc, io);
        return;
    }

    if (paths.items.len == 0) {
        try paths.append(alloc, ".");
    }

    const files = lint.collectZigFiles(alloc, paths.items) catch |err| switch (err) {
        error.PathNotFound => std.process.exit(2),
        error.OutOfMemory => return err,
    };
    const ruleset = try lint.RuleSet.init(gpa);

    var all_diags = std.ArrayList(lint.Diagnostic).empty;
    const cwd = try fsio.getCwdAlloc(alloc);
    for (files) |abs_path| {
        const display = if (std.mem.startsWith(u8, abs_path, cwd) and abs_path.len > cwd.len)
            abs_path[cwd.len + 1 ..]
        else
            abs_path;
        const diags = lint.lintFile(gpa, alloc, ruleset, abs_path, display) catch |err| {
            std.debug.print("zel: failed to lint {s}: {s}\n", .{ display, @errorName(err) });
            continue;
        };
        try all_diags.appendSlice(alloc, diags);
    }

    var out = std.Io.Writer.Allocating.init(alloc);
    const w = &out.writer;
    switch (format) {
        .text => try report.printText(w, all_diags.items),
        .json => try report.printJson(w, alloc, all_diags.items),
    }
    try report.printRuleErrors(w, ruleset.errors.items);
    try std.Io.File.stdout().writeStreamingAll(io, out.written());

    const exit_code: u8 = if (ruleset.errors.items.len > 0)
        2
    else if (all_diags.items.len > 0)
        1
    else
        0;
    ruleset.deinit();
    arena.deinit();
    std.process.exit(exit_code);
}

fn parseFormat(val: []const u8) ?Format {
    if (std.mem.eql(u8, val, "json")) return .json;
    if (std.mem.eql(u8, val, "text")) return .text;
    return null;
}

fn listRules(gpa: std.mem.Allocator, io: std.Io) !void {
    var out = std.Io.Writer.Allocating.init(gpa);
    for (builtins.all) |b| {
        var res = try cel_rule.load(gpa, b.source, .{ .kind = .builtin, .file_path = b.name });
        switch (res) {
            .rule => |*compiled| {
                defer compiled.deinit();
                var targets_buf: [128]u8 = undefined;
                var targets_len: usize = 0;
                for (std.enums.values(cel_rule.TargetKind)) |tk| {
                    if (compiled.meta.targets.contains(tk)) {
                        if (targets_len > 0) {
                            targets_buf[targets_len] = ',';
                            targets_len += 1;
                        }
                        @memcpy(targets_buf[targets_len..][0..tk.name().len], tk.name());
                        targets_len += tk.name().len;
                    }
                }
                try out.writer.print("{s:<30} {s:<8} {s}\n", .{
                    compiled.meta.id, compiled.meta.severity.name(), targets_buf[0..targets_len],
                });
            },
            else => {},
        }
    }
    try std.Io.File.stdout().writeStreamingAll(io, out.written());
}
