# Design: Allocators over `mmap`

Status: implemented. Covers `std/mem`, `std/mem/alloc`, `std/mem/pages`,
`std/mem/bump`, `std/mem/arena`, and `std/mem/heap`. Native backend only, like
the rest of the standard library.

Goal: one allocator interface that every allocator implements, one page
primitive that every allocator can be composed on, and enough of a memory model
to build growable containers without the compiler knowing anything about
allocation. The first container is `std/list` (`List(T)`), which grows through
`allocate_slice` / `reallocate`.

---

## 1. TL;DR

1. **Allocators deal in `[]u8`, not `*T`.** LLTS has no pointer arithmetic and
   no raw typed construction for ordinary records, so bytes plus an alignment
   request are the only honest common currency. Typed code views them back with
   `@fromBytes` / `@sliceOf`.
2. **The interface is a shape, not a trait or a generic.** `Allocator` holds an
   opaque `*u8` context and three top-level function pointers. No monomorphized
   allocator types, no wrapper struct per implementation.
3. **The primitive is page-granular `mmap`.** `std/mem/pages` maps and unmaps
   whole pages and nothing else. Sub-page policy (bump pointers, free lists,
   size classes) belongs to the allocators above it. Alignments above the page
   size over-map and trim.
4. **Three composers.** A **bump** allocator carves a caller-owned buffer
   (LIFO free of the latest block, in-place resize, checkpoints). An **arena**
   asks a backing `Allocator` for chunks and carves each chunk with a bump
   (bulk `reset`/`deinit`, checkpoints that free newer chunks). A **heap**
   keeps segregated free lists for independent frees, with a large path for
   anything above the biggest size class.
5. **Nothing is fixed size.** `reallocate` grows a block by moving it when the
   allocator cannot extend in place; an arena doubles chunk sizes up to a cap;
   a heap refills a class one page at a time. `chunk_size` is a growth step, not
   a capacity.

---

## 2. Language constraints that shaped this design

| Constraint | Consequence |
|---|---|
| No pointer arithmetic; `&place` and `@sliceOf` are the only ways to reach storage | Allocators return slices; addresses are recovered with `@addrOf` and rebuilt with `@ptrFromInt` |
| Frame-local aggregates + escape analysis | An allocator value is borrowed downward like any other pointer-carrying value; the object it points at must outlive it |
| `s.len` is `i64` | `std/mem/alloc.length` converts to the `usize` the API speaks; internal arithmetic stays explicit |
| Generic functions cannot be re-exported as bindings | The facade exports types/constants; generic helpers stay module-qualified (`mem.alloc.allocate_slice(a, i64, 8)`) |
| No structural vtable conversion in the native backend | The interface is one named shape (`Allocator`) reused verbatim by every implementation |
| Zig rejects unused function parameters and `_ = param;` | Fixed in the emitter: unread parameters now emit `_ = &param;` |

---

## 3. The unified interface (`std/mem/alloc`)

```llts
@type Allocator = {
    ctx: *u8;
    alloc: @func(*u8, usize, usize): ?[]u8;
    free: @func(*u8, []u8): bool;
    resize: @func(*u8, []u8, usize, usize): ?[]u8;
};
```

Contract for implementors:

* `alloc(ctx, size, align)` returns at least `size` bytes starting on an
  `align`-byte boundary, or `null`. `align` is a power of two. The returned
  slice length is the block's **usable** size: an allocator may round up (the
  page allocator does), never down.
* `free(ctx, block)` takes the exact slice `alloc` returned — not a sub-slice —
  and reports whether memory was released immediately. A bump allocator
  legitimately returns `false` for everything but its top block.
* `resize(ctx, block, new_size, align)` grows or shrinks a block, preserving
  its contents. It may **move** the block — the page allocator grows with
  `mremap(MREMAP_MAYMOVE)` — so a returned slice is authoritative and the
  original must not be used again. `null` means "cannot, block unchanged and
  still valid". The returned slice may be longer than `new_size` and is never
  shorter.
* A zero size is never allocated; `alloc` returns `null`.

`free` returning `bool` instead of `void` matters twice over: a void call
through a function-typed field is a native-backend codegen error, and the
answer (released now vs. reclaimed later) is genuinely useful for arenas.

The module also carries the pieces every consumer needs:

* `length`, `base_addr`, `align_up`, `is_aligned`
* `alloc` / `allocate`, `alloc_aligned`, `alloc_zeroed` — public wrappers take
  the allocator first and return `[]u8 | AllocError` (never null)
* `alloc_slice(a, T, count)` / `free_slice(a, T, items)` — typed views
* `create(a, T)` / `destroy(a, T, ptr)` — one zeroed `T`
* `try_resize`, `realloc` / `reallocate` — in-place first, copy-and-release fallback

`reallocate` copies the shorter of the old and new lengths and releases the old
block only after the copy succeeds. Failure leaves the original block untouched,
so an out-of-memory growth is recoverable.

### Why an opaque context pointer

The vtable functions must be top-level functions with one machine signature, so
each implementation recovers its own state:

```llts
pub @func ctx_ref(T: type, ctx: *u8): *T {
    return @ptrFromInt(*T, @addrOf(ctx));
}
```

This is the only pointer <-> integer round trip in the allocator layer. It is
sound because the context always points at a live allocator value the caller
created; it is not a general-purpose cast.

---

## 4. The primitive (`std/mem/pages`)

```llts
pub @struct Mapping { pub bytes: []u8; }

pub @func map(bytes: usize): Mapping | SyscallError   // page-rounded, zeroed
pub @func map_bytes(bytes: usize): ?[]u8                // same, error collapsed
pub @func unmap(block: []u8): void | SyscallError
pub @func discard(block: []u8): void | SyscallError    // madvise(DONTNEED)
pub @func page_size(): usize
pub @func pages_for(bytes: usize): usize
```

Notes:

* `map` is `MAP_PRIVATE | MAP_ANONYMOUS`, `PROT_READ | PROT_WRITE`. Memory is
  zero-filled by the kernel on first touch.
* `Mapping` is a struct because a slice payload does not parse as the success
  arm of an error union (`[]u8 | E` used to bind `|` into the element type — the
  parser now treats `|` as the outermost operator, see §8). Keeping the payload
  named also gives the error union a name in diagnostics.
* The returned slice length is the **page-rounded** length, so `unmap` and
  `discard` take the slice back unchanged. Do not slice it before freeing.
* `discard` returns pages to the kernel while keeping the address range mapped;
  the next touch reads zeroes and costs no new mapping. That is the hook a
  freed-block cache or an arena reset wants.
* `mmap` guarantees page alignment, so any `align <= page_size` is free.
  Larger power-of-two alignments use `map_aligned`: over-map by `align` bytes,
  then `munmap` the head and tail so the kept range starts on the boundary and
  remains a whole number of pages for `unmap`.

### Reference implementation: `PageAllocator`

```llts
$os = mem.pages.allocator();
$block = mem.alloc.allocate(os, 100);   // one mapping, page-rounded
```

`allocator()` is one process-wide `PageAllocator`. `init()` still builds a
caller-owned instance when something must point at that exact value; the
vtable thunks do not read `ctx`.

It is correct, predictable and wasteful: one mapping per request. Its job is to
be the thing other allocators ask for backing, and to be the simplest possible
demonstration that the interface is complete. Shrinking unmaps the tail pages;
growing goes through `mremap(MREMAP_MAYMOVE)`, so the kernel either extends the
range where it sits or relocates it to a large enough hole — contents intact,
old address gone. Only when the kernel refuses (`null`) does `reallocate` fall
back to allocate-copy-release.

---

## 5. Composition (`std/mem/bump`, `std/mem/arena`)

`std/mem/bump` is a bump allocator over a caller-owned `[]u8`. It does not grow
and it does not free the buffer. Each allocation stores a 16-byte header (two
`usize`s on 64-bit: previous cursor and block size) immediately before the
returned bytes, so `free` and `resize` succeed only for that exact latest
slice. A stack of frees restores alignment padding. A front-trimmed slice
(`block[k..]`) is rejected unless the bytes it would read as a header happen
to look like one; otherwise the cursor is left alone. `mark` / `rewind`
checkpoint the cursor. `retarget` points the same cursor at a relocated copy
of the buffer (what the arena uses when a chunk moves). Offsets survive the
move; a live block stays aligned only when the new base is congruent to the
old one modulo that block's alignment, which the arena keeps by aligning every
chunk the same way. A base or capacity at or above `2^63` leaves the bump
untouched. A capacity that no longer covers the cursor stores the new bounds
and rewinds the cursor to 0 — every live block in that chunk is then invalid.

The arena takes **any** `Allocator` as its backing store — the page primitive
by default, but a test allocator, a bounded buffer, or another arena all work —
and carves each chunk with a bump:

```
[ Chunk header | Head | user | Head | user | ... ]
base            payload
```

* The chunk header (link, backing-block length, bump cursor) lives inside the
  backing block, so a chunk costs one allocation and `deinit` can hand back the
  exact slice it received. The per-block `Head` lives in the payload.
* `allocate` carves the current chunk's bump; when the block does not fit it
  maps a new chunk of `max(next_chunk_size, header + bump.reserve(size, align))`
  and pushes it on the list. `next_chunk_size` starts at `chunk_size` and
  doubles after each fresh chunk, capped at `MAX_CHUNK_SIZE` (4 MiB).
* `free` rewinds the bump **only** for the latest block, header included.
  When that rewind frees a whole page of tail, the head chunk is shrunk through
  the backing allocator.
* `resize` extends or shrinks the top block in place while it fits the chunk.
  Shrinks also trim unused whole pages from the head chunk. When the chunk
  itself is full, it asks the backing allocator to grow the whole chunk block;
  because the header and every live block live inside that block, a relocated
  mapping carries them all along and only the chunk link needs re-pointing.
* `reset` rewinds every chunk's bump, `discard`s page-aligned payload tails back
  to the kernel, and restores `next_chunk_size` to `chunk_size`. `deinit` unmaps
  everything. `mark` / `rewind` drop chunks allocated after the mark and rewind
  the marked chunk's bump. The arena is reusable after any of these.

Composing a new allocator follows the same shape:

1. Hold a backing `Allocator` (or call the page primitive directly).
2. Keep all bookkeeping inside the blocks you were given.
3. Recover state with `alloc.ctx_ref(YourType, ctx)` in the thunks.
4. Put the real logic in top-level functions; the thunks call those, not
   methods (a thunk reached only through a vtable cannot mark a method
   reachable — §8).

---

## 6. General-purpose freelist (`std/mem/heap`)

```llts
$hp = mem.heap.init();
$a = hp.allocator();
$block = mem.alloc.allocate(a, 24);   # size class 32
_ = mem.alloc.release(a, block.?);    # returns to that class's freelist
```

`init()` uses the shared page allocator. `init(backing)` and `init_pages` keep
an explicit backing store.

* **Small path.** Eight size classes: `16 << i` for `i` in `0..8` (16…2048).
  An empty class maps one backing page, plants a `PageRec` at the base, and
  pushes every aligned slot onto that class's freelist. `alloc` pops; `free`
  pushes. The returned slice length is the class size (never shorter than
  requested). `resize` succeeds in place only when the existing class still
  fits; crossing a class boundary is `reallocate`'s job.
* **Large path.** Requests above `MAX_SMALL` (or whose alignment demands it)
  go to the backing allocator. A `LargeHead{base, total_len}` sits immediately
  before the user region so `free` / `resize` recover the exact mapping.
* **`deinit`.** Unmaps every freelist page. Large mappings are released on
  `free`; a live large block at `deinit` is a caller leak.

Use the heap when frees are independent. Prefer an arena when lifetimes are
bulk-scoped — it is cheaper and does not fragment.

---

## 7. Getting a growable allocation

Nothing in this design has a fixed capacity. Three patterns, in increasing
order of policy:

```llts
# 1. Ask the OS for exactly what you need, then grow by moving.
$os = mem.pages.allocator();
$block = mem.alloc.allocate(os, 64)?;
$bigger = mem.alloc.reallocate(os, block, 4096)?;

# 2. Typed elements: allocate_slice + reallocate (allocator first).
$items = mem.alloc.allocate_slice(arena_alloc, i64, 8)?;
$more = mem.alloc.reallocate(arena_alloc, @bytesOf(items), 64)?;

# 3. Many short-lived values: one arena. `init()` uses the shared page
#    allocator and `DEFAULT_CHUNK_SIZE`. Pass a chunk size when you need one:
#    `mem.arena.init(os, 4096)`.
$arn = mem.arena.init();
```

`reallocate` is the growth primitive: it first asks the allocator to resize
without copying — `PageAllocator` shrinks by unmapping tail pages and grows
through `mremap`, the arena extends its top block and grows the newest chunk's
mapping — and only allocates a new block, copies, and releases the old one when
that fails.

---

## 8. Roadmap

* [x] **Bump allocator** — `std/mem/bump`. Arenas carve each chunk with one.
* [x] **Free list / size classes** — `std/mem/heap`.
* [x] **Shrink-in-place for the arena** — head-chunk trim via backing `resize`.
* [x] **Arena chunk doubling** — up to `MAX_CHUNK_SIZE`, with payload `discard` on `reset`.
* [x] **Alignment above the page size** — `map_aligned` over-maps and trims.
* **Guard pages / redzones** (`PROT_NONE` neighbours) for debug builds.
* **Allocation statistics**: bytes mapped, bytes live, peak — useful for tests
  and for the concurrency work in `docs/design/csp-concurrency.md`.
* **Thread safety**: per-thread arenas first (no locks), then a locked shared
  page allocator. The interface does not change.
* **Typed allocation helpers**: `Box(T)`-style handles once the language has a
  way to construct typed memory without `@fromBytes`.
* **Huge pages**: `MAP_HUGETLB` / `MADV_HUGEPAGE` behind an explicit opt-in.
* **Heap page reclaim**: unmap a freelist page once every slot is free again.

---

## 9. Compiler fixes this work required

Building the allocators surfaced three real bugs. All were fixed in the
compiler, not worked around in the standard library:

1. **`[]T | Error` parsed as a slice of a union** (`src/parser/types.zig`).
   The element type of `[]T` and `[N]T` was parsed with the full type parser,
   so `|` bound inside the brackets and fallible slice-returning functions were
   impossible to spell. Elements now parse at intersection precedence, matching
   the documented rule that `|` is the outermost type operator.
2. **Unread parameters broke native codegen** (`emitter/unit.zig`). The emitter
   silenced unused parameters with `_ = param;`, which Zig rejects ("pointless
   discard of function parameter"), while Zig also rejects a genuinely unused
   parameter. It now emits `_ = &param;`, which Zig accepts for every type.
3. **Method calls from vtable-reached functions were dropped**
   (`compiler/reachability.zig`). When a plain function named a local `self` and
   called a method on it, reachability assumed the function was a method,
   derived a "type" from the module path, found no such struct, and silently
   dropped the edge — later failing with an internal "not marked reachable"
   error. The fallback now ignores module-key prefixes.

---

## 10. Settled questions

1. **Alignment above the page size** — over-map and trim via `map_aligned`.
   The kept range is the only `Mapping` the caller sees.
2. **`free` semantics for sub-slices** — callers must pass the exact slice
   `alloc` returned. The heap rejects non-class lengths; the arena treats a
   non-top block as a no-op (`false`).
3. **Growing in place vs. moving** — `resize` **may move**. `PageAllocator`
   grows with `mremap(MREMAP_MAYMOVE)`; a returned slice is authoritative and
   the original must not be used again. `null` means the original is still
   valid. `reallocate` is the copy-based fallback when `resize` declines.
4. **Typed allocation** — `allocate_slice` stays the array helper; single
   heap objects with trailing metadata wait on a future `Box(T)`-style API.
5. **Error reporting** — failures stay `null` until a vtable can carry a
   typed error payload.
