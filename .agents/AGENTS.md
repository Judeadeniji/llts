## 1. What MUST Be in the Core Language

These are the primitive building blocks. The compiler must understand these intrinsically because they map directly to CPU instructions, memory layouts, or execution flow control. [2, 3]

* Primitive Types: Booleans, signed/unsigned integers, floating-point numbers, and pointers.
* Flow Control: Branching (if/else), looping (while/for), and jumping (return, break).
* Memory Layout Mechanics: Structural declarations (struct, class, or enums) and basic stack allocation.
* Basic Operators: Arithmetic (+, -, *, /), bitwise transformations (<<, &, |), and assignment (=).
* Function Invocation: The calling convention mechanism (how variables are pushed onto the stack and how execution jumps to a new memory address). [4, 5, 6, 7, 8]

## 2. What SHOULD Be in the Standard Library

These are features built using the core language components. The compiler does not need to know how these work; it just treats them as code written by a developer. [9, 10, 11]

* Dynamic Collections: Vectors, Resizable Arrays, HashMaps, and Linked Lists.
* Data Parsing: Converting strings to numbers (like atoi), text formatting, and regex processing.
* Mathematical Operations: Higher-level math functions like sin(), cos(), sqrt(), and random number generators.
* Time & Date Tracking: Structs for measuring epoch time, formatting timestamps, and handling timezones. [12, 13, 14, 15]

## 3. The "Gray Area" (Compiler Intrinsics)

This is where language design gets tricky. Some features look like standard library functions to the developer, but they require compiler intrinsics (special hooks) because they need low-level OS access, magic memory access, or type metadata. [16, 17]

* Memory Management (malloc / free / new): The language needs a syntax hook or a runtime engine to request heap pages from the OS. In C, malloc is a library function calling an OS hook. In Go/Java, memory allocation is part of the core language runtime (Garbage Collector). [18, 19, 20, 21, 22]
* Input/Output (print / read): In Python, print() is a core built-in function. In C, printf() is a library function wrapping a syscall. Deciding which path to take depends on how fundamental you want console I/O to be. [23, 24, 25, 26, 27]
* Reflection / Type Inspection: If your language allows checking a type at runtime (e.g., typeof(x)), the compiler must inject metadata into the compiled binary. This requires a bridge where the library reads core compiler structures. [28, 29]

## 4. Coding Guidelines

* **Zig Imports:** NEVER inline Zig imports (e.g., do not write `@import("some/module.zig").func()`). Always declare imports as top-level constants at the beginning of the file (e.g., `const module = @import("some/module.zig");`) and use the constant.
* **Temporary Directory:** On the GitHub Codespace, use system `/tmp` for Zig (`TMPDIR=/tmp`). The Codespace `/tmp` is a large real disk (`/dev/sdb1`), while `./.tmpdir` on the workspace loop device fills quickly and slows builds. Keep agent-side log captures under the local checkout's `./.tmpdir/` (that path is only for logs synced back to the machine running `gh cs ssh`, not for Zig temps on the Codespace).
* **Log Expensive Commands:** Always redirect the full output of long-running commands (builds, test suites, full-suite runs) to a log file under the local `./.tmpdir` (e.g. `gh cs ssh … > ./.tmpdir/test.log 2>&1`) and inspect the log afterwards. Do not pipe expensive commands through `tail`/`head`/`grep` in a way that loses the full output, and never rerun an expensive command just to see a different slice of its output.

## 5. Compiler Authority (Non-Negotiable)

The compiler front end (scanner → parser → typecheck → analysis) is the single source of truth. Backends lower compiler facts; they never recreate them.

* The native emitter MUST consume facts produced by the compiler: resolved expression/param/return types, resolved call and method targets, constant values, control-flow termination, reachability, mutability/read facts, struct layout, enum/error/typedef information, and intrinsic plans.
* The native emitter MUST NOT re-parse type displays, re-infer expression types, re-resolve names or methods, re-fold constants, re-run reachability, re-derive return types, or re-analyze control flow or mutation.
* If the emitter needs a fact the compiler has not stored, add it to `CompilerState` and record it during typecheck/analysis. Do not add a parallel implementation in the emitter.
* The emitter may only translate recorded facts into Zig and reject shapes it cannot lower. A lowering rejection must never replace, relax, or disagree with a compiler decision.
* If compiler output is wrong or incomplete, fix the compiler. Never compensate in the emitter.
## 6. Strict & Native-First Invariants

* **Strict Mode:** All new code, refactors, and test cases MUST be fully typed (parameter/field annotations). Unannotated code is rejected.
* **Native Backend:** The native pipeline is the primary compilation target. All toolchain changes must be verified against native emission (`llts emit-zig`).

## 7. Remote Builds & Tests (GitHub Codespaces)

* **Offload Builds & Tests:** Do NOT run `zig build` or test suites (`zig build test`, `zig build suite-test`, `zig build native-test`) on the local machine. Run them on the GitHub Codespace instead.
* **Codespace Name:** Default is `llts-dev-p5w5jgg4g94f9wvq` (repo `Judeadeniji/llts`, workspace `/workspaces/llts`). If it is missing or deleted, check `gh cs list` or recreate one using `.devcontainer/devcontainer.json`.
* **Sync Before Running:** Before running tests on the Codespace, sync local modified/untracked files to `/workspaces/llts`:
  `git ls-files -m -o --exclude-standard | tar -czf - -T - | gh cs ssh -c llts-dev-p5w5jgg4g94f9wvq -- 'cd /workspaces/llts && tar -xzf -'`
* **Run & Log:** Execute the build/test command via `gh cs ssh` (outside sandbox so `gh` can access keyring and network) with `TMPDIR=/tmp` on the Codespace, and redirect full output to the local `./.tmpdir/*.log`:
  `gh cs ssh -c llts-dev-p5w5jgg4g94f9wvq -- 'cd /workspaces/llts && TMPDIR=/tmp zig build test' > ./.tmpdir/test.log 2>&1`


