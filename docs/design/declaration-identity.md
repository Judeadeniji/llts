# Design: Declaration Identity, Capabilities & Effects (Semantic Identity)

Status: **mission-critical, scheduled ahead of all other language work.** Companion
to [CSP concurrency](csp-concurrency.md) and `.agents/AGENTS.md` §5 (Compiler
Authority). This note defines the contract that the compiler must satisfy before
any further language-surface work, including bug fixes.

Goal: make semantic properties (thread-safety, effects, nominal type identity,
call targets) follow **declarations**, not their mangled spellings. When this is
done, name-based semantic checks are not merely absent — they are *unwriteable*,
because the IR no longer carries the string at the point where the decision is
made.

A second, equally binding requirement governs §5: **`std` is optional.** The
language must work without the shipped libraries, and a third-party async
package must be able to provide tasks and channels with the same capabilities as
`std`. No analysis may know a `std` declaration.

---

## 0. Why this blocks everything else

The compiler currently decides four kinds of semantics from strings:

1. whether a type is safe to copy across a task/channel boundary —
   `isChannelType()` matches `"concurrency.lls::Chan("`;
2. whether an operation transfers a value —
   `isChannelSendMethod()` matches `::send` / `::try_send`;
3. whether an extern is a task spawn — six sites match `symbol == "spawn"`, and
   the emitter picks async lowering from `indexOf(source_name, "spawn")`;
4. which declaration an identifier refers to — name-keyed tables
   (`state.functions`, `state.structs`, …) plus suffix heuristics in
   `uniqueSuffixKey()` and `resolveCallTarget()`.

All four are the same defect: `ir.Type` carries a *spelling* instead of a
declaration, and declarations have nowhere to record a semantic property. Each
one is silently rebound by a rename, alias, re-export, vendoring, or a new module
that happens to define a same-named function — with no diagnostic and no failing
test.

Bugs in other features can wait. This one changes what the language *means*, and
every new feature built on top of it inherits the defect.

---

## 1. The contract (four invariants)

> **I0 — Identity is a value.** Every semantic question about a declaration is
> answered by an ID, never by a name.

Derived, and each independently enforceable:

| # | Invariant | Enforced by |
|---|---|---|
| I1 | `ir.Type`'s nominal payloads are declaration IDs, not strings | type system: no string to compare |
| I2 | Capabilities and effects are carried by language types and primitives (sendable constraint, escaping task type, intrinsic spawn), never by knowing a library's declarations | type system; no `std` references (§5) |
| I3 | Aliases and re-exports resolve to the **target declaration**, never re-derive meaning from spelling | `Binding.target: DeclId` |
| I4 | Generic instances are keyed by `(template DeclId, arguments)` — a canonical encoding, not a display string | instance interner |
| I5 | Names are *one-way output*: a printer may produce them, no analysis may parse them | convention + lint |
| I6 | Name-keyed maps exist only for **scope lookup** (that is what names are for) and diagnostics | code review + lint |
| I7 | Per-node facts are memoized by AST node identity, so no site re-infers to "recover" a fact | `State.storeFact` |
| I8 | Provenance (immortal vs frame) is a *type* property, not an AST shape | phase H (deferred) |

I1–I7 are this workstream. I8 is the separate provenance workstream that removes
the literal/`@const` string exemptions; it is named here so the stopgap is
explicit rather than accidental.

**A second, equally binding requirement sits alongside the contract: `std` is
optional.** The language must work without the shipped libraries, and a
third-party async package must be able to provide tasks and channels with the
same capabilities as `std`. That means no analysis may know a `std` declaration.
§5 specifies the language primitives that this requires; the library-specific
bootstrap must not exist even as a "temporary" design.

---

## 2. What is broken today (evidence)

### 2.1 Inventory

| Mechanism | Site | Keyed by | Disposition |
|---|---|---|---|
| Nominal type equality | `typecheck/ir.zig` `typeEquals` | `.struct_`/`.enum_` `[]const u8`; **struct and enum with the same spelling compare equal** | delete (phase B) |
| Nominal type identity | `ir.Type.struct_`, `.enum_`, `.defined.name`, `.error_set`, `.error_lit.set_name`, `.enum_lit.enum_name` | display string | delete (phase B) |
| Type tables | `state.structs`, `.enums`, `.typedefs`, `.error_sets`, `.unions` | `StringHashMap` on mangled key | split id map + name map (phase A/D) |
| Function tables | `state.functions`, `.templates`, `.struct_templates`, `.instances`, `.instance_fns`, `.method_index`, `.exports` | `StringHashMap` | split id map + per-module namespaces (phase A/D) |
| Generic instances | `generics.zig` `memoKey()`, `instanceName()` | display text joined with `", "`; collisions get `#2`, `#3` **in insertion order** | delete (phase C) |
| Declaration identity | `state.StructId`, `StructDef.id`, `state.structId()` | exists, but assigned **per spelling** (every generic instance gets a fresh id) and never reaches `ir.Type` | promote to `DeclId` (phase A/B) |
| Method dispatch | `owner_struct: ?StructId`; keys `Struct::method` | splitting spellings on `"::"` | identity (phase B/D) |
| Name resolution | `from_ast.zig` `uniqueSuffixKey()`; `reachability.zig` suffix scan; `typecheck/root.zig` `moduleOfFuncName()` | suffix match + "shortest module prefix" tie-break; `""` split | rewrite (phase D) |
| Qualification test | `path.resolveModuleType`, `decl_types.zig`, `modules.zig` | `indexOf(name, "::")` decides "already qualified" | structured names (phase A) |
| Channel capability | `analyze/sendability.zig` `isChannelType()` | type name | delete (phase E) |
| Channel transfer | `typecheck/root.zig` `isChannelSendMethod()` | `::send` / `::try_send` suffix | delete (phase E) |
| Spawn effect | `typecheck/root.zig`, `analyze/spawn_facts.zig`, `codegen/emitter/{stmt,expr}.zig`, `intrinsics.zig`, `reachability.zig` | `symbol == "spawn"`, `source_name` substring | delete (phase F) |
| Entry point | `root.zig` | `symbol == "main"` | declared entry (phase F, optional) |
| String sendability | `analyze/sendability.zig` `isSendableNode()` | AST node shape (`literal`, `@const` name) | provenance (phase H) |

**Kept on purpose.** Intrinsic names (`@spawn`, `@import`, `@fail`, `@sizeOf`, …)
are lexer tokens, not declaration names — they are grammar, unshadowable and
unaliasable. Display and diagnostics (`cleanTypeName`, `typeToString`,
`@nameOf`) must keep using strings. Scope lookup compares a name because that is
the operation's meaning; the fix is that the *result* is an ID.

### 2.2 Failure modes this produces today

1. **Nominal types collapse.** `typeEquals` treats `.struct_` and `.enum_` with
   equal text as the same type, so matching/flow narrowing can unify unrelated
   declarations that share a short name across modules.
2. **Instance identity is allocation-order dependent.** `instanceName()` appends
   `#2` until the key is free. Whether a program's `max(T)` instance is called
   `max(T)` or `max(T)#2` depends on what was instantiated earlier — i.e. on
   reachability filtering, import order, or the LSP asking a different question
   first.
3. **Two display namespaces diverge.** `memoKey()` keys on *qualified* argument
   displays while `instanceName()` builds the callable key from *cleaned* ones;
   two distinct arguments (`a.lls::T`, `b.lls::T`) therefore share one display
   and are disambiguated by `#N`. The display becomes the semantic key.
4. **Resolution is a heuristic.** With `a/parse.lls::parse` and
   `b/parse.lls::parse` both present, an unqualified `parse()` binds by
   "shortest module prefix", and the tie-break can change when a module is added
   or a directory is renamed. No diagnostic is emitted.
5. **Safety silently follows a path.** Renaming or vendoring
   `std/concurrency` turns channels non-sendable; a user module named
   `concurrency.lls` containing a `Chan` type becomes trusted. The safety proof
   is the std directory name.
6. **Third-party primitives are impossible.** A user `Mutex`, `Atomic`, or a
   second channel library can never declare itself safe, because the only way to
   be safe is to be spelled like std's `Chan`. Worse, `@spawn` itself fails
   without `std/concurrency`: "`@spawn` requires importing std/concurrency".
   The language currently cannot express "this handle is shareable" or "this
   closure escapes" at all, which is why both `std` and third-party libraries are
   stuck; §5 makes both language-level concepts.

---

## 3. How established compilers solve it

All of them use the same four mechanisms; the names differ.

| | Declaration identity | Type identity | Capability | Alias handling |
|---|---|---|---|---|
| **TypeScript** | `Symbol` object + lazy `Symbol.id`; `declarations[]` | `Type` object + lazy `getTypeId`; instantiation caches keyed by type ids | none (single-threaded) | `SymbolFlags.Alias` → `resolveAlias` → target symbol |
| **Rust** | `DefId`/`HirId` (interned u32) | `TyKind::Adt(DefId, GenericArgs)` — the id is in the type | `Send`/`Sync` auto traits; `unsafe impl`, negative `impl !Send`, `PhantomData` | name resolution yields `DefId` directly |
| **Swift** | `ValueDecl*` / `NominalTypeDecl*` | canonical `TypeBase*` uniqued in `ASTContext`; pointer equality | protocol conformance table keyed by `(decl, protocol)`; `@unchecked Sendable` | imports bind to the declaration |
| **Zig** | `Decl.Index`; `Namespace` maps interned names → decl index | `InternPool.Index` is the type | none | `@import` binds decl index |

### 3.1 TypeScript (the model for identity + aliases)

- The **binder** creates one `Symbol` per declared name and stores it in the
  enclosing scope's `SymbolTable`. A `Symbol` carries `id`, `flags`,
  `declarations`, `members`, `exports`, `valueDeclaration`, `mergeId`. Semantic
  comparability is **object identity**; `id` exists only to index caches.
- **Names live only in scope tables.** `resolveName` walks scopes and returns a
  `Symbol`. Nothing downstream re-reads text.
- **Aliases resolve to targets.** Import/export bindings are `SymbolFlags.Alias`
  symbols; `resolveAlias` / `getAliasedSymbol` follow the chain to the original
  declaration. `import {Chan}`, `import {Chan as C}`, `export *`, and re-exports
  all yield the same `Symbol`.
- **Types are objects with ids.** A `Type` has `flags`, `symbol`,
  `aliasTypeArguments`, and a lazily assigned `id` via `getTypeId`; class
  references are cached on `SymbolLinks`, instantiations are cached by
  `(target type id, argument type ids)`. `typeToString` is display-only.
- **Facts are memoized per node.** `getNodeLinks` / `getSymbolLinks` /
  `getTypeLinks` are arrays indexed by id holding `resolvedType`,
  `resolvedSymbol`, `declaration`, `typeCheckStatus`.
- **Mangling is one-way.** `escapeLeadingUnderscores` and `__String` interning
  exist so emitted names cannot collide with source identifiers; nothing parses
  them back.

### 3.2 Rust (the model for effects + capabilities)

- `TyKind::Adt(DefId, GenericArgs)` embeds the declaration in the type;
  `DefIdMap`/`DefIdSet` replace string maps; `def_path_str` is display-only and
  `DefPath` is structured.
- `Send`/`Sync` are **auto traits** computed structurally, with three escape
  hatches: `unsafe impl Send for Foo`, an explicit negative `impl !Send`, and
  `PhantomData<T>` to carry ownership the fields do not express.
- **Effects are in the signature**: `async fn` sets `is_async` in
  `FnSig`/`FnHeader`; callers read the flag.
- Facts are memoized in `TypeckResults` keyed by `HirId`.

### 3.3 Swift (the model for trusted conformance)

`TypeBase*` identity with canonical types uniqued in `ASTContext` (pointer
equality for identical types); `NominalTypeDecl*` identity; conformances looked
up in a table keyed by `(declaration, protocol)` — `Sendable`, and
`@unchecked Sendable` as the author's explicit trusted assertion, including
conditional conformance for generics.

### 3.4 Zig (the model for implementation in this codebase)

`InternPool` interns every type to a `u32` `Index`, with a `Key` describing it;
type equality is index equality and `Type` is a packed wrapper. Declarations are
`Decl.Index`; `Namespace` maps interned names to decl indices. LLTS's
`.struct_ => []const u8` is the pre-`InternPool` design.

### 3.5 The four mechanisms, distilled

1. **Identity currency** (`Symbol`, `DefId`, `Decl.Index`, `DeclId`) — one ID
   type per declaration kind (or one shared), assigned at declaration time.
2. **Identity-bearing types** — the type representation contains the ID, so no
   name is available to compare.
3. **Metadata on the declaration** — capabilities and effects are fields on the
   declaration record, looked up by ID; trusted opt-in has an explicit marker.
4. **Alias resolution to targets** — bindings store a target ID; renaming and
   re-exporting are semantically inert.
5. **One-way names** — a printer, never a parser. Caches and interning replace
   text-based memoization.

---

## 4. Target architecture

### 4.1 `DeclId`: one identity currency

```zig
/// Stable identity of one source declaration. Never derived from a spelling.
pub const DeclId = enum(u32) { _ };

pub const DeclKind = enum { struct_t, struct_instance, enum_t, union_t,
                            typedef_t, error_set_t, func, extern_fn, extern_data,
                            module, entry };

pub const DeclFlags = packed struct {
    /// Capability: copying this value across a task/channel boundary is safe
    /// even though structural field analysis would reject it (`Chan`).
    shared_handle: bool = false,
    /// Effect: argument 0 is a `() -> void` task whose captures must be sendable.
    task_spawn: bool = false,
    /// Effect: argument 0 crosses a boundary and must be sendable (`send`).
    transfers_sendable: bool = false,
    is_entry: bool = false,
};

pub const Decl = struct {
    kind: DeclKind,
    /// Display name only. Diagnostics and `@nameOf`; never compared semantically.
    name: []const u8,
    node: *ast.Node,
    parent: ?DeclId = null,
    /// Generic template this instance was produced from (null for source decls).
    template: ?DeclId = null,
    /// Canonical argument encodings for an instance (see 4.4).
    args: []const TypeKey = &.{},
    flags: DeclFlags = .{},
    /// Kind-specific payload handle (layout row, function row, extern row).
    payload: u32 = 0,
};
```

`DeclId` replaces `StructId` as the public identity. `StructId` remains as an
alias or is retired in phase A; `StructDef.id` becomes `StructDef.decl: DeclId`.

Storage: `state.decls: std.ArrayListUnmanaged(Decl)` (id = index) plus
`state.decl_ids: StringHashMapUnmanaged(DeclId)` used **only at binding time**
to attach names to declarations. Layout/type tables become
`AutoHashMap(DeclId, StructDef)`, `AutoHashMap(DeclId, FunctionDef)`, etc.; the
existing `StringHashMap` variants become `*_by_name` binders or disappear.

### 4.2 Types carry IDs

```zig
pub const Type = union(enum) {
    // … structural and primitive variants unchanged …
    struct_: DeclId,                                    // was []const u8
    enum_: DeclId,                                      // was []const u8
    enum_lit: struct { enm: DeclId, variant: DeclId },  // variant is a Decl too
    error_set: DeclId,                                  // was []const u8
    error_lit: struct { set: DeclId, variant: DeclId },
    defined: struct { decl: DeclId, underlying: *Type }, // was { name, underlying }
    // literals keep their values (a literal *is* its value)
    str_lit: []const u8,
    int_lit: i64,
    bool_lit: bool,
};
```

`typeEquals` becomes tag equality plus ID equality; the struct/enum interchange
is deleted. Any display string is fetched with
`state.displayName(id)` — one printer, no parser.

`struct_instance` decls carry the layout in `state.structs` keyed by their own
`DeclId`, and `decl.template` points at the source declaration. Capability
lookup for an instance is `decls.get(instance.template).flags` (or the instance's
own flags, copied at instantiation) — so `Chan(i64)` inherits the capability from
`Chan(T)` without any spelling match.

### 4.3 Generic instantiation identity

No display text, no `#N`:

```zig
/// Canonical, collision-checked encoding of a type (Zig InternPool.Key, without
/// moving the whole type graph into a pool).
pub const TypeKey = []const u8;

/// (template DeclId, canonical argument keys) -> instance DeclId
instances: HashMap(InstanceKey, DeclId),
```

`InstanceKey` is a struct with `template: DeclId` and `args: []TypeKey`, hashed
over the canonical bytes; on insert the full bytes are retained and compared, so
a hash collision cannot silently alias two instantiations. Encoding is a pure
function of the type's structure and IDs (`encodeType(t, buf)`), never of
display.

Display names for instances are generated on demand from the key and may
collide; that is fine because a display collision is a *diagnostics* problem,
not an identity problem. The `#2` suffixing disappears (or becomes purely
cosmetic in the printer).

Full `InternPool` migration (type trees interned to `u32` indices) is a
performance refactor, deliberately deferred: `TypeKey` gives correctness without
touching 20 `.struct_`/`.enum_` pattern sites again. The printer and the encoder
are the only two functions that walk a type exhaustively.

### 4.4 Aliases and re-exports

```zig
pub const Binding = struct {
    target: DeclId,
    kind: enum { direct, alias, reexport },
};
```

`@import` binds names to `Binding`; member access follows `target`; `state.exports`
stores `DeclId` per exported name. Alias chains terminate at the source
declaration, so `@import("concurrency") as conc`, a re-export, or a vendored copy
all yield the same `DeclId` and therefore the same capabilities/effects. This is
TypeScript's `resolveAlias`, and it is what makes the recorded spawn effect
survive renaming.

### 4.5 Capabilities (sendability)

Rules, in order:

1. primitives (including `u1`/`bool`), and structs/enums/arrays/tuples/unions
   whose components are sendable → sendable;
2. a shared/opaque handle type — a pointer whose provenance is runtime-owned, not
   a frame — → sendable, regardless of the pointee (phase J);
3. anything containing `*T`, `[]T`, `@func` with captures, or an unresolved
   frame-borrowing provenance → not sendable;
4. `@const`-backed strings and string literals remain allowed (I8 stopgap).

Rule 2 is what makes `struct Chan(T) { handle: Shared }` structurally sendable
without any library-specific knowledge. **Implemented (Phase J):** `Shared` is a
unit language type — a runtime-owned opaque handle, sendable by construction,
viewable as `*u8` at FFI boundaries (`Shared ⊑ *u8`, never the reverse). The
interim bootstrap recognition of `Chan` was deleted with it.

### 4.6 Effects (spawn and transfer)

- **`@spawn` is a language intrinsic.** It lowers to the compiler runtime's spawn
  entry (`llts_pool_spawn`) as a fixed constant. No extern lookup, no required
  import. `spawn_facts`, `callMaySpawn`, and reachability read the intrinsic, not a
  callee name.
- **Escaping closures are a type.** A parameter of escaping task type (working
  name `@task(): void`) says the callee may invoke the closure after it returns.
  That type — not the callee's spelling — selects heap/immortal environment
  allocation, async-callback lowering, and capture sendability. Any package's
  `go`/timer/executor extern gets identical treatment (phase J).
- **Transfers are constraints.** `Chan(T: sendable)` makes argument 0 of
  `send`/`try_send` sendable-checked at the call site because of the *type*, not
  because the method is named `send` (phase J).

**Implemented (Phase J):** every parameter declared `@task(...)` — extern,
function, method, generic, or function-value — is a task boundary by type:
its argument's captures are validated at the call site and at every other
store into an `@task` slot (annotated/rebound declarations, assignments,
struct fields, returns). `validateSpawnTask` keeps only `@spawn`'s intrinsic
signature rule (zero params, void return) plus the same capture check. The
`::send` name check is deleted; `T: sendable` on the channel type does the work.

### 4.7 Where strings are still allowed

- scope tables (`env.locals`, `env.globals`, module namespaces) — lookup by name;
- `Decl.name`, `StructDef.name` — display;
- the printer (`cleanTypeName`, `typeToString`, `@nameOf`);
- the lexer's intrinsic table.

Nothing else. In particular, "is this name already qualified?" becomes a
structured field (`Decl.parent != null`, or a `QualifiedName` record), not
`indexOf(name, "::")`.

---

## 5. `std` is optional: language primitives, not library declarations

**Requirement.** `std` is an ordinary package. A project may decline to use it,
and may obtain tasks, channels, and async from a third-party package with the
same capabilities as `std`. Concretely: no analysis may know any declaration from
`std` — or from any other package.

**Invariant S.** The compiler knows language *types* and *primitives*. It never
knows library *declarations*.

Today the coupling is real, not theoretical (rows 1–4 describe the pre-J
state; Phase J fixed all four — row 5, import precedence, remains open):

| Need | Today | Where it breaks |
|---|---|---|
| Spawning | `@spawn` searches `state.externs` for symbol `spawn` | fails with "`@spawn` requires importing std/concurrency" |
| A closure invoked after the call returns | inferred from the callee's *source name* containing `"spawn"` | any third-party `go`/timer/event-loop extern gets synchronous lowering and a dangling env |
| Channel payload transfer | callee name ends with `::send` | a third-party channel gets no sendability check |
| Shared handle is sendable | type name `concurrency.lls::Chan(` | a third-party handle is rejected; a spoof is trusted |
| `std` precedence | shipped libraries outrank declared deps | a project cannot vendor/replace `concurrency` by name |

The fix is not a better registry of `std` declarations (that was an earlier draft
of this section, and it is **rejected**: a well-known table still privileges one
package and leaves third-party async libraries unrecognizable). Each semantic
need has a **language-level** answer:

1. **`@spawn` is a true intrinsic.** It lowers to the compiler runtime symbol
   directly; it does not look up an extern, so it works with no imports at all.
   `std/concurrency`'s `spawn` becomes optional sugar, not the definition.
2. **Escaping task type.** A closure that may be invoked after the call returns
   (spawn, timer, event loop, async executor) needs a type that says so — an
   escaping function type (working name `@task(): void`). Then *any* library can
   declare `@extern "c" @func go(task: @task(): void)` and receive identical
   lowering: heap/immortal environment, sendable captures. The compiler keys off
   the *type*, not a name.
3. **`sendable` as a generic constraint.** `Chan(T: sendable)` lets *any* library
   require sendable payloads; the compiler enforces it at instantiation. This is
   a type-system constraint, not a declaration annotation. (Rust's `T: Send`,
   Swift's `Sendable`.)
4. **A shared/opaque handle type.** A handle whose provenance is runtime-owned
   (`Shared(T)` or an opaque pointer type) is sendable by construction, so
   `struct Chan(T) { handle: Shared(T) }` is structurally sendable with no marker
   and no `std` knowledge. This is the provenance work (§ phase H) narrowed to
   the case concurrency needs.
5. **Package parity.** Declared dependencies must outrank shipped libraries, so a
   project can vendor and replace `concurrency`; and a package must be able to
   ship its own native support code (the concurrency pool/channel implementation
   must not be welded into the compiler runtime for every program).

**Interim debt, explicitly scheduled for removal.** Until (2)–(4) exist, the
current checks remain (`isChannelType`, `isChannelSendMethod`, `symbol ==
"spawn"`). If they are confined to one bootstrap function, that function is
marked `TODO(phase J)` and must not grow; it is debt, not architecture. It may
not be cited as the way LLTS does sendability, and it must not appear in any new
analysis.

**Status: (2)–(4) implemented in Phase J; the debt is discharged.** The
bootstrap and every name-based check above are deleted — `src/compiler`
contains no reference to `concurrency`, `::send`, or any other package's
declarations. `@task` (2), `T: sendable` (3), and `Shared` (4) are language
types; `std/concurrency` is an ordinary consumer (`spawn(task: @task(): void)`,
`Chan(T: sendable)`, `handle: Shared`), and the third-party parity test
(`tests/fixtures/mini_async.lls`) exercises the same capabilities from a
package the compiler knows nothing about. **Open:** (5) — import precedence
for declared dependencies and the runtime split are still future work.

**Deferred, not rejected:** declaration attributes or a conformance system, as
sugar over (2)–(4) if the language ever grows traits. They would be *available to
every package equally*; nothing about them is `std`-specific.

## 5.1 Why not a well-known table

A table keyed by `DeclId` that records "this is std's `Chan`/`spawn`/`send`"
does fix the *string matching*, but it makes `std` part of the language
semantics: a third-party async library is permanently unrecognizable, `std`
becomes unremovable, and any rename of a shipped declaration becomes a semantic
change. It is the same defect at one remove. The ID substrate (§4) stands on its
own; capability and effect semantics must come from types.

---

## 6. Migration plan

Every phase leaves `zig build` and `zig build runtime-test` green. Phases A–D are
the identity workstream; E–F are concurrency semantics, registered through the
ID-keyed well-known table (no new syntax) and re-keyed onto `DeclId` in A; G–H
are follow-ons; I is the guardrail.

### Phase A — identity substrate (no behavior change)

1. Add `src/compiler/decls.zig`: `DeclId`, `Decl`, `DeclFlags`, `DeclTable`
   (`alloc`, `get`, `idByName`, `name`, flag predicates), unit tests.
2. `CompilerState` gains `decls: DeclTable`; assign a `DeclId` at every
   registration site (`decl_types.zig`, `typecheck/from_ast.zig`, `generics.zig`,
   `modules.zig`, `root.zig`). Store `DeclId` next to every existing name key;
   do **not** remove name keys yet.
3. Replace `StructId` with `DeclId` in `StructDef.id`, `FunctionDef.owner_struct`,
   and `ClosureCapture`-adjacent structures; keep a compatibility alias if it
   shrinks the diff.
4. Record `Decl.parent`/kind at module qualification time so
   `indexOf(name, "::")` checks can become structured where they are purely
   bookkeeping (`decl_types.zig`, `modules.zig`, `path.zig`, `generics.zig`).
5. Gate: build + runtime tests + the filtered native tests.

### Phase B — types carry IDs

1. Change the nominal `ir.Type` payloads to `DeclId` (4.2) in one mechanical
   pass; the compiler will enumerate every construction and match site (≈22
   constructions, ≈20 matches).
2. Fix `typeEquals` to ID equality and delete the struct/enum interchange; add a
   regression test that `@struct Foo` ≠ `@enum Foo`.
3. Add `displayName(state, DeclId)` and route every display use through it; delete
   display-string reconstruction at `codegen/emitter/unit.zig:950`,
   `typecheck/flow.zig:654,661,875,1088`, `intrinsics.zig:165`,
   `modules.zig:469,476`, `from_ast.zig:508,802`.
4. Gate: build; `--test-filter "type"` subset; native smoke (`emit-zig` on
   `examples/`); runtime tests.

### Phase C — instantiation identity

1. Implement `encodeType` + `InstanceKey` interner (4.3); delete `memoKey()` and
   `instanceName()`'s collision loop.
2. Keep `state.instances`/`instance_fns` as `DeclId`-keyed; rebuild
   `method_index` from IDs.
3. Test: two instantiation orders produce the same IDs and the same emitted
   program; distinct args that display alike (`a.lls::T`, `b.lls::T`) get
   distinct IDs and distinct diagnostics without order dependence.

### Phase D — resolution by scope, not suffix

1. Introduce per-module namespaces (`DeclId` by short name) and resolve
   unqualified identifiers through lexical scopes → module namespace → prelude;
   ambiguity is a compile error, never a tie-break.
2. Delete `uniqueSuffixKey()` and the suffix scan in `reachability.zig`;
   replace `moduleOfFuncName()` with a stored `Decl.parent`.
3. `state.functions`, `state.structs` etc. become ID-keyed; the name maps remain
   only inside namespaces.
4. Test: two modules defining `parse`; unqualified use is diagnosed, qualified
   use binds correctly; adding a module cannot change an existing binding.

### Phase E — capability (sendability), interim

1. Keep behavior; confine the `Chan` recognition to one bootstrap that stores its
   `DeclId` (instances inherit through `decl.template`) and mark that function
   `TODO(phase J)`. Do not extend it and do not cite it as the model.
2. Delete `isChannelSendMethod()` only when the `sendable` constraint (J2)
   replaces it; until then leave the existing check in place.
3. Tests: spoofed `Chan` (not sendable), vendored/aliased std (still sendable and
   still checked), wrapper struct composition, `Chan(i64)` round-trip.

### Phase F — spawn, interim

1. Make `@spawn` lower to the runtime symbol constant (`llts_pool_spawn`) with no
   extern lookup, so it works in a file with **no imports**. This alone removes
   the `std` dependency for spawning.
2. Gate capture validation on the intrinsic itself, not on a callee name.
3. Leave the remaining `source_name` async-lowering heuristic marked
   `TODO(phase J)`; J replaces it with the escaping task type.
4. Tests: `@spawn` with no `@import`; renamed/re-exported spawn extern still gets
   capture checks and loop rewind protection; an unrelated C symbol named `spawn`
   is an ordinary call.

### Phase J — `std` optional parity (language primitives)

**Status:** items 1–3 implemented (the `registerWellKnownDecls` bootstrap is
deleted; capabilities come from `@task`, `sendable`, and `Shared`).
Items 4–5 remain open.

1. **Escaping task type.** A distinct function type (working name
   `@task(): void`) meaning "may be invoked after the call returns". Heap/immortal
   environment, sendable captures; it — not a name — drives async-callback
   lowering and task validation for any callee.
2. **`sendable` generic constraint.** `Chan(T: sendable)` enforced at
   instantiation, usable by any package. Replaces the `::send` check.
3. **Shared/opaque handle type.** Runtime-owned provenance, sendable by
   construction; `Chan` uses it; deletes the phase E interim bootstrap.
4. **Import parity.** Declared dependencies outrank shipped libraries so a project
   can vendor and replace `concurrency`; verify no compiler path assumes `std`
   exists.
5. **Runtime split.** `chan`/`pool` leave the always-linked runtime; a package can
   ship its own native support code (extend `llts.mod`). The compiler runtime keeps
   only language essentials (traps, allocation, print, threads).
6. Tests: concurrency examples compiled with `std` removed and with a vendored
   `concurrency` under another name; a third-party task/channel built only on
   language primitives; `@spawn` in a file with no imports.

### Phase G — per-node facts

Add a node-keyed fact store (TS `NodeLinks`) for inferred expression types,
resolved symbols, and closure registration; make `recordExprType` idempotent by
construction. Removes the "infer twice → duplicate closure id" class of bug and
the `type_ir_of_results.get(..) orelse infer(..)` workarounds.

### Phase H — provenance (separate workstream)

Add a type-level provenance/ownership qualifier (immortal/owned vs frame-borrow)
so runtime strings and owned buffers are sendable; delete `isSendableNode`'s
literal/`@const` exemptions. Until then those exemptions are documented
stopgaps, not the model.

### Phase I — guardrails

1. `tests/identity_lint.zig` (or a build step) scans `src/compiler` for the
   forbidden patterns — `eql/endsWith/indexOf` against `symbol`, `source_name`,
   type/decl name maps — with an allowlist for the lexer's intrinsic table,
   display code, and scope tables. Same spirit as AGENTS §5.
2. Add invariant notes to `.agents/AGENTS.md` §5: semantic decisions never
   parse mangled names; new facts go on the declaration.
3. A "vendored std" test: copy `std/concurrency` under a different package name,
   rewrite the import, and compile the concurrency examples.

---

## 7. Test strategy

Fast, targeted, per the repo's rule (the full suite is too slow locally):

- unit tests for `DeclTable`, `instanceKey`, `encodeType`, `typeEquals`;
- compile-fail fixtures with `# expect:` diagnostics:
  - `identity_spoofed_chan.lls` — user type named `Chan` in a `concurrency`
    module is not sendable;
  - `identity_same_name_modules.lls` — ambiguous unqualified call is an error;
  - `identity_struct_enum.lls` — struct and enum with one spelling do not unify;
  - existing spawn/channel fixtures must keep their existing messages;
- positive fixtures: aliased import, re-export, vendored concurrency, wrapper
  struct, `Chan(i64)` send/recv, marked spawn extern with a non-sendable capture
  (must fail) and a sendable one (must pass);
- determinism: compile the same program twice with different reachability
  filters; emitted Zig must be byte-identical;
- std-optional: `@spawn` in a file with no imports; a copy of `std/concurrency`
  vendored under another package name and used by bare import; a mock third-party
  task/channel library built only on the language primitives (phase J); build with
  `std` absent from the sysroot;
- performance: record a baseline `llts build examples/…` wall time before phase B
  and compare after each phase.

---

## 8. Risks and open questions

1. **`typeEquals` interchange may be load-bearing.** `@struct`/`@enum` unification
   could be depended on by flow/matching code. Fix it in B with dedicated tests;
   if something breaks, the break is a real nominal-type bug, not a reason to
   restore the string compare.
2. **`StructId` is currently per-spelling.** Replacing it with a template-linked
   `DeclId` changes `owner_struct` and closure/capture bookkeeping; do it in A,
   before capability flags depend on it.
3. **`exports` is a name set.** Re-keying to `DeclId` touches module loading;
   phase D must preserve `pub` visibility semantics exactly.
4. **Display is user-visible.** Names in diagnostics must not change gratuitously;
   the printer must reproduce today's spellings (including `#N` only if needed
   for readability, never for identity).
5. **Instances and reachability.** Typecheck-reachable-only filtering must not
   change identity (phase C test with both orders).
6. **LSP.** The language server may typecheck different subsets; identity must be
   compile-invariant, not request-order-invariant only. The determinism test
   covers the build; the LSP uses the same state, so the fix applies.
7. **Deferred:** full `InternPool`-style type interning (perf), provenance (H),
   a real conformance/trait system (future; `DeclFlags` is the seed).
8. **`std`-optional parity is a language requirement, not a cleanup.** A
   library-specific well-known table would re-create the defect at one remove.
   The interim bootstrap in E must stay single, marked, and be deleted by J.
9. **Package-native support code** is the riskiest part of J: today `llts.mod`
   only lists path deps, so a third-party async library cannot ship a pool,
   netpoller, or coroutine runtime. Extending the manifest (and the link step) is
   required for "bring your own async library", not optional polish.

---

## 9. Definition of done

- [ ] No `.struct_`/`.enum_`/`.defined`/`.error_set` payload is a display string.
- [ ] `typeEquals` is ID equality; struct and enum never unify.
- [ ] No generic instance key or callable name is derived from a display string.
- [ ] No call target is resolved by suffix or shortest-prefix heuristics.
- [ ] No sendability/spawn decision reads a type name, symbol, or file path.
- [ ] `@spawn` compiles in a file with no imports; `std` is not required.
- [ ] Sendability follows a shared/opaque handle type and a `sendable` constraint,
      not a declaration table.
- [ ] The spawn effect survives rename, alias, re-export, and vendoring — for a
      third-party task library as well as `std`.
- [ ] A user type spelled `concurrency.lls::Chan(...)` is not trusted.
- [ ] Declared dependencies can replace a shipped library by name.
- [ ] The compiler runtime contains no std concurrency implementation.
- [ ] The identity lint passes; no new name-based semantic checks exist.
- [ ] `zig build`, `zig build runtime-test`, and the targeted native/fixture
      tests pass with deterministic output.

---

## Appendix A — disposition summary

| Site | Phase | Action |
|---|---|---|
| `analyze/sendability.zig` `isChannelType` | E→J | interim: single bootstrap `TODO(J)`; deleted by the shared-handle type |
| `analyze/sendability.zig` `isSendableNode` | H | delete after provenance; keep as documented stopgap |
| `typecheck/root.zig` `isChannelSendMethod` | J | delete; `sendable` constraint on `Chan(T)` |
| `typecheck/root.zig` `validateSpawnTask` gating | F→J | gate on the intrinsic; escaping task type replaces the heuristic |
| `typecheck/root.zig` `moduleOfFuncName` | D | `Decl.parent` |
| `analyze/spawn_facts.zig` symbol check | F | intrinsic, over `DeclId` call edges |
| `codegen/emitter/stmt.zig` `callMaySpawn` | F | intrinsic + task type |
| `codegen/emitter/expr.zig` spawn lookup + `source_name` | F→J | runtime constant; task type drives callback lowering |
| `intrinsics.zig` spawn extern lookup | F | delete; intrinsic lowers directly |
| `reachability.zig` spawn lookup + suffix scan | D/F | intrinsic; scope resolution |
| `src/package/resolve.zig` shipped-lib precedence | J | declared deps first |
| `src/runtime/root.zig` chan/pool retention | J | split out of the always-linked runtime |
| `typecheck/ir.zig` `typeEquals` | B | ID equality |
| `generics.zig` `memoKey`, `instanceName` | C | canonical instance key |
| `typecheck/from_ast.zig` `uniqueSuffixKey` | D | scope resolution |
| `path.zig`, `decl_types.zig`, `modules.zig` `::` checks | A/D | structured decl parent |
| `state.zig` name maps | A/D | ID maps + namespaces |
| `root.zig` `symbol == "main"` | F (optional) | `@entry` flag |
| intrinsic-name comparisons | — | keep (grammar) |
| display/`@nameOf`/diagnostics | — | keep (one-way printer) |
| scope tables | — | keep (name lookup is the operation) |

## Appendix B — prior art index

| Concern | TSC | Rust | Swift | Zig |
|---|---|---|---|---|
| Decl identity | `Symbol`/`Symbol.id` | `DefId` | `ValueDecl*` | `Decl.Index` |
| Type identity | `Type.id`, `getTypeId` | `Ty` w/ `DefId` | canonical `TypeBase*` | `InternPool.Index` |
| Instantiation cache | `(target id, arg ids)` | `GenericArgs` | `BoundGenericType` uniquing | `InternPool.Key` |
| Alias → target | `resolveAlias` | name res → `DefId` | import binding | `@import` decl |
| Capability | — | `Send`/`Sync`, `unsafe impl` | `Sendable`, `@unchecked` | — |
| Per-node facts | `NodeLinks`/`SymbolLinks` | `TypeckResults` | request-evaluator | — |
| Display is output-only | `symbolToString` | `def_path_str` | `printType` | `typeName` |
