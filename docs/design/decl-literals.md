# Design: Target-Typed Declaration Literals (`::name`)

Status: proposed design note. Not scheduled or implemented.

Goal: add a short form for names that live in a type — enum variants, error
set members, struct constants, and static functions — when the type is
already known from the context. The idea is the same as Zig's decl literals
(`.zero`, `.init()`), but the syntax is different.

---

## 1. TL;DR

1. Write `::name` or `::name(args)`. The leading `::` means "look this name
   up in the type that the context expects".
2. It removes double typing:
   `$v: Vec2 = Vec2.zero;` becomes `$v: Vec2 = ::zero;`.
3. It works only where the compiler knows the target type: annotated
   declarations, assignments, call arguments, return values, struct field
   values, `@as`, and optional targets.
4. With no target type, it is a compile error. There is no implicit fallback
   to module scope or local scope.
5. Estimated work: about 1–1.5 hours for the core, plus docs and tests.

---

## 2. Motivation

LLTS already has target typing for bare struct literals:

```lls
$b: Point = { x: 3.0, y: 4.0 };
```

But named type members still need the type name twice, or a longer path:

```lls
$v: Vec2 = Vec2.zero;
$w: Vec2 = Vec2.init(1.0, 2.0);
set(Level.Low);
```

The type on the left and the type on the right are the same information.
`::name` removes the repetition and keeps the change small and local.

The alternative `<-name` was considered. It reads well, but it can clash with
Go-style channel receive (`<-ch`) if LLTS adds that syntax later. `::` has no
such clash.

---

## 3. Syntax

```
decl_lit := "::" IDENT ( "(" arg_list? ")" )?
```

Examples:

```lls
@struct Vec2 {
    x: f64;
    y: f64;
    pub const zero: Vec2 = { x: 0.0, y: 0.0 };
    static @func init(x: f64, y: f64): Vec2 { return { x: x, y: y }; }
}

@enum Level { Low, High }
@error NetError { Timeout, Closed }

$v: Vec2 = ::zero;             # Vec2.zero
$w: Vec2 = ::init(1.0, 2.0);   # Vec2.init(1.0, 2.0)
set(::Low);                    # Level.Low
$e: NetError = ::Timeout;      # NetError.Timeout
```

`::name` is an expression, not a declaration. It can appear anywhere the
target type is known and a value of that type is valid.

---

## 4. Resolution Rule

The typechecker resolves `::name` against the **contextual target type**:

1. Peel `?T` to `T` when the context is an optional. `$v: ?Vec2 = ::zero;`
   means `Vec2.zero`.
2. Look for `name` in this order:
   - **Enum:** a variant of the enum. The result is the enum value
     (`Level.Low`).
   - **Error set:** a member of the closed error set.
   - **Struct:** a `pub const` declaration, or a `static @func`. A static
     function must be called: `::init(...)`. A constant must not be called.
3. If the name is found in more than one place, that is an error.
4. If the name is not found, report: `Type 'Vec2' has no declaration 'zero'`.
5. If there is no target type, report:
   `Cannot infer the type of '::zero'; add a type annotation`.

Visibility follows existing rules: `pub const` is visible from outside the
struct; a private constant is visible only inside the struct body. Static
functions are always public.

A union target (`A | B`) is rejected at first, unless a future rule can pick
one arm without ambiguity. Users can write the type explicitly for that case.

---

## 5. Supported Contexts

| Context | Example | Target type comes from |
| --- | --- | --- |
| Annotated declaration | `$v: Vec2 = ::zero;` | the annotation |
| Assignment | `p = ::zero;` | the variable or field type |
| Call argument | `set(::Low);` | the parameter type |
| Return | `return ::zero;` | the function return type |
| Struct field value | `Line { start: ::zero, end: ::top };` | the field type |
| `@as` | `@as(Vec2, ::zero);` | the explicit type |
| Optional target | `$v: ?Vec2 = ::zero;` | payload of `?T` |

`::init(...)` also works in these contexts. The arguments are checked against
the static function signature, and the result has the target type.

Module-level constants need an explicit type for the same reason:
`pub const zero: Vec2 = ::zero;` cannot work, because `::zero` refers to
`Vec2.zero` and the type is not known yet.

---

## 6. What Changes

| Area | Change |
| --- | --- |
| Scanner | Add a `::` token. `:` and `:` `:` must not be confused. |
| AST | Add a `decl_lit` expression node: `{ name, args }`. |
| Parser | Parse `::name` and optional call arguments. |
| Typecheck | Add `resolveDeclLit` and hook it into the contextual paths. |
| Emitter | Print the resolved form: `Vec2.zero`, `Vec2.init(...)`, `Level.Low`. |
| Errors | Add the two diagnostics in §4. |
| Docs | Add a short section to `docs/types/user-defined.md` and the tour. |
| Tests | Parser tests, positive typecheck tests, and error tests. |

The typechecker today has no general "expected type" parameter. It passes the
target type only at the sites in §5. The resolver therefore runs inside
`requireAssignFrom` (which already receives the expected type and the source
node) and inside the target-typed literal path. This keeps the change small.

The emitter does not re-infer types. It uses the type recorded by typecheck,
so `::zero` lowers to the same output as `Vec2.zero`.

---

## 7. Rejected Alternatives

- **Bare name (`$v: Vec2 = zero;`):** shortest, but needs a fallback rule
  when a local variable, global, or module alias has the same name. That
  makes name lookup less predictable.
- **`<-name`:** clear reading ("take from the target type"), but it can clash
  with Go-style channel receive (`<-ch`). Choosing it would force LLTS to
  give up that channel syntax.
- **Keyword form (`of zero`):** explicit but wordier than the syntax it
  replaces.

---

## 8. Open Questions

1. Should `@enum` variants created by `::name` be allowed in `@switch`
   patterns? They are constants, so they should be.
2. Should a struct constant be allowed without a call when the target is a
   function pointer type? Keep it rejected at first.
3. Should the formatter and LSP completion suggest `::name` in typed
   positions? This can come after the core works.
