# LLTS Documentation

Welcome to the documentation for LLTS — a small systems language with a compact type system, explicit memory management, and a hand-written compiler with a native backend.

## Contents

- [**Getting Started**](getting-started.md)  
  Toolchain prerequisites, building from source, writing your first program, compiling to a native binary, and editor configuration.

- [**Language Tour**](tour.md)  
  A fast-paced walkthrough of LLTS features: bindings, honest widths, arrays/slices, control flow expressions, methods, memory model, errors, and metaprogramming.

- [**Syntax & Grammar Reference**](syntax-and-grammar.md)  
  Formal specification of source encoding, tokens, comments, the `$` sigil, keywords, literal formats, operator precedence (14 levels), and EBNF grammar.

- [**Variables, Bindings & Scoping**](variables-and-bindings.md)  
  The `$` declaration-only sigil, mutable variables, immutable `@const` bindings, deep struct immutability, lexical scope frames, shadowing warnings, and labeled block expressions.

- [**Operators & Expressions**](operators-and-expressions.md)  
  Checked arithmetic traps, modular wrapping (`+%`, `-%`, `*%`), power (`^`/`**`), bitwise operators & shift ranges (`0..63`), boolean logic, null-coalescing (`??`), pipes (`|>`), and the complete 14-level precedence table.

- [**Strings & Multiline Templates**](strings-and-templates.md)  
  The `string` immutable byte slice type, character escapes, multiline fenced templates (`` ```...``` ``), string interpolation (`${expr}`), `.len`, and string slicing.

- [**Strings, Arrays, Slices & Tuples**](sequences.md)  
  In-depth architectural guide to linear collections: sized arrays (`[N]T`), fat-pointer slices (`[]T`), strings, heterogeneous tuples (`[A, B]`), bounds safety, bidirectional literal propagation, in-place slice mutation, and escape analysis.

- [**Type System Documentation**](types/README.md)  
  In-depth guide to the LLTS type system:
  - [Primitive Widths & Scalar Types](types/primitive-widths.md) (`i8`–`i64`, `u1`–`u64`, floats, `void`, `never`, `@as`)
  - [Compound & Structural Types](types/compound-types.md) (`[N]T`, `[]T`, `[A, B]`, `*T`, anonymous shapes)
  - [Algebraic Types & Flow Narrowing](types/algebraic-types.md) (`?T`, `A | B`, `A & B`, flow typing, unwrap operators)
  - [User-Defined Types](types/user-defined.md) (`@struct`, `@enum`, `@error`, `@type`, `@alias`)
  - [Structs vs. Shapes](types/structs-vs-shapes.md) (nominal `@struct` records vs structural shapes: identity, assignability, methods, layout, and backend status)

- [**Structs vs. Shapes**](types/structs-vs-shapes.md)
  A dedicated comparison of nominal `@struct` records and structural shapes,
  including type identity, assignability rules, method support, layout, and
  function fields.

- [**Type Soundness, Flow Analysis & Discriminated Unions**](type-soundness-and-flow.md)  
  Strict mode invariants (`--strict`), truthiness coercion prohibition, flow-sensitive type narrowing, branch join semantics, partial union access rules, discriminated unions with kind matching, and literal singleton types (`const <lit>`).

- [**Control Flow**](control-flow.md)  
  Comprehensive guide to statements and expressions: `@if` (value-producing, captures), `@switch` pattern matching, labeled switch continue (`continue :lbl`), `@for` (range, condition, iter), labels, and `break`/`continue`/`return`.

- [**Functions & Methods**](functions.md)  
  Function declarations (`@func`), entry point (`pub @func main`), parameter conventions, variadics (`...args`), struct methods with default pointer receivers and explicit value receivers (`self` vs `self: T`), first-class function values and closures, the pipe operator (`|>`), and compile-time type functions.

- [**Functional Programming & The Pipe Operator**](functional-and-pipes.md)  
  First-class function types (`@func(...)`), function variables, higher-order functions, closures and captures, the pipe operator (`|>`), chaining syntax, precedence, method pipes, and zero-cost backend lowering.

- [**Error Handling**](error-handling.md)  
  Explicit, typed error values: closed error sets (`@error`), dynamic errors (`error("...")`), error unions (`T | Error`), try propagation (`?`), assertion unwrap (`.?`), runtime checks (`@isError`), exhaustive matching (`@switch`), and cleanup with `errdefer`.

- [**Memory Model & Safety**](memory-and-safety.md)  
  Frame-local region memory allocation, compile-time escape analysis preventing dangling frame references, auto-cloning scalar structs, deterministic scope cleanups (`defer` and `errdefer`), and pointer rules (`*T`, `&`).

- [**Pointers & Memory Mechanics**](pointers-and-memory.md)  
  Aggregate-only pointers (`*T`, `?*T`), automatic dereferencing (`ptr.field`, `ptr[i]`), address-of rules (`&`), value copying vs pointer aliasing, method receiver modes (`self` pointer by default vs `self: T` value), `@addrOf` reflection, and strict frame escape analysis.

- [**Metaprogramming & Compile-Time Evaluation**](metaprogramming.md)  
  Compile-time type reflection (`@typeOf`, `@sizeOf`, `@nameOf`), explicit casting (`@as`), generic type functions (`@func Opt(T: type): type`), generic functions with monomorphization, and constant evaluation via `@comptime`.

- [**Compiler Intrinsics**](intrinsics.md)  
  Exhaustive reference of all `@`-prefixed builtins: `@import`, `@asm`, `@as`, `@typeOf`, `@sizeOf`, `@nameOf`, `@isError`, `@addrOf`, `@extern` (allocation lives in `std/mem`).

- [**Modules & Organization**](modules.md)  
  Multi-file project architecture, `@import` path rules (`./`, `std/…`, bare package names), `llts.mod` path dependencies, the `pub` visibility modifier, imported types/methods, circular dependency detection, and diagnostic import stacks.

- [**Tooling & CLI Reference**](tooling-and-cli.md)  
  Complete manual for the `llts` command-line tool (`run`, `build`, `emit-zig`), compiler flags (`--strict`, `-O`, `--target`, `--emit`), the `llts-lsp` language server, and the `tree-sitter-llts` grammar.

- [**Language Reference**](language-reference.md)  
  Core language guide covering declarations, control flow, operators, types, frame-local memory semantics, typed error handling, and modules.

- [**Inline Assembly Guide**](inline-assembly.md)  
  Reference for the `@asm` intrinsic in the native backend, including constraints, clobbers, register operands, and verified Linux x86-64 examples.

## Architecture & Design Notes

Internal design notes for compiler and runtime work. These are normative for the
subsystems they cover.

- [**Declaration Identity, Capabilities & Effects**](design/declaration-identity.md)  
  Why semantic decisions (sendability, spawn effects, type identity, call
  targets) must be made from declaration IDs rather than mangled names, how
  TypeScript/Rust/Swift/Zig solve it, and the phased migration that makes the
  name-based defects unwriteable. Also specifies the **`std`-optional**
  requirement: language-level types and primitives, so a third-party async
  package has the same capabilities as `std`. **Blocking for further language
  work.**

- [**Go-Style Concurrency (CSP Tasks, Channels & `select`)**](design/csp-concurrency.md)  
  Thread-pool CSP vs. M:N green threads, sendability under LLTS's frame arena,
  structured scopes, and the runtime/compiler phases for `@spawn` and `Chan(T)`.

- [**Allocators**](design/allocators.md)  
  The unified `Allocator` interface, page primitive, bump/arena allocators, and
  the size-class freelist heap.

- [**Runtime Memory**](design/runtime-memory.md)  
  Frame arenas, immortal storage, and the lifetime model the runtime relies on.

- [**Streams**](design/streams.md)  
  Stream primitives and their integration with buffers and I/O.

- [**Double Pointers**](design/double-pointers.md)  
  Semantics and lowering of `**T`.

- [**Target-Typed Declaration Literals (`::name`)**](design/decl-literals.md)  
  A proposed short form for enum variants, error members, constants, and
  static functions, resolved from the type the context expects.
