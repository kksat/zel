//! Inline suppression via `noqa` comments (flake8-style).
//!
//!   `// noqa`             suppress all diagnostics on this line
//!   `// noqa: id1,id2`    suppress specific rules on this line
//!   `// noqa-file`        suppress all diagnostics in this file
//!   `// noqa-file: id1`   suppress specific rules in this file
//!
//! Comments may also be written as `// zel: noqa ...`. Regular and doc
//! comments are both honored. (The std tokenizer drops comments, so the
//! source is scanned directly.)

const std = @import("std");

pub const Suppression = struct {
    /// Line (1-based) -> rule ids (empty = all rules).
    line_map: std.AutoHashMap(u32, []const []const u8),
    /// File-wide rule ids (empty = all rules).
    file_rules: []const []const u8,
    file_wide: bool,
};

pub fn scan(alloc: std.mem.Allocator, source: []const u8) !Suppression {
    var line_map = std.AutoHashMap(u32, []const []const u8).init(alloc);
    var file_rules = std.ArrayList([]const u8).empty;
    var file_wide = false;

    var line: u32 = 1;
    var i: usize = 0;
    while (i < source.len) {
        const c = source[i];
        if (c == '\n') {
            line += 1;
            i += 1;
            continue;
        }
        if (c == '"') {
            // String literal; skip with escape handling.
            i += 1;
            while (i < source.len and source[i] != '"') {
                if (source[i] == '\\') i += 1;
                if (i < source.len and source[i] == '\n') line += 1;
                i += 1;
            }
            i += 1;
            continue;
        }
        if (c == '\'') {
            // Char literal.
            i += 1;
            while (i < source.len and source[i] != '\'') {
                if (source[i] == '\\') i += 1;
                i += 1;
            }
            i += 1;
            continue;
        }
        if (c == '\\' and i + 1 < source.len and source[i + 1] == '\n') {
            // Multiline string literal line.
            i += 2;
            line += 1;
            continue;
        }
        if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
            // Comment to end of line.
            const comment_start = i + 2;
            var j = comment_start;
            while (j < source.len and source[j] != '\n') j += 1;
            const body = std.mem.trim(u8, source[comment_start..j], "/ \t");
            try parseDirective(alloc, body, line, &line_map, &file_rules, &file_wide);
            i = j;
            continue;
        }
        i += 1;
    }
    return .{
        .line_map = line_map,
        .file_rules = try file_rules.toOwnedSlice(alloc),
        .file_wide = file_wide,
    };
}

fn parseDirective(
    alloc: std.mem.Allocator,
    text: []const u8,
    line: u32,
    line_map: *std.AutoHashMap(u32, []const []const u8),
    file_rules: *std.ArrayList([]const u8),
    file_wide: *bool,
) !void {
    var content = text;
    if (std.mem.startsWith(u8, content, "zel:")) {
        content = std.mem.trim(u8, content["zel:".len..], " \t");
    }
    if (!std.mem.startsWith(u8, content, "noqa")) return;
    var rest = content["noqa".len..];
    var is_file = false;
    if (std.mem.startsWith(u8, rest, "-file")) {
        is_file = true;
        rest = rest["-file".len..];
    }
    var ids = std.ArrayList([]const u8).empty;
    if (std.mem.startsWith(u8, rest, ":")) {
        rest = rest[1..];
        var it = std.mem.splitScalar(u8, rest, ',');
        while (it.next()) |id_text| {
            const id = std.mem.trim(u8, id_text, " \t");
            if (id.len > 0) try ids.append(alloc, id);
        }
    } else {
        rest = std.mem.trim(u8, rest, " \t");
        if (rest.len > 0) return; // e.g. "noqax" - not a directive
    }
    if (is_file) {
        file_wide.* = file_wide.* or ids.items.len == 0;
        try file_rules.appendSlice(alloc, ids.items);
    } else {
        try line_map.put(line, try ids.toOwnedSlice(alloc));
    }
}

pub fn isSuppressed(sup: *const Suppression, line: u32, rule_id: []const u8) bool {
    if (sup.file_wide) return true;
    for (sup.file_rules) |id| {
        if (std.mem.eql(u8, id, rule_id)) return true;
    }
    if (sup.line_map.get(line)) |ids| {
        if (ids.len == 0) return true;
        for (ids) |id| {
            if (std.mem.eql(u8, id, rule_id)) return true;
        }
    }
    return false;
}
