//! zel rule diagnostics over the LSP seam: asserts that builtin CEL rules
//! publish `source = "zel"` diagnostics through
//! `features/diagnostics.zig:generateDiagnostics` — the one seam.

const std = @import("std");
const zls = @import("zls");

const Context = @import("context.zig").Context;

const types = zls.lsp.types;

const allocator: std.mem.Allocator = std.testing.allocator;

const Expected = struct {
    code: []const u8,
    line: u32,
    severity: types.Diagnostic.Severity,
};

/// Asserts that every `expected` zel diagnostic is present (same rule id,
/// line, severity) and that no diagnostic with a code in `absent` is.
fn testZelDiagnostics(
    source: []const u8,
    expected: []const Expected,
    absent: []const []const u8,
) !void {
    var context: Context = try .init();
    defer context.deinit();

    const uri = try context.addDocument(.{ .source = source });

    context.server.client_capabilities.supports_publish_diagnostics = true;
    try zls.diagnostics.generateDiagnostics(context.server, context.server.document_store.getHandle(uri).?);

    var actual: std.ArrayList(types.Diagnostic) = .empty;
    try context.server.diagnostics_collection.collectLspDiagnosticsForDocumentTesting(
        uri,
        .@"utf-8",
        context.arena.allocator(),
        &actual,
    );

    var zel_diags: std.ArrayList(types.Diagnostic) = .empty;
    for (actual.items) |d| {
        if (d.source != null and std.mem.eql(u8, d.source.?, "zel")) {
            try zel_diags.append(allocator, d);
        }
    }
    defer zel_diags.deinit(allocator);

    for (expected) |e| {
        var found = false;
        for (zel_diags.items) |d| {
            if (!std.mem.eql(u8, d.code.?.string, e.code)) continue;
            try std.testing.expectEqual(e.line, d.range.start.line);
            try std.testing.expectEqual(e.severity, d.severity orelse unreachable);
            found = true;
        }
        if (!found) {
            std.debug.print("expected zel diagnostic '{s}' not found\n", .{e.code});
            return error.TestUnexpectedResult;
        }
    }
    for (absent) |code| {
        for (zel_diags.items) |d| {
            if (std.mem.eql(u8, d.code.?.string, code)) {
                std.debug.print("zel diagnostic '{s}' should have been suppressed\n", .{code});
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "fn-camel-case publishes as a zel diagnostic" {
    try testZelDiagnostics(
        \\fn BadName() void {}
    , &.{
        .{ .code = "fn-camel-case", .line = 0, .severity = .Warning },
    }, &.{});
}

test "dot-slash-import (ported from ZLS warn_style)" {
    try testZelDiagnostics(
        \\const foo = @import("./foo.zig");
    , &.{
        .{ .code = "dot-slash-import", .line = 0, .severity = .Information },
    }, &.{});
}

test "global-var-decl (ported from ZLS highlight_global_var_declarations)" {
    try testZelDiagnostics(
        \\var foo: u32 = 0;
    , &.{
        .{ .code = "global-var-decl", .line = 0, .severity = .Information },
    }, &.{});
}

test "noqa suppresses per rule" {
    try testZelDiagnostics(
        \\fn BadName() void {} // noqa: fn-camel-case
    , &.{
        .{ .code = "unused-decl", .line = 0, .severity = .Warning },
    }, &.{"fn-camel-case"});
}

test "well-formed file produces no casing diagnostics" {
    try testZelDiagnostics(
        \\fn goodName() void {}
    , &.{}, &.{ "fn-camel-case", "type-fn-pascal-case" });
}

test "must-return-ref (zlint port)" {
    try testZelDiagnostics(
        \\const std = @import("std");
        \\const Foo = struct { list: std.ArrayListUnmanaged(u32) };
        \\fn getList(self: *Foo) std.ArrayListUnmanaged(u32) {
        \\    return self.list;
        \\}
    , &.{
        .{ .code = "must-return-ref", .line = 3, .severity = .Warning },
    }, &.{});
}

test "returned-stack-reference (zlint port)" {
    try testZelDiagnostics(
        \\fn dangling() *u32 {
        \\    var x: u32 = 1;
        \\    return &x;
        \\}
    , &.{
        .{ .code = "returned-stack-reference", .line = 2, .severity = .Error },
    }, &.{});
}

test "unsafe-undefined (zlint port) with exemptions" {
    // flagged: plain undefined init
    try testZelDiagnostics(
        \\var uninit: u32 = undefined;
    , &.{
        .{ .code = "unsafe-undefined", .line = 0, .severity = .Warning },
    }, &.{});
    // exempt: array-typed
    try testZelDiagnostics(
        \\var arr: [4]u8 = undefined;
    , &.{}, &.{"unsafe-undefined"});
    // exempt: SAFETY comment above
    try testZelDiagnostics(
        \\// SAFETY: written before read.
        \\var excused: u32 = undefined;
    , &.{}, &.{"unsafe-undefined"});
    // exempt: inside a test block
    try testZelDiagnostics(
        \\test "t" {
        \\    var t: u32 = undefined;
        \\    _ = t;
        \\}
    , &.{}, &.{"unsafe-undefined"});
    // exempt: inside deinit
    try testZelDiagnostics(
        \\fn deinit() void {
        \\    var scratch: u32 = undefined;
        \\    _ = scratch;
        \\}
    , &.{}, &.{"unsafe-undefined"});
    // container field defaults are always flagged (arrays included)
    try testZelDiagnostics(
        \\const Conf = struct { bad: u32 = undefined };
    , &.{
        .{ .code = "unsafe-undefined-field", .line = 0, .severity = .Warning },
    }, &.{});
}

test "no-underscore-prefix exempts discard '_' but flags prefixed names" {
    // exempt: plain '_' discard parameters
    try testZelDiagnostics(
        \\fn emptyFind(_: *anyopaque, _: usize) void {}
    , &.{}, &.{"no-underscore-prefix"});
    // flagged: underscore-prefixed param, fn, and field
    try testZelDiagnostics(
        \\fn good(_foo: u32) void { _ = _foo; }
    , &.{
        .{ .code = "no-underscore-prefix", .line = 0, .severity = .Warning },
    }, &.{});
    try testZelDiagnostics(
        \\fn _helper() void {}
    , &.{
        .{ .code = "no-underscore-prefix", .line = 0, .severity = .Warning },
    }, &.{});
    try testZelDiagnostics(
        \\const S = struct { _arena: u32 };
    , &.{
        .{ .code = "no-underscore-prefix", .line = 0, .severity = .Warning },
    }, &.{});
}

test "homeless-try allows try in test blocks but flags non-error fns" {
    // exempt: test block has implicit anyerror!void return type
    try testZelDiagnostics(
        \\fn fail() !u32 { return error.Oops; }
        \\test "allows try" {
        \\    _ = try fail();
        \\}
    , &.{}, &.{"homeless-try"});
    // flagged: try in a non-error function
    try testZelDiagnostics(
        \\fn fail() !u32 { return error.Oops; }
        \\fn bad() void {
        \\    _ = try fail();
        \\}
    , &.{
        .{ .code = "homeless-try", .line = 2, .severity = .Error },
    }, &.{});
    // flagged: try inside a nested non-error fn inside a test block
    try testZelDiagnostics(
        \\fn fail() !u32 { return error.Oops; }
        \\test "nested non-error fn" {
        \\    const Helper = struct {
        \\        fn bad() void {
        \\            _ = try fail();
        \\        }
        \\    };
        \\    _ = Helper;
        \\}
    , &.{
        .{ .code = "homeless-try", .line = 4, .severity = .Error },
    }, &.{});
    // exempt: try inside a nested error-returning fn inside a test block
    try testZelDiagnostics(
        \\fn fail() !u32 { return error.Oops; }
        \\test "nested error fn" {
        \\    const Helper = struct {
        \\        fn ok() !void {
        \\            _ = try fail();
        \\        }
        \\    };
        \\    try Helper.ok();
        \\}
    , &.{}, &.{"homeless-try"});
}

test "global-var-decl exempts test-block locals but flags container vars" {
    // exempt: local var inside a test block
    try testZelDiagnostics(
        \\test "local var" {
        \\    var count: u32 = 0;
        \\    count += 1;
        \\}
    , &.{}, &.{"global-var-decl"});
    // flagged: top-level file container var
    try testZelDiagnostics(
        \\var global_counter: u32 = 0;
    , &.{
        .{ .code = "global-var-decl", .line = 0, .severity = .Information },
    }, &.{});
    // flagged: struct container-level var
    try testZelDiagnostics(
        \\const Holder = struct {
        \\    var state: u32 = 0;
        \\};
    , &.{
        .{ .code = "global-var-decl", .line = 1, .severity = .Information },
    }, &.{});
}

test "var-snake-case exempts type and fn aliases but flags value bindings" {
    // exempt: PascalCase import-member, type-expr, error-set, error-value aliases
    try testZelDiagnostics(
        \\const Server = @import("server.zig").Server;
        \\const Env = *const fn () void;
        \\const Fingerprint = [32]u8;
        \\const ParseError = error{A} || error{B};
        \\const Unsupported = error.Unsupported;
    , &.{}, &.{"var-snake-case"});
    // exempt: camelCase function values and aliases
    try testZelDiagnostics(
        \\const dom = @import("dom.zig");
        \\fn localHelper() void {}
        \\const filesOf = struct { fn run() void {} }.run;
        \\const uriToPath = @import("paths.zig").uriToPath;
        \\const mapKeys = dom.mapKeys;
        \\const aliasHelper = localHelper;
    , &.{}, &.{"var-snake-case"});
    // flagged: camelCase value alias
    try testZelDiagnostics(
        \\const badName = 42;
    , &.{
        .{ .code = "var-snake-case", .line = 0, .severity = .Warning },
    }, &.{});
    // flagged: SCREAMING_CASE constant
    try testZelDiagnostics(
        \\const BAD = 1;
    , &.{
        .{ .code = "var-snake-case", .line = 0, .severity = .Warning },
    }, &.{});
    // flagged: PascalCase non-type literal value
    try testZelDiagnostics(
        \\const BadPascal = 3;
    , &.{
        .{ .code = "var-snake-case", .line = 0, .severity = .Warning },
    }, &.{});
}

test "unused-decl ignores fn-pointer types but flags unused decls" {
    // exempt: vtable fn-pointer fields, fn-pointer type alias, fn-typed param
    try testZelDiagnostics(
        \\pub const VTable = struct {
        \\    run: *const fn (ptr: *anyopaque) anyerror!void,
        \\    has: *const fn (ptr: *anyopaque, name: []const u8) bool,
        \\};
        \\pub const Env = *const fn (name: []const u8) ?[]u8;
        \\pub fn runWith(check: *const fn (u32) bool) bool {
        \\    return check(1);
        \\}
    , &.{}, &.{"unused-decl"});
    // flagged: genuinely unused private fn
    try testZelDiagnostics(
        \\fn isEmpty() bool {
        \\    return true;
        \\}
    , &.{
        .{ .code = "unused-decl", .line = 0, .severity = .Warning },
    }, &.{});
    // flagged: genuinely unused private const
    try testZelDiagnostics(
        \\const release = "v1";
    , &.{
        .{ .code = "unused-decl", .line = 0, .severity = .Warning },
    }, &.{});
}

test "useless-error-return exempts fn-ptr contracts, vtable stubs, and switch-arm calls" {
    // exempt: vtable fn-pointer field contract types
    try testZelDiagnostics(
        \\pub const VTable = struct {
        \\    run: *const fn (ptr: *anyopaque) anyerror!void,
        \\    read: ?*const fn (ptr: *anyopaque) anyerror!u32 = null,
        \\};
    , &.{}, &.{"useless-error-return"});
    // exempt: type-erased vtable stub impls
    try testZelDiagnostics(
        \\fn emptyStub(_: *anyopaque) !void {}
    , &.{}, &.{"useless-error-return"});
    // exempt: error propagated via switch-arm call in return
    try testZelDiagnostics(
        \\fn resolvePlain() error{OutOfMemory}!u32 { return error.OutOfMemory; }
        \\fn lowerScalar(flag: bool) error{OutOfMemory}!u32 {
        \\    return switch (flag) {
        \\        true => 1,
        \\        false => resolvePlain(),
        \\    };
        \\}
    , &.{}, &.{"useless-error-return"});
    // flagged: function that can never return an error
    try testZelDiagnostics(
        \\fn neverFails() !void {
        \\    const x: u32 = 1;
        \\    _ = x;
        \\}
    , &.{
        .{ .code = "useless-error-return", .line = 0, .severity = .Warning },
    }, &.{});
}

test "unsafe-undefined exempts out-param fill idiom but flags globals and reads-before-addr" {
    // exempt: local filled via &x before any read
    try testZelDiagnostics(
        \\fn fill(out: *u32) void { out.* = 1; }
        \\fn randomInt() u32 {
        \\    var x: u32 = undefined;
        \\    fill(&x);
        \\    return x;
        \\}
    , &.{}, &.{"unsafe-undefined"});
    // exempt: local initialized via x.init(...) before any read
    try testZelDiagnostics(
        \\const Reader = struct {
        \\    pub fn init(self: *Reader) void { _ = self; }
        \\};
        \\fn useReader() void {
        \\    var r: Reader = undefined;
        \\    r.init();
        \\}
    , &.{}, &.{"unsafe-undefined"});
    // flagged: local read before &x
    try testZelDiagnostics(
        \\fn fill(out: *u32) void { out.* = 1; }
        \\fn bad() u32 {
        \\    var x: u32 = undefined;
        \\    const y = x;
        \\    fill(&x);
        \\    return y;
        \\}
    , &.{
        .{ .code = "unsafe-undefined", .line = 2, .severity = .Warning },
    }, &.{});
    // flagged: local never address-taken
    try testZelDiagnostics(
        \\fn badLocal() u32 {
        \\    var x: u32 = undefined;
        \\    return x;
        \\}
    , &.{
        .{ .code = "unsafe-undefined", .line = 1, .severity = .Warning },
    }, &.{});
    // flagged: container-level global undefined (even if address taken in a fn)
    try testZelDiagnostics(
        \\var global_io: u32 = undefined;
        \\fn initGlobal() void {
        \\    const p = &global_io;
        \\    p.* = 1;
        \\}
    , &.{
        .{ .code = "unsafe-undefined", .line = 0, .severity = .Warning },
    }, &.{});
}
