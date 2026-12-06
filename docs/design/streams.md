# Design: Byte-stream interfaces (Reader / Writer / …)

Status: implementing. Covers `std/io` stream shapes (`Reader`, `Writer`,
`Flusher`, `Seeker`, `Closer`), `IoError`, File/Buffer/Discard adaptors, and
the consumers that sit on them (`std/fmt` Writer entry points, `std/log`).
Native backend only, like the rest of the standard library.

Goal: one runtime-dispatch model for byte streams, matching
[`Allocator`](allocators.md): opaque `ctx` + top-level function pointers, one
named shape per capability. Consumers take interfaces, never a concrete `File`
alone.

---

## 1. TL;DR

1. **Streams deal in bytes.** `Writer.write` takes `string` (const bytes);
   `Reader.read` fills `[]u8`. Partial transfers are normal.
2. **The interface is a shape, not a trait or a generic.** Each capability is
   its own named shape (`Writer`, `Reader`, …) with `ctx: *u8` and one
   function-typed field. No monomorphized writer types.
3. **Errors are a closed `IoError` set** carried through the vtable as a real
   error union (`T | IoError`), not collapsed to `null`. File/socket thunks map
   `core.SyscallError` via `from_sys`.
4. **Composition is by value.** A type exposes `writer()` / `reader()` /
   `flusher()` / `seeker()` / `closer()` factories that share one `ctx`. There
   is no fat ReadWriteCloser mega-shape in v1.
5. **Helpers live outside the vtable.** `puts`, `copy`, `read_exact`, `read_all`,
   and `read_line` are module functions that loop the primitive slots.

Module layout (mirror `std/mem`):

* `std/io.lls` — facade (type aliases, thin forwards, `stdin`/`stdout`/`stderr`, `open` / `create`)
* `std/io/stream.lls` — shapes, `IoError`, `puts` / `copy` / `read_exact` / `read_all` / `read_line`
* `std/io/file.lls` — `File`, path open/create, `Stdin`/`Stdout`/`Stderr`, `print` / `println`
* `std/io/buffered.lls` — buffered `Writer` / `Reader` adapters over caller-owned scratch (`io.buffered`, not `io.buf`, to avoid clashing with local `$buf`)
* `std/io/fixed.lls` — `FixedWriter` over a fixed caller-owned slice
* `std/io/discard.lls` — discarding `Writer`, noop `Flusher`, shared dummy `ctx`
* `std/io/bytes.lls` — `BytesReader`

---

## 2. Language constraints that shaped this design

| Constraint | Consequence |
|---|---|
| No generics / `anytype` static dispatch | One runtime shape per capability, like `Allocator` |
| Function-typed fields must be top-level (or trampolined) functions | Implementors expose top-level thunks; methods only wrap factories |
| Void through a function-typed field was historically broken on native | Flusher/Closer use `void \| IoError`; codegen must support error-union (incl. void success) field calls |
| `Allocator` kept `null` for failures until vtables could carry errors | Streams are the first vtable to speak a typed error set |
| No `@alias` of an error set into call-site unions | Spell `IoError` at each signature |
| Frame-local aggregates + escape analysis | An interface value must not outlive the concrete state behind `ctx` |

---

## 3. `IoError`

```llts
pub @error IoError {
    EndOfStream,
    OutOfMemory,
    AccessDenied,
    AlreadyExists,
    BadFileDescriptor,
    BrokenPipe,
    Busy,
    FileNotFound,
    FileTooLarge,
    InputOutput,
    Interrupted,
    InvalidArgument,
    IsDirectory,
    NameTooLong,
    NoSpace,
    NotADirectory,
    NotTerminal,
    Overflow,
    PermissionDenied,
    ProcessNotFound,
    ReadOnlyFileSystem,
    TimedOut,
    TooManyOpenFiles,
    TooManySymbolicLinks,
    WouldBlock,
    Unknown,
}
```

* `EndOfStream` is for helpers that demand a full fill (`read_exact`). A plain
  `read` that returns `0` is EOF success, not an error.
* `from_sys(e: core.SyscallError): IoError` maps syscall failures. Buffer OOM
  becomes `OutOfMemory`. Infallible sinks never take the error arm.

---

## 4. The five shapes

```llts
pub @type Writer = {
    ctx: *u8;
    write: @func(*u8, string): usize | IoError;  # may be short
};

pub @type Reader = {
    ctx: *u8;
    read: @func(*u8, []u8): usize | IoError;     # 0 = EOF
};

pub @type Flusher = {
    ctx: *u8;
    flush: @func(*u8): void | IoError;
};

pub @type Seeker = {
    ctx: *u8;
    seek: @func(*u8, i64, SeekWhence): i64 | IoError;
};

pub @type Closer = {
    ctx: *u8;
    close: @func(*u8): void | IoError;
};
```

Contracts:

* `write` may return fewer bytes than requested. `puts` loops until complete or
  error. A `0`-byte success on a non-empty input is treated as `InputOutput` by
  `puts` (stuck sink).
* `read` returns the number of bytes placed in the buffer. `0` means end of
  stream. Short reads are normal.
* `flush` pushes buffered output. Unbuffered sinks succeed as a no-op.
* `seek` uses `SeekWhence` (`Set` / `Current` / `End`), same meanings as
  `lseek`. Returns the resulting absolute offset.
* `close` releases the underlying resource. Calling other slots after `close`
  is undefined. Loggers that share stderr do not expose a `Closer`.

`ctx_ref` recovers typed state the same way as `std/mem/alloc.ctx_ref`.

---

## 5. Helpers

| Helper | Role |
|---|---|
| `puts(w, data)` | Loop `write` until `data` is fully sent |
| `write_byte(w, b)` | One-byte `puts` |
| `read_exact(r, buf)` | Fill `buf` or return `EndOfStream` |
| `copy(dst, src)` | Pipe `src` into `dst` until EOF; return bytes copied |

---

## 6. First implementors

| Implementor | Interfaces | Notes |
|---|---|---|
| `File` | all five | Path helpers `open` / `create` / `open_append` / `open_flags` return `File \| IoError` |
| `Stdin` / `Stdout` / `Stderr` | Reader / Writer+Flusher / Writer+Flusher | Separate types so `io.stderr.writer()` works on const globals via fixed-fd thunks; no closer |
| `Buffer` | Writer (+ BytesReader over `str`) | OOM → `OutOfMemory` |
| `BufWriter` / `BufReader` | Writer+Flusher / Reader | Caller-owned scratch slice; flush drains to the inner `Writer` |
| `Discard` | Writer (+ noop Flusher) | Always succeeds; ignores bytes |
| `FixedWriter` | Writer | Fills a fixed `[]u8`; `NoSpace` when full |
| `BytesReader` | Reader | Cursor over a `string`; caller owns the struct |

Sockets reuse the same thunk style afterward.

---

## 7. Downstream consumers

1. **`std/fmt`** — Writer-oriented `str` / `int` / … alongside Buffer; Buffer
   path can go through `buffer.writer()`.
2. **`std/log`** — `Logger` holds a `Writer` and optional `Flusher`. Default
   sink is stderr's writer. Level helpers may swallow write errors at the log
   API edge; the sink itself stays fallible.
3. **`std/slog`** — structured fields render into the same `Writer`
   (`Logger` + `Record` builder, logfmt-ish `key=value` lines; see `std/slog.lls`).
4. **Encoders / protocols** — emit via `Writer`, parse via `Reader`.

---

## 8. Settled questions

1. **Error set** — shared `IoError` in `std/io`, not raw `SyscallError` and not
   open `anyerror`.
2. **EOF** — `read` → `0`; `EndOfStream` only from exact-fill helpers.
3. **Partial writes** — allowed on `write`; `puts` demands completeness.
4. **No mega-shape** — compose capabilities by taking multiple interface values.
5. **Allocator errors stay `null` for now** — streams prove typed vtable errors;
   migrating `Allocator` is a separate follow-up.

---

## 9. Compiler gate

Before merging stream modules, a native test must construct a mini `Writer`
shape, call `write` through the function-typed field, and `?`-propagate
`IoError` (including a `void | IoError` flush path). Fix emitter/typecheck if
that fails; do not paper over it with null-collapse in the stdlib.
