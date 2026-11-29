# zel is a ZLS fork whose lint diagnostics are CEL rules

zel began as a standalone syntactic linter (parse each file, evaluate CEL
rules over projected AST facts). We are pivoting: zel becomes a language
server — a fork of ZLS — so that rules gain access to ZLS's analyzer (types,
symbol resolution, import graph) in-process. Everything except diagnostics
behaves as ZLS does; lint diagnostics are produced exclusively by CEL rules.

## Considered Options

- **Own semantic analyzer inside the standalone linter** — rejected:
  reimplements a fraction of ZLS forever; the five type-dependent rules
  (no-unresolved, must-return-ref, returned-stack-reference,
  unsafe-undefined, cross-file deprecation) would stay approximate.
- **LSP proxy in front of ZLS** (spawn zls, forward everything, add our own
  `publishDiagnostics`) — rejected: LSP requests expose results, not ZLS's
  internal representations; the stated requirement is internal knowledge.
- **Fork of ZLS with a CEL diagnostics engine** — chosen.
- **Contribute CEL diagnostics upstream to ZLS** — deferred, not rejected:
  ZLS is MIT, zel is GPL-3.0. Upstreaming requires the engine to be
  relicensable; see the licensing consequence below.

## Consequences

- **Boundary rule:** CEL rules produce *lint* judgments the compiler does
  not make. Parse errors, `zig ast-check`, and build-on-save compiler
  diagnostics remain as ZLS implements them — compiler truth is never
  expressed in CEL.
- zel tracks ZLS/Zig versions (ZLS master requires Zig 0.18-dev; zel was on
  0.17.1). Rebase discipline and the one-seam integration (replace the body
  of `features/diagnostics.zig`'s entry point, keep the diff surface
  minimal) are how the fork stays maintainable. The seam rule has an
  explicit exception list; currently: the server identity line in
  `Server.zig` (`serverInfo.name = "zel"`), the `.cel` entry in the
  didChangeWatchedFiles watcher glob and the zel branch in its handler
  (rule hot-reload), the `lint` subcommand dispatch in `main.zig`, and
  the zel module wiring in `build.zig`.
- zel's own engine code should stay in a separable module so that
  relicensing it (GPL + MIT dual license) remains possible if upstreaming
  is pursued later.
- The standalone CLI survives as a headless driver of the same engine —
  it is the CI entry point and the e2e test harness.

Open sub-decisions (server identity, sem-surface shape, eval scheduling)
are tracked in the discussion, not here.
