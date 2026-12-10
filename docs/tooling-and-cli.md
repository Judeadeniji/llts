# Tooling & CLI Reference

LLTS provides a comprehensive developer toolchain consisting of the primary command-line interface (`llts`), a language server protocol daemon (`llts-lsp`), and an official Tree-sitter parser grammar (`tree-sitter-llts`).

---

## The `llts` CLI

The `llts` binary operates as both a just-in-time runner and an optimizing compiler.

```text
Usage:
  llts [flags]
  llts <command> [flags] [arguments]

Commands:
  run        Compile and run an LLTS source file natively
  build      Compile source to a native binary
  emit-zig   Emit generated runtime-driving Zig source
  init       Create a starter llts.mod package manifest
  version    Show compiler version
```

---

## Commands & Workflows

### 1. `llts run`

Runs a program directly. It compiles ahead-of-time to a temporary native binary, executes it with the provided arguments, and cleans up automatically.

```bash
# Compile and run as a native binary
llts run src/main.lls

# Run with script arguments
llts run src/main.lls arg1 arg2 42

# Run with ReleaseFast optimizations
llts run -O ReleaseFast src/main.lls

# Hide stage timings
llts run -q src/main.lls

# Evaluate code directly without creating a file
llts -e 'print("Hello, world!")'
llts run -e 'print(1 + 2)'
```

`llts run` / `llts build` print stage progress on stderr by default. On a TTY each stage shows a live elapsed timer from `0` (rewritten in place), then a checkmark when it finishes. `llts build` keeps the per-stage rows. `llts run` shows those rows while compiling, then on a TTY collapses them into one `✓ compiled` line (with a timing breakdown) before the binary starts; program I/O is framed with blank lines, `… running` clears on first output, and only `✓ ran in …` remains afterward (no `✓ running` row). Non-TTY/CI leaves the stage rows expanded. Pass `--quiet` / `-q` to silence progress; diagnostics and program I/O are unchanged.

```text
llts · main.lls
  ✓ scanning      0.8ms
  ✓ parsing       2.1ms
  ✓ analyzing      45ms
  ✓ emitting       12ms
  ✓ compiling     890ms
✓ built in 950ms
```

```text
llts · hello-world.lls
  ✓ compiled  16.3s  (scan 52.7ms · parse 52.6ms · analyze 11.96s · emit 1.11s · compile 3.18s)

INFO: hello, builder=11

✓ ran in 18.15s
```

> [!NOTE]
> Positional arguments after the file name are forwarded directly to the script when executing via `llts run`. Read them with `std/process`: `process.args()` returns the argument vector including `argv[0]` (the running binary), and `process.env("NAME")` / `process.env_or("NAME", default)` read the environment. `argv[0]` is the compiled binary path, which differs from the `.lls` path under `llts run`.

---

### 2. `llts build`

Compiles source code into a redistributable artifact.

#### Compiling to a Native Executable
By default, `llts build` lowers the AST and typecheck IR to native Zig source, invokes the system Zig toolchain, and links a standalone machine code binary (`out`).

```bash
# Compile to native binary (default output: ./out)
llts build src/main.lls

# Specify output executable name
llts build src/main.lls -o bin/app

# Production release build (ReleaseFast)
llts build -O ReleaseFast src/main.lls -o bin/app

# Cross-compiling for Linux ARM64
llts build --target aarch64-linux src/main.lls -o bin/app-arm64
```

> [!IMPORTANT]
> Strict typing is on by default. Parameter types and struct/union soundness must be explicit unless you pass `--strict false`.

#### Native Build Cache

Native builds invoke the Zig compiler, which keeps an analysis cache. `llts` points that cache at a dedicated directory instead of the project's `.zig-cache`: the project cache holds every `zig build` artifact and grows into gigabytes, and a miss there costs roughly three times a miss in a small dedicated cache. Native compilations are almost always misses (each program's text differs, so the runtime is re-analyzed), which makes that gap the dominant per-run cost.

The cache directory is resolved in this order:

| Priority | Location | When |
|---|---|---|
| 1 | `$LLTS_NATIVE_CACHE_DIR` | Always wins when set. |
| 2 | `$TMPDIR/llts-native-cache` | `TMPDIR` is set (typically `/tmp`). |
| 3 | `/tmp/llts-native-cache` | No usable `TMPDIR`, but `/tmp` exists. |
| 4 | `$XDG_CACHE_HOME/llts/native`, else `$HOME/.cache/llts/native` | No temp directory is available. |

The directory is created on demand. An empty variable is treated as unset (`TMPDIR=` does not create a relative cache path). Passing an explicit cache through `llts run --zig-args "--cache-dir=..."` (or `LLTS_ZIG_ARGS`) overrides the default and disables this resolution.

---

### 3. `llts emit-zig`

Inspects the intermediate Zig source code emitted by the native lowering pipeline. This is useful for debugging code generation, inspecting struct layouts, or auditing inline assembly lowering:

```bash
# Emit generated Zig code to stdout
llts emit-zig src/main.lls

# Save emitted Zig code to a file
llts emit-zig src/main.lls -o generated.zig
```

---

### 4. `llts init`

Creates a starter `llts.mod` package manifest in the current directory:

```bash
# Module name defaults to the current directory's name
llts init

# Or name the module explicitly
llts init myapp
```

This writes a single line, `module myapp`, to `./llts.mod`. The command refuses to run when `llts.mod` already exists, so an existing manifest is never overwritten. Dependencies are added by hand with `require <name> path <dir>`; scaffolding them from bare imports is not implemented yet.

---

## Comprehensive Flag Reference

| Flag | Short | Environment Variable | Default | Description |
|---|---|---|---|---|
| `--eval` | `-e` | — | `""` | Evaluate inline source code string directly. |
| `--strict` | `-s` | — | `true` | Enforce sound typing (mandatory parameter types, strict null/union safety). Pass `--strict false` to disable. |
| `--optimize` | `-O` | — | `Debug` | Native optimization mode: `Debug`, `ReleaseFast`, `ReleaseSafe`, `ReleaseSmall`. Debug keeps the traced lowering and is the default. |
| `--release` | `-r` | — | `false` | Shorthand for `-O ReleaseFast`; also disables debug tracing. |
| `--target` | — | — | Host target | Target triple for cross-compilation (e.g. `x86_64-linux`, `aarch64-macos`, `x86_64-windows`). |
| `--native-cpu` | — | — | `false` | Tune codegen for the build host (`-mcpu=native`). Cannot be combined with `--target`. |
| `--emit` | — | — | `bin` | Native target emission kind. Options: `bin`, `asm`, `llvm-ir`, `llvm-bc`, `h`, `docs`, `implib`. |
| `--emit-bin` | — | — | `false` | Emit a native machine-code binary (the default). |
| `--emit-asm` | — | — | `false` | Emit target assembly (`.s`). |
| `--emit-zig` | — | — | `false` | Emit runtime-driving Zig source instead of compiling it. |
| `--output` | `-o` | — | `out` | Destination path for compilation artifacts. |
| `--zig-bin` | — | `LLTS_ZIG_BIN` | `zig` | Custom path or binary name for the host Zig compiler executable. |
| `--zig-args` | — | `LLTS_ZIG_ARGS` | `""` | Extra flags passed directly to `zig build-exe` (e.g. `"-fstrip -flto"`). |
| `--runtime-path` | — | `LLTS_HOME` | *(resolved)* | Path to the runtime (`root.zig`). Default: `<prefix>/lib/llts/runtime/root.zig` via `LLTS_HOME` or `<exe>/../lib/llts`. |
| `--comptime-max-loop-iterations` | — | `LLTS_COMPTIME_MAX_LOOP_ITERATIONS` | `100000` | Safety limit for loops evaluated at compile time. |
| `--max-errors` | — | `LLTS_MAX_ERRORS` | `100` | Maximum collected compile errors before suppressing the rest (`0` = unlimited). |
| `--log-level` | — | — | `warn` | Toolchain verbosity (`trace`, `debug`, `info`, `warn`, `error`). |
| `--quiet` | `-q` | — | `false` | Hide compiler stage progress timings on stderr. |
| `--version` | `-V` | — | — | Print compiler version and exit. |

### Install layout & library root

A release/install prefix looks like Rust/FHS tooling:

```text
<prefix>/
  bin/llts
  bin/llts-lsp
  lib/llts/llts.mod            # module llts; require mem path ./mem; ...
  lib/llts/core/{llts.mod,root.lls}
  lib/llts/mem/{llts.mod,root.lls,alloc.lls,pages.lls,...}
  lib/llts/io/{llts.mod,root.lls,stream.lls,file.lls,...}
  lib/llts/syscall/{llts.mod,root.lls,core.lls,...}
  ...
  lib/llts/runtime/root.zig
```

Bare std imports (`@import("mem")`) and the default runtime resolve from that library root (`LLTS_HOME` override, else `<exe>/../lib/llts` including after symlink resolve). No install path is baked into the binary. Project packages use `llts.mod` beside your sources — see [Modules: Packages](modules.md#packages).

### `--emit` Artifact Kinds

The `--emit` flag exposes the full code-generation power of the native backend:
- `bin`: Self-contained native binary executable (default).
- `asm`: Clean target assembly source (`.s`).
- `llvm-ir`: Human-readable LLVM Intermediate Representation (`.ll`).
- `llvm-bc`: Binary LLVM bitcode (`.bc`).
- `h`: Generated C header bindings for exported functions and structs (`.h`).
- `docs`: Embedded documentation generation.
- `implib`: Windows PE dynamic import library (`.lib`).

---

## Language Server (`llts-lsp`)

The LLTS distribution includes an industrial-strength Language Server Protocol implementation (`llts-lsp`) designed for high responsiveness and zero configuration.

### Features
- **Diagnostics (`textDocument/publishDiagnostics`):** Instant syntax error, lexical scanner, and typecheck diagnostics with accurate token span underlines. Diagnostics are automatically throttled to prevent client flooding.
- **Hover (`textDocument/hover`):** Inspect variable types, struct layouts, enum variants, and function signatures. Documentation is formatted in LLTS-fenced Markdown blocks.
- **Go to Definition (`textDocument/definition`):** Jump to definitions of variables, parameters, functions, structs, fields, and imported module symbols.
- **Document Synchronization:** Incremental text document updates (`textDocument/didChange`).

### Editor Integration

#### Neovim (`nvim-lspconfig`)
Add to your `init.lua`:

```lua
local lspconfig = require('lspconfig')
local configs = require('lspconfig.configs')

if not configs.llts then
  configs.llts = {
    default_config = {
      cmd = { 'llts-lsp' },
      filetypes = { 'llts' },
      root_dir = lspconfig.util.root_pattern('.git', 'main.lls'),
      settings = {},
    },
  }
end

lspconfig.llts.setup{}
```

#### Helix (`languages.toml`)
Add to `~/.config/helix/languages.toml`:

```toml
[[language]]
name = "llts"
scope = "source.llts"
injection-regex = "llts"
file-types = ["lls"]
roots = ["main.lls", ".git"]
language-servers = [ "llts-lsp" ]

[language-server.llts-lsp]
command = "llts-lsp"
```

#### VS Code / Cursor
Install the official extension located in `editors/vscode-llts`. It launches `llts-lsp` automatically over stdio and wires language configuration, bracket matching, and semantic tokens.

---

## Tree-sitter Grammar (`tree-sitter-llts`)

The repository includes a complete Tree-sitter grammar in `tree-sitter-llts/` for precise syntax highlighting and structural code queries.

### Building & Testing the Grammar

```bash
cd tree-sitter-llts
bun install

# Regenerate parser from grammar.js
bun run generate

# Run corpus test suite
bun run test

# Parse a source file into a concrete syntax tree
bun run parse -- ../examples/showcase.lls

# Build WebAssembly binary for editor plugins
bunx tree-sitter build --wasm
```

### Highlights Query

The highlighting queries are located in `tree-sitter-llts/queries/highlights.scm`. They map LLTS tokens (the `$` declaration sigil, `@`-prefixed intrinsics and keywords, types, string templates, labels) to standard syntax capture groups:
- `@keyword` for control flow and storage keywords.
- `@function` for `@func` declarations and calls.
- `@type` for primitive types and user-defined structs.
- `@variable` for `$ident` bindings.
- `@constant` for `@const` definitions.
- `@string.regex` and `@string.special` for multi-line backtick templates.
