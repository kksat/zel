# Semantic queries: `sem.*` host functions over evaluation-scoped handles

Rules need analyzer knowledge (types, symbol resolution, cross-file
deprecation) that pure AST projection cannot provide. Every target map
carries `handle: int`, an index into a node table that lives for a single
rule evaluation; `sem.*` CEL host functions (`sem.decl_of`, `sem.type_of`,
`sem.resolve`, ...) dereference handles via the ZLS analyzer captured for
that evaluation.

Handles are evaluation-scoped, not persistent: no caching of semantic
facts across keystrokes, in exchange for the guarantee that a rule can
never observe stale analysis state. Persistent handles (à la ZLS
`DeclWithHash`) were rejected as an invalidation-bug farm.

Unknown ≠ false: `sem.*` returns `null` when resolution fails, and rules
must test for it. A semantic rule degrades to silence, never to noise.
Sem calls are budget-capped per evaluation like the existing run-step
limit.

**Amendment (m3):** the first two sem functions are `sem.decl_of`
(one-hop import-namespace resolution) and `sem.import_resolved` (file
import existence). They are implemented against the ZLS DocumentStore
in the server and the filesystem in the CLI — not against the ZLS
Analyser — because the rules ported in m3 (cross-file deprecation,
no-unresolved) need import-graph resolution, not type resolution. The
Analyser remains the intended backend for future type queries
(`sem.type_of`). zig-cel's host functions carry no user context, so the
evaluation-scoped state is a global set/cleared around each lintTree
run (evaluation is serialized: server glue mutex, single-threaded CLI).
