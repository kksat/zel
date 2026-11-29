# Local patches to zig-cel (upstream: kksat/zig-cel @ 7f0c3ace)

Applied for Zig 0.18-dev compatibility and the zel `sem` surface:

1. `src/ast.zig`, `src/ext.zig`: `packed struct(u8)` -> `bitpack struct(u8)`
   (Zig 0.18-dev renamed the keyword for integer-backed packed structs).
2. `src/parser.zig` (`qualifiedFunctionName`): the `sem` namespace is
   accepted like the `math`/`strings` extension namespaces, so
   `sem.decl_of(...)` parses as a global call named `sem.decl_of` instead
   of a receiver-style call on an unbound `sem` identifier. Exact names
   are validated by the zel rule loader and resolved against the host
   function registry at compile time.
