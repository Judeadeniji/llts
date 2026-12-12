# Compiler Intrinsics (`@...`)

Compiler intrinsics are built-in hooks recognized directly by the LLTS compiler front end. They provide access to low-level system facilities, compile-time type reflection, layout calculation, explicit casting, and module loading.

---

## Intrinsics Summary

| Intrinsic | Arity | Backend Support | Description |
| :--- | :---: | :---: | :--- |
| [`@import`](#import) | 1 | Native | Loads a relative LLTS source module |
| [`@asm`](#asm) | 1+ | Native | Target-specific inline assembly |
| [`@as`](#as) | 2 | Native | Explicit type casting and width conversion |
| [`@typeOf`](#typeof) | 1 | Native | Compile-time type introspection |
| [`@sizeOf`](#sizeof) | 1 | Native | Memory size in bytes of a type or place |
| [`@zeroed`](#zeroed) | 1 | Native | Zero value construction for a type |
| [`@nameOf`](#nameof) | 1 | Native | String identifier of a variant or symbol |
| [`@fieldCount`](#fieldcount) | 1 | Native | Number of fields in a struct or shape |
| [`@fieldName`](#fieldname) | 2 | Native | Name of a field, by index |
| [`@fieldType`](#fieldtype) | 2 | Native | Declared type of a field, by name |
| [`@fieldOffset`](#fieldoffset) | 2 | Native | Byte offset of a field, by name |
| [`@isError`](#iserror) | 1 | Native | Runtime error inspection |
| [`@addrOf`](#addrof) | 1 | Native | Raw memory address of an aggregate |
| [`@sliceOf`](#sliceof) | 2 | Native | Borrow a pointer and element count as a slice |
| [`@bytesOf`](#bytesof) | 1 | Native | Borrow a slice as its raw bytes |
| [`@fromBytes`](#frombytes) | 2 | Native | View a byte slice as a slice of records |
| [`@memcpy`](#memcpy) | 2 | Native | Copy a buffer into another, wholesale |
| [`@memset`](#memset) | 2 | Native | Fill a buffer with one element value |
| [`@targetArch`](#targetarch) | 0 | Compile-time | Target architecture as `TargetArch` |
| [`@targetOs`](#targetos) | 0 | Compile-time | Target operating system as `TargetOs` |
| [`@targetFamily`](#targetfamily) | 0 | Compile-time | OS family as `TargetFamily` (`Unix`, `Windows`, `Wasm`) |
| [`@targetBits`](#targetbits) | 0 | Compile-time | Pointer width in bits (`32` or `64`) |
| [`@targetTriple`](#targettriple) | 0 | Compile-time | Target triple string |
| [`@fail`](#fail) | 1 | Compile-time | Fail compilation with a message |
| [`@extern`](#extern) | — | Native | External C symbol binding declaration |
| [`@new`](#new) | — | Removed | Use `std/mem` (`alloc.create` / `alloc_slice`) |

---

## 1. Module & Systems Intrinsics

### `@fail`
Fails compilation with a fixed message. Compile-time only — there is no runtime lowering. For process abort at runtime, use the `panic` builtin.

```lls
@func Guard(T: type): type {
    @if (T == void) {
        @fail("void is not allowed here");
    }
    return T;
}

print(@sizeOf(Guard(void))); # compile error: void is not allowed here
```

- **Signature:** `@fail(message: string)`
- **Constraint:** `message` must be a string literal.
- **Return Type:** Does not return; fails compilation when typechecked.
- **Type functions:** Allowed; only the live `@if` arm is evaluated, so a `@fail` in a dead arm is ignored.

---

### `@import`
Loads an LLTS source file as a module namespace. Paths may be relative (`./`, `../`), library (`std/...`), or bare package names (see [Modules](modules.md#packages)):

```lls
@const $math = @import("./math.lls");
@const $io = @import("io");
@const $greeter = @import("greeter");
```

- **Signature:** `@import(path: string)`
- **Constraint:** `path` must be a compile-time string literal.
- **Return Type:** A module namespace struct containing all symbols declared with `pub` in the target file.
- **Backend:** Supported by the native compiler.

---

### `@asm`
Embeds target-specific machine instructions directly into the native compilation stream:

#### Basic Assembly
```lls
@asm("nop");
```

#### Extended GNU-Style Assembly
```lls
$res = @asm(i64, ```
    movq %[val], %[out]
    addq $10, %[out]
    : [out] "=&r" (-> i64)
    : [val] "r" (${input})
    : "cc"
```);
```

- **Signature:** `@asm(template: string)` or `@asm(ReturnType, ```<template> : <outputs> : <inputs> : <clobbers>```)`
- **Backend:** Native compiler.
- Full details, constraint codes, register clobbers, and syscall examples can be found in the [**Inline Assembly Guide**](./inline-assembly.md).

---

## 2. Type & Layout Introspection

### `@typeOf`
Inspects an expression at compile time and yields its static `type`:

```lls
$count: i64 = 42;
$copy: @typeOf(count) = 100;

# Used in composite types
$opt: ?@typeOf(count) = null;
```

- **Signature:** `@typeOf(expression)`
- **Return Type:** `type` (first-class compile-time type value).
- Can be used anywhere a type annotation is accepted (variables, parameters, return types, `@alias`).

---

### `@sizeOf`
Calculates the exact byte size of a type or variable place:

```lls
print(@sizeOf(i64));    # 8
print(@sizeOf(u8));     # 1
print(@sizeOf(string)); # 16 ({ ptr, len }, matching the native representation)
print(@alignOf(string)); # 8

@struct Vec2 { x: f64; y: f64; }
print(@sizeOf(Vec2));   # 16
```

- **Signature:** `@sizeOf(Type | expression)`
- **Return Type:** `i64` (size in bytes).
- For compile-time types, calculates static layout size; for runtime dynamic variables, calculates storage allocation.

---

### `@zeroed`
Constructs the zero value of a type, with every part holding that type's zero value:

```lls
@struct Conn { sock: i32; buf: [8]u8; }

$c: Conn = @zeroed(Conn);        # all fields 0
$n: [4]i64 = @zeroed([4]i64);    # [0, 0, 0, 0]
$s: string = @zeroed(string);    # ""
$opt: ?Conn = @zeroed(?Conn);    # null
```

- **Signature:** `@zeroed(Type)`
- The argument is parsed in type position, so any type works — including inline and anonymous ones: `@zeroed({x: i64})`, `@zeroed({a: i64; b: [2]u8})`, `@zeroed([]u8)`, and `@zeroed(@typeOf(n))`.
- **Return Type:** the type argument itself.
- Integers and floats → `0`, booleans → `false`, arrays/tuples/structs → every element and field zeroed, `?T` → `null`, enums → the variant whose value is `0`, slices and strings → the empty value.
- The check is recursive: a struct is zeroable only when all of its fields are. A field that has no zero value (a non-null `*T`, a function value, a union in v1, an enum with no `0` variant, an uninhabited type) rejects the whole expression, and the diagnostic names the path to that part:

  ```
  error: @zeroed(Wrapper) is invalid: part 'conn.handle' has type '*Handle', a non-null pointer, which has no zero value (hint: use '?*Handle' if it may be absent)
  ```

- The element type of a zero-length array is still checked, so generic `[N]T` code cannot pass at `N = 0` and fail at `N = 1`.
- A zero value, not an allocation and not uninitialized memory: it lives wherever the binding lives. Use a separate in-place operation to zero existing storage.
- Field defaults and constructors are ignored — `@zeroed` always means zero.
- `@zeroed(T)` is rejected when `T` has private fields and the call is written outside `T`'s body (same encapsulation rule as struct literals); construct those types with a `static` factory in the declaring struct.
- Slices and strings zero to their **empty value** (length 0), so `@zeroed([]u8)` has no elements to index; use a sized array (`[N]u8`) or real storage when the elements are written afterwards.

---

### `@nameOf`
Extracts the string identifier name of an enum variant, error set member, or named symbol:

```lls
@enum Color { Red, Blue }
@error FileError { NotFound, Denied }

pub @func main() {
    print(@nameOf(Color.Red));          # "Red"
    print(@nameOf(FileError.NotFound)); # "NotFound"
}
```

- **Signature:** `@nameOf(declaration_or_variant)`
- **Return Type:** `string`.
- **Constraint:** Expects an enum variant, error variant, or named function/variable declaration. Rejects raw literals or bare arithmetic expressions.

---

### Field Reflection

Four intrinsics expose a type's declared fields at compile time. They accept a named `@struct` or a shape type declared with `@type` (`@type Pair = { a: u8; b: i64 };`); tuples, enums, unions, and primitive types are rejected. Type parameters of a generic are resolved again on each instance, so these work inside type functions.

Fields are reported in declaration order, and `@fieldOffset` follows the same layout rules as `@sizeOf` (alignment padding included).

#### `@fieldCount`
```lls
@struct Point { x: i64; y: f64; }
@type Pair = { a: u8; b: bool };
print(@fieldCount(Point)); # 2
print(@fieldCount(Pair));  # 2
```
- **Signature:** `@fieldCount(T)`
- **Return Type:** `i64`.

#### `@fieldName`
```lls
print(@fieldName(Point, 0)); # "x"
print(@fieldName(Point, 1)); # "y"
```
- **Signature:** `@fieldName(T, index)`
- **Return Type:** `string`.
- **Constraint:** `index` must be an integer literal within `0 .. @fieldCount(T)`.

#### `@fieldType`
```lls
$v: @fieldType(Point, "y") = 2.5;
print(v, @typeOf(v)); # 2.5 f64
```
- **Signature:** `@fieldType(T, name)`
- **Return Type:** `type` — usable anywhere a type annotation is accepted.
- **Constraint:** `name` must be a string literal naming a field of `T`.

#### `@fieldOffset`
```lls
print(@fieldOffset(Point, "x")); # 0
print(@fieldOffset(Point, "y")); # 8
```
- **Signature:** `@fieldOffset(T, name)`
- **Return Type:** `i64` (byte offset from the start of `T`).
- **Constraint:** `name` must be a string literal naming a field of `T`.

---

## 3. Casting & Conversion

### `@as`
Performs explicit conversions between numeric widths or distinct `@type` definitions:

```lls
# Numeric widening
$small: u8 = 10;
$big: i64 = @as(i64, small);

# Range-checked narrowing
$narrow: u8 = @as(u8, big);

# Distinct nominal type casting
@type UserId = i64;
$uid = @as(UserId, 1234);
```

- **Signature:** `@as(TargetType, expression)`
- **Return Type:** `TargetType`.
- **Safety:** Widening is lossless. Narrowing is checked against target bounds and traps if out of range.
- **Pointers:** `@as` cannot dereference or take addresses (`*T` ↔ `T`, `**T` ↔ `*T`); use explicit `*` and `&` instead.

---

## 4. Error Checking

### `@isError`
Checks at runtime whether an expression evaluates to an error:

```lls
@error ParseError { Invalid }

@func parse(s: string): i64 | ParseError {
    @if (s == "") { return ParseError.Invalid; }
    return 42;
}

pub @func main() {
    $res = parse("");
    @if (@isError(res)) {
        print("Failed to parse");
    }
}
```

- **Signature:** `@isError(expression)`
- **Return Type:** `bool` (`u1`).
- Returns `true` for typed `@error` set variants and dynamic `error("...")` instances.
- Returns `false` for normal values (`0`, `false`, `null`, empty strings).

---

## 5. Memory & Pointers

### `@addrOf`
Retrieves the memory address (integer pointer value) of an aggregate place:

```lls
@struct Point { x: f64; y: f64; }

$pt = Point { x: 1.0, y: 2.0 };
$address: i64 = @addrOf(pt);
```

- **Signature:** `@addrOf(place)`
- **Return Type:** `i64`.
- **Constraint:** Requires an aggregate place or pointer (`*T`). Does not accept optionals or primitive scalar values.

---

### `@sliceOf`
Borrows memory reached through a pointer as a slice of `count` elements. This is
the bridge from C-style pointer results to bounds-checked slice walking, so no
pointer arithmetic is needed:

```lls
$numbers: [4]i32 = [10, 20, 30, 40];
$mid = @sliceOf(&numbers[1], 2);   # []i32 { 20, 30 }
print(mid[0]);                     # 20
```

- **Signature:** `@sliceOf(ptr, count)`
- **Return Type:** `[]T` borrowed from `ptr`.
- **Constraint:** `ptr` must be `*T` or `?*T`; `count` is an integer element
  count. The slice aliases existing storage (nothing is copied), so writes
  through it are visible at the source. The caller vouches that `count`
  elements are readable, exactly as when passing the pointer to C.

### `@bytesOf`
Views the bytes behind a slice without copying. A record buffer can be handed to
C as bytes this way:

```lls
$pairs: [2]Pair = [Pair { left: 1, right: 2 }, Pair { left: 3, right: 4 }];
$raw = @bytesOf(pairs[0..]);   # []u8, length 2 * @sizeOf(Pair)
```

- **Signature:** `@bytesOf(slice)`
- **Return Type:** `[]u8` (or `[]const u8` for a read-only slice).
- **Constraint:** Requires a slice. The element type's alignment is preserved,
  so the result can be cast back with `@fromBytes`.

### `@fromBytes`
Views a byte slice as a slice of whole records. This is how variable-length C
buffer layouts (`inotify_event`, `sockaddr`, NUL-separated name lists) are walked
with ordinary indexing instead of pointer casts:

```lls
$view = @fromBytes(Pair, raw);   # []Pair { { 1, 2 }, { 3, 4 } }
print(view[1].right);            # 4
```

- **Signature:** `@fromBytes(T, bytes)`
- **Return Type:** `[]T` borrowed from `bytes`.
- **Constraint:** `bytes` must be a `[]u8` slice; `T` must have a static size.
  Alignment is checked at runtime, and a trailing partial record traps instead
  of being silently dropped.

### `@memcpy`
Copies every element of `src` into `dst`, one machine copy rather than a byte
loop. Both operands may be slices or fixed arrays of the same element type:

```lls
$scratch: [4096]u8 = @zeroed([4096]u8);
@memcpy(scratch, incoming);          # fixed arrays

$bytes = @sliceOf(@ptrFromInt(*u8, @addrOf(scratch)), 4096);
@memcpy(dst_slice, bytes);           # slices
```

- **Signature:** `@memcpy(dst, src)`
- **Return Type:** `void`.
- **Constraint:** `dst` must be writable (`[]T` / `[N]T`). Element types must be
  identical — this is a raw copy, so no width conversion happens. Lengths must
  match; a mismatch is a compile error for fixed arrays and traps at runtime for
  slices.

### `@memset`
Writes one element value across a whole buffer:

```lls
@memset(scratch, 0);         # [4096]u8 filled with zero bytes
@memset(points, Point { x: 0, y: 0 });
```

- **Signature:** `@memset(dst, value)`
- **Return Type:** `void`.
- **Constraint:** `dst` must be a writable `[]T` or `[N]T`; `value` must be
  assignable to the element type. Fixed arrays are written in place (the emitter
  passes their address), so the original buffer changes.

---

## 6. External Interop

### `@extern`
Declares an external C function or data symbol for linking. Extern declarations are file-scope only and are resolved by the native backend.

```lls
pub @extern "c" @func puts(s: c_str): i32;
@extern "c" @func getpid(): i32;
@extern "c" @func strlen(s: c_str): usize;
@extern "c" @func getenv(name: c_str): ?c_str;
@extern "c" @func malloc(size: usize): ?*u8;
@extern "c" @func free(ptr: ?*u8): void;
@extern "c" @func printf(fmt: c_str, ...): i32;
@extern "c" optind: i32;

pub @func main() {
    $n: i32 = printf("pid=%d\n", getpid());
    optind = optind + 1;
}
```

- **Function syntax:** `( "pub" )? "@extern" STRING "@func" IDENTIFIER "(" ExternParams? ")" ( ":" Type )? ";"`. An omitted return type means `void`.
- **Data syntax:** `( "pub" )? "@extern" STRING IDENTIFIER ":" Type ";"`. The declared type must be a supported C type other than `void`; the symbol is a mutable C global.
- **ABI:** the string is required and only `"c"` is supported.
- **Parameters:** names and types are mandatory. `...` may appear only as the final parameter-list token, and at least one fixed parameter must precede it.
- **Calling:** extern functions are not values. They may only be called directly (including through a module import such as `lib.puts(...)`); passing one as a function value is an error.
- **Data access:** data symbols are ordinary lvalues. Read, assign, use `@typeOf`/`@nameOf`, or qualify a `pub` symbol through a module (`lib.optind`). Calling a data symbol is an error.
- **Linking:** the LLTS name is the link symbol; `pub` only controls module export. libc is linked by the native pipeline.
- **Not supported yet:** non-C ABIs, symbol aliasing, extern structs passed by value, and implicit `string` to `c_str` conversion.

#### C type mapping

| LLTS type | Emitted Zig |
| --- | --- |
| `i8`, `i16`, `i32`, `i64`, `u8`, `u16`, `u32`, `u64`, `isize`, `usize` | same |
| `f32`, `f64` | same |
| `void` | function return only; rejected for data symbols |
| `c_str` | `[*:0]const u8` |
| `?c_str` | `?[*:0]const u8` |
| `*T`, `?*T` | `*T`, `?*T` |

`c_str` is a narrow, first-class type: it accepts string literals and other `c_str` values, works with optional unwrapping, null comparison, and `@if`, but does not support `len`, slicing, arithmetic, or printing. A `string`/slice is not implicitly converted to `c_str`; pass a `*u8` byte buffer where C expects mutable storage.

Fixed arguments are checked against the declared C type. For variadic calls, trailing arguments follow the usual C default promotions: `i8`/`i16`/`u8`/`u16` and bools become `i32`, `f32` becomes `f64`, untyped integer literals become `i32`, and pointers/`c_str` pass through unchanged. Runtime `string` values and structs are rejected in variadic positions.

---

## 7. Legacy Allocations

### `@new` *(Removed)*
Former heap/arena allocation hook. The compiler **rejects** `@new`. Allocate through the standard library instead:

```lls
@const $mem = @import("mem");
$ptr = mem.alloc.create(a, Point)?;
$bytes = mem.alloc.alloc_slice(a, u8, n)?;
```

`create` / `alloc_slice` return `T | AllocError`, so propagate with `?` (or
branch with `@if`). `.?` is only for optionals (`?T`).

See `docs/design/allocators.md` and `std/mem`.

---

## 8. Target Introspection

These intrinsics describe the target the code is being compiled for: the
`--target` triple when one is passed, otherwise the host.

```lls
@func fence() {
    @if (@targetArch() == TargetArch.X86_64) {
        @asm("mfence");
    } @else @if (@targetArch() == TargetArch.Aarch64) {
        @asm("dmb ish");
    } @else {
        @fail("no fence for this target");
    }
}
```

| Intrinsic | Returns | Notes |
| :--- | :--- | :--- |
| `@targetArch()` | `TargetArch` | `X86_64`, `Aarch64`, `X86`, `Arm`, `Riscv64`, `Riscv32`, `Wasm32`, `Wasm64`, `PowerPc64`, `PowerPc32`, `S390x`, `Unknown` |
| `@targetOs()` | `TargetOs` | `Linux`, `Macos`, `Windows`, `Freebsd`, `Openbsd`, `Netbsd`, `Dragonfly`, `Solaris`, `Android`, `Ios`, `Wasi`, `Emscripten`, `Uefi`, `Plan9`, `Unknown` |
| `@targetFamily()` | `TargetFamily` | `Unix`, `Windows`, `Wasm`, `Unknown` |
| `@targetBits()` | `i64` | Pointer width: `32` or `64` |
| `@targetTriple()` | `string` | The triple as given to `--target`; the host triple otherwise |

`TargetArch`, `TargetOs`, and `TargetFamily` are built-in enums: you cannot
redeclare them, and their variants are the values above.

Because the results are compile-time constants, `@if` and `@switch` over them
specialise the program: only the matching arm is typechecked and emitted, so a
dead arm may contain inline assembly or names that do not exist on the current
target.

```lls
@switch (@targetArch()) {
    TargetArch.X86_64 => { print("x86_64"); },
    TargetArch.Aarch64 => { print("aarch64"); },
    @else => { print("other"); },
}
```

Comparing against the OS family is usually the most portable test:

```lls
@if (@targetFamily() == TargetFamily.Unix) { ... }
```

> [!NOTE]
> A vendor component in the triple is ignored: `x86_64-unknown-linux-gnu` and
> `x86_64-linux` both report `TargetArch.X86_64` with `TargetOs.Linux`.

For most code, import `std/os` instead of calling these directly — it exposes
`os.arch`, `os.os`, `os.family`, `os.bits`, and `os.triple` as constants, which
fold exactly the same way:

```lls
@const $os = @import("os");

@if (os.bits == 32) { ... }
```
