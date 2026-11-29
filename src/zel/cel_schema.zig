//! Static schema facts about the zel CEL rule environment: target kinds,
//! severities, and the set of declared bindings every rule may reference.

const std = @import("std");

pub const schema_version = 1;

pub const TargetKind = enum(u8) {
    file,
    line,
    decl,
    call,
    expr,

    pub fn parse(s: []const u8) ?TargetKind {
        inline for (@typeInfo(TargetKind).@"enum".field_names, 0..) |fname, fi| {
            if (std.mem.eql(u8, s, fname)) return @enumFromInt(fi);
        }
        return null;
    }

    pub fn name(self: TargetKind) []const u8 {
        return @tagName(self);
    }
};

pub const TargetMask = std.EnumSet(TargetKind);

pub const Severity = enum(u8) {
    @"error",
    warning,
    info,

    pub fn parse(s: []const u8) ?Severity {
        inline for (@typeInfo(Severity).@"enum".field_names, 0..) |fname, fi| {
            if (std.mem.eql(u8, s, fname)) return @enumFromInt(fi);
        }
        return null;
    }

    pub fn name(self: Severity) []const u8 {
        return @tagName(self);
    }
};

/// Bindings available to every rule expression.
pub const declared_bindings = [_][]const u8{ "node", "location", "document" };

pub fn isDeclaredBinding(name: []const u8) bool {
    for (declared_bindings) |b| {
        if (std.mem.eql(u8, b, name)) return true;
    }
    return false;
}

pub fn isValidRuleId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id, 0..) |c, i| {
        switch (c) {
            'a'...'z', '0'...'9' => {},
            '-' => {
                if (i == 0 or i == id.len - 1) return false;
            },
            else => return false,
        }
    }
    return true;
}
