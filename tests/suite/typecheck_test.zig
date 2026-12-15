const std = @import("std");
const llts = @import("llts");
const helpers = @import("helpers.zig");

test "typecheck: basic type annotations and inference" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $a: int = 42;
        \\    $b: float = 3.14;
        \\    $c: bool = true;
        \\    $d: string = "hello";
        \\    print(a, b, c, d);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: rejects assigning null to non-optional pointer" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $p: *int = null;
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: rejects unannotated parameters in strict mode" {
    const allocator = std.testing.allocator;
    const src =
        \\@func add(a, b) {
        \\    return a + b;
        \\}
        \\pub @func main() {
        \\    print(add(1, 2));
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: rejects missing return path in function" {
    const allocator = std.testing.allocator;
    const src =
        \\@func pick(b: bool): int {
        \\    @if (b) { return 1; }
        \\}
        \\pub @func main() {
        \\    print(pick(true));
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: rejects invalid member access on partial union without narrowing" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct A { kind: int; x: int; }
        \\@struct B { kind: int; y: int; }
        \\@type V = A | B;
        \\pub @func main() {
        \\    $v: V = A { kind: 0, x: 10 };
        \\    print(v.x);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: nominal @type prevents cross-assignment without @as" {
    const allocator = std.testing.allocator;
    const src =
        \\@type UserId = int;
        \\@type OrderId = int;
        \\pub @func main() {
        \\    $u: UserId = 1;
        \\    $o: OrderId = u;
        \\    print(o);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: closure type inference and capture tracking" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $multiplier: int = 10;
        \\    $f = @func(x: int): int {
        \\        return x * multiplier;
        \\    };
        \\    print(f(5));
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    try std.testing.expectEqual(@as(usize, 1), analyzed.state.closures.count());
    var it = analyzed.state.closures.valueIterator();
    const info = it.next().?;
    try std.testing.expectEqual(@as(usize, 1), info.captures.len);
    try std.testing.expectEqualStrings("multiplier", info.captures[0].name);
    try std.testing.expectEqual(false, info.captures[0].is_mutated);
}

test "typecheck: closure with mutated capture" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $counter: int = 0;
        \\    $inc = @func() {
        \\        counter = counter + 1;
        \\    };
        \\    inc();
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    try std.testing.expectEqual(@as(usize, 1), analyzed.state.closures.count());
    var it = analyzed.state.closures.valueIterator();
    const info = it.next().?;
    try std.testing.expectEqual(@as(usize, 1), info.captures.len);
    try std.testing.expectEqualStrings("counter", info.captures[0].name);
    try std.testing.expectEqual(true, info.captures[0].is_mutated);
}

test "typecheck: an exact constant narrows without a cast" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $a: i32 = -5;
        \\    $b: i32 = 2 + 3;
        \\    $c: u8 = 250;
        \\    print(a, b, c);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: a constant that does not fit the target is still rejected" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $a: u8 = 256;
        \\    print(a);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: method with a type parameter before 'self' is rejected, not a crash" {
    const allocator = std.testing.allocator;
    const src =
        \\@type Fn = @func(int): int;
        \\@struct Runner {
        \\    tag: int;
        \\
        \\    @func apply(F: type, self, f: F, x: int): int {
        \\        return f(x);
        \\    }
        \\}
        \\pub @func main() {
        \\    $r: Runner = { tag: 0 };
        \\    print(r.apply(Fn, @func(v: int): int { return v; }, 14));
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "ir: c_str display, equality, and assignability" {
    const allocator = std.testing.allocator;
    const ir = helpers.compiler.ir;

    var table = ir.DeclTable.init(allocator);
    defer table.deinit();

    const c_str = try ir.namedType(&table, "c_str");
    try std.testing.expect(ir.typeEquals(c_str, ir.TCStr));
    try std.testing.expect(ir.isBuiltinTypeName("c_str"));
    try std.testing.expectEqualStrings("c_str", ir.displayType(&table, c_str));
    try std.testing.expectEqualStrings("c_str", ir.displayTypeSimple(&table, ir.TCStr).?);

    try std.testing.expect(ir.isSubtype(ir.TCStr, ir.TCStr));
    try std.testing.expect(ir.isSubtype(.{ .str_lit = "hello" }, ir.TCStr));
    try std.testing.expect(!ir.isSubtype(ir.TCStr, ir.TString));
    try std.testing.expect(!ir.isSubtype(ir.TString, ir.TCStr));
    try std.testing.expect(!ir.typeEquals(ir.TCStr, ir.TString));

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ta = ir.TypeAlloc{ .allocator = arena.allocator() };

    const optional = try ta.unionType(&.{ ir.TCStr, ir.TNull });
    const payload = ir.optionalPayload(optional) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ir.typeEquals(payload, ir.TCStr));
    try std.testing.expect(ir.isSubtype(ir.TCStr, optional));
    try std.testing.expect(ir.isSubtype(ir.TNull, optional));
    try std.testing.expect(ir.isSubtype(.{ .str_lit = "hello" }, optional));
    try std.testing.expect(!ir.isSubtype(optional, ir.TCStr));
    try std.testing.expect(!ir.isSubtype(ir.TString, optional));

    const disp = try ir.displayTypeAlloc(allocator, &table, optional);
    defer allocator.free(disp);
    try std.testing.expectEqualStrings("?c_str", disp);

    // Display re-parse needs a compiler state (bare-name resolution is
    // stateful now that identities live in the declaration table).
    const from_ast = helpers.compiler.from_ast;
    var analyzed = try helpers.analyzeSource(allocator, "pub @extern \"c\" @func getenv(name: c_str): ?c_str;\npub @func main() {}\n", null, true);
    defer analyzed.deinit();
    const parsed = try from_ast.parseDisplayType(&analyzed.state, ta, "?c_str", null);
    try std.testing.expect(ir.typeEquals(parsed, optional));
}

test "ir: typeFromAst maps c_str and ?c_str" {
    const allocator = std.testing.allocator;
    const ir = helpers.compiler.ir;
    const from_ast = helpers.compiler.from_ast;

    const src =
        \\pub @extern "c" @func getenv(name: c_str): ?c_str;
    ;
    var doc = try helpers.parseSource(allocator, src, null);
    defer doc.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ta = ir.TypeAlloc{ .allocator = arena.allocator() };

    const extern_decl = &doc.statements[0].extern_decl;
    const param = try from_ast.typeFromAst(extern_decl.params[0].type_annotation, null, ta);
    try std.testing.expect(ir.typeEquals(param, ir.TCStr));

    const ret = try from_ast.typeFromAst(extern_decl.return_type, null, ta);
    const payload = ir.optionalPayload(ret) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ir.typeEquals(payload, ir.TCStr));
}

test "extern: registers native C signatures" {
    const allocator = std.testing.allocator;
    const ir = helpers.compiler.ir;
    const src =
        \\pub @extern "c" @func puts(s: c_str): i32;
        \\@extern "c" @func printf(fmt: c_str, ...): i32;
        \\@extern "c" @func malloc(size: usize): ?*u8;
        \\@extern "c" @func getenv(name: c_str): ?c_str;
        \\@extern "c" @func free(ptr: ?*u8): void;
        \\@extern "c" @func getpid(): i32;
        \\pub @func main() {}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    const puts = analyzed.state.externDefByName("puts").?;
    try std.testing.expectEqualStrings("puts", puts.symbol);
    try std.testing.expectEqualStrings("c", puts.abi);
    try std.testing.expectEqual(@as(usize, 1), puts.params.len);
    try std.testing.expectEqualStrings("s", puts.params[0].name);
    try std.testing.expect(puts.params[0].ctype == .c_str);
    try std.testing.expect(puts.ret == .scalar);
    try std.testing.expect(ir.typeEquals(puts.ret.scalar, try ir.namedType(&analyzed.state.decls, "i32")));
    try std.testing.expect(!puts.is_c_variadic);

    const printf = analyzed.state.externDefByName("printf").?;
    try std.testing.expect(printf.is_c_variadic);
    try std.testing.expectEqual(@as(usize, 1), printf.params.len);

    const malloc = analyzed.state.externDefByName("malloc").?;
    try std.testing.expect(malloc.ret == .optional_ptr);
    try std.testing.expect(ir.typeEquals(malloc.ret.optional_ptr.ptr.*, try ir.namedType(&analyzed.state.decls, "u8")));

    const getenv = analyzed.state.externDefByName("getenv").?;
    try std.testing.expect(getenv.ret == .optional_c_str);

    const free = analyzed.state.externDefByName("free").?;
    try std.testing.expect(free.params[0].ctype == .optional_ptr);
    try std.testing.expect(free.ret == .scalar);
    try std.testing.expect(ir.typeEquals(free.ret.scalar, ir.TVoid));

    const getpid = analyzed.state.externDefByName("getpid").?;
    try std.testing.expectEqual(@as(usize, 0), getpid.params.len);
}

test "extern: accepts pointer-to-pointer out-parameter types" {
    const allocator = std.testing.allocator;
    const ir = helpers.compiler.ir;
    const src =
        \\pub @extern "c" @func fill(out: **u8): i32;
        \\pub @extern "c" @func execvp(file: c_str, argv: *?c_str): i32;
        \\pub @extern "c" @func lookup(out: *?*u8, len: usize): i32;
        \\pub @func main() {}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    const fill = analyzed.state.externDefByName("fill").?;
    switch (fill.params[0].ctype) {
        .ptr => |t| {
            const disp = try ir.displayTypeAlloc(allocator, &analyzed.state.decls, t);
            defer allocator.free(disp);
            try std.testing.expectEqualStrings("**u8", disp);
        },
        else => return error.TestUnexpectedResult,
    }

    const execvp = analyzed.state.externDefByName("execvp").?;
    switch (execvp.params[1].ctype) {
        .ptr => |t| {
            const disp = try ir.displayTypeAlloc(allocator, &analyzed.state.decls, t);
            defer allocator.free(disp);
            try std.testing.expectEqualStrings("*?c_str", disp);
        },
        else => return error.TestUnexpectedResult,
    }

    const lookup = analyzed.state.externDefByName("lookup").?;
    switch (lookup.params[0].ctype) {
        .ptr => {},
        else => return error.TestUnexpectedResult,
    }
}

test "extern: registers data symbols and typechecks reads and writes" {
    const allocator = std.testing.allocator;
    const ir = helpers.compiler.ir;
    const src =
        \\pub @extern "c" optind: i32;
        \\@extern "c" environ_ptr: ?*u8;
        \\pub @func main() {
        \\    $a: i32 = optind;
        \\    optind = a + 1;
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    const optind = analyzed.state.externDefByName("optind").?;
    try std.testing.expect(optind.kind == .data);
    try std.testing.expect(std.meta.activeTag(optind.data_type.?) == .scalar);
    try std.testing.expect(ir.typeEquals(optind.data_type.?.scalar, try ir.namedType(&analyzed.state.decls, "i32")));
    try std.testing.expect(optind.params.len == 0);

    const environ_ptr = analyzed.state.externDefByName("environ_ptr").?;
    try std.testing.expect(std.meta.activeTag(environ_ptr.data_type.?) == .optional_ptr);
}

test "extern: data symbols reject calls and bad assignments" {
    const allocator = std.testing.allocator;
    const cases = [_][]const u8{
        \\@extern "c" optind: i32;
        \\pub @func main() { optind(); }
        ,
        \\@extern "c" optind: i32;
        \\pub @func main() { optind = "x"; }
        ,
        \\@extern "c" optind: i32;
        \\pub @func main() { $s: string = optind; }
        ,
        \\@extern "c" nothing: void;
        \\pub @func main() {}
        ,
    };
    for (cases, 0..) |src, i| {
        helpers.expectCompileFail(allocator, src) catch |err| {
            std.debug.print("extern data rejection case {d} was accepted\n", .{i});
            return err;
        };
    }
}

test "extern: registration rejects invalid declarations" {
    const allocator = std.testing.allocator;
    const cases = [_][]const u8{
        \\@extern "stdcall" @func f(): void;
        \\pub @func main() {}
        ,
        \\@extern "c" errno: string;
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(x: void): void;
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(x: ?i32): void;
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(x: ??c_str): void;
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(x: string): void;
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(x: []u8): void;
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(x: [4]u8): void;
        \\pub @func main() {}
        ,
        \\@struct S { x: i32; }
        \\@extern "c" @func f(x: S): void;
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(x: i32 | error): void;
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(x: i32, x: i32): void;
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(): void;
        \\@extern "c" @func f(): void;
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(): void;
        \\@func f() {}
        \\pub @func main() {}
        ,
        \\@extern "c" @func f(): void;
        \\$f = 1;
        \\pub @func main() {}
        ,
        \\@extern "c" @func print(s: c_str): void;
        \\pub @func main() {}
        ,
        \\@extern "c" @func main(): i32;
        ,
    };
    for (cases, 0..) |src, i| {
        helpers.expectCompileFail(allocator, src) catch |err| {
            std.debug.print("extern rejection case {d} was accepted\n", .{i});
            return err;
        };
    }
}

test "extern: typechecks fixed calls, C returns, and variadic arguments" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @extern "c" @func puts(s: c_str): i32;
        \\@extern "c" @func printf(fmt: c_str, ...): i32;
        \\@extern "c" @func malloc(size: usize): ?*u8;
        \\@extern "c" @func getenv(name: c_str): ?c_str;
        \\@extern "c" @func write(fd: i32, buf: *u8, n: usize): isize;
        \\@struct S { x: i32; }
        \\@extern "c" @func draw(p: ?*S): void;
        \\pub @func main() {
        \\    $r: i32 = puts("hello");
        \\    $v: i32 = printf("%d\n", 42, true, "suffix", 1.5);
        \\    $p: ?*u8 = malloc(8);
        \\    $h: ?c_str = getenv("HOME");
        \\    $c: c_str = "literal c string";
        \\    _ = puts(c);
        \\    $buf: [4]u8 = [1, 2, 3, 4];
        \\    $w: isize = write(1, "abc", 3);
        \\    $w2: isize = write(1, buf, 4);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
    try std.testing.expectEqual(@as(usize, 7), analyzed.state.extern_calls.count());
}

test "extern: call typechecking rejects arity, types, and value uses" {
    const allocator = std.testing.allocator;
    const cases = [_][]const u8{
        \\@extern "c" @func f(): void;
        \\pub @func main() { f(1); }
        ,
        \\@extern "c" @func f(x: i32): void;
        \\pub @func main() { f(); }
        ,
        \\@extern "c" @func f(x: i32): void;
        \\pub @func main() { f("x"); }
        ,
        \\@extern "c" @func f(s: c_str): void;
        \\pub @func main() { $s: string = "x"; f(s); }
        ,
        \\@extern "c" @func f(s: c_str): void;
        \\pub @func main() { $s: string = "x"; $v: c_str = s; }
        ,
        \\@extern "c" @func f(p: *u8): void;
        \\pub @func main() { f(null); }
        ,
        \\@extern "c" @func f(x: i32, ...): void;
        \\pub @func main() { $s: string = "x"; f(1, s); }
        ,
        \\@extern "c" @func f(x: i32, ...): void;
        \\pub @func main() { $o: ?i32 = null; f(1, o); }
        ,
        \\@extern "c" @func f(): i32;
        \\pub @func main() { $x: string = f(); }
        ,
        \\@extern "c" @func puts(s: c_str): i32;
        \\pub @func main() { print(puts); }
        ,
        \\@extern "c" @func puts(s: c_str): i32;
        \\pub @func main() { $t = @typeOf(puts); }
        ,
    };
    for (cases, 0..) |src, i| {
        helpers.expectCompileFail(allocator, src) catch |err| {
            std.debug.print("extern call rejection case {d} was accepted\n", .{i});
            return err;
        };
    }
}

test "extern: reachability treats extern calls as terminal" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @extern "c" @func puts(s: c_str): i32;
        \\@extern "c" @func printf(fmt: c_str, ...): i32;
        \\pub @func main() {
        \\    $r: i32 = puts("hello");
        \\    $v: i32 = printf("%d\n", r);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, false);
    defer analyzed.deinit();
    try std.testing.expectEqual(@as(usize, 2), analyzed.state.extern_calls.count());
}

test "parser: rejects required parameter after optional parameter" {
    const allocator = std.testing.allocator;
    const src =
        \\@func f(x?: int, y: int) { }
        \\pub @func main() { }
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: optional parameter can be omitted" {
    const allocator = std.testing.allocator;
    const src =
        \\@func greet(name?: string) {
        \\    @if (name != null) { print("Hello, {name}!"); }
        \\    @else { print("Hello, stranger!"); }
        \\}
        \\pub @func main() {
        \\    greet("Alice");
        \\    greet();
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: optional parameter with explicit null" {
    const allocator = std.testing.allocator;
    const src =
        \\@func greet(name?: string) {
        \\    @if (name != null) { print("Hello, {name}!"); }
        \\    @else { print("Hello, stranger!"); }
        \\}
        \\pub @func main() {
        \\    greet(null);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: required params before optional params" {
    const allocator = std.testing.allocator;
    const src =
        \\@func f(x: int, y?: string) { }
        \\pub @func main() {
        \\    f(1);
        \\    f(1, "hi");
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: rejects call with too few required args" {
    const allocator = std.testing.allocator;
    const src =
        \\@func f(x: int, y?: string) { }
        \\pub @func main() {
        \\    f();
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: optional param type is nullable in body" {
    const allocator = std.testing.allocator;
    const src =
        \\@func f(x?: int) {
        \\    $y: ?int = x;
        \\    print(y);
        \\}
        \\pub @func main() {
        \\    f(1);
        \\    f();
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: optional param with explicit ?T type" {
    const allocator = std.testing.allocator;
    const src =
        \\@func f(x?: ?int) {
        \\    $y: ?int = x;
        \\    print(y);
        \\}
        \\pub @func main() {
        \\    f(1);
        \\    f();
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: first-class function with optional params" {
    const allocator = std.testing.allocator;
    const src =
        \\@func foo(x?: int) { print(x); }
        \\pub @func main() {
        \\    $f = foo;
        \\    f(1);
        \\    f();
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: optional before rest param" {
    const allocator = std.testing.allocator;
    const src =
        \\@func f(x?: int, ...rest: []string) { }
        \\pub @func main() {
        \\    f(1, "a", "b");
        \\    f(null, "a", "b");
        \\    f();
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, "test_optional_before_rest.lls", true);
    defer analyzed.deinit();
}

test "typecheck: closure with optional params" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $f = @func(x?: int) { print(x); };
        \\    f(1);
        \\    f();
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: @zeroed accepts zeroable scalars and aggregates" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Inner { pub a: i32; pub b: bool; }
        \\@struct Node { pub next: ?*Node; pub value: i64; pub inner: Inner; }
        \\@enum Color { Red, Green, Blue }
        \\@type Pair = [i64, bool];
        \\pub @func main() {
        \\    $i: i64 = @zeroed(i64);
        \\    $f: f64 = @zeroed(f64);
        \\    $b: bool = @zeroed(bool);
        \\    $arr: [4]u8 = @zeroed([4]u8);
        \\    $empty: [0]u8 = @zeroed([0]u8);
        \\    $n: Node = @zeroed(Node);
        \\    $c: Color = @zeroed(Color);
        \\    $p: Pair = @zeroed(Pair);
        \\    $s: string = @zeroed(string);
        \\    $slices: []byte = @zeroed([]byte);
        \\    $opt: ?*Inner = @zeroed(?*Inner);
        \\    print(i, f, b, arr[0], n.value, n.next == null, p.1, s == "", opt == null);
        \\    print(empty.len, c, slices == slices);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: @zeroed accepts inline types" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $shape: {a: i64; b: ?*i64} = @zeroed({a: i64; b: ?*i64});
        \\    $empty: {} = @zeroed({});
        \\    $nested: {inner: {x: i8}} = @zeroed({inner: {x: i8}});
        \\    $arr: [3]u8 = @zeroed([3]u8);
        \\    $opt: ?[]byte = @zeroed(?[]byte);
        \\    print(shape.a, nested.inner.x, arr[0], opt == null);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: @zeroed rejects a non-null pointer field" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Handle { fd: i32; }
        \\@struct Conn { sock: Handle; }
        \\@struct BadConn { handle: *Handle; }
        \\@struct Wrapper { conn: BadConn; }
        \\pub @func main() {
        \\    $w: Wrapper = @zeroed(Wrapper);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: @zeroed rejects a union without a zero variant" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct A { x: i32; }
        \\@struct B { y: i32; }
        \\@type U = A | B;
        \\pub @func main() {
        \\    $u: U = @zeroed(U);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: @zeroed checks the element type of a zero-length array" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Bad { p: *i32; }
        \\pub @func main() {
        \\    $z: [0]Bad = @zeroed([0]Bad);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: @zeroed rejects an enum with no zero variant" {
    const allocator = std.testing.allocator;
    const src =
        \\@enum Code { NotFound = 4, Denied = 13 }
        \\pub @func main() {
        \\    $c: Code = @zeroed(Code);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: @zeroed rejects a function value" {
    const allocator = std.testing.allocator;
    const src =
        \\@type Handler = @func(i64): i64;
        \\pub @func main() {
        \\    $h: Handler = @zeroed(Handler);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: address-of a pointer binding yields **T and *?*T" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Point { pub x: i64; }
        \\pub @func main() {
        \\    $v: Point = Point { x: 1 };
        \\    $p: *Point = &v;
        \\    $pp: **Point = &p;
        \\    $q: ?*Point = null;
        \\    $qp: *?*Point = &q;
        \\    print(v);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: address-of an optional aggregate is still rejected" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Point { x: i64; }
        \\pub @func main() {
        \\    $maybe: ?Point = Point { x: 1 };
        \\    $p = &maybe;
        \\    print(p);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: &p does not become *T" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Point { x: i64; }
        \\pub @func main() {
        \\    $v: Point = Point { x: 1 };
        \\    $p: *Point = &v;
        \\    $not_a_pointer: *Point = &p;
        \\    print(not_a_pointer);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src);
}

test "typecheck: address-of an argv element yields *?c_str" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $argv: [2]?c_str = [null, null];
        \\    $slot: *?c_str = &argv[0];
        \\    print(argv.len);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: unary * dereferences *T to T and **T to *T" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $x: i64 = 10;
        \\    $p: *i64 = &x;
        \\    $pp: **i64 = &p;
        \\    $deref_p: i64 = *p;
        \\    $deref_pp: *i64 = *pp;
        \\    $deref_twice: i64 = **pp;
        \\    *p = 42;
        \\    $re_addr: *i64 = &(*p);
        \\    print(deref_p, *deref_pp, deref_twice, *re_addr);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: unary * rejects non-pointer types" {
    const allocator = std.testing.allocator;
    const src_int =
        \\pub @func main() {
        \\    $x: i64 = 10;
        \\    $bad: i64 = *x;
        \\    print(bad);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src_int);

    const src_opt =
        \\pub @func main() {
        \\    $x: i64 = 10;
        \\    $q: ?*i64 = &x;
        \\    $bad: *i64 = *q;
        \\    print(bad);
        \\}
    ;
    try helpers.expectCompileFail(allocator, src_opt);
}

test "typecheck: @as and cast sugar reject pointer deref and address casts" {
    const allocator = std.testing.allocator;
    const deref_as =
        \\pub @func main() {
        \\    $x: i64 = 10;
        \\    $p: *i64 = &x;
        \\    $bad: i64 = @as(i64, p);
        \\    print(bad);
        \\}
    ;
    try helpers.expectCompileFail(allocator, deref_as);

    const double_ptr_as =
        \\pub @func main() {
        \\    $x: i64 = 10;
        \\    $p: *i64 = &x;
        \\    $pp: **i64 = &p;
        \\    $bad: *i64 = @as(*i64, pp);
        \\    print(bad);
        \\}
    ;
    try helpers.expectCompileFail(allocator, double_ptr_as);

    const addr_as =
        \\pub @func main() {
        \\    $x: i64 = 10;
        \\    $bad: *i64 = @as(*i64, x);
        \\    print(bad);
        \\}
    ;
    try helpers.expectCompileFail(allocator, addr_as);
}

test "typecheck: lossless widening emits no warnings and needs no @as" {
    const allocator = std.testing.allocator;
    const src =
        \\@type Pid = i32;
        \\pub @func main() {
        \\    $a: i32 = 10;
        \\    $b: i64 = a;
        \\    $c: i64 = a + b;
        \\    $d: u8 = 3;
        \\    $e: u32 = 4;
        \\    $f: u32 = d | e;
        \\    $pid: Pid = 42;
        \\    print(a < b, c, f, pid > 0);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: @ptrFromInt accepts pointer types and integer addresses, rejects invalid args" {
    const allocator = std.testing.allocator;
    const ok_src =
        \\pub @func main() {
        \\    $a: *u8 = @ptrFromInt(*u8, 4096);
        \\    $b: ?*i64 = @ptrFromInt(?*i64, 0);
        \\    $addr: isize = 8192;
        \\    $c: *u8 = @ptrFromInt(*u8, addr);
        \\    print(a == a, b == null, c == c);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, ok_src, null, true);
    defer analyzed.deinit();

    const non_ptr =
        \\pub @func main() {
        \\    $bad: i64 = @ptrFromInt(i64, 16);
        \\    print(bad);
        \\}
    ;
    try helpers.expectCompileFail(allocator, non_ptr);

    const non_int =
        \\pub @func main() {
        \\    $bad: *u8 = @ptrFromInt(*u8, "nope");
        \\    print(bad);
        \\}
    ;
    try helpers.expectCompileFail(allocator, non_int);
}

test "typecheck: void union accepts an alias to an error set" {
    const allocator = std.testing.allocator;
    const src =
        \\@error MyErr { A, B }
        \\@alias E = MyErr;
        \\@func f(ok: bool): void | E {
        \\    @if (ok) { return; }
        \\    return E.A;
        \\}
        \\pub @func main() {
        \\    f(true)?;
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    // The deferred check must still reject an alias that is not an error set.
    const bad =
        \\@alias E = int;
        \\@func f(): void | E { return; }
        \\pub @func main() { f(); }
    ;
    try helpers.expectCompileFail(allocator, bad);
}

test "typecheck: : never accepts switch prongs returning noreturn calls" {
    const allocator = std.testing.allocator;
    const src =
        \\@func die(msg: string): never {
        \\    panic(msg);
        \\}
        \\@func f(n: i64): never {
        \\    @switch (n) {
        \\        0 => { return die("zero"); },
        \\        @else => { return die("other"); },
        \\    }
        \\}
        \\pub @func main() {
        \\    f(0);
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();
}

test "typecheck: code after a noreturn call is unreachable" {
    const allocator = std.testing.allocator;
    const src =
        \\@func die(): never {
        \\    panic("x");
        \\}
        \\@func f(): never {
        \\    die();
        \\    print("never runs");
        \\}
        \\@func g(): never {
        \\    @if (true) {
        \\        die();
        \\    }
        \\}
        \\pub @func main() {
        \\    die();
        \\    print("never runs either");
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    // An infinite loop is a complete `: never` body and satisfies a value
    // return without a trailing `return`.
    const loops =
        \\@func spin(): never {
        \\    @for (true) {
        \\    }
        \\}
        \\@func value(): i64 {
        \\    @for (true) {
        \\    }
        \\}
        \\pub @func main() {
        \\    spin();
        \\    print(value());
        \\}
    ;
    var loop_analyzed = try helpers.analyzeSource(allocator, loops, null, true);
    defer loop_analyzed.deinit();

    // A `break` makes the loop exit, so the function can still fall through.
    const breaks =
        \\@func value(): i64 {
        \\    @for (true) {
        \\        break;
        \\    }
        \\}
        \\pub @func main() { print(value()); }
    ;
    try helpers.expectCompileFail(allocator, breaks);

    // A switch without an `@else` is not exhaustive, even when every written
    // prong returns.
    const partial =
        \\@func value(n: i64): i64 {
        \\    @switch (n) {
        \\        0 => { return 1; },
        \\    }
        \\}
        \\pub @func main() { print(value(0)); }
    ;
    try helpers.expectCompileFail(allocator, partial);
}

test "typecheck: assert narrows on the fall-through path" {
    const allocator = std.testing.allocator;
    const optional =
        \\pub @struct User { pub name: string; }
        \\@func show(u: ?User) {
        \\    assert(u != null);
        \\    print(u.name);
        \\}
        \\pub @func main() { show(null); }
    ;
    var analyzed = try helpers.analyzeSource(allocator, optional, null, true);
    defer analyzed.deinit();

    // `assert(!@isError(x))` leaves the success arm.
    const error_union =
        \\@error E { A }
        \\@func get(): string | E { return "x"; }
        \\@func show() {
        \\    $r = get();
        \\    assert(!@isError(r));
        \\    print(r);
        \\}
        \\pub @func main() { show(); }
    ;
    var error_analyzed = try helpers.analyzeSource(allocator, error_union, null, true);
    defer error_analyzed.deinit();

    // The narrowing ends with the enclosing branch.
    const branch_scoped =
        \\pub @struct User { pub name: string; }
        \\@func show(u: ?User, ok: bool) {
        \\    @if (ok) {
        \\        assert(u != null);
        \\        print(u.name);
        \\    }
        \\    print(u.name);
        \\}
        \\pub @func main() { show(null, true); }
    ;
    try helpers.expectCompileFail(allocator, branch_scoped);
}

test "typecheck: immutable module constants participate in flow narrowing" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @struct User { pub name: string; }
        \\@const $g: ?User = null;
        \\@func show() {
        \\    @if (g != null) {
        \\        print(g.name);
        \\    }
        \\}
        \\pub @func main() { show(); }
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    // Outside the guard the declared optional type returns.
    const unwrapped =
        \\pub @struct User { pub name: string; }
        \\@const $g: ?User = null;
        \\@func show() {
        \\    print(g.name);
        \\}
        \\pub @func main() { show(); }
    ;
    try helpers.expectCompileFail(allocator, unwrapped);
}

test "typecheck: calls invalidate narrowing through escaped pointers" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @struct User { pub name: string; }
        \\@func clobber(p: *?User) {
        \\    *p = null;
        \\}
        \\@func show() {
        \\    $u: ?User = User { name: "a" };
        \\    @if (u != null) {
        \\        clobber(&u);
        \\        print(u.name);
        \\    }
        \\}
        \\pub @func main() { show(); }
    ;
    try helpers.expectCompileFail(allocator, src);

    // No address escape: a user call cannot change `u`, so the narrowing stays.
    const unaliased =
        \\pub @struct User { pub name: string; }
        \\@func touch() { print("t"); }
        \\@func show(u: ?User) {
        \\    @if (u != null) {
        \\        touch();
        \\        print(u.name);
        \\    }
        \\}
        \\pub @func main() { show(User { name: "a" }); }
    ;
    var analyzed = try helpers.analyzeSource(allocator, unaliased, null, true);
    defer analyzed.deinit();

    // Writing through a saved pointer rebinds the storage just as a call
    // would: a discriminated-union narrowing does not survive `*p = ...`.
    const deref_write =
        \\@enum ShapeKind { Circle, Rectangle }
        \\pub @struct Circle { pub kind: ShapeKind.Circle; pub radius: f64; }
        \\pub @struct Rectangle { pub kind: ShapeKind.Rectangle; pub width: f64; pub height: f64; }
        \\@type Shape = Circle | Rectangle;
        \\@func area(s_in: Shape): f64 {
        \\    $s = s_in;
        \\    $p = &s;
        \\    @if (s.kind == ShapeKind.Circle) {
        \\        *p = Rectangle { kind: ShapeKind.Rectangle, width: 1, height: 2 };
        \\        return s.radius;
        \\    }
        \\    return 0;
        \\}
        \\pub @func main() { print(area(Circle { kind: ShapeKind.Circle, radius: 3 })); }
    ;
    try helpers.expectCompileFail(allocator, deref_write);
}

test "typecheck: calls invalidate mutable module globals" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @struct User { pub name: string; }
        \\$g: ?User = null;
        \\@func clobber() { g = null; }
        \\@func show() {
        \\    @if (g != null) {
        \\        clobber();
        \\        print(g.name);
        \\    }
        \\}
        \\pub @func main() { show(); }
    ;
    try helpers.expectCompileFail(allocator, src);

    // Without an intervening call the guard narrows, including across the
    // native `print`.
    const stable =
        \\pub @struct User { pub name: string; }
        \\$g: ?User = null;
        \\@func show() {
        \\    @if (g != null) {
        \\        print(g.name);
        \\        print(g.name);
        \\    }
        \\}
        \\pub @func main() { show(); }
    ;
    var analyzed = try helpers.analyzeSource(allocator, stable, null, true);
    defer analyzed.deinit();
}

test "typecheck: narrowed member places emit optional unwraps" {
    const allocator = std.testing.allocator;
    // Pointer receiver: `h.u` is stored as a Zig optional, so accessing
    // `.name` after the guard must unwrap the payload at emit time.
    const ptr_receiver =
        \\pub @struct User { pub name: string; }
        \\pub @struct Holder { pub u: ?User; }
        \\@func show(h: *Holder) {
        \\    @if (h.u != null) {
        \\        print(h.u.name);
        \\    }
        \\}
        \\pub @func main() {
        \\    $h = Holder { u: User { name: "a" } };
        \\    show(&h);
        \\    $n = Holder { u: null };
        \\    show(&n);
        \\}
    ;
    try helpers.expectEmitContains(allocator, ptr_receiver, "orelse unreachable");
    try helpers.expectNativeStdout(allocator, ptr_receiver, "a\n");

    // Value receiver, a deeper member chain, and `.len` on a narrowed
    // optional string field go through the same projection.
    const chains =
        \\pub @struct User { pub name: string; }
        \\@struct Inner { pub u: ?User; }
        \\pub @struct Outer { pub inner: Inner; pub s: ?string; }
        \\@func showValue(h: Outer) {
        \\    @if (h.inner.u != null) {
        \\        print(h.inner.u.name);
        \\    }
        \\}
        \\@func showLen(o: *Outer) {
        \\    @if (o.s != null) {
        \\        print(o.s.len);
        \\    }
        \\}
        \\pub @func main() {
        \\    showValue(Outer { inner: Inner { u: User { name: "deep" } }, s: null });
        \\    $o = Outer { inner: Inner { u: null }, s: "hello" };
        \\    showLen(&o);
        \\}
    ;
    try helpers.expectNativeStdout(allocator, chains, "deep\n5\n");

    // Writes through a narrowed place unwrap as places (`h.u.?.name`,
    // `h.items.?[0]`), and the write is visible to later reads.
    const writes =
        \\pub @struct User { pub name: string; }
        \\pub @struct Holder { pub u: ?User; pub items: ?[]i64; }
        \\@func mutate(h: *Holder) {
        \\    @if (h.u != null) {
        \\        h.u.name = "changed";
        \\    }
        \\    @if (h.items != null) {
        \\        h.items[0] = 9;
        \\        print(h.items[0]);
        \\    }
        \\}
        \\@func show(h: *Holder) {
        \\    @if (h.u != null) {
        \\        print(h.u.name);
        \\    }
        \\}
        \\pub @func main() {
        \\    $arr: []i64 = [1, 2];
        \\    $h = Holder { u: User { name: "a" }, items: arr };
        \\    mutate(&h);
        \\    show(&h);
        \\}
    ;
    try helpers.expectNativeStdout(allocator, writes, "9\nchanged\n");
}

test "typecheck: @memcpy and @memset take writable buffers of one element type" {
    const allocator = std.testing.allocator;
    const ok_src =
        \\\\pub @func main() {
        \\\\    $a: [4]u8 = @zeroed([4]u8);
        \\\\    $b: [4]u8 = @zeroed([4]u8);
        \\\\    @memcpy(a, b);
        \\\\    @memset(a, 0);
        \\\\    $src: []u8 = @sliceOf(@ptrFromInt(*u8, @addrOf(b)), 4);
        \\\\    $dst: []u8 = @sliceOf(@ptrFromInt(*u8, @addrOf(a)), 4);
        \\\\    @memcpy(dst, src);
        \\\\    @memset(dst, 1);
        \\\\    print(dst[0]);
        \\\\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, ok_src, null, true);
    defer analyzed.deinit();

    const const_dest =
        \\\\pub @func main() {
        \\\\    $s = "text";
        \\\\    @memset(s, 0);
        \\\\}
    ;
    try helpers.expectCompileFail(allocator, const_dest);

    const element_mismatch =
        \\\\pub @func main() {
        \\\\    $a: [4]u8 = @zeroed([4]u8);
        \\\\    $b: [2]i64 = @zeroed([2]i64);
        \\\\    @memcpy(a, b);
        \\\\}
    ;
    try helpers.expectCompileFail(allocator, element_mismatch);

    const length_mismatch =
        \\\\pub @func main() {
        \\\\    $a: [4]u8 = @zeroed([4]u8);
        \\\\    $b: [8]u8 = @zeroed([8]u8);
        \\\\    @memcpy(a, b);
        \\\\}
    ;
    try helpers.expectCompileFail(allocator, length_mismatch);

    const not_a_buffer =
        \\\\pub @func main() {
        \\\\    $n: i64 = 1;
        \\\\    @memset(n, 0);
        \\\\}
    ;
    try helpers.expectCompileFail(allocator, not_a_buffer);
}
