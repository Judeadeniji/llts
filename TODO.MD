# LLTS Project Status & Roadmap

Zig implementation. The TypeScript prototype/reference is [`llts-js`](../llts-js).

## 🚧 Blocking: Compiler Semantic Identity

Semantic decisions must follow **declarations**, not mangled names. Today
sendability, spawn effects, nominal type identity, and call targets are inferred
from strings (`"concurrency.lls::Chan("`, `symbol == "spawn"`,
`source_name` substrings, suffix-based name resolution) — so renames, aliases,
re-exports, vendoring, and same-named modules silently change what programs
mean. This blocks further language work and is tracked in
[`docs/design/declaration-identity.md`](docs/design/declaration-identity.md).

Binding alongside identity: **`std` is optional.** The language must compile and
run without the shipped libraries, and a third-party async package must provide
tasks/channels with the same capabilities as `std` (`@spawn` currently fails
without importing `std/concurrency`; shipped libraries outrank declared deps).
Capability/effect semantics must therefore be language-level **types and
primitives**, never a registry of `std` declarations.

- [ ] **A** — `DeclId`/`DeclTable` substrate (identity currency, no behavior change)
- [ ] **B** — `ir.Type` nominal payloads are `DeclId`; `typeEquals` by ID
- [ ] **C** — generic instances keyed by `(template DeclId, canonical args)`
- [ ] **D** — scope-based name resolution; delete suffix heuristics
- [ ] **E** — interim capability bootstrap (single, marked `TODO(J)`); no growth
- [ ] **F** — `@spawn` intrinsic lowers directly; no std import required
- [ ] **G** — per-node fact memoization (no re-inference, no duplicate closures)
- [ ] **H** — provenance/ownership types; remove string literal/`@const` stopgap
- [ ] **I** — identity lint + vendored-std regression test
- [ ] **J** — std-optional parity: escaping task type, `sendable` constraint,
      shared-handle type, import precedence, runtime split, package-native code

## ✅ Current Capabilities

### Lexer (Scanner)

- [x] Basic Tokens: Identifiers, Numbers (int, float, hex, binary, octal), Strings, Booleans.
- [x] Registers: `$a`, `$t0`, etc. (declaration-only sigil; uses omit `$`).
- [x] Keywords: `return`, `true`, `false`, `break`, `continue`, `pub`, `defer`.
- [x] Compiler Directives: `@func`, `@import`, `@const`, `@if`, `@for`, `@struct`, `@typeOf`, `@sizeOf`, `@addrOf`, `@isError`, and native `@extern` function bindings.
- [x] Operators: Arithmetic, Assignment (including compound `+=` etc.), Comparison, Logical, Pipe (`|>`), Power (`**` / `^`).
- [x] Comments: Line comments starting with `#`.

### Parser

- [x] Function Declarations: `@func name(params): type { body }`.
- [x] Variable Declarations: `$var = value`, `@const $var = value`.
- [x] Expressions: Binary, Unary, Call, Member access, Pipe (`|>`), Index (`[]`).
- [x] Control Flow: `@if`/`@else`, `@for` (range `0..N`, condition, and iterable forms).
- [x] Loops: `break`, `continue`, labeled loops (`outer: @for … break :outer`).
- [x] **Structs:** `@struct` with fields (`pub`, `readonly`, `= default`) and methods.
- [x] Arrays: Array literals `[a, b, c]` and index access `arr[i]` (incl. nested).
- [x] Imports: `@import("path")` with module namespacing and `pub` exports.
- [x] Explicit errors for unsupported / invalid syntax.

### Compiler

- [x] Compile/run/build: emit Zig driving the runtime and link a standalone binary (bytecode VM removed; Zig lowering is the only pipeline).
- [x] Direct and first-class function calls; closures with escape classification.
- [x] Return-type tracking for fluent method chaining.
- [x] Struct layout, field offsets, and method dispatch.
- [x] Module import system (`module:` bindings) with compile-time resolution.
- [x] Packages: `llts.mod` manifests, path deps, bare-import resolution (`src/package/`).
- [x] Library root / sysroot discovery (`LLTS_HOME`, `<exe>/../lib/llts`, exe-relative — no baked build-machine path).
- [x] Mutual recursion + call graph cycle detection.
- [x] Gradual typecheck + `@typeOf`; `--release` strips debug type asserts.

### Standard Library (`std/`) — in progress, not language core

- Each shipped library is its own package dir with `llts.mod` (`std/<lib>/root.lls`, `std/<lib>/llts.mod`); `std/llts.mod` lists the shipped set. Repo layout matches the installed layout — no flattening step, no `std.lls` barrel.
- Bare imports hit the shipped library set by name (`@import("mem")`, `@import("io/stream")`); `@import("std")` / `@import("std/mem")` removed.
- [x] `std/core`: generic `len`.
- [x] `std/syscall`: raw `call` + typed POSIX wrappers (`read`/`write`/`open`/…) and host `SYS_*` / `O_*` constants. Area modules live under `std/syscall/` and are re-exported by the facade.
- [x] `std/mem`: unified `Allocator` interface; page primitive; bump; arena; size-class freelist heap. Design note: `docs/design/allocators.md`.
- [x] `std/list`: growable typed `List(T)` over any `Allocator`.
- [x] `std/buffer`: thin `List(u8)` wrapper with string helpers.
- [x] `std/map`: Swiss Tables `Map(K, V)` over the allocator API (`std/map/root.lls` + `std/map/table.lls`): packed control bytes, 8-slot group probing, tombstones, rehash-in-place, and default hashes for `i64`/`u64`/`bool`/`string` (custom keys via `init_with`).
- [x] `std/string`, `std/fmt`, `std/io`: rebuilt on syscall + alloc with short APIs.
- [x] `std/io` stream shapes (`Reader`/`Writer`/`Flusher`/`Seeker`/`Closer`) + `IoError`; design note `docs/design/streams.md`.
- [x] `std/io` path open/create, buffered Reader/Writer adapters, print helpers on `IoError`.
- [x] `std/log`: leveled text logging onto a `Writer`.
- [x] `std/process`: program `args()` (including `argv[0]`), `arg`/`program`, `env`/`env_or`, and `exit`. `argv` is snapshotted once by the runtime at startup; no language-level I/O intrinsic.
- [ ] `std/math`: still to rebuild on the syscall/base layer ([#43](https://github.com/Judeadeniji/llts/issues/43)).
- [x] `std/slog`: structured `Record` builder on the stream `Writer` (logfmt-ish fields; shares `std/log` levels).
- [ ] `internal` fences: directory-level `internal` privacy boundaries for project, dependency, and shipped-library code (`docs/modules.md`).

### Tooling

- [x] `zig build` / `zig build test` / `suite-test` / `native-test`.
- [x] Install layout `bin/llts` + `lib/llts/{std,runtime}`.
- [x] Language conformance suite under `tests/*.test.ts` (Bun runner) plus Zig suites (`tests/suite`, `tests/native.zig`).
- [x] Runtime stack traces and source-context diagnostics on stderr.
- [x] Package path-dep fixtures + suite coverage (`tests/fixtures/packages`, `tests/suite/package_test.zig`).

---

## 🚧 Roadmap — Ordered by Priority

### P0 — Memory model (layout)

Frame/immortal bump storage + honest numeric widths.

- [x] **Write RFC** — memory model design finalized.
- [x] **Bump storage** — per-call frame storage plus an immortal region with stable pointers.
- [x] **Chunked arenas, no hard cap** — `frame` and `immortal` are pointer-stable chunk lists: the first chunk is 4 KiB, chunks grow geometrically up to a 64 KiB ceiling, and larger requests get dedicated chunks. No total cap. `leaveFrame`/`leaveImmortal` release the chunks above their watermark and keep at most one spare. Design note: `docs/design/runtime-memory.md`.
- [x] **Per-iteration loop rewind** — a loop body that provably cannot leak iteration storage into an outer binding gets its own `enterFrame`/`leaveFrame` mark, so a long loop that allocates `[]byte`/array/struct values stays flat instead of accumulating until the function returns. The guard is conservative (see the design note).
- [x] **Immortal reclamation** — a loop body that the frame proof already marks rewindable also gets an `enterImmortal`/`leaveImmortal` watermark: an `&x` box or closure environment created in the iteration is dead at its end, so the immortal chunks above the watermark are released. Escaping allocations outside such a loop keep program lifetime (closure environments still disable the proof, so they are not reclaimed yet). Design note: `docs/design/runtime-memory.md` §5.
- [x] **Loop-carried slices own their storage** — when a slice binding declared outside a loop is reassigned inside one (`keep = b`), `src/compiler/analyze/recycle.zig` records it as an owned declaration and the emitter clones each assignment into a binding-owned block, freeing the previous block first. The body can then keep its per-iteration watermark, and memory tracks the live value instead of the iteration count. Publishing the binding (storing it into another binding/field, returning it, passing it to a call that may retain it), taking its address, capturing it in a closure, or using a compound assignment leaves today's behaviour (no reclamation). The runtime rebuilds freed blocks through size-class bins (`OwnedArena`) instead of appending to a bump arena. Design note: `docs/design/runtime-memory.md` §6.
- [x] **Unified slices** — strings, `[]byte`, and arrays use pointer + length views with explicit copy semantics.
- [x] **Widths as real types** — full matrix `u1`/`i8`/`i16`/`i32`/`i64`, `u8`/`u16`/`u32`/`u64`, `f32`/`f64` honest end-to-end; aliases `int`/`number`→`i64`, `byte`→`u8`, `float`→`f64`, `bool`/`boolean`→`u1`; convert only via `@as` / `T(x)` sugar (integer literals may coerce into any integer width that fits; float literals are `f64` and may coerce into `f32`).
- [x] **`T(x)` cast sugar** — `u8(n)`, `ID(u)` ≡ `@as(T, x)` when `T` is a type and not a function (function names still call).

### P0 — Silent Wrong Behaviour (no error, wrong result)

- [x] **Hex / binary / octal literals**
- [x] **`^` / `**` exponent**
- [x] **Unary `+`** — identity operator.
- [x] **Unary `~` on unsigned integers** — fixed in `485eabe`: `~` lowered through i64 `bnot` and then `@intCast` into `uN`, so `~@as(u8, 0)` trapped instead of yielding `255`. The emitter now calls `rt.arith.bnotWidth` to flip and normalise at the operand width (`u64` still bit-casts); `i64`/`isize` keep the plain fast path. Tests: `src/runtime/tests.zig` (`bnotWidth` across `u1`/`u8`/`u16`/`u32`/`u64`/`i8`/`i16`/`i64`) and `tests/native.zig` (`u8`/`u16`/`u32`/`u64`, signed regressions, `~~x`, `~x & mask`, emitter lowering assertion).
- [x] **`@const` holes** — const values are immutable end-to-end:
  - [x] `ORIGIN.x = 99` — rejected (`Cannot mutate field of constant`)
  - [x] **Mutating method call on const** — `ORIGIN.shift(5)` now errors `"Method might mutate constant 'ORIGIN'"` at both typecheck (`inferCall` after `resolveMethodCallee`) and native lowering. Allowed: `self: T` (the callee receives a copy), no `self` param (skippable — no receiver). Pointer-like `self` (unannotated or `*T`) on a const receiver is rejected. Tests: `tests/07_const.test.ts` (4 cases).
  - [x] **Const rebind shadows instead of erroring** — not a bug; shadowing a const binding with a new declaration is by design (warning only, asserted by `tests/07_const.test.ts`). Warning says `'{s}' shadows constant '{s}' declared at line {d}` at the hiding decl (no misleading `unused constant`); see `tests/40_unused.test.ts`. Assignment form (`ORIGIN = …`) errors correctly.
  - [x] **Aliasing hole** — fixed: aggregate value assignment/declaration deep-copies the RHS binding, giving value semantics for structs, arrays, `[]byte`, and strings. Pointers (`*T` / `&x` / `?*T`) skip the copy and keep sharing. Covers declaration (`$a = ORIGIN`), plain assignment (`a = b`), field store (`box.val = other`), and static global assign. Compound ops (`+=`) unchanged. Method receivers unchanged (`self: T` copies, `self: *T` shares). Function arguments use the declared parameter mode (pass `*T` explicitly to mutate caller's storage).
  - [x] **Const-ness through pointers / nested places** — `&ORIGIN` is rejected (`Cannot take the address of constant`); nested writes (`O.i.v = …`) and method calls on nested const places use `placeRoot` / `constPlaceRoot`.
  - [x] **Array / string `@const` writes** — `@const` globals and locals are immutable bindings, so writes are rejected at compile time (`Cannot mutate a constant`), including through parameters (`poke(A)`). Assigning `$r = A` now **copies**, so mutating `r` does not touch `A`.
- [x] **Returning a param-derived local used to dangle** — fixed in `9c283ae`: `$out: S = s; return out;` copied the value into the callee frame, so returning it outlived the frame rewind. Return copies are now placed appropriately: flat/nested value-struct copies are immortalized on return; slice/pointer-bearing copies get the honest escape compile error. Tests: `tests/16_escape_region.test.ts` (5 cases). Found 2026-10-26 while probing type-fn data structures.

### P0 — Compiler Authority (Emitter)

Rule: the emitter lowers compiler facts and never re-derives them. See `.agents/AGENTS.md` §5.

- [ ] **Declaration identity workstream (mission-critical)** — `docs/design/declaration-identity.md`. Semantic decisions (sendability, spawn, transfers, type equality, resolution) must follow declaration IDs, never spellings; `std` must be optional (Phase J).
  - [x] **Phase A — identity substrate** — `DeclId`/`DeclTable` (`src/compiler/decls.zig`); `StructId` unified with `DeclId`; IDs assigned at struct/enum/error-set/typedef/union/function/extern registration; generic instances interned as `struct_instance` linked to their template. Gates: `zig build`, `runtime-test`, spawn/sendable native filters.
  - [x] **Phase B — types carry IDs** — `ir.Type` nominal payloads become `DeclId` (struct/enum/error-set/defined/enum_lit/error_lit, module pseudo-types as `module`-kind decls); `typeEquals`/`isSubtype` by ID (struct/enum interchange deleted, regression fixture `identity_struct_enum.lls` + `ir.zig` unit test); display via `DeclTable` (`displayTypeAlloc(table, …)`, `structNameOf` → `structIdOf`); `ir.parseDisplayType` deleted (state-aware parser in `from_ast`). Gates: `zig build`, `runtime-test`, native filters spawn/sendable/compile_fails/enum/module/error/struct (struct: 1 pre-existing syscall-stat failure, also red on baseline), `decls`/`ir` unit tests, emit-zig smoke on `examples/` vs baseline.
  - [x] **Phase C — instantiation identity** — `ir.encodeType` canonical encoding by DeclId (union-order independent; unit-tested); `InstanceKey{template,args}` interner in `state.instances` → `InstanceRecord{decl,name,result_ir}` (struct/function/type-function instances, `func_instance` kind with template link); `memoKey()` deleted; `instanceName()` `#N` order-counter replaced by deterministic key-hash suffix (still load-bearing for the name-keyed function table until D; display-alike `a.T`/`b.T` verified in both instantiation orders); `instance_fns` name→DeclId; `method_index` values are DeclIds. Gates: `zig build`, `runtime-test`, native filters spawn/sendable/compile_fails/module/enum/error/struct (same 1 pre-existing syscall-stat failure).
  - [x] **Phase D — scope resolution** — per-module namespaces; delete `uniqueSuffixKey()` and reachability suffix scan; ambiguity is a compile error. Verified: two modules declaring `parse` → ambiguous on bare use, qualified `a.parse`/`b.parse` bind correctly; ambiguous `T` in annotation and struct-init rejected; unrelated module additions never silently rebind. Gates: `zig build`, `runtime-test`, native filters spawn/sendable/compile_fails/module/enum/error/struct (1 pre-existing syscall-stat failure).
  - [x] **Phase D.5 — ID-keyed storage (kill `::` binder keys)** — storage maps rekeyed from `StringHashMap` to `AutoHashMap(DeclId, …)`: unions, error_sets, typedefs, enums, structs, functions, externs. Registration interns `(kind, name)` once and stores by the returned `DeclId`; downstream lookups use one sanctioned binder hop (`*IdExact`/`has*Exact`/`*IdByName`/`*DefByName`/`*DefPtrByName` in `state.zig`). `structId`/`structDeclId` now prefer an existing `.struct_instance` id over minting a parallel `.struct_t` (a latent split-identity the rekey exposed: generic-instance payloads like `Chan(i64)` previously resolved only because storage was name-keyed). AST name mutation (`qualifyNode`) retained only as binder input until the display/short-name pass. Gates per map: `zig build`, `runtime-test`, native filters spawn/sendable/compile_fails/module/enum/error/struct (struct: same 1 pre-existing syscall-stat failure). Snapshot: `/tmp/opencode/phaseD5_complete.patch`. Follow-up (same round): `templates`, `struct_templates`, `struct_nodes` registries ID-keyed; `@typeOf` values render from IR with the short printer (`emitCall` type-valued path) so runtime type names print as `T` / `Chan(i64)`, never `module.lls::T` — the qualified string remains only in re-parse caches, never as a printed name. Snapshot: `/tmp/opencode/phaseD5_registries.patch`. Follow-up (same round): `extern_calls` values and `instance_methods` keys ID-keyed (`emitExternCall` takes a `DeclId`). Deliberately deferred: `fn_aliases` and `call_targets.key` still carry resolved function-name strings — they are typecheck recordings keyed by node/local alias (values already canonical binder keys), not declaration storage; converting them means changing string-typed call APIs (reachability worklists, emitter emission by name), which belongs with the Phase J short-name/display pass (`Decl.name` still stores the qualified binder key; simple printer strips via `cleanTypeName`, which mangles nested instances like `Chan(a.lls::T)`). Snapshot: `/tmp/opencode/phaseD5_recordings.patch`.
  - [x] **Phase E/F (interim)** — capability/effect via the `TODO(phase J)` bootstrap in `registerWellKnownDecls`; `@spawn` lowers via compiler-registered builtin extern (no import needed). **Superseded by Phase J**: the bootstrap, `WellKnown`, and `ExternEffect` are deleted; semantics come from language types (below).
  - [x] **Phase J (items 1–3) — `std`-optional parity via language types** — implemented: escaping `@task(T): R` function type (`func.escaping` in `ir.Type`; scanner/parser/AST/display/encode/layout support) drives immortal-environment lowering (`binding_facts` `annotationIsEscaping`/`argEscapes`, emitter async-callback slots) and capture validation (`validateEscapingTaskArg`) at every flow into an `@task` slot — extern/plain/method/generic/func-value arguments, annotated and rebound declarations, assignments (var/field/member/index/tuple/deref), struct/shape fields, and returns; `Shared` unit type (runtime-owned, sendable by construction, `Shared ⊑ *u8` one-way) replaces the bootstrap's `Chan` recognition; `T: sendable` generic constraint (`generics.paramRequiresSendable`) enforced at struct/function instantiation and type-arg inference, replacing the `::send`/`::try_send` name check. `std/concurrency` rebuilt on the primitives (`spawn(task: @task(): void)`, `Chan(T: sendable)`, `handle: Shared`); third-party parity proven by `tests/fixtures/mini_async.lls` (own `go`/`Queue`, no std import) + native test + `third_party_*` compile-fail fixtures. `registerWellKnownDecls`/`WellKnown`/`ExternEffect`/`DeclFlags` capability fields deleted — no `std` (or any package) names in `src/compiler`. Gates: `zig build`, `runtime-test`, native filters spawn(4)/sendable/third-party/task-annotated/compile_fails/module/enum/error (struct+extern: only the pre-existing syscall-stat ABI failure), `decls`/`ir`/scanner unit tests. Known residual: no-wait detached spawn of a capturing closure reads freed arena at process teardown (pre-existing runtime ordering; `scope_wait` is the structured join), and aggregate-of-`@task` argument slots (arrays of tasks) are immortalized but capture-checked only element-wise at decl/assign sites.
  - [ ] **Phase J (items 4–5) — remaining** — import precedence (declared deps outrank shipped `std` so a project can vendor/replace `concurrency` by name) and runtime split (`chan`/`pool` leave the always-linked runtime; packages ship their own native support). Also remaining from D.5 follow-ups: rekey `fn_aliases`/`CallTarget.key`/`generic_instance` to `DeclId`, and the short-name final pass (`Decl.name` stores short name + parent `DeclId`; `module_path::short_name` binder keys survive only transiently inside `@import` binding).

- [x] **Make `ir.Type` the canonical type representation in typecheck** — the typechecker already converts AST type nodes to `ir.Type` and has structural `typeEquals`/`isSubtype`, but the authoritative stores are still display strings, so named/typedef/field/return types are round-tripped through `parseDisplayType`. Displays should be derived only for diagnostics/codegen output, never used as type identity.
  - [x] **1. Baseline tests** — add `tests/60_type_identity.test.ts` covering: `@type` vs `@alias`, typedef chains, module-qualified same-name types, generic instances, struct field types, and function return types. Run existing suite first. Native-only baseline: new test passes; the broader suite has pre-existing native-backend failures unrelated to this work.
  - [x] **2. Add compile-lifetime type arena** — add `type_arena: std.heap.ArenaAllocator` to `CompilerState` (`state.zig:190-230`), initialize/deinit it, and expose `state.typeAlloc()`. No behavior change.
  - [x] **3. Allocate typecheck IR in the state arena** — replace the local arena in `typecheck/root.zig:3209-3211` with `state.typeAlloc()`. Verify all `ta` users allocate there; run tests and check memory growth.
  - [x] **4. Dual-write expression types** — add `type_ir_of_results: AutoHashMap(*ast.Node, ir.Type)` to state; write the normalized IR in `recordExprType` (`typecheck/root.zig:1095-1110`) and `intrinsics.zig:129`. Keep the display write for now.
  - [x] **5. Dual-write type-value results** — add `type_call_ir_results`; write in `typecheck/root.zig:2211` and `intrinsics.zig:532`. Make `typeFromAst` `.call` (`from_ast.zig:100-104`) prefer the IR map, falling back to the display map.
  - [x] **6. Typedef IR** — add `TypeDef.ir: ?ir.Type`; populate in `stmt/decl.zig:454`, `typecheck/root.zig:3158`, and `generics.zig:155`. Make `resolveTypedef` (`from_ast.zig:314-344`) prefer `td.ir`; keep the display fallback. Test `33_typedef`.
  - [x] **7. Struct-field IR** — add `StructDef.field_irs: StringHashMapUnmanaged(ir.Type)`; populate where `def.types.put` happens (`typecheck/root.zig:3086`) and in layout registration. Make `fieldTypeFromStruct` (`typecheck/root.zig:699-703`) prefer IR. Test structs/shapes/layout.
  - [x] **8. Function-return IR** — add `FunctionDef.return_ir: ?ir.Type`; populate in `resolveSignatureTypes` (`typecheck/root.zig:3191`) and return refinement (`2784-2822`). Make `fnReturnType`, `inferCall`, and `flow.zig:500` prefer it. Test returns/error unions.
  - [x] **9. Global type IR** — add `global_type_irs: StringHashMap(ir.Type)`; dual-write at `typecheck/root.zig:2545,2560,2577,2587`, `stmt/decl.zig:150`, and `modules.zig:362,367` (no generics write site found). Prefer IR in `lookupModuleDeclExact`/`resolveModuleMemberType`; `typeFromAst` `.primary`/`.member` resolve named types, so global-value IR does not apply there. Test `14_modules`.
  - [x] **10. Remove display-based module detection in typecheck** — remove the redundant `from_ast.resolveType` module checks in member access and assignment; module objects are now detected from resolved IR (`ir.structNameOf` / the existing module branch). Test `14_modules`.
  - [x] **11. Replace sentinel display checks with IR predicates** — done (`dfd99ce`): `"*"`, `"unknown"`, `"null"`, `"unknown |"`, and `"never"` checks now use `ir` predicates.
  - [x] **12. Delete `parseDisplayType` from typecheck resolution paths** — done (`b9a507b`): `resolveTypedef`, `fieldTypeFromStruct`, `fnReturnType`, and `lookupModuleDeclExact` read IR; the parser remains only for literal type displays, anonymous shapes, and external/display-only inputs.
  - [x] **13. Make legacy display maps derived caches** — done (`f84f1df`): all display writes derive from IR at the same boundary; `verifyTypeCaches` (Debug) asserts each display equals `ownDisplay`/`ownDisplayQualified` of its IR, and `inferReturnTypeFromBody` now returns IR.
  - [x] **14. Migrate path/call consumers** — done (`157a8f0`): `expr/path.zig` and `expr/call.zig` read IR maps; parity 60 pass / 15 fail on `14_modules`, `52_type_functions`, `13_typecheck`, `50_type_values` (pre-existing native gaps).
  - [x] **15. Migrate binary/decl consumers** — done (`56f61bb`): `widthOf`, `isStringyNode`, `isByteElem`, and the declaration initializer display read IR first.
  - [x] **16. Migrate const/layout consumers** — done (`4746f79`): `fieldKindFromType`/`fieldKindForStruct` and `emitStructValue` project from `field_irs`.
  - [x] **17. Migrate escape/reachability consumers** — done (`7f0b38c`): deep-clone/nested-struct checks and method-target discovery read `field_irs`/`ir.structNameOf`; display path kept only for missing IR.
  - [x] **18. Final invariant test** — done (`9973535`): `verifyTypeCaches` now also rejects display-only records in `type_of_results`, `type_call_results`, and `StructDef.types`, and `60_type_identity` covers typedef + field + return identities. Focused suites (`60_type_identity`, `13_typecheck`, `14_modules`, `33_typedef`) run 53 pass / 19 fail with no invariant panic; the full suite was not run (requested to run only relevant tests).
- [x] **Persist typed nodes for codegen** — done (`valTypeFromIR`): typecheck already stores `ir.Type` per expression in `state.type_ir_of_results` (dual-written with the derived display cache, enforced by `verifyTypeCaches`), and the emitter now *consumes* it: `Emitter.valueType` reads `recordedType(node)` and projects a `ValType` straight from the IR (widths, bool, string/slice/array, pointer, struct, enum, optional, error union, `@type`-wrapped underlying) instead of re-deriving the type from a display string. Nodes the emitter still resolves through a recorded display (tuples, anonymous shapes, function values, plain unions) fall back to `classify` unchanged, so lowering behaviour is preserved. Remaining display parsing lives on annotation/param/field/global paths — the next item.
  - Verified 2026-11-09: `zig build` clean; hand-written programs (structs, nested structs + methods, pointers/`&`/pointer params, typedefs/aliases/shapes, error values, `.?`/`??`/`@if (x) |v|` optionals, string slicing, `[4]byte` arrays) behave unchanged from HEAD; `examples/` native build set identical apart from `enums.lls` now reaching a later lowering gap (`@nameOf`) instead of failing to resolve the enum type.
- [x] **Delete the emitter's type parser** — done (`396409f` + `valTypeFromIR`/`valTypeFor`): `classify`, `expandTypedefs`, `isErrorDisplay`, `childType`, `parseArrayShape`, `optionalPayloadDisplay`, `isConstByteSequenceDisplay`, and `displayForExpr` are gone. Every emitter type entry point (`valueType`, locals, params, globals, struct fields, assignment targets, range refinement, returns, captures) lowers the typecheck-recorded `ir.Type`, including anonymous shapes (projected through the registered shape layout) and optionals via `ir.optionalPayload`. Synthesized capture bindings (`@if (x) |v|`, loop/switch captures) now carry `ir_type` too. Missing or unrepresentable records produce the unsupported-type diagnostic with the recorded display, never a re-parse. Typecheck also types `.?` (`inferUnwrapExprType`).
- [x] **Use recorded expression types everywhere** — done: `valueType` is now a single `recordedType` → `valTypeFromIR` step. The `displayForExpr`/`classify` fallback and the `unwrap_expr` / `index` / `member` / devirtualized-`call` re-inference arms are deleted (the last removed dangling comment and NUL padding is gone too). The only remaining re-resolution is IR-only: a call recorded while its callee was still unrefined (mutual recursion) re-resolves through the callee's final `return_ir`. `root.zig`.
- [x] **Use the compiler's function return types** — done: `Emitter.functionReturnType` consumes `FunctionDef.return_type` (display) + `return_ir` only; `bodyHasValuedReturn`, `bodyReturnsOnlyErrors`, and `isPureErrorDisplay` are deleted from `unit.zig` along with the `"unknown | error"` body scan. Gradual `unknown | error` (functions whose body only returns `error(...)`) now projects to a bare error value in `valTypeFromIR`, so unannotated error-only functions (`paths.lls`) compile natively instead of failing with `does not support return type 'error'` — an improvement over the pre-refactor baseline. (Typecheck's own `bodyHasValuedReturn` remains: it is internal to return refinement.)
- [x] **Persist call/method resolution** — done: recorded `call node → target function key`, receiver mode, and generic instance during typecheck in `state.call_targets`. Native emitter directly consumes `call_targets` (for direct calls, generic calls, module calls, and method calls); deleted `resolveFunctionValue`, `functionReturnsFunction` return scanning, `resolveCallTargetKey`, and `methodTarget` re-resolution (and `methodSelfMode`). Module resolution is done at compile time.
- [x] **Use compiler mutation/read facts** — done: compiler records `read`, `assigned`, `reassigned`, and pointer-receiver mutation facts in `state.binding_facts`, `state.param_facts`, `state.for_capture_facts`, and `state.if_capture_facts` during analysis (`src/compiler/analyze/binding_facts.zig`). Native emitter directly consumes these facts to drive `var` vs `const` and `_ =` suppression; `prescan.zig`'s walks are deleted, and `stmtTerminates` is relocated to `stmt.zig`.
- [x] **Use compiler control-flow facts** — done: compiler records `terminates` on `CompilerState` during typecheck/analysis (`recordControlFlowFacts`). Native emitter directly consumes `self.state.terminates.get(node)`; deleted `stmtTerminates` from `stmt.zig`, `root.zig`, and `unit.zig`.
- [x] **Use compiler constant folding** — done: range evaluation and proven arithmetic facts moved to compiler analysis (`src/compiler/analyze/range.zig`) and recorded in `state.proven_arithmetic`. Emitter consumes `state.proven_arithmetic`, `state.size_of_results`, `state.name_of_plans`, `state.type_eq_folds`, and `state.type_call_results`; deleted `src/compiler/codegen/emitter/range.zig` and `Emitter.int_ranges`.
- [x] **Use compiler reachability** — done: computed once in `analyze`, stored on `state.reachability`, and consumed by native emission.
- [x] **Remove dead/duplicate intrinsic handling** — done: removed unreachable duplicate `@typeOf` branch in `emitCall` (`expr.zig`), routed `type_call_results` at call entry, and removed `staticTypeArgSize` fallback from `@sizeOf`.
- [x] **Enforce the contract in tests** — done: added contract unit tests in `tests/integration.zig` and `tests/57.4_compiler_authority.test.ts` asserting (a) explicit lowering failure diagnostics, (b) total absence of display-string type parsers, `range_mod`, and `prescan` in the emitter, and (c) deterministic emitted code across runs.

### Lowering Gaps

Tracked remaining emitter gaps:

- [x] **Runtime `@nameOf` on enums** — native emitter now lowers `.enum_type` plans to exhaustive tag→name switches (numeric enums) and `rt.arith.eqStr` chains (string enums), with a `""` fallback. Also fixed `prepareFunction` taking `&p` of a by-value param copy so `param_facts` actually matched (unused-parameter discards were emitted for read params). Tests: `tests/15_enums.test.ts` nameOf group (6 pass).
- [x] **Top-level global type propagation for computed expressions** — `seedGlobalValueTypes` infers unannotated/computed top-level globals before function bodies are checked and persists every resolved non-unit type in `state.global_types` / `global_type_irs`; module-alias bindings (`$lib = @import(...)`) are seeded from the import table so imported constants resolve. Also fixed a key-replacement leak in `range.zig` when module statements are visited twice. Tests: `tests/55_emit_zig.test.ts` value-producing `@if` and module parity.
- [x] **General tagged unions and union return types** — discriminated struct unions (`Literal | Add`) and general union returns (`int | string`, `int | AppError`) compute layouts in `layout.zig`, record `UnionDef` facts in `CompilerState`, and lower to Zig tagged unions with variant coercion, common discriminant field accessors, and flow-narrowed variant unwrapping. Tests: `examples/tagged.lls`, `tests/55_emit_zig.test.ts`.
- [x] **Combined optional and error unions (`?T | error`)** — unions containing both `null` and `error` payloads lower as `rt.err.Result(?T)` in `valTypeFromIR` (`root.zig`) and support union-to-union subtyping.
- [x] **Tuples (`[T, U, ...]`)** — heterogeneous product types lower to compiler-generated Zig product structs (`lls_t_...`), supporting dot access (`t.0`), index access (`t[0]`), mutation, and function argument/return passing. Test: `tests/55_emit_zig.test.ts` emits tuples.
- [x] **Anonymous shape values (`{ a: T, b: U }`)** — object literals and return shapes without nominal `@struct` names lower through layout-registered anonymous Zig struct types, and bare `{ … }` literals in `return` or nested fields type check directly against expected shapes/structs.
- [x] **Singleton literal types (`"hello"`, `0`, `true`)** — literal type singletons project to their underlying primitive types (`[]const u8`, `i64`, `bool`) in `valTypeFromIR` (`root.zig`) for runtime representation.
- [x] **Value-producing `@if` with captures** — `$x = @if (opt) |v| { break v; } @else { break 0; };` lowers to a labeled block capturing the optional payload before branching into value breaks.
- [x] **Error-union captures in `@if`** — `@if (res) |val|` on `T | error` checks `.ok` and unwraps the success payload before entering the body.
- [x] **Key capture facts by `*const ast.Node`** — `state.if_capture_facts` and `state.for_capture_facts` now key on `*const ast.Node` in `binding_facts.zig` and the emitter, preventing false "pointless discard of capture" errors.
- [x] **`@switch` on non-primitives (strings, structured types)** — lowered string switches, byte slices (`[]u8`), and byte arrays (`[N]u8`) to `rt.arith.eqStr` branch chains.
- [x] **Rest / variadic parameters (`...rest: []T`)** — lowered rest parameters to Zig slice views (`[]const T`), recording `param_irs`, `rest_ir`, and `is_variadic` in `CompilerState`, enforcing minimum arity and type checking trailing arguments, and packing trailing call arguments into stack slices (`&[_]T{ ... }`). Tests: `tests/55_emit_zig.test.ts`.
- [x] **Materialization of first-class function values** — devirtualized calls where static target is known via tracked aliases (`$pick = lib.mul`) and function returns (`getAdder()()`); supported machine function pointer types (`*const fn(*rt.Context, ...) anyerror!Ret`) where passed/returned; rejected runtime materialization of functions into `print(...)`. Tests: `tests/55_emit_zig.test.ts`.
- [x] **Closure environments and devirtualization** — non-escaping closures get a stack-allocated `lls_env_<id>` seeded at their declaration and direct calls through `lls_closure_fn_<id>`; escaping closures get immortal environments; immediate invocation of a closure literal is supported. Commits: `d3c2bf8`, `98f2629`. Tests: `tests/suite/pipeline_test.zig`.
- [x] **Standard library modules (`std/*`)** — shipped on main: `core`, `syscall` (+ area modules), `mem` (+ pages/bump/arena/heap/alloc), `list`, `buffer`, `map`, `string`, `fmt`, `io`. Remaining gaps under P2 / std roadmap (hashed map, math/log/slog, io helpers).
- [x] **Printing pointers and nested aggregates** — struct values, struct pointers, nested struct fields, and aggregates containing structs are printed as Node.js/Bun-compatible objects with struct name prefix and field indentation; pointer values to structs are dereferenced and formatted recursively; arrays containing structs format each element as an object. Tests: `tests/55_emit_zig.test.ts`.
- [ ] **Standalone library compilation mode** — [`#41`](https://github.com/Judeadeniji/llts/issues/41); compiling modules without `pub @func main()` fails with an entry-point requirement (`examples/import_test_lib.lls`). Solution: support library/module emission mode in `emit-zig`.

### Documentation Gaps

Discrepancies where current documentation in `docs/` differs from compiler capabilities or misses recent additions:

#### Backend Parity & Limitations Discrepancies
- [x] **First-class function values** — documented native backend handling and runtime materialization limitations in `docs/functional-and-pipes.md`.
- [x] **Closures & capture** — documented closure literals, capture-by-value rules, shared-cell promotion for mutated captures, escape classification, stack-allocated non-escaping environments, devirtualized closure calls, and immediate invocation in `docs/functional-and-pipes.md` §1.6 and §7.1, with a summary in `docs/functions.md` §6.
- [x] **String `@switch` prongs** — string switch prongs are lowered to branch chains calling `rt.arith.eqStr`; matches `docs/control-flow.md`.
- [x] **Variadic / rest parameters** — implemented in native backend; lowered to slice views (`[]const T`) with trailing call arguments packed into stack arrays. Matches `docs/functions.md`.
- [x] **Heterogeneous tuples** — implemented in native backend; supports dot access, index access, mutation, and function argument coercion. Matches `docs/sequences.md`.
- [x] **`@nameOf` on runtime enums** — implemented in `dbaf7be`; documentation in `docs/intrinsics.md` matches.
- [x] **Union return types & general unions** — implemented in native backend; supports discriminated struct unions with `@switch` narrowing, common field access, variant coercion, and general union returns. Matches `docs/types/algebraic-types.md`.
- [x] **Value-producing `@if` with captures** — implemented in `6f38a2a`; documentation in `docs/control-flow.md` matches.

#### Undocumented Compiler Features
- [ ] **Value parameters on type functions** — type functions can take integer value parameters evaluated at compile time (`@func Pick(T: type, n: i64): type { @if (n == 1) { return T; } return ?T; }`). Missing from `docs/metaprogramming.md`.
- [ ] **Type argument inference on generic functions** — generic functions infer type arguments from value parameters (`max(3, 9)` infers `T = i64`). Missing from `docs/metaprogramming.md` and `docs/functions.md`.
- [ ] **Generic struct declarations & method type parameters** — `@struct Box[T]` and method-level type parameters (`pub @func map[U](self, ...)`) added in recent commits (`7843ea5`, `f54f97f`, `41cde0e`). Missing from `docs/types/user-defined.md` and `docs/metaprogramming.md`.
- [ ] **Compound `@if` condition folding in type functions** — type-function `@if` folds `!`, `&&`, `||`, and comparisons (`<`, `<=`, `>`, `>=`, `==`, `!=`) over types and compile-time integers. Missing from `docs/metaprogramming.md`.
- [ ] **Anonymous struct initialization from type-function shapes** — object literals can initialize shape types returned from type functions (`$x: Make(i64) = { a: 1 };`). Missing from `docs/types/user-defined.md` and `docs/metaprogramming.md`.

#### Standard Library Clarification
- [x] **Document stdlib status** — stdlib is active again (`core`, `syscall`, `mem`, containers, `string`/`fmt`/`io`); keep docs aligned when import spelling changes (bare names / `std.lls` barrel).

### P1 — Missing Language Features

- [x] **Explicit error handling** — `error(msg)` and `?`.
- [x] **`@const` enforcement** — reassignment is a compile / runtime error.
- [x] **`@const` initializers** — compile-time constant expressions only.
- [x] **Native C extern functions** — `@extern "c" @func` with fixed signatures, `c_str`/`?c_str`, pointers, and variadic calls.
- [x] **Native C extern data symbols** — `@extern "c" name: Type;` emits mutable `extern var` bindings, supports reads/writes and module-qualified access.
- [ ] **Extern completeness** — link-symbol aliases (`@extern "c" @func puts as "puts"` or similar) and non-C ABIs (`stdcall`, `sysv`, `win64`, `zig`). Extern structs passed by value and implicit `string`→`c_str` conversion remain unplanned until a C layout model exists.

### P2 — Standard Library

- [x] **`std/string`, `std/fmt`, `std/io`** — rebuilt on syscall + alloc; stream shapes + path open + buffered adapters landed.
- [x] **`std/io` thin helpers** — `read_all` / `read_line` on `Reader`, `FixedWriter`, noop `discard_flusher` (shape-first; see `docs/design/streams.md`).
- [x] **Hashed `std/map`** — [`#42`](https://github.com/Judeadeniji/llts/issues/42); scalar Swiss Tables port (`std/map/table.lls` control-byte SWAR helpers + `std/map/root.lls` map) replacing the O(n) linear `==` scan. Includes tombstones, rehash-in-place, doubling growth, built-in key hashes, and `init_with` for custom keys.
- [ ] **`std/math`** — [`#43`](https://github.com/Judeadeniji/llts/issues/43); `min`, `max`, `abs`, `floor`, `ceil`, etc. as library code.
- [x] **`std/log`** — leveled text logging onto a `Writer`.
- [x] **`std/slog`** — structured fields on the same `Writer` surface (`std/slog.lls`: `Logger` / `Record`, logfmt-ish attrs, swallow I/O errors).
- [x] **Bare std imports + `std.lls` barrel** — [`#44`](https://github.com/Judeadeniji/llts/issues/44); drop the `std/` import prefix; resolve bare names to the library root after package/same-package miss; `std.lls` re-exports the public surface. Wide rename across std, tests, examples, docs.

### P2b — Packages

- [x] **`llts.mod` path deps** — parse/resolve, `CompilerState.packages` cache, bare imports, fixtures + suite tests.
- [x] **`llts.mod` scaffolding** — [`#39`](https://github.com/Judeadeniji/llts/issues/39); also under P7.
- [ ] **Versioned registry deps** — `require foo 1.2.3`, lockfile, content-addressed cache (deferred).
- [ ] **Package-private / internal fences** — later; organize with `./` and same-package bare paths for now.

### P3 — Safety & Correctness

- [x] **Array bounds checking**
- [x] **`@const` enforcement**
- [x] **LLTS source locations in runtime errors**

### P4 — Type System

- [x] **Type checker pass** — gradual analysis before emit (`src/compiler/typecheck/`).
- [x] **Return / param / field annotations** when present; unannotated = `Unknown`.
- [x] **`$name: T`**, `[]T` / `[N]T` (incl. nested), `T | error`, `?T` / `T | null`; numeric aliases `int`/`number`→`i64`, `byte`→`u8`, `float`→`f64`, `bool`/`boolean`→`u1`.
- [x] **`string` ≡ `[]byte`**; string literals infer as `[N]byte`.
- [x] **`const` literal modifier** — `const "x"` / `@const $k = "x"` keep singleton type `"x"` (and deep tuples for `const […]`); bare `"x"` still `[N]byte`.
- [x] **Structs as types** — including imported `mod.Name` (e.g. `mem.Arena`).
- [x] **Debug type asserts**; strip with `--release`.
- [x] **`@typeOf(expr)`** — returns a compile-time `type` value; operand never evaluated.
- [x] **`@sizeOf(T_or_expr)`** — static sizes for types / typed values (`tests/26_sizeof.test.ts`).
- [x] **Types as compile-time values** — meta type `type`; `@typeOf(...)` usable anywhere a type is (annotations, params, returns, struct fields, `@alias`, composites, `@as`, `@new`, `@sizeOf`); type `==`/`!=` folded at compile time; type values rejected in runtime slots (`tests/50_type_values.test.ts`).
- [x] **User-defined type functions and generics** — `@func Opt(T: type): type { return ?T; }` evaluated at compile time; `@func max(T: type, a: T, b: T): T` monomorphized per type argument (`src/compiler/generics.zig`, `tests/52_type_functions.test.ts`). Gaps tracked below.
- [ ] **Type functions / generics follow-ups** — gaps verified 2026-10-26:
  - [x] **Type params on struct methods** — `@func get(self: Box, T: type): T { … }` inside `@struct Box` is a method template registered as `Box::get`; `box.get(i64)` instantiates it (type args explicit or inferred from the arguments, value params work too) and the receiver is passed implicitly. `GenericCall.receiver` tells the emitter to prepend the receiver instead of re-deriving the split from the template.
  - [x] **Value params on type functions** — `@func Pick(T: type, n: i64): type { @if (n == 1) { return T; } return ?T; }`; value args must be compile-time integers (literal, negated literal, `true`/`false`) and take part in the memo key, so `Pick(i64, 1)` and `Pick(i64, 2)` get distinct instances (`generics.isValueParam`, `TypeFnEval`).
  - [x] **Anonymous structs** — nameless shape types are structural: a type fn may return `{ a: T }`, `$x: Make(i64) = { a: 1 }` initializes it (typecheck resolves the annotation's type fn when the object literal is checked; codegen keys the layout by the shape display), and values interchange with an inline `{ a: i64; }` annotation at call sites (`TODO`: `Named { … }` / `@type Named = …` still work too).
  - [x] **Local `@alias` from a type function** — `@alias L = Opt(i64)` inside a function body resolved to `unknown` because local types are hoisted before typecheck; the RHS is now resolved on the declaration statement, where the env is live (`resolveLocalTypeDecl`).
  - [x] **Type-fn `@if` beyond a single type compare** — conditions fold through `!`, `&&`, `||` and multiple type `==` / `!=` comparisons (`evalTypeCond`). Value conditions (`@if (N == 1)`) come with value params below.
  - [x] **Type-argument inference** — `max(3, 9)` binds `T` from the value arguments' types (`inferTypeArgsFromValues`); explicit `max(i64, 3, 9)` still works, and an unfixable param reports "Cannot infer type argument 'T' … pass it explicitly". Call sites record `GenericCall.value_args` as the runtime arg nodes (type params may lead or sit between values, e.g. `create(a, T)`), so codegen drops them without assuming they are leading.
  - [x] **Generic struct / enum declarations** — `@struct Name(T: type) { … }` parses and registers as a template (`struct_templates`), never laid out or emitted itself; each distinct argument list instantiates one entry of `structs` with fields substituted and methods registered as `Name(T)::method` (`generics.registerStructTemplate` / `instantiateStruct`). `Name(T)` works in every type position and `Name(T) { … }` is a literal form; instances nest, may be self-referential through a pointer and queue their methods for typecheck like generic functions. `@enum` rejects parameters (variants carry no types). Integer value parameters on structs substitute into array lengths only (`@struct Buffer(T: type, N: i64) { items: [N]T; }`), so `Buffer(u8, 4)` and `Buffer(u8, 8)` are distinct instances (`local_types.substituteLengths` rewrites `[N]T` length text in the cloned body). Instance methods are queued lazily (`state.instance_methods` + `noteInstanceMethodUse`) and only typechecked once called; the ones nothing calls are dropped from `state.functions` before reachability (`generics.dropUnusedInstanceMethods`), so a bare method name in the call index cannot pull an untypechecked body into the emit set.
  - [x] **Type params on methods of plain structs** — `@func as(self, T: type): T` inside a non-generic `@struct` is a template like any generic function: the declaration is skipped by the declaration pass (`generics.isTemplate`) and by `resolveSignatureTypes` (an unbound `T` is not a type yet), and each instance binds `T` to a `T$n::T` alias before its signature is resolved. Explicit type arguments no longer bind a value slot (`inferGenericCall` skips them when `c.args.len` matches the template's params), and a type-call return type is resolved at the call site, so `$q = p.pairWith(bool, true)` needs no annotation — including under the native backend's strict local-type check.
- [x] **Local `@type` / `@alias` inside blocks** — lexically block-scoped (nested blocks, `@comptime`, block expressions, top-level blocks; shadowing allowed); hoisted under a `<fn>[::<n>]::Name` key (`src/compiler/local_types.zig`, `tests/51_local_types.test.ts`).
- [x] **`@nameOf(enum_or_error)`** — variant/member spelling as declared (`tests/15_enums.test.ts`, `tests/37_error_sets.test.ts`).
- [x] **`pub` for user files** — private decls stay in-module; relative `./` / `../` imports.

### P5 — Memory

- [x] **Arenas + allocators** — growable `Arena` (Zig-style chunks) + `defer`.
- [x] **`defer` / `errdefer`** — LIFO scope-exit cleanup; `errdefer` on error path only (`?` / error returns).
- [x] **No tracing GC** — ownership is explicit (allocator + defer).
- [x] **Frame storage** — the frame buffer rewinds on return; bare `Foo{}` / `[…]` are frame-local.
- [x] **Escape = compile error** — cannot return frame-local storage (except flat scalar structs, which are immortalized on return).
- [x] **Remove `@new`** — compilation rejects the intrinsic with a diagnostic pointing at `std/mem` instead of ignoring its allocator and placing every result in immortal storage.
- [x] **Move allocation to the standard library** — `std/mem` provides the unified `Allocator` interface plus `pages` / `arena` / `heap`, with typed helpers `create` / `destroy` / `alloc_slice` built as ordinary library code.

### P6 — Language (make the low-level story honest)

Forcing function: keep writing the self-hosted compiler. Whatever that parser cannot say cleanly is next.

#### Pointers vs values

- [x] **`*T` / `?*T` as types** — pointer IR + parse; field/index access auto-resolves through `*` / `?*`; `?Node` still works as optional struct (compat).
- [x] **Address-of (`&x`)** — `&aggregate` → `*T` for structs, arrays (`[N]T` / `[]T` / `[]byte`), tuples, and shapes. Indexing auto-derefs `*T` / `?*T`. Rejects optionals.
- [x] **`@addrOf(x)`** — raw memory address as `i64`; equal for aliases of the same storage, differs after a value copy. Exhaustive suite: structs/arrays/`[]byte`/tuples/shapes/`@const`/`*T` params; rejects scalars/enums/optionals (`tests/53_addr_of.test.ts`, 37).
- [x] **`void` / `null` / `never`** — distinct roles: `void` = unit (no result), `null` = optional absence only, `never` = noreturn/bottom. Reject `: null` returns and `void`/`never` in unions. Exhaustive: `tests/54.1_void`, `54.2_null`, `54.3_never`.
- [x] **Aggregate `@sizeOf` layout** — struct/primitive sizes use real field layout (`src/compiler/layout.zig`); `@sizeOf(*T)` is pointer-sized (8).
- [x] **Methods vs pointers** — unannotated method `self` defaults to `*T`; `self: T` / `self: *T` allowed; call sites auto-`&` / auto-deref receivers.

#### Bytes and slices

- [x] **One `[]T` model (ptr + len)** — `string` *is* `[]const u8`: `ir.TString` is an array type with `{ elem = u8, length = null, is_const = true }`, and the native backend lowers both to Zig's 16-byte fat pointer. `@const` strings keep only a `str_lit` singleton for compile-time length folding; there is no separate string header or NUL terminator. Documented in `docs/sequences.md` §4.
- [x] **Slice syntax `arr[i..j]`** — exclusive-end views on `[]byte` / `[N]byte` / string (`.bytes` / `.slice`); bounds-checked; not assignable.
- [x] **Open-ended slices `arr[i..]` / `arr[..j]`** — Zig-style; same for strings (`s[i..]`, `s[..j]`, `s[..]`); missing start → 0, missing end → len.
- [x] **Compile-time bounds for constants** — `checkConstIndexBounds` / `checkConstSliceBounds` reject literal indices and ranges outside a fixed `[N]T` or string length during typecheck, including `@const` strings via `knownStringLen` / `str_lit` (`knownStringLen` reads the recorded const value; `str_lit` keeps its byte length). Dynamic bounds keep the emitted runtime trap. Fixtures: `tests/compile_fails/{array_index_const_oob,slice_const_oob,string_index_const_oob,string_slice_const_oob,const_string_index_oob,const_string_slice_oob}.lls`.
- [x] **Runtime-enforced `[N]T`** — sized arrays are real fixed Zig buffers; element reads (`emitIndex`), writes (`emitIndexAssignment` / `emitPlaceLvalue`), and slice-view creation all emit `if (i < 0 or i >= len) return rt.io.fail(...)`. Tests: `tests/native.zig` "dynamic array index still traps at runtime" (read) and "dynamic array store still traps at runtime" (write).
- [x] **UTF-8 vs byte length** — `len`, indexing, and slicing are byte-based; `string` has no code-point layer. `docs/sequences.md` §4 documents the policy and `tests/native.zig` ("string len counts UTF-8 bytes") pins `len("é") == 2`.
- [x] **String comparison boundary** — `==` / `!=` compare byte content in the core language; ordered comparisons (`<`, `<=`, `>`, `>=`) are rejected. Ordering policy belongs in the standard library.

#### Numeric widths

- [x] **Numeric width matrix** — `u1`, `i8`…`i64`, `u8`…`u64`, `f32`/`f64`; aliases `int`/`number`→`i64`, `byte`→`u8`, `float`→`f64`, `bool`/`boolean`→`u1`; no implicit cross-width ops (use `@as`).

#### Abstraction without generics

- [x] **Function types** — e.g. `$f: @func(i64): i64`. First-class functions exist; their types do not. (Also listed under `@type` ship order.)
- [x] **Nested / capturing functions** — done (`d3c2bf8`, `98f2629`): anonymous `@func(...)` closures capture enclosing bindings; mutated captures are promoted to shared cells; escaping closures get immortal environments while non-escaping ones use stack environments and devirtualized direct calls, including immediate invocation. Documented in `docs/functional-and-pipes.md` §1.6 and §7.1.
- [x] **Allocator without generics** — the `std/mem` `Allocator` shape: opaque context pointer + three top-level function pointers, implemented by the page primitive, the arena, and the freelist heap (`docs/design/allocators.md`).
- [x] **Reader / Writer without generics** — `std/io/stream` shapes (`Reader`/`Writer`/`Flusher`/`Seeker`/`Closer`) with `IoError` through the vtable; see `docs/design/streams.md`.
- [x] **`std/list`** — growable `List(T)` over the unified `Allocator` (`std/list.lls`).
- [x] **`std/buffer`** — thin `List(u8)` wrapper (`std/buffer.lls`).
- [x] **`std/map`** — Swiss Tables `Map(K, V)` (`std/map/root.lls`, `std/map/table.lls`): open addressing over packed control bytes, quadratic group probing, tombstones, and function-valued `KeyOps` supplied through `init`/`init_with`.

#### Tagged data (done — enums + struct unions)

- [x] **Tag-only `@enum`** — TS-style names → ints; no `Variant(T)` payloads.
- [x] **`@switch` exhaustiveness** — on enum / union `.kind`; value `@switch` may omit `@else` when exhaustive.
- [x] **Enum literal types `ExprKind.Literal`** — singleton field annotations; `@typeOf` prints `ExprKind.Literal`.
- [x] **Struct unions `A | B`** + **narrowing on `kind`** + **`@else` remaining-arm narrowing**.

#### `@type` — Go-style distinct names (not TS aliases)

`@type Name = T` declares a **new nominal type** with the same runtime layout as `T`. Distinct types with the same underlying representation are **not** assignable without `@as`. Transparent aliases are opt-in via `@alias`.

```llts
@type UUID = string;
@type ID = string;
$u: UUID = "…";
$i: ID = u;           # error
$i = @as(ID, u);      # ok
$i = ID(u);           # same — T(x) sugar

@alias Str = string;  # transparent — Str ≡ string
```

**What `@type` can declare** (RHS):

| Form | Example |
|------|---------|
| Named / width / existing | `@type UserId = i64` |
| Pointer / array / optional / error | `@type Path = [256]u8`, `@type Opt = ?Node` |
| Union (`\|`) | `@type Expr = Literal \| Add` — name `Expr` is nominal; arms still assign *into* `Expr` |
| Intersection (`&`) | `@type Rw = Readable & Writable` — **object shapes only**; merge fields (duplicate names must agree) |
| Tuple | `@type Pair = [i64, []byte]` — fixed anonymous product; access `.0` / `.1` (or unpack later) |
| Literals | `@type KindA = "a"`, `@type Z = 0`, `@type Lit = ExprKind.Literal` |
| Function type | `@type Handler = @func(i64): i64` |
| Object shape | `@type Counter = { value: i64; inc: @func(): i64 }` — name still nominal vs another identical shape |

**Not planned** (TS advanced / generics): mapped types, conditional types, `keyof`, `infer`.

**Rules:**

- Same wire layout as RHS; `@sizeOf(Name) == @sizeOf(RHS)`.
- `Name` ≰ `Name2` even when RHS equal — need `@as`.
- Underlying literals may coerce **into** an expected distinct type at annotated sites (`$u: UUID = "…"` ok); **named values** of another distinct type never coerce.
- `@typeOf` prints the distinct name (`UUID`), not `string`.
- `@struct` / `@enum` stay their own decls; `@type` names and composes them.
- `|` and `&` bind looser than `?` / `*`; `&` only on shape types (error if used on widths/unions/etc.).
- Tuples are distinct from arrays: `[i64, []byte]` ≠ `[2]any`; fixed length + heterogeneous elems.

**Ship order:**

- [x] **`@type Name = T` (distinct)** + **`@alias Name = T` (transparent)**
- [x] **Nominal assignability + `@as`** — UUID ≠ ID
- [x] **Literal types** — `"a"` / `0` / `true` / `Enum.Variant` as RHS; unions of literals
- [x] **Function types** — `@func(params): ret` as a type form
- [x] **Object / shape types** — `{ fields; callables }` filled at init
- [x] **Tuple types** — `[T, U, …]` values + field/index access
- [x] **Shape intersection `&`** — merge object types; `Readable & Writable`
- [ ] **Optional sugar (later)** — `@enum Expr { Literal { … }, … }` → Kind + structs + `@type Expr = …`
- [x] **Typed error sets** — `@error Name { A, B }`, `|` / `&`, exhaustive `@switch`, `?` through composition

Preferred tagged-data spelling with `@type`:

```llts
@enum ExprKind { Literal, Add }
@struct Literal { kind: ExprKind.Literal; value: i64; }
@struct Add { kind: ExprKind.Add; left: i64; right: i64; }
@type Expr = Literal | Add;

@type Readable = { read: @func([]byte): i64 };
@type Writable = { write: @func([]byte): i64 };
@type Rw = Readable & Writable;

@type Pair = [i64, []byte];

@func eval(e: Expr) { … }
```


### P7 — Tooling

- [ ] **Broader test coverage** — more Zig unit/integration cases for parser, compiler, and backend edge paths.
- [x] **Runtime stack traces** — LLTS call stacks on stderr with source context.
- [x] **CLI improvements** — `--help`, `--version`, richer diagnostics.
- [x] **Library install + discovery** — `zig-out`/`prefix` `lib/llts`, `LLTS_HOME`, runtime as `-Mrt` with cache-staged units.
- [x] **`llts.mod` scaffolding** — [`#39`](https://github.com/Judeadeniji/llts/issues/39): `llts init [name]` writes a starter `module <name>` and refuses to overwrite an existing manifest; inferring `require … path …` from bare `@import`s is still future work.
- [ ] **LSP** — syntax highlighting and basic diagnostics for editors.
- [x] **Perf gate documented** — `bun benchmarks/run.ts` (1M loop median).

### P8 — Performance (measured: fix algorithms/intrinsics before asm)

> Measured on aarch64: `examples/methods.lls` Debug = 2.5 ms scan / 3.5 ms parse / **7.5 s analyze** / 359 ms emit; ReleaseSafe = ~0.3 ms / ~0.3 ms / **0.6–0.8 s** / ~17 ms. A no-import file analyzes in ~0.3 ms, but `@import("log")` ≈ 1.1 s and `@import("std")` ≈ 2.0 s. Instruction-level asm cannot move these numbers; the tasks below target the actual costs.

#### Prerequisites

- [ ] **Repair the perf harness before trusting any numbers** — `benchmarks/*.lls` still call `std.time.Now` / `Milliseconds` / `Since`, which no longer exist; update them to the current time/syscall API (or restore `std/time`) so `benchmarks/bench.ts` runs again.
- [ ] **Document the measurement mode** — compiler timings must use `zig build release` (ReleaseSafe); Debug analysis is ~12× slower and makes every comparison meaningless.

#### Runtime / std — the "better fix" for the asm candidates

- [ ] **Replace non-overlapping byte copies with `@memcpy`** — `std/buffer.lls` `puts` (lines 93–108, currently one `List.set` + bounds check per byte), `std/list.lls` `append_slice` (136–145), `std/io/buffered.lls` `buf_writer_write` (74–78) and `buf_reader_read` (129–133), `std/syscall/core.lls` `path_buffer` (123–126), `std/syscall/io.lls` template copies (623–626, 646–649, 666–669). Acceptance: no per-byte copy loop remains for non-overlapping spans; add a 1 MiB `Buffer.puts` / `BufWriter` benchmark.
- [ ] **Add a `memmove`-style runtime helper for overlapping shifts** — `std/list.lls` `insert` (198–205) and `remove` (221–229) shift in place; `@memcpy` is incorrect for overlap. Expose `std.mem.copyBackwards` / `copyForwards` (or a runtime helper) and use it. Acceptance: correctness tests for insert/remove at front/middle/end.
- [ ] **Use `@memset` for fills and growth** — `std/list.lls` `resize` (264–270) and other element-fill loops; replace with `@memset`. Acceptance: no per-element fill loop remains.
- [ ] **Make string scan/compare bulk operations** — `std/string.lls` `cmp` (20–49), `find` (99–120), `rfind` (122–142), `trim` (159–182) are byte-at-a-time. Route them through runtime helpers backed by `std.mem.indexOf`, `indexOfScalar`, and `eql` (AArch64 SIMD, no inline asm). Acceptance: 1 MiB haystack search no longer steps one byte per iteration in emitted Zig; tests cover empty needle, overlap, no-match, and bounds.
- [ ] **Use width-native checked arithmetic instead of i128 widening** — `src/runtime/arith.zig` `typedArith` (199–244) widens every non-`i64` checked add/sub/mul to `i128`. Switch to `@addWithOverflow` / `@subWithOverflow` / `@mulWithOverflow` on the concrete width (or equivalent flag checks) while preserving the exact trap messages. Benchmark a 100M-op `u8`/`i16`/`u32` loop before/after. This is the asm-adjacent win; keep it in Zig first.
- [ ] **Decide and document the libc vs raw-syscall policy** — `std/syscall/*` currently calls libc externs (`std/syscall/c.lls:272+`), though `c.syscall` exists at line 799. Benchmark 1M small `write`/`stat` calls, then move only the high-frequency wrappers to raw `syscall`. Keep `clock_gettime` on libc/vDSO (a raw syscall is slower there). Acceptance: a documented policy plus measured wins, not a blanket rewrite.
- [ ] **Trim release-mode call instrumentation** — every LLTS call runs `enterFunction` / `leaveFunction` (shadow-stack push/pop + frame mark) in `src/runtime/context.zig:485–498`. Gate trace recording behind `--debug` or a compile-time flag so release builds pay only the frame mark. Acceptance: `call_100k` improves; traps still print full traces in debug.
- [ ] **Reduce print-path overhead** — `src/runtime/print.zig` formats integers through `std.fmt.bufPrint` and allocates an `ArrayList` per `print()`. Add a fast integer formatter and reuse a scratch buffer. Acceptance: print-heavy loop benchmark improves; output stays byte-identical.

#### Compiler — the bigger lever

- [ ] **Stop whole-program analysis of imported std** — `src/compiler/root.zig:49` sets `typecheck_reachable_only = !strict`, so strict native builds analyze every reachable/unreachable std declaration; `@import("std")` alone costs ~2 s. Implement demand-driven typechecking or a per-module analysis cache. Acceptance: `examples/methods.lls` analysis drops from ~0.6–0.8 s to <100 ms; the no-import baseline stays ~0.3 ms.
- [ ] **Record the asm decision** — asm is deferred until the `@memcpy` / `std.mem` / runtime-helper work above is exhausted. Any future asm must have a measured baseline, an AArch64 path (the docs only verify x86-64), and a portable fallback.

---

## ⏸ Deferred

- [x] **`errdefer`** — error-path defer with code-only `error(code)` values (`.code` / `.message`); use a wrapper value for extra data.
- [ ] **Registry packages** — versioned `require`, lockfile, content-addressed cache (see P2b).

---

## ❌ Removed / Not Planned

- **Bytecode VM** — removed on main (`4b6e3f6`); compile/run/build is Zig lowering only.
- `@while` loops: removed completely (use `@for` with a condition instead).
- C-style `@for ($i=0; i<N; i=i+1)`: not planned; use `@for (0..N) |i|`.
- **Symbolic `[N]T` length params** — not planned; array lengths stay numeric literals only. Type parameters (`T: type`) are supported; see type functions above.
- **Tracing GC** — not planned; use allocators + `defer` instead.
- **More `@` directives** — not until pointers / remaining language surface needs them.
