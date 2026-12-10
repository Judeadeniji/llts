# Modules & Organization

LLTS organizes code into discrete, self-contained files called **modules**. Every `.lls` source file is an isolated module boundary. There are no ambient globals shared between files: all cross-file dependencies are declared explicitly via the `@import` compiler intrinsic, and all external interfaces are guarded by the `pub` visibility modifier.

---

## The Module Concept

In LLTS:
- **File = Module:** Every file represents its own compilation unit and lexical scope.
- **Private by Default:** Declarations (functions, structs, enums, error sets, constants) are invisible outside their defining file unless explicitly marked `pub`.
- **Lexical Namespaces:** An `@import` expression yields a namespace aggregate. All imported symbols are accessed via member access (`mod.Symbol`), avoiding namespace collisions.
- **Deduplication:** A module is loaded, scanned, and type-checked only once per compilation session, regardless of how many times or through how many paths it is imported.

---

## Importing Modules: `@import`

Modules are loaded using the `@import` compiler intrinsic, passing a string path literal:

```llts
@const $math = @import("./math.lls");

pub @func main() {
    $sum = math.add(10, 20);
    print(sum);
}
```

> [!TIP]
> Per the project coding guidelines, top-level imports should always be declared as top-level `@const` bindings at the beginning of the file (e.g., `@const $mod = @import("./mod.lls");`).

### Path Resolution Rules

When resolving `@import("path")`:

1. **Extension:** If `.lls` is omitted, it is appended (`@import("./math")` → `./math.lls`).
2. **`./` and `../`:** Relative to the importing file only.
3. **Absolute paths:** Used as given (tests and tooling); not rewritten through packages. Absolute imports bypass `internal` fencing.
4. **Bare names** (`mem`, `io/stream`, `foo`): Resolved in order:
   - **Shipped library set** — the first path segment matching a library in the toolchain's `llts.mod` wins. Shipped libraries always win over same-named project files or dependencies.
   - **Declared dependency** — a `require` entry in the enclosing package's `llts.mod`.
   - **Package-root probe** — descending path segments that name directories with their own `llts.mod` (`@import("sub")` → `sub/root.lls`, `@import("sub/util")` → `sub/util.lls`). A directory package wins over a sibling `<name>.lls`.
   - **cwd fallback** — only for files outside the toolchain root and not inside any package (compat for scripts and tests).
5. **`std` / legacy `std/...`:** Removed. `@import("std")` and `@import("std/mem")` no longer work. Import shipped libraries by name (`@import("mem")`, `@import("io/stream")`).
6. **Library root discovery:** `LLTS_HOME` (library root or install prefix), else `<exe>/../lib/llts` when `llts` lives in `bin/` (including after resolving symlinks). No build-machine path is baked into the binary.
7. **`internal` fencing:** A directory named `internal` creates a privacy boundary — only code under that directory may import it. Applies to project code, dependencies, and shipped libraries alike.

If the module cannot be found, the compiler reports where it looked:
```text
Error: Unknown module 'mem' (looked under project root … and …)
Error: Unknown module 'foo' (not a dependency of 'myapp' and not a shipped library; add `require foo path …` to llts.mod or use ./)
```

---

## Packages

A package is a directory with an `llts.mod` manifest. Bare imports use short Node-style names; the dependency graph is declared like Go/Rust — no `node_modules` walk.

```text
module myapp

require greeter path ../greeter
```

- `module <name>` — required; names the current package.
- `require <name> path <rel-or-abs>` — path dependency relative to the directory that contains `llts.mod`. The target may be a package directory (entry `root.lls`) or a single `.lls` file.
- Versioned registry deps (`require foo 1.2.3`) are reserved for later.

### Bare import mapping

| Import | Meaning |
|--------|---------|
| `@import("greeter")` | Declared dep → `greeter/root.lls` (or the file named in the require) |
| `@import("greeter/extra")` | File `extra.lls` inside that dependency |
| `@import("util")` | Same-package file `util.lls`, or an error if undeclared and missing |
| `@import("./util")` | Always relative to the importing file; no manifest required |

Walk up from the importing file to find `llts.mod`. Without one, bare names still resolve under the process working directory (compat for scripts and tests).

### Subpackages

Any directory inside a package that has its own `llts.mod` is a subpackage, importable by path — no `require` entry is needed in the parent:

```text
app/main.lls        @import("sub")            -> app/sub/root.lls
                    @import("sub/util")       -> app/sub/util.lls
                    @import("sub/deep")       -> app/sub/deep/root.lls
                    @import("sub/deep/util")  -> app/sub/deep/util.lls
```

Probing is limited to the path segments actually written — there is no directory scanning or tree walking.

Subpackages are independent: they resolve against shipped libraries plus their own `llts.mod` requires. Parent dependencies are not inherited (no upward `node_modules`-style walk). A declared `require` beats an implicit subpackage of the same name; shipped libraries beat both.

### Internal packages

A directory named `internal` creates a privacy boundary:

```text
app/internal/auth        -> importable only by code under app/
app/sub/internal/auth    -> importable only by code under app/sub/
dep/internal/x           -> importable only by code under dep/
```

- Only directories named `internal` fence; a file named `internal.lls` does not.
- Nested packages do not reset the fence — `app/internal/llts.mod` is still only visible under `app`.
- Direct imports of an internal module are denied; public re-exports are allowed (`app/root.lls` may `pub @const $auth = @import("./internal/auth")`, consumers use `app.auth`).
- Aliases (`require`) do not bypass the fence — the physical target is still checked.
### Inline Imports

While top-level `@const` bindings are standard practice, `@import` is an expression and can be evaluated inline where needed:

```llts
pub @func answer(): i64 {
    return @import("./constants.lls").GLOBAL_ANSWER;
}
```

---

## Visibility: The `pub` Modifier

Everything inside a module is strictly private by default. To make an item accessible to importers, prefix its declaration with `pub`.

### Exporting Declarations

```llts
# --- file: geometry.lls ---

# Private helper: invisible to importers
@func square(n: f64): f64 {
    return n * n;
}

# Public constant
pub @const $ORIGIN = Point { x: 0.0, y: 0.0 };

# Public struct — fields/methods need their own `pub` for importers
pub @struct Point {
    pub x: f64;
    pub y: f64;

    pub @func distance_sq(self: Point, other: Point): f64 {
        $dx = self.x - other.x;
        $dy = self.y - other.y;
        return square(dx) + square(dy);
    }
}

# Public enumeration
pub @enum Direction {
    North,
    South,
    East,
    West,
}

# Public error set
pub @error GeometryError {
    CollinearPoints,
    DegeneratePolygon,
}

# Public type alias
pub @type Coord = f64;

# Public function
pub @func distance(a: Point, b: Point): f64 {
    # Private helpers inside the module are freely accessible here
    return square(a.x - b.x) + square(a.y - b.y);
}
```

### Private Encapsulation Checks

If an importer attempts to access a symbol that is not marked `pub`, the compiler rejects it with a compile-time error:

```llts
# --- file: main.lls ---
@const $geo = @import("./geometry.lls");

pub @func main() {
    $p = geo.Point { x: 3.0, y: 4.0 }; # OK: Point is pub
    $s = geo.square(10.0);             # COMPILE ERROR: Module has no export 'square'
}
```

> [!NOTE]
> `pub @struct` exports the type. Fields and instance methods are still private to the declaring struct by default — mark them `pub` to use them from outside it, even from the same module (factories use `static @func`, which is always public).

---

## Working with Imported Types

Imported structs, enums, and error sets integrate fully with LLTS's type system:

### 1. Struct Construction and Type Annotations

```llts
# --- file: buffer.lls ---
pub @struct Buffer {
    pub capacity: usize;
    pub len: usize;
}

# --- file: consumer.lls ---
@const $buf = @import("./buffer.lls");

# Using imported struct in a type annotation
pub @func process(b: *buf.Buffer) {
    # ...
}

pub @func main() {
    # Constructing an imported struct (only pub fields may appear in the literal)
    $b: buf.Buffer = buf.Buffer { capacity: 1024, len: 0 };
    process(&b);
}
```

### 2. Imported Enums and Exhaustive Switch

```llts
# --- file: tokens.lls ---
pub @enum TokenType {
    Keyword,
    Identifier,
    Eof,
}

# --- file: parser.lls ---
@const $tok = @import("./tokens.lls");

pub @func describe(kind: tok.TokenType): string {
    return @switch (kind) {
        tok.TokenType.Keyword    => { break "keyword"; },
        tok.TokenType.Identifier => { break "identifier"; },
        tok.TokenType.Eof        => { break "eof"; },
    };
}
```

### 3. Imported Error Sets and Propagating Calls

```llts
# --- file: io.lls ---
pub @error FileError {
    NotFound,
    PermissionDenied,
}

pub @func readFile(path: string): []u8 ! FileError {
    if (path.length == 0) {
        return FileError.NotFound;
    }
    return [0, 0, 0];
}

# --- file: app.lls ---
@const $io = @import("./io.lls");

pub @func loadConfig(): []u8 ! io.FileError {
    # Propagate imported error set using `?`
    $bytes = io.readFile("config.json")?;
    return bytes;
}
```

---

## Import Stacks and Cycle Diagnostics

When multi-file projects grow deep or contain compilation errors, LLTS traces imports through an **import stack**, unwinding from the offending file back to your entry point.

### Diagnostic Import Trace

Given three files where `main.lls` imports `mid.lls`, which imports `leaf.lls`, and `leaf.lls` has an undefined variable:

```llts
# leaf.lls
pub @func boom() {
    print(this_is_not_defined);
}
```

Compiling `main.lls` produces a hierarchical trace:

```text
Error: Unknown identifier 'this_is_not_defined'
  --> examples/import_trace/leaf.lls:3:11
   3 |     print(this_is_not_defined);
     |           ^
    at <compile> (examples/import_trace/leaf.lls:3:11)
    at @import("./leaf.lls") (examples/import_trace/mid.lls:1:16)
    at @import("./mid.lls") (examples/import_trace/main.lls:9:15)
```

This trace tells you exactly which chain of `@import` directives caused `leaf.lls` to be loaded.

### Caching and Circular Dependencies

The module loader maintains a set of visited canonical file paths:
1. When a file is encountered for the first time, its canonical path is registered.
2. If another module later imports the same file (e.g. A imports B and C; both B and C import D), the compiler reuses the already parsed document and global symbol exports for D without re-reading or re-parsing.
3. If module A imports B, and B attempts to import A while A is still active on the import stack, the module loader detects the cycle and short-circuits re-entry, preventing infinite recursion during resolution.

---

## Scope Isolation & Clean Diagnostics

The module qualifier internally namespaces exported declarations (e.g. `path/to/mod.lls::Symbol`). However, the compiler guarantees:

1. **No Variable Poisoning:** An identifier declared in an importing file (e.g. `@const $b = 99;`) will never shadow or poison a local variable named `$b` inside an imported function. Each module maintains isolated symbol environments.
2. **Display Stripping:** Type error messages and `@nameOf` introspection automatically strip internal module path prefixes for user ergonomics. An error concerning `Buffer` prints as `Buffer`, not `/home/user/project/buffer.lls::Buffer`.

---

## Project Structure Conventions

A standard LLTS application typically follows this structure:

```text
my_project/
├── llts.mod          # Package manifest: module name + require deps
└── src/
    ├── main.lls      # Application entry point (`pub @func main()`)
    ├── config.lls    # Configuration structs and defaults
    ├── math/
    │   ├── root.lls  # Barrel re-export module for math/
    │   ├── vec2.lls  # 2D Vector operations
    │   └── vec3.lls  # 3D Vector operations
    └── util/
        └── string.lls # String helpers
```

There is no `build.zig` in an LLTS project — `llts.mod` is the only project file. The Zig `build.zig` that compiles the `llts` tool itself is an implementation detail of the toolchain, not part of your project.

### The Root / Barrel Pattern

To expose a cohesive sub-library, create a `root.lls` that imports sibling modules and exposes their public APIs:

```llts
# src/math/root.lls
pub @const $vec2 = @import("./vec2.lls");
pub @const $vec3 = @import("./vec3.lls");

# src/main.lls
@const $math = @import("./math/root.lls");

pub @func main() {
    $v = math.vec2.Vec2 { x: 1.0, y: 2.0 };
}
```
