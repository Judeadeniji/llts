# Testing

`llts test` follows `go test`: tests live beside the code in `*_test.lls` files,
each directory is one package compiled into one native binary, and results are
reported per package.

## Writing tests

A test is an exported function that takes a `*test.T` and returns nothing:

```lls
@const $test = @import("test");

pub @func TestAdd(t: *test.T) {
    @if (add(2, 3) != 5) {
        t.Error("add(2, 3) != 5");
    }
}
```

Benchmarks take a `*test.B` and are exported too:

```lls
pub @func BenchmarkAdd(b: *test.B) {
    @for (b.Loop()) {
        _ = add(2, 3);
    }
}
```

`TestMain` runs the whole package and must call `test.Exit`:

```lls
pub @func TestMain(m: *test.M) {
    test.Exit(m.Run());
}
```

Test files may import the package under test with a path import (`@import("../math")`).

## Running

```bash
llts test                        # every test under the current directory
llts test tests/lang             # every test under one directory
llts test std/test tests/lang    # several directories
llts test 'tests/**/*_test.lls'  # glob: files or directories
llts test 'std/**'               # glob rooted at std
llts test ./math_test.lls        # one test file
```

A directory stands for everything below it, so `llts test` needs no `./...`.
The default is recursion from the current directory, skipping `.git`,
`zig-out` and `zig-pkg`.

Patterns are also globs: `*`, `?` and `[a-z]` match within one path segment and
`**` matches across directories. Quote them so the shell leaves them alone;
an unquoted `./*` is expanded by the shell into a list of paths, and any entry
that is not a `*_test.lls` file is ignored.

Everything a run discovers is compiled into a single native program, so a run
pays for one build no matter how many files it covers. Files still group the
output: a `▶` header starts each file's block, and every test is reported with
its own name and duration.

## Flags

| Flag | Meaning |
| --- | --- |
| `--run <pattern>` | Run tests whose names match. Segments separated by `/` are substring tests; `TestFoo` also runs `TestFoo/...`. |
| `--bench <pattern>`, `-b` | Run benchmarks whose names match (`.` for all; none by default). |
| `--benchtime <d>` | Target time per benchmark: `ns`, `us`, `ms`, `s` (default `1s`). |
| `--count <n>` | Repeat each test and benchmark `n` times. |
| `--failfast` | Stop a file after the first failing test. |
| `--short` | Sets `test.Short()`; tests may skip slow work. |
| `--list <pattern>` | Print matching test and benchmark names, then exit without compiling. |
| `--verbose`, `-v` | Also print `=== RUN` lines before each test. |

Flags may appear before or after the path patterns.

## Output

Files are reported as they start, and each finished file prints its tests,
then a summary line:

```text
testing: 2 test files, 3 tests
▶ tests/lang/semantics_test.lls
✓ TestArithmetic (0.00s)
✓ TestSequences (0.02s)
▶ tests/lang/library_test.lls
✓ TestSubtestNesting (0.00s)
PASS
ok  	.	12.480s
```

A failure prints the test, its duration and the recorded logs, then `FAIL`:

```text
✗ TestAdd (0.00s)
    math_test.lls:6: add(2, 3) != 5
FAIL
FAIL	.	1.204s
```

Subtests are indented under their parent. `-` marks a skipped test. Failure
messages are prefixed with the file and line of the `t.Error`/`t.Log` call,
read from the runtime shadow stack. Logs are buffered and printed only when a
test fails (or with `-v`).

`?   [no test files]` is printed once, and only when the whole invocation found
no tests; directories without tests are not reported individually.

Benchmarks report `name  N  ns/op`; `N` grows until `--benchtime` is reached.

## Test helpers

`std/test` provides `t.Error`, `t.Fatal`, `t.Log`, `t.Skip`, `t.SkipNow`,
`t.Fail`, `t.FailNow`, `t.Failed`, `t.Skipped`, `t.Name`, `t.Helper`, and
`t.Run` for subtests, plus `test.Short()`. `test.Fatal`/`FailNow` record the
failure and return; they cannot unwind the caller.

## Self-tests

`std/test` tests itself: `llts test std/test` runs the matcher table ported from
Go's `testing/match_test.go` and checks the T/B state machine, subtest naming,
and `B.Loop`. `zig build lang-test` runs those self-tests together with
`tests/lang`.

## Limitations

- Name patterns are literal substring tests, not regular expressions: LLTS has
  no regexp engine, so `-run`/`-list` do not accept Go regexp escapes.
- `Fatal`/`FailNow`/`Skip` return instead of aborting the test body.
- `T.Cleanup`, `T.TempDir`, deadlines, parallel tests, output capture, examples,
  fuzzing, and the race detector are not implemented; the corresponding tests
  from Go's `testing` package are not ported.
- One `TestMain` per run: the whole invocation is one program, so declaring
  `TestMain` in more than one discovered file is an error.
