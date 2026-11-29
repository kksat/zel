# zel

**zel** is a language server for Zig — a fork of
[ZLS](https://github.com/zigtools/zls) — whose lint diagnostics are written
in [CEL (Common Expression Language)](https://github.com/cel-expr/cel-spec),
evaluated by the [zig-cel](https://github.com/kksat/zig-cel) engine.

Everything except lint diagnostics works as ZLS does: completions,
go-to-definition, hover, inlay hints, semantic tokens, formatting, build
integration. The lint layer is zel's: every lint — the builtins and any
rules you write yourself — is a small `.cel` file. No rule logic lives in
Zig; Zig only computes *facts* (names, references, aliases, doc comments),
and the *policy* lives in CEL where you can read it, copy it, and change
it — and reload it live while the server runs.

Compiler diagnostics are never CEL (see
[docs/adr/0001](docs/adr/0001-zel-is-a-zls-fork-with-cel-diagnostics.md)):
parse errors, `ast-check`, and build-on-save work exactly as in ZLS.

```
$ zel lint example
example/src/bad.zig:9:1: warning: no-todo-comments: finish the work instead of leaving a TODO
example/src/bad.zig:10:4: warning: fn-camel-case: function 'DoEverything' should be camelCase
example/src/bad.zig:11:9: warning: named-discard: '_status' looks like a discard but creates a binding
...
```

The builtin rules are ports of the rule sets of
[zlint](https://github.com/DonIsaac/zlint) (MIT) and
[ziglint](https://github.com/baskingspot/ziglint) (MIT), reimplemented as CEL
rules with zel's own rule ids, plus the checks ZLS used to hardcode
(`warn_style`, global-var highlighting). See [docs/rules.md](docs/rules.md)
for the full reference, including what each rule flags, why, and how to fix
it.

## Install / build

zel builds against the same Zig version as ZLS master (see
`build.zig.zon`, `minimum_zig_version`):

```
$ zig build              # builds zel (and fetches zig-cel)
$ zig build test         # ZLS test suite + zel seam tests + e2e snapshots
$ zig build zel-e2e      # just the e2e snapshot suite
$ ./zig-out/bin/zel lint .
```

Point your editor's ZLS setting at the `zel` binary (disable any editor
feature that auto-updates ZLS — it would replace zel). The server
identifies itself as `zel` in `initialize`.

zel is licensed under GPL-3.0 (see [LICENSE](LICENSE)); the rule engine
under `src/zel/` is dual-licensed GPL-3.0/MIT (see
[docs/adr/0003](docs/adr/0003-dual-license-engine.md)). It builds on ZLS
(MIT, [LICENSE-ZLS](LICENSE-ZLS)) and
[zig-cel](https://github.com/kksat/zig-cel) (Apache-2.0, vendored patched
under `vendor/zig-cel`). Lint rule semantics are ported from zlint and
ziglint (both MIT) and from ZLS's own checks.

## Usage

```
zel lint [options] [paths...]   lint .zig files (default: current directory)
zel                              language server on stdio (LSP, like ZLS)
```

Without the `lint` subcommand, zel runs as a language server and accepts
ZLS's options and configuration (`--help`).

| Option              | Meaning                                    |
| ------------------- | ------------------------------------------ |
| `--format text`     | human-readable output (default)            |
| `--format json`     | machine-readable output                    |
| `--list-rules`      | print the builtin rule table and exit      |
| `--help`, `--version` | the usual                                |

Directories are walked recursively (hidden dirs, `zig-cache`, `zig-out`,
`node_modules`, and `vendor` are skipped; lint `vendor` explicitly if you
want it). Exit code: `0` clean, `1` diagnostics found, `2` rule-file errors.

Output format:

```
path:line:column: severity: rule-id: message
```

## Writing rules

A rule is one `zel.Rule{ ... }` declaration per `.cel` file:

```cel
zel.Rule{
  id: "fn-camel-case",
  target: "decl",
  severity: "warning",
  condition: node.kind == "fn" && !node.returns_type &&
    node.name_case in ["snake", "pascal", "screaming", "other"],
  message: "function '" + node.name + "' should be camelCase",
  include: ["src/**"],          // optional: path globs
  exclude: ["src/vendor/**"],   // optional: path globs
}
```

- `id` — kebab-case, unique across builtins and custom rules.
- `target` — `"file"`, `"line"`, `"decl"`, `"call"`, or `"expr"` (a rule can
  take a list of targets). The rule runs once per matching target.
- `severity` — `"error"`, `"warning"`, or `"info"`.
- `condition` — a CEL expression over `node`, `location`, and `document`;
  must evaluate to `bool`. `true` reports the diagnostic.
- `message` — a CEL expression that must evaluate to `string`.
- `include` / `exclude` — optional glob lists (see
  [Scoping rules to paths](#scoping-rules-to-paths)).

Rules are checked when loaded: unbound identifiers, unknown functions,
invalid regexes, and non-constant metadata are reported with file/line/column
instead of failing at lint time.

### The rule environment

Three bindings are available in every expression:

- `location` — `path` (string), `line` (int, 1-based), `column` (int, 1-based)
  of the node being checked.
- `document` — file-level facts (see the `file` target below).
- `node` — the target's facts, which depend on the target kind:

**`file`** (one node per file; the same map is bound as `document`)

| field                  | type   | notes                                          |
| ---------------------- | ------ | ---------------------------------------------- |
| `path`, `name`, `stem` | string | display path, basename, basename w/o `.zig`    |
| `stem_case`            | string | casing classification of the stem              |
| `byte_size`, `line_count` | int |                                                |
| `is_empty`             | bool   | no declarations and no parse errors            |
| `has_top_level_fields` | bool   | file is used as a struct                       |
| `top_level_field_names`| list   |                                                |
| `has_tests`            | bool   |                                                |
| `parse_errors`         | list   | strings like `"line 3: expected ..."`          |
| `imports`              | list   | maps: `name`, `path`, `line`, `index`, `section` (0 = `std`, 1 = module, 2 = `.zig`/`.zon` file) |
| `type_names`           | list   | file-scope type declaration names              |

**`line`** (one node per source line)

| field       | type   |
| ----------- | ------ |
| `number`, `length`, `indent` | int |
| `text`      | string |
| `is_blank`  | bool   |

**`decl`** (one node per declaration: container members, function-local
`const`/`var`, struct fields, and function parameters)

| field | type | notes |
| ----- | ---- | ----- |
| `kind` | string | `"fn"`, `"const"`, `"var"`, `"test"`, `"field"`, `"param"` |
| `name`, `name_case` | string | case: `"pascal"`, `"camel"`, `"lower"`, `"snake"`, `"screaming"`, `"single"`, `"empty"`, `"other"` |
| `is_pub`, `is_export`, `is_extern`, `is_comptime` | bool | |
| `is_container_level` | bool | declared at file or container scope (not in a function body) |
| `is_discard` | bool | name is `_` |
| `has_doc`, `doc`, `doc_deprecated` | bool/string | doc comment attached to the decl; `Deprecated:` marker |
| `references` | int | identifier occurrences of the name elsewhere in the file (approximation) |
| `init_kind` | string | for `const`/`var`: `"import"`, `"struct"`, `"enum"`, `"union"`, `"opaque"`, `"error_set"`, `"typed_init"` (`T{...}`), `"anon_init"` (`.{...}`), `"call"`, `"this"` (`@This()`), `"int"`, `"float"`, `"string"`, `"bool"`, `"null"`, `"undefined"`, `"identifier"`, `"field_access"`, `"fn"`, `"none"`, `"other"` |
| `import_path`, `init_type_name` | string | import path; the `T` in `T{...}` |
| `has_type_annotation`, `type_annotation` | bool/string | `const x: T` |
| `params` | list | maps: `name`, `type` (text), `position`, `is_comptime` |
| `return_type`, `returns_type`, `has_error_union_return` | string/bool | return type text (inferred sets keep the `!`), `type` keyword, `!`/`E!T` |
| `is_type_decl` | bool | declares a type (container init, error set, or type function) |
| `container_kind`, `container_name` | string | enclosing `"file"`/`"struct"`/`"enum"`/`"union"`/`"opaque"` and its name (`""` if anonymous) |
| `assignments` | list | `"lhs = rhs"` texts of assignments in the function body |
| `body_has_try`, `body_has_catch`, `body_has_error_literal`, `body_has_return_call` | bool | function body facts |
| `body_calls` | list | resolved callees in the body |
| `private_types_in_signature`, `private_error_sets_in_return` | list | non-pub file-scope type names in the signature |
| `import_prev_path`, `import_section`, `import_prev_section` | string/int | neighboring import in the same group (`-1`/`""` if first) |

**`call`** (one node per call expression, including `@import`)

| field | type | notes |
| ----- | ---- | ----- |
| `callee`, `callee_raw` | string | callee path with file-scope aliases expanded (`debug.print` → `std.debug.print`); and as written |
| `args`, `arg_count` | list/int | arg maps: `kind` (`"string"`, `"int"`, `"identifier"`, `"binary_and"`, `"anon_init"`, `"typed_init"`, `"empty_tuple"` (`.{}`), `"call"`, ...), `text`, `type_name`, `has_placeholders` (format string), `call_callee`, `call_arg_texts` |
| `in_test`, `in_defer`, `is_discarded` | bool | |
| `is_top_level_init` | bool | the `@import` chain lands directly in a root-level `const` |
| `alias_available`, `alias` | bool/string | a file-scope const aliases a prefix of the callee |
| `callee_doc_deprecated` | bool | same-file declaration is marked `Deprecated:` |

**`expr`** (one node per interesting expression)

`kind` is one of `"catch"`, `"return_try"`, `"try"`, `"as_cast"`, `"this"`,
`"typed_init"`, `"field_access"`, `"switch"`:

| kind | fields |
| ---- | ------ |
| `catch` | `has_payload`, `body_kind` (`"empty"`, `"return_error"`, `"return_other"`, `"unreachable"`, `"panic"`, `"call"`, `"other"`), `in_defer` |
| `return_try` | — |
| `try` | `in_error_fn` |
| `as_cast` | `type_name`, `operand_kind`, `operand_type_name`, `context` (`"var_decl"`, `"return"`, `"arg"`, `"other"`), `context_type` |
| `this` | `is_alias_init` (it is the init of `const X = @This()`), `type_name` (enclosing container name), `context` (enclosing container kind) |
| `typed_init` | `type_name`, `context`, `context_type` |
| `field_access` | `receiver`, `member`, `receiver_type` (if tracked), `member_is_decl` |
| `switch` | `duplicate_case_items` (list of duplicated case texts) |

The usual CEL standard library is available (`size`, `exists`, `all`, `map`,
`filter`, `matches` with RE2 regexes, `startsWith`, `contains`, string `+`,
comparisons, ...). Comprehension variables are scoped normally:

```cel
condition: node.params.exists(p, p.type.contains("Allocator") && p.position > 1)
```

## Custom rules in `.zel/rules/`

Rules are discovered from every `.zel/rules/*.cel` directory **at or above
each linted file** (like `.gitignore` cascading). A `.zel/rules` folder in
`./example` applies to all files in `example/` and below; the repository
root's `.zel/rules` applies to the whole tree.

```
myproject/
├── .zel/rules/            # applies to everything below myproject/
│   └── no-todo.cel
└── example/
    ├── .zel/rules/        # additionally applies to everything below example/
    │   └── stricter.cel
    └── demo.zig           # sees both rule sets
```

Run `zel myproject` and both rule sets apply to `example/demo.zig`, while
only the root rules apply to other files. The [example/](example) directory
in this repository is a working demonstration — run `zel example`.

Duplicate rule ids are rejected; a rule file with an error is reported to
stderr and makes zel exit with code `2`.

### Scoping rules to paths

`include`/`exclude` are glob lists (`*` within a segment, `**` across
segments, `?` for one character) matched against the file's path **relative
to the directory that contains the `.zel` folder** the rule came from:

```cel
zel.Rule{
  id: "no-direct-file-io",
  ...
  include: ["src/**"],         // only files under <rule root>/src/
  exclude: ["src/generated/**"] // ...except generated code
}
```

### Turning rules off for files or folders

A `zel.Disable` declaration in any rule file (typically the repository
root's `.zel/rules/`) turns an existing rule — usually a builtin — off for
paths matching any of the globs:

```cel
zel.Disable{
  rule: "line-length",         // one id or a list: ["a", "b"]
  paths: ["vendor/**", "src/generated/**"],
}
```

## Suppressing diagnostics inline

flake8-style `noqa` comments:

```zig
const BadName = 1; // noqa                     -- everything on this line
fn bad_function_name() void {} // noqa: fn-camel-case, unused-decl
// noqa-file                                -- whole file, all rules
// noqa-file: line-length                   -- whole file, one rule
```

`// zel: noqa ...` is accepted as well. Diagnostics are matched to the noqa
comment on their reported line.

## Limitations

zel's rules run on a per-file syntax-tree projection enriched by the
`sem` surface (docs/adr/0002): `sem.decl_of` resolves `ns.member` calls
through file imports (DocumentStore in the server, filesystem in the
CLI), and `sem.import_resolved` checks file imports. Remaining gaps:

- reference counting (`unused-decl`, `unused-import`) counts identifier
  occurrences in the same file; a declaration used only through recursion
  or only from other files (and not `pub`) may be misreported;
- `sem.decl_of` follows one import hop: re-export chains
  (`pub const X = other.X;`) and deep std aliases are not resolved;
  `no-unresolved` does not check build.zig module imports (matching
  zlint);
- `must-return-ref` and `returned-stack-reference` use zlint's own
  syntactic approximations (name-based capacity types; direct
  `return &local` only);
- `unsafe-undefined` does not port type whitelists or `x.* = undefined`
  invalidation checks;
- ZLS's auto-discard diagnostics remain hardcoded: they are coupled to
  code actions and the compiler (`ast-check`) already reports unused
  locals — per the boundary rule (ADR-0001) that is compiler territory.

## Development

```
$ zig build test    # end-to-end tests: fixture trees + expected snapshots
```

The e2e suite runs the built binary against `test/fixtures/` and compares
stdout byte-for-byte with the checked-in `.expected` files (see
`build.zig`). To update an expectation after an intentional change, run
`./zig-out/bin/zel test/fixtures/<case> > test/fixtures/<case>.expected`
and review the diff.
