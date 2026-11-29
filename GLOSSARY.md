# zel

zel is a language server for Zig — a fork of ZLS — whose lint diagnostics
are written as CEL rules instead of hardcoded checks.

## Language

**zel**:
The language server this repository builds: ZLS with its lint diagnostics
replaced by a CEL rule engine.
_Avoid_: "the linter", "zel CLI" (the CLI is one front-end of zel)

**Rule**:
A `zel.Rule{...}` CEL declaration that fires a diagnostic when its condition
holds on a target. Rules are builtin (shipped in the binary) or custom
(loaded from `.zel/rules/*.cel`).
_Avoid_: check, lint, analyzer pass

**Target**:
A unit a rule is evaluated against: a file, line, decl, call, or expr.
_Avoid_: node (a target is a projection of AST node(s), not the node itself)

**Lint diagnostic**:
A diagnostic produced by a rule — a judgment the compiler does not make.
_Avoid_: error (reserving "error" for compiler-reported truth)

**Compiler diagnostic**:
A diagnostic originating from Zig itself (parse errors, `ast-check`,
build-on-save). Never expressed as a rule.
_Avoid_: lint

**noqa**:
An inline comment suppressing lint diagnostics on a line or file.
_Avoid_: suppression comment

**Handle**:
An integer a target map carries, indexing a node table that exists for a
single rule evaluation. The only way to navigate between targets inside
`sem.*` functions. Never valid across evaluations.
_Avoid_: node id, pointer

**Syntactic rule**:
A rule evaluable from the AST alone — runs on every document change.
_Avoid_: fast rule, lite rule

**Semantic rule**:
A rule that calls `sem.*` functions and requires the analyzer — runs
debounced on idle and on save.
_Avoid_: slow rule, type rule

**Semantic rule**:
A rule that calls `sem.*` functions and requires the analyzer — runs
debounced on idle and on save.
_Avoid_: slow rule, type rule

**Sem host**:
The embedder-side implementation of the `sem.*` functions: the ZLS
DocumentStore in the server, the filesystem in the CLI. One interface,
two backends.
_Avoid_: analyzer backend, resolver

**Workspace folder**:
A root URI the editor gives the server (LSP `initialize`). Rule discovery
walks ancestors of each open file, so a workspace folder usually — but not
always — contains the `.zel` directory whose rules apply.
_Avoid_: project, repo (a workspace folder is what the client says it is)
