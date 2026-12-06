# Design: Runtime memory (frame + immortal arenas)

Status: implemented in `src/runtime/context.zig`. Native backend only.

Goal: pointer-stable scratch storage with a tiny default footprint, no hard
cap, and enough reclamation that long-running loops do not ratchet the resident
set. No tracing GC and no moving collector: emitted code may keep raw
`*T` / `[]T` values across calls, so storage handed out by the runtime never
moves.

---

## 1. TL;DR

1. **Two arenas, one owned region.** `frame` is per-call scratch rewound by
   `leaveFrame`; `immortal` holds escaping `&x` boxes and escaping closure
   environments, normally for program lifetime but rewound per iteration when
   the loop proof allows it (§5); a third, size-classed region (`owned`) backs
   loop-carried slices owned by their binding (§6).
2. **Chunks, not one buffer.** Each arena is a list of independently allocated
   chunks. Growing appends a chunk; earlier chunks never move, so pointers stay
   valid.
3. **Tiny start, no total cap.** Nothing is allocated at `Context.init`.
   The first allocation creates a 4 KiB chunk; chunks grow geometrically up to
   `DEFAULT_MAX_CHUNK_CAPACITY` (64 KiB). A request larger than that gets a
   dedicated chunk of its own size. Only the backing allocator / OS can stop it.
4. **Watermarks are positional.** A mark is `(chunk index, offset)`.
   `leaveFrame` / `leaveImmortal` rewind the marked chunk to `offset` and
   release every chunk above it. The common case is a single store.
5. **One spare chunk.** A released chunk at or below the chunk ceiling is kept
   for the next iteration instead of returning to the system allocator. An
   empty-watermark release keeps one small base chunk, so a loop that is the
   first allocator in its function does not `malloc`/`free` per iteration; a
   one-off chunk larger than the ceiling is released instead.
6. **Owned blocks, not the frame.** A loop-carried slice is cloned into a
   binding-owned block and the previous block is freed on the next assignment,
   so a body that would otherwise have to skip the frame rewind can keep it.

---

## 2. Why chunks instead of a big reservation

The previous model reserved 16 MiB for each arena at init and trapped when it
ran out. Two problems:

- **The cap is a cliff.** A 2M-iteration loop cloning an 11-byte string needs
  ~22 MiB and aborts at 16 MiB.
- **The reservation is not the footprint.** Pages are touched lazily, so idle
  RSS is already small; the cost is that touched pages are never returned, and
  shrinking the reservation only shrinks virtual address space.

Chunks fix both: there is no total cap, and rewinding can actually release
whole chunks back to the allocator.

The constraint that forbids growth-in-place is stated in the old code and still
holds: `realloc` may move the backing store and invalidate every pointer the
emitted program already holds.

---

## 3. Allocation rules

```
Chunk { raw: []u8, base: []u8 }
Mark  { chunk: usize, offset: usize }
Arena { chunks: []Chunk, cur_base: []u8, cur_used: usize, cur_index: usize, … }
```

- `raw` is the owned allocation; `base` is `raw` advanced to the requested
  alignment. `base.len` can be slightly smaller than `raw.len`.
- Only the newest chunk has a live bump offset, so `used` is cached in the
  arena (`cur_base`, `cur_used`, `cur_index`) instead of in `Chunk`. That keeps
  the hot allocation path free of a pointer chase into the chunk list.
- Alignment is computed from the **real address** (`base.ptr + used`), not from
  the offset, because chunk bases have mixed alignment (each was sized for the
  request that created it).
- An allocation never straddles chunks. If the request does not fit in the
  newest chunk's remaining space, `grow` appends or reuses a chunk.
- Growth target: `max(initial_chunk, request, 2 * previous_chunk)`, capped at
  `max_chunk` unless the request itself is larger. `cap` is rounded up to a
  power of two; `raw` reserves `cap + alignment - 1` bytes so the aligned base
  can still hold `cap`.
- Zero-length allocations return an empty slice without touching the arena.
  Its pointer is a dangling address aligned for the request (Zig's allocator
  uses the same trick), so callers can still `@alignCast` it.
- The arena hands back a **pointer**, and `allocFrame`/`allocImmortal` build
  the slice afterwards (`ptr[0..len]`). Returning a slice from the fast/slow
  join hid the request length from LLVM, which turned an 11-byte
  `cloneBytes` of a literal into a `memcpy@plt` call on every loop iteration.
  Keeping the length at the caller restores the inline stores.
- Exhaustion surfaces as `error.OutOfMemory` (mapped to the runtime diagnostic).

---

## 4. Rewind and reuse

`enterFrame` records the cached chunk index and bump offset.
`leaveFrame(mark)`:

1. **Fast path (inlined):** the mark's chunk is the cached current chunk → set
   `cur_used = offset`. One compare and one store.
2. **Slow path, empty watermark (`NO_CHUNK`):** keep the base chunk, zero its
   `used`, and release the rest. This is what a loop that is the first
   allocator in its function sees on its first iteration. Keeping the base chunk
   is essential: freeing it here turned a 20M-iteration loop into 20M
   `malloc`/`free` pairs (~124 s instead of ~0.4 s).
3. **Slow path, nested mark:** release chunks above the mark. Keep at most one
   spare chunk (at or below the chunk ceiling); free the rest.

LIFO is what makes this safe: an outer mark can never be above an inner one, so
an inner rewind can never release a chunk an outer frame still references.

`Context.stats()` exposes `frame_committed`, `frame_peak`,
`immortal_committed`, `immortal_peak`, `owned_committed`, and `owned_peak` for
harnesses.

---

## 5. Per-iteration loop rewind

A mark on function entry alone is not enough: a loop body that clones a string
or copies an aggregate every iteration accumulates until the function returns.
The emitter gives a loop body its own watermark when it proves that nothing
allocated during one iteration can be reachable after it:

```
while (...) {
    const lls_lm_N = ctx.enterFrame();
    defer ctx.leaveFrame(lls_lm_N);
    ... body ...
}
```

The check (in `src/compiler/codegen/emitter/stmt.zig`) is deliberately
conservative. A body is rewindable only if:

- every assignment stores a scalar or `null`, unless its target is a plain name
  that resolves to a binding declared **inside** the body (shadowing is checked
  against enclosing scopes, globals, and externs — a flat set of body
  declaration names is not enough);
- member, index, and `*p` writes only receive frame-free values (a body-local
  pointer or slice can alias storage outside the body);
- `break` / `continue` carry no frame reference;
- it declares no function or closure (those can capture iteration storage).

Calls are assumed to follow the language's "pass downward" rule: a callee
borrows its arguments and does not retain them past the call. That rule is
documented but not enforced across function bodies, so a retaining callee can
still outlive a rewind.

### Immortal allocations in the same body

The same proof covers the immortal arena. If no iteration storage can outlive
its iteration, an `&x` box or closure environment created in the body is dead
at the end of it, so a proven loop body also emits:

```
const lls_im_N = ctx.enterImmortal();
defer ctx.leaveImmortal(lls_im_N);
```

A body that declares a closure is never rewindable (the environment could be
captured), so closure environments are not reclaimed this way yet. A pointer
to iteration-local storage is not frame-free, so assigning one to an outer
binding disables the proof and no immortal watermark is emitted.

---

## 6. Loop-carried slices are owned

A binding declared outside a loop and reassigned inside it (`keep = b`) used to
disable the loop rewind entirely: `keep` would point into the rewound region,
so the next iteration's clone would overwrite it, and every iteration's
allocation stayed live until the function returned.

`src/compiler/analyze/recycle.zig` instead records the binding as **owned**
(`CompilerState.owned_decls`). The emitter then gives it a binding-owned block:

```
var lls_own_keep: ?rt.Owned = null;   // scope-exit defer frees it
defer rt.mem.freeOwned(ctx, &lls_own_keep);
...
keep = b;
// lowered as:
const lls_own_new_N = try rt.mem.cloneOwned(u8, ctx, b);
rt.mem.freeOwned(ctx, &lls_own_keep);
lls_own_keep = lls_own_new_N;
keep = lls_own_new_N.view;
```

The right-hand side is evaluated before the old block is released, so
`keep = keep[0..n]` is safe. The loop body can keep its per-iteration frame and
immortal watermarks: the clone lives outside the frame.

A binding is owned only when all of the following hold:

- its declared type is a byte slice (`[]u8`/`[]const u8`, including `string`);
- it is declared outside every loop in its function and reassigned with `=`
  inside one;
- its address is never taken and it is never captured by a closure;
- no read of it is published: stored into another binding, field, or aggregate
  literal, returned, used as a `break`/`continue` value, or passed to a call
  that may retain it. Reads consumed in place (`keep[i]`, `len(keep)`,
  `print(keep[0..])`, arguments to known non-retaining functions) do not
  publish.
- it is not the target of a compound assignment (the old value is read while
  it is written, which the owned-slot sequence cannot lower).

The analysis is conservative: a binding it skips keeps the old behaviour
(no rewind, allocations retained). Publishing must never make a binding owned,
because freeing its previous value would invalidate the alias.

### Owned arena

Freed blocks are recycled rather than returned one-by-one to the backing
allocator. `OwnedArena` carves power-of-two blocks (16 B .. 8 MiB, one size
class per power of two) out of 64 KiB chunks and keeps freed blocks in a
per-class freelist. A block larger than the largest class gets its own
allocation and is returned to the allocator on free. Memory therefore tracks
the live owned set plus whatever blocks the bins retain, not the number of
assignments; a loop that creates one owned slice per iteration stays flat.

---

## 7. Known limits

- **Immortal still grows outside proven loops.** Escaping boxes and closure
  environments are program lifetime unless a loop body can prove they die with
  the iteration. A loop that declares a closure, or publishes a pointer to
  iteration storage, is not reclaimed.
- **Publishing an owned slice disables reclamation.** `other = keep` (or a
  return, field store, retaining call) keeps today's behaviour: the binding is
  not owned, the body is not rewound, and every iteration's allocation is
  retained until the function returns. Correctness wins over reclamation; a
  liveness/ownership story could recover the case.
- **Callee retention is unenforced** (see above).
- **Owned bins retain freed blocks.** A loop that alternates owned slice sizes
  can keep one or more blocks per size class alive until the context is torn
  down; the memory is reusable but not returned to the allocator.
- **Large transient chunks churn.** A loop that allocates more than the chunk
  ceiling per iteration and rewinds will allocate/free a dedicated chunk each
  iteration, because the spare policy only retains chunks at or below the
  ceiling. Raise `max_chunk_capacity` or add a bounded retention budget if that
  pattern matters.
- **Other hard caps remain elsewhere:** `trace.MAX_FRAMES` (256) caps the
  shadow call stack. The arena change only removes the native frame/immortal
  caps.

---

## 8. Measured baseline (ReleaseFast, x86-64 Linux)

| program | peak RSS | result |
|---|---|---|
| idle (`print(1)`) | ~1.3 MB | completes |
| 20M loop, rewound body | ~1.3 MB | completes (0.35 s) |
| 1.2M loop, `keep = b` (no rewind) | ~13.6 MB | completes |
| 2M loop, `keep = b` | ~22.7 MB | completes (was OOM at 16 MiB) |
| 2.2M escaping `&x` (immortal) | ~18.4 MB | completes (was OOM at 16 MiB) |

RSS is dominated by the binary and libc for small programs; the arena itself
starts at zero and allocates its first 4 KiB chunk on first use.

---

## 9. Follow-ups

1. Add an in-repo memory benchmark that records peak committed, peak RSS, and
   ns/iteration for: a rewound loop, deep recursion, a loop creating escaping
   closures, and a non-rewindable (published) loop-carried slice.
2. Reclaim escaping closure environments: the loop proof rejects any body that
   declares a closure, even when the closure is invoked immediately and cannot
   escape.
3. Recover the published case with a liveness/ownership mechanism instead of
   disabling reclamation.
4. If callee retention becomes real, record "retains parameters" in
   `binding_facts` and make the loop guard read it.
