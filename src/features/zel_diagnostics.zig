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

    // Server-backed sem host (docs/adr/0002): DocumentStore-first
    // resolution with a filesystem fallback. Lives for this run only —
    // handles are evaluation-scoped.
    var server_sem = ServerSem{
        .gpa = server.allocator,
        .server = server,
        .handle = handle,
        .fs = zel.sem_fs.FsSem.init(server.allocator, &handle.tree, std.fs.path.dirname(abs_path) orelse "."),
        .cache = std.StringHashMap(*zel.sem_fs.FsSem.Analysis).init(server.allocator),
    };
    defer server_sem.deinit();

    const diags = zel.lint.lintTree(
        server.allocator,
        arena,
        rs,
        &handle.tree,
        handle.tree.source,
        abs_path,
        abs_path,
        server_sem.host(),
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

/// Server-backed sem host: resolves `ns.member` imports through the
/// DocumentStore (in-memory documents, module-aware) and falls back to
/// the filesystem host (docs/adr/0002). Built per diagnostics run; the
/// imported-document analysis cache lives for the run.
const ServerSem = struct {
    gpa: std.mem.Allocator,
    server: *Server,
    handle: *DocumentStore.Handle,
    fs: zel.sem_fs.FsSem,
    /// uri.raw -> analysis of that document.
    cache: std.StringHashMap(*zel.sem_fs.FsSem.Analysis),

    pub fn host(self: *ServerSem) zel.sem.SemHost {
        return .{ .ctx = self, .decl_of = declOf, .import_resolved = importResolved };
    }

    fn importResolved(ctx: *anyopaque, entry: zel.sem.SemEntry) ?bool {
        const self: *ServerSem = @ptrCast(@alignCast(ctx));
        return zel.sem_fs.FsSem.importResolved(@ptrCast(&self.fs), entry);
    }

    fn deinit(self: *ServerSem) void {
        var it = self.cache.valueIterator();
        while (it.next()) |a| {
            a.*.arena.deinit();
            self.gpa.destroy(a.*.arena);
        }
        self.cache.deinit();
        self.fs.deinit();
    }

    fn declOf(ctx: *anyopaque, arena: std.mem.Allocator, entry: zel.sem.SemEntry) anyerror!zel.sem.CelValue {
        const self: *ServerSem = @ptrCast(@alignCast(ctx));
        const parts = self.fs.callParts(entry) orelse return .{ .null_t = {} };
        const import_path = self.fs.rootImportPathOf(parts.ns) orelse return .{ .null_t = {} };

        // Store-first resolution (in-memory, module-aware).
        if (self.storeDeclInfo(import_path, parts.member)) |info| {
            return zel.sem.declToValue(arena, info, import_path);
        }

        // Filesystem fallback.
        const imported = self.fs.analyzeImported(import_path) catch return .{ .null_t = {} };
        const imported_analysis = imported orelse return .{ .null_t = {} };
        const info = imported_analysis.decl_index.get(parts.member) orelse return .{ .null_t = {} };
        return zel.sem.declToValue(arena, info, import_path);
    }

    fn storeDeclInfo(self: *ServerSem, import_path: []const u8, member: []const u8) ?zel.analysis.DeclInfo {
        if (!DocumentStore.supports_build_system) return null;
        var result = self.server.document_store.uriFromImportStr(self.gpa, self.handle, import_path) catch return null;
        defer result.deinit(self.gpa);
        const uri = switch (result) {
            .one => |u| u,
            else => return null,
        };
        const other = self.server.document_store.getHandle(uri) orelse return null;

        const entry = self.cache.getOrPut(uri.raw) catch return null;
        if (!entry.found_existing) {
            const arena = self.gpa.create(std.heap.ArenaAllocator) catch return null;
            arena.* = std.heap.ArenaAllocator.init(self.gpa);
            const a = arena.allocator();
            const analyzed = zel.analysis.analyze(a, &other.tree, other.tree.source, uri.raw) catch {
                arena.deinit();
                self.gpa.destroy(arena);
                return null;
            };
            const cached = self.gpa.create(zel.sem_fs.FsSem.Analysis) catch {
                arena.deinit();
                self.gpa.destroy(arena);
                return null;
            };
            cached.* = .{ .arena = arena, .decl_index = analyzed.decl_index };
            entry.value_ptr.* = cached;
        }
        return entry.value_ptr.*.decl_index.get(member);
    }
};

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
