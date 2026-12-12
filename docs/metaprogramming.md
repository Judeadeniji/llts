# Metaprogramming & Compile-Time Evaluation

LLTS provides compile-time metaprogramming and reflection without macros or separate template mini-languages. In LLTS, **types are first-class values** of type `type` at compile time, and the compiler includes an integrated constant-evaluation engine (`@comptime`).

---

## 1. Type Introspection

LLTS provides built-in compile-time intrinsics to inspect types, sizes, and declarations:

### `@typeOf(expression)`
Returns the concrete `type` value of an expression. `@typeOf` can be used wherever a type annotation is accepted:

```lls
$x: i64 = 42;

# 1. In local type annotations
$y: @typeOf(x) = 100;

# 2. In composite type constructors
$opt: ?@typeOf(x) = null;         # ?i64
$list: []@typeOf(x) = [1, 2, 3];   # []i64
$union_val: @typeOf(x) | f64 = 1.5;# i64 | f64

# 3. In function parameter and return annotations
@func add_same(a: i64, b: @typeOf(a)): @typeOf(a) {
    return a + b;
}
```

### `@sizeOf(Type)`
Returns the exact memory size in bytes of a type or variable:

```lls
print(@sizeOf(i64));     # 8
print(@sizeOf(u8));      # 1
print(@sizeOf(f32));     # 4
print(@sizeOf(bool));    # 1
print(@sizeOf(string));  # 16 ({ ptr, len }, matching the native representation)
print(@alignOf(string)); # 8

@struct Vec3 { x: f64; y: f64; z: f64; }
print(@sizeOf(Vec3));    # 24
```

### `@nameOf(declaration_or_variant)`
Returns the string representation of an enum variant, error member, or named symbol:

```lls
@enum Color { Red, Green, Blue }
@error IoError { NotFound, Denied }

pub @func main() {
    print(@nameOf(Color.Red));        # "Red"
    print(@nameOf(IoError.NotFound)); # "NotFound"
}
```

- Works with enum variants, error members, and declared functions/variables.
- Rejects raw values and bare arithmetic expressions.

### Field Reflection

`@fieldCount`, `@fieldName`, `@fieldType`, and `@fieldOffset` expose the declared fields of a struct or inline shape at compile time. They fold to constants during type checking, so they cost nothing at runtime and work inside type functions:

```lls
@struct Point { x: i64; y: f64; }

pub @func main() {
    print(@fieldCount(Point));         # 2
    print(@fieldName(Point, 0));       # "x"
    print(@fieldOffset(Point, "y"));   # 8

    $v: @fieldType(Point, "y") = 2.5;
    print(v, @typeOf(v));              # 2.5 f64
}
```

- Structs and shape types declared with `@type` are supported; tuples, enums, unions, and primitives are rejected.
- The index for `@fieldName` and the name for `@fieldType`/`@fieldOffset` must be literals.
- `@fieldType` returns a `type` value and can appear in any type position, including parameters and return types of type functions.
- Field order is declaration order, and `@fieldOffset` accounts for alignment padding like the real layout.

---

## 2. Explicit Type Conversions with `@as`

The `@as(TargetType, expression)` intrinsic performs explicit type casts:

```lls
$small: u8 = 10;
$wide: i64 = @as(i64, small);     # Numeric widening
$narrow: u8 = @as(u8, wide);      # Range-checked narrowing

@type UserId = i64;
$uid = @as(UserId, 1001);         # Cast to distinct nominal type
```

---

## 3. Type Functions (Compile-Time Generics)

Instead of complex generic syntax, LLTS supports generics through **type functions** — functions that accept parameters of type `type` and return a `type`:

```lls
# Constructs an optional type
@func Opt(T: type): type {
    return ?T;
}

# Type conditional: chooses wider type for u8
@func Widen(T: type): type {
    @if (T == u8) {
        return u16;
    }
    return T;
}

# Constructs generic structural record
@func Pair(T: type, U: type): type {
    return [T, U];
}

pub @func main() {
    $x: Opt(i64) = 42;
    $p: Pair(string, i64) = ["score", 95];

    print(@typeOf(x)); # ?i64
    print(p.0, p.1);   # score 95
}
```

### Key Properties:
- Type functions execute strictly at compile time.
- Can be nested: `Opt(Opt(i64))`.
- Can be bound to aliases: `@alias NullableInt = Opt(i64);`.
- Bodies may only contain `return <type>`, `@if` on folded conditions, `@fail("…")`, and local `@alias`/`@type`. A `@fail` in a live arm aborts compilation with that message; dead arms are not evaluated.

```lls
@func Guard(T: type): type {
    @if (T == void) {
        @fail("void is not allowed here");
    }
    return T;
}
```

---

## 4. Generic Functions (Monomorphization)

Functions can accept type arguments alongside regular parameters. The compiler automatically monomorphizes the function for each distinct type combination:

```lls
@func max(T: type, a: T, b: T): T {
    @if (a > b) {
        return a;
    }
    return b;
}

pub @func main() {
    # Instantiated for i64
    $big_int = max(i64, 10, 42);
    print(big_int); # 42

    # Instantiated for f64
    $big_float = max(f64, 3.14, 2.71);
    print(big_float); # 3.14
}
```

Inside the function body:
- `T` is a compile-time constant representing the caller's type argument.
- Local variables and expressions can be annotated with `T`: `$local: T = a;`.
- `@if (T == SomeType)` (and `!` / `&&` / `||` over such comparisons) folds at compile time per monomorphization: only the live arm is typechecked and emitted. That lets value functions specialize on the type argument the same way type functions do:

```lls
@func describe(T: type, x: T): string {
    @if (T == i64) {
        return "int";
    } @else @if (T == string) {
        return "string";
    } @else {
        return "other";
    }
}
```

Any condition whose value is a compile-time constant folds the same way: a module-level `@const`, a constant imported from another module (`lib.ANSWER`), an enum comparison (`ARCH == Arch.Aarch64`), or constant arithmetic over them. Only the live arm is typechecked, so a dead arm may reference functions or types that do not exist for this build:

```lls
@const $USE_FAST_PATH = false;

@func encode(x: i64): i64 {
    @if (USE_FAST_PATH) {
        return fastEncoder(x);
    }
    return genericEncoder(x);
}
```

Local bindings are never treated as constants here, even when a same-named module `@const` exists: a local shadows it, so the condition stays a runtime branch.

A function call is not a constant, so a helper like `is_unix()` would emit both arms as a runtime branch. Write the comparison against the constant instead.

### Target Specialisation with `std/os`
`std/os` exposes the target as constants, so a single source file can carry one implementation per platform:

```lls
@const $os = @import("os");

@func fence() {
    @if (os.arch == TargetArch.X86_64) {
        @asm("mfence");
    } @else @if (os.arch == TargetArch.Aarch64) {
        @asm("dmb ish");
    } @else {
        @fail("no fence for this target");
    }
}
```

`os.arch`, `os.os`, `os.family`, `os.bits`, and `os.triple` are set from `--target` (host otherwise), so `llts build --target aarch64-linux` compiles only the aarch64 arm. See `docs/intrinsics.md` §8 for the underlying intrinsics and variant lists.

`std/os` also carries the OS surface itself, dispatched the same way:

```lls
@const $os = @import("os");

$fd = os.open_read("notes.txt")?;
$n = os.read(fd, buf)?;
$meta = os.stat("notes.txt")?;
os.write_all(os.STDOUT, "done\n")?;
```

Descriptors (`open_read`, `open_write`, `open_append`, `create`, `read`, `write`, `write_all`, `seek`, `close`, `fsync`), filesystem calls (`unlink`, `mkdir`, `rmdir`, `chdir`, `getcwd`, `stat`, `fstat`), process/environment calls (`exit`, `abort`, `process_id`, `getenv`, `time`), and the memory layer (`page_size`, `map_anon`, `mapping_slice`, `unmap`, `random`, `monotonic_ns`) are each a `@switch (@targetOs())` over a backend module. Only the live backend is typechecked and emitted, so a target with no backend fails at compile time with `std/os: no backend for this platform yet` instead of miscompiling. The Linux backend delegates to `std/syscall`.

---

## 5. Constant Evaluation with `@comptime`

The `@comptime` keyword forces an expression or block to evaluate during compilation. The result is baked directly into the emitted binary as a constant value with zero runtime calculation cost.

### Precomputed Lookup Tables
```lls
@const $SQUARES = @comptime {
    $table = [0, 0, 0, 0, 0];
    @for (0..5) |i| {
        table[i] = i * i;
    }
    break table;
};

pub @func main() {
    print(SQUARES[0]); # 0
    print(SQUARES[3]); # 9
    print(SQUARES[4]); # 16
}
```

### Pure Function Folding
Calling a pure function inside `@comptime` evaluates the call at compile time:

```lls
@func factorial(n: i64): i64 {
    $result = 1;
    @for (1..n + 1) |i| {
        result = result * i;
    }
    return result;
}

# Computed at compile time; runtime simply loads the constant 3628800
@const $FACT_10 = @comptime factorial(10);

pub @func main() {
    print(FACT_10); # 3628800
}
```

- `@comptime` blocks support variables, arithmetic, `@for` loops, and `@if` branches.
- Loops in `@comptime` are bounded by a configurable iteration cap (default 100,000, configurable via `--comptime-max-loop-iterations`).
