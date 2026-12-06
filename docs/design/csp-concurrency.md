# Design: Go-Style Concurrency (CSP Tasks, Channels & `select`)

Status: exploratory design note (not yet scheduled or implemented). Targets the
native Zig backend only.

Goal: capture the architectural trade-offs, memory-safety constraints, and a
phased implementation path for adding Go-style concurrency (spawned tasks +
typed channels + `select`, same idea rather than identical API) to a matured
LLTS—written so you can pick this up cold months from now.

---

## 1. TL;DR

1. **Start with CSP over a work-stealing OS thread pool**, not M:N green
   threads. You get ~80% of Go's ergonomics (channels, `select`, effortless
   fan-out/fan-in) at ~20% of the runtime complexity, and it plays cleanly with
   C FFI (`@extern`).
2. **The hardest problem is LLTS's memory model, not the scheduler.** LLTS has
   no tracing GC; aggregates live in a per-context `frame` bump arena
   (`src/runtime/context.zig`) that grows in pointer-stable chunks and rewinds
   at frame exits. Tasks and channels must enforce **sendability** (no
   frame-local `*T` / `[]T` crossing task boundaries) or **structured scopes**
   (tasks guaranteed to join before the parent frame exits).
3. **Keep the language surface backend-agnostic.** If you design around
   `spawn` / `Chan(T)` / `select`, you can back it with an OS thread pool first
   and swap in stackful coroutines + an async netpoller later without changing
   user code.

---

## 2. Why Go's Model Doesn't Drop In Directly

Go makes `go fn()` feel effortless because it has two things LLTS intentionally
avoids:
- **A tracing garbage collector:** A goroutine can capture any pointer and
  outlive its spawner without dangling pointers.
- **Growable/split stacks + an integrated netpoller:** Blocking on a channel or
  socket parks the goroutine, not the OS thread.

In LLTS today:
- **`Context.frame` is a chunked bump arena** (initial chunk
  `DEFAULT_FRAME_CAPACITY = 4 KiB`, no total cap, `src/runtime/context.zig`).
  `leaveFrame` rewinds to its watermark and releases the chunks allocated above
  it. If a spawned task outlives the function that spawned it, any `*T` or
  `[]T` pointing into the caller's released chunks becomes a dangling pointer.
- **`trace.active` is a single global** (`src/runtime/trace.zig`, activated by
  `Context.activate`). Multiple concurrent tasks running on different OS
  threads would race on it.
- **`immortal` is a single unsynchronized chunked arena** in `Context`.

---

## 3. Two Paths: Thread-Pool CSP vs. M:N Green Threads

| Dimension | Path A: Thread-Pool CSP (Recommended First) | Path B: M:N Green Threads + Netpoller |
|---|---|---|
| **Execution** | OS threads / work-stealing pool (`std.Thread`) | M OS threads running N stackful coroutines |
| **Stacks / Contexts** | One `Context` per worker thread (`threadlocal`) | Virtual-memory stacks (`mmap` + guard pages) + arch-specific context switch asm (`x86_64`, `aarch64`) |
| **Channels & `select`** | Ring buffer + mutex/futex + condvars in `src/runtime/` | Wait-queue parking/unparking integrated with scheduler |
| **I/O & C FFI (`@extern`)** | Works naturally (blocks only that OS thread) | Requires `epoll`/`kqueue`/`io_uring` netpoller; blocking C calls still stall worker threads |
| **Scale** | Hundreds to thousands of concurrent tasks | 100k+ idle/I/O-bound tasks |
| **Complexity** | **Moderate** | **Hard** (effectively a mini Go runtime) |

**Recommendation:** Build **Path A** first. Only invest in **Path B** if LLTS
later targets high-concurrency network servers (100k+ concurrent sockets) where
thread-per-blocking-call becomes a bottleneck.

---

## 4. The Core Design: Making CSP Fit LLTS's Memory Model

LLTS enforces **Scoped Downward Borrowing & Lexical Exclusivity** via
compile-time escape analysis (`src/compiler/escape.zig`). Concurrency should
extend this model rather than bypass it.

### 4.1 Unscoped `spawn` & Channels → Value-Send Only
When a task can outlive its caller (or a value is sent over a channel), the
compiler must require that the captured/sent data is **frame-independent**:
- **Allowed:** primitives (`i64`, `f64`, `bool`, etc.), flat scalar structs,
  immutable/immortal data (string literals, `@const` globals), or explicit
  heap-owned / refcounted handles (if/when LLTS has a heap handle type).
- **Rejected at compile time:** `*T` or `[]T` borrowing from a local `frame`
  allocation, and closures capturing mutable or frame-local references.

### 4.2 Structured Concurrency (`scope`) → Zero-Copy Borrowing
A `scope` block (nursery) that **joins all spawned child tasks before exiting**
maps directly onto LLTS's `defer` and frame-region semantics:
- Because the parent's `frame` is guaranteed to remain alive until every child
  in the `scope` finishes, child tasks can safely borrow `@const` pointers or
  slices from the parent frame with **zero copying and zero heap allocation**.
- Mutable borrows across parallel children would still be rejected (preventing
  data races at compile time).

---

## 5. Architecture Changes Needed

### 5.1 Runtime (`src/runtime/`)
1. **Per-thread `Context`:**
   - Change `trace.active` (`src/runtime/trace.zig`) to `threadlocal` so trap
     diagnostics work per thread without races.
   - Give each worker thread its own `Context`. The initial frame chunk is
     only 4 KiB (no total cap), so idle workers cost almost nothing and a
     busy one grows on demand.
   - Synchronize `immortal` allocations (atomic bump or per-thread slabs) if
     tasks can allocate immortal data concurrently.
2. **Thread Pool:**
   - Work-stealing or shared-queue pool built on Zig's `std.Thread`,
     `std.atomic`, and futexes/condvars.
3. **Typed Channels & `select`:**
   - Bounded (ring buffer) and unbuffered (rendezvous) MPMC channels with
     `send`, `recv`, `try_send`, `try_recv`, and `close`.
   - `select` multiplexing over multiple channel operations (with randomized
     case polling and deterministic lock ordering to avoid deadlocks).

### 5.2 Compiler Front End & Emitter (`src/compiler/`)
Per LLTS's **Compiler Authority** rule, all concurrency rules live in the front
end and are recorded in `CompilerState`—the Zig emitter only lowers recorded
facts:
1. **Syntax & AST (`src/scanner/`, `src/parser/`, `src/ast/`):**
   - Syntax for spawning (`@spawn` / `go` / `scope`), channel type (`Chan(T)` or
     intrinsic), and `select`.
2. **Typecheck & Sendability (`src/compiler/typecheck/`, `src/compiler/escape.zig`):**
   - Enforce that only sendable types cross `spawn` / `Chan(T).send`.
   - Enforce borrow lifetimes for structured `scope` blocks.
3. **Codegen (`src/compiler/codegen/`):**
   - Emit worker entry thunks that initialize/activate the thread's `Context`
     (or reuse the worker pool's `Context`), run the task body, and rewind the
     frame on completion.

---

## 6. Phased Implementation Roadmap

- **Phase 1 — Thread-Safe Runtime Foundation:**
  Make `trace.active` `threadlocal`, support per-thread `Context`, and make
  `immortal` thread-safe. Add multi-threaded runtime tests in
  `src/runtime/tests.zig`.
- **Phase 2 — Sendability Rules in `escape.zig`:**
  Define and test compile-time checks for what types/closures can safely cross
  task and channel boundaries.
- **Phase 3 — Thread Pool + `Chan(T)` + `spawn`:**
  Implement bounded/unbounded channels and the worker pool in `src/runtime/`;
  wire up the syntax, typecheck, and Zig emission.
- **Phase 4 — `select` + Structured `scope`:**
  Add multi-channel `select` and scoped task groups that join on scope exit.
- **Phase 5 (Optional / Future) — Coroutines + Async Netpoller:**
  Only if needed for 100k+ concurrent I/O workloads: replace thread-pool task
  execution with stackful coroutines + `epoll`/`kqueue`/`io_uring` under the
  same `spawn` / `Chan(T)` / `select` API.

---

## 7. Open Questions to Resolve Before Implementing

1. **Error propagation:** How do `T ! E` errors in a spawned task surface?
   (e.g., returned through a `JoinHandle(T ! E)` in `scope`, or sent over a
   channel, while uncaught traps print the task's `trace_stack` and abort?)
2. **Channel closing & ownership:** Who owns closing a channel, and does
   `recv` return `?T` (returning `null` when closed and empty, like Go's
   `v, ok := <-ch`)?
3. **Heap-owned values:** Will a matured LLTS have an explicit heap/allocator
   handle type (e.g., `Box(T)` / arena handle) that can be moved across
   channels without copying large structs?
4. **Worker `frame_capacity`:** What default frame size balances recursion
   headroom against memory usage when spawning N worker threads?
