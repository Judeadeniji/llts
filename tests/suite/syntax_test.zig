//! Helper-only grammar coverage (scan/parse). No analyze / emit / run.
//! Each case lists checklist ids it covers; the test fails if any COVERAGE.md id is missing.

const std = @import("std");
const helpers = @import("helpers.zig");

const Case = struct {
    covers: []const []const u8,
    source: []const u8,
    /// When non-null, expect a scan or parse diagnostic containing this needle.
    fail_needle: ?[]const u8 = null,
};

const cases = [_]Case{

    .{
        .covers = &.{ "lex.comment", "lex.ident", "lex.register", "lex.whitespace", "stmt.decl", "ast.declaration", "ast.literal", "ast.primary", "delim.semicolon", "kw.true", "kw.false", "lit.bool" },
        .source =
        \\# a comment
        \\$x = 1;
        \\$y = true;
        \\$z = false;
        ,
    },
    .{
        .covers = &.{ "lit.int.dec", "lit.int.hex", "lit.int.bin", "lit.int.oct", "lit.int.underscore", "lit.float", "lit.float.sci", "stmt.decl" },
        .source =
        \\$a = 42;
        \\$b = 0x2A;
        \\$c = 0b101010;
        \\$d = 0o52;
        \\$e = 1_000_000;
        \\$f = 3.14;
        \\$g = 1e6;
        \\$h = 2.5e-3;
        ,
    },
    .{
        .covers = &.{ "lit.string.plain", "lit.string.escapes", "lit.string.single_quote", "lit.null", "kw.null", "stmt.decl" },
        .source =
        \\$a = "hello";
        \\$b = "a\nb\tc\\";
        \\$c = 'x';
        \\$d = null;
        ,
    },
    .{
        .covers = &.{ "lit.template.plain", "lit.template.hole", "stmt.decl", "expr.call", "intrinsic.concat", "ast.call" },
        .source =
        \\$name = "a";
        \\$t = ```
        \\hi
        \\```;
        \\$u = ```
        \\hello ${name}
        \\```;
        ,
    },
    .{
        .covers = &.{ "stmt.decl", "stmt.decl.typed", "stmt.decl.pub", "stmt.decl.const", "dir.const", "kw.pub", "type.named", "delim.colon", "lex.register" },
        .source =
        \\$x = 1;
        \\$y: i64 = 2;
        \\@const $Z = 3;
        \\pub $w = 4;
        \\pub @const $P = 5;
        ,
    },
    .{
        .covers = &.{ "stmt.func", "stmt.func.pub", "stmt.func.params", "stmt.func.rest", "stmt.func.optional_param", "stmt.func.return_type", "stmt.func.nested", "stmt.func.anon", "dir.func", "ast.function_decl", "ast.params", "ast.block", "ctrl.block", "ctrl.return", "ctrl.return.value", "kw.return", "kw.pub", "delim.paren", "delim.brace", "delim.ellipsis", "delim.question", "ast.return_expr" },
        .source =
        \\@func bare() {}
        \\pub @func exported() {}
        \\@func with_params(a: i64, b: i64) {}
        \\@func with_ret(a: i64): i64 { return a; }
        \\@func with_opt(a?: i64): i64 { return 0; }
        \\@func with_rest(...xs: i64) {}
        \\@func outer() {
        \\    @func inner() { return; }
        \\    $f = @func(x: i64): i64 { return x; };
        \\}
        ,
    },
    .{
        .covers = &.{ "stmt.struct", "stmt.struct.fields", "stmt.struct.defaults", "stmt.struct.methods", "stmt.struct.static", "stmt.struct.generic", "stmt.struct.pub_field", "stmt.struct.readonly", "dir.struct", "ast.struct_decl", "kw.static", "kw.pub", "expr.struct_init", "ast.struct_init" },
        .source =
        \\@struct Point {
        \\    pub x: i64;
        \\    readonly y: i64 = 0;
        \\    @func len(self: *Point): i64 { return self.x; }
        \\    static @func origin(): Point { return Point { x: 0, y: 0 }; }
        \\}
        \\@struct Box(T: type) {
        \\    value: T;
        \\}
        ,
    },
    .{
        .covers = &.{ "stmt.enum", "stmt.enum.values", "stmt.error_set", "stmt.type", "stmt.alias", "dir.enum", "dir.error", "dir.type", "dir.alias", "ast.enum_decl", "ast.error_decl", "ast.type_decl" },
        .source =
        \\@enum Color { Red, Green = 2, Blue }
        \\@error Io { NotFound, Denied }
        \\@type UserId = i64;
        \\@alias Id = i64;
        ,
    },
    .{
        .covers = &.{ "stmt.extern.func", "stmt.extern.struct", "stmt.extern.data", "dir.extern", "ast.extern_decl" },
        .source =
        \\@extern "c" @func puts(s: *u8): i32;
        \\@extern "c" @struct timespec { tv_sec: i64; tv_nsec: i64; }
        \\@extern "c" errno: i32;
        ,
    },
    .{
        .covers = &.{ "ctrl.if", "ctrl.else", "ctrl.if.capture", "ctrl.switch", "ctrl.switch.else", "ctrl.for.range", "ctrl.for.cond", "ctrl.for.iter", "ctrl.for.capture", "ctrl.label", "ctrl.break", "ctrl.break.value", "ctrl.continue", "ctrl.defer", "ctrl.errdefer", "dir.if", "dir.else", "dir.switch", "dir.for", "kw.break", "kw.continue", "kw.defer", "kw.errdefer", "ast.if_expr", "ast.switch_expr", "ast.for_expr", "ast.break_expr", "ast.continue_expr", "ast.defer_stmt", "op.bin.range", "op.bin.fat_arrow", "expr.array_lit", "ast.array_literal", "delim.comma" },
        .source =
        \\@func main() {
        \\    $o: ?i64 = 1;
        \\    @if (o) |v| { }
        \\    @if (true) { } @else { }
        \\    @switch (1) {
        \\        1 => { break 1; },
        \\        @else => { break 0; },
        \\    }
        \\    @for (0..3) |i| { }
        \\    @for (i < 3) { }
        \\    $items = [1, 2];
        \\    @for (items) |it| { }
        \\    loop: @for (0..3) |i| {
        \\        @if (i == 1) { continue :loop; }
        \\        @if (i == 2) { break :loop; }
        \\    }
        \\    defer { }
        \\    errdefer { }
        \\}
        ,
    },
    .{
        .covers = &.{ "type.ptr", "type.ptr.opt", "type.opt", "type.slice", "type.slice.const", "type.array", "type.tuple", "type.union", "type.intersect", "type.shape", "type.func", "type.named", "ast.pointer_type", "ast.array_type", "ast.tuple_type", "ast.union_type", "ast.intersection_type", "ast.shape_type", "ast.func_type", "kw.const", "op.bin.bitor", "op.bin.bitand", "delim.question" },
        .source =
        \\@alias A = *i64;
        \\@alias B = ?*i64;
        \\@alias C = ?i64;
        \\@alias D = []u8;
        \\@alias E = const []u8;
        \\@alias F = [4]u8;
        \\@alias G = [i64, string];
        \\@alias H = i64 | string;
        \\@alias I = { x: i64; } & { y: i64; };
        \\@alias J = { x: i64; y: i64; };
        \\@alias K = @func(i64): i64;
        \\@alias L = i64;
        ,
    },
    .{
        .covers = &.{ "expr.call", "expr.member", "expr.index", "expr.slice", "expr.slice.open", "expr.unwrap", "expr.try", "expr.pipe", "expr.struct_init", "expr.struct_init.infer", "expr.comptime", "expr.error", "expr.group", "expr.assign", "expr.binary", "expr.unary", "dir.comptime", "kw.error", "ast.call", "ast.member", "ast.index", "ast.unwrap_expr", "ast.try_expr", "ast.struct_init", "ast.comptime_expr", "ast.error_expr", "ast.assignment", "ast.binary", "ast.unary", "op.bin.pipe", "delim.dot", "delim.dot_question", "delim.bracket", "op.unary.neg", "op.unary.not", "op.unary.bitnot", "op.unary.addr", "op.unary.deref", "lex.ident" },
        .source =
        \\@struct S { x: i64; }
        \\@func f(a: i64): i64 { return a; }
        \\@func main() {
        \\    $s = S { x: 1 };
        \\    $t = { x: 1 };
        \\    $n = -1;
        \\    $b = !true;
        \\    $x = ~0;
        \\    $p = &s;
        \\    $v = *p;
        \\    $c = f(1);
        \\    $m = s.x;
        \\    $arr = [1, 2, 3];
        \\    $i = arr[0];
        \\    $sl = arr[0..2];
        \\    $sl2 = arr[..];
        \\    $o: ?i64 = 1;
        \\    $u = o.?;
        \\    $e = error("x");
        \\    $r = f(1)?;
        \\    $q = 1 |> f();
        \\    $g = (1 + 2);
        \\    $ct = @comptime 1;
        \\    n = 2;
        \\}
        ,
    },
    .{
        .covers = &.{ "op.bin.plus", "op.bin.minus", "op.bin.star", "op.bin.slash", "op.bin.percent", "op.bin.caret", "op.bin.eq", "op.bin.neq", "op.bin.gt", "op.bin.gte", "op.bin.lt", "op.bin.lte", "op.bin.and", "op.bin.or", "op.bin.pow2", "op.bin.bitand", "op.bin.bitor", "op.bin.bitxor", "op.bin.shl", "op.bin.shr", "op.bin.wrap_add", "op.bin.wrap_sub", "op.bin.wrap_mul", "op.bin.coalesce", "expr.binary", "ast.binary" },
        .source =
        \\@func main() {
        \\    $a = 1 + 2 - 3 * 4 / 5 % 6;
        \\    $b = 2 ^ 3;
        \\    $c = 2 ** 3;
        \\    $d = 1 == 1;
        \\    $e = 1 != 2;
        \\    $f = 1 < 2;
        \\    $g = 1 <= 2;
        \\    $h = 2 > 1;
        \\    $i = 2 >= 1;
        \\    $j = true && false;
        \\    $k = true || false;
        \\    $l = 1 & 2;
        \\    $m = 1 | 2;
        \\    $n = 1 ~ 2;
        \\    $o = 1 << 2;
        \\    $p = 8 >> 1;
        \\    $q = 1 +% 2;
        \\    $r = 1 -% 2;
        \\    $s = 1 *% 2;
        \\    $t: ?i64 = null;
        \\    $u = t ?? 0;
        \\}
        ,
    },
    .{
        .covers = &.{ "op.assign.assign", "op.assign.plus_eq", "op.assign.minus_eq", "op.assign.star_eq", "op.assign.pow_eq", "op.assign.slash_eq", "op.assign.percent_eq", "op.assign.caret_eq", "op.assign.and_eq", "op.assign.or_eq", "op.assign.bitand_eq", "op.assign.bitor_eq", "op.assign.bitxor_eq", "op.assign.shl_eq", "op.assign.shr_eq", "expr.assign", "ast.assignment" },
        .source =
        \\@func main() {
        \\    $x = 1;
        \\    x = 2;
        \\    x += 1;
        \\    x -= 1;
        \\    x *= 2;
        \\    x **= 2;
        \\    x /= 2;
        \\    x %= 2;
        \\    x ^= 1;
        \\    $b = true;
        \\    b &&= false;
        \\    b ||= true;
        \\    x &= 1;
        \\    x |= 1;
        \\    x ~= 1;
        \\    x <<= 1;
        \\    x >>= 1;
        \\}
        ,
    },
    .{
        .covers = &.{ "intrinsic.import", "intrinsic.asm", "intrinsic.as", "intrinsic.typeOf", "intrinsic.isError", "intrinsic.sizeOf", "intrinsic.alignOf", "intrinsic.zeroed", "intrinsic.nameOf", "intrinsic.fieldCount", "intrinsic.fieldName", "intrinsic.fieldType", "intrinsic.fieldOffset", "intrinsic.addrOf", "intrinsic.concat", "intrinsic.sliceOf", "intrinsic.bytesOf", "intrinsic.fromBytes", "intrinsic.ptrFromInt", "intrinsic.memcpy", "intrinsic.memset", "intrinsic.fail", "intrinsic.new", "intrinsic.constCast", "intrinsic.alignCast", "dir.import", "expr.call" },
        .source =
        \\@struct S { x: i64; }
        \\@const $m = @import("./x.lls");
        \\@func main() {
        \\    @asm("nop");
        \\    $a = @as(i64, 1);
        \\    $b = @typeOf(1);
        \\    $c = @isError(1);
        \\    $d = @sizeOf(S);
        \\    $e = @alignOf(S);
        \\    $f = @zeroed(S);
        \\    $g = @nameOf(S);
        \\    $h = @fieldCount(S);
        \\    $i = @fieldName(S, 0);
        \\    $j = @fieldType(S, "x");
        \\    $k = @fieldOffset(S, "x");
        \\    $s = S { x: 1 };
        \\    $l = @addrOf(s);
        \\    $n = @concat(0, "a", "b");
        \\    $p: *u8 = @ptrFromInt(*u8, 0);
        \\    $sl = @sliceOf(p, 0);
        \\    $by = @bytesOf(s);
        \\    $fb = @fromBytes(S, by);
        \\    @memcpy(by, by);
        \\    @memset(by, 0);
        \\    @fail("x");
        \\    @new(1);
        \\    @constCast(p);
        \\    @alignCast(p);
        \\}
        ,
    },
    .{
        .covers = &.{ "fail.unknown_at" },
        .source =
        \\@notARealThing
        ,
        .fail_needle = "Unknown compiler keyword",
    },
    .{
        .covers = &.{ "fail.dollar_in_expr" },
        .source =
        \\@func main() { $x; }
        ,
        .fail_needle = "'$' is only used",
    },
    .{
        .covers = &.{ "fail.unclosed_paren" },
        .source =
        \\@func main( {
        ,
        .fail_needle = "Expected",
    },
    .{
        .covers = &.{ "fail.unclosed_brace" },
        .source =
        \\@func main() {
        ,
        .fail_needle = "Unclosed",
    },
    .{
        .covers = &.{ "fail.empty_template_hole" },
        .source =
        \\$t = ```
        \\${}
        \\```;
        ,
        .fail_needle = "empty",
    },
    .{
        .covers = &.{ "fail.unterminated_string" },
        .source =
        \\$x = "abc
        ,
        .fail_needle = "Unterminated",
    },
    .{
        .covers = &.{ "fail.single_backtick" },
        .source =
        \\$x = `hi`;
        ,
        .fail_needle = "backtick",
    },
    .{
        .covers = &.{ "fail.invalid_escape" },
        .source =
        \\$x = "\uZZZZ";
        ,
        .fail_needle = "Invalid",
    },
    .{
        .covers = &.{ "fail.extern_nested" },
        .source =
        \\@func main() {
        \\    @extern "c" @func puts(s: *u8): i32;
        \\}
        ,
        .fail_needle = "file scope",
    },
    .{
        .covers = &.{ "ctrl.block.label", "ctrl.break.value", "ctrl.label", "expr.assign", "ast.block", "ast.break_expr" },
        .source =
        \\@func main() {
        \\    $value = compute: {
        \\        break :compute 1;
        \\    };
        \\}
        ,
    },
    .{
        .covers = &.{ "kw.const.literal", "lit.string.plain", "stmt.decl", "type.named" },
        .source =
        \\$b = const "hello";
        \\$status: "ok" = "ok";
        ,
    },
    .{
        .covers = &.{ "intrinsic.asm", "intrinsic.asm.operands", "expr.asm", "lit.template.plain", "lit.template.hole" },
        .source =
        \\@func main() {
        \\    $left: i64 = 1;
        \\    $right: i64 = 2;
        \\    $sum = @asm(i64, ```
        \\        movq %[left], %[result]
        \\        addq %[right], %[result]
        \\        : [result] "=&r" (-> i64)
        \\        : [left] "r" (${left}),
        \\          [right] "r" (${right})
        \\        : "cc", "memory"
        \\    ```);
        \\}
        ,
    },
    .{
        .covers = &.{ "type.ptr.multi", "type.ptr", "ast.pointer_type", "stmt.alias" },
        .source =
        \\@alias PP = **i64;
        ,
    },
    .{
        .covers = &.{ "lit.string.hex_escape", "lit.string.escapes", "stmt.decl" },
        .source =
        \\$a = "\x41\u0062";
        ,
    },
};

fn parseChecklistIds(allocator: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |id| allocator.free(id);
        out.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const id = blk: {
            if (std.mem.startsWith(u8, trimmed, "- [ ] ")) break :blk std.mem.trim(u8, trimmed["- [ ] ".len..], " \t");
            if (std.mem.startsWith(u8, trimmed, "- [x] ")) break :blk std.mem.trim(u8, trimmed["- [x] ".len..], " \t");
            break :blk null;
        };
        if (id) |i| {
            if (i.len == 0) continue;
            try out.append(allocator, try allocator.dupe(u8, i));
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn freeIds(allocator: std.mem.Allocator, ids: []const []const u8) void {
    for (ids) |id| allocator.free(id);
    allocator.free(ids);
}

test "syntax: helper-only grammar coverage" {
    const allocator = std.testing.allocator;

    const coverage_text = try std.fs.cwd().readFileAlloc(allocator, "tests/syntax/COVERAGE.md", 1024 * 1024);
    defer allocator.free(coverage_text);
    const checklist = try parseChecklistIds(allocator, coverage_text);
    defer freeIds(allocator, checklist);

    var covered = std.StringHashMap(void).init(allocator);
    defer covered.deinit();

    for (cases, 0..) |case, idx| {
        if (case.fail_needle) |needle| {
            helpers.expectScanOrParseFail(allocator, case.source, needle) catch |err| {
                std.debug.print("fail case {d} did not match needle '{s}'\n{s}\n", .{ idx, needle, case.source });
                return err;
            };
        } else {
            helpers.expectParseOk(allocator, case.source) catch |err| {
                std.debug.print("ok case {d} failed to parse:\n{s}\n", .{ idx, case.source });
                return err;
            };
        }
        for (case.covers) |id| {
            try covered.put(id, {});
        }
    }

    var unknown: usize = 0;
    var cit = covered.keyIterator();
    while (cit.next()) |key| {
        var found = false;
        for (checklist) |id| {
            if (std.mem.eql(u8, id, key.*)) {
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.print("unknown cover id '{s}'\n", .{key.*});
            unknown += 1;
        }
    }
    if (unknown != 0) return error.UnknownCoverId;

    var missing: usize = 0;
    for (checklist) |id| {
        if (!covered.contains(id)) {
            std.debug.print("uncovered checklist id: {s}\n", .{id});
            missing += 1;
        }
    }
    if (missing != 0) {
        std.debug.print("{d} uncovered id(s) of {d}\n", .{ missing, checklist.len });
        return error.IncompleteGrammarCoverage;
    }
}
