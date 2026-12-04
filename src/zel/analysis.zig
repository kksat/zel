//! Zig AST analysis: turns a parsed `std.zig.Ast` into CEL-evaluable facts.
//!
//! The linter evaluates CEL rules against five kinds of targets:
//!   - `file`  : one node per file (the same map is bound as `document`)
//!   - `line`  : one node per source line
//!   - `decl`  : one node per declaration (container members, locals, fields)
//!   - `call`  : one node per call expression (including `@import`)
//!   - `expr`  : one node per interesting expression (catch, `return try`,
//!               `try`, `@as`, `@This()`, typed struct inits, field access,
//!               switch with duplicate cases)
//!
//! Mechanical facts (identifier reference counts, alias expansion, name
//! casing classification, doc-comment collection) are computed here; rule
//! policy lives in the CEL rule files.
//!
//! The generic child-node extraction follows the documented
//! `std.zig.Ast.Node` data layouts (adapted from the MIT-licensed
//! github.com/DonIsaac/zlint visitor).

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const cel = @import("cel");
const env = @import("cel_env.zig");
const schema = @import("cel_schema.zig");

const Value = cel.value.Value;
const MapBuilder = env.MapBuilder;

pub const Target = struct {
    kind: schema.TargetKind,
    node: Value,
    line: u32,
    column: u32,
};

pub const Analysis = struct {
    targets: []Target,
    document: Value,
    has_parse_errors: bool,
    /// AST node index per target handle (the sem surface's node table,
    /// docs/adr/0002). Handles are evaluation-scoped: valid only while
    /// the matching lintTree evaluation runs.
    sem_nodes: []const usize,
    /// File-scope declarations of the analyzed file, for cross-file
    /// resolution (sem.decl_of).
    decl_index: std.StringHashMap(DeclInfo),
};

const ParamFact = struct {
    name: []const u8,
    type_text: []const u8,
    position: i64,
    is_comptime: bool,
};

const ArgFact = struct {
    kind: []const u8,
    text: []const u8,
    type_name: []const u8,
    has_placeholders: bool,
    call_callee: []const u8,
    call_arg_texts: []const []const u8,
};

const DeclFact = struct {
    kind: []const u8, // fn | const | var | test | usingnamespace | field
    name: []const u8,
    name_case: []const u8,
    is_pub: bool,
    is_export: bool,
    is_extern: bool,
    is_comptime: bool,
    is_container_level: bool,
    is_discard: bool,
    has_doc: bool,
    doc: []const u8,
    doc_deprecated: bool,
    references: i64,
    init_kind: []const u8,
    import_path: []const u8,
    init_type_name: []const u8,
    has_type_annotation: bool,
    type_annotation: []const u8,
    params: []ParamFact,
    return_type: []const u8,
    returns_type: bool,
    has_error_union_return: bool,
    is_type_decl: bool,
    container_kind: []const u8,
    container_name: []const u8,
    assignments: []const []const u8,
    body_has_try: bool,
    body_has_catch: bool,
    body_has_error_literal: bool,
    body_has_return_call: bool,
    body_calls: []const []const u8,
    private_types: []const []const u8,
    private_error_sets: []const []const u8,
    import_prev_path: []const u8,
    import_section: i64,
    import_prev_section: i64,
    line: u32,
    column: u32,
    // sem surface + unsafe-undefined facts
    /// AST node index (handle target, docs/adr/0002).
    node: usize = 0,
    in_test: bool = false,
    /// A `SAFETY:` comment sits on the line above (zlint unsafe-undefined
    /// exemption).
    has_safety_comment: bool = false,
    /// Name of the enclosing function for body-local declarations.
    enclosing_fn_name: []const u8 = "",
    /// True when the declaration's initializer is or aliases a function value
    /// (e.g. `struct { fn run(...) ... }.run`, `mod.camelFn`, local `fn` alias,
    /// or function-pointer typed binding).
    init_is_fn: bool = false,
    /// True for a function-local `= undefined` declaration whose first use in
    /// the enclosing function body takes its address (`&x`) or calls an
    /// in-place initializer (`x.init(...)`), before any plain read.
    addr_taken_before_read: bool = false,
};

const CallFact = struct {
    callee: []const u8,
    callee_raw: []const u8,
    args: []ArgFact,
    in_test: bool,
    in_defer: bool,
    is_discarded: bool,
    alias_available: bool,
    alias: []const u8,
    callee_doc_deprecated: bool,
    is_top_level_init: bool,
    line: u32,
    column: u32,
    /// AST node index (handle target, docs/adr/0002).
    node: usize = 0,
};

const ExprFact = struct {
    kind: []const u8, // catch | return_try | try | as_cast | this | typed_init | field_access | switch
    line: u32,
    column: u32,
    // catch
    has_payload: bool = false,
    body_kind: []const u8 = "",
    in_defer: bool = false,
    /// Member name of the caught expression's callee when it is a
    /// `x.method(..)` call (writer-error suppression, zlint
    /// suppressed-errors).
    caught_call_member: []const u8 = "",
    // try
    in_error_fn: bool = false,
    // as_cast
    type_name: []const u8 = "",
    operand_kind: []const u8 = "",
    operand_type_name: []const u8 = "",
    context: []const u8 = "",
    context_type: []const u8 = "",
    // this
    is_alias_init: bool = false,
    // field_access
    receiver: []const u8 = "",
    member: []const u8 = "",
    receiver_type: []const u8 = "",
    member_is_decl: bool = false,
    // switch
    duplicate_case_items: []const []const u8 = &.{},
    // return (must-return-ref / returned-stack-reference)
    /// AST node index (handle target, docs/adr/0002).
    node: usize = 0,
    in_test: bool = false,
    /// For `return a.b.c`: the rightmost identifier of the object
    /// expression ("b" for a.b.c). Empty when the returned expression is
    /// not a member access.
    member_object: []const u8 = "",
    /// `return &x` where x is declared in the enclosing function body.
    address_of_local: bool = false,
    /// `return x[..]` where x is declared in the enclosing function body.
    slice_of_local: bool = false,
    /// The enclosing function's return type is pointer-like (ptr, slice,
    /// optional/error-union wrapped, or a user type name).
    fn_returns_pointer: bool = false,
    /// The enclosing function's return type names a type that records its
    /// allocation size (zlint must-return-ref types_to_check).
    fn_returns_capacity_type: bool = false,
};

const LineFact = struct {
    number: i64,
    length: i64,
    text: []const u8,
    is_blank: bool,
    indent: i64,
};

const UndefLocal = struct {
    name: []const u8,
    decl_fact_idx: usize,
    resolved: bool = false,
};

const FnBodyState = struct {
    assignments: std.ArrayList([]const u8),
    calls: std.ArrayList([]const u8),
    has_try: bool = false,
    has_catch: bool = false,
    has_error_literal: bool = false,
    has_return_call: bool = false,
    fn_name: []const u8 = "",
    fn_return_type: []const u8 = "",
    returns_pointer: bool = false,
    returns_capacity_type: bool = false,
    /// Names declared as locals inside the function body (params and
    /// container-level decls excluded) — used by
    /// returned-stack-reference.
    locals: std.ArrayList([]const u8) = .empty,
    /// Function-local `= undefined` decls awaiting their first use.
    undef_locals: std.ArrayList(UndefLocal) = .empty,
};

pub const DeclInfo = struct {
    name: []const u8,
    kind: []const u8,
    is_pub: bool,
    is_type_decl: bool,
    init_kind: []const u8,
    doc_deprecated: bool,
    import_path: []const u8,
    has_error_union_return: bool,
    /// For fn members: the first parameter's name and type text, used to
    /// distinguish methods (self receiver) from static functions.
    first_param_name: []const u8 = "",
    first_param_type: []const u8 = "",
};

const TypeMembers = struct {
    decls: std.StringHashMap(void),
    fields: std.StringHashMap(void),
    infos: std.StringHashMap(DeclInfo),
};

const Ctx = struct {
    container_kind: []const u8 = "file",
    container_name: []const u8 = "",
    fn_return_type: []const u8 = "",
    fn_has_error_union: bool = false,
    in_test: bool = false,
    in_defer: bool = false,
    is_container_level: bool = true,
};

const StmtCtx = struct {
    kind: enum { none, return_stmt, var_init, arg } = .none,
    context_type: []const u8 = "",
};

pub fn analyze(
    alloc: std.mem.Allocator, // arena
    ast: *const Ast,
    source: []const u8,
    display_path: []const u8,
) !Analysis {
    var w = Walker{
        .alloc = alloc,
        .ast = ast,
        .source = source,
        .ident_counts = std.StringHashMap(u32).init(alloc),
        .aliases = std.StringHashMap([]const u8).init(alloc),
        .file_decls = std.StringHashMap(DeclInfo).init(alloc),
        .type_members = std.StringHashMap(*TypeMembers).init(alloc),
        .local_types = std.StringHashMap([]const u8).init(alloc),
        .top_level_import_nodes = std.AutoHashMap(Node.Index, void).init(alloc),
        .decl_facts = .empty,
        .call_facts = .empty,
        .expr_facts = .empty,
        .import_names = .empty,
        .import_paths = .empty,
        .import_sections = .empty,
        .import_prev = .empty,
    };

    // Count identifier token occurrences (for reference counting).
    var ti: TokenIndex = 0;
    while (ti < ast.tokens.len) : (ti += 1) {
        if (ast.tokenTag(ti) != .identifier) continue;
        const slice = ast.tokenSlice(ti);
        const gop = try w.ident_counts.getOrPut(slice);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }

    // Pass A: register file-scope declarations, aliases, imports and
    // container member tables.
    try w.registerRoot();

    // Pass B: full walk emitting targets.
    try w.walkRoot();

    // Build targets.
    var targets = std.ArrayList(Target).empty;
    var sem_nodes = std.ArrayList(usize).empty;
    const document = try w.buildDocument(display_path);
    try targets.append(alloc, .{
        .kind = .file,
        .node = document,
        .line = 1,
        .column = 1,
    });
    for (w.decl_facts.items) |fact| {
        const handle: i64 = @intCast(sem_nodes.items.len);
        try sem_nodes.append(alloc, fact.node);
        try targets.append(alloc, .{
            .kind = .decl,
            .node = try declFactToCel(alloc, fact, handle),
            .line = fact.line,
            .column = fact.column,
        });
    }
    for (w.call_facts.items) |fact| {
        const handle: i64 = @intCast(sem_nodes.items.len);
        try sem_nodes.append(alloc, fact.node);
        try targets.append(alloc, .{
            .kind = .call,
            .node = try callFactToCel(alloc, fact, handle),
            .line = fact.line,
            .column = fact.column,
        });
    }
    for (w.expr_facts.items) |fact| {
        const handle: i64 = @intCast(sem_nodes.items.len);
        try sem_nodes.append(alloc, fact.node);
        try targets.append(alloc, .{
            .kind = .expr,
            .node = try exprFactToCel(alloc, fact, handle),
            .line = fact.line,
            .column = fact.column,
        });
    }
    // Line targets.
    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line_text| {
        line_no += 1;
        var indent: i64 = 0;
        while (indent < line_text.len and line_text[@intCast(indent)] == ' ') indent += 1;
        const fact = LineFact{
            .number = @intCast(line_no),
            .length = @intCast(line_text.len),
            .text = line_text,
            .is_blank = std.mem.trim(u8, line_text, " \t\r").len == 0,
            .indent = indent,
        };
        try targets.append(alloc, .{
            .kind = .line,
            .node = try lineFactToCel(alloc, fact),
            .line = @intCast(line_no),
            .column = 1,
        });
    }

    return .{
        .targets = try targets.toOwnedSlice(alloc),
        .document = document,
        .has_parse_errors = ast.errors.len > 0,
        .sem_nodes = try sem_nodes.toOwnedSlice(alloc),
        .decl_index = w.file_decls,
    };
}

// ---------------------------------------------------------------------------
// Case classification

/// Types that record their allocation size; returning a copy of a member
/// of one of these types can leak (zlint must-return-ref).
const capacity_types = [_][]const u8{
    "ArenaAllocator",
    "ArrayList",
    "ArrayListUnmanaged",
    "Managed",
    "AlignedManaged",
    "Aligned",
    "ArrayListAligned",
    "ArrayListAlignedUnmanaged",
    "AutoArrayHashMap",
    "AutoArrayHashMapUnmanaged",
    "MultiArrayList",
    "MultiArrayListUnmanaged",
    "AutoHashMap",
    "AutoHashMapUnmanaged",
    "HashMap",
    "HashMapUnmanaged",
    "StringHashMap",
    "StringHashMapUnmanaged",
};

fn isCapacityType(name: []const u8) bool {
    for (capacity_types) |t| {
        if (std.mem.eql(u8, t, name)) return true;
    }
    return false;
}

/// Whether a return-type text is pointer-like enough to care about
/// returning stack references (zlint returned-stack-reference): pointers,
/// slices, optional/error-union wrapped pointers, or a user type name
/// (which may contain pointer fields).
fn returnsPointerLike(return_type: []const u8) bool {
    var t = std.mem.trim(u8, return_type, " \t");
    if (std.mem.lastIndexOfScalar(u8, t, '!')) |i| t = std.mem.trim(u8, t[i + 1 ..], " \t");
    while (t.len > 0 and t[0] == '?') t = std.mem.trim(u8, t[1..], " \t");
    if (t.len == 0) return false;
    if (t[0] == '*') return true;
    if (t[0] == '[') return true;
    if (std.ascii.isUpper(t[0])) return true;
    return false;
}

pub fn classifyCase(name: []const u8) []const u8 {
    if (name.len == 0) return "empty";
    if (name.len == 1) {
        return if (std.ascii.isAlphabetic(name[0])) "single" else "other";
    }
    var has_upper = false;
    var has_lower = false;
    var has_us = false;
    for (name) |c| {
        if (std.ascii.isUpper(c)) has_upper = true;
        if (std.ascii.isLower(c)) has_lower = true;
        if (c == '_') has_us = true;
    }
    if (!has_upper and !has_lower) {
        return if (has_us) "snake" else "other";
    }
    const first_upper = std.ascii.isUpper(name[0]);
    const first_lower = std.ascii.isLower(name[0]);
    if (first_upper) {
        if (has_us) return "other";
        if (has_lower) return "pascal";
        return "screaming";
    }
    if (first_lower) {
        if (has_upper) return "camel";
        if (has_us) return "snake";
        return "lower";
    }
    return "other";
}

// ---------------------------------------------------------------------------
// Walker

const Walker = struct {
    alloc: std.mem.Allocator,
    ast: *const Ast,
    source: []const u8,
    ident_counts: std.StringHashMap(u32),
    aliases: std.StringHashMap([]const u8),
    file_decls: std.StringHashMap(DeclInfo),
    type_members: std.StringHashMap(*TypeMembers),
    local_types: std.StringHashMap([]const u8),
    top_level_import_nodes: std.AutoHashMap(Node.Index, void),

    decl_facts: std.ArrayList(DeclFact),
    call_facts: std.ArrayList(CallFact),
    expr_facts: std.ArrayList(ExprFact),

    // Import bookkeeping (file scope, in declaration order).
    import_names: std.ArrayList([]const u8),
    import_paths: std.ArrayList([]const u8),
    import_sections: std.ArrayList(i64),
    import_prev: std.ArrayList(usize), // index of previous import in group, or maxInt

    ctx: Ctx = .{},
    fn_stack: std.ArrayList(FnBodyState) = .empty,
    stmt_ctx: StmtCtx = .{},
    pending_decl_name: ?[]const u8 = null,
    pending_is_alias_init: bool = false,
    pending_container_name: ?[]const u8 = null,

    const ReturnTypeInfo = struct {
        text: []const u8,
        has_error_union: bool,
    };

    /// Return type text and error-union-ness. `!T` (inferred) keeps the `!`
    /// as a token before the type node; `E!T` is an error_union node.
    fn returnTypeInfo(self: *const Walker, rt: Node.Index) ReturnTypeInfo {
        const base = self.nodeText(rt);
        if (self.ast.nodeTag(rt) == .error_union) {
            return .{ .text = base, .has_error_union = true };
        }
        const first = self.ast.firstToken(rt);
        if (first > 0 and self.ast.tokenTag(first - 1) == .bang) {
            const text = std.fmt.allocPrint(self.alloc, "!{s}", .{base}) catch base;
            return .{ .text = text, .has_error_union = true };
        }
        return .{ .text = base, .has_error_union = false };
    }

    fn tokenText(self: *const Walker, tok: TokenIndex) []const u8 {
        return self.ast.tokenSlice(tok);
    }

    const LineCol = struct { line: u32, column: u32 };

    fn lineCol(self: *const Walker, tok: TokenIndex) LineCol {
        const loc = self.ast.tokenLocation(0, tok);
        // tokenLocation reports 0-based lines/columns.
        return .{ .line = @intCast(loc.line + 1), .column = @intCast(loc.column + 1) };
    }

    fn nodeText(self: *const Walker, node: Node.Index) []const u8 {
        return std.mem.trim(u8, self.ast.getNodeSource(node), " \t\r\n");
    }

    fn unwrapGrouped(self: *const Walker, node: Node.Index) Node.Index {
        var n = node;
        while (self.ast.nodeTag(n) == .grouped_expression) {
            n = self.ast.nodeData(n).node_and_token[0];
        }
        return n;
    }

    /// Dotted path text for identifier / field-access chains, e.g. `a.b.c`.
    fn dottedText(self: *const Walker, node: Node.Index) ?[]const u8 {
        const n = self.unwrapGrouped(node);
        switch (self.ast.nodeTag(n)) {
            .identifier => return self.tokenText(self.ast.nodeMainToken(n)),
            .field_access => {
                const lhs, const field_tok = self.ast.nodeData(n).node_and_token;
                const base = self.dottedText(lhs) orelse return null;
                return std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ base, self.tokenText(field_tok) }) catch null;
            },
            else => return null,
        }
    }

    /// Resolve a callee expression to a dotted path, expanding file-scope
    /// aliases in the first segment.
    fn resolveCallee(self: *Walker, fn_expr: Node.Index) struct { raw: []const u8, resolved: []const u8 } {
        const n = self.unwrapGrouped(fn_expr);
        switch (self.ast.nodeTag(n)) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = self.tokenText(self.ast.nodeMainToken(n));
                return .{ .raw = name, .resolved = name };
            },
            else => {},
        }
        const raw = self.dottedText(fn_expr) orelse return .{ .raw = "", .resolved = "" };
        if (std.mem.indexOfScalar(u8, raw, '.')) |dot| {
            const first = raw[0..dot];
            if (self.aliases.get(first)) |target| {
                const expanded = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ target, raw[dot + 1 ..] }) catch raw;
                return .{ .raw = raw, .resolved = expanded };
            }
        } else {
            if (self.aliases.get(raw)) |target| {
                return .{ .raw = raw, .resolved = target };
            }
        }
        return .{ .raw = raw, .resolved = raw };
    }

    fn referenceCount(self: *const Walker, name: []const u8) i64 {
        const count = self.ident_counts.get(name) orelse 0;
        if (count == 0) return 0;
        return @intCast(count - 1);
    }

    const DocInfo = struct { doc: []const u8, has: bool, deprecated: bool };

    fn docComment(self: *const Walker, first_token: TokenIndex) DocInfo {
        var buf = std.ArrayList(u8).empty;
        var has = false;
        var start = first_token;
        while (start > 0 and self.ast.tokenTag(start - 1) == .doc_comment) start -= 1;
        var t = start;
        while (t < first_token and self.ast.tokenTag(t) == .doc_comment) : (t += 1) {
            has = true;
            const line = std.mem.trim(u8, self.tokenText(t), "/");
            buf.appendSlice(self.alloc, std.mem.trim(u8, line, " ")) catch {};
            buf.append(self.alloc, '\n') catch {};
        }
        var deprecated = false;
        if (has) {
            var lit = std.mem.splitScalar(u8, buf.items, '\n');
            while (lit.next()) |line| {
                if (docLineIsDeprecated(line)) {
                    deprecated = true;
                    break;
                }
            }
        }
        return .{ .doc = buf.items, .has = has, .deprecated = deprecated };
    }

    // ---------------- Pass A: registration ----------------

    fn registerRoot(self: *Walker) !void {
        const decls = self.ast.rootDecls();
        var prev_import: usize = std.math.maxInt(usize);
        for (decls) |node| {
            var import_name: ?[]const u8 = null;
            var import_path: ?[]const u8 = null;
            switch (self.ast.nodeTag(node)) {
                .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                    const vd = self.varDeclOf(node);
                    const name = self.varDeclName(vd);
                    const init_node = vd.ast.init_node.unwrap();
                    const doc = self.docComment(self.ast.firstToken(node));
                    const classification: InitClassification = if (init_node) |init| self.classifyInit(init) else .{ .kind = "none" };
                    const info = DeclInfo{
                        .name = name,
                        .kind = if (self.ast.tokenTag(vd.ast.mut_token) == .keyword_var) "var" else "const",
                        .is_pub = vd.visib_token != null,
                        .is_type_decl = isTypeInitKind(classification.kind),
                        .init_kind = classification.kind,
                        .doc_deprecated = doc.deprecated,
                        .import_path = classification.import_path,
                        .has_error_union_return = false,
                    };
                    if (name.len > 0) try self.file_decls.put(name, info);

                    if (init_node) |init| {
                        // Alias table: `const x = a.b.c;`
                        if (vd.visib_token == null or true) {
                            if (self.dottedText(init)) |dotted| {
                                if (name.len > 0 and dotted.len > 0 and !std.mem.eql(u8, name, dotted)) {
                                    try self.aliases.put(name, dotted);
                                }
                            }
                        }
                        // Import bookkeeping.
                        if (std.mem.eql(u8, classification.kind, "import")) {
                            import_name = name;
                            import_path = classification.import_path;
                        }
                        // Container member tables for named container decls.
                        if (isContainerInitKind(classification.kind) and name.len > 0) {
                            try self.registerTypeMembers(name, init);
                        }
                    }
                },
                .fn_decl, .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
                    const proto = self.fnProtoOf(node);
                    const name = if (proto.name_token) |t| self.tokenText(t) else "";
                    const return_type_node = proto.ast.return_type.unwrap();
                    const ret_info: ReturnTypeInfo = if (return_type_node) |rt| self.returnTypeInfo(rt) else .{ .text = "void", .has_error_union = false };
                    const doc = self.docComment(self.ast.firstToken(node));
                    const info = DeclInfo{
                        .name = name,
                        .kind = "fn",
                        .is_pub = proto.visib_token != null,
                        .is_type_decl = std.mem.eql(u8, ret_info.text, "type"),
                        .init_kind = "fn",
                        .doc_deprecated = doc.deprecated,
                        .import_path = "",
                        .has_error_union_return = ret_info.has_error_union,
                    };
                    if (name.len > 0) try self.file_decls.put(name, info);
                },
                else => {},
            }
            if (import_name) |iname| {
                const idx = self.import_names.items.len;
                try self.import_names.append(self.alloc, iname);
                try self.import_paths.append(self.alloc, import_path.?);
                try self.import_sections.append(self.alloc, importSection(import_path.?));
                try self.import_prev.append(self.alloc, prev_import);
                prev_import = idx;
            } else {
                prev_import = std.math.maxInt(usize);
            }
        }
    }

    /// Register member tables for a named container declaration (file scope
    /// or nested), enabling member lookups for the
    /// access-declaration-through-type and deprecated-call rules.
    fn registerTypeMembers(self: *Walker, container_name: []const u8, container_node: Node.Index) !void {
        const tm = try self.alloc.create(TypeMembers);
        tm.* = .{
            .decls = std.StringHashMap(void).init(self.alloc),
            .fields = std.StringHashMap(void).init(self.alloc),
            .infos = std.StringHashMap(DeclInfo).init(self.alloc),
        };
        try self.type_members.put(container_name, tm);
        for (self.containerMembers(container_node)) |member| {
            switch (self.ast.nodeTag(member)) {
                .fn_decl, .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
                    const proto = self.fnProtoOf(member);
                    const name = if (proto.name_token) |t| self.tokenText(t) else "";
                    if (name.len == 0) continue;
                    const return_type_node = proto.ast.return_type.unwrap();
                    const ret_info: ReturnTypeInfo = if (return_type_node) |rt| self.returnTypeInfo(rt) else .{ .text = "void", .has_error_union = false };
                    const return_type_text = ret_info.text;
                    const doc = self.docComment(self.ast.firstToken(member));
                    var first_param_name: []const u8 = "";
                    var first_param_type: []const u8 = "";
                    var pit0 = proto.iterate(self.ast);
                    if (pit0.next()) |param0| {
                        first_param_name = if (param0.name_token) |t| self.tokenText(t) else "";
                        first_param_type = if (param0.type_expr) |te| self.nodeText(te) else "";
                    }
                    try tm.decls.put(name, {});
                    try tm.infos.put(name, .{
                        .name = name,
                        .kind = "fn",
                        .is_pub = proto.visib_token != null,
                        .is_type_decl = std.mem.eql(u8, return_type_text, "type"),
                        .init_kind = "fn",
                        .doc_deprecated = doc.deprecated,
                        .import_path = "",
                        .has_error_union_return = ret_info.has_error_union,
                        .first_param_name = first_param_name,
                        .first_param_type = first_param_type,
                    });
                },
                .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                    const vd = self.varDeclOf(member);
                    const name = self.varDeclName(vd);
                    if (name.len == 0) continue;
                    const init_node = vd.ast.init_node.unwrap();
                    const classification: InitClassification = if (init_node) |init| self.classifyInit(init) else .{ .kind = "none" };
                    const doc = self.docComment(self.ast.firstToken(member));
                    try tm.decls.put(name, {});
                    try tm.infos.put(name, .{
                        .name = name,
                        .kind = if (self.ast.tokenTag(vd.ast.mut_token) == .keyword_var) "var" else "const",
                        .is_pub = vd.visib_token != null,
                        .is_type_decl = isTypeInitKind(classification.kind),
                        .init_kind = classification.kind,
                        .doc_deprecated = doc.deprecated,
                        .import_path = classification.import_path,
                        .has_error_union_return = false,
                    });
                    if (init_node) |init| {
                        if (isContainerInitKind(classification.kind)) {
                            try self.registerTypeMembers(name, init);
                        }
                    }
                },
                .container_field, .container_field_align, .container_field_init => {
                    const field = self.containerFieldOf(member);
                    try tm.fields.put(self.tokenText(field.ast.main_token), {});
                },
                else => {},
            }
        }
    }

    // ---------------- Pass B: emission walk ----------------

    fn walkRoot(self: *Walker) !void {
        for (self.ast.rootDecls()) |node| {
            try self.walkNode(node);
        }
    }

    fn walkNode(self: *Walker, node: Node.Index) error{OutOfMemory}!void {
        const ast = self.ast;
        if (@backingInt(node) >= ast.nodes.len) return;
        switch (ast.nodeTag(node)) {
            .fn_decl, .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
                try self.walkFnDecl(node);
            },
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                try self.walkVarDecl(node);
            },
            .test_decl => {
                const name_tok, const body = ast.nodeData(node).opt_token_and_node;
                const name = if (name_tok.unwrap()) |t| self.tokenText(t) else "";
                var fact = self.blankDeclFact("test");
                fact.name = std.mem.trim(u8, name, "\"");
                fact.name_case = classifyCase(fact.name);
                fact.is_container_level = self.ctx.is_container_level;
                fact.container_kind = self.ctx.container_kind;
                fact.container_name = self.ctx.container_name;
                const lc = self.lineCol(ast.firstToken(node));
                fact.line = lc.line;
                fact.column = lc.column;
                const saved_ctx = self.ctx;
                self.ctx.in_test = true;
                // A `test` block has an implicit `anyerror!void` return type
                // and its body statements are function-scoped, not container-level.
                self.ctx.fn_has_error_union = true;
                self.ctx.is_container_level = false;
                try self.walkNode(body);
                self.ctx = saved_ctx;
                try self.decl_facts.append(self.alloc, fact);
            },
            .container_field, .container_field_align, .container_field_init => {
                try self.walkContainerField(node);
            },
            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            => {
                try self.walkContainerDecl(node);
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                try self.walkCall(node);
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                try self.walkBuiltinCall(node);
            },
            .@"catch" => {
                try self.walkCatch(node);
            },
            .@"return" => {
                try self.walkReturn(node);
            },
            .@"try" => {
                try self.walkTry(node);
            },
            .@"defer", .@"errdefer" => {
                const operand = ast.nodeData(node).node;
                const saved = self.ctx.in_defer;
                self.ctx.in_defer = true;
                try self.walkNode(operand);
                self.ctx.in_defer = saved;
            },
            .@"switch", .switch_comma => {
                try self.walkSwitch(node);
            },
            .@"if", .if_simple => {
                const full_if = if (ast.nodeTag(node) == .if_simple) ast.ifSimple(node) else ast.ifFull(node);
                try self.walkNode(full_if.ast.cond_expr);
                try self.walkNode(full_if.ast.then_expr);
                if (full_if.ast.else_expr.unwrap()) |e| try self.walkNode(e);
            },
            .@"while", .while_simple, .while_cont => {
                const full_while = switch (ast.nodeTag(node)) {
                    .while_simple => ast.whileSimple(node),
                    .while_cont => ast.whileCont(node),
                    else => ast.whileFull(node),
                };
                try self.walkNode(full_while.ast.cond_expr);
                if (full_while.ast.cont_expr.unwrap()) |c| try self.walkNode(c);
                try self.walkNode(full_while.ast.then_expr);
                if (full_while.ast.else_expr.unwrap()) |e| try self.walkNode(e);
            },
            .@"for", .for_simple => {
                const full_for = if (ast.nodeTag(node) == .for_simple) ast.forSimple(node) else ast.forFull(node);
                for (full_for.ast.inputs) |input| try self.walkNode(input);
                try self.walkNode(full_for.ast.then_expr);
                if (full_for.ast.else_expr.unwrap()) |e| try self.walkNode(e);
            },
            .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => {
                try self.walkTypedInit(node);
            },
            .field_access => {
                try self.walkFieldAccess(node);
            },
            .error_value => {
                if (self.fn_stack.items.len > 0) {
                    self.fn_stack.items[self.fn_stack.items.len - 1].has_error_literal = true;
                }
            },
            .address_of => {
                const operand = ast.nodeData(node).node;
                const inner = self.unwrapGrouped(operand);
                if (ast.nodeTag(inner) == .identifier) {
                    self.resolveUndefLocal(self.tokenText(ast.nodeMainToken(inner)), true);
                }
                try self.walkNode(operand);
            },
            .identifier => {
                self.resolveUndefLocal(self.tokenText(ast.nodeMainToken(node)), false);
            },
            .assign => {
                const lhs, const rhs = ast.nodeData(node).node_and_node;
                if (self.fn_stack.items.len > 0) {
                    const text = std.fmt.allocPrint(self.alloc, "{s} = {s}", .{ self.nodeText(lhs), self.nodeText(rhs) }) catch "";
                    try self.fn_stack.items[self.fn_stack.items.len - 1].assignments.append(self.alloc, text);
                }
                const saved = self.stmt_ctx;
                self.stmt_ctx = .{};
                try self.walkNode(rhs);
                self.stmt_ctx = saved;
                if (ast.nodeTag(self.unwrapGrouped(lhs)) != .identifier) {
                    try self.walkNode(lhs);
                }
            },
            else => {
                try self.walkChildren(node);
            },
        }
    }

    fn blankDeclFact(self: *Walker, kind: []const u8) DeclFact {
        _ = self;
        return .{
            .kind = kind,
            .name = "",
            .name_case = "empty",
            .is_pub = false,
            .is_export = false,
            .is_extern = false,
            .is_comptime = false,
            .is_container_level = false,
            .is_discard = false,
            .has_doc = false,
            .doc = "",
            .doc_deprecated = false,
            .references = 0,
            .init_kind = "none",
            .import_path = "",
            .init_type_name = "",
            .has_type_annotation = false,
            .type_annotation = "",
            .params = &.{},
            .return_type = "",
            .returns_type = false,
            .has_error_union_return = false,
            .is_type_decl = false,
            .container_kind = "file",
            .container_name = "",
            .assignments = &.{},
            .body_has_try = false,
            .body_has_catch = false,
            .body_has_error_literal = false,
            .body_has_return_call = false,
            .body_calls = &.{},
            .private_types = &.{},
            .private_error_sets = &.{},
            .import_prev_path = "",
            .import_section = -1,
            .import_prev_section = -1,
            .line = 1,
            .column = 1,
        };
    }

    fn walkFnDecl(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        const proto = self.fnProtoOf(node);

        // Anonymous `fn (...) T` nodes are function type expressions (e.g.
        // `*const fn (...) T` in vtable fields, type aliases, or params), not
        // function declarations. Walk their signature type expressions only.
        if (ast.nodeTag(node) != .fn_decl and proto.name_token == null) {
            var pit = proto.iterate(ast);
            while (pit.next()) |param| {
                if (param.type_expr) |te| {
                    const saved = self.stmt_ctx;
                    self.stmt_ctx = .{};
                    try self.walkNode(te);
                    self.stmt_ctx = saved;
                }
            }
            if (proto.ast.return_type.unwrap()) |rt| {
                const saved = self.stmt_ctx;
                self.stmt_ctx = .{};
                try self.walkNode(rt);
                self.stmt_ctx = saved;
            }
            return;
        }

        var params = std.ArrayList(ParamFact).empty;
        var it = proto.iterate(ast);
        var position: i64 = 0;
        while (it.next()) |param| {
            const pname = if (param.name_token) |t| self.tokenText(t) else "";
            const ptype = if (param.type_expr) |te| self.nodeText(te) else "";
            try params.append(self.alloc, .{
                .name = pname,
                .type_text = ptype,
                .position = position,
                .is_comptime = param.comptime_noalias != null and ast.tokenTag(param.comptime_noalias.?) == .keyword_comptime,
            });
            if (pname.len > 0 and ptype.len > 0) {
                try self.local_types.put(pname, ptype);
            }
            position += 1;
        }

        const return_type_node = proto.ast.return_type.unwrap();
        const ret_info: ReturnTypeInfo = if (return_type_node) |rt| self.returnTypeInfo(rt) else .{ .text = "void", .has_error_union = false };
        const return_type_text = ret_info.text;

        // Signature private-type analysis (approximation: file-scope decls).
        var private_types = std.ArrayList([]const u8).empty;
        var private_error_sets = std.ArrayList([]const u8).empty;
        if (proto.visib_token != null) {
            var pit = proto.iterate(ast);
            while (pit.next()) |param| {
                if (param.type_expr) |te| try self.collectPrivateTypes(te, &private_types, &private_error_sets);
            }
            if (return_type_node) |rt| try self.collectPrivateTypes(rt, &private_types, &private_error_sets);
        }

        const name = if (proto.name_token) |t| self.tokenText(t) else "";
        const doc = self.docComment(ast.firstToken(node));

        // Emit param decl targets (for identifier hygiene rules).
        {
            var pit = proto.iterate(ast);
            while (pit.next()) |param| {
                const pname = if (param.name_token) |t| self.tokenText(t) else "";
                if (pname.len == 0) continue;
                const ptype = if (param.type_expr) |te| self.nodeText(te) else "";
                var pfact = self.blankDeclFact("param");
                pfact.name = pname;
                pfact.name_case = classifyCase(pname);
                pfact.is_container_level = false;
                pfact.is_discard = std.mem.eql(u8, pname, "_");
                pfact.container_kind = self.ctx.container_kind;
                pfact.container_name = self.ctx.container_name;
                pfact.has_type_annotation = ptype.len > 0;
                pfact.type_annotation = ptype;
                const plc = self.lineCol(param.name_token.?);
                pfact.line = plc.line;
                pfact.column = plc.column;
                try self.decl_facts.append(self.alloc, pfact);
            }
        }

        var fact = self.blankDeclFact("fn");
        fact.node = @backingInt(node);
        fact.name = name;
        fact.name_case = classifyCase(name);
        fact.is_pub = proto.visib_token != null;
        fact.is_export = if (proto.extern_export_inline_token) |t| ast.tokenTag(t) == .keyword_export else false;
        fact.is_extern = if (proto.extern_export_inline_token) |t| ast.tokenTag(t) == .keyword_extern else false;
        fact.is_container_level = self.ctx.is_container_level;
        fact.is_discard = std.mem.eql(u8, name, "_");
        fact.has_doc = doc.has;
        fact.doc = doc.doc;
        fact.doc_deprecated = doc.deprecated;
        fact.references = self.referenceCount(name);
        fact.params = try params.toOwnedSlice(self.alloc);
        fact.return_type = return_type_text;
        fact.returns_type = std.mem.eql(u8, return_type_text, "type");
        fact.has_error_union_return = ret_info.has_error_union;
        fact.is_type_decl = fact.returns_type;
        fact.container_kind = self.ctx.container_kind;
        fact.container_name = self.ctx.container_name;
        fact.private_types = try private_types.toOwnedSlice(self.alloc);
        fact.private_error_sets = try private_error_sets.toOwnedSlice(self.alloc);
        const lc = self.lineCol(if (proto.name_token) |t| t else ast.firstToken(node));
        fact.line = lc.line;
        fact.column = lc.column;

        // Walk signature type expressions.
        var pit2 = proto.iterate(ast);
        while (pit2.next()) |param| {
            if (param.type_expr) |te| {
                const saved = self.stmt_ctx;
                self.stmt_ctx = .{};
                try self.walkNode(te);
                self.stmt_ctx = saved;
            }
        }
        if (return_type_node) |rt| {
            const saved = self.stmt_ctx;
            self.stmt_ctx = .{};
            try self.walkNode(rt);
            self.stmt_ctx = saved;
        }

        // Walk the body with a fresh accumulator.
        const saved_ctx = self.ctx;
        self.ctx.fn_return_type = return_type_text;
        self.ctx.fn_has_error_union = fact.has_error_union_return;
        // Statements inside a function body are not container-level.
        self.ctx.is_container_level = false;
        try self.fn_stack.append(self.alloc, .{
            .assignments = .empty,
            .calls = .empty,
            .fn_name = name,
            .fn_return_type = return_type_text,
            .returns_pointer = returnsPointerLike(return_type_text),
            .returns_capacity_type = if (return_type_node) |rt| isCapacityType(self.rightmostIdentifier(rt)) else false,
        });
        if (ast.nodeTag(node) == .fn_decl) {
            const proto_and_body = ast.nodeData(node).node_and_node;
            try self.walkNode(proto_and_body[1]);
        }
        var body_state = self.fn_stack.pop() orelse unreachable;

        fact.assignments = try body_state.assignments.toOwnedSlice(self.alloc);
        fact.body_calls = try body_state.calls.toOwnedSlice(self.alloc);
        fact.body_has_try = body_state.has_try;
        fact.body_has_catch = body_state.has_catch;
        fact.body_has_error_literal = body_state.has_error_literal;
        fact.body_has_return_call = body_state.has_return_call;
        self.ctx = saved_ctx;

        try self.decl_facts.append(self.alloc, fact);
    }

    fn collectPrivateTypes(
        self: *Walker,
        type_node: Node.Index,
        private_types: *std.ArrayList([]const u8),
        private_error_sets: *std.ArrayList([]const u8),
    ) !void {
        // Collect identifiers within the type expression source text that
        // refer to non-pub file-scope type declarations.
        const text = self.nodeText(type_node);
        var i: usize = 0;
        while (i < text.len) {
            if (!std.ascii.isAlphabetic(text[i]) and text[i] != '_') {
                i += 1;
                continue;
            }
            var j = i;
            while (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '_')) j += 1;
            const ident = text[i..j];
            if (self.file_decls.get(ident)) |info| {
                if (!info.is_pub and info.is_type_decl) {
                    var dup = false;
                    for (private_types.items) |p| {
                        if (std.mem.eql(u8, p, ident)) dup = true;
                    }
                    if (!dup) try private_types.append(self.alloc, ident);
                    if (std.mem.eql(u8, info.init_kind, "error_set")) {
                        var edup = false;
                        for (private_error_sets.items) |p| {
                            if (std.mem.eql(u8, p, ident)) edup = true;
                        }
                        if (!edup) try private_error_sets.append(self.alloc, ident);
                    }
                }
            }
            i = j;
        }
    }

    fn walkVarDecl(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        const vd = self.varDeclOf(node);
        const name = self.varDeclName(vd);
        const init_node = vd.ast.init_node.unwrap();
        const type_node = vd.ast.type_node.unwrap();
        const doc = self.docComment(ast.firstToken(node));

        var fact = self.blankDeclFact(if (ast.tokenTag(vd.ast.mut_token) == .keyword_var) "var" else "const");
        fact.node = @backingInt(node);
        fact.name = name;
        fact.name_case = classifyCase(name);
        fact.is_pub = vd.visib_token != null;
        fact.is_export = if (vd.extern_export_token) |t| ast.tokenTag(t) == .keyword_export else false;
        fact.is_extern = if (vd.extern_export_token) |t| ast.tokenTag(t) == .keyword_extern else false;
        fact.is_comptime = vd.comptime_token != null;
        fact.is_container_level = self.ctx.is_container_level;
        fact.is_discard = std.mem.eql(u8, name, "_");
        fact.has_doc = doc.has;
        fact.doc = doc.doc;
        fact.doc_deprecated = doc.deprecated;
        fact.references = self.referenceCount(name);
        fact.container_kind = self.ctx.container_kind;
        fact.container_name = self.ctx.container_name;
        const name_tok: TokenIndex = if (ast.tokenTag(vd.ast.mut_token + 1) == .identifier)
            vd.ast.mut_token + 1
        else
            ast.firstToken(node);
        const lc = self.lineCol(name_tok);
        fact.line = lc.line;
        fact.column = lc.column;
        fact.in_test = self.ctx.in_test;
        fact.has_safety_comment = self.hasSafetyCommentAbove(lc.line);
        if (self.fn_stack.items.len > 0 and !fact.is_container_level) {
            fact.enclosing_fn_name = self.fn_stack.items[self.fn_stack.items.len - 1].fn_name;
            if (name.len > 0) {
                try self.fn_stack.items[self.fn_stack.items.len - 1].locals.append(self.alloc, name);
            }
        }
        if (type_node) |tn| {
            fact.has_type_annotation = true;
            fact.type_annotation = self.nodeText(tn);
            if (name.len > 0) try self.local_types.put(name, fact.type_annotation);
        }

        const is_root_level = std.mem.eql(u8, self.ctx.container_kind, "file") and self.ctx.is_container_level;

        if (init_node) |init| {
            const classification = self.classifyInit(init);
            fact.init_kind = classification.kind;
            fact.import_path = classification.import_path;
            fact.init_type_name = classification.type_name;
            fact.is_type_decl = isTypeInitKind(classification.kind);
            fact.init_is_fn = self.initIsFn(init, type_node, classification.kind);
            if (std.mem.eql(u8, classification.kind, "typed_init") and classification.type_name.len > 0) {
                if (name.len > 0) try self.local_types.put(name, classification.type_name);
            }
            if (std.mem.eql(u8, classification.kind, "import")) {
                for (self.import_names.items, 0..) |iname, idx| {
                    if (std.mem.eql(u8, iname, name)) {
                        fact.import_section = self.import_sections.items[idx];
                        const prev = self.import_prev.items[idx];
                        if (prev != std.math.maxInt(usize)) {
                            fact.import_prev_path = self.import_paths.items[prev];
                            fact.import_prev_section = self.import_sections.items[prev];
                        }
                        break;
                    }
                }
            }

            // Mark import chains that land directly in a root-level const.
            if (is_root_level) {
                if (self.rootImportNode(init)) |import_node| {
                    try self.top_level_import_nodes.put(import_node, {});
                }
            }

            const saved_stmt = self.stmt_ctx;
            self.stmt_ctx = .{ .kind = .var_init, .context_type = fact.type_annotation };
            self.pending_decl_name = name;
            self.pending_is_alias_init = std.mem.eql(u8, classification.kind, "this");
            if (isTypeInitKind(classification.kind)) {
                self.pending_container_name = name;
            }
            try self.walkNode(init);
            self.pending_decl_name = null;
            self.pending_is_alias_init = false;
            self.pending_container_name = null;
            self.stmt_ctx = saved_stmt;
        }

        if (type_node) |tn| {
            const saved = self.stmt_ctx;
            self.stmt_ctx = .{};
            try self.walkNode(tn);
            self.stmt_ctx = saved;
        }

        try self.decl_facts.append(self.alloc, fact);
        if (self.fn_stack.items.len > 0 and !fact.is_container_level and
            std.mem.eql(u8, fact.init_kind, "undefined") and fact.name.len > 0 and !fact.is_discard)
        {
            const idx = self.decl_facts.items.len - 1;
            try self.fn_stack.items[self.fn_stack.items.len - 1].undef_locals.append(self.alloc, .{
                .name = fact.name,
                .decl_fact_idx = idx,
            });
        }
    }

    fn walkContainerField(self: *Walker, node: Node.Index) !void {
        const field = self.containerFieldOf(node);
        const name = self.tokenText(field.ast.main_token);
        var fact = self.blankDeclFact("field");
        fact.node = @backingInt(node);
        fact.name = name;
        fact.name_case = classifyCase(name);
        fact.is_container_level = false;
        fact.is_discard = std.mem.eql(u8, name, "_");
        fact.references = self.referenceCount(name);
        fact.container_kind = self.ctx.container_kind;
        fact.container_name = self.ctx.container_name;
        if (field.ast.type_expr.unwrap()) |tn| {
            fact.has_type_annotation = true;
            fact.type_annotation = self.nodeText(tn);
        }
        if (field.ast.value_expr.unwrap()) |ve| {
            const classification = self.classifyInit(ve);
            fact.init_kind = classification.kind;
        }
        const lc = self.lineCol(field.ast.main_token);
        fact.line = lc.line;
        fact.column = lc.column;
        fact.in_test = self.ctx.in_test;
        try self.decl_facts.append(self.alloc, fact);
        if (field.ast.type_expr.unwrap()) |tn| {
            const saved = self.stmt_ctx;
            self.stmt_ctx = .{};
            try self.walkNode(tn);
            self.stmt_ctx = saved;
        }
        if (field.ast.value_expr.unwrap()) |ve| {
            const saved = self.stmt_ctx;
            self.stmt_ctx = .{};
            try self.walkNode(ve);
            self.stmt_ctx = saved;
        }
    }

    fn walkContainerDecl(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        const members = self.containerMembers(node);
        const kind: []const u8 = switch (ast.tokenTag(ast.nodeMainToken(node))) {
            .keyword_struct => "struct",
            .keyword_enum => "enum",
            .keyword_union => "union",
            .keyword_opaque => "opaque",
            else => "struct",
        };
        const container_name = self.pending_container_name orelse "";
        self.pending_container_name = null;

        const saved = self.ctx;
        self.ctx = .{
            .container_kind = kind,
            .container_name = container_name,
            .fn_return_type = saved.fn_return_type,
            .fn_has_error_union = saved.fn_has_error_union,
            .in_test = saved.in_test,
            .in_defer = saved.in_defer,
            .is_container_level = true,
        };
        for (members) |m| {
            try self.walkNode(m);
        }
        self.ctx = saved;
    }

    fn walkCall(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        const call = self.callOf(node);
        const callee = self.resolveCallee(call.ast.fn_expr);

        var args = std.ArrayList(ArgFact).empty;
        for (call.ast.params) |arg| {
            try args.append(self.alloc, try self.argFactOf(arg));
        }

        var fact = CallFact{
            .callee = callee.resolved,
            .callee_raw = callee.raw,
            .args = try args.toOwnedSlice(self.alloc),
            .in_test = self.ctx.in_test,
            .in_defer = self.ctx.in_defer,
            .is_discarded = false,
            .alias_available = false,
            .alias = "",
            .callee_doc_deprecated = self.calleeDocDeprecated(callee.resolved),
            .is_top_level_init = false,
            .line = 0,
            .column = 0,
            .node = @backingInt(node),
        };
        const lc = self.lineCol(ast.firstToken(node));
        fact.line = lc.line;
        fact.column = lc.column;

        // Alias availability: a file-scope const aliases a proper prefix of
        // the callee path, and the call site does not already use it.
        if (std.mem.indexOfScalar(u8, fact.callee_raw, '.') != null) {
            var ait = self.aliases.iterator();
            while (ait.next()) |entry| {
                const alias_name = entry.key_ptr.*;
                const target = entry.value_ptr.*;
                if (target.len == 0) continue;
                if (prefixAtDotBoundary(fact.callee, target)) {
                    const uses_alias = std.mem.startsWith(u8, fact.callee_raw, alias_name) and
                        (fact.callee_raw.len == alias_name.len or fact.callee_raw[alias_name.len] == '.');
                    if (!uses_alias) {
                        fact.alias_available = true;
                        fact.alias = alias_name;
                        break;
                    }
                }
            }
        }

        // Record the call in the enclosing function's body state.
        if (self.fn_stack.items.len > 0) {
            try self.fn_stack.items[self.fn_stack.items.len - 1].calls.append(self.alloc, fact.callee);
        }

        try self.call_facts.append(self.alloc, fact);

        // Calling `x.init(...)` on an undefined local takes `*Self` implicitly.
        {
            const fn_expr = self.unwrapGrouped(call.ast.fn_expr);
            if (ast.nodeTag(fn_expr) == .field_access) {
                const lhs_raw, const field_tok = ast.nodeData(fn_expr).node_and_token;
                const lhs = self.unwrapGrouped(lhs_raw);
                if (ast.nodeTag(lhs) == .identifier and std.mem.eql(u8, self.tokenText(field_tok), "init")) {
                    self.resolveUndefLocal(self.tokenText(ast.nodeMainToken(lhs)), true);
                }
            }
        }

        try self.walkNode(call.ast.fn_expr);

        const saved_stmt = self.stmt_ctx;
        for (call.ast.params) |arg| {
            self.stmt_ctx = .{ .kind = .arg, .context_type = "" };
            try self.walkNode(arg);
        }
        self.stmt_ctx = saved_stmt;
    }

    fn walkBuiltinCall(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        const name = self.tokenText(ast.nodeMainToken(node));
        const args = self.builtinArgs(node);

        if (std.mem.eql(u8, name, "@as")) {
            var fact = ExprFact{ .kind = "as_cast", .line = 0, .column = 0 };
            const lc = self.lineCol(ast.firstToken(node));
            fact.line = lc.line;
            fact.column = lc.column;
            if (args.len == 2) {
                fact.type_name = self.nodeText(args[0]);
                fact.operand_kind = exprKindOf(ast, args[1]);
                const operand_tag = ast.nodeTag(self.unwrapGrouped(args[1]));
                if (operand_tag == .builtin_call or operand_tag == .builtin_call_comma or
                    operand_tag == .builtin_call_two or operand_tag == .builtin_call_two_comma)
                {
                    const inner_name = self.tokenText(ast.nodeMainToken(self.unwrapGrouped(args[1])));
                    if (std.mem.eql(u8, inner_name, "@as")) {
                        const inner_args = self.builtinArgs(self.unwrapGrouped(args[1]));
                        if (inner_args.len == 2) {
                            fact.operand_kind = "as_cast";
                            fact.operand_type_name = self.nodeText(inner_args[0]);
                        }
                    }
                }
                fact.context = switch (self.stmt_ctx.kind) {
                    .return_stmt => "return",
                    .var_init => "var_decl",
                    .arg => "arg",
                    .none => "other",
                };
                fact.context_type = self.stmt_ctx.context_type;
            }
            try self.expr_facts.append(self.alloc, fact);
            for (args) |a| try self.walkNode(a);
            return;
        }

        if (std.mem.eql(u8, name, "@This")) {
            var fact = ExprFact{ .kind = "this", .line = 0, .column = 0 };
            const lc = self.lineCol(ast.firstToken(node));
            fact.line = lc.line;
            fact.column = lc.column;
            fact.is_alias_init = self.pending_is_alias_init;
            fact.type_name = self.ctx.container_name;
            fact.context = self.ctx.container_kind;
            try self.expr_facts.append(self.alloc, fact);
            return;
        }

        // Other builtins (including @import): emit as a call node.
        var cargs = std.ArrayList(ArgFact).empty;
        for (args) |arg| {
            try cargs.append(self.alloc, try self.argFactOf(arg));
        }
        var fact = CallFact{
            .callee = name,
            .callee_raw = name,
            .args = try cargs.toOwnedSlice(self.alloc),
            .in_test = self.ctx.in_test,
            .in_defer = self.ctx.in_defer,
            .is_discarded = false,
            .alias_available = false,
            .alias = "",
            .callee_doc_deprecated = false,
            .is_top_level_init = self.top_level_import_nodes.contains(node),
            .line = 0,
            .column = 0,
            .node = @backingInt(node),
        };
        const lc = self.lineCol(ast.firstToken(node));
        fact.line = lc.line;
        fact.column = lc.column;
        if (self.fn_stack.items.len > 0 and !std.mem.eql(u8, name, "@import")) {
            try self.fn_stack.items[self.fn_stack.items.len - 1].calls.append(self.alloc, fact.callee);
        }
        try self.call_facts.append(self.alloc, fact);
        for (args) |a| {
            const saved = self.stmt_ctx;
            self.stmt_ctx = .{ .kind = .arg, .context_type = "" };
            try self.walkNode(a);
            self.stmt_ctx = saved;
        }
    }

    fn walkCatch(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        const lhs, const rhs = ast.nodeData(node).node_and_node;
        const catch_tok = ast.nodeMainToken(node);
        const has_payload = ast.tokenTag(catch_tok + 1) == .pipe;
        const payload_name = if (has_payload) self.tokenText(catch_tok + 2) else "";

        if (self.fn_stack.items.len > 0) {
            self.fn_stack.items[self.fn_stack.items.len - 1].has_catch = true;
        }

        var fact = ExprFact{ .kind = "catch", .line = 0, .column = 0 };
        const lc = self.lineCol(catch_tok);
        fact.line = lc.line;
        fact.column = lc.column;
        fact.has_payload = has_payload;
        fact.in_defer = self.ctx.in_defer;
        fact.in_test = self.ctx.in_test;
        fact.body_kind = self.classifyCatchBody(rhs, payload_name);
        // Writer-error suppression (zlint suppressed-errors): the caught
        // expression is a `x.print(..)` / `x.writeAll(..)` style call.
        fact.caught_call_member = self.caughtCallMember(lhs);
        try self.expr_facts.append(self.alloc, fact);

        try self.walkNode(lhs);
        const saved_stmt = self.stmt_ctx;
        self.stmt_ctx = .{};
        try self.walkNode(rhs);
        self.stmt_ctx = saved_stmt;
    }

    fn walkReturn(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        const operand = ast.nodeData(node).opt_node.unwrap();
        if (self.fn_stack.items.len > 0) {
            if (operand) |op| {
                if (self.returnExprCanCall(op, 0)) {
                    self.fn_stack.items[self.fn_stack.items.len - 1].has_return_call = true;
                }
            }
        }
        if (operand) |op| {
            const unwrapped = self.unwrapGrouped(op);
            if (ast.nodeTag(unwrapped) == .@"try") {
                var fact = ExprFact{ .kind = "return_try", .line = 0, .column = 0 };
                const lc = self.lineCol(ast.firstToken(node));
                fact.line = lc.line;
                fact.column = lc.column;
                try self.expr_facts.append(self.alloc, fact);
            }

            // Facts for must-return-ref and returned-stack-reference
            // (zlint ports).
            {
                var rfact = ExprFact{ .kind = "return", .line = 0, .column = 0 };
                const lc = self.lineCol(ast.firstToken(node));
                rfact.line = lc.line;
                rfact.column = lc.column;
                rfact.node = @backingInt(node);
                rfact.in_test = self.ctx.in_test;
                if (self.fn_stack.items.len > 0) {
                    const st = &self.fn_stack.items[self.fn_stack.items.len - 1];
                    rfact.fn_returns_pointer = st.returns_pointer;
                    rfact.fn_returns_capacity_type = st.returns_capacity_type;
                }
                switch (ast.nodeTag(unwrapped)) {
                    .field_access => {
                        // `return obj.member`: record the object's rightmost
                        // identifier; a leading uppercase means the object
                        // resolves to a type (fresh value, not a copy).
                        const object = ast.nodeData(unwrapped).node_and_token[0];
                        rfact.member_object = self.rightmostIdentifier(object);
                    },
                    .address_of => {
                        const target = self.unwrapGrouped(ast.nodeData(unwrapped).node);
                        if (ast.nodeTag(target) == .identifier) {
                            const nm = self.tokenText(ast.nodeMainToken(target));
                            rfact.address_of_local = self.isLocalInCurrentFn(nm);
                        }
                    },
                    .slice, .slice_open, .slice_sentinel => {
                        const sliced_node = switch (ast.nodeTag(unwrapped)) {
                            .slice_sentinel => ast.sliceSentinel(unwrapped).ast.sliced,
                            .slice_open => ast.sliceOpen(unwrapped).ast.sliced,
                            else => ast.slice(unwrapped).ast.sliced,
                        };
                        const sliced = self.unwrapGrouped(sliced_node);
                        if (ast.nodeTag(sliced) == .identifier) {
                            const nm = self.tokenText(ast.nodeMainToken(sliced));
                            rfact.slice_of_local = self.isLocalInCurrentFn(nm);
                        }
                    },
                    else => {},
                }
                try self.expr_facts.append(self.alloc, rfact);
            }

            const saved = self.stmt_ctx;
            self.stmt_ctx = .{ .kind = .return_stmt, .context_type = self.ctx.fn_return_type };
            try self.walkNode(op);
            self.stmt_ctx = saved;
        }
    }

    /// Whether an expression in tail return position can propagate an error
    /// returned by a call — directly (`return f()`), or through expression
    /// control flow (`return switch (...) { ... => f() }`,
    /// `return if (...) f() else g()`, `return x orelse f()`, or labeled block
    /// `break :lbl f()`).
    fn returnExprCanCall(self: *Walker, node_in: Node.Index, depth: usize) bool {
        if (depth >= 32) return false;
        const ast = self.ast;
        const node = self.unwrapGrouped(node_in);
        switch (ast.nodeTag(node)) {
            .call, .call_comma, .call_one, .call_one_comma => return true,
            .@"switch", .switch_comma => {
                const sw = ast.switchFull(node);
                for (sw.ast.cases) |case_node| {
                    const case = switch (ast.nodeTag(case_node)) {
                        .switch_case_one, .switch_case_inline_one => ast.switchCaseOne(case_node),
                        else => ast.switchCase(case_node),
                    };
                    if (self.returnExprCanCall(case.ast.target_expr, depth + 1)) return true;
                }
                return false;
            },
            .@"if", .if_simple => {
                const full_if = if (ast.nodeTag(node) == .if_simple) ast.ifSimple(node) else ast.ifFull(node);
                if (self.returnExprCanCall(full_if.ast.then_expr, depth + 1)) return true;
                if (full_if.ast.else_expr.unwrap()) |e| {
                    if (self.returnExprCanCall(e, depth + 1)) return true;
                }
                return false;
            },
            .@"orelse" => {
                const lhs, const rhs = ast.nodeData(node).node_and_node;
                return self.returnExprCanCall(lhs, depth + 1) or self.returnExprCanCall(rhs, depth + 1);
            },
            .block_two, .block_two_semicolon => {
                const x, const y = ast.nodeData(node).opt_node_and_opt_node;
                if (x.unwrap()) |n| {
                    if (self.blockHasBreakCall(n, depth + 1)) return true;
                }
                if (y.unwrap()) |n| {
                    if (self.blockHasBreakCall(n, depth + 1)) return true;
                }
                return false;
            },
            .block, .block_semicolon => {
                const members = ast.extraDataSlice(ast.nodeData(node).extra_range, Node.Index);
                for (members) |stmt| {
                    if (self.blockHasBreakCall(stmt, depth + 1)) return true;
                }
                return false;
            },
            else => return false,
        }
    }

    fn blockHasBreakCall(self: *Walker, node_in: Node.Index, depth: usize) bool {
        if (depth >= 32) return false;
        const ast = self.ast;
        const node = self.unwrapGrouped(node_in);
        switch (ast.nodeTag(node)) {
            .@"break" => {
                _, const val = ast.nodeData(node).opt_token_and_opt_node;
                if (val.unwrap()) |v| return self.returnExprCanCall(v, depth + 1);
                return false;
            },
            .@"if", .if_simple => {
                const full_if = if (ast.nodeTag(node) == .if_simple) ast.ifSimple(node) else ast.ifFull(node);
                if (self.blockHasBreakCall(full_if.ast.then_expr, depth + 1)) return true;
                if (full_if.ast.else_expr.unwrap()) |e| {
                    if (self.blockHasBreakCall(e, depth + 1)) return true;
                }
                return false;
            },
            .block_two, .block_two_semicolon => {
                const x, const y = ast.nodeData(node).opt_node_and_opt_node;
                if (x.unwrap()) |n| {
                    if (self.blockHasBreakCall(n, depth + 1)) return true;
                }
                if (y.unwrap()) |n| {
                    if (self.blockHasBreakCall(n, depth + 1)) return true;
                }
                return false;
            },
            .block, .block_semicolon => {
                const members = ast.extraDataSlice(ast.nodeData(node).extra_range, Node.Index);
                for (members) |stmt| {
                    if (self.blockHasBreakCall(stmt, depth + 1)) return true;
                }
                return false;
            },
            else => return false,
        }
    }

    /// The rightmost identifier of a (possibly qualified / called)
    /// expression: `a.b.c` -> "c", `std.ArrayList(u32)` -> "ArrayList".
    /// Mirrors zlint's getRightmostIdentifier approximation.
    fn rightmostIdentifier(self: *Walker, node_in: Node.Index) []const u8 {
        const ast = self.ast;
        var node = self.unwrapGrouped(node_in);
        var depth: usize = 0;
        while (depth < 32) : (depth += 1) {
            switch (ast.nodeTag(node)) {
                .identifier => return self.tokenText(ast.nodeMainToken(node)),
                .field_access => return self.tokenText(ast.nodeData(node).node_and_token[1]),
                .call, .call_comma, .call_one, .call_one_comma => {
                    const call = self.callOf(node);
                    node = self.unwrapGrouped(call.ast.fn_expr);
                },
                .error_union => {
                    node = self.unwrapGrouped(ast.nodeData(node).node_and_node[1]);
                },
                else => return "",
            }
        }
        return "";
    }

    fn resolveUndefLocal(self: *Walker, name: []const u8, is_addr_or_init: bool) void {
        if (self.fn_stack.items.len == 0) return;
        const locals = self.fn_stack.items[self.fn_stack.items.len - 1].undef_locals.items;
        var i = locals.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, locals[i].name, name)) {
                if (!locals[i].resolved) {
                    locals[i].resolved = true;
                    if (is_addr_or_init) {
                        self.decl_facts.items[locals[i].decl_fact_idx].addr_taken_before_read = true;
                    }
                }
                return;
            }
        }
    }

    fn isLocalInCurrentFn(self: *Walker, name: []const u8) bool {
        if (self.fn_stack.items.len == 0) return false;
        for (self.fn_stack.items[self.fn_stack.items.len - 1].locals.items) |l| {
            if (std.mem.eql(u8, l, name)) return true;
        }
        return false;
    }

    /// Whether the line above the given (1-based) line is a `// SAFETY:`
    /// comment (zlint unsafe-undefined exemption).
    fn hasSafetyCommentAbove(self: *Walker, line: u32) bool {
        if (line <= 1) return false;
        var current_line: u32 = 1;
        var idx: usize = 0;
        while (current_line < line - 1 and idx < self.source.len) : (idx += 1) {
            if (self.source[idx] == '\n') current_line += 1;
        }
        const line_start = idx;
        const line_end = std.mem.indexOfScalarPos(u8, self.source, line_start, '\n') orelse self.source.len;
        const prev = std.mem.trim(u8, self.source[line_start..line_end], " \t\r");
        if (!std.mem.startsWith(u8, prev, "//")) return false;
        const body = std.mem.trim(u8, prev[2..], " \t");
        return std.mem.startsWith(u8, body, "SAFETY:");
    }

    fn walkTry(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        if (self.fn_stack.items.len > 0) {
            self.fn_stack.items[self.fn_stack.items.len - 1].has_try = true;
        }
        var fact = ExprFact{ .kind = "try", .line = 0, .column = 0 };
        const lc = self.lineCol(ast.nodeMainToken(node));
        fact.line = lc.line;
        fact.column = lc.column;
        fact.in_error_fn = self.ctx.fn_has_error_union or containsBang(self.ctx.fn_return_type);
        fact.in_test = self.ctx.in_test;
        try self.expr_facts.append(self.alloc, fact);
        const operand = ast.nodeData(node).node;
        try self.walkNode(operand);
    }

    fn walkSwitch(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        const sw = ast.switchFull(node);
        var texts = std.ArrayList([]const u8).empty;
        for (sw.ast.cases) |case_node| {
            const case = switch (ast.nodeTag(case_node)) {
                .switch_case_one, .switch_case_inline_one => ast.switchCaseOne(case_node),
                else => ast.switchCase(case_node),
            };
            for (case.ast.values) |v| {
                try texts.append(self.alloc, self.nodeText(v));
            }
        }
        var dups = std.ArrayList([]const u8).empty;
        for (texts.items, 0..) |t, i| {
            for (texts.items[i + 1 ..]) |t2| {
                if (std.mem.eql(u8, t, t2)) {
                    var seen = false;
                    for (dups.items) |d| {
                        if (std.mem.eql(u8, d, t)) seen = true;
                    }
                    if (!seen) try dups.append(self.alloc, t);
                    break;
                }
            }
        }
        if (dups.items.len > 0) {
            var fact = ExprFact{ .kind = "switch", .line = 0, .column = 0 };
            const lc = self.lineCol(ast.nodeMainToken(node));
            fact.line = lc.line;
            fact.column = lc.column;
            fact.duplicate_case_items = try dups.toOwnedSlice(self.alloc);
            try self.expr_facts.append(self.alloc, fact);
        }
        try self.walkNode(sw.ast.condition);
        for (sw.ast.cases) |case_node| {
            try self.walkNode(case_node);
        }
    }

    fn walkTypedInit(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        const lhs = switch (ast.nodeTag(node)) {
            .struct_init_one, .struct_init_one_comma => ast.nodeData(node).node_and_opt_node[0],
            else => ast.nodeData(node).node_and_extra[0],
        };
        var fact = ExprFact{ .kind = "typed_init", .line = 0, .column = 0 };
        const lc = self.lineCol(ast.firstToken(node));
        fact.line = lc.line;
        fact.column = lc.column;
        fact.type_name = self.nodeText(lhs);
        fact.context = switch (self.stmt_ctx.kind) {
            .return_stmt => "return",
            .var_init => "var_decl",
            .arg => "arg",
            .none => "other",
        };
        fact.context_type = self.stmt_ctx.context_type;
        try self.expr_facts.append(self.alloc, fact);
        try self.walkChildren(node);
    }

    fn walkFieldAccess(self: *Walker, node: Node.Index) !void {
        const ast = self.ast;
        const lhs, const field_tok = ast.nodeData(node).node_and_token;
        const receiver_node = self.unwrapGrouped(lhs);
        if (ast.nodeTag(receiver_node) == .identifier) {
            const receiver = self.tokenText(ast.nodeMainToken(receiver_node));
            const member = self.tokenText(field_tok);
            if (receiver.len > 0 and member.len > 0) {
                var fact = ExprFact{ .kind = "field_access", .line = 0, .column = 0 };
                const lc = self.lineCol(field_tok);
                fact.line = lc.line;
                fact.column = lc.column;
                fact.receiver = receiver;
                fact.member = member;
                fact.receiver_type = self.local_types.get(receiver) orelse "";
                if (fact.receiver_type.len > 0) {
                    const type_name = lastSegment(fact.receiver_type);
                    if (self.type_members.get(type_name)) |tm| {
                        if (tm.decls.contains(member) and !tm.fields.contains(member)) {
                            // Methods (self receiver) are called through
                            // instances legitimately; only static decls
                            // should go through the type.
                            const is_method = if (tm.infos.get(member)) |info|
                                (std.mem.eql(u8, info.kind, "fn") and
                                    (std.mem.eql(u8, info.first_param_name, "self") or
                                        std.mem.startsWith(u8, info.first_param_type, "*")))
                            else
                                false;
                            fact.member_is_decl = !is_method;
                        }
                    }
                }
                try self.expr_facts.append(self.alloc, fact);
            }
        }
        try self.walkNode(lhs);
    }

    fn walkChildren(self: *Walker, node: Node.Index) error{OutOfMemory}!void {
        var buf: [2]Node.Index = undefined;
        const children = self.childNodes(node, &buf);
        for (children) |c| {
            try self.walkNode(c);
        }
    }

    // ---------------- Fact helpers ----------------

    const InitClassification = struct {
        kind: []const u8,
        import_path: []const u8 = "",
        type_name: []const u8 = "",
    };

    fn classifyInit(self: *Walker, init: Node.Index) InitClassification {
        const ast = self.ast;
        const tag = ast.nodeTag(init);
        switch (tag) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = self.tokenText(ast.nodeMainToken(init));
                if (std.mem.eql(u8, name, "@import")) {
                    return .{ .kind = "import", .import_path = self.importPathOf(init) };
                }
                if (std.mem.eql(u8, name, "@This")) {
                    return .{ .kind = "this" };
                }
                return .{ .kind = "call" };
            },
            .field_access => {
                if (self.rootImportNode(init)) |_| {
                    return .{ .kind = "import", .import_path = self.importPathOfChain(init) };
                }
                return .{ .kind = "field_access" };
            },
            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            => {
                const kw = ast.tokenTag(ast.nodeMainToken(init));
                return .{ .kind = containerKindOfKw(kw) };
            },
            .error_set_decl => return .{ .kind = "error_set" },
            .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => {
                const lhs = switch (tag) {
                    .struct_init_one, .struct_init_one_comma => ast.nodeData(init).node_and_opt_node[0],
                    else => ast.nodeData(init).node_and_extra[0],
                };
                return .{ .kind = "typed_init", .type_name = self.nodeText(lhs) };
            },
            .struct_init_dot, .struct_init_dot_comma, .struct_init_dot_two, .struct_init_dot_two_comma => {
                return .{ .kind = "anon_init" };
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                if (self.rootImportNode(init)) |_| {
                    return .{ .kind = "import", .import_path = self.importPathOfChain(init) };
                }
                return .{ .kind = "call" };
            },
            .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => return .{ .kind = "fn" },
            .merge_error_sets => return .{ .kind = "error_set" },
            .ptr_type,
            .ptr_type_aligned,
            .ptr_type_sentinel,
            .ptr_type_bit_range,
            .array_type,
            .array_type_sentinel,
            .optional_type,
            .error_union,
            .anyframe_type,
            => return .{ .kind = "type_expr" },
            .error_value => return .{ .kind = "error_value" },
            .number_literal => {
                const text = self.nodeText(init);
                const is_float = std.mem.indexOfAny(u8, text, ".eE") != null;
                return .{ .kind = if (is_float) "float" else "int" };
            },
            .string_literal, .multiline_string_literal => return .{ .kind = "string" },
            .identifier => {
                const text = self.nodeText(init);
                if (std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "false")) return .{ .kind = "bool" };
                if (std.mem.eql(u8, text, "null")) return .{ .kind = "null" };
                if (std.mem.eql(u8, text, "undefined")) return .{ .kind = "undefined" };
                return .{ .kind = "identifier" };
            },
            .enum_literal => return .{ .kind = "enum_literal" },
            else => return .{ .kind = "other" },
        }
    }

    /// Whether `node_in` is a function or function-pointer type expression
    /// (`fn (...) ...`, `*const fn (...) ...`, `?*const fn (...) ...`).
    fn isFnTypeExpr(self: *Walker, node_in: Node.Index) bool {
        const ast = self.ast;
        var node = self.unwrapGrouped(node_in);
        var depth: usize = 0;
        while (depth < 16) : (depth += 1) {
            switch (ast.nodeTag(node)) {
                .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => return true,
                .optional_type => node = self.unwrapGrouped(ast.nodeData(node).node),
                .ptr_type_aligned, .ptr_type_sentinel => node = self.unwrapGrouped(ast.nodeData(node).opt_node_and_node[1]),
                .ptr_type, .ptr_type_bit_range => node = self.unwrapGrouped(ast.nodeData(node).extra_and_node[1]),
                else => return false,
            }
        }
        return false;
    }

    /// Whether `node_in` is rooted at an `@import(...)` call or an imported
    /// module identifier (possibly through field accesses like `std.mem`).
    fn isImportRooted(self: *Walker, node_in: Node.Index) bool {
        const ast = self.ast;
        var node = self.unwrapGrouped(node_in);
        var depth: usize = 0;
        while (depth < 32) : (depth += 1) {
            switch (ast.nodeTag(node)) {
                .field_access => {
                    node = self.unwrapGrouped(ast.nodeData(node).node_and_token[0]);
                },
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                    return std.mem.eql(u8, self.tokenText(ast.nodeMainToken(node)), "@import");
                },
                .identifier => {
                    const ident = self.tokenText(ast.nodeMainToken(node));
                    if (self.file_decls.get(ident)) |info| {
                        return std.mem.eql(u8, info.init_kind, "import");
                    }
                    return false;
                },
                else => return false,
            }
        }
        return false;
    }

    /// Whether a `const`/`var` initializer produces or aliases a function value.
    fn initIsFn(self: *Walker, init_node: Node.Index, type_node: ?Node.Index, init_kind: []const u8) bool {
        if (std.mem.eql(u8, init_kind, "fn")) return true;
        if (type_node) |tn| {
            if (self.isFnTypeExpr(tn)) return true;
        }
        const ast = self.ast;
        const node = self.unwrapGrouped(init_node);
        switch (ast.nodeTag(node)) {
            .identifier => {
                const ident = self.tokenText(ast.nodeMainToken(node));
                if (self.file_decls.get(ident)) |info| {
                    return std.mem.eql(u8, info.kind, "fn");
                }
                return false;
            },
            .field_access => {
                const lhs_raw, const field_tok = ast.nodeData(node).node_and_token;
                const lhs = self.unwrapGrouped(lhs_raw);
                const member = self.tokenText(field_tok);
                // Inline namespace idiom: `struct { fn run(...) ... }.run`.
                switch (ast.nodeTag(lhs)) {
                    .container_decl,
                    .container_decl_trailing,
                    .container_decl_two,
                    .container_decl_two_trailing,
                    .container_decl_arg,
                    .container_decl_arg_trailing,
                    .tagged_union,
                    .tagged_union_trailing,
                    .tagged_union_two,
                    .tagged_union_two_trailing,
                    .tagged_union_enum_tag,
                    .tagged_union_enum_tag_trailing,
                    => {
                        for (self.containerMembers(lhs)) |m| {
                            switch (ast.nodeTag(m)) {
                                .fn_decl, .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
                                    const proto = self.fnProtoOf(m);
                                    if (proto.name_token) |t| {
                                        if (std.mem.eql(u8, self.tokenText(t), member)) return true;
                                    }
                                },
                                else => {},
                            }
                        }
                        return false;
                    },
                    .identifier => {
                        const lhs_name = self.tokenText(ast.nodeMainToken(lhs));
                        if (self.type_members.get(lhs_name)) |tm| {
                            if (tm.infos.get(member)) |info| {
                                return std.mem.eql(u8, info.kind, "fn");
                            }
                        }
                    },
                    else => {},
                }
                // Cross-file import member alias: `@import("...").camelFn` or
                // `mod.camelFn` where `mod` is an import and the member is camelCase.
                if (self.isImportRooted(lhs) and std.mem.eql(u8, classifyCase(member), "camel")) {
                    return true;
                }
                return false;
            },
            else => return false,
        }
    }

    /// If the expression is rooted at an `@import(...)` call (possibly
    /// through field access / calls), return that builtin call node.
    fn rootImportNode(self: *Walker, node_in: Node.Index) ?Node.Index {
        const ast = self.ast;
        var node = self.unwrapGrouped(node_in);
        var depth: usize = 0;
        while (depth < 32) : (depth += 1) {
            switch (ast.nodeTag(node)) {
                .field_access => {
                    node = self.unwrapGrouped(ast.nodeData(node).node_and_token[0]);
                },
                .call, .call_comma, .call_one, .call_one_comma => {
                    const call = self.callOf(node);
                    node = self.unwrapGrouped(call.ast.fn_expr);
                },
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                    const name = self.tokenText(ast.nodeMainToken(node));
                    if (std.mem.eql(u8, name, "@import")) {
                        return node;
                    }
                    return null;
                },
                else => return null,
            }
        }
        return null;
    }

    fn importPathOfChain(self: *Walker, node_in: Node.Index) []const u8 {
        const n = self.rootImportNode(node_in) orelse return "";
        return self.importPathOf(n);
    }

    fn importPathOf(self: *Walker, node: Node.Index) []const u8 {
        const ast = self.ast;
        const args = self.builtinArgs(node);
        if (args.len != 1) return "";
        if (ast.nodeTag(args[0]) != .string_literal) return "";
        return unquote(self.tokenText(ast.nodeMainToken(args[0])));
    }

    fn calleeDocDeprecated(self: *Walker, callee: []const u8) bool {
        if (callee.len == 0) return false;
        if (std.mem.indexOfScalar(u8, callee, '.')) |dot| {
            const container = callee[0..dot];
            const member = callee[dot + 1 ..];
            if (self.type_members.get(container)) |tm| {
                if (tm.infos.get(member)) |info| return info.doc_deprecated;
            }
            return false;
        }
        if (self.file_decls.get(callee)) |info| return info.doc_deprecated;
        return false;
    }

    fn argFactOf(self: *Walker, arg: Node.Index) !ArgFact {
        const ast = self.ast;
        var fact = ArgFact{
            .kind = exprKindOf(ast, arg),
            .text = "",
            .type_name = "",
            .has_placeholders = false,
            .call_callee = "",
            .call_arg_texts = &.{},
        };
        switch (ast.nodeTag(arg)) {
            .string_literal => {
                fact.text = unquote(self.tokenText(ast.nodeMainToken(arg)));
                fact.has_placeholders = hasFormatPlaceholders(fact.text);
            },
            .identifier, .enum_literal, .number_literal => {
                fact.text = self.nodeText(arg);
            },
            .struct_init_dot, .struct_init_dot_comma, .struct_init_dot_two, .struct_init_dot_two_comma => {
                // `.{}` with no fields is the empty tuple.
                if (anonInitFieldCount(ast, arg) == 0) fact.kind = "empty_tuple";
            },
            .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => {
                const lhs = switch (ast.nodeTag(arg)) {
                    .struct_init_one, .struct_init_one_comma => ast.nodeData(arg).node_and_opt_node[0],
                    else => ast.nodeData(arg).node_and_extra[0],
                };
                fact.type_name = self.nodeText(lhs);
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                const call = self.callOf(arg);
                const callee = self.resolveCallee(call.ast.fn_expr);
                fact.call_callee = callee.resolved;
                var texts = std.ArrayList([]const u8).empty;
                for (call.ast.params) |p| {
                    const t = self.nodeText(p);
                    try texts.append(self.alloc, if (t.len > 48) t[0..48] else t);
                }
                fact.call_arg_texts = try texts.toOwnedSlice(self.alloc);
            },
            else => {},
        }
        return fact;
    }

    /// The member name of the caught expression's callee when it is a
    /// one-level method call (`x.print(..)`), else "".
    fn caughtCallMember(self: *Walker, caught: Node.Index) []const u8 {
        const ast = self.ast;
        const unwrapped = self.unwrapGrouped(caught);
        switch (ast.nodeTag(unwrapped)) {
            .call, .call_comma, .call_one, .call_one_comma => {},
            else => return "",
        }
        const call = self.callOf(unwrapped);
        const fn_expr = self.unwrapGrouped(call.ast.fn_expr);
        if (ast.nodeTag(fn_expr) != .field_access) return "";
        return self.tokenText(ast.nodeData(fn_expr).node_and_token[1]);
    }

    fn classifyCatchBody(self: *Walker, body: Node.Index, payload_name: []const u8) []const u8 {
        const ast = self.ast;
        const b = self.unwrapGrouped(body);
        switch (ast.nodeTag(b)) {
            .block_two, .block_two_semicolon => {
                const x, const y = ast.nodeData(b).opt_node_and_opt_node;
                if (x.unwrap() == null and y.unwrap() == null) return "empty";
                return "other";
            },
            .block, .block_semicolon => {
                const extra_index = ast.nodeData(b).extra_range;
                const members = ast.extraDataSlice(extra_index, Node.Index);
                if (members.len == 0) return "empty";
                return "other";
            },
            .unreachable_literal => return "unreachable",
            .@"return" => {
                const operand = ast.nodeData(b).opt_node.unwrap();
                if (operand) |op| {
                    const opu = self.unwrapGrouped(op);
                    if (ast.nodeTag(opu) == .identifier) {
                        const name = self.tokenText(ast.nodeMainToken(opu));
                        if (payload_name.len > 0 and std.mem.eql(u8, name, payload_name)) {
                            return "return_error";
                        }
                    }
                }
                return "return_other";
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                const call = self.callOf(b);
                const callee = self.resolveCallee(call.ast.fn_expr);
                if (std.mem.eql(u8, callee.resolved, "@panic")) return "panic";
                return "call";
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = self.tokenText(ast.nodeMainToken(b));
                if (std.mem.eql(u8, name, "@panic")) return "panic";
                return "call";
            },
            else => return "other",
        }
    }

    // ---------------- full.* helpers ----------------

    /// Like `ast.fnProtoSimple`/`fnProtoOne`, but the returned params slice
    /// is arena-allocated so it stays valid across recursive walks.
    fn fnProtoOf(self: *Walker, node: Node.Index) Ast.full.FnProto {
        const ast = self.ast;
        var buf: [1]Node.Index = undefined;
        switch (ast.nodeTag(node)) {
            .fn_proto_simple => {
                var proto = ast.fnProtoSimple(&buf, node);
                proto.ast.params = self.dupeNodes(proto.ast.params);
                return proto;
            },
            .fn_proto_one => {
                var proto = ast.fnProtoOne(&buf, node);
                proto.ast.params = self.dupeNodes(proto.ast.params);
                return proto;
            },
            .fn_proto_multi => return ast.fnProtoMulti(node),
            .fn_proto => return ast.fnProto(node),
            .fn_decl => {
                const proto_node = ast.nodeData(node).node_and_node[0];
                return self.fnProtoOf(proto_node);
            },
            else => unreachable,
        }
    }

    fn dupeNodes(self: *Walker, nodes: []const Node.Index) []Node.Index {
        if (nodes.len == 0) return &.{};
        const out = self.alloc.alloc(Node.Index, nodes.len) catch return &.{};
        @memcpy(out, nodes);
        return out;
    }

    fn varDeclOf(self: *Walker, node: Node.Index) Ast.full.VarDecl {
        const ast = self.ast;
        switch (ast.nodeTag(node)) {
            .global_var_decl => return ast.globalVarDecl(node),
            .local_var_decl => return ast.localVarDecl(node),
            .simple_var_decl => return ast.simpleVarDecl(node),
            .aligned_var_decl => return ast.alignedVarDecl(node),
            else => unreachable,
        }
    }

    fn varDeclName(self: *Walker, vd: Ast.full.VarDecl) []const u8 {
        const ast = self.ast;
        if (ast.tokenTag(vd.ast.mut_token + 1) == .identifier) {
            return self.tokenText(vd.ast.mut_token + 1);
        }
        return "";
    }

    fn containerFieldOf(self: *Walker, node: Node.Index) Ast.full.ContainerField {
        const ast = self.ast;
        switch (ast.nodeTag(node)) {
            .container_field => return ast.containerField(node),
            .container_field_align => return ast.containerFieldAlign(node),
            .container_field_init => return ast.containerFieldInit(node),
            else => unreachable,
        }
    }

    /// Like `ast.callOne`, but the returned params slice is arena-allocated
    /// so it stays valid across recursive walks.
    fn callOf(self: *Walker, node: Node.Index) Ast.full.Call {
        const ast = self.ast;
        switch (ast.nodeTag(node)) {
            .call, .call_comma => return ast.callFull(node),
            .call_one, .call_one_comma => {
                var buf: [1]Node.Index = undefined;
                var call = ast.callOne(&buf, node);
                call.ast.params = self.dupeNodes(call.ast.params);
                return call;
            },
            else => unreachable,
        }
    }

    fn builtinArgs(self: *Walker, node: Node.Index) []const Node.Index {
        const ast = self.ast;
        switch (ast.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma => {
                const a, const b = ast.nodeData(node).opt_node_and_opt_node;
                if (a.unwrap() == null and b.unwrap() == null) return &.{};
                if (a.unwrap() == null) return blk: {
                    const arr = self.alloc.alloc(Node.Index, 1) catch return &.{};
                    arr[0] = b.unwrap().?;
                    break :blk arr;
                };
                if (b.unwrap() == null) return blk: {
                    const arr = self.alloc.alloc(Node.Index, 1) catch return &.{};
                    arr[0] = a.unwrap().?;
                    break :blk arr;
                };
                const arr = self.alloc.alloc(Node.Index, 2) catch return &.{};
                arr[0] = a.unwrap().?;
                arr[1] = b.unwrap().?;
                return arr;
            },
            .builtin_call, .builtin_call_comma => {
                const extra_index = ast.nodeData(node).extra_range;
                return ast.extraDataSlice(extra_index, Node.Index);
            },
            else => return &.{},
        }
    }

    fn containerMembers(self: *Walker, node: Node.Index) []const Node.Index {
        const ast = self.ast;
        switch (ast.nodeTag(node)) {
            .container_decl_two, .container_decl_two_trailing, .tagged_union_two, .tagged_union_two_trailing => {
                const a, const b = ast.nodeData(node).opt_node_and_opt_node;
                const arr = self.alloc.alloc(Node.Index, 2) catch return &.{};
                var n: usize = 0;
                if (a.unwrap()) |x| {
                    arr[n] = x;
                    n += 1;
                }
                if (b.unwrap()) |x| {
                    arr[n] = x;
                    n += 1;
                }
                return arr[0..n];
            },
            .container_decl_arg, .container_decl_arg_trailing, .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => {
                const first, const extra_index = ast.nodeData(node).node_and_extra;
                const range = ast.extraData(extra_index, Node.SubRange);
                const members = ast.extraDataSlice(range, Node.Index);
                const all = self.alloc.alloc(Node.Index, members.len + 1) catch return &.{};
                all[0] = first;
                @memcpy(all[1..], members);
                return all;
            },
            else => {
                const extra_index = ast.nodeData(node).extra_range;
                return ast.extraDataSlice(extra_index, Node.Index);
            },
        }
    }

    /// Generic child extraction based on documented Node data layouts.
    /// (Adapted from the MIT-licensed zlint AST walker.)
    fn childNodes(self: *Walker, node: Node.Index, buf: *[2]Node.Index) []const Node.Index {
        const ast = self.ast;
        const tag = ast.nodeTag(node);
        switch (tag) {
            .deref,
            .@"defer",
            .@"errdefer",
            .@"suspend",
            .@"resume",
            .@"comptime",
            .@"nosuspend",
            .@"try",
            .bool_not,
            .negation,
            .bit_not,
            .negation_wrap,
            .address_of,
            .optional_type,
            => {
                buf[0] = ast.nodeData(node).node;
                return buf[0..1];
            },

            .@"return" => {
                if (ast.nodeData(node).opt_node.unwrap()) |n| {
                    buf[0] = n;
                    return buf[0..1];
                }
                return &.{};
            },

            .@"catch",
            .equal_equal,
            .bang_equal,
            .less_than,
            .greater_than,
            .less_or_equal,
            .greater_or_equal,
            .assign_mul,
            .assign_div,
            .assign_mod,
            .assign_add,
            .assign_sub,
            .assign_shl,
            .assign_shl_sat,
            .assign_shr,
            .assign_bit_and,
            .assign_bit_xor,
            .assign_bit_or,
            .assign_mul_wrap,
            .assign_add_wrap,
            .assign_sub_wrap,
            .assign_mul_sat,
            .assign_add_sat,
            .assign_sub_sat,
            .assign,
            .merge_error_sets,
            .mul,
            .div,
            .mod,
            .mul_wrap,
            .mul_sat,
            .add,
            .sub,
            .cat,
            .add_wrap,
            .sub_wrap,
            .add_sat,
            .sub_sat,
            .shl,
            .shl_sat,
            .shr,
            .bit_and,
            .bit_xor,
            .bit_or,
            .@"orelse",
            .bool_and,
            .bool_or,
            .array_access,
            .array_init_one,
            .array_init_one_comma,
            .switch_range,
            .error_union,
            .while_simple,
            .for_simple,
            .if_simple,
            .fn_decl,
            .container_field_align,
            => {
                const pair = ast.nodeData(node).node_and_node;
                buf[0] = pair[0];
                buf[1] = pair[1];
                return buf[0..2];
            },

            .simple_var_decl,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .fn_proto_simple,
            .builtin_call_two,
            .builtin_call_two_comma,
            .container_decl_two,
            .container_decl_two_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .block_two,
            .block_two_semicolon,
            => {
                const pair = ast.nodeData(node).opt_node_and_opt_node;
                var n: usize = 0;
                if (pair[0].unwrap()) |x| {
                    buf[n] = x;
                    n += 1;
                }
                if (pair[1].unwrap()) |x| {
                    buf[n] = x;
                    n += 1;
                }
                return buf[0..n];
            },

            .aligned_var_decl,
            .container_field_init,
            .struct_init_one,
            .struct_init_one_comma,
            .call_one,
            .call_one_comma,
            .for_range,
            => {
                const a, const b = ast.nodeData(node).node_and_opt_node;
                buf[0] = a;
                if (b.unwrap()) |x| {
                    buf[1] = x;
                    return buf[0..2];
                }
                return buf[0..1];
            },

            .ptr_type_aligned,
            .ptr_type_sentinel,
            .switch_case_one,
            .switch_case_inline_one,
            => {
                const a, const b = ast.nodeData(node).opt_node_and_node;
                var n: usize = 0;
                if (a.unwrap()) |x| {
                    buf[n] = x;
                    n += 1;
                }
                buf[n] = b;
                n += 1;
                return buf[0..n];
            },

            .array_init,
            .array_init_comma,
            .struct_init,
            .struct_init_comma,
            .call,
            .call_comma,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            .container_field,
            => {
                // data: [type/arg/cond node, ExtraIndex to SubRange of nodes]
                const first, const extra_index = ast.nodeData(node).node_and_extra;
                const range = ast.extraData(extra_index, Node.SubRange);
                const members = ast.extraDataSlice(range, Node.Index);
                const all = self.alloc.alloc(Node.Index, members.len + 1) catch return &.{};
                all[0] = first;
                @memcpy(all[1..], members);
                return all;
            },

            // These node_and_extra layouts point at non-SubRange extra
            // structs; extract children via the full.* helpers.
            .slice_open => {
                const sl = ast.sliceOpen(node);
                var n: usize = 0;
                buf[n] = sl.ast.sliced;
                n += 1;
                if (sl.ast.sentinel.unwrap()) |sent| {
                    if (n < buf.len) {
                        buf[n] = sent;
                        n += 1;
                    }
                }
                return buf[0..n];
            },
            .slice, .slice_sentinel => {
                const sl = switch (tag) {
                    .slice_sentinel => ast.sliceSentinel(node),
                    else => ast.slice(node),
                };
                var children = std.ArrayList(Node.Index).empty;
                children.append(self.alloc, sl.ast.sliced) catch {};
                if (sl.ast.sentinel.unwrap()) |sent| {
                    children.append(self.alloc, sent) catch {};
                }
                // (Slice start/end bounds are token-encoded in this
                // layout and are not walked; they are near-always plain
                // identifiers.)
                return children.items;
            },
            .array_type_sentinel => {
                const at = ast.arrayTypeSentinel(node);
                var n: usize = 0;
                buf[n] = at.ast.elem_count;
                n += 1;
                if (at.ast.sentinel.unwrap()) |sent| {
                    if (n < buf.len) {
                        buf[n] = sent;
                        n += 1;
                    }
                }
                return buf[0..n];
            },
            .array_type => {
                const at = ast.arrayType(node);
                buf[0] = at.ast.elem_count;
                buf[1] = at.ast.elem_type;
                return buf[0..2];
            },
            .@"asm", .asm_simple => {
                // asm templates/operands rarely contain lintable nodes;
                // walk only the template expression.
                const a = if (tag == .asm_simple) ast.asmSimple(node) else ast.asmFull(node);
                buf[0] = a.ast.template;
                return buf[0..1];
            },

            .assign_destructure,
            .switch_case,
            .switch_case_inline,
            .ptr_type,
            .ptr_type_bit_range,
            => {
                const extra_index, const n = ast.nodeData(node).extra_and_node;
                _ = extra_index;
                buf[0] = n;
                return buf[0..1];
            },

            .field_access,
            .unwrap_optional,
            .grouped_expression,
            .asm_input,
            => {
                buf[0] = ast.nodeData(node).node_and_token[0];
                return buf[0..1];
            },

            .anyframe_type => {
                buf[0] = ast.nodeData(node).token_and_node[1];
                return buf[0..1];
            },

            .test_decl => {
                buf[0] = ast.nodeData(node).opt_token_and_node[1];
                return buf[0..1];
            },

            .asm_output => {
                if (ast.nodeData(node).opt_node_and_token[0].unwrap()) |n| {
                    buf[0] = n;
                    return buf[0..1];
                }
                return &.{};
            },

            .@"continue", .@"break" => {
                if (ast.nodeData(node).opt_token_and_opt_node[1].unwrap()) |n| {
                    buf[0] = n;
                    return buf[0..1];
                }
                return &.{};
            },

            .root,
            .array_init_dot,
            .array_init_dot_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .builtin_call,
            .builtin_call_comma,
            .container_decl,
            .container_decl_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .block,
            .block_semicolon,
            => {
                const extra_index = ast.nodeData(node).extra_range;
                return ast.extraDataSlice(extra_index, Node.Index);
            },

            else => return &.{},
        }
    }

    // ---------------- Document ----------------

    fn buildDocument(self: *Walker, display_path: []const u8) !Value {
        var b = MapBuilder.init();
        const a = self.alloc;
        const name = std.fs.path.basename(display_path);
        const stem = if (std.mem.endsWith(u8, name, ".zig")) name[0 .. name.len - 4] else name;

        try b.putString(a, "path", display_path);
        try b.putString(a, "name", name);
        try b.putString(a, "stem", stem);
        try b.putString(a, "stem_case", classifyCase(stem));
        try b.putInt(a, "byte_size", @intCast(self.source.len));

        var line_count: i64 = 1;
        for (self.source) |c| {
            if (c == '\n') line_count += 1;
        }
        try b.putInt(a, "line_count", line_count);

        // Parse errors.
        var parse_errors = std.ArrayList(Value).empty;
        for (self.ast.errors) |err| {
            const offset = self.ast.errorOffset(err);
            var aw = std.Io.Writer.Allocating.init(a);
            self.ast.renderError(err, &aw.writer) catch {};
            const line = lineOfOffset(self.source, offset);
            const text = std.fmt.allocPrint(a, "line {d}: {s}", .{ line, aw.written() }) catch continue;
            try parse_errors.append(a, .{ .string_t = text });
        }
        try b.putList(a, "parse_errors", parse_errors.items);

        // Root-level facts.
        var has_fields = false;
        var field_names = std.ArrayList(Value).empty;
        var has_tests = false;
        for (self.ast.rootDecls()) |decl| {
            switch (self.ast.nodeTag(decl)) {
                .container_field, .container_field_align, .container_field_init => {
                    has_fields = true;
                    const f = self.containerFieldOf(decl);
                    try field_names.append(a, .{ .string_t = self.tokenText(f.ast.main_token) });
                },
                .test_decl => has_tests = true,
                else => {},
            }
        }
        try b.putBool(a, "has_top_level_fields", has_fields);
        try b.putList(a, "top_level_field_names", field_names.items);
        try b.putBool(a, "has_tests", has_tests);
        try b.putBool(a, "is_empty", self.ast.rootDecls().len == 0 and self.ast.errors.len == 0);

        // Imports.
        var imports = std.ArrayList(Value).empty;
        for (self.import_names.items, 0..) |iname, idx| {
            var ib = MapBuilder.init();
            try ib.putString(a, "name", iname);
            try ib.putString(a, "path", self.import_paths.items[idx]);
            const tok = self.declTokenOfName(iname);
            const lc: LineCol = if (tok) |t| self.lineCol(t) else .{ .line = 1, .column = 1 };
            try ib.putInt(a, "line", lc.line);
            try ib.putInt(a, "index", @intCast(idx));
            try ib.putInt(a, "section", self.import_sections.items[idx]);
            try imports.append(a, try ib.finish(a));
        }
        try b.putList(a, "imports", imports.items);

        // File-scope type names.
        var type_names = std.ArrayList(Value).empty;
        var dit = self.file_decls.iterator();
        while (dit.next()) |entry| {
            if (entry.value_ptr.is_type_decl) {
                try type_names.append(a, .{ .string_t = entry.key_ptr.* });
            }
        }
        try b.putList(a, "type_names", type_names.items);

        return b.finish(a);
    }

    fn declTokenOfName(self: *Walker, name: []const u8) ?TokenIndex {
        for (self.ast.rootDecls()) |decl| {
            switch (self.ast.nodeTag(decl)) {
                .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                    const vd = self.varDeclOf(decl);
                    if (std.mem.eql(u8, self.varDeclName(vd), name)) {
                        return vd.ast.mut_token + 1;
                    }
                },
                else => {},
            }
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
// Helpers

fn isContainerInitKind(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "struct") or std.mem.eql(u8, kind, "enum") or
        std.mem.eql(u8, kind, "union") or std.mem.eql(u8, kind, "opaque");
}

fn isTypeInitKind(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "struct") or std.mem.eql(u8, kind, "enum") or
        std.mem.eql(u8, kind, "union") or std.mem.eql(u8, kind, "opaque") or
        std.mem.eql(u8, kind, "error_set");
}

fn containerKindOfKw(kw: std.zig.Token.Tag) []const u8 {
    return switch (kw) {
        .keyword_struct => "struct",
        .keyword_enum => "enum",
        .keyword_union => "union",
        .keyword_opaque => "opaque",
        else => "struct",
    };
}

fn importSection(path: []const u8) i64 {
    if (std.mem.eql(u8, path, "std")) return 0;
    if (std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, ".zon")) return 2;
    return 1;
}

fn docLineIsDeprecated(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "Deprecated")) return false;
    const rest = line["Deprecated".len..];
    if (rest.len == 0) return false;
    if (rest[0] == ':' or rest[0] == ';' or rest[0] == ',') return true;
    if (std.mem.startsWith(u8, rest, " in favor of")) return true;
    return false;
}

fn unquote(text: []const u8) []const u8 {
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') {
        return text[1 .. text.len - 1];
    }
    return text;
}

fn hasFormatPlaceholders(fmt: []const u8) bool {
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] == '{') {
            if (i + 1 < fmt.len and fmt[i + 1] == '{') {
                i += 2;
                continue;
            }
            if (i + 1 < fmt.len and fmt[i + 1] != '}' and fmt[i + 1] != '{') return true;
        }
        i += 1;
    }
    return false;
}

fn containsBang(text: []const u8) bool {
    return std.mem.indexOfScalar(u8, text, '!') != null;
}

fn lastSegment(dotted: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, dotted, '.')) |dot| {
        return dotted[dot + 1 ..];
    }
    return dotted;
}

fn prefixAtDotBoundary(path: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    if (path.len == prefix.len) return true;
    return path[prefix.len] == '.';
}

fn lineOfOffset(source: []const u8, offset: usize) usize {
    var line: usize = 1;
    for (source[0..@min(offset, source.len)]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
}

fn anonInitFieldCount(ast: *const Ast, node: Node.Index) usize {
    switch (ast.nodeTag(node)) {
        .struct_init_dot_two, .struct_init_dot_two_comma => {
            const a, const b = ast.nodeData(node).opt_node_and_opt_node;
            var n: usize = 0;
            if (a.unwrap() != null) n += 1;
            if (b.unwrap() != null) n += 1;
            return n;
        },
        .struct_init_dot, .struct_init_dot_comma => {
            const extra_index = ast.nodeData(node).extra_range;
            return ast.extraDataSlice(extra_index, Node.Index).len;
        },
        else => return 0,
    }
}

fn exprKindOf(ast: *const Ast, node: Node.Index) []const u8 {
    return switch (ast.nodeTag(node)) {
        .string_literal, .multiline_string_literal => "string",
        .number_literal => "int",
        .identifier => "identifier",
        .enum_literal => "enum_literal",
        .bool_and => "binary_and",
        .bool_or => "binary_or",
        .struct_init_dot, .struct_init_dot_comma, .struct_init_dot_two, .struct_init_dot_two_comma => "anon_init",
        .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => "typed_init",
        .array_init_dot, .array_init_dot_comma, .array_init_dot_two, .array_init_dot_two_comma => "empty_tuple",
        .call, .call_comma, .call_one, .call_one_comma => "call",
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => "builtin_call",
        .@"try" => "try",
        .@"catch" => "catch",
        .unreachable_literal => "unreachable",
        .error_value => "error_value",
        else => "other",
    };
}

// ---------------------------------------------------------------------------
// CEL conversion

fn declFactToCel(a: std.mem.Allocator, f: DeclFact, handle: i64) !Value {
    var b = MapBuilder.init();
    try b.putString(a, "kind", f.kind);
    try b.putString(a, "name", f.name);
    try b.putString(a, "name_case", f.name_case);
    try b.putBool(a, "is_pub", f.is_pub);
    try b.putBool(a, "is_export", f.is_export);
    try b.putBool(a, "is_extern", f.is_extern);
    try b.putBool(a, "is_comptime", f.is_comptime);
    try b.putBool(a, "is_container_level", f.is_container_level);
    try b.putBool(a, "is_discard", f.is_discard);
    try b.putBool(a, "has_doc", f.has_doc);
    try b.putString(a, "doc", f.doc);
    try b.putBool(a, "doc_deprecated", f.doc_deprecated);
    try b.putInt(a, "references", f.references);
    try b.putString(a, "init_kind", f.init_kind);
    try b.putString(a, "import_path", f.import_path);
    try b.putString(a, "init_type_name", f.init_type_name);
    try b.putBool(a, "has_type_annotation", f.has_type_annotation);
    try b.putString(a, "type_annotation", f.type_annotation);
    var params = try a.alloc(Value, f.params.len);
    for (f.params, 0..) |p, i| {
        var pb = MapBuilder.init();
        try pb.putString(a, "name", p.name);
        try pb.putString(a, "type", p.type_text);
        try pb.putInt(a, "position", p.position);
        try pb.putBool(a, "is_comptime", p.is_comptime);
        params[i] = try pb.finish(a);
    }
    try b.putList(a, "params", params);
    try b.putString(a, "return_type", f.return_type);
    try b.putBool(a, "returns_type", f.returns_type);
    try b.putBool(a, "has_error_union_return", f.has_error_union_return);
    try b.putBool(a, "is_type_decl", f.is_type_decl);
    try b.putString(a, "container_kind", f.container_kind);
    try b.putString(a, "container_name", f.container_name);
    try b.putStringList(a, "assignments", f.assignments);
    try b.putBool(a, "body_has_try", f.body_has_try);
    try b.putBool(a, "body_has_catch", f.body_has_catch);
    try b.putBool(a, "body_has_error_literal", f.body_has_error_literal);
    try b.putBool(a, "body_has_return_call", f.body_has_return_call);
    try b.putStringList(a, "body_calls", f.body_calls);
    try b.putStringList(a, "private_types_in_signature", f.private_types);
    try b.putStringList(a, "private_error_sets_in_return", f.private_error_sets);
    try b.putString(a, "import_prev_path", f.import_prev_path);
    try b.putInt(a, "import_section", f.import_section);
    try b.putInt(a, "import_prev_section", f.import_prev_section);
    try b.putInt(a, "handle", handle);
    try b.putBool(a, "in_test", f.in_test);
    try b.putBool(a, "has_safety_comment", f.has_safety_comment);
    try b.putString(a, "enclosing_fn_name", f.enclosing_fn_name);
    try b.putBool(a, "init_is_fn", f.init_is_fn);
    try b.putBool(a, "addr_taken_before_read", f.addr_taken_before_read);
    return b.finish(a);
}

fn callFactToCel(a: std.mem.Allocator, f: CallFact, handle: i64) !Value {
    var b = MapBuilder.init();
    try b.putString(a, "callee", f.callee);
    try b.putString(a, "callee_raw", f.callee_raw);
    var args = try a.alloc(Value, f.args.len);
    for (f.args, 0..) |arg, i| {
        var ab = MapBuilder.init();
        try ab.putString(a, "kind", arg.kind);
        try ab.putString(a, "text", arg.text);
        try ab.putString(a, "type_name", arg.type_name);
        try ab.putBool(a, "has_placeholders", arg.has_placeholders);
        try ab.putString(a, "call_callee", arg.call_callee);
        try ab.putStringList(a, "call_arg_texts", arg.call_arg_texts);
        args[i] = try ab.finish(a);
    }
    try b.putList(a, "args", args);
    try b.putInt(a, "arg_count", @intCast(f.args.len));
    try b.putBool(a, "in_test", f.in_test);
    try b.putBool(a, "in_defer", f.in_defer);
    try b.putBool(a, "is_discarded", f.is_discarded);
    try b.putBool(a, "alias_available", f.alias_available);
    try b.putString(a, "alias", f.alias);
    try b.putBool(a, "callee_doc_deprecated", f.callee_doc_deprecated);
    try b.putBool(a, "is_top_level_init", f.is_top_level_init);
    try b.putInt(a, "handle", handle);
    return b.finish(a);
}

fn exprFactToCel(a: std.mem.Allocator, f: ExprFact, handle: i64) !Value {
    var b = MapBuilder.init();
    try b.putString(a, "kind", f.kind);
    try b.putBool(a, "has_payload", f.has_payload);
    try b.putString(a, "body_kind", f.body_kind);
    try b.putBool(a, "in_defer", f.in_defer);
    try b.putString(a, "caught_call_member", f.caught_call_member);
    try b.putBool(a, "in_error_fn", f.in_error_fn);
    try b.putString(a, "type_name", f.type_name);
    try b.putString(a, "operand_kind", f.operand_kind);
    try b.putString(a, "operand_type_name", f.operand_type_name);
    try b.putString(a, "context", f.context);
    try b.putString(a, "context_type", f.context_type);
    try b.putBool(a, "is_alias_init", f.is_alias_init);
    try b.putString(a, "receiver", f.receiver);
    try b.putString(a, "member", f.member);
    try b.putString(a, "receiver_type", f.receiver_type);
    try b.putBool(a, "member_is_decl", f.member_is_decl);
    try b.putStringList(a, "duplicate_case_items", f.duplicate_case_items);
    try b.putInt(a, "handle", handle);
    try b.putBool(a, "in_test", f.in_test);
    try b.putString(a, "member_object", f.member_object);
    try b.putBool(a, "address_of_local", f.address_of_local);
    try b.putBool(a, "slice_of_local", f.slice_of_local);
    try b.putBool(a, "fn_returns_pointer", f.fn_returns_pointer);
    try b.putBool(a, "fn_returns_capacity_type", f.fn_returns_capacity_type);
    return b.finish(a);
}

fn lineFactToCel(a: std.mem.Allocator, f: LineFact) !Value {
    var b = MapBuilder.init();
    try b.putInt(a, "number", f.number);
    try b.putInt(a, "length", f.length);
    try b.putString(a, "text", f.text);
    try b.putBool(a, "is_blank", f.is_blank);
    try b.putInt(a, "indent", f.indent);
    return b.finish(a);
}
