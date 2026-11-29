const std = @import("std");
const zls = @import("zls");

const helper = @import("../helper.zig");
const Context = @import("../context.zig").Context;
const ErrorBuilder = @import("../ErrorBuilder.zig");

const types = zls.lsp.types;
const offsets = zls.offsets;

const allocator: std.mem.Allocator = std.testing.allocator;

test "none" {
    try testDiagnostics("", &.{}, .{});
}

test "ast error" {
    try testDiagnostics(
        \\const foo
    , &.{
        .{
            .range = .{
                .start = .{ .line = 0, .character = 9 },
                .end = .{ .line = 0, .character = 9 },
            },
            .severity = .Error,
            .source = "zls",
            .message = .{ .string = "expected ';' after declaration" },
        },
    }, .{});
}

test "ast-check" {
    try testDiagnostics(
        \\test {
        \\    const foo = undefined;
        \\}
    , &.{
        .{
            .range = .{
                .start = .{ .line = 1, .character = 10 },
                .end = .{ .line = 1, .character = 13 },
            },
            .severity = .Error,
            .tags = &.{.Unnecessary},
            .source = "zls",
            .message = .{ .string = "unused local constant" },
        },
    }, .{});

    try testDiagnostics(
        \\test {
        \\    var foo = undefined;
        \\}
    , &.{
        .{
            .range = .{
                .start = .{ .line = 1, .character = 8 },
                .end = .{ .line = 1, .character = 11 },
            },
            .severity = .Error,
            .tags = &.{.Unnecessary},
            .source = "zls",
            .message = .{ .string = "unused local variable" },
        },
    }, .{});
}

test "warn style" {
    // Replaced by zel rules (dot-slash-import, fn-camel-case,
    // type-fn-pascal-case); see tests/zel_diagnostics.zig.
}

test "highlight global var decls" {
    // Replaced by the zel rule global-var-decl; see
    // tests/zel_diagnostics.zig.
}

test "autofix comment" {
    try testDiagnostics(
        \\test {
        \\    const foo = undefined;
        \\    _ = foo; // autofix
        \\}
    , &.{
        .{
            .range = .{
                .start = .{ .line = 2, .character = 8 },
                .end = .{ .line = 2, .character = 11 },
            },
            .severity = .Information,
            .source = "zls",
            .message = .{ .string = "auto discard for unused variable" },
            .relatedInformation = &.{
                .{
                    .location = .{
                        .uri = "untitled:///Untitled-0.zig",
                        .range = .{
                            .start = .{ .line = 1, .character = 10 },
                            .end = .{ .line = 1, .character = 13 },
                        },
                    },
                    .message = "variable declared here",
                },
            },
        },
    }, .{ .autofix = true });
}

fn testDiagnostics(
    source: []const u8,
    expected_diagnostics: []const types.Diagnostic,
    options: struct {
        warn_style: bool = false,
        highlight_global_var_declarations: bool = false,
        autofix: bool = false,
    },
) !void {
    var context: Context = try .init();
    defer context.deinit();

    const uri = try context.addDocument(.{
        .source = source,
    });

    context.server.config_manager.config.warn_style = options.warn_style;
    context.server.config_manager.config.highlight_global_var_declarations = options.highlight_global_var_declarations;
    context.server.client_capabilities.supports_code_action_fixall = options.autofix;
    context.server.client_capabilities.supports_publish_diagnostics = true;
    try zls.diagnostics.generateDiagnostics(context.server, context.server.document_store.getHandle(uri).?);

    var actual_diagnostics: std.ArrayList(types.Diagnostic) = .empty;

    try context.server.diagnostics_collection.collectLspDiagnosticsForDocumentTesting(
        uri,
        .@"utf-8",
        context.arena.allocator(),
        &actual_diagnostics,
    );

    // zel: rule diagnostics are covered by tests/zel_diagnostics.zig;
    // these tests assert the ZLS-side machinery (parse, ast-check,
    // auto-discard) only.
    var zls_diagnostics: std.ArrayList(types.Diagnostic) = .empty;
    for (actual_diagnostics.items) |d| {
        if (d.source != null and std.mem.eql(u8, d.source.?, "zel")) continue;
        try zls_diagnostics.append(allocator, d);
    }
    defer zls_diagnostics.deinit(allocator);

    try zls.testing.expectEqual(expected_diagnostics, zls_diagnostics.items);
}
