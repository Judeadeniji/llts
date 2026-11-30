# Design: `**T` out-pointers

Status: implemented on the native backend. Companion to `std/syscall/TODO.md`
blocker 4.

Rollout: steps 1, 3, 4, and 5 landed. Step 2 (VM indirect bindings) was
dropped: the bytecode backend is no longer maintained, so `**T` targets the
native emitter only. `*` / `**` dereference expressions and assignment through
`*p` / `**pp` were added alongside the type rules, and `@sizeOf` / `@alignOf`
now parse full type expressions (`@sizeOf(**T) == 8`).

One rule from section 3 differs in practice: `&scalar` is accepted (std hands
C `&buf[0]` for `read`/`getcwd`/`mkstemp`), while `@addrOf` stays
aggregate-only. The scalar row below is kept as the original proposal, not as
the shipped behavior.

Scope: making `&place` legal when `place` holds a pointer, so LLTS can form and
pass the `T **` arguments C APIs expect. Covers the type model, storage for
address-taken pointer bindings, optional-pointer rules, and escape analysis.

Non-goals: pointer arithmetic, pointer casts, a general dereference-assignment
operator, and `void *` erasure. Those stay in blocker 6.

Since blocker 6 was closed without pointer arithmetic, the pointer-shaped
results that used to be out of reach go through the slice bridge instead:
`@sliceOf(ptr, count)` borrows C memory as a slice, `@bytesOf` / `@fromBytes`
turn bytes into typed slices, and `&slice[i]` recovers a `*T`. That is how
`scandir` returns its `struct dirent **` array, `inotify` / `fanotify` walk
variable-length records, and `getlogin` / `ttyname` / `ctermid` hand back
borrowed libc strings. See `docs/intrinsics.md`.

---

## 1. Why

Three groups of C entry points are currently unreachable or hand-rolled because
LLTS cannot produce a pointer to a pointer:

| Shape | Examples |
|---|---|
| allocate through an out-pointer | `posix_memalign(void **memptr, ...)` |
| return a result through an out-pointer | `getaddrinfo(..., struct addrinfo **res)`, `getnameinfo` |
| return a record through caller storage | `getpwnam_r(..., struct passwd **result)`, `getgrnam_r`, `timer_create(timer_t *)` |

`exec*` needs the same capability one level down: `argv` is an array whose
elements are pointers, so handing it to C means taking the address of an
element whose type is `?c_str`. HEAD deleted `execve` from
`std/syscall/process.lls` for exactly this reason.

The parser already accepts `**T` (`994ee38`) and `std/syscall/c.lls` already
declares `*?*u8` and `*?*AddrInfo`-style parameters, so the missing piece is
the address-of rule plus the storage model behind it.

---

## 2. Type model

`**T` is not a new runtime representation. `*T` lowers to a native `*T`
(`src/compiler/codegen/emitter/root.zig`, `valTypeFromIR`, `.ptr`), so `**T`
lowers to `**T` by the same recursion. Size and alignment are one machine word
either way; `@sizeOf(**T) == 8`, `@alignOf(**T) == 8`, and the
null-pointer optimization still applies to any optional wrapper.

Pointers and optionals compose freely in the type expression:

| Type | Meaning | C equivalent |
|---|---|---|
| `*T` | non-null pointer to `T` | `T *` |
| `?*T` | nullable pointer to `T` (one optional level) | `T *` that may be NULL |
| `**T` | non-null pointer to a slot that holds a `*T` | `T **`, never NULL |
| `*?*T` | non-null pointer to a slot that holds a `?*T` | `T **` whose `*out` may be NULL |
| `?**T` | nullable `**T` | `T **` parameter that may be NULL |

The distinction that matters for wrappers is `**T` vs `*?*T`:

- `**T` is right when C always writes a valid pointer on success.
- `*?*T` is right when C may leave `*out` NULL (`getaddrinfo` on failure,
  `posix_memalign`'s unspecified slot) and when the wrapper wants to
  initialize the slot to `null` before the call.

There are **no implicit conversions** between these. `&p` where `p: *T` has
type `**T`; if a signature wants `*?*T`, the local must be declared `?*T`.
This keeps the type system honest and makes the null check explicit.

`displayType` already prints these forms (`*` prefix, `?` prefix), so
diagnostics need no special casing.

---

## 3. Address-of rules

Rule: `&place` is legal when `place` is a mutable place whose type is an
addressable aggregate **or a pointer** (`*X`, or `?*X`). The result is
`*<type of place>`.

| Place type | `&place` type | Status |
|---|---|---|
| `@struct`, `[N]T`, `[]T`, tuple, shape | `*T` | allowed (today) |
| `*T` | `**T` | **new** |
| `?*T` | `*?*T` | **new** |
| `?@struct` / `?[N]T` | — | rejected (unchanged) |
| `i64`, `f64`, `bool` | — | rejected (unchanged) |
| `@const` binding, of any type | — | rejected (unchanged) |
| non-place (`&f()`, `&(a ?? b)`) | — | rejected (unchanged) |

Notes:

- The optional rule applies to **optional pointers only**. `?Point` is an
  inline optional aggregate; a pointer to it would let LLTS write `null`
  through a slot whose typed meaning is "maybe a Point", which no C API needs
  and which muddies narrowing. `?*T` is different: the pointed-to value is a
  machine word that C is expected to overwrite.
- Nesting is structural and falls out of the rule: a binding of type `**T`
  can be addressed to give `***T`. Nothing special is needed, and nothing
  beyond two levels is expected in the library.
- `@const` rejection is essential for out-pointers: C writes through the
  pointer, so an immutable binding can never be the target.
- `anyConstPlaceRoot` also covers `&obj.field` where `obj` is const; unchanged.
- The existing place test (`.primary`, `.member`, `.index`) already covers
  `&argv[i]`, which is the `exec*` case.

`inferUnaryExpr` (`src/compiler/typecheck/root.zig`) changes from
"reject `t == .ptr`, reject any optional" to:

```
if t == .ptr                              -> ta.ptrType(t)
if t == .optional and payload is .ptr     -> ta.ptrType(t)
if t == .optional                         -> error (unchanged)
```

`ir.isAddressableAggregate` gains pointer payloads (and optional-pointer
payloads) so the shared helper agrees with the unary rule. The intrinsic
`@addrOf` keeps its own stricter contract: it returns an `i64` address of an
aggregate, and is not the way to build a `**T`.

---

## 4. Storage model

### 4.1 The invariant

A `**T` must point at a slot that (a) is writable and (b) outlives every use
of the pointer. The slot must be the *same storage* the binding reads from,
not a copy: after C writes `*out = new_ptr`, reading the binding must observe
`new_ptr`. That rules out "box on address-of, copy back later".

The implementation is therefore: **an address-taken binding becomes
indirect**. The binding's name resolves to the contents of a cell, and the
cell is what `&name` yields.

This mirrors what the native emitter already does for escaping aggregates: it
boxes the value in immortal storage and rewrites the binding's `zig_name` to
`lls_box_x.*` (`src/compiler/codegen/emitter/stmt.zig`,
`emitLocalDeclaration`). For a pointer binding the same rewrite produces a
`* *T` cell, and `&name` yields the cell address:

```zig
const lls_cell_p = try ctx.allocImmortal(@sizeOf(*T), @alignOf(*T));
const lls_box_p: **T = @ptrCast(@alignCast(lls_cell_p.ptr));
lls_box_p.* = init;
// binding name -> lls_box_p.*   (type *T)
// &p          -> @constCast(&lls_box_p.*)  (type **T)
```

### 4.2 Two storage classes

| Fact | Storage | Lifetime | `&x` result |
|---|---|---|---|
| addressed, non-escaping | stack slot (`var` local) / frame cell | enclosing call | address of slot |
| addressed, escaping | immortal box | process | address of box |
| not addressed | ordinary slot | enclosing call | n/a |

"Addressed" and "escaping" are separate facts, and that separation is the
main analysis change (section 5). Non-escaping matters because it keeps the
common out-param call off the immortal heap; an out-param call in a loop must
not leak one cell per iteration.

### 4.3 Native backend

- Addressed, non-escaping: emit the local as `var` even if it is never
  reassigned. Today `needs_var` only looks at reassignment, and the
  address-of path uses `@constCast(&local)`; with `var` the cast becomes
  unnecessary and writes through the pointer are well-defined.
- Addressed, escaping: the existing box path, unchanged, extended to pointer
  `vt`s. No new emitter logic beyond allowing `.pointer` value types here.
- Parameters: `&param` needs a writable copy. Emit `var lls_p = param;` in the
  prologue when the parameter is addressed, or reuse the box path when it is
  also escaping. Writes through the cell affect the local copy only; LLTS
  parameters stay by-value, so there is no write-back to the caller.
- Globals are already `var` and live forever; `&global` needs no change.

### 4.4 VM backend

The VM's `&` is currently a no-op (`compileUnary` in
`src/compiler/expr/binary.zig`: "`&` is type-level only for aggregate
handles"), because aggregate values already *are* handles to their storage.
A pointer value is a `.ptr` slot handle, so address-of cannot be identity: it
must name the slot that holds the pointer.

Design:

- Add an indirect-binding form: the local's slot holds the cell handle, and
  the binding is flagged indirect.
- At declaration, if the binding is addressed, allocate a cell (frame cell
  when non-escaping, immortal when escaping), store the initial pointer
  there, and bind the name to the cell. An addressed aggregate keeps today's
  behavior (the value itself is allocated immortal when escaping), so only
  pointer binds take the new path.
- Reads of an indirect binding load through the cell; assignment stores
  through it. Two opcodes are enough: `OP_LOAD_INDIRECT` and
  `OP_STORE_INDIRECT` (names may change; `OP_GET_LOCAL` plus a load could also
  be fused later).
- `&name` on an indirect binding pushes the cell handle without a load. For
  non-indirect aggregate bindings it stays identity.
- `OP_ADDR_OF` is untouched: it implements the `@addrOf` intrinsic (an `i64`
  byte address for aggregates), not `&`.

The distinction between "handle" and "address" does not leak into the
language; it is a VM lowering detail.

---

## 5. Escape analysis

### 5.1 Two facts, not one

`CompilerState` currently has:

- `addr_taken_decls` / `addr_taken_params`: set only when an address
  *escapes* (stored into a field, global, or returned; or passed to a callee
  that retains it). Consumers treat this as "needs immortal storage".
- `escaping_params`: parameters whose pointer value is handed on by the
  callee.

Storage selection now needs "was this binding addressed at all", independent
of escape. Add:

- `addressed_decls: AutoHashMap(*const ast.Node, void)` — every local that is
  the root of an `&` expression, anywhere in the function.
- `addressed_params: AutoHashMap(*const ast.Param, void)` — same for
  parameters.

Both are recorded in `binding_facts.zig`:

- In `walkExpr`, the `.unary` `&` arm records the place root in the
  `addressed_*` map in addition to walking it. Today it deliberately does
  *not* mark `addr_taken` there ("merely taking an address does not escape"),
  which stays true.
- `markAddrTaken` (called from `noteEscape`) keeps marking only the escaping
  maps.
- Closure synchronization in `analyze()` keeps promoting captured,
  addressed bindings exactly as it does now.

This is a compiler fact, consumed by both backends; the emitter must not
re-derive it from the AST (AGENTS.md, "Compiler Authority").

### 5.2 Escape rules for pointer cells

The pointer cell inherits the escape status of the binding:

- `&p` used only to read, compare, or pass to a callee that does not retain
  it → frame cell. The cell dies with the frame, and no pointer to it
  survives, so this is safe.
- `&p` stored into a field/global, returned, or passed to an extern (argued
  below) → immortal cell.

`argEscapes` already treats externs, builtins, variadics, and unknown
callees as retaining their arguments. That is the sound default and it keeps
`posix_memalign(&p, ...)` correct. It also means each such call promotes `p`
to an immortal cell, which is a per-declaration cost, not per-call: the box
is created when the declaration executes, so a loop body still allocates one
cell per iteration.

Two follow-ups keep that cost bounded; neither is required for correctness:

1. A `borrowed` / `does-not-retain` marker on extern declarations, applied to
   pure out-param entry points, lets those cells stay on the frame.
2. A per-function cell pool for cells whose declaration runs in a loop.

### 5.3 Transitive escape

`$p = &v; g.slot = p;` must promote **both** `p` and `v`. `noteEscape` on the
stored expression currently handles `&v` directly and marks a pointer-valued
parameter, but a local binding that merely *holds* the pointer is not
followed to its own pointee. The `**T` work should close that: when a
pointer-typed binding is recorded as escaping, its own address-taken roots
(recorded at its declaration) are promoted too. This is a fixpoint over the
existing `addr_taken_decls` sets, and `analyze()` already iterates to a
fixpoint.

This matters more once `**T` exists, because a cell can be the only thing
keeping a pointer alive and the chain is one hop longer.

### 5.4 What the type system does not track

`**T` carries no lifetime. A function may accept `out: *?*T`, store it in a
global, and return; the caller's escape analysis cannot see into an extern,
which is why externs are treated as retaining. Any future "borrowed pointer"
refinement must be an explicit declaration fact, never inferred from the callee
body across module boundaries.

---

## 6. Reading results back

LLTS has no `p.*` expression and this design does not add one. Wrappers do
not need it: they pass `&local` and then read `local`, which is the same
storage C wrote through.

```llts
# std/syscall/memory.lls
pub @func aligned_alloc(alignment: usize, size: usize): ?*u8 | core.SyscallError {
    $p: ?*u8 = null;
    @if (c.posix_memalign(&p, alignment, size) != 0) {
        return core.last_error();
    }
    return p;
}
```

A helper that *receives* `*?*T` cannot write through it, because no
assignment form targets the pointee. That is acceptable: the library's job is
to hand C a slot and read it afterwards. If a future API needs
write-through, add an explicit `@store(ptr, value)` intrinsic rather than
overloading assignment.

`exec*` uses the element form instead of a local:

```llts
$argv: [3]?c_str = [@as(?c_str, "ls"), @as(?c_str, "-l"), null];
@if (c.execvp("ls", &argv[0]) < 0) { return core.last_error(); }
```

The last element must be a null terminator, and `&argv[0]` is `*?c_str`, which
is the ABI of `char *const argv[]`.

---

## 7. Diagnostics

| Case | Message |
|---|---|
| `&p` where `p: ?Point` | existing "Cannot take the address of an optional; use a non-optional aggregate" |
| `&x` where `x: i64` | existing scalar rejection |
| `&CONST_PTR` | existing "Cannot take the address of constant" |
| `&f()` | existing "Address-of requires a place expression" |
| `**T` where a `*T` is expected | normal type mismatch, with the two displays spelled out |

No new diagnostic text is needed for the accepted cases; the type display
already distinguishes `**T`, `*?*T`, and `?*T`.

---

## 8. Standard-library impact

Unblocked by this design alone:

- `posix_memalign` (`memory.lls`) and the raw allocator path in `std/mem`.
- `execv`, `execvp`, `execve`, `execvpe`, `execveat`, `fexecve` (blocker 4
  plus the optional-pointer element rule).
- `posix_spawn` / `posix_spawnp`, once `argv` is expressible.
- `getpwnam_r`, `getpwuid_r`, `getgrnam_r`, `getgrgid_r` — the `struct
  passwd **` / `struct group **` out-parameter.
- `timer_create` and any other `T **` allocation hook.

Still blocked on blocker 6 (pointer arithmetic/casts): `getaddrinfo` and
`getnameinfo` need `*?*AddrInfo` from this design *plus* `addrinfo` list
walking; `inotify`, `fanotify`, `scandir`, `msgrcv`, `shmat`, and the xattr
name lists are unaffected by this work.

Documentation that must change when this lands (all currently state that
`**T` is forbidden):

- `docs/pointers-and-memory.md` §1 and §3.2.
- `docs/memory-and-safety.md`.
- `docs/types/compound-types.md`.
- `std/syscall/TODO.md` blocker 4.

---

## 9. Testing

Typecheck fixtures:

- `&p` where `p: *T` is `**T`; `&p` where `p: ?*T` is `*?*T`.
- `&maybe` where `maybe: ?Point` still fails; `&scalar` still fails;
  `&CONST_PTR` still fails.
- `@sizeOf(**T) == @sizeOf(*?*T) == 8`.

Native execution:

- `posix_memalign` wrapper allocates, writes, and frees through the result.
- `execvp` with a null-terminated `[N]?c_str` in a forked child.
- A local function that accepts `*?*T` and stores it in a global forces the
  caller's cell to be immortal (assert the emitted box, or assert behaviour
  after the caller returns).

VM:

- `&p` followed by a read of `p` sees a value written through the cell by a
  callee (use a native builtin shim if needed; no C required).
- A pointer local addressed in a loop keeps one cell per iteration and
  remains correct after the loop.

Compile-fail fixtures go in `tests/compile_fails/`, native execution tests in
`tests/native.zig`.

---

## 10. Rollout

1. Typecheck and analysis only: relax `&`, add `addressed_decls` /
   `addressed_params`, extend `isAddressableAggregate`, emit `var` for
   addressed non-escaping locals. No new capability yet; all existing tests
   should be unaffected.
2. VM indirect bindings and the load/store opcodes. Add the VM tests.
3. Re-add `execve` in `process.lls` and `posix_memalign` in `memory.lls`;
   add native tests.
4. `getpwnam_r` family and `timer_create`.
5. Update the three language docs and the syscall roadmap; drop blocker 4.

Each step is independently shippable. Steps 1 and 2 carry the risk; 3-5 are
mechanical once the address-of rule and the two backends agree.

---

## 11. Open questions

- **Extern retention attribute.** Without one, every out-param call creates an
  immortal cell. Wrappers currently pass a caller-owned `&place`, so no cell
  outlives the call in `std/syscall`; the question only matters once a library
  allocates a cell internally. No `@noretain` marker yet.
- **Deref assignment.** Implemented: `*p = v` and `**pp = v` are assignment
  targets in the native emitter, so callers can write through `*?*T` without an
  explicit `@store`. `@store` is not needed.
- **`*?*T` vs `**T` coercion.** Should a `**T` be assignable where `*?*T` is
  expected (covariance in the pointee's optionality)? Currently no; wrappers
  choose one spelling. Keeping it strict avoids a coercion rule with no
  near-term user.
