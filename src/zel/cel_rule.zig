//! Loader for `zel.Rule{ ... }` CEL rule files.
//!
//! Each rule file contains a single declaration:
//!
//!     zel.Rule{
//!       id: "fn-camel-case",
//!       target: "decl",
//!       severity: "warning",
//!       condition: node.kind == "fn" && node.name_case == "snake",
//!       message: "function '" + node.name + "' should be camelCase",
//!       include: ["src/**"],          // optional path globs
//!       exclude: ["src/vendor/**"],   // optional path globs
//!     }
//!
//! A file may instead contain a `zel.Disable` declaration, which turns off
//! an existing rule (typically a builtin) for specific paths:
//!
//!     zel.Disable{
//!       rule: "line-length",           // rule id, or a list of ids
//!       paths: ["vendor/**"],          // path globs (relative to .zel parent)
//!     }
//!
//! `id`, `target`, `severity`, `include`, and `exclude` must be literals.
//! `condition` must evaluate to bool, `message` to string. Include/exclude
//! globs are relative to the directory that contains the `.zel` folder the
//! rule was loaded from (for builtins they are unused).

const std = @import("std");
const cel = @import("cel");
const schema = @import("cel_schema.zig");
const sem = @import("sem.zig");

pub const TargetKind = schema.TargetKind;
pub const TargetMask = schema.TargetMask;
pub const Severity = schema.Severity;

pub const RuleOriginKind = enum(u8) {
    builtin,
    rules_file,
};

pub const RuleOrigin = struct {
    kind: RuleOriginKind,
    /// Path of the .cel file (display only).
    file_path: ?[]const u8 = null,
    /// Directory the include/exclude globs are relative to (the parent of
    /// the `.zel` directory). Null for builtins.
    root_dir: ?[]const u8 = null,
};

pub const SourcePos = struct {
    offset: usize,
    line: u32,
    column: u32,
};

pub const LoadErrorKind = enum(u8) {
    source_too_large,
    parse_error,
    invalid_declaration,
    duplicate_field,
    unknown_field,
    missing_field,
    invalid_metadata,
    invalid_target,
    unbound_identifier,
    unknown_function,
    unsupported_expression,
    type_mismatch,
    invalid_regex,
    limit_exceeded,
    compile_error,
};

/// A `zel.Disable{ ... }` declaration: turns a rule off for paths matching
/// any of the given globs.
pub const DisableRule = struct {
    rule_ids: []const []const u8,
    paths: []const []const u8,
    origin: RuleOrigin,
};

pub const LoadError = struct {
    kind: LoadErrorKind,
    message: []const u8,
    pos: SourcePos,
    end_pos: SourcePos,
};

pub const RuleMeta = struct {
    id: []const u8,
    targets: TargetMask,
    severity: Severity,
    include: []const []const u8,
    exclude: []const []const u8,
    origin: RuleOrigin,
    condition_pos: SourcePos,
    message_pos: SourcePos,
};

pub const EvalOutcome = union(enum) {
    no_match: void,
    match: []const u8,
    condition_error: []const u8,
    condition_type_error: []const u8,
    message_error: []const u8,
    message_type_error: []const u8,
    limit_error: []const u8,
};

const max_rule_source_bytes = 256 * 1024;
const max_ast_nodes = 4096;
const max_ast_depth = 64;
const max_comprehension_depth = 4;
const max_regex_pattern_bytes = 512;
const max_run_steps = 200_000;
const max_message_bytes = 2048;

pub const CompiledRule = struct {
    backing: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    source: []const u8,
    meta: RuleMeta,
    tree: cel.ast.Ast,
    condition_root: cel.ast.NodeIndex,
    message_root: cel.ast.NodeIndex,
    condition_prog: *cel.vm.Program,
    message_prog: *cel.vm.Program,

    pub fn deinit(self: *CompiledRule) void {
        self.arena.deinit();
        self.backing.destroy(self.arena);
    }

    pub fn evaluate(
        self: *const CompiledRule,
        eval_alloc: std.mem.Allocator,
        bindings: []const @import("cel_env.zig").Binding,
    ) std.mem.Allocator.Error!EvalOutcome {
        return evalPrograms(self.condition_prog, self.message_prog, eval_alloc, bindings);
    }
};

fn evalPrograms(
    condition_prog: *cel.vm.Program,
    message_prog: *cel.vm.Program,
    eval_alloc: std.mem.Allocator,
    bindings: []const @import("cel_env.zig").Binding,
) std.mem.Allocator.Error!EvalOutcome {
    const run_opts = cel.vm.RunOptions{
        .max_steps = max_run_steps,
    };
    const cond_res = condition_prog.run(eval_alloc, bindings, "", run_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BudgetExceeded => return .{ .limit_error = "condition exceeded the run-step budget" },
        error.Canceled => unreachable,
    };
    switch (cond_res) {
        .err => |msg| return .{ .condition_error = msg },
        .value => |v| switch (v) {
            .bool_t => |matched| {
                if (!matched) return .no_match;
            },
            else => {
                const msg = try std.fmt.allocPrint(
                    eval_alloc,
                    "condition must evaluate to bool, got {s}",
                    .{v.typeOf().name()},
                );
                return .{ .condition_type_error = msg };
            },
        },
    }

    const msg_res = message_prog.run(eval_alloc, bindings, "", run_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BudgetExceeded => return .{ .limit_error = "message exceeded the run-step budget" },
        error.Canceled => unreachable,
    };
    switch (msg_res) {
        .err => |msg| return .{ .message_error = msg },
        .value => |v| switch (v) {
            .string_t => |text| {
                if (text.len > max_message_bytes) {
                    return .{ .limit_error = "rule message exceeds maximum allowed length" };
                }
                return .{ .match = text };
            },
            else => {
                const msg = try std.fmt.allocPrint(
                    eval_alloc,
                    "message must evaluate to string, got {s}",
                    .{v.typeOf().name()},
                );
                return .{ .message_type_error = msg };
            },
        },
    }
}

pub const LoadResult = union(enum) {
    rule: CompiledRule,
    disable: struct {
        backing: std.mem.Allocator,
        arena: *std.heap.ArenaAllocator,
        info: DisableRule,

        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.backing.destroy(self.arena);
        }
    },
    err: struct {
        backing: std.mem.Allocator,
        arena: *std.heap.ArenaAllocator,
        info: LoadError,

        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.backing.destroy(self.arena);
        }
    },
};

pub fn offsetToPos(source: []const u8, raw_offset: usize) SourcePos {
    const offset = @min(raw_offset, source.len);
    var line: u32 = 1;
    var col: u32 = 1;
    var i: usize = 0;
    while (i < offset) : (i += 1) {
        if (source[i] == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    return .{ .offset = offset, .line = line, .column = col };
}

fn failLoad(
    backing: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    source: []const u8,
    kind: LoadErrorKind,
    offset: usize,
    end_offset: ?usize,
    comptime fmt: []const u8,
    args: anytype,
) std.mem.Allocator.Error!LoadResult {
    const msg = try std.fmt.allocPrint(arena.allocator(), fmt, args);
    const resolved_end = end_offset orelse (offset + 1);
    return .{
        .err = .{
            .backing = backing,
            .arena = arena,
            .info = .{
                .kind = kind,
                .message = msg,
                .pos = offsetToPos(source, offset),
                .end_pos = offsetToPos(source, resolved_end),
            },
        },
    };
}

pub fn load(
    backing: std.mem.Allocator,
    source: []const u8,
    origin: RuleOrigin,
) std.mem.Allocator.Error!LoadResult {
    const arena = try backing.create(std.heap.ArenaAllocator);
    errdefer backing.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();

    if (source.len > max_rule_source_bytes) {
        return failLoad(backing, arena, source, .source_too_large, 0, null, "rule source exceeds {d} bytes", .{max_rule_source_bytes});
    }

    const owned_source = try a.dupe(u8, source);
    const owned_origin = RuleOrigin{
        .kind = origin.kind,
        .file_path = if (origin.file_path) |p| try a.dupe(u8, p) else null,
        .root_dir = if (origin.root_dir) |p| try a.dupe(u8, p) else null,
    };

    const parsed = try cel.parser.parseSrc(a, owned_source, .{});
    const tree = switch (parsed) {
        .ok => |t| t,
        .err => |e| return failLoad(backing, arena, owned_source, .parse_error, e.pos, null, "{s}", .{e.msg}),
    };

    if (tree.nodes.len > max_ast_nodes) {
        return failLoad(backing, arena, owned_source, .limit_exceeded, 0, null, "rule AST exceeds maximum node limit ({d})", .{max_ast_nodes});
    }

    const root_node = tree.node(tree.root);
    if (root_node.kind != .struct_ or root_node.payload != .str) {
        return failLoad(backing, arena, owned_source, .invalid_declaration, root_node.start, root_node.end, "top-level rule declaration must be zel.Rule{{ ... }} or zel.Disable{{ ... }}", .{});
    }
    if (std.mem.eql(u8, root_node.payload.str, "zel.Disable")) {
        return loadDisable(backing, arena, a, owned_source, tree, origin);
    }
    if (!std.mem.eql(u8, root_node.payload.str, "zel.Rule")) {
        return failLoad(backing, arena, owned_source, .invalid_declaration, root_node.start, root_node.end, "top-level rule declaration must be zel.Rule{{ ... }} or zel.Disable{{ ... }}", .{});
    }

    const pairs = tree.children(tree.root);
    if (pairs.len % 2 != 0) {
        return failLoad(backing, arena, owned_source, .invalid_declaration, root_node.start, root_node.end, "malformed zel.Rule field list", .{});
    }

    var id_opt: ?[]const u8 = null;
    var targets_seen = false;
    var targets: TargetMask = .{};
    var severity_opt: ?Severity = null;
    var condition_root: ?cel.ast.NodeIndex = null;
    var message_root: ?cel.ast.NodeIndex = null;
    var include: []const []const u8 = &.{};
    var exclude: []const []const u8 = &.{};

    var idx: usize = 0;
    while (idx < pairs.len) : (idx += 2) {
        const key_node = tree.node(pairs[idx]);
        const val_idx = pairs[idx + 1];
        const val_node = tree.node(val_idx);

        if (key_node.kind != .string or key_node.payload != .str) {
            return failLoad(backing, arena, owned_source, .invalid_declaration, key_node.start, key_node.end, "expected field name identifier", .{});
        }
        const field_name = key_node.payload.str;

        if (std.mem.eql(u8, field_name, "id")) {
            if (id_opt != null) return failLoad(backing, arena, owned_source, .duplicate_field, key_node.start, key_node.end, "duplicate field 'id'", .{});
            if (val_node.kind != .string or val_node.payload != .str) {
                return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "'id' must be a string literal", .{});
            }
            if (!schema.isValidRuleId(val_node.payload.str)) {
                return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "invalid rule id '{s}'", .{val_node.payload.str});
            }
            id_opt = val_node.payload.str;
        } else if (std.mem.eql(u8, field_name, "target")) {
            if (targets_seen) return failLoad(backing, arena, owned_source, .duplicate_field, key_node.start, key_node.end, "duplicate field 'target'", .{});
            targets_seen = true;
            switch (val_node.kind) {
                .string => {
                    const kind = TargetKind.parse(val_node.payload.str) orelse {
                        return failLoad(backing, arena, owned_source, .invalid_target, val_node.start, val_node.end, "unknown target '{s}'", .{val_node.payload.str});
                    };
                    targets.insert(kind);
                },
                .list => {
                    const elems = tree.children(val_idx);
                    if (elems.len == 0) {
                        return failLoad(backing, arena, owned_source, .invalid_target, val_node.start, val_node.end, "'target' list must not be empty", .{});
                    }
                    for (elems) |elem_idx| {
                        const elem = tree.node(elem_idx);
                        if (elem.kind != .string or elem.payload != .str) {
                            return failLoad(backing, arena, owned_source, .invalid_target, elem.start, elem.end, "'target' list entries must be string literals", .{});
                        }
                        const kind = TargetKind.parse(elem.payload.str) orelse {
                            return failLoad(backing, arena, owned_source, .invalid_target, elem.start, elem.end, "unknown target '{s}'", .{elem.payload.str});
                        };
                        if (targets.contains(kind)) {
                            return failLoad(backing, arena, owned_source, .invalid_target, elem.start, elem.end, "duplicate target '{s}'", .{elem.payload.str});
                        }
                        targets.insert(kind);
                    }
                },
                else => {
                    return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "'target' must be a string literal or list of string literals", .{});
                },
            }
        } else if (std.mem.eql(u8, field_name, "severity")) {
            if (severity_opt != null) return failLoad(backing, arena, owned_source, .duplicate_field, key_node.start, key_node.end, "duplicate field 'severity'", .{});
            if (val_node.kind != .string or val_node.payload != .str) {
                return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "'severity' must be a string literal", .{});
            }
            severity_opt = Severity.parse(val_node.payload.str) orelse {
                return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "invalid severity '{s}'", .{val_node.payload.str});
            };
        } else if (std.mem.eql(u8, field_name, "condition")) {
            if (condition_root != null) return failLoad(backing, arena, owned_source, .duplicate_field, key_node.start, key_node.end, "duplicate field 'condition'", .{});
            condition_root = val_idx;
        } else if (std.mem.eql(u8, field_name, "message")) {
            if (message_root != null) return failLoad(backing, arena, owned_source, .duplicate_field, key_node.start, key_node.end, "duplicate field 'message'", .{});
            message_root = val_idx;
        } else if (std.mem.eql(u8, field_name, "include") or std.mem.eql(u8, field_name, "exclude")) {
            const is_include = std.mem.eql(u8, field_name, "include");
            const current: []const []const u8 = if (is_include) include else exclude;
            if (current.len > 0) {
                return failLoad(backing, arena, owned_source, .duplicate_field, key_node.start, key_node.end, "duplicate field '{s}'", .{field_name});
            }
            const globs = parseStringList(a, tree, val_idx) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "'{s}' must be a string literal or list of string literals", .{field_name}),
            };
            if (globs.len == 0) {
                return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "'{s}' must not be empty", .{field_name});
            }
            if (is_include) {
                include = globs;
            } else {
                exclude = globs;
            }
        } else {
            return failLoad(backing, arena, owned_source, .unknown_field, key_node.start, key_node.end, "unknown zel.Rule field '{s}'", .{field_name});
        }
    }

    const id = id_opt orelse return failLoad(backing, arena, owned_source, .missing_field, root_node.start, root_node.end, "missing required field 'id'", .{});
    if (!targets_seen or targets.count() == 0) return failLoad(backing, arena, owned_source, .missing_field, root_node.start, root_node.end, "missing required field 'target'", .{});
    const severity = severity_opt orelse return failLoad(backing, arena, owned_source, .missing_field, root_node.start, root_node.end, "missing required field 'severity'", .{});
    const cond_idx = condition_root orelse return failLoad(backing, arena, owned_source, .missing_field, root_node.start, root_node.end, "missing required field 'condition'", .{});
    const msg_idx = message_root orelse return failLoad(backing, arena, owned_source, .missing_field, root_node.start, root_node.end, "missing required field 'message'", .{});

    if (lintStaticRootType(tree, cond_idx, .bool_)) |err_info| {
        return failLoad(backing, arena, owned_source, err_info.kind, err_info.offset, err_info.end, "{s}", .{err_info.message});
    }
    if (lintStaticRootType(tree, msg_idx, .string_)) |err_info| {
        return failLoad(backing, arena, owned_source, err_info.kind, err_info.offset, err_info.end, "{s}", .{err_info.message});
    }

    var scopes = std.ArrayList([]const u8).empty;
    defer scopes.deinit(a);

    var linter = AstLinter{
        .alloc = a,
        .tree = tree,
        .scopes = &scopes,
    };
    if (try linter.checkExpr(cond_idx, 0, 0)) |err_info| {
        return failLoad(backing, arena, owned_source, err_info.kind, err_info.offset, err_info.end, "{s}", .{err_info.message});
    }
    if (try linter.checkExpr(msg_idx, 0, 0)) |err_info| {
        return failLoad(backing, arena, owned_source, err_info.kind, err_info.offset, err_info.end, "{s}", .{err_info.message});
    }

    const cond_tree = cel.ast.Ast{
        .nodes = tree.nodes,
        .child_table = tree.child_table,
        .root = cond_idx,
    };
    const msg_tree = cel.ast.Ast{
        .nodes = tree.nodes,
        .child_table = tree.child_table,
        .root = msg_idx,
    };

    const cond_prog = cel.vm.Compiler.compile(a, cond_tree, .{ .host = &sem.host_fns }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Compile => return failLoad(backing, arena, owned_source, .compile_error, tree.node(cond_idx).start, tree.node(cond_idx).end, "failed to compile condition expression", .{}),
    };
    const msg_prog = cel.vm.Compiler.compile(a, msg_tree, .{ .host = &sem.host_fns }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Compile => return failLoad(backing, arena, owned_source, .compile_error, tree.node(msg_idx).start, tree.node(msg_idx).end, "failed to compile message expression", .{}),
    };

    return .{
        .rule = .{
            .backing = backing,
            .arena = arena,
            .source = owned_source,
            .meta = .{
                .id = id,
                .targets = targets,
                .severity = severity,
                .include = include,
                .exclude = exclude,
                .origin = owned_origin,
                .condition_pos = offsetToPos(owned_source, tree.node(cond_idx).start),
                .message_pos = offsetToPos(owned_source, tree.node(msg_idx).start),
            },
            .tree = tree,
            .condition_root = cond_idx,
            .message_root = msg_idx,
            .condition_prog = cond_prog,
            .message_prog = msg_prog,
        },
    };
}

fn loadDisable(
    backing: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    a: std.mem.Allocator,
    owned_source: []const u8,
    tree: cel.ast.Ast,
    origin: RuleOrigin,
) std.mem.Allocator.Error!LoadResult {
    const pairs = tree.children(tree.root);
    if (pairs.len % 2 != 0) {
        return failLoad(backing, arena, owned_source, .invalid_declaration, tree.node(tree.root).start, tree.node(tree.root).end, "malformed zel.Disable field list", .{});
    }
    var rule_ids: []const []const u8 = &.{};
    var paths: []const []const u8 = &.{};
    var idx: usize = 0;
    while (idx < pairs.len) : (idx += 2) {
        const key_node = tree.node(pairs[idx]);
        const val_idx = pairs[idx + 1];
        const val_node = tree.node(val_idx);
        if (key_node.kind != .string or key_node.payload != .str) {
            return failLoad(backing, arena, owned_source, .invalid_declaration, key_node.start, key_node.end, "expected field name identifier", .{});
        }
        const field_name = key_node.payload.str;
        if (std.mem.eql(u8, field_name, "rule")) {
            if (rule_ids.len > 0) return failLoad(backing, arena, owned_source, .duplicate_field, key_node.start, key_node.end, "duplicate field 'rule'", .{});
            rule_ids = parseStringList(a, tree, val_idx) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "'rule' must be a string literal or list of string literals", .{}),
            };
            if (rule_ids.len == 0) {
                return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "'rule' must not be empty", .{});
            }
            for (rule_ids) |id| {
                if (!schema.isValidRuleId(id)) {
                    return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "invalid rule id '{s}'", .{id});
                }
            }
        } else if (std.mem.eql(u8, field_name, "paths")) {
            if (paths.len > 0) return failLoad(backing, arena, owned_source, .duplicate_field, key_node.start, key_node.end, "duplicate field 'paths'", .{});
            paths = parseStringList(a, tree, val_idx) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => return failLoad(backing, arena, owned_source, .invalid_metadata, val_node.start, val_node.end, "'paths' must be a string literal or list of string literals", .{}),
            };
            if (paths.len == 0) {
                return failLoad(backing, arena, owned_source, .missing_field, val_node.start, val_node.end, "'paths' must not be empty", .{});
            }
        } else {
            return failLoad(backing, arena, owned_source, .unknown_field, key_node.start, key_node.end, "unknown zel.Disable field '{s}'", .{field_name});
        }
    }
    if (rule_ids.len == 0) {
        return failLoad(backing, arena, owned_source, .missing_field, tree.node(tree.root).start, tree.node(tree.root).end, "missing required field 'rule'", .{});
    }
    if (paths.len == 0) {
        return failLoad(backing, arena, owned_source, .missing_field, tree.node(tree.root).start, tree.node(tree.root).end, "missing required field 'paths'", .{});
    }
    const owned_origin = RuleOrigin{
        .kind = origin.kind,
        .file_path = if (origin.file_path) |p| try a.dupe(u8, p) else null,
        .root_dir = if (origin.root_dir) |p| try a.dupe(u8, p) else null,
    };
    return .{
        .disable = .{
            .backing = backing,
            .arena = arena,
            .info = .{
                .rule_ids = rule_ids,
                .paths = paths,
                .origin = owned_origin,
            },
        },
    };
}

const StringListError = error{ OutOfMemory, Invalid };

fn parseStringList(
    a: std.mem.Allocator,
    tree: cel.ast.Ast,
    val_idx: cel.ast.NodeIndex,
) StringListError![]const []const u8 {
    switch (tree.node(val_idx).kind) {
        .string => {
            const items = try a.alloc([]const u8, 1);
            items[0] = tree.node(val_idx).payload.str;
            return items;
        },
        .list => {
            const elems = tree.children(val_idx);
            const items = try a.alloc([]const u8, elems.len);
            for (elems, 0..) |elem_idx, i| {
                const elem = tree.node(elem_idx);
                if (elem.kind != .string or elem.payload != .str) return error.Invalid;
                items[i] = elem.payload.str;
            }
            return items;
        },
        else => return error.Invalid,
    }
}

const LintErr = struct {
    kind: LoadErrorKind,
    offset: usize,
    end: usize,
    message: []const u8,
};

const ExpectedRootType = enum { bool_, string_ };

fn lintStaticRootType(tree: cel.ast.Ast, idx: cel.ast.NodeIndex, expected: ExpectedRootType) ?LintErr {
    const n = tree.node(idx);
    const is_literal = switch (n.kind) {
        .int, .uint, .double, .string, .bytes, .bool_, .null_, .list, .map => true,
        else => false,
    };
    if (!is_literal) return null;
    switch (expected) {
        .bool_ => if (n.kind != .bool_) {
            return .{
                .kind = .type_mismatch,
                .offset = n.start,
                .end = n.end,
                .message = "condition literal must be a bool",
            };
        },
        .string_ => if (n.kind != .string) {
            return .{
                .kind = .type_mismatch,
                .offset = n.start,
                .end = n.end,
                .message = "message literal must be a string",
            };
        },
    }
    return null;
}

const AstLinter = struct {
    alloc: std.mem.Allocator,
    tree: cel.ast.Ast,
    scopes: *std.ArrayList([]const u8),

    fn inScope(self: *const AstLinter, name: []const u8) bool {
        for (self.scopes.items) |v| {
            if (std.mem.eql(u8, v, name)) return true;
        }
        return false;
    }

    fn checkExpr(
        self: *AstLinter,
        idx: cel.ast.NodeIndex,
        depth: usize,
        comp_depth: usize,
    ) std.mem.Allocator.Error!?LintErr {
        const n = self.tree.node(idx);
        if (depth > max_ast_depth) {
            return .{
                .kind = .limit_exceeded,
                .offset = n.start,
                .end = n.end,
                .message = "expression nesting exceeds maximum allowed depth",
            };
        }

        switch (n.kind) {
            .int, .uint, .double, .string, .bytes, .bool_, .null_ => return null,
            .struct_ => {
                return .{
                    .kind = .unsupported_expression,
                    .offset = n.start,
                    .end = n.end,
                    .message = "message/struct construction is not supported inside rule expressions",
                };
            },
            .ident => {
                const name = n.payload.str;
                if (!n.flags.abs and self.inScope(name)) return null;
                if (schema.isDeclaredBinding(name)) return null;
                if (cel.stdlib.bareTypeDenotation(name) != null) return null;
                const msg = try std.fmt.allocPrint(self.alloc, "unbound identifier '{s}'", .{name});
                return .{
                    .kind = .unbound_identifier,
                    .offset = n.start,
                    .end = n.end,
                    .message = msg,
                };
            },
            .select => {
                const children = self.tree.children(idx);
                for (children) |c| {
                    if (try self.checkExpr(c, depth + 1, comp_depth)) |e| return e;
                }
                return null;
            },
            .call => {
                const fn_name = n.payload.str;
                const fn_id = cel.stdlib.fnIdFromName(fn_name);
                if (fn_id == .unknown and !sem.isSemFunction(fn_name)) {
                    const msg = try std.fmt.allocPrint(self.alloc, "unknown function '{s}'", .{fn_name});
                    return .{
                        .kind = .unknown_function,
                        .offset = n.start,
                        .end = n.end,
                        .message = msg,
                    };
                }
                const children = self.tree.children(idx);
                if (fn_id == .matches and children.len == 2) {
                    const pat_node = self.tree.node(children[1]);
                    if (pat_node.kind == .string and pat_node.payload == .str) {
                        const pat = pat_node.payload.str;
                        if (pat.len > max_regex_pattern_bytes) {
                            return .{
                                .kind = .limit_exceeded,
                                .offset = pat_node.start,
                                .end = pat_node.end,
                                .message = "regex pattern exceeds maximum allowed length",
                            };
                        }
                        var re = cel.regex.Regex.compile(self.alloc, pat) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.InvalidPattern => return .{
                                .kind = .invalid_regex,
                                .offset = pat_node.start,
                                .end = pat_node.end,
                                .message = "invalid regular expression pattern",
                            },
                            error.TooComplex => return .{
                                .kind = .limit_exceeded,
                                .offset = pat_node.start,
                                .end = pat_node.end,
                                .message = "regular expression exceeds complexity limit",
                            },
                        };
                        re.deinit(self.alloc);
                    }
                }
                for (children) |c| {
                    if (try self.checkExpr(c, depth + 1, comp_depth)) |e| return e;
                }
                return null;
            },
            .not, .neg, .and_, .or_, .ternary, .list, .map => {
                const children = self.tree.children(idx);
                for (children) |c| {
                    if (try self.checkExpr(c, depth + 1, comp_depth)) |e| return e;
                }
                return null;
            },
            .macro => {
                if (comp_depth + 1 > max_comprehension_depth) {
                    return .{
                        .kind = .limit_exceeded,
                        .offset = n.start,
                        .end = n.end,
                        .message = "comprehension nesting exceeds maximum allowed depth",
                    };
                }
                const children = self.tree.children(idx);
                if (children.len < 3) {
                    return .{
                        .kind = .unsupported_expression,
                        .offset = n.start,
                        .end = n.end,
                        .message = "malformed comprehension macro",
                    };
                }
                const iter_node = self.tree.node(children[0]);
                const range_idx = children[1];
                if (try self.checkExpr(range_idx, depth + 1, comp_depth)) |e| return e;

                try self.scopes.append(self.alloc, iter_node.payload.str);
                defer _ = self.scopes.pop();

                for (children[2..]) |body_idx| {
                    if (try self.checkExpr(body_idx, depth + 1, comp_depth + 1)) |e| return e;
                }
                return null;
            },
        }
    }
};
