# Design: Runtime memory (frame + immortal arenas)

Status: implemented in `src/runtime/context.zig`. Native backend only.

Goal: pointer-stable scratch storage with a tiny default footprint, no hard
cap, and enough reclamation that long-running loops do not ratchet the resident
set. No tracing GC and no moving collector: emitted code may keep raw
`*T` / `[]T` values across calls, so storage handed out by the runtime never
moves.

---

## 1. TL;DR

1. **Two arenas.** `frame` is per-call scratch rewound by `leaveFrame`;
   `immortal` holds program-lifetime values (escaping `&x` boxes and escaping
   closure environments) and is never rewound.
2. **Chunks, not one buffer.** Each arena is a list of independently allocated
   chunks. Growing appends a chunk; earlier chunks never move, so pointers stay
   valid.
3. **Tiny start, no total cap.** Nothing is allocated at `Context.init`.
   The first allocation creates a 4 KiB chunk; chunks grow geometrically up to
   `DEFAULT_MAX_CHUNK_CAPACITY` (64 KiB). A request larger than that gets a
   dedicated chunk of its own size. Only the backing allocator / OS can stop it.
4. **Watermarks are positional.** A mark is `(chunk index, offset)`.
   `leaveFrame` rewinds the marked chunk to `offset` and releases every chunk
   above it. The common case is a single store.
5. **One spare chunk.** A released chunk at or below the chunk ceiling is kept
   for the next iteration instead of returning to the system allocator. An
   empty-watermark release keeps one small base chunk, so a loop that is the
   first allocator in its function does not `malloc`/`free` per iteration; a
   one-off chunk larger than the ceiling is released instead.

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
`immortal_committed`, and `immortal_peak` for harnesses.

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

---

## 6. Known limits

- **Immortal never shrinks.** Escaping boxes and escaping closure environments
  are appended forever. A loop creating one per iteration grows without bound.
  This is the next real reclamation problem; chunking removes the cliff but not
  the leak.
- **Non-rewindable loops still grow.** When iteration storage is stored in an
  outer binding (`keep = b`), the guard refuses to rewind and every iteration's
  allocation is retained until the function returns, even though only the last
  value is live. Fixing that needs liveness/ownership, not a wider guard.
- **Callee retention is unenforced** (see above).
- **Large transient chunks churn.** A loop that allocates more than the chunk
  ceiling per iteration and rewinds will allocate/free a dedicated chunk each
  iteration, because the spare policy only retains chunks at or below the
  ceiling. Raise `max_chunk_capacity` or add a bounded retention budget if that
  pattern matters.
- **Other hard caps remain elsewhere:** `trace.MAX_FRAMES` (256) caps the
  shadow call stack, and the VM has its own `--max-memory`. The arena change
  only removes the native frame/immortal caps.

---

## 7. Measured baseline (ReleaseFast, x86-64 Linux)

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

## 8. Follow-ups

1. Add an in-repo memory benchmark that records peak committed, peak RSS, and
   ns/iteration for: a rewound loop, deep recursion, a loop creating escaping
   closures, and a non-rewindable `keep = last` loop.
2. Decide the immortal policy (live-set only vs. scope/generation reclamation).
3. Consider an explicit ownership/escape mechanism for the `keep = last` shape.
4. If callee retention becomes real, record "retains parameters" in
   `binding_facts` and make the loop guard read it.
