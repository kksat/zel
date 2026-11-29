//! Lint driver: discovers files, loads rules (builtin + `.zel/rules/`),
//! evaluates CEL rules against analyzed targets, applies noqa suppression,
//! and produces diagnostics.

const std = @import("std");
const cel = @import("cel");
const cel_rule = @import("cel_rule.zig");
const cel_env = @import("cel_env.zig");
const schema = @import("cel_schema.zig");
const analysis = @import("analysis.zig");
const suppress = @import("suppress.zig");
const glob = @import("glob.zig");
const builtins = @import("builtins.zig");
const fsio = @import("fsio.zig");
const sem = @import("sem.zig");

pub const Diagnostic = struct {
    path: []const u8,
    line: u32,
    column: u32,
    severity: schema.Severity,
    rule_id: []const u8,
    message: []const u8,
};

pub const RuleFileError = struct {
    file_path: []const u8,
    line: u32,
    column: u32,
    message: []const u8,
};

pub const ActiveRule = struct {
    compiled: cel_rule.CompiledRule,
    /// Directory the include/exclude globs are relative to. Null for
    /// builtins (they apply everywhere).
    root_dir: ?[]const u8,
};

const DisableEntry = struct {
    rule_ids: []const []const u8,
    paths: []const []const u8,
    root_dir: []const u8,
};

pub const RuleSet = struct {
    backing: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    builtin_rules: []ActiveRule,
    /// Absolute `.zel` parent dir -> rules loaded from its rules/ folder.
    dir_cache: std.StringHashMap([]ActiveRule),
    disables: std.ArrayList(DisableEntry),
    errors: std.ArrayList(RuleFileError),
    seen_ids: std.StringHashMap(void),

    pub fn init(backing: std.mem.Allocator) !*RuleSet {
        const arena = try backing.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(backing);
        const self = try arena.allocator().create(RuleSet);
        self.* = .{
            .backing = backing,
            .arena = arena,
            .builtin_rules = &.{},
            .dir_cache = std.StringHashMap([]ActiveRule).init(arena.allocator()),
            .disables = .empty,
            .errors = .empty,
            .seen_ids = std.StringHashMap(void).init(arena.allocator()),
        };
        try self.loadBuiltins();
        return self;
    }

    pub fn deinit(self: *RuleSet) void {
        const arena = self.arena;
        const backing = self.backing;
        arena.deinit();
        backing.destroy(arena);
    }

    fn a(self: *RuleSet) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn loadBuiltins(self: *RuleSet) !void {
        var rules = std.ArrayList(ActiveRule).empty;
        for (builtins.all) |b| {
            var res = try cel_rule.load(self.backing, b.source, .{ .kind = .builtin, .file_path = b.name });
            switch (res) {
                .rule => |*compiled| {
                    const id = compiled.meta.id;
                    if (self.seen_ids.contains(id)) {
                        compiled.deinit();
                        continue;
                    }
                    try self.seen_ids.put(id, {});
                    try rules.append(self.a(), .{ .compiled = compiled.*, .root_dir = null });
                },
                .disable => |*d| d.deinit(),
                .err => |*e| {
                    defer e.deinit();
                    try self.errors.append(self.a(), .{
                        .file_path = b.name,
                        .line = e.info.pos.line,
                        .column = e.info.pos.column,
                        .message = try self.a().dupe(u8, e.info.message),
                    });
                },
            }
        }
        self.builtin_rules = try rules.toOwnedSlice(self.a());
    }

    /// Load `.zel/rules/*.cel` from `zel_parent` (the directory containing
    /// the `.zel` folder). Results are cached per directory.
    fn loadRulesDir(self: *RuleSet, zel_parent: []const u8) ![]const ActiveRule {
        if (self.dir_cache.get(zel_parent)) |cached| return cached;

        var rules = std.ArrayList(ActiveRule).empty;
        const rules_dir_path = try std.fs.path.join(self.a(), &.{ zel_parent, ".zel", "rules" });
        var dir = std.Io.Dir.openDirAbsolute(fsio.get(), rules_dir_path, .{ .iterate = true }) catch {
            try self.dir_cache.put(try self.a().dupe(u8, zel_parent), &.{});
            return &.{};
        };
        defer dir.close(fsio.get());

        // Collect and sort .cel file names for deterministic order.
        var names = std.ArrayList([]const u8).empty;
        var it = dir.iterate();
        while (it.next(fsio.get()) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".cel")) continue;
            try names.append(self.a(), try self.a().dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, lessThanString);

        for (names.items) |name| {
            const full = try std.fs.path.join(self.a(), &.{ rules_dir_path, name });
            const display = try std.fs.path.join(self.a(), &.{ zel_parent, ".zel", "rules", name });
            const source = fsio.readFileAllocSentinel(self.a(), full, 4 * 1024 * 1024) catch |err| {
                try self.errors.append(self.a(), .{
                    .file_path = display,
                    .line = 1,
                    .column = 1,
                    .message = try std.fmt.allocPrint(self.a(), "failed to read rule file: {s}", .{@errorName(err)}),
                });
                continue;
            };
            var res = try cel_rule.load(self.backing, source, .{
                .kind = .rules_file,
                .file_path = display,
                .root_dir = zel_parent,
            });
            switch (res) {
                .rule => |*compiled| {
                    const id = compiled.meta.id;
                    if (self.seen_ids.contains(id)) {
                        compiled.deinit();
                        try self.errors.append(self.a(), .{
                            .file_path = display,
                            .line = compiled.meta.condition_pos.line,
                            .column = compiled.meta.condition_pos.column,
                            .message = try std.fmt.allocPrint(self.a(), "duplicate rule id '{s}'", .{id}),
                        });
                        continue;
                    }
                    try self.seen_ids.put(id, {});
                    try rules.append(self.a(), .{
                        .compiled = compiled.*,
                        .root_dir = try self.a().dupe(u8, zel_parent),
                    });
                },
                .disable => |*d| {
                    defer d.deinit();
                    // Copy the id/path lists: d's arena is freed below.
                    var ids = try self.a().alloc([]const u8, d.info.rule_ids.len);
                    for (d.info.rule_ids, 0..) |id, i| ids[i] = try self.a().dupe(u8, id);
                    var paths = try self.a().alloc([]const u8, d.info.paths.len);
                    for (d.info.paths, 0..) |p, i| paths[i] = try self.a().dupe(u8, p);
                    try self.disables.append(self.a(), .{
                        .rule_ids = ids,
                        .paths = paths,
                        .root_dir = try self.a().dupe(u8, zel_parent),
                    });
                },
                .err => |*e| {
                    defer e.deinit();
                    try self.errors.append(self.a(), .{
                        .file_path = display,
                        .line = e.info.pos.line,
                        .column = e.info.pos.column,
                        .message = try self.a().dupe(u8, e.info.message),
                    });
                },
            }
        }
        const owned = try rules.toOwnedSlice(self.a());
        try self.dir_cache.put(try self.a().dupe(u8, zel_parent), owned);
        return owned;
    }

    /// All rules applicable to `abs_path`: builtins plus custom rules from
    /// every `.zel/rules` directory at or above the file, filtered by
    /// include/exclude globs and zel.Disable entries.
    pub fn rulesForFile(self: *RuleSet, alloc: std.mem.Allocator, abs_path: []const u8) ![]const ActiveRule {
        var result = std.ArrayList(ActiveRule).empty;

        // Ancestors from filesystem root down to the file's directory.
        var ancestors = std.ArrayList([]const u8).empty;
        var dir = try alloc.dupe(u8, std.fs.path.dirname(abs_path) orelse "/");
        try ancestors.append(alloc, dir);
        while (std.fs.path.dirname(dir)) |parent| {
            if (std.mem.eql(u8, parent, dir)) break;
            dir = try alloc.dupe(u8, parent);
            try ancestors.append(alloc, dir);
        }
        std.mem.reverse([]const u8, ancestors.items);

        for (ancestors.items) |zel_parent| {
            const rules = try self.loadRulesDir(zel_parent);
            for (rules) |rule| {
                if (self.isDisabledFor(abs_path, rule.compiled.meta.id)) continue;
                if (!self.pathMatches(abs_path, rule.root_dir.?, rule.compiled.meta.include, rule.compiled.meta.exclude)) continue;
                try result.append(alloc, rule);
            }
        }
        for (self.builtin_rules) |rule| {
            if (self.isDisabledFor(abs_path, rule.compiled.meta.id)) continue;
            try result.append(alloc, rule);
        }
        return result.toOwnedSlice(alloc);
    }

    fn isDisabledFor(self: *RuleSet, abs_path: []const u8, rule_id: []const u8) bool {
        for (self.disables.items) |d| {
            for (d.rule_ids) |id| {
                if (!std.mem.eql(u8, id, rule_id)) continue;
                if (self.pathMatches(abs_path, d.root_dir, d.paths, &.{})) return true;
            }
        }
        return false;
    }

    fn pathMatches(self: *RuleSet, abs_path: []const u8, root_dir: []const u8, include: []const []const u8, exclude: []const []const u8) bool {
        _ = self;
        // Relative path from the rule root.
        const rel = if (std.mem.startsWith(u8, abs_path, root_dir))
            abs_path[root_dir.len..]
        else
            abs_path;
        const rel_trimmed = std.mem.trim(u8, rel, "/");
        if (rel_trimmed.len == 0) return false;
        for (exclude) |pattern| {
            if (glob.matches(pattern, rel_trimmed)) return false;
        }
        if (include.len == 0) return true;
        for (include) |pattern| {
            if (glob.matches(pattern, rel_trimmed)) return true;
        }
        return false;
    }
};

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// ---------------------------------------------------------------------------
// File discovery

pub const CollectError = error{ PathNotFound, OutOfMemory };

pub fn collectZigFiles(alloc: std.mem.Allocator, roots: []const []const u8) CollectError![][]const u8 {
    var files = std.ArrayList([]const u8).empty;
    for (roots) |root| {
        const abs = fsio.realpathAlloc(alloc, root) catch |err| switch (err) {
            error.FileNotFound => {
                std.debug.print("zel: path not found: {s}\n", .{root});
                return error.PathNotFound;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.debug.print("zel: cannot resolve path {s}: {s}\n", .{ root, @errorName(err) });
                return error.PathNotFound;
            },
        };
        const stat = fsio.cwd().statFile(fsio.get(), abs, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                std.debug.print("zel: path not found: {s}\n", .{root});
                return error.PathNotFound;
            },
            else => {
                std.debug.print("zel: cannot stat {s}: {s}\n", .{ root, @errorName(err) });
                return error.PathNotFound;
            },
        };
        if (stat.kind == .directory) {
            try walkDir(alloc, abs, &files);
        } else {
            if (std.mem.endsWith(u8, abs, ".zig")) {
                try files.append(alloc, abs);
            }
        }
    }
    std.mem.sort([]const u8, files.items, {}, lessThanString);
    return files.toOwnedSlice(alloc);
}

fn walkDir(alloc: std.mem.Allocator, abs_dir: []const u8, files: *std.ArrayList([]const u8)) !void {
    var dir = std.Io.Dir.openDirAbsolute(fsio.get(), abs_dir, .{ .iterate = true }) catch return;
    defer dir.close(fsio.get());
    var it = dir.iterate();
    while (it.next(fsio.get()) catch null) |entry| {
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, "zig-cache") or std.mem.eql(u8, entry.name, "zig-out") or
            std.mem.eql(u8, entry.name, "node_modules") or std.mem.eql(u8, entry.name, "vendor"))
        {
            continue;
        }
        const child = try std.fs.path.join(alloc, &.{ abs_dir, entry.name });
        switch (entry.kind) {
            .directory => try walkDir(alloc, child, files),
            .file => {
                if (std.mem.endsWith(u8, entry.name, ".zig")) {
                    try files.append(alloc, child);
                }
            },
            else => {},
        }
    }
}

// ---------------------------------------------------------------------------
// Per-file linting

/// Analyze an already-parsed tree and evaluate all applicable rules.
/// Shared by the headless CLI and the language-server glue: the caller
/// owns parsing (and, in the server, supplies ZLS's tree).
pub fn lintTree(
    gpa: std.mem.Allocator,
    out_alloc: std.mem.Allocator,
    ruleset: *RuleSet,
    ast: *std.zig.Ast,
    source: [:0]const u8,
    abs_path: []const u8,
    display_path: []const u8,
    sem_host: ?sem.SemHost,
) ![]Diagnostic {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const rules = try ruleset.rulesForFile(alloc, abs_path);
    const result = try analysis.analyze(alloc, ast, source, display_path);

    // sem surface: evaluation-scoped (docs/adr/0002). Evaluation is
    // serialized: the server glue holds a mutex across this call, the
    // CLI is single-threaded.
    var sem_cur: sem.Current = undefined;
    if (sem_host) |h| sem.begin(h, result.sem_nodes, &sem_cur);
    defer if (sem_host != null) sem.end();

    var diagnostics = std.ArrayList(Diagnostic).empty;

    for (result.targets) |target| {
        if (diagnostics.items.len >= 1000) break;
        var eval_arena = std.heap.ArenaAllocator.init(gpa);
        defer eval_arena.deinit();
        const ea = eval_arena.allocator();

        const location = try (cel_env.LocationValue{
            .path = display_path,
            .line = target.line,
            .column = target.column,
        }).toCel(ea);
        const bindings = cel_env.makeBindings(target.node, location, result.document);

        for (rules) |rule| {
            if (!rule.compiled.meta.targets.contains(target.kind)) continue;
            if (sem_host != null) sem.resetBudget();
            const outcome = try rule.compiled.evaluate(ea, &bindings);
            switch (outcome) {
                .match => |msg| {
                    try diagnostics.append(alloc, .{
                        .path = display_path,
                        .line = target.line,
                        .column = target.column,
                        .severity = rule.compiled.meta.severity,
                        .rule_id = rule.compiled.meta.id,
                        .message = try alloc.dupe(u8, msg),
                    });
                },
                .condition_error, .condition_type_error, .message_error, .message_type_error, .limit_error => |msg| {
                    try ruleset.errors.append(ruleset.a(), .{
                        .file_path = rule.compiled.meta.origin.file_path orelse rule.compiled.meta.id,
                        .line = target.line,
                        .column = target.column,
                        .message = try std.fmt.allocPrint(ruleset.a(), "rule '{s}' failed on {s}: {s}", .{ rule.compiled.meta.id, display_path, msg }),
                    });
                },
                .no_match => {},
            }
        }
    }

    // noqa suppression.
    const sup = try suppress.scan(alloc, source);
    var kept = std.ArrayList(Diagnostic).empty;
    for (diagnostics.items) |diag| {
        if (suppress.isSuppressed(&sup, diag.line, diag.rule_id)) continue;
        try kept.append(alloc, diag);
    }

    std.mem.sort(Diagnostic, kept.items, {}, diagnosticLessThan);
    // Copy into the caller's allocator: the analysis arena is freed on
    // return.
    var final = std.ArrayList(Diagnostic).empty;
    for (kept.items) |d| {
        try final.append(out_alloc, .{
            .path = try out_alloc.dupe(u8, d.path),
            .line = d.line,
            .column = d.column,
            .severity = d.severity,
            .rule_id = try out_alloc.dupe(u8, d.rule_id),
            .message = try out_alloc.dupe(u8, d.message),
        });
    }
    return final.toOwnedSlice(out_alloc);
}

pub fn lintFile(
    gpa: std.mem.Allocator,
    out_alloc: std.mem.Allocator,
    ruleset: *RuleSet,
    abs_path: []const u8,
    display_path: []const u8,
) ![]Diagnostic {
    const source_z = fsio.readFileAllocSentinel(gpa, abs_path, 64 * 1024 * 1024) catch |err| switch (err) {
        error.IsDir => return &.{},
        else => return err,
    };
    defer gpa.free(source_z);

    var ast = try std.zig.Ast.parse(gpa, source_z, .{});
    defer ast.deinit(gpa);

    // Filesystem-backed sem host (import resolution, cross-file
    // deprecation) for the headless path.
    var fs_sem = @import("sem_fs.zig").FsSem.init(gpa, &ast, std.fs.path.dirname(abs_path) orelse ".");
    defer fs_sem.deinit();

    return lintTree(gpa, out_alloc, ruleset, &ast, source_z, abs_path, display_path, fs_sem.host());
}

fn diagnosticLessThan(_: void, a: Diagnostic, b: Diagnostic) bool {
    if (a.line != b.line) return a.line < b.line;
    if (a.column != b.column) return a.column < b.column;
    return std.mem.lessThan(u8, a.rule_id, b.rule_id);
}
