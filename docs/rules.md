# zel rule reference

All rules are CEL files in [`src/rules/`](../src/rules). Each entry below
shows what the rule flags (**bad**), how to fix it (**good**), and the
rationale. Rule semantics are ported from
[zlint](https://github.com/DonIsaac/zlint) and
[ziglint](https://github.com/baskingspot/ziglint) (see the *source* note);
zel's ids and implementations are its own.

Suppress with `// noqa: <rule-id>` comments or a `zel.Disable` declaration
(see the [README](../README.md)).

## Naming

### fn-camel-case — warning, `decl` (ziglint Z001)

Function names use camelCase, which distinguishes functions from types
(PascalCase) and variables (snake_case).

```zig
// bad
fn DoEverything() void {}
fn bad_function_name() void {}

// good
fn doEverything() void {}
fn main() void {}
```

**Rationale:** the [Zig style guide](https://ziglang.org/documentation/master/#style-guide)
assigns a casing per kind of name; breaking it makes call sites harder to
read. Type functions are exempt (see type-fn-pascal-case).

### type-fn-pascal-case — warning, `decl` (ziglint Z005)

Functions that return `type` are types and are named PascalCase.

```zig
// bad
fn makeCounter() type { return struct { count: u32 = 0 }; }

// good
fn Counter() type { return struct { count: u32 = 0 }; }
```

**Rationale:** at the call site `Counter()` reads like a type constructor,
matching how the result is used.

### global-var-decl — info, `decl` (ported from ZLS `highlight_global_var_declarations`)

```zig
// flagged
var global_counter: u32 = 0;

// good
const table = .{ .entry = 1 };   // immutable container-level state
```

**Rationale:** mutable container-level state defeats `const` reasoning
and is unsafe under comptime/multithreading. Ported from ZLS's
hardcoded check (which flagged root `var`s as a hint); as a zel rule it
flags container-level `var`s in any container. The
`highlight_global_var_declarations` flag no longer gates it — use
`zel.Disable` or noqa.

### var-snake-case — warning, `decl` (ziglint Z006, zlint case-convention)

Variable and constant names are snake_case. PascalCase is allowed for type
and error aliases (such as `const Self = @This();`,
`const Server = @import("server.zig").Server;`, `const Env = *const fn () void;`,
or merged error sets). camelCase is allowed for function values and aliases
(`node.init_is_fn`, such as `const runHelper = struct { fn run() void {} }.run;`,
local function aliases, or camelCase members re-exported from imports).

```zig
// bad
const camelCaseVar = 1;
const SCREAMING = 2;
const PascalValue = 3;

// good
const snake_case_var = 1;
const Self = @This();                             // type alias: PascalCase is fine
const Server = @import("server.zig").Server;      // imported type alias: PascalCase
const filesOf = struct { fn run() void {} }.run;  // function value: camelCase
```

**Rationale:** casing is the reader's first hint about what a name holds;
values are snake_case, types are PascalCase, and functions are camelCase.

### type-const-pascal-case — warning, `decl` (zlint case-convention)

Declarations that introduce a type (`struct`, `enum`, `union`, `opaque`)
are named PascalCase.

```zig
// bad
const point = struct { x: i32 };
const color = enum { red, green };

// good
const Point = struct { x: i32 };
const Color = enum { red, green };
```

**Rationale:** a type named like a value reads wrong at every use site
(`var p: point = ...`).

### error-set-pascal-case — warning, `decl` (ziglint Z014)

Error set declarations are types and use PascalCase.

```zig
// bad
const io_errors = error{Broken};

// good
const IoError = error{Broken};
```

**Rationale:** same as all type names: PascalCase.

### named-discard — warning, `decl` (ziglint Z002)

A single-underscore prefix (`_result`) looks like a discard but creates a
real binding.

```zig
// bad
const _unused = getValue();

// good: discard explicitly
_ = getValue();
// or give it a real name if you use it
const result = getValue();
```

**Rationale:** `_x` suggests "intentionally ignored" but Zig only treats
plain `_` that way; the prefixed name is an ordinary variable that merely
looks unused.

### no-underscore-prefix — warning, `decl` (ziglint Z031)

Functions, struct fields, and parameters should not use `_`/`__` prefixes
to suggest privacy.

```zig
// bad
fn _helper() void {}
const S = struct { _field: u32 };
fn f(_param: u32) void {}

// good
fn helper() void {}                 // private already: just don't mark it pub
const S = struct { field: u32 };
fn f(param: u32) void {}
```

**Rationale:** Zig has `pub` for visibility and `_` for discards; the
Python/C convention of underscore prefixes carries no meaning here and
makes names harder to type and read. (Params and fields are covered; plain
`_` discards and `__builtin`-style names are allowed.)

### acronym-casing — warning, `decl` (ziglint Z032)

Acronyms follow the normal casing rules: `Xml`, not `XML`.

```zig
// bad
const XMLParser = struct {};
fn parseHTTP() void {}
const IOError = error{Broken};

// good
const XmlParser = struct {};
fn parseHttp() void {}
const IoError = error{Broken};
```

**Rationale:** straight from the style guide — "acronyms, initialisms,
proper nouns ... are subject to naming conventions just like any other
word". `readU32` is fine; two consecutive capitals anywhere else are not.

### type-name-redundant-words — info, `decl` (ziglint Z033, off by default upstream)

Type names should avoid words that describe every type: `Manager`,
`Context`, `Data`, `Value`, `State`, `Utils`, `Misc`.

```zig
// bad
const UserData = struct { name: []const u8 };
const StateManager = struct { state: State };

// good
const User = struct { name: []const u8 };
const StateStore = struct { state: State };
```

**Rationale:** "Everything is a value, all types are data, everything is
context, all logic manages state" (style guide). The word adds nothing.
Reported at `info` because legitimate uses exist.

### file-struct-pascal-name — warning, `file` (ziglint Z009)

A file that declares top-level fields *is* a struct; name the file in
PascalCase.

```zig
// bad: config.zig
value: u32,
name: []const u8,

// good: Config.zig
value: u32,
name: []const u8,
```

**Rationale:** the file-as-struct idiom makes the filename the type name;
lowercase breaks the convention at every import site.

## Imports

### dot-slash-import — info, `call` (ported from ZLS `warn_style`)

```zig
// bad
const foo = @import("./foo.zig");

// good
const foo = @import("foo.zig");
```

**Rationale:** `./` adds nothing — sibling imports resolve without it.
Ported from ZLS's hardcoded `dot_slash_import` check; now a normal zel
rule (disable with `zel.Disable` or noqa, not the `warn_style` flag).

### duplicate-import — warning, `file` (ziglint Z007)

```zig
// bad
const std = @import("std");
const std2 = @import("std");

// good
const std = @import("std");
```

**Rationale:** two bindings for one module hide that they are the same
thing and invite drift.

### unused-import — warning, `decl` (ziglint Z013)

```zig
// bad
const unused = @import("missing.zig");

// good: remove it, or use it
```

**Rationale:** dead dependencies misrepresent what a file needs. `_ = x;`
counts as a use (the test pull-in idiom).

### inline-import — warning, `call` (ziglint Z028)

`@import` belongs in a top-level `const`, not inline in expressions.

```zig
// bad
const Backend = switch (builtin.os.tag) {
    .linux => @import("linux.zig"),
    else => @compileError("unsupported"),
};
fn foo() void {
    const x = @import("bar.zig").baz;
    _ = x;
}

// good
const linux = @import("linux.zig");
const Backend = switch (builtin.os.tag) {
    .linux => linux,
    else => @compileError("unsupported"),
};
```

**Rationale:** imports at the top make dependencies visible at a glance,
prevent duplicates, and give tools a predictable place to look. Imports in
`test` blocks are allowed.

### sorted-imports — info, `decl` (zlint sort-imports)

Within a run of consecutive import declarations, `std` comes first, then
other modules, then `.zig`/`.zon` files; each section sorted
case-sensitively by path.

```zig
// bad
const util = @import("util.zig");
const std = @import("std");
const other = @import("other");
const alpha = @import("alpha");

// good
const std = @import("std");
const alpha = @import("alpha");
const other = @import("other");
const util = @import("util.zig");
```

**Rationale:** a fixed order makes imports scannable and diffs stable.
Blank lines and other declarations end a group, so imports can still be
grouped intentionally.

### use-import-alias — info, `call` (ziglint Z035)

If a file defines an alias for a path (`const debug = std.debug;`), use it
instead of the qualified path.

```zig
// bad
const debug = std.debug;
fn f() void {
    std.debug.print("x\n", .{});
}

// good
const debug = std.debug;
fn f() void {
    debug.print("x\n", .{});
}
```

**Rationale:** mixing the alias and the full path for the same thing gives
one concept two spellings.

## Structs and initialization

### prefer-annotated-init — warning, `decl` (ziglint Z004)

Prefer `const x: T = .{ ... }` over `const x = T{ ... }`.

```zig
// bad
const p = Point{ .x = 1, .y = 2 };

// good
const p: Point = .{ .x = 1, .y = 2 };
```

**Rationale:** the annotated form is the idiomatic way to name the type
once and initialize anonymously; it also keeps the declaration's type
visible at the binding.

### anon-init-known-type — warning, `expr` (ziglint Z010)

When a function returns a concrete type, return an anonymous init.

```zig
// bad
fn origin() Point {
    return Point{ .x = 0, .y = 0 };
}

// good
fn origin() Point {
    return .{ .x = 0, .y = 0 };
}
```

**Rationale:** the return type is already known from the signature;
repeating it adds noise. ( zel checks the syntactic cases it can prove:
matching written return type.)

### this-alias-named-struct — warning, `decl` (ziglint Z019)

Inside a named struct, alias `@This()` by the struct's name.

```zig
// bad
const Point = struct {
    const Self = @This();
};

// good
const Point = struct {
    pub fn origin() Point { return .{}; }
};
```

**Rationale:** the struct has a name; using it is explicit and searchable.
`@This()` is for anonymous structs.

### anon-struct-this-self — warning, `decl` (ziglint Z022)

In anonymous or local structs, the `@This()` alias should be `Self`.

```zig
// bad
fn Counter() type {
    return struct {
        const Count = @This();
        count: u32 = 0,
    };
}

// good
fn Counter() type {
    return struct {
        const Self = @This();
        count: u32 = 0,
    };
}
```

**Rationale:** `Self` is the ecosystem-wide convention when there is no
external name to use.

### file-struct-this-alias — warning, `decl` (ziglint Z021)

In a file-struct, the `@This()` alias matches the filename or is `Self`.

```zig
// bad: Config.zig
const Wrong = @This();
value: u32,

// good: Config.zig
const Config = @This();
value: u32,
```

**Rationale:** readers expect the alias to be the type they imported.

### inline-this — warning, `expr` (ziglint Z020)

Use the struct name (or a `Self` const) instead of inline `@This()`.

```zig
// bad
const MyStruct = struct {
    pub fn clone(self: @This()) @This() { return self; }
};

// good
const MyStruct = struct {
    pub fn clone(self: MyStruct) MyStruct { return self; }
};
```

**Rationale:** `@This()` mid-signature is verbose and harder to read than
the name; assign it once if the struct is anonymous.

### static-via-instance — warning, `expr` (ziglint Z027, approximation)

Access container declarations (constants, functions) through the type, not
an instance.

```zig
// bad
const s = Stats{};
_ = s.PI;

// good
_ = Stats.PI;
```

**Rationale:** instance access works but implies per-instance data;
type access says what you mean. zel flags this only when the receiver's
type is syntactically known (`const s = Stats{}` or an annotation) and the
member is a declaration of that type.

## Functions

### allocator-first-param — warning, `decl` (zlint allocator-first-param, ziglint Z023)

If a function takes an `Allocator`, it comes first — or right after
`self`.

```zig
// bad
fn allocLate(x: u32, gpa: std.mem.Allocator) void {}

// good
fn allocFirst(gpa: std.mem.Allocator, x: u32) void {}
fn method(self: *Foo, gpa: std.mem.Allocator) void {}
```

**Rationale:** the allocator is infrastructure, not data; a fixed position
makes call sites scannable and matches the standard library.

### try-in-return — warning, `expr` (ziglint Z017, zlint no-return-try)

`return try expr` hides a payload coercion; assign to a local first.

```zig
// bad
fn readValue() !u32 {
    return try loadValue();
}

// good
fn readValue() !u32 {
    const value = try loadValue();
    return value;
}
```

**Rationale:** `try` in a return position is needed only when the payload
is coerced (`!Thing` → `!?Thing`). Hoisting to a local preserves those
semantics while making the coercion visible. (zlint and ziglint disagree
on the advice here; zel follows ziglint's newer, semantics-preserving
recommendation.)

### catch-return-error — warning, `expr` (ziglint Z025, zlint no-catch-return)

`catch |err| return err` is spelled `try`.

```zig
// bad
const result = doWork() catch |err| return err;

// good
const result = try doWork();
```

**Rationale:** `try` is exactly this sugar; the long form obscures intent.

### empty-catch — warning, `expr` (ziglint Z026, zlint suppressed-errors)

Empty `catch {}` silently discards errors; `catch unreachable`
mishandles them.

```zig
// bad
const result = riskyOperation() catch {};
const result = riskyOperation() catch unreachable;

// good: handle it
const result = riskyOperation() catch |err| {
    log.warn("operation failed: {}", .{err});
    return;
};
// or propagate: const result = try riskyOperation();
```

**Rationale:** silent suppression is a classic source of hard-to-find
bugs. Exemptions (matching zlint `suppressed-errors`): `defer` blocks,
`catch @panic(...)`, writer calls (`x.print(..)` / `x.writeAll(..)` —
writer errors may be safely ignored), and `test` blocks.

### deinit-invalidates-self — warning, `decl` (ziglint Z030)

A `deinit(self: *T)` should end by invalidating the receiver
(`self.* = undefined`) or destroy it.

```zig
// bad
fn deinit(self: *Foo) void {
    self.allocator.free(self.data);
}

// good
fn deinit(self: *Foo) void {
    self.allocator.free(self.data);
    self.* = undefined;
}
```

**Rationale:** writing `undefined` catches use-after-free immediately in
debug builds and under sanitizers; it is the standard-library idiom. zel
checks for the assignment text (including `defer self.* = undefined;`) or
a `.destroy(...)` call; early-return paths are not flow-analyzed.

### pub-exposes-private-type — warning, `decl` (ziglint Z012)

A `pub` function whose signature references a non-`pub` file-scope type
cannot be used by callers — they cannot name the type.

```zig
// bad
const Hidden = struct { a: u32 };
pub fn make(h: Hidden) Hidden { return h; }

// good
pub const Visible = struct { a: u32 };
pub fn make(v: Visible) Visible { return v; }
```

**Rationale:** the signature is part of the API; if callers can't spell
the types, the function is unusable from other files. (zel checks
file-scope declarations syntactically.)

### pub-exposes-private-error-set — warning, `decl` (ziglint Z015)

Same as above, specialized: a `pub` function returning a private error set
type.

```zig
// bad
const PrivateErr = error{Nope};
pub fn f() PrivateErr!void {}

// good
pub const PublicErr = error{Nope};
pub fn f() PublicErr!void {}
```

**Rationale:** callers can still match `error.Nope`, but cannot name the
set in their own signatures or docs.

### explicit-error-set — warning, `decl` (zlint explicit-error-unions)

`pub` functions should not return inferred error sets (`!T`).

```zig
// bad
pub fn load() !u32 { ... }

// good
pub const LoadError = error{NotFound, Io};
pub fn load() LoadError!u32 { ... }
```

**Rationale:** an inferred set changes with every `try` in the body; for a
public API that is a silent breaking change. Private functions may keep
inferred sets. (`main` is exempt.)

### useless-error-return — warning, `decl` (zlint useless-error-return)

A function whose body can never produce an error should not return an
error union.

```zig
// bad
fn neverErrors() !void {
    return;
}

// good
fn neverErrors() void {
    return;
}
```

**Rationale:** the error union forces every caller to handle an error that
cannot happen. zel approximates "can never error" syntactically: no `try`, no
`catch`, no `error.X` literal, and no tail-position call in `return` (including
through `switch`, `if`, `orelse`, or labeled blocks). Function-pointer types
and type-erased vtable callbacks (`*anyopaque` first parameter) are exempt.

### deprecated-call — warning, `call` (ziglint Z011)

Calling a function whose doc comment starts with `Deprecated:` (also
`;` `,` or `in favor of`) — in the same file **or through a file
import**.

```zig
/// Deprecated: use newThing instead
fn oldThing() void {}

fn f() void {
    oldThing(); // flagged
}

// lib.zig:
// /// Deprecated: use newThing instead
// pub fn oldThing() void {}
fn g() void {
    lib.oldThing(); // flagged (cross-file, via sem.decl_of)
}
```

**Rationale:** deprecation markers should be honored. Same-file calls
resolve through file-scope aliases; `ns.member(...)` calls where `ns`
is a file import resolve through the sem surface
(`sem.decl_of`, docs/adr/0002). Re-export chains and std aliases
(`std.X.Y.Z`) beyond one level are not followed.

### homeless-try — error, `expr` (zlint homeless-try)

`try` in a function that does not return an error union.

```zig
// bad
fn noError() void {
    const x = getU32() catch unreachable; // fine, but:
    _ = x;
}
fn alsoBad() void {
    const y = try getU32(); // flagged: alsoNot returning !T
    _ = y;
}
```

**Rationale:** this is a compile error; zel reports it early with a
clearer position. (Derived from the written return type; `test` blocks
implicitly return `anyerror!void` and allow `try`.)

## Calls

### no-unresolved — error, `call` (zlint no-unresolved, via `sem.import_resolved`)

`@import` of a file that does not exist (or is a directory).

```zig
// bad
const x = @import("missing.zig");
const y = @import("not_a_file.zig"); // a directory

// good
const x = @import("foo.zig");
```

**Rationale:** broken imports are compile errors waiting to happen. Only
file-based imports are checked (paths ending `.zig` or starting `./`),
matching zlint; build.zig modules are not. Resolution goes through the
sem surface: the server resolves via the ZLS DocumentStore, the CLI via
the filesystem. Unknown (e.g. module imports) never fires.

### must-return-ref — warning, `expr` (zlint must-return-ref)

Returning a **copy** of a member of a type that records its allocation
size (ArrayList, HashMap, ArenaAllocator, ...).

```zig
// bad: copies self.list, leaking the buffer
fn getList(self: *Foo) std.ArrayListUnmanaged(u32) {
    return self.list;
}

// good: pass by reference
fn getList(self: *Foo) *std.ArrayListUnmanaged(u32) {
    return &self.list;
}
```

**Rationale:** Zig has no move semantics; returning such a member by
value copies the allocation bookkeeping and leaks. Fresh values
(`return Type.empty`) and uppercase objects (type namespaces) are
exempt, matching zlint's heuristic.

### returned-stack-reference — error, `expr` (zlint returned-stack-reference)

Returning a pointer or slice to a stack-allocated local.

```zig
// bad
fn dangling() *u32 {
    var x: u32 = 1;
    return &x;
}
fn alsoBad() []u32 {
    var arr: [2]u32 = .{ 1, 2 };
    return arr[0..];
}
```

**Rationale:** the stack frame is gone when the function returns; using
the pointer is undefined behavior. Only direct `return &local` and
`return local[..]` are detected (zlint's approximation); parameters and
captures are not flagged.

### unsafe-undefined — warning, `decl` (zlint unsafe-undefined)

Initializing a variable to `undefined` without a safety comment.

```zig
// bad
var x: u32 = undefined;

// good
// SAFETY: x is fully written by init before any read.
var x: u32 = undefined;
var arr: [10]u8 = undefined; // arrays are exempt
```

**Rationale:** reading uninitialized memory is undefined behavior in
release builds. Exemptions: array-typed declarations, a `// SAFETY:` comment
on the line above, `test` blocks, destructors (`deinit`/`destroy`/`reset`),
and function locals whose first use in the enclosing function body takes their
address (`&x`, the out-param fill idiom) or calls an in-place initializer
(`x.init(...)`) before any plain read (`node.addr_taken_before_read`).
Container-level declarations (`var g: T = undefined;`) and container **fields**
defaulting to `undefined` (see unsafe-undefined-field) are never exempt via
address-taking. `x.* = undefined` invalidation and type whitelists are not
ported.

### unsafe-undefined-field — warning, `decl` (zlint unsafe-undefined, field case)

A container field whose default value is `undefined`.

```zig
// bad
const Conf = struct { bad: u32 = undefined };

// good
const Conf = struct { bad: u32 };
```

**Rationale:** a defaulted-to-undefined field hides uninitialized reads
behind `.{}` initializations; force consumers to provide a value. Unlike
variable declarations, array-typed fields are not exempt (zlint
semantics).

### no-debug-print — warning, `call` (zlint no-print)

`std.debug.print` (including through aliases like
`const print = std.debug.print;`) should not be committed.

```zig
// bad
std.debug.print("here: {d}\n", .{x});

// good
std.log.debug("here: {d}", .{x});
```

**Rationale:** debug prints are leftover scaffolding; `std.log` is
routable and level-aware. Calls inside `test` blocks are allowed.

### print-literal-write-all — warning, `call` (ziglint Z034)

`writer.print("literal\n", .{})` with no placeholders is a `writeAll`.

```zig
// bad
try writer.print("hello\n", .{});

// good
try writer.writeAll("hello\n");
```

**Rationale:** with no format specifiers the call does no formatting;
`writeAll` says what happens and skips the machinery. Escaped braces
(`{{`) are recognized as literals.

### testing-specific-assert — warning, `call` (ziglint Z036)

Use the specific `std.testing` assertion instead of
`expect(<generic comparison>)`.

```zig
// bad
try std.testing.expect(std.mem.eql(u8, actual, expected));
try std.testing.expect(std.mem.startsWith(u8, s, prefix));

// good
try std.testing.expectEqualStrings(expected, actual);
try std.testing.expectStringStartsWith(s, prefix);
```

**Rationale:** the specific assertions print the operands on failure;
`expect(eql(...))` prints only `false`. Covered patterns:
`mem.eql` (u8 → `expectEqualStrings`, other → `expectEqualSlices`),
`meta.eql` → `expectEqual`, `mem.startsWith`/`endsWith`,
`math.approxEqAbs`/`approxEqRel`.

### split-compound-assert — warning, `call` (ziglint Z016)

`std.debug.assert(a and b)` should be two asserts.

```zig
// bad
std.debug.assert(x == 1 and y == 2);

// good
std.debug.assert(x == 1);
std.debug.assert(y == 2);
```

**Rationale:** when the compound assert fails you learn nothing about
which half was false; separate asserts pinpoint it.

### duplicate-switch-case — warning, `expr` (zlint duplicate-case)

Two cases of one switch with identical item expressions.

```zig
// bad
return switch (x) {
    1 => "one",
    1 => "also one",
    else => "many",
};

// good
return switch (x) {
    1 => "one",
    else => "many",
};
```

**Rationale:** duplicate items are either dead code or a copy-paste bug
(the second arm can never run).

## Files and lines

### parse-error — error, `file` (ziglint Z003)

The file could not be parsed; the parser's message is included. Other
rules may report nonsense on a broken file — fix this first.

### empty-file — warning, `file` (zlint empty-file)

The file has no declarations (only comments or whitespace, or zero
bytes). Delete it or give it content.

**Rationale:** empty files are usually leftovers and add noise to
navigation.

### line-length — warning, `line` (ziglint Z024, zlint line-length)

Lines longer than 120 columns.

**Rationale:** long lines hurt review diffs and side-by-side reading.
The threshold is fixed at 120 (both upstream linters' default); write a
custom `line` rule with a different threshold if you want one — that is
a two-line `.cel` file:

```cel
zel.Rule{
  id: "line-length-100",
  target: "line",
  severity: "warning",
  condition: node.length > 100,
  message: "line is " + string(node.length) + " characters long (max 100)"
}
```

(Disable the builtin with a `zel.Disable` if you replace it.)

### unused-decl — warning, `decl` (ziglint Z037, zlint unused-decls)

A container-level `fn`/`const`/`var` that is not `pub`/`export`/`extern`,
not named `main`, and never referenced in the file.

```zig
// bad
fn neverCalled() void {}
const dead = 42;

// good: delete them, or use them, or mark pub if they are API
```

**Rationale:** the compiler checks unused locals but not container
members; dead members accumulate. Reference counting is per-file and
counts identifier occurrences, so a recursive-only function or a member
used only from other files may be missed (see README limitations);
`pub` members are never reported.
