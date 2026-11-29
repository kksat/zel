//! Filesystem-backed SemHost: resolves `sem.decl_of` and
//! `sem.import_resolved` by reading imported files from disk (zlint's
//! approach). Used by the headless CLI and as the server glue's fallback
//! when the DocumentStore has not loaded the imported document.
//!
//! Imported-file analyses are cached per FsSem instance (one lintTree
//! evaluation), each in its own arena.

const std = @import("std");
const cel = @import("cel");
const sem = @import("sem.zig");
const analysis = @import("analysis.zig");
const fsio = @import("fsio.zig");
const Ast = std.zig.Ast;

pub const FsSem = struct {
    gpa: std.mem.Allocator,
    /// Tree of the document being linted.
    ast: *const Ast,
    /// Directory of the document (import paths resolve against it).
    dir: []const u8,
    /// path -> analysis of that file (arena-owned).
    cache: std.StringHashMap(*Analysis),

    pub const Analysis = struct {
        arena: *std.heap.ArenaAllocator,
        decl_index: std.StringHashMap(analysis.DeclInfo),
    };

    pub fn init(gpa: std.mem.Allocator, ast: *const Ast, dir: []const u8) FsSem {
        return .{
            .gpa = gpa,
            .ast = ast,
            .dir = dir,
            .cache = std.StringHashMap(*Analysis).init(gpa),
        };
    }

    pub fn deinit(self: *FsSem) void {
        var it = self.cache.valueIterator();
        while (it.next()) |a| {
            a.*.arena.deinit();
            self.gpa.destroy(a.*.arena);
        }
        self.cache.deinit();
    }

    pub fn host(self: *FsSem) sem.SemHost {
        return .{ .ctx = self, .decl_of = declOf, .import_resolved = importResolved };
    }

    pub const CallParts = struct { ns: []const u8, member: []const u8 };

    /// The `@import` string of the builtin call at `entry`, if any.
    pub fn importStringAt(self: *FsSem, entry: sem.SemEntry) ?[]const u8 {
        if (entry.node >= self.ast.nodes.len) return null;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(entry.node));
        switch (self.ast.nodeTag(node)) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {},
            else => return null,
        }
        var buf: [2]Ast.Node.Index = undefined;
        const params = self.ast.builtinCallParams(&buf, node) orelse return null;
        if (params.len != 1) return null;
        if (self.ast.nodeTag(params[0]) != .string_literal) return null;
        return std.mem.trim(u8, self.ast.tokenSlice(self.ast.nodeMainToken(params[0])), "\"");
    }

    /// For a call target `ns.member(...)`: the namespace and member
    /// names, when the callee is a plain one-level member access on an
    /// identifier.
    pub fn callParts(self: *const FsSem, entry: sem.SemEntry) ?CallParts {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(entry.node));
        switch (self.ast.nodeTag(node)) {
            .call, .call_comma, .call_one, .call_one_comma => {},
            else => return null,
        }
        var buf: [1]Ast.Node.Index = undefined;
        const call = self.ast.fullCall(&buf, node) orelse return null;
        const fn_expr = call.ast.fn_expr;
        if (self.ast.nodeTag(fn_expr) != .field_access) return null;
        const object = self.ast.nodeData(fn_expr).node_and_token[0];
        if (self.ast.nodeTag(object) != .identifier) return null;
        return .{
            .ns = self.ast.tokenSlice(self.ast.nodeMainToken(object)),
            .member = self.ast.tokenSlice(self.ast.nodeData(fn_expr).node_and_token[1]),
        };
    }

    pub fn importResolved(ctx: *anyopaque, entry: sem.SemEntry) ?bool {
        const self: *FsSem = @ptrCast(@alignCast(ctx));
        const path = self.importStringAt(entry) orelse return null;
        // zlint semantics: only file-based imports are checked.
        if (path.len < 4) return null;
        if (!std.mem.endsWith(u8, path, ".zig") and !std.mem.startsWith(u8, path, "./")) return null;
        const full = std.fs.path.join(self.gpa, &.{ self.dir, path }) catch return null;
        defer self.gpa.free(full);
        const stat = fsio.cwd().statFile(fsio.get(), full, .{}) catch return false;
        return stat.kind == .file;
    }

    /// Resolve `ns.member(...)`: `ns` must be a root-level import in the
    /// analyzed document; `member` a file-scope decl of the imported
    /// file. Unknown -> null CEL value.
    pub fn declOf(ctx: *anyopaque, arena: std.mem.Allocator, entry: sem.SemEntry) anyerror!cel.value.Value {
        const self: *FsSem = @ptrCast(@alignCast(ctx));
        const parts = self.callParts(entry) orelse return .{ .null_t = {} };
        const import_path = self.rootImportPathOf(parts.ns) orelse return .{ .null_t = {} };
        const imported = self.analyzeImported(import_path) catch return .{ .null_t = {} };
        const imported_analysis = imported orelse return .{ .null_t = {} };
        const info = imported_analysis.decl_index.get(parts.member) orelse return .{ .null_t = {} };
        return sem.declToValue(arena, info, import_path);
    }

    /// The import string of a root-level `const ns = @import("...")`, if
    /// `ns` names one.
    pub fn rootImportPathOf(self: *const FsSem, ns: []const u8) ?[]const u8 {
        for (self.ast.rootDecls()) |node| {
            switch (self.ast.nodeTag(node)) {
                .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {},
                else => continue,
            }
            const vd = self.ast.fullVarDecl(node) orelse continue;
            const name = self.varDeclNameOf(vd);
            if (name.len == 0 or !std.mem.eql(u8, name, ns)) continue;
            const init_node = vd.ast.init_node.unwrap() orelse continue;
            switch (self.ast.nodeTag(init_node)) {
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {},
                else => continue,
            }
            if (!std.mem.eql(u8, self.ast.tokenSlice(self.ast.nodeMainToken(init_node)), "@import")) continue;
            var pbuf: [2]Ast.Node.Index = undefined;
            const params = self.ast.builtinCallParams(&pbuf, init_node) orelse continue;
            if (params.len != 1) continue;
            if (self.ast.nodeTag(params[0]) != .string_literal) continue;
            return std.mem.trim(u8, self.ast.tokenSlice(self.ast.nodeMainToken(params[0])), "\"");
        }
        return null;
    }

    fn varDeclNameOf(self: *const FsSem, vd: Ast.full.VarDecl) []const u8 {
        if (self.ast.tokenTag(vd.ast.mut_token + 1) != .identifier) return "";
        return self.ast.tokenSlice(vd.ast.mut_token + 1);
    }

    /// Analyze an imported file (cached). Null when unreadable or
    /// unparseable.
    pub fn analyzeImported(self: *FsSem, import_path: []const u8) !?*Analysis {
        if (self.cache.get(import_path)) |cached| return cached;

        const full = try std.fs.path.join(self.gpa, &.{ self.dir, import_path });
        defer self.gpa.free(full);
        const source_z = fsio.readFileAllocSentinel(self.gpa, full, 64 * 1024 * 1024) catch
            return null;
        defer self.gpa.free(source_z);

        const arena = try self.gpa.create(std.heap.ArenaAllocator);
        errdefer self.gpa.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        // The analysis and its string keys must outlive this function:
        // parse from an arena-owned copy of the source.
        const source_owned = try a.dupeSentinel(u8, source_z, 0);
        var ast = try std.zig.Ast.parse(a, source_owned, .{});
        const result = try analysis.analyze(a, &ast, source_owned, import_path);

        const entry = try self.gpa.create(Analysis);
        entry.* = .{ .arena = arena, .decl_index = result.decl_index };
        try self.cache.put(try self.gpa.dupe(u8, import_path), entry);
        return entry;
    }
};
