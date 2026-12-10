# User-Defined Types

LLTS supports several mechanisms for defining custom data types: nominal structs, enumerations, closed error sets, distinct nominal types, and transparent aliases.

---

## 1. Struct Declarations (`@struct`)

Structs are nominal aggregate data types that group named fields and associate methods with an explicit memory layout.

### Declaration and Instantiation

A struct declaration is nominal and is not terminated by a semicolon. Fields are declared with `name: type;`.

```lls
@struct Point {
    x: f64;
    y: f64;
}
```

### Field Modifiers & Defaults

Struct fields support optional `pub` visibility, `readonly` immutability, and explicit compile-time default values. Modifiers may combine (`pub readonly stamp: i64`).

```lls
pub @struct Account {
    pub id: i64;                 # readable/writable from outside this struct
    balance: f64 = 0.0;          # struct-private; default applies when omitted
    readonly created_at: i64;    # set in the initializer; never reassigned
    pub readonly stamp: i64;     # public to read, still not reassignable
    email: ?string = null;       # nullable with explicit null default
    tag: ?string;                # nullable, required (no implicit null)
}
```

#### `pub` on the type vs on a field

- **`pub @struct Name`** exports the type from the module so importers can name it (`m.Account`).
- **Field `pub`** controls **field access** (read and assign through `.field`) from anywhere outside the declaring struct. Fields are struct-private by default.
- Inside the declaring struct's own body, every field is fully accessible regardless of `pub`. Same-module code is *not* exempt: a free function in the same file cannot reach a private field, and neither can another struct declared beside it.

#### Field behavior

For a struct `Account`:

| Action | `pub` field | private field |
| --- | --- | --- |
| Read `a.id` / `a.secret` | allowed | allowed only inside `Account`'s body; error elsewhere: `Field 'secret' is private to struct 'Account'` |
| Assign `a.id = …` / `a.secret = …` | allowed (unless also `readonly`) | error (same private diagnostic) |
| Set in a literal `Account { secret: 9 }` | allowed | error (same private diagnostic) |
| Omit in a literal (even with a default) / `@zeroed(Account)` | allowed | error: construct via a `static` factory declared in `Account` |
| Call a method that reads a private field | allowed | allowed — the method is inside the declaring struct |

Privacy gates **dot access**, **initializer keys**, and **construction** that would populate private state (omitted defaults or `@zeroed`), wherever the code is written. Encapsulation: omit field `pub`, expose `pub` instance methods and/or `static` factories, and construct private state only inside the struct body.

#### `readonly`

- A `readonly` field must be set in the struct initializer (or via a default).
- After construction, **any** assignment is rejected — including from methods of the same struct (`Cannot assign to readonly field '…'`). There is no “writable from methods” escape hatch.
- `pub readonly` is readable across modules but still not assignable after init.

#### Defaults (`= expr`)

- Omitted fields with a compile-time constant default are filled in. The default expression must be constant (`Default expression must be constant`).
- Nullable fields (`?T`) do **not** imply a `null` default. Omit them only with an explicit `= null` (or other) default; otherwise the initializer must supply the field (`Missing required field '…'`).

LLTS provides two idiomatic ways to instantiate a struct:

1. **Inferred binding with named constructor:**
   Omit the variable type annotation and explicitly name the struct on the literal constructor. The binding's type is inferred from the expression:
   ```lls
   $a = Point { x: 3.0, y: 4.0 };
   ```

2. **Annotated binding with target-typed literal:**
   Annotate the variable binding explicitly and use a bare struct literal `{ ... }` without repeating the type name. The compiler uses target typing to instantiate the nominal struct:
   ```lls
   $b: Point = { x: 3.0, y: 4.0 };
   ```
   Target typing also applies when returning a struct from a function:
   ```lls
   @func origin(): Point {
       return { x: 0.0, y: 0.0 };
   }
   ```

#### Avoiding "Double Typing"

Repeating the type on both the binding and the constructor is discouraged:

```lls
# Bad: redundant double typing
# $c: Point = Point { x: 3.0, y: 4.0 };
```

While grammatically accepted by the parser, double typing is redundant boilerplate. It adds visual clutter without providing any extra safety or semantic information over the two idiomatic forms above. Always prefer either an inferred binding with a named constructor (`$a = Point { ... }`) or an annotated binding with a bare literal (`$b: Point = { ... }`).

> [!NOTE]
> **Target-Typing vs. Assigning a Shape:** Writing `$b: Point = { x: 3.0, y: 4.0 };` is **not** assigning a structural shape to a nominal struct. The bare literal `{ ... }` has no independent type; the compiler uses contextual target typing to instantiate `Point` directly. In contrast, assigning an already-inferred shape value to a struct (`$s = { x: 3.0, y: 4.0 }; $p: Point = s;`) is strictly forbidden and rejected at compile time. See [Structs vs. Shapes](structs-vs-shapes.md#target-typed-literals-vs-shape-value-assignment) for details.

### Methods & Receiver Semantics

Methods are declared inside the `@struct` body with `@func`. Instance methods are **module-private by default**; mark them `pub` for cross-module calls. Modifier order is optional `pub`, optional `static`, then `@func`. **`static` methods are always public** — write `static @func` (a leading `pub` is redundant).

1. **Default receiver (`self`):** An unannotated `self` is a pointer receiver (`*StructName`). Reads go through the caller's instance, and writes mutate it in place — the same as spelling `self: *StructName`:
   ```lls
   pub @func len(self): f64 {
       return (self.x * self.x + self.y * self.y) ** 0.5;
   }
   ```

2. **Explicit pointer receiver (`self: *StructName`):** Identical to the default; writing it out documents in-place mutation of non-`readonly` fields:
   ```lls
   pub @func translate(self: *Point, dx: f64, dy: f64) {
       self.x = self.x + dx;
       self.y = self.y + dy;
   }
   ```
   Assigning a `readonly` field through `self` is still a compile error.

3. **Value receiver (`self: StructName`):** The struct is copied onto the callee's frame, so reads and writes leave the caller's value untouched:
   ```lls
   pub @func offset(self: Point, dx: f64): Point {
       return Point { x: self.x + dx, y: self.y };
   }
   ```

4. **Static / associated (`static @func`):** A type-level constructor or helper — always cross-module visible. Call it on the type, not a value — including generic instances. `self` is not allowed on static methods:
   ```lls
   static @func init(a: Allocator): List(T) {
       return List(T){ allocator: a };
   }
   # …
   $xs = List(i64).init(arena.allocator());
   ```

`self` may be omitted from a non-static method’s parameter list when the body does not need the receiver; there is no implicit `self` binding. Instance methods may call static methods on the type (`Point.origin()`).

Methods may read private fields freely: their bodies are part of the declaring struct. That is the usual way to expose controlled access without making the field `pub`. Private *instance* helpers (omit `pub`) stay callable only from inside the same struct — same-module free functions cannot call them; there is no private `static`.

### Method Invocation

Value and pointer methods use identical dot syntax on a value (`.`):

```lls
$p = Point { x: 0.0, y: 0.0 };
p.translate(5.0, 10.0); # Automatically passes &p for pointer receiver
print(p.len());
```

Static methods use the same dot syntax on the **type**:

```lls
$xs = List(i64).init(a);
```

---

## 2. Enumerations (`@enum`)

Enumerations define closed sets of named variants. By default, variants are integer-backed and auto-increment starting from `0`.

### Standard Enums
```lls
@enum Status {
    Pending,   # 0
    Active,    # 1
    Completed, # 2
}

$s: Status = Status.Active;
print(s); # 1
```

### Explicit Discriminants
Enum variants can also be assigned explicit integer or string values:

```lls
@enum HttpCode {
    Ok = 200,
    NotFound = 404,
    ServerError = 500,
}

@enum Action {
    Start = "START",
    Stop = "STOP",
}
```

- Variants are accessed using `EnumName.Variant`.
- Enums compare equal to their discriminant values and work seamlessly in `@switch` expressions.

---

## 3. Closed Error Sets (`@error`)

Typed error sets declare closed categories of error conditions:

```lls
@error FileError {
    NotFound,
    PermissionDenied,
    DiskFull,
}
```

### Usage in Error Unions
Error set members are returned as error values and unwrap through error unions:

```lls
@func open_file(path: string): string | FileError {
    @if (path == "") {
        return FileError.NotFound;
    }
    return "contents";
}

$res = open_file("");
@if (@isError(res)) {
    print("Encountered error:", res);
}
```

- Error sets are nominal and separate from dynamic string errors created via `error("message")`.
- Multiple error sets can be combined into a merged error set using the intersection operator `&` (`FileError & NetError`).

---

## 4. Distinct Nominal Types (`@type`)

The `@type` directive creates a **Go-style nominal, distinct type** based on an underlying type:

```lls
@type UserId = i64;
@type AccountId = i64;
```

### Non-Interchangeability
Although `UserId` and `AccountId` both share `i64` as their underlying storage representation, they are strictly distinct types. The compiler forbids assigning one to the other:

```lls
$u: UserId = @as(UserId, 100);
# $a: AccountId = u; # Compile Error: UserId is not assignable to AccountId
```

### Conversion Sugar
Converting between distinct types or from the underlying type uses either `@as` or constructor call sugar:

```lls
# Using @as
$uid = @as(UserId, 42);

# Using constructor sugar T(x)
$acc = AccountId(42);
```

### Nominal Shapes
`@type` can also bind an anonymous structural shape into a named type:

```lls
@type Vector3 = { x: f64; y: f64; z: f64; };

$v: Vector3 = Vector3 { x: 1.0, y: 2.0, z: 3.0 };
```

The name is nominal — `Vector3` and another named shape with the same fields
are different types — but the underlying shape still participates in structural
assignability with anonymous shapes. A named shape can be passed where an
anonymous shape is expected, and an anonymous shape literal can initialize a
named shape. The native backend currently requires the exact emitted layout
type, so named-shape ↔ anonymous-shape conversions may typecheck while being
rejected during native lowering. See
[Structs vs. Shapes](structs-vs-shapes.md) for the full rules and compatibility
matrix.

---

## 5. Transparent Type Aliases (`@alias`)

The `@alias` directive creates a **transparent type alias**. Unlike `@type`, an alias does not create a new type identity — it is completely interchangeable with the underlying type:

```lls
@alias Int = i64;
@alias Callback = @func(i64): void;

$n: Int = 100; # Exactly equivalent to $n: i64 = 100;
$m: i64 = n;   # Valid: Int and i64 are identical
```

### When to Use `@type` vs `@alias`

| Feature | `@type Name = T;` | `@alias Name = T;` |
| :--- | :--- | :--- |
| **Identity** | Nominal, distinct type | Transparent synonym |
| **Assignability** | Only assignable to same `@type` | Freely assignable to/from `T` |
| **Safety** | Prevents mixing IDs, units, currencies | Convenience and readability |
| **Constructor Sugar** | `Name(val)` supported | Not applicable |
