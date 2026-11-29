//! Example of a file that passes the builtin and custom rules.
//!
//! Note that .zel/rules in example/ applies to this file even though it is
//! nested under src/.

const std = @import("std");

pub const Config = struct {
    name: []const u8,
    retries: u32 = 3,

    /// Creates a default configuration.
    pub fn default() Config {
        return .{ .name = "zel" };
    }
};

const ConfigError = error{InvalidName};

/// Validates a configuration.
pub fn validate(config: Config) ConfigError!void {
    if (config.name.len == 0) return error.InvalidName;
}

pub fn main() void {
    const config = Config.default();
    validate(config) catch |err| {
        std.log.err("invalid config: {}", .{err});
    };
}
