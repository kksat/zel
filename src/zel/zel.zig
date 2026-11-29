//! zel engine root: the CEL rule engine that replaces ZLS's lint
//! diagnostics. Everything zel-owned lives under src/zel/.

pub const cel_rule = @import("cel_rule.zig");
pub const cel_env = @import("cel_env.zig");
pub const cel_schema = @import("cel_schema.zig");
pub const analysis = @import("analysis.zig");
pub const lint = @import("lint.zig");
pub const builtins = @import("builtins.zig");
pub const suppress = @import("suppress.zig");
pub const glob = @import("glob.zig");
pub const fsio = @import("fsio.zig");
pub const report = @import("report.zig");
pub const cli = @import("cli.zig");
pub const sem = @import("sem.zig");
pub const sem_fs = @import("sem_fs.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
