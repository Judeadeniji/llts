# Inline Assembly in LLTS

Native builds support target-specific, side-effecting assembly with the `@asm` intrinsic.

## Basic Syntax

Native code may embed target-specific, side-effecting assembly with `@asm("template")`. The template must be a string literal. Use a fenced multiline string for multi-instruction templates:

```lls
@asm(```
    nop
    nop
```);
```

## Extended Assembly

Extended assembly uses GNU-style template, output, input, and clobber sections:

```lls
@asm(ReturnType, ```<template> : <outputs> : <inputs> : <clobbers>```)
```

`${expression}` holes bind LLTS values without string formatting or runtime assembly building:

```lls
$sum = @asm(i64, ```
    movq %[left], %[result]
    addq %[right], %[result]
    : [result] "=&r" (-> i64)
    : [left] "r" (${left}),
      [right] "r" (${right})
    : "cc", "memory"
```);
```

## Operands, Constraints, and Clobbers

* **Literal Registers vs Operands:** Write literal CPU registers with doubled percent signs (e.g. `%%rax`, `%%rdi`), and reference named inputs/outputs as `%[name]`.
* **Constraints:**
  * `"r"`: General-purpose register input.
  * `"=r"` / `"=&r"`: Output register (`&` denotes early-clobber to prevent sharing with inputs).
  * `"+r"`: Read-modify-write in-place operand on a mutable place (e.g. `[x] "+r" (${x})`).
  * `"{reg}"`: Specific hardware register constraint (e.g. `"{rax}"`, `"{rdi}"`, `"{rsi}"`).
* **Clobbers:** List clobbered registers and effects in the 4th section (e.g. `"cc"` for condition flags, `"memory"` for memory barriers, or clobbered registers like `"rcx"`, `"r11"`).
* **Rules & Limits:**
  * Operands must fit within CPU register sizes (at most 8 bytes on 64-bit targets). Aggregates and slices (`[]byte`, which are 16-byte structs) cannot be passed directly into registers.
  * To pass a memory buffer, declare a fixed-size byte array and pass its pointer using `&` (e.g. `$buf: [3]u8 = [72, 105, 10]; $p = &buf;`).
  * Operand values must be written as `${expr}` holes. To pass an immediate constant into a register, bind it to a local variable first (e.g. `$nr: i64 = 1;` then `(${nr})`).
  * `asm goto` is not supported.

## Verified Linux x86-64 Examples

### 1. Exit with status 42 (`sys_exit` = 60)

```lls
pub @func main() {
    @asm(```
        movq $60, %%rax
        movq $42, %%rdi
        syscall
    ```);
}
```

### 2. In-place update (`+r` operand)

```lls
pub @func main() {
    $x: i64 = 21;
    @asm(void, ```
        addq %[x], %[x]
        : [x] "+r" (${x})
        :
        : "cc"
    ```);
    print(x); // 42
}
```

### 3. Linux x86-64 `write` syscall with buffer pointer (`sys_write` = 1)

Syscall calling convention on Linux x86-64 uses `rax` for the syscall number, `rdi`, `rsi`, `rdx` for arguments 1-3, and clobbers `rcx` and `r11`:

```lls
pub @func main() {
    $buf: [3]u8 = [72, 105, 10]; // 'H', 'i', '\n'
    $p = &buf;
    $nr: i64 = 1;
    $fd: i64 = 1;
    $n: i64 = 3;
    $r = @asm(i64, ```
        syscall
        : [ret] "={rax}" (-> i64)
        : [nr] "{rax}" (${nr}),
          [fd] "{rdi}" (${fd}),
          [buf] "{rsi}" (${p}),
          [cnt] "{rdx}" (${n})
        : "rcx", "r11", "memory"
    ```);
    print("bytes written:", r);
}
```

## Architecture-Conditional Assembly

LLTS provides compile-time target detection via the `@targetArch()` and `@targetOs()` intrinsics and the builtin `TargetArch` / `TargetOs` enums. This allows writing portable source files that emit the correct assembly for each target without runtime branching — dead arms are eliminated at compile time before the assembler sees them.

### Portable Exit Example (AArch64 & x86-64 Linux)

```lls
pub @func main() {
    @if (@targetArch() == TargetArch.Aarch64) {
        # Linux AArch64: exit syscall = 93, return code in x0
        @asm(```
            mov x8, #93
            mov x0, #42
            svc #0
        ```);
    } @else @if (@targetArch() == TargetArch.X86_64) {
        # Linux x86-64: exit syscall = 60, return code in rdi
        @asm(```
            movq $60, %%rax
            movq $42, %%rdi
            syscall
        ```);
    } @else {
        @fail("unsupported architecture for inline asm exit");
    }
}
```

When compiling this file:
- `llts build` on an AArch64 host → only the AArch64 `@asm` arm is emitted
- `llts build --target x86_64-linux` → only the x86-64 `@asm` arm is emitted
- `llts build --target riscv64-linux` → compile error: `unsupported architecture for inline asm exit`

### Portable Write Syscall (AArch64 & x86-64 Linux)

```lls
pub @func write_stdout(msg: string): i64 {
    $ptr = &msg[0];
    $len = msg.len;

    @if (@targetArch() == TargetArch.Aarch64) {
        # AArch64 Linux: write = 64, args in x0(fd), x1(buf), x2(count)
        $nr: i64 = 64;
        $fd: i64 = 1;
        return @asm(i64, ```
            svc #0
            : [ret] "={x0}" (-> i64)
            : [nr] "{x8}" (${nr}),
              [fd] "{x0}" (${fd}),
              [buf] "{x1}" (${ptr}),
              [cnt] "{x2}" (${len})
            : "x8", "memory"
        ```);
    } @else @if (@targetArch() == TargetArch.X86_64) {
        # x86-64 Linux: write = 1, args in rdi(fd), rsi(buf), rdx(count)
        $nr: i64 = 1;
        $fd: i64 = 1;
        return @asm(i64, ```
            syscall
            : [ret] "={rax}" (-> i64)
            : [nr] "{rax}" (${nr}),
              [fd] "{rdi}" (${fd}),
              [buf] "{rsi}" (${ptr}),
              [cnt] "{rdx}" (${len})
            : "rcx", "r11", "memory"
        ```);
    } @else {
        @fail("unsupported architecture for write syscall");
    }
}
```

### Target Detection Reference

| Intrinsic | Return Type | Description |
|-----------|-------------|-------------|
| `@targetArch()` | `i64` | Tag of `TargetArch` variant for current target |
| `@targetOs()` | `i64` | Tag of `TargetOs` variant for current target |

**`TargetArch` variants:** `X86_64`, `Aarch64`, `X86`, `Arm`, `Riscv64`, `Riscv32`, `Wasm32`, `Wasm64`, `PowerPc64`, `PowerPc32`, `S390x`, `Unknown`

**`TargetOs` variants:** `Linux`, `Macos`, `Windows`, `Freebsd`, `Openbsd`, `Netbsd`, `Dragonfly`, `Solaris`, `Android`, `Ios`, `Wasi`, `Emscripten`, `Uefi`, `Plan9`, `Unknown`

### Compile-Time Folding Behavior

The `@if (@targetArch() == TargetArch.Aarch64)` pattern is evaluated during type checking:
1. `@targetArch()` is a comptime-known value (resolved from `--target` or host)
2. `TargetArch.Aarch64` is an enum variant with a known tag
3. The equality comparison folds to `true` or `false` at compile time
4. Only the live `@if` arm is typechecked and emitted to Zig/LLVM
5. Dead arms (including any `@asm` for the wrong architecture) are completely eliminated — they never reach the assembler

This is the same mechanism used by `@fail` in type functions: only the live branch participates in compilation.
