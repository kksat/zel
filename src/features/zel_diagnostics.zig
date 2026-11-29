//! zel server glue: runs the CEL rule engine over an open document and
//! appends the resulting lint diagnostics. Called from the single seam in
//! `features/diagnostics.zig`.
//!
//! This file is fork glue (GPL-3.0, see ADR-0003): it adapts the pure
//! engine in `src/zel/` to ZLS's server types. The engine itself has no
//! dependency on ZLS.

const std = @import("std");
const zel = @import("zel");
const DocumentStore = @import("../DocumentStore.zig");
const Server = @import("../Server.zig");
const offsets = @import("../offsets.zig");
const types = @import("lsp").types;
const Ast = std.zig.Ast;

const log = std.log.scoped(.zel);

/// The rule set is a process-lifetime singleton: builtins plus `.zel/rules`
/// cascade. Guarded because diagnostics run on worker threads. Rule
/// hot-reload (didChangeWatchedFiles) replaces this pointer. Allocated
/// from the page allocator: it outlives any one Server (tests create a
/// Server per case with a leak-checking allocator).
var ruleset: ?*zel.lint.RuleSet = null;
var mutex: std.Io.Mutex = .init;

pub fn generateDiagnostics(
    server: *Server,
    handle: *DocumentStore.Handle,
    arena: std.mem.Allocator,
    diagnostics: *std.ArrayList(types.Diagnostic),
) !void {
    // The engine's fsio helpers need the process Io instance.
    zel.fsio.set(server.io);
    global_io = server.io;

    mutex.lockUncancelable(server.io);
    defer mutex.unlock(server.io);

    if (ruleset == null) {
        const rs = try zel.lint.RuleSet.init(std.heap.page_allocator);
        for (rs.errors.items) |e| {
            log.err("rule file error at {s}:{d}:{d}: {s}", .{ e.file_path, e.line, e.column, e.message });
        }
        ruleset = rs;
    }
    const rs = ruleset.?;

    // Absolute filesystem path for `.zel` ancestor discovery. Documents
    // that are not files (untitled, etc.) get builtins only.
    var abs_path: []const u8 = "/";
    if (handle.uri.isFileScheme()) {
        abs_path = handle.uri.toFsPath(arena) catch "/";
    }

    const diags = zel.lint.lintTree(
        server.allocator,
        arena,
        rs,
        &handle.tree,
        handle.tree.source,
        abs_path,
        abs_path,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            // Engine-internal failure (e.g. a malformed CEL value): keep
            // ZLS's diagnostics path alive, surface the failure in logs.
            log.err("rule evaluation failed on {s}: {s}", .{ abs_path, @errorName(err) });
            return;
        },
    };

    for (diags) |d| {
        const position = lineColToPosition(handle.tree.source, d.line, d.column, server.offset_encoding);
        try diagnostics.append(arena, .{
            .range = .{ .start = position, .end = position },
            .severity = switch (d.severity) {
                .@"error" => .Error,
                .warning => .Warning,
                .info => .Information,
            },
            .code = .{ .string = d.rule_id },
            .source = "zel",
            .message = .{ .string = d.message },
        });
    }
}

/// The Io instance needed to lock the mutex outside a diagnostics run.
/// Set on every generateDiagnostics call.
var global_io: ?std.Io = null;

/// Drop the cached rule set; the next diagnostics run reloads rules from
/// disk. Called when a `.cel` file changes (didChangeWatchedFiles).
pub fn invalidateRules() void {
    const io = global_io orelse return;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (ruleset) |rs| {
        rs.deinit();
        ruleset = null;
    }
}

/// zel reports 1-based lines and byte-based columns (from
/// `std.zig.Ast.tokenLocation`); convert to an LSP position in the
/// client's offset encoding.
fn lineColToPosition(source: []const u8, line: u32, column: u32, encoding: offsets.Encoding) types.Position {
    var index: usize = 0;
    var current_line: u32 = 1;
    while (current_line < line) : (current_line += 1) {
        const nl = std.mem.indexOfScalarPos(u8, source, index, '\n') orelse source.len;
        index = nl + 1;
    }
    index += column - 1;
    return offsets.indexToPosition(source, @min(index, source.len), encoding);
}
