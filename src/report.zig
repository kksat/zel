//! Output formatting for diagnostics.

const std = @import("std");
const lint = @import("lint.zig");
const schema = @import("cel_schema.zig");

pub fn printText(w: *std.Io.Writer, diags: []const lint.Diagnostic) !void {
    for (diags) |d| {
        try w.print("{s}:{d}:{d}: {s}: {s}: {s}\n", .{
            d.path, d.line, d.column, d.severity.name(), d.rule_id, d.message,
        });
    }
    if (diags.len > 0) {
        try w.print("{d} problem{s} found\n", .{ diags.len, if (diags.len == 1) "" else "s" });
    }
}

const JsonDiagnostic = struct {
    path: []const u8,
    line: u32,
    column: u32,
    severity: []const u8,
    rule_id: []const u8,
    message: []const u8,
};

pub fn printJson(w: *std.Io.Writer, alloc: std.mem.Allocator, diags: []const lint.Diagnostic) !void {
    var items = try alloc.alloc(JsonDiagnostic, diags.len);
    for (diags, 0..) |d, i| {
        items[i] = .{
            .path = d.path,
            .line = d.line,
            .column = d.column,
            .severity = d.severity.name(),
            .rule_id = d.rule_id,
            .message = d.message,
        };
    }
    var jw: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    try jw.write(items);
    try w.writeByte('\n');
}

pub fn printRuleErrors(w: *std.Io.Writer, errors: []const lint.RuleFileError) !void {
    for (errors) |e| {
        try w.print("zel: rule file error at {s}:{d}:{d}: {s}\n", .{ e.file_path, e.line, e.column, e.message });
    }
}
