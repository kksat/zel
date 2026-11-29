# Diagnostics scheduling: partitioned rules, staleness skip, budgets

ZLS today (measured at 37a0d59): `didChange` re-parses and runs
diagnostics immediately — no debounce, no coalescing; N keystrokes queue
N jobs; cancellation only happens wholesale on config change/shutdown;
`ast-check` runs as a child process per invocation.

zel's rule evaluation is scheduled as follows:

- **Syntactic rules** (pure AST projection, no analyzer) run on every
  change. **Semantic rules** (require the analyzer) run debounced on
  idle (~500ms after the last change) and on save, configurable via
  `semantic_on: change|save|off` (default `change`).
- Each diagnostics job captures a per-document generation counter and
  exits immediately if a newer generation was queued — cancel-and-replace
  semantics implemented entirely inside the zel module, without touching
  ZLS's wait group (one-seam rule preserved).
- Each document gets a wall-clock rule evaluation budget per pass;
  exceeding it is reported as a rule error (like `limit_error`), never a
  silent skip.

Parse errors, `ast-check`, and build-on-save are untouched (ADR-0001
boundary rule).
