//! The sem surface: CEL host functions (`sem.*`) backed by embedder
//! analysis — the ZLS DocumentStore in the server, the filesystem in the
//! CLI. See docs/adr/0002:
//!
//! - every target map carries `handle: int`, an index into the node
//!   table of the current evaluation; handles are evaluation-scoped;
//! - `sem.*` return `null` when resolution is unknown — a rule degrades
//!   to silence, never to noise (unknown != false);
//! - sem calls are budget-capped per rule evaluation.
//!
//! Host dispatch is routed through an evaluation-scoped global set by
//! `begin`/`end` around rule evaluation (zig-cel host functions carry no
//! user context). Rule evaluation is serialized: the server glue holds a
//! mutex across lintTree, the CLI is single-threaded.

const std = @import("std");
const cel = @import("cel");
const analysis = @import("analysis.zig");

pub const max_sem_calls = 64;

/// Re-export so embedders can name host function result types without
/// importing the cel module directly.
pub const CelValue = cel.value.Value;

/// One entry of the per-evaluation node table: an AST node index in the
/// tree that was analyzed.
pub const SemEntry = struct {
    node: usize,
};

/// The resolved-declaration map returned by `sem.decl_of`:
/// {name, kind, is_pub, doc, doc_deprecated, file}.
pub const DeclValue = analysis.DeclInfo;

pub const SemHost = struct {
    ctx: *anyopaque,
    /// Resolve the declaration a call target refers to (cross-file
    /// namespace members, i.e. `ns.member(...)` where `ns` is an import).
    /// Returns the declaration map, or a null CEL value when unknown.
    decl_of: *const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        entry: SemEntry,
    ) anyerror!cel.value.Value,
    /// Whether the `@import` at this call target resolves to an existing
    /// file. Returns null when not applicable or unknown.
    import_resolved: *const fn (ctx: *anyopaque, entry: SemEntry) ?bool,
};

pub const Current = struct {
    host: SemHost,
    nodes: []const usize,
    calls: usize = 0,
};

var current: ?*Current = null;

pub fn begin(host: SemHost, nodes: []const usize, buf: *Current) void {
    buf.* = .{ .host = host, .nodes = nodes };
    current = buf;
}

pub fn end() void {
    current = null;
}

/// Reset the per-evaluation sem call budget. Called before each rule
/// evaluation (the budget is per rule evaluation, per docs/adr/0002).
pub fn resetBudget() void {
    if (current) |cur| cur.calls = 0;
}

fn entryOf(handle: cel.value.Value) ?SemEntry {
    const cur = current orelse return null;
    switch (handle) {
        .int_t => |i| {
            if (i < 0 or i >= cur.nodes.len) return null;
            return .{ .node = cur.nodes[@intCast(i)] };
        },
        else => return null,
    }
}

fn hostDeclOf(ctx: *cel.stdlib.Ctx, args: []const cel.value.Value) cel.stdlib.Error!cel.value.Value {
    const cur = current orelse return .{ .null_t = {} };
    cur.calls += 1;
    if (cur.calls > max_sem_calls) {
        return ctx.fail("sem call budget exceeded ({d} calls)", .{max_sem_calls});
    }
    if (args.len != 1) return ctx.noOverloadNamed("sem.decl_of", args);
    const entry = entryOf(args[0]) orelse return .{ .null_t = {} };
    return cur.host.decl_of(cur.host.ctx, ctx.alloc, entry) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Eval => error.Eval,
        else => {
            // Host resolution failed for a non-CEL reason (e.g. an
            // unreadable imported file): unknown, not an error.
            return .{ .null_t = {} };
        },
    };
}

fn hostImportResolved(ctx: *cel.stdlib.Ctx, args: []const cel.value.Value) cel.stdlib.Error!cel.value.Value {
    const cur = current orelse return .{ .null_t = {} };
    cur.calls += 1;
    if (cur.calls > max_sem_calls) {
        return ctx.fail("sem call budget exceeded ({d} calls)", .{max_sem_calls});
    }
    if (args.len != 1) return ctx.noOverloadNamed("sem.import_resolved", args);
    const entry = entryOf(args[0]) orelse return .{ .null_t = {} };
    const resolved = cur.host.import_resolved(cur.host.ctx, entry) orelse
        return .{ .null_t = {} };
    return .{ .bool_t = resolved };
}

/// Host function table registered with every compiled rule. Names are
/// validated against `isSemFunction` at load time.
pub const host_fns = [_]cel.vm.HostFn{
    .{ .name = "sem.decl_of", .func = hostDeclOf },
    .{ .name = "sem.import_resolved", .func = hostImportResolved },
};

pub fn isSemFunction(name: []const u8) bool {
    for (host_fns) |hf| {
        if (std.mem.eql(u8, hf.name, name)) return true;
    }
    return false;
}

/// Build the CEL map `sem.decl_of` returns from a resolved declaration.
pub fn declToValue(arena: std.mem.Allocator, info: analysis.DeclInfo, file: []const u8) !cel.value.Value {
    const cel_env = @import("cel_env.zig");
    var b = cel_env.MapBuilder.init();
    try b.putString(arena, "name", info.name);
    try b.putString(arena, "kind", info.kind);
    try b.putBool(arena, "is_pub", info.is_pub);
    try b.putBool(arena, "is_type_decl", info.is_type_decl);
    try b.putBool(arena, "doc_deprecated", info.doc_deprecated);
    try b.putString(arena, "file", file);
    return b.finish(arena);
}
