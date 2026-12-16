//! Native runtime unit tests — semantics and trap messages.

const std = @import("std");
const testing = std.testing;
const rt = @import("runtime");
const arith = rt.arith;
const mem = rt.mem;
const print = rt.print;
const err = rt.err;
const Context = rt.Context;
const io = rt.io;
const trace = rt.trace;

// --- arith: overflow message format ---------------------------------------

test "arith: overflow messages are exact" {
    var buf: [192]u8 = undefined;
    const add_msg = try arith.formatOverflow(&buf, .add, "i64");
    try testing.expectEqualStrings(
        "Integer overflow: addition exceeds 'i64'; did you mean '+%'?",
        add_msg,
    );
    const sub_msg = try arith.formatOverflow(&buf, .sub, "i64");
    try testing.expectEqualStrings(
        "Integer overflow: subtraction exceeds 'i64'; did you mean '-%'?",
        sub_msg,
    );
    const mul_msg = try arith.formatOverflow(&buf, .mul, "u8");
    try testing.expectEqualStrings(
        "Integer overflow: multiplication exceeds 'u8'; did you mean '*%'?",
        mul_msg,
    );
    // Division has no wrapping alternative to suggest.
    const div_msg = try arith.formatOverflow(&buf, .div, "i64");
    try testing.expectEqualStrings("Integer overflow: division exceeds 'i64'", div_msg);
}

test "arith: shift range message is exact" {
    var buf: [64]u8 = undefined;
    const msg = try arith.formatShiftOutOfRange(&buf, 64);
    try testing.expectEqualStrings("Shift amount out of range 0..63 (got 64)", msg);
    const neg = try arith.formatShiftOutOfRange(&buf, -1);
    try testing.expectEqualStrings("Shift amount out of range 0..63 (got -1)", neg);
}

// --- arith: i64 checked / wrapping -----------------------------------------

test "arith: checked add/sub/mul trap on overflow" {
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    try testing.expectError(error.RuntimeError, arith.add(std.math.maxInt(i64), 1));
    try testing.expectError(error.RuntimeError, arith.add(std.math.minInt(i64), -1));
    try testing.expectError(error.RuntimeError, arith.sub(std.math.minInt(i64), 1));
    try testing.expectError(error.RuntimeError, arith.sub(std.math.maxInt(i64), -1));
    try testing.expectError(error.RuntimeError, arith.mul(std.math.maxInt(i64), 2));
    try testing.expectError(error.RuntimeError, arith.mul(std.math.minInt(i64), -1));
}

test "arith: checked add/sub/mul exact at the boundary" {
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), try arith.add(std.math.maxInt(i64) - 1, 1));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), try arith.add(std.math.minInt(i64) + 1, -1));
    // 0 - (minInt+1) = maxInt — fits, no trap.
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), arith.sub(0, std.math.minInt(i64) + 1) catch unreachable);
    // 0 - minInt would be minInt's negation — overflow, traps.
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    try testing.expectError(error.RuntimeError, arith.sub(0, std.math.minInt(i64)));
}

test "arith: wrapping add/sub/mul" {
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), arith.addWrap(std.math.maxInt(i64), 1));
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), arith.addWrap(std.math.minInt(i64), -1));
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), arith.subWrap(std.math.minInt(i64), 1));
    // 0 -% minInt = minInt (negating minInt wraps to itself).
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), arith.subWrap(0, std.math.minInt(i64)));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), arith.mulWrap(std.math.minInt(i64), -1));
    try testing.expectEqual(@as(i64, 6), arith.mulWrap(2, 3));
}

test "arith: div/rem semantics" {
    try testing.expectEqual(@as(i64, 3), try arith.div(7, 2));
    try testing.expectEqual(@as(i64, -3), try arith.div(-7, 2)); // @divTrunc
    try testing.expectEqual(@as(i64, -3), try arith.div(7, -2));
    try testing.expectEqual(@as(i64, 3), try arith.div(-7, -2));
    try testing.expectEqual(@as(i64, 1), try arith.rem(7, 3));
    try testing.expectEqual(@as(i64, -1), try arith.rem(-7, 3)); // @rem keeps dividend sign
    try testing.expectEqual(@as(i64, 1), try arith.rem(7, -3));
}

test "arith: div/rem traps" {
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    try testing.expectError(error.RuntimeError, arith.div(1, 0));
    try testing.expectError(error.RuntimeError, arith.rem(1, 0));
    try testing.expectError(error.RuntimeError, arith.div(std.math.minInt(i64), -1));
}

test "arith: pow" {
    try testing.expectEqual(@as(i64, 1024), arith.pow(2, 10));
    try testing.expectEqual(@as(i64, 1), arith.pow(0, 0));
    try testing.expectEqual(@as(i64, 0), arith.pow(0, 5));
    try testing.expectEqual(@as(i64, 0), arith.pow(5, -1)); // negative exp → 0
    // Wrapping: large powers wrap via *%.
    const big = arith.pow(2, 62);
    try testing.expectEqual(@as(i64, 1 << 62), big);
    const wrapped = arith.pow(2, 63);
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), wrapped);
}

test "arith: neg" {
    try testing.expectEqual(@as(i64, -5), try arith.neg(5));
    try testing.expectEqual(@as(i64, 5), try arith.neg(-5));
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    try testing.expectError(error.RuntimeError, arith.neg(std.math.minInt(i64)));
}

test "arith: shifts" {
    try testing.expectEqual(@as(i64, 1024), try arith.shl(1, 10));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), try arith.shl(1, 63)); // bit 63 set
    try testing.expectEqual(@as(i64, -1), try arith.shr(std.math.minInt(i64), 63)); // arithmetic
    try testing.expectEqual(@as(i64, -4), try arith.shr(-8, 1)); // arithmetic
    try testing.expectEqual(@as(i64, 4), try arith.shr(8, 1));
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    try testing.expectError(error.RuntimeError, arith.shl(1, 64));
    try testing.expectError(error.RuntimeError, arith.shl(1, -1));
    try testing.expectError(error.RuntimeError, arith.shr(1, 64));
}

test "arith: bitwise" {
    try testing.expectEqual(@as(i64, 0b1000), arith.band(0b1100, 0b1010));
    try testing.expectEqual(@as(i64, 0b1110), arith.bor(0b1100, 0b1010));
    try testing.expectEqual(@as(i64, 0b0110), arith.bxor(0b1100, 0b1010));
    try testing.expectEqual(@as(i64, ~@as(i64, 0)), arith.bnot(0));
}

test "arith: width-typed bitwise not normalises to width" {
    // Unsigned widths zero-extend the complemented bits.
    try testing.expectEqual(@as(i64, 1), arith.bnotWidth(.u1, 0));
    try testing.expectEqual(@as(i64, 0), arith.bnotWidth(.u1, 1));
    try testing.expectEqual(@as(i64, 255), arith.bnotWidth(.u8, 0));
    try testing.expectEqual(@as(i64, 240), arith.bnotWidth(.u8, 0x0f));
    try testing.expectEqual(@as(i64, 0), arith.bnotWidth(.u8, 255));
    try testing.expectEqual(@as(i64, 65535), arith.bnotWidth(.u16, 0));
    try testing.expectEqual(@as(i64, 0xffffffff), arith.bnotWidth(.u32, 0));
    // u64 keeps the full two's-complement bit pattern.
    try testing.expectEqual(~@as(i64, 0), arith.bnotWidth(.u64, 0));
    // Signed widths sign-extend the complemented bits.
    try testing.expectEqual(@as(i64, -1), arith.bnotWidth(.i8, 0));
    try testing.expectEqual(@as(i64, -128), arith.bnotWidth(.i8, 0x7f));
    try testing.expectEqual(@as(i64, 127), arith.bnotWidth(.i8, -128));
    try testing.expectEqual(@as(i64, 0), arith.bnotWidth(.i16, -1));
    try testing.expectEqual(~@as(i64, 0), arith.bnotWidth(.i64, 0));
}

// --- arith: typed ops -------------------------------------------------------

test "arith: typed checked traps at declared width" {
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    try testing.expectError(error.RuntimeError, arith.addChecked(.i8, 100, 30)); // 130 > 127
    try testing.expectError(error.RuntimeError, arith.addChecked(.i8, -120, -10));
    try testing.expectError(error.RuntimeError, arith.subChecked(.u8, 0, 1));
    try testing.expectError(error.RuntimeError, arith.mulChecked(.u8, 200, 2));
    try testing.expectError(error.RuntimeError, arith.addChecked(.i64, std.math.maxInt(i64), 1));
    try testing.expectError(error.RuntimeError, arith.addChecked(.isize, std.math.maxInt(i64), 1));
}

test "arith: typed wrap truncates to width" {
    try testing.expectEqual(@as(i64, -126), arith.addWrapped(.i8, 100, 30)); // 130 as i8
    try testing.expectEqual(@as(i64, 44), arith.addWrapped(.u8, 200, 100)); // 300 & 0xff
    try testing.expectEqual(@as(i64, 0xff), arith.subWrapped(.u8, 0, 1));
    try testing.expectEqual(@as(i64, -1), arith.subWrapped(.i16, 0, 1));
    // i16 mul wrap: 200 * 200 = 40000 → low 16 bits = 40000 - 65536 = -25536
    try testing.expectEqual(@as(i64, -25536), arith.mulWrapped(.i16, 200, 200));
    // i64 fast path
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), arith.addWrapped(.i64, std.math.maxInt(i64), 1));
}

test "arith: typed within-range results" {
    try testing.expectEqual(@as(i64, 127), try arith.addChecked(.i8, 100, 27));
    try testing.expectEqual(@as(i64, -128), try arith.addChecked(.i8, -100, -28));
    try testing.expectEqual(@as(i64, 255), try arith.addChecked(.u8, 200, 55));
    try testing.expectEqual(@as(i64, 0), try arith.subChecked(.u8, 0, 0));
}

test "arith: proven operations match checked results" {
    try testing.expectEqual(try arith.add(20, 22), arith.addProven(.i64, 20, 22));
    try testing.expectEqual(try arith.subChecked(.i16, -100, 27), arith.subProven(.i16, -100, 27));
    try testing.expectEqual(try arith.mulChecked(.u32, 20_000, 20_000), arith.mulProven(.u32, 20_000, 20_000));
}

test "arith: ltWidth" {
    try testing.expect(arith.ltWidth(.i64, 1, 2));
    try testing.expect(!arith.ltWidth(.i64, 2, 1));
    try testing.expect(!arith.ltWidth(.i64, 2, 2));
    try testing.expect(arith.ltWidth(.i8, -5, 5));
}

test "arith: typed u64 ops stay unsigned" {
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    const u64_max: i64 = @bitCast(@as(u64, 0xffff_ffff_ffff_ffff));
    const u64_high: i64 = @bitCast(@as(u64, 1 << 63));
    try testing.expectEqual(1 << 62, try arith.divWidth(.u64, u64_high, 2));
    try testing.expectEqual(1, try arith.remWidth(.u64, u64_max, 2));
    try testing.expectEqual(1, try arith.shrWidth(.u64, u64_high, 63));
    try testing.expect(arith.gtWidth(.u64, u64_max, 1));
    try testing.expect(!arith.ltWidth(.u64, u64_max, 1));
    try testing.expect(arith.geWidth(.u64, u64_max, u64_max));
    try testing.expectError(error.RuntimeError, arith.addChecked(.u64, u64_max, 1));
    try testing.expectEqual(u64_max, try arith.addChecked(.u64, u64_max, 0));
    try testing.expectEqual(1, arith.addWrapped(.u64, u64_max, 2));
}

test "arith: typed narrow ops normalise and wrap" {
    try testing.expectEqual(127, try arith.addChecked(.i8, 100, 27));
    try testing.expectEqual(-64, try arith.shrWidth(.i8, -128, 1));
    try testing.expectEqual(0, try arith.shrWidth(.u8, 255, 10));
    try testing.expectEqual(-128, arith.powWidth(.i8, 2, 7));
    try testing.expectEqual(0, arith.powWidth(.u8, 2, 8));
    try testing.expectEqual(-3, try arith.divWidth(.i32, -7, 2));
    try testing.expectEqual(-1, try arith.remWidth(.i32, -7, 3));
    try testing.expectEqual(0, try arith.remWidth(.i8, -128, -1));
}

test "arith: typed narrow ops trap" {
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    try testing.expectError(error.RuntimeError, arith.divWidth(.i8, -128, -1));
    try testing.expectError(error.RuntimeError, arith.shlWidth(.u8, 1, 8));
    try testing.expectError(error.RuntimeError, arith.negWidth(.u8, 5));
    try testing.expectError(error.RuntimeError, arith.negWidth(.u64, 5));
}

test "arith: typed negation handles literals at the declared width" {
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    // `-128` arrives as the positive literal `128`; only the result is checked.
    try testing.expectEqual(-128, try arith.negWidth(.i8, 128));
    try testing.expectEqual(-5, try arith.negWidth(.i64, 5));
    try testing.expectEqual(0, try arith.negWidth(.u8, 0));
    try testing.expectEqual(0, try arith.negWidth(.u64, 0));
    try testing.expectError(error.RuntimeError, arith.negWidth(.i8, -128));
}

// --- arith: floats ----------------------------------------------------------

test "arith: f64 semantics" {
    try testing.expectEqual(@as(f64, 4.5), arith.addF64(2.0, 2.5));
    try testing.expectEqual(@as(f64, -0.5), arith.subF64(2.0, 2.5));
    try testing.expectEqual(@as(f64, 5.0), arith.mulF64(2.0, 2.5));
    try testing.expectEqual(@as(f64, 0.5), try arith.divF64(1.0, 2.0));
    try testing.expectEqual(@as(f64, 1024.0), arith.powF64(2.0, 10.0));
    try testing.expectEqual(@as(f64, -3.5), arith.negF64(3.5));
    // mod is @mod (floored), not @rem.
    try testing.expectEqual(@as(f64, 0.5), try arith.modF64(-7.5, 2.0));
    try testing.expectEqual(@as(f64, 1.0), try arith.modF64(7.0, 2.0));
}

test "arith: f64 div/mod trap on zero" {
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    try testing.expectError(error.RuntimeError, arith.divF64(1.0, 0.0));
    try testing.expectError(error.RuntimeError, arith.modF64(1.0, 0.0));
}

test "arith: f32 preserved" {
    try testing.expectEqual(@as(f32, 4.5), arith.addF32(2.0, 2.5));
    try testing.expectEqual(@as(f32, 0.5), try arith.divF32(1.0, 2.0));
    try testing.expectEqual(@as(f32, 1.25), arith.mulF32(2.5, 0.5));
    try testing.expectEqual(@as(f32, 1024.0), arith.powF32(2.0, 10.0));
    rt.io.silence_stderr = true;
    defer rt.io.silence_stderr = false;
    try testing.expectError(error.RuntimeError, arith.divF32(1.0, 0.0));
    try testing.expectError(error.RuntimeError, arith.modF32(1.0, 0.0));
}

// --- arith: comparisons -----------------------------------------------------

test "arith: comparisons" {
    try testing.expect(arith.ltI64(1, 2));
    try testing.expect(arith.leI64(2, 2));
    try testing.expect(arith.gtI64(3, 2));
    try testing.expect(arith.geI64(2, 2));
    // Exact beyond 2^53 (comparison does not route through f64).
    const big = @as(i64, 1) << 62;
    try testing.expect(arith.gtI64(big + 1, big));
    try testing.expect(arith.ltF64(1.5, 2.5));
    try testing.expect(arith.geF64(2.5, 2.5));
    try testing.expect(arith.ltF32(1.5, 2.5));
    try testing.expect(arith.eqI64(3, 3));
    try testing.expect(!arith.eqI64(3, 4));
    try testing.expect(arith.eqF64(2.5, 2.5));
    try testing.expect(arith.eqF64(0.0, -0.0)); // IEEE: -0 == 0
    try testing.expect(!arith.eqF64(std.math.nan(f64), std.math.nan(f64)));
    try testing.expect(arith.eqBool(true, true));
    try testing.expect(!arith.eqBool(true, false));
    try testing.expect(arith.eqStr("ab", "ab"));
    try testing.expect(!arith.eqStr("ab", "ac"));
    try testing.expect(arith.eqStr("", ""));
}

// --- context ----------------------------------------------------------------

test "context: init / alloc / leaveFrame rewind" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 1024,
        .immortal_capacity = 1024,
    });
    defer ctx.deinit();

    const mark = ctx.enterFrame();
    const a = try ctx.allocFrame(16, 8);
    try testing.expectEqual(@as(usize, 16), a.len);
    const a_ptr = @intFromPtr(a.ptr);

    const b = try ctx.allocFrame(32, 8);
    try testing.expect(@intFromPtr(b.ptr) > a_ptr);

    ctx.leaveFrame(mark);

    // Rewound space is reusable at the same address.
    const c = try ctx.allocFrame(64, 8);
    try testing.expectEqual(@as(usize, 64), c.len);
    try testing.expectEqual(a_ptr, @intFromPtr(c.ptr));
}

test "context: alignment" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 1024,
        .immortal_capacity = 64,
    });
    defer ctx.deinit();

    const a = try ctx.allocFrame(1, 8);
    const b = try ctx.allocFrame(1, 8);
    try testing.expectEqual(@as(usize, 8), @intFromPtr(b.ptr) - @intFromPtr(a.ptr));

    const c = try ctx.allocImmortal(1, 16);
    const d = try ctx.allocImmortal(1, 16);
    try testing.expectEqual(@as(usize, 16), @intFromPtr(d.ptr) - @intFromPtr(c.ptr));
}

test "context: zero-length allocations are aligned and allocation-free" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 64,
        .immortal_capacity = 64,
    });
    defer ctx.deinit();

    const f = try ctx.allocFrame(0, 64);
    try testing.expectEqual(@as(usize, 0), f.len);
    try testing.expectEqual(@as(usize, 0), @intFromPtr(f.ptr) % 64);

    const i = try ctx.allocImmortal(0, 8);
    try testing.expectEqual(@as(usize, 0), i.len);
    try testing.expectEqual(@as(usize, 0), @intFromPtr(i.ptr) % 8);

    // A zero-byte request must not create a chunk.
    try testing.expectEqual(@as(usize, 0), ctx.stats().frame_committed);
    try testing.expectEqual(@as(usize, 0), ctx.stats().immortal_committed);
}

test "context: alignment is computed from the real chunk address" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 64,
        .immortal_capacity = 64,
        .max_chunk_capacity = 1024,
    });
    defer ctx.deinit();

    // Create a chunk whose base alignment is only 1.
    _ = try ctx.allocFrame(1, 1);
    const aligned = try ctx.allocFrame(1, 64);
    try testing.expectEqual(@as(usize, 0), @intFromPtr(aligned.ptr) % 64);

    // A released chunk is re-aligned when it comes back for a stronger request.
    const outer = ctx.enterFrame();
    const inner = ctx.enterFrame();
    _ = try ctx.allocFrame(512, 1);
    ctx.leaveFrame(inner);
    const reused = try ctx.allocFrame(512, 64);
    try testing.expectEqual(@as(usize, 0), @intFromPtr(reused.ptr) % 64);
    ctx.leaveFrame(outer);
}

test "context: rewinding a nested mark releases upper chunks and reuses a spare" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 64,
        .immortal_capacity = 64,
        .max_chunk_capacity = 1024,
    });
    defer ctx.deinit();

    const outer = ctx.enterFrame();
    _ = try ctx.allocFrame(32, 1);

    const inner = ctx.enterFrame();
    _ = try ctx.allocFrame(512, 1); // dedicated chunk above the inner mark
    const big = try ctx.allocFrame(600, 1);
    const big_ptr = @intFromPtr(big.ptr);

    ctx.leaveFrame(inner);

    // The released chunk is kept as a spare and reused at the same address.
    const again = try ctx.allocFrame(600, 1);
    try testing.expectEqual(big_ptr, @intFromPtr(again.ptr));

    ctx.leaveFrame(outer);
}

test "context: an empty watermark keeps one chunk instead of thrashing" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 64,
        .immortal_capacity = 64,
        .max_chunk_capacity = 1024,
    });
    defer ctx.deinit();

    var first_ptr: usize = 0;
    var committed_after_first: usize = 0;
    for (0..1000) |i| {
        const mark = ctx.enterFrame();
        const a = try ctx.allocFrame(16, 1);
        if (i == 0) {
            first_ptr = @intFromPtr(a.ptr);
            committed_after_first = ctx.stats().frame_committed;
        } else {
            try testing.expectEqual(first_ptr, @intFromPtr(a.ptr));
            try testing.expectEqual(committed_after_first, ctx.stats().frame_committed);
        }
        ctx.leaveFrame(mark);
    }

    // The base chunk is retained across empty-watermark rewinds; freeing it
    // would show up as zero committed bytes here (and thrash malloc/free).
    try testing.expect(ctx.stats().frame_committed > 0);
}

test "context: an empty watermark does not retain a huge transient chunk" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 64,
        .immortal_capacity = 64,
        .max_chunk_capacity = 128,
    });
    defer ctx.deinit();

    const mark = ctx.enterFrame();
    _ = try ctx.allocFrame(1024, 1);
    try testing.expect(ctx.stats().frame_committed > 0);
    ctx.leaveFrame(mark);
    try testing.expectEqual(@as(usize, 0), ctx.stats().frame_committed);
}

test "context: immortal is never rewound" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 256,
        .immortal_capacity = 256,
    });
    defer ctx.deinit();

    const lit = try ctx.allocImmortal(5, 1);
    @memcpy(lit, "hello");

    const mark = ctx.enterFrame();
    const scratch = try ctx.allocFrame(32, 1);
    @memset(scratch[0..32], 0xAB);
    ctx.leaveFrame(mark);

    // Immortal contents survive the frame exit.
    try testing.expectEqualStrings("hello", lit);
}

test "context: immortal loop watermark reclaims iteration boxes" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 64,
        .immortal_capacity = 64,
        .max_chunk_capacity = 4096,
    });
    defer ctx.deinit();

    // A box allocated before the loop must survive the loop watermark.
    const outer = try ctx.allocImmortal(8, 8);
    @memcpy(outer, "outer!!!");

    var first_ptr: usize = 0;
    var committed_after_first: usize = 0;
    for (0..10_000) |i| {
        const mark = ctx.enterImmortal();
        const box = try ctx.allocImmortal(8, 8);
        if (i == 0) {
            first_ptr = @intFromPtr(box.ptr);
            committed_after_first = ctx.stats().immortal_committed;
        } else {
            // The previous iteration's box is released, so the same address
            // comes back and committed bytes stay flat instead of appending.
            try testing.expectEqual(first_ptr, @intFromPtr(box.ptr));
            try testing.expectEqual(committed_after_first, ctx.stats().immortal_committed);
        }
        ctx.leaveImmortal(mark);
    }

    try testing.expectEqualStrings("outer!!!", outer);
}

test "context: owned slots are recycled instead of appended" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 64,
        .immortal_capacity = 64,
        .max_chunk_capacity = 4096,
    });
    defer ctx.deinit();

    var first_ptr: usize = 0;
    var committed_after_first: usize = 0;
    var slot: ?rt.Owned = null;
    for (0..10_000) |i| {
        if (slot) |old| ctx.freeOwnedBytes(old);
        const owned = try ctx.allocOwnedBytes(11, 1);
        const view = owned.view;
        @memcpy(view, "hello world");
        if (i == 0) {
            first_ptr = @intFromPtr(view.ptr);
            committed_after_first = ctx.stats().owned_committed;
        } else {
            try testing.expectEqual(first_ptr, @intFromPtr(view.ptr));
            try testing.expectEqual(committed_after_first, ctx.stats().owned_committed);
        }
        try testing.expectEqualStrings("hello world", owned.view);
        slot = owned;
    }
    if (slot) |owned| ctx.freeOwnedBytes(owned);
}

test "context: grows past the initial chunk instead of capping" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 16,
        .immortal_capacity = 8,
    });
    defer ctx.deinit();

    _ = try ctx.allocFrame(8, 1);
    // Larger than the initial chunk: gets a dedicated chunk rather than OOM.
    const big = try ctx.allocFrame(1024 * 1024, 8);
    big[0] = 1;
    big[big.len - 1] = 2;
    try testing.expectEqual(@as(u8, 1), big[0]);
    try testing.expectEqual(@as(u8, 2), big[big.len - 1]);

    _ = try ctx.allocImmortal(8, 1);
    _ = try ctx.allocImmortal(256, 1);
}

test "context: allocator failure surfaces as OutOfMemory" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var ctx = try Context.init(.{
        .allocator = failing.allocator(),
        .frame_capacity = 16,
    });
    defer ctx.deinit();

    try testing.expectError(error.OutOfMemory, ctx.allocFrame(32, 1));
}

test "context: default chunk sizes stay tiny" {
    try testing.expectEqual(@as(usize, 4 * 1024), rt.context.DEFAULT_FRAME_CAPACITY);
    try testing.expectEqual(@as(usize, 4 * 1024), rt.context.DEFAULT_IMMORTAL_CAPACITY);
    try testing.expect(rt.context.DEFAULT_MAX_CHUNK_CAPACITY >= rt.context.DEFAULT_FRAME_CAPACITY);
}

// --- mem --------------------------------------------------------------------

test "mem: cloneBytes is a deep copy ([]byte value semantics)" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 1024,
        .immortal_capacity = 1024,
    });
    defer ctx.deinit();

    var src = [_]u8{ 'a', 'b', 'c' };
    const copy = try mem.cloneBytes(&ctx, &src);
    try testing.expectEqualStrings("abc", copy);

    // Mutating the source does not affect the clone — `$b = a` copies.
    src[0] = 'z';
    try testing.expectEqualStrings("abc", copy);
}

test "mem: join lands in the frame and is rewound by leaveFrame" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 256,
        .immortal_capacity = 256,
    });
    defer ctx.deinit();

    const mark = ctx.enterFrame();
    const joined = try mem.join(&ctx, "Hello, ", "world");
    try testing.expectEqualStrings("Hello, world", joined);
    ctx.leaveFrame(mark);
    // Frame rewind reclaims the joined bytes; do not read `joined` after leave.
}

test "mem: join with empty operands" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 64,
        .immortal_capacity = 64,
    });
    defer ctx.deinit();
    try testing.expectEqualStrings("ab", try mem.join(&ctx, "ab", ""));
    try testing.expectEqualStrings("ab", try mem.join(&ctx, "", "ab"));
    try testing.expectEqualStrings("", try mem.join(&ctx, "", ""));
}

test "print: interpolate stringifies and joins pieces" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 256,
        .immortal_capacity = 64,
    });
    defer ctx.deinit();
    const mark = ctx.enterFrame();
    const joined = try print.interpolate(&ctx, .{ "a", @as(i64, 1), true });
    try testing.expectEqualStrings("a1true", joined);
    ctx.leaveFrame(mark);
}

test "mem: allocArray / cloneArrayBytes" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 1024,
        .immortal_capacity = 64,
    });
    defer ctx.deinit();

    const backing = try mem.allocArray(&ctx, 4, 8, 8); // 4 × i64
    try testing.expectEqual(@as(usize, 32), backing.len);

    const src = [_]u8{ 1, 2, 3, 4, 5 };
    const cloned = try mem.cloneArrayBytes(&ctx, &src);
    try testing.expectEqualSlices(u8, &src, cloned);
}

// --- err --------------------------------------------------------------------

test "err: construction and message-only equality" {
    const a = err.make("Boom");
    const b = err.make("Boom");
    const c = err.make("Other");
    try testing.expect(err.eq(a, b));
    try testing.expect(!err.eq(a, c));
    try testing.expect(err.isError(a));
    try testing.expectEqualStrings("Boom", b.message);
}

// --- print ------------------------------------------------------------------

fn expectFmt(expected: []const u8, v: anytype) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try print.writeValue(&buf, testing.allocator, v);
    try testing.expectEqualStrings(expected, buf.items);
}

test "print: scalars" {
    try expectFmt("null", @as(?i64, null));
    try expectFmt("7", @as(?i64, 7));
    try expectFmt("true", true);
    try expectFmt("false", false);
    try expectFmt("42", @as(i64, 42));
    try expectFmt("-1", @as(i64, -1));
    try expectFmt("200", @as(u8, 200));
    try expectFmt("255", @as(u64, 255));
}

test "print: floats use LLTS formatting" {
    // Exact ints within i32 print without a decimal point.
    try expectFmt("3", @as(f64, 3.0));
    try expectFmt("-2", @as(f64, -2.0));
    // Non-exact / out-of-i32-range floats go through {d}.
    try expectFmt("3.5", @as(f64, 3.5));
    try expectFmt("3.14", @as(f64, 3.14));
    try expectFmt("100000000000000000000", @as(f64, 1e20));
    // f32: direct {d}, no special case.
    try expectFmt("3", @as(f32, 3.0));
    try expectFmt("2.5", @as(f32, 2.5));
}

test "print: strings raw, byte buffers printable-checked" {
    try expectFmt("ab", "ab");
    try expectFmt("", "");
    // Printable byte span prints raw...
    var printable = [_]u8{ 'h', 'i', '\n', '\t' };
    try expectFmt("hi\n\t", @as([]u8, &printable));
    // ...non-printable falls back to the decimal list.
    var binary = [_]u8{ 1, 2, 3 };
    try expectFmt("[1, 2, 3]", @as([]u8, &binary));
    // Empty byte buffer prints nothing.
    const empty: []u8 = &.{};
    try expectFmt("", empty);
}

test "print: arrays" {
    try expectFmt("[]", [0]i64{});
    var chars = [_]u8{ 'a', 'b', 'c' };
    try expectFmt("abc", &chars); // printable int array → string
    var nums = [_]i64{ 1, 2, 3 };
    try expectFmt("[1, 2, 3]", &nums); // non-printable values
    var mixed = [_]i64{ 97, 200, 98 }; // 200 out of range → list form
    try expectFmt("[97, 200, 98]", &mixed);
    var nested = [_][2]i64{ .{ 1, 2 }, .{ 3, 4 } };
    try expectFmt("[[1, 2], [3, 4]]", &nested);
}

test "print: error values" {
    try expectFmt("Error: Boom", err.make("Boom"));
    try expectFmt("Error: E", err.make("E"));
}

test "print: print() joins args with spaces and appends a newline" {
    var ctx = try Context.init(.{
        .allocator = testing.allocator,
        .frame_capacity = 256,
        .immortal_capacity = 256,
    });
    defer ctx.deinit();

    var cap: CaptureGuard = .{ .stdout = true };
    defer cap.deinit();
    cap.init();

    try print.print(&ctx, .{ "smoke", @as(i64, 1), true, @as(?i64, null) });
    try testing.expectEqualStrings("smoke 1 true null\n", cap.buf.items);
}

// --- widths re-export -------------------------------------------------------

test "widths: table integrity after the runtime move" {
    try testing.expectEqual(@as(u8, 0), @intFromEnum(rt.Width.i8));
    try testing.expectEqual(@as(u8, 13), @intFromEnum(rt.Width.fsize));
    try testing.expectEqualStrings("i64", rt.Width.i64.name());
    try testing.expectEqualStrings("u1", rt.widths.fromName("bool").?.name());
    try testing.expectEqualStrings("i64", rt.widths.fromName("number").?.name());
    try testing.expect(rt.widths.i64Fits(.u8, 255));
    try testing.expect(!rt.widths.i64Fits(.u8, 256));
    try testing.expect(rt.widths.i128Fits(.i8, 127));
    try testing.expect(!rt.widths.i128Fits(.i8, 128));
    try testing.expect(rt.widths.isWidening(.i32, .i64));
    try testing.expect(!rt.widths.isWidening(.i64, .i32));
    try testing.expect(rt.widths.isNarrowing(.i64, .i32));
}

// --- ShadowStack -----------------------------------------------------------

const test_trace_sites = [_]trace.Site{
    .{ .func_name = "add", .file = "functions.lls" },
    .{ .func_name = "add", .file = "functions.lls", .line = 3, .column = 12 },
    .{ .func_name = "mul", .file = "functions.lls" },
    .{ .func_name = "mul", .file = "functions.lls", .line = 5, .column = 8 },
    .{ .func_name = "main", .file = "app.lls" },
    .{ .func_name = "f", .file = "f.lls" },
};

test "trace: compact site push / pop track the innermost frame" {
    var stack: trace.ShadowStack = .{};
    stack.setSites(&test_trace_sites);
    try stack.push(0);
    stack.setSite(1);
    try testing.expectEqual(@as(usize, 1), stack.count);
    try testing.expectEqualStrings("add", stack.current().func_name);
    try testing.expectEqual(@as(u32, 3), stack.current().line);
    try testing.expectEqual(@as(u32, 12), stack.current().column);

    try stack.push(2);
    stack.setSite(3);
    try testing.expectEqual(@as(usize, 2), stack.count);
    try testing.expectEqualStrings("mul", stack.current().func_name);
    try testing.expectEqual(@as(u32, 1), stack.site_ids[0]);

    stack.pop();
    try testing.expectEqual(@as(usize, 1), stack.count);
    stack.pop();
    stack.pop(); // empty pop is a no-op
    try testing.expectEqual(@as(usize, 0), stack.count);
}

test "trace: push caps at MAX_FRAMES" {
    var stack: trace.ShadowStack = .{};
    var i: usize = 0;
    while (i < trace.MAX_FRAMES) : (i += 1) try stack.push(5);
    try testing.expectError(error.StackOverflow, stack.push(5));
    try testing.expectEqual(trace.MAX_FRAMES, stack.count);
}

test "trace: shadow stack stores one u32 per frame" {
    try testing.expect(@sizeOf(trace.ShadowStack) <= 2048);
}

// --- Frame formatting -----------------------------------------------------

test "trace: frames format with source locations" {
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings(
        "    at mul (functions.lls:5:8)\n",
        trace.formatFrame(&buf, .{ .func_name = "mul", .file = "functions.lls", .line = 5, .column = 8 }),
    );
    // Unknown location (release builds omit line updates).
    try testing.expectEqualStrings(
        "    at main (app.lls:?:?)\n",
        trace.formatFrame(&buf, .{ .func_name = "main", .file = "app.lls" }),
    );
    // Empty file falls back to `<anonymous>`.
    try testing.expectEqualStrings(
        "    at f (<anonymous>:?:?)\n",
        trace.formatFrame(&buf, .{ .func_name = "f" }),
    );
}

/// Redirect stdout/stderr into a buffer for the lifetime of a test.
const CaptureGuard = struct {
    buf: std.ArrayList(u8) = .empty,
    active: bool = false,
    stdout: bool = false,

    fn init(self: *CaptureGuard) void {
        const cap: io.Capture = .{ .alloc = testing.allocator, .buf = &self.buf };
        if (self.stdout) {
            io.stdout_capture = cap;
        } else {
            io.stderr_capture = cap;
        }
        self.active = true;
    }

    fn deinit(self: *CaptureGuard) void {
        if (self.active) {
            if (self.stdout) {
                io.stdout_capture = null;
            } else {
                io.stderr_capture = null;
            }
        }
        self.buf.deinit(testing.allocator);
    }
};

// --- Context integration ---------------------------------------------------

test "context: enterFunction / leaveFunction mirror LLTS calls" {
    var ctx = try Context.init(.{ .allocator = testing.allocator, .frame_capacity = 64 });
    defer ctx.deinit();
    ctx.activate();
    try testing.expect(trace.active == &ctx.trace_stack);
    ctx.setTraceSites(&test_trace_sites);

    const outer = try ctx.enterFunction(0);
    ctx.setSite(1);
    try testing.expectEqual(@as(usize, 1), ctx.trace_stack.count);

    const inner = try ctx.enterFunction(2);
    ctx.setSite(3);
    try testing.expectEqual(@as(usize, 2), ctx.trace_stack.count);
    try testing.expectEqualStrings("mul", ctx.trace_stack.current().func_name);

    ctx.leaveFunction(inner);
    try testing.expectEqual(@as(usize, 1), ctx.trace_stack.count);
    ctx.leaveFunction(outer);
    try testing.expectEqual(@as(usize, 0), ctx.trace_stack.count);
}

test "context: enterFunction carries the heap watermark" {
    var ctx = try Context.init(.{ .allocator = testing.allocator, .frame_capacity = 64 });
    defer ctx.deinit();
    ctx.setTraceSites(&test_trace_sites);

    const first = try ctx.allocFrame(8, 1);
    const first_ptr = @intFromPtr(first.ptr);
    const mark = try ctx.enterFunction(5);
    const mid = try ctx.allocFrame(16, 1);
    try testing.expectEqual(first_ptr + 8, @intFromPtr(mid.ptr));
    ctx.leaveFunction(mark);
    // Frame exit rewinds to the watermark taken on entry.
    const again = try ctx.allocFrame(8, 1);
    try testing.expectEqual(first_ptr + 8, @intFromPtr(again.ptr));
    try testing.expectEqual(@as(usize, 0), ctx.trace_stack.count);
}

test "context: deinit clears the active shadow stack" {
    var ctx = try Context.init(.{ .allocator = testing.allocator, .frame_capacity = 0 });
    ctx.activate();
    try testing.expect(trace.active == &ctx.trace_stack);
    ctx.deinit();
    try testing.expect(trace.active == null);
}

test "context: enterFunction traps at the frame cap" {
    io.silence_stderr = true;
    defer io.silence_stderr = false;

    var ctx = try Context.init(.{ .allocator = testing.allocator, .frame_capacity = 0 });
    defer ctx.deinit();
    ctx.activate();
    ctx.setTraceSites(&test_trace_sites);

    var i: usize = 0;
    while (i < trace.MAX_FRAMES) : (i += 1) _ = try ctx.enterFunction(5);

    try testing.expectError(error.RuntimeError, ctx.enterFunction(5));
    // The failed push leaves the depth unchanged.
    try testing.expectEqual(trace.MAX_FRAMES, ctx.trace_stack.count);
}

// --- Trap path -------------------------------------------------------------

test "io: fail prints the message, then innermost-first frames" {
    var ctx = try Context.init(.{ .allocator = testing.allocator, .frame_capacity = 0 });
    defer ctx.deinit();
    ctx.activate();
    ctx.setTraceSites(&test_trace_sites);

    var cap: CaptureGuard = .{};
    defer cap.deinit();
    cap.init();

    const outer = try ctx.enterFunction(0);
    ctx.setSite(1);
    const inner = try ctx.enterFunction(2);
    ctx.setSite(3);

    try testing.expect(io.fail("boom {d}", .{@as(u32, 1)}) == error.RuntimeError);
    try testing.expectEqualStrings(
        "Error: boom 1\n" ++
            "    at mul (functions.lls:5:8)\n" ++
            "    at add (functions.lls:3:12)\n",
        cap.buf.items,
    );

    ctx.leaveFunction(inner);
    ctx.leaveFunction(outer);
}

test "io: failMsg prints the trace too" {
    var ctx = try Context.init(.{ .allocator = testing.allocator, .frame_capacity = 0 });
    defer ctx.deinit();
    ctx.activate();
    ctx.setTraceSites(&test_trace_sites);

    var cap: CaptureGuard = .{};
    defer cap.deinit();
    cap.init();

    _ = try ctx.enterFunction(4);
    try testing.expect(io.failMsg("nope") == error.RuntimeError);
    try testing.expectEqualStrings(
        "Error: nope\n    at main (app.lls:?:?)\n",
        cap.buf.items,
    );
}

test "io: trap without an active context prints only the message" {
    const saved = trace.active;
    trace.active = null;
    defer trace.active = saved;

    var cap: CaptureGuard = .{};
    defer cap.deinit();
    cap.init();

    try testing.expect(io.failMsg("solo") == error.RuntimeError);
    try testing.expectEqualStrings("Error: solo\n", cap.buf.items);
}

test "io: silence_stderr suppresses trap output" {
    io.silence_stderr = true;
    defer io.silence_stderr = false;

    var ctx = try Context.init(.{ .allocator = testing.allocator, .frame_capacity = 0 });
    defer ctx.deinit();
    ctx.activate();
    ctx.setTraceSites(&test_trace_sites);

    var cap: CaptureGuard = .{};
    defer cap.deinit();
    cap.init();

    _ = try ctx.enterFunction(5);
    try testing.expect(io.failMsg("quiet") == error.RuntimeError);
    try testing.expectEqualStrings("", cap.buf.items);
}

// --- Phase 1: per-thread Context foundation --------------------------------

const Thread = std.Thread;

fn workerBody(allocator: std.mem.Allocator, index: usize, result: *usize) void {
    var ctx = Context.init(.{ .allocator = allocator, .frame_capacity = 4 * 1024 }) catch return;
    defer ctx.deinit();
    ctx.activate();
    defer ctx.deactivate();

    // Each thread records its own trace stack pointer via the threadlocal
    // `trace.active`, so it must observe itself and not another worker.
    const self_stack = &ctx.trace_stack;
    if (trace.active != self_stack) {
        result.* = 1;
        return;
    }

    // Frame + immortal allocations on a private context must not corrupt each
    // other across threads.
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        const frame = ctx.allocFrame(128, 8) catch {
            result.* = 2;
            return;
        };
        const imm = ctx.allocImmortal(64, 8) catch {
            result.* = 3;
            return;
        };
        frame[0] = @intCast(index);
        imm[0] = @intCast(index);
        if (frame[0] != @as(u8, @intCast(index)) or imm[0] != @as(u8, @intCast(index))) {
            result.* = 4;
            return;
        }
    }

    // Leave frame / immortal watermarks should rewind cleanly.
    const before = ctx.stats();
    {
        const mark = ctx.enterFrame();
        _ = ctx.allocFrame(256, 8) catch {
            result.* = 5;
            return;
        };
        ctx.leaveFrame(mark);
    }
    const after = ctx.stats();
    if (after.frame_committed > before.frame_committed + 4096) {
        result.* = 6;
        return;
    }

    result.* = 0;
}

test "runtime: per-thread contexts do not share state" {
    const n = 8;
    var threads: [n]Thread = undefined;
    var results: [n]usize = @splat(99);
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    for (0..n) |i| {
        threads[i] = try Thread.spawn(.{}, workerBody, .{ testing.allocator, i, &results[i] });
        spawned += 1;
    }
    for (threads[0..n]) |t| t.join();
    spawned = 0;
    for (results) |r| {
        try testing.expectEqual(@as(usize, 0), r);
    }
}

test "runtime: trace.active is threadlocal" {
    // Each thread must see its own active stack, never another's.
    const S = struct {
        fn run(out: *?*trace.ShadowStack) void {
            var ctx = Context.init(.{ .allocator = std.heap.page_allocator }) catch return;
            defer ctx.deinit();
            ctx.activate();
            defer ctx.deactivate();
            out.* = trace.active;
        }
    };
    var a: ?*trace.ShadowStack = null;
    var b: ?*trace.ShadowStack = null;
    const ta = try Thread.spawn(.{}, S.run, .{&a});
    const tb = try Thread.spawn(.{}, S.run, .{&b});
    ta.join();
    tb.join();
    try testing.expect(a != null);
    try testing.expect(b != null);
    try testing.expect(a != b);
}

// --- Phase 3: channels -----------------------------------------------------

const chan = rt.chan;
const pool = rt.pool;

test "chan: send/recv round trip" {
    const ch = chan.create(@sizeOf(i64), 4) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    const v: i64 = 42;
    try testing.expectEqual(@as(i64, 1), chan.llts_chan_send(@ptrCast(ch), @ptrCast(@constCast(&v))));
    var out: i64 = 0;
    try testing.expectEqual(@as(i64, 1), chan.llts_chan_recv(@ptrCast(ch), @ptrCast(&out)));
    try testing.expectEqual(@as(i64, 42), out);
}

test "chan: close drains then returns false" {
    const ch = chan.create(@sizeOf(i64), 2) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    const v: i64 = 7;
    _ = chan.llts_chan_send(@ptrCast(ch), @ptrCast(@constCast(&v)));

    chan.llts_chan_close(@ptrCast(ch));
    var out: i64 = 0;
    try testing.expectEqual(@as(i64, 1), chan.llts_chan_recv(@ptrCast(ch), @ptrCast(&out)));
    try testing.expectEqual(@as(i64, 7), out);
    try testing.expectEqual(@as(i64, 0), chan.llts_chan_recv(@ptrCast(ch), @ptrCast(&out)));
    // send after close fails
    try testing.expectEqual(@as(i64, 0), chan.llts_chan_send(@ptrCast(ch), @ptrCast(@constCast(&v))));
}

test "chan: try_send/try_recv" {
    const ch = chan.create(@sizeOf(i64), 1) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    const v: i64 = 9;
    try testing.expectEqual(@as(i64, 1), chan.llts_chan_try_send(@ptrCast(ch), @ptrCast(@constCast(&v))));
    try testing.expectEqual(@as(i64, 0), chan.llts_chan_try_send(@ptrCast(ch), @ptrCast(@constCast(&v)))); // full
    var out: i64 = 0;
    try testing.expectEqual(@as(i64, 1), chan.llts_chan_try_recv(@ptrCast(ch), @ptrCast(&out)));
    try testing.expectEqual(@as(i64, 9), out);
    try testing.expectEqual(@as(i64, 0), chan.llts_chan_try_recv(@ptrCast(ch), @ptrCast(&out)));
}

test "chan: blocking send/recv across threads" {
    const ch = chan.create(@sizeOf(i64), 1) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    const S = struct {
        fn producer(c: *chan.Channel) void {
            var v: i64 = 123;
            _ = chan.llts_chan_send(@ptrCast(c), @ptrCast(@constCast(&v)));

        }
    };
    const t = try Thread.spawn(.{}, S.producer, .{ch});
    var out: i64 = 0;
    try testing.expectEqual(@as(i64, 1), chan.llts_chan_recv(@ptrCast(ch), @ptrCast(&out)));
    try testing.expectEqual(@as(i64, 123), out);
    t.join();
}

test "chan: unbuffered send completes only after a receive" {
    const ch = chan.create(@sizeOf(i64), 0) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    const S = struct {
        fn producer(
            c: *chan.Channel,
            started: *std.atomic.Value(u8),
            sent: *std.atomic.Value(u8),
        ) void {
            started.store(1, .release);
            var v: i64 = 55;
            _ = chan.llts_chan_send(@ptrCast(c), @ptrCast(@constCast(&v)));
            sent.store(1, .release);
        }
    };
    var started: std.atomic.Value(u8) = .init(0);
    var sent: std.atomic.Value(u8) = .init(0);
    const t = try Thread.spawn(.{}, S.producer, .{ ch, &started, &sent });
    while (started.load(.acquire) == 0) Thread.yield() catch {};
    // Give a broken (asynchronous) send ample time to return before recv.
    var i: usize = 0;
    while (i < 2000) : (i += 1) Thread.yield() catch {};
    try testing.expectEqual(@as(u8, 0), sent.load(.acquire));

    var out: i64 = 0;
    try testing.expectEqual(@as(i64, 1), chan.llts_chan_recv(@ptrCast(ch), @ptrCast(&out)));
    try testing.expectEqual(@as(i64, 55), out);
    t.join();
    try testing.expectEqual(@as(u8, 1), sent.load(.acquire));
}

test "chan: unbuffered try_send/try_recv do not buffer" {
    const ch = chan.create(@sizeOf(i64), 0) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    var v: i64 = 1;
    try testing.expectEqual(@as(i64, 0), chan.llts_chan_try_send(@ptrCast(ch), @ptrCast(@constCast(&v))));
    var out: i64 = 0;
    try testing.expectEqual(@as(i64, 0), chan.llts_chan_try_recv(@ptrCast(ch), @ptrCast(&out)));
}

test "chan: unbuffered try_send hands off to a parked receiver" {
    const ch = chan.create(@sizeOf(i64), 0) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    const S = struct {
        fn consumer(c: *chan.Channel, out: *i64, got: *std.atomic.Value(u8)) void {
            if (chan.llts_chan_recv(@ptrCast(c), @ptrCast(out)) != 0) got.store(1, .release);
        }
    };
    var out: i64 = 0;
    var got: std.atomic.Value(u8) = .init(0);
    const t = try Thread.spawn(.{}, S.consumer, .{ ch, &out, &got });
    while (chan.waitingReceivers(ch) == 0) Thread.yield() catch {};
    var v: i64 = 31;
    try testing.expectEqual(@as(i64, 1), chan.llts_chan_try_send(@ptrCast(ch), @ptrCast(@constCast(&v))));
    t.join();
    try testing.expectEqual(@as(u8, 1), got.load(.acquire));
    try testing.expectEqual(@as(i64, 31), out);
    // With no receiver parked, an unbuffered non-blocking send cannot buffer.
    try testing.expectEqual(@as(i64, 0), chan.llts_chan_try_send(@ptrCast(ch), @ptrCast(@constCast(&v))));
}

test "chan: close unblocks a parked unbuffered sender" {
    const ch = chan.create(@sizeOf(i64), 0) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    const S = struct {
        fn producer(c: *chan.Channel, result: *std.atomic.Value(i64)) void {
            var v: i64 = 8;
            const sent = chan.llts_chan_send(@ptrCast(c), @ptrCast(@constCast(&v)));
            result.store(sent, .release);
        }
    };
    var result: std.atomic.Value(i64) = .init(-1);
    const t = try Thread.spawn(.{}, S.producer, .{ ch, &result });
    // The value is in the rendezvous slot and the sender is parked on it.
    // (Unbuffered `len` is always 0 — it counts buffered values only.)
    while (chan.parkedSenders(ch) == 0) Thread.yield() catch {};
    chan.close(ch);
    t.join();
    // The send reports failure and withdraws its value rather than leaving it
    // for a receive that would contradict the failed send.
    try testing.expectEqual(@as(i64, 0), result.load(.acquire));
    try testing.expectEqual(@as(usize, 0), chan.len(ch));
    var out: i64 = 0;
    try testing.expect(!chan.recv(ch, @ptrCast(&out)));
}

test "chan: close does not misattribute completion between rendezvous senders" {
    // A enqueues and is received; B then takes the slot; close lands while
    // both senders are still resolving. A must report success (its value
    // was taken) and B failure (its value withdrawn) — never the reverse,
    // which a shared slot count cannot distinguish.
    const ch = chan.create(@sizeOf(i64), 0) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    const S = struct {
        fn producer(c: *chan.Channel, v: i64, result: *std.atomic.Value(i64)) void {
            var val = v;
            const sent = chan.llts_chan_send(@ptrCast(c), @ptrCast(@constCast(&val)));
            result.store(sent, .release);
        }
    };
    var ra: std.atomic.Value(i64) = .init(-1);
    var rb: std.atomic.Value(i64) = .init(-1);
    const ta = try Thread.spawn(.{}, S.producer, .{ ch, 11, &ra });
    while (chan.parkedSenders(ch) == 0) Thread.yield() catch {};
    var out: i64 = 0;
    try testing.expect(chan.recv(ch, @ptrCast(&out)));
    try testing.expectEqual(@as(i64, 11), out);
    const tb = try Thread.spawn(.{}, S.producer, .{ ch, 22, &rb });
    chan.close(ch);
    ta.join();
    tb.join();
    try testing.expectEqual(@as(i64, 1), ra.load(.acquire));
    try testing.expectEqual(@as(i64, 0), rb.load(.acquire));
    // B's value was withdrawn, not left for a later receive.
    try testing.expect(!chan.recv(ch, @ptrCast(&out)));
}

test "chan: select treats a closed channel as ready" {
    const ch = chan.create(@sizeOf(i64), 1) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    chan.close(ch);
    var handles = [1]*u8{@ptrCast(ch)};
    try testing.expectEqual(@as(i64, 0), chan.selectRecvTry(&handles, handles.len));
    var out: i64 = 0;
    try testing.expect(!chan.recv(ch, @ptrCast(&out)));
}

test "chan: len, cap, and closed introspection" {
    const ch = chan.create(@sizeOf(i64), 2) orelse return error.OutOfMemory;
    defer chan.destroy(ch);
    try testing.expectEqual(@as(usize, 2), chan.capacityOf(ch));
    try testing.expectEqual(@as(usize, 0), chan.len(ch));
    var v: i64 = 1;
    _ = chan.send(ch, @ptrCast(@constCast(&v)));
    try testing.expectEqual(@as(usize, 1), chan.len(ch));
    try testing.expect(!chan.isClosed(ch));
    chan.close(ch);
    try testing.expect(chan.isClosed(ch));
    var out: i64 = 0;
    try testing.expect(chan.recv(ch, @ptrCast(&out)));
    try testing.expectEqual(@as(usize, 0), chan.len(ch));
    try testing.expect(!chan.recv(ch, @ptrCast(&out)));
}

test "chan: select rotates across ready channels" {
    const a = chan.create(@sizeOf(i64), 1) orelse return error.OutOfMemory;
    defer chan.destroy(a);
    const b = chan.create(@sizeOf(i64), 1) orelse return error.OutOfMemory;
    defer chan.destroy(b);
    var v: i64 = 7;
    _ = chan.send(a, @ptrCast(@constCast(&v)));
    _ = chan.send(b, @ptrCast(@constCast(&v)));
    var handles = [2]*u8{ @ptrCast(a), @ptrCast(b) };

    const first = chan.selectRecvTry(&handles, handles.len);
    const second = chan.selectRecvTry(&handles, handles.len);
    try testing.expect(first >= 0 and second >= 0);
    try testing.expect(first != second);

    const selected = chan.selectRecvTry(&handles, handles.len);
    try testing.expect(selected >= 0);
    try testing.expectEqual(@as(i64, -1), chan.selectRecvTry(&handles, 0));
}

test "chan: selectRecv with no channels reports -1 instead of blocking" {
    var handles = [_]*u8{};
    var index: i64 = 42;
    chan.selectRecv(&handles, 0, &index);
    try testing.expectEqual(@as(i64, -1), index);
}

// --- Phase 3: thread pool --------------------------------------------------

test "pool: spawn and scope wait" {
    pool.llts_pool_init(2);
    defer pool.llts_pool_deinit();
    const State = struct {
        var counter: std.atomic.Value(i64) = .init(0);
        fn job() callconv(.c) void {
            _ = counter.fetchAdd(1, .monotonic);
        }
    };
    State.counter.store(0, .release);
    pool.llts_pool_spawn(@intFromPtr(&State.job));
    pool.llts_pool_spawn(@intFromPtr(&State.job));
    pool.llts_pool_spawn(@intFromPtr(&State.job));
    pool.llts_pool_scope_wait();
    try testing.expectEqual(@as(i64, 3), State.counter.load(.acquire));
    try testing.expectEqual(@as(usize, 0), pool.llts_pool_pending());
}

test "pool: detached job outlives its producer thread" {
    pool.llts_pool_init(2);
    defer pool.llts_pool_deinit();
    const State = struct {
        var done: std.atomic.Value(i64) = .init(0);
        fn job() callconv(.c) void {
            // Outlive the producer thread by a wide margin.
            const req = std.os.linux.timespec{ .sec = 0, .nsec = 50_000_000 };
            _ = std.os.linux.nanosleep(&req, null);
            _ = done.fetchAdd(1, .monotonic);
        }
        fn producer() void {
            pool.llts_pool_spawn(@intFromPtr(&job));
            // Exit without waiting: the queued job keeps a pointer to
            // this thread's implicit scope, which must stay valid (and
            // must not alias a later thread's recycled TLS storage).
        }
    };
    State.done.store(0, .release);
    const t = try std.Thread.spawn(.{}, State.producer, .{});
    t.join();
    while (State.done.load(.acquire) == 0) std.Thread.yield() catch {};
    try testing.expectEqual(@as(i64, 1), State.done.load(.acquire));

    // A second producer (likely reusing the first thread's TLS) still
    // spawns and completes cleanly.
    const t2 = try std.Thread.spawn(.{}, State.producer, .{});
    t2.join();
    while (State.done.load(.acquire) == 1) std.Thread.yield() catch {};
    try testing.expectEqual(@as(i64, 2), State.done.load(.acquire));
    // Completion accounting lands just after the job body returns;
    // give the worker a bounded window to publish it.
    var spins: usize = 0;
    while (pool.llts_pool_pending() != 0 and spins < 10_000_000) : (spins += 1) {
        std.Thread.yield() catch {};
    }
    try testing.expectEqual(@as(usize, 0), pool.llts_pool_pending());
}

test "pool: a task can spawn and wait without counting itself" {
    pool.llts_pool_init(2);
    defer pool.llts_pool_deinit();
    const State = struct {
        var inner: std.atomic.Value(i64) = .init(0);
        var outer: std.atomic.Value(i64) = .init(0);

        fn innerJob() callconv(.c) void {
            _ = inner.fetchAdd(1, .monotonic);
        }

        fn outerJob() callconv(.c) void {
            pool.llts_pool_spawn(@intFromPtr(&innerJob));
            // Before per-scope counters this waited on the global pending
            // count, which still included outerJob itself, and never returned.
            pool.llts_pool_scope_wait();
            _ = outer.fetchAdd(1, .monotonic);
        }
    };
    State.inner.store(0, .release);
    State.outer.store(0, .release);

    pool.llts_pool_spawn(@intFromPtr(&State.outerJob));
    pool.llts_pool_scope_wait();

    try testing.expectEqual(@as(i64, 1), State.inner.load(.acquire));
    try testing.expectEqual(@as(i64, 1), State.outer.load(.acquire));
    try testing.expectEqual(@as(usize, 0), pool.llts_pool_pending());
}

test "pool: waiting tasks help run queued children" {
    pool.llts_pool_init(2);
    defer pool.llts_pool_deinit();
    const State = struct {
        var done: std.atomic.Value(i64) = .init(0);

        fn child() callconv(.c) void {
            _ = done.fetchAdd(1, .monotonic);
        }

        fn parent() callconv(.c) void {
            pool.llts_pool_spawn(@intFromPtr(&child));
            pool.llts_pool_scope_wait();
        }
    };
    State.done.store(0, .release);

    // With two workers and two parents, both workers can end up waiting for a
    // queued child. Waiting must execute queued work instead of only yielding.
    pool.llts_pool_spawn(@intFromPtr(&State.parent));
    pool.llts_pool_spawn(@intFromPtr(&State.parent));
    pool.llts_pool_scope_wait();

    try testing.expectEqual(@as(i64, 2), State.done.load(.acquire));
    try testing.expectEqual(@as(usize, 0), pool.llts_pool_pending());
}

test "pool: nested explicit scopes join independently" {
    pool.llts_pool_init(2);
    defer pool.llts_pool_deinit();
    const State = struct {
        var counter: std.atomic.Value(i64) = .init(0);

        fn job() callconv(.c) void {
            _ = counter.fetchAdd(1, .monotonic);
        }

        fn nested() callconv(.c) void {
            pool.llts_scope_begin();
            pool.llts_pool_spawn(@intFromPtr(&job));
            pool.llts_pool_spawn(@intFromPtr(&job));
            pool.llts_scope_end();
            _ = counter.fetchAdd(1, .monotonic);
        }
    };
    State.counter.store(0, .release);

    pool.llts_scope_begin();
    pool.llts_pool_spawn(@intFromPtr(&State.nested));
    pool.llts_scope_end();

    // Two nested jobs plus the nested task itself.
    try testing.expectEqual(@as(i64, 3), State.counter.load(.acquire));
    try testing.expectEqual(@as(usize, 0), pool.llts_pool_pending());
}
