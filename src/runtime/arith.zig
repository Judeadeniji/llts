//! Arithmetic, bitwise, and comparison primitives for emitted native code.
//! Trap messages and semantics are part of the language contract (checked vs
//! wrapping, `@divTrunc`/`@rem`, float `@mod`, wrapping `powi`, 0..63 shifts).
//!
//! The emitter carries every integer operand as an i64 bit pattern. Width-typed
//! ops reinterpret that carrier as the declared native type, operate there (so
//! `u64` division/comparison and narrow overflow checks are exact), and return
//! the result in the i64 carrier. Unadorned ops are the `Width.i64` case.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io.zig");
const widths = @import("widths.zig");

const Width = widths.Width;

pub const ArithError = error{RuntimeError};

const ArithOp = enum { add, sub, mul, div, mod, pow };

/// Human-readable verb for an arithmetic op, used in overflow diagnostics.
fn opVerb(kind: ArithOp) []const u8 {
    return switch (kind) {
        .add => "addition",
        .sub => "subtraction",
        .mul => "multiplication",
        .div => "division",
        .mod => "remainder",
        .pow => "exponentiation",
    };
}

/// Format the overflow diagnostic. Public so tests can assert the exact
/// message without writing to stderr.
pub fn formatOverflow(buf: []u8, kind: ArithOp, width_name: []const u8) ![]const u8 {
    const wrap: []const u8 = switch (kind) {
        .add => "+%",
        .sub => "-%",
        .mul => "*%",
        else => "",
    };
    // Only `+%`/`-%`/`*%` have a wrapping alternative — division, remainder,
    // and exponentiation have no candidate to suggest.
    return if (wrap.len == 0)
        std.fmt.bufPrint(buf, "Integer overflow: {s} exceeds '{s}'", .{ opVerb(kind), width_name })
    else
        std.fmt.bufPrint(buf, "Integer overflow: {s} exceeds '{s}'; did you mean '{s}'?", .{ opVerb(kind), width_name, wrap });
}

fn overflowFail(kind: ArithOp, width_name: []const u8) ArithError {
    var buf: [192]u8 = undefined;
    const msg = formatOverflow(&buf, kind, width_name) catch return io.failMsg("Integer overflow");
    return io.fail("{s}", .{msg});
}

/// Checked i64 `+`/`-`/`*`; traps on overflow instead of wrapping.
inline fn checkedI64(kind: ArithOp, a: i64, b: i64) ArithError!i64 {
    const r = switch (kind) {
        .add => @addWithOverflow(a, b),
        .sub => @subWithOverflow(a, b),
        .mul => @mulWithOverflow(a, b),
        else => unreachable,
    };
    if (r[1] != 0) return overflowFail(kind, "i64");
    return r[0];
}

// --- Default-width (i64) integer ops --------------------------------------

pub inline fn add(a: i64, b: i64) ArithError!i64 {
    return checkedI64(.add, a, b);
}

pub inline fn addWrap(a: i64, b: i64) i64 {
    return a +% b;
}

pub inline fn sub(a: i64, b: i64) ArithError!i64 {
    return checkedI64(.sub, a, b);
}

pub inline fn subWrap(a: i64, b: i64) i64 {
    return a -% b;
}

pub inline fn mul(a: i64, b: i64) ArithError!i64 {
    return checkedI64(.mul, a, b);
}

pub inline fn mulWrap(a: i64, b: i64) i64 {
    return a *% b;
}

pub inline fn div(a: i64, b: i64) ArithError!i64 {
    if (b == 0) return io.failMsg("Division by zero");
    if (a == std.math.minInt(i64) and b == -1) return overflowFail(.div, "i64");
    return @divTrunc(a, b);
}

pub inline fn rem(a: i64, b: i64) ArithError!i64 {
    if (b == 0) return io.failMsg("Division by zero");
    return @rem(a, b);
}

/// Wrapping integer exponentiation; negative exponents yield 0 (`powi` parity).
pub fn pow(base: i64, exp: i64) i64 {
    if (exp < 0) return 0;
    var result: i64 = 1;
    var b = base;
    var e = exp;
    while (e > 0) : (e >>= 1) {
        if (e & 1 == 1) result *%= b;
        b *%= b;
    }
    return result;
}

pub inline fn neg(a: i64) ArithError!i64 {
    if (a == std.math.minInt(i64)) return overflowFail(.sub, "i64");
    return -a;
}

/// Format the shift-range diagnostic. Public so tests can assert the message
/// without writing to stderr.
pub fn formatShiftOutOfRange(buf: []u8, b: i64) ![]const u8 {
    return std.fmt.bufPrint(buf, "Shift amount out of range 0..63 (got {d})", .{b});
}

/// Check that `value` fits `width`, staging a typed result. The emitter casts
/// the returned i64 down after this passes.
pub inline fn narrow(width: Width, value: i64) ArithError!i64 {
    if (!widths.i64Fits(width, value)) {
        return io.failMsg("@as: value out of range for target width");
    }
    return value;
}

pub inline fn shl(a: i64, b: i64) ArithError!i64 {
    if (b < 0 or b >= 64) {
        var buf: [64]u8 = undefined;
        const msg = formatShiftOutOfRange(&buf, b) catch return io.failMsg("Shift amount out of range");
        return io.fail("{s}", .{msg});
    }
    return a << @intCast(b);
}

pub inline fn shr(a: i64, b: i64) ArithError!i64 {
    if (b < 0 or b >= 64) {
        var buf: [64]u8 = undefined;
        const msg = formatShiftOutOfRange(&buf, b) catch return io.failMsg("Shift amount out of range");
        return io.fail("{s}", .{msg});
    }
    return a >> @intCast(b); // arithmetic shift
}

pub inline fn band(a: i64, b: i64) i64 {
    return a & b;
}

pub inline fn bor(a: i64, b: i64) i64 {
    return a | b;
}

pub inline fn bxor(a: i64, b: i64) i64 {
    return a ^ b;
}

pub inline fn bnot(a: i64) i64 {
    return ~a;
}

/// Width-typed bitwise NOT: flip the low `width` bits and normalise the result
/// to that width. Unsigned widths zero-extend, so `~0` is `maxInt(uN)` instead
/// of an i64 with high bits set (which a `@intCast` would reject). The signed
/// branches mirror `typedArith`'s wrapping rules; for an in-range signed input
/// the complement already fits, so they do not change the value.
pub fn bnotWidth(width: Width, a: i64) i64 {
    const flipped = ~a;
    return switch (width.concrete()) {
        .i8 => @as(i64, @as(i8, @truncate(flipped))),
        .i16 => @as(i64, @as(i16, @truncate(flipped))),
        .i32 => @as(i64, @as(i32, @truncate(flipped))),
        .i64, .isize => flipped,
        .u1 => flipped & 1,
        .u8 => @as(i64, @as(u8, @truncate(@as(u64, @bitCast(flipped))))),
        .u16 => @as(i64, @as(u16, @truncate(@as(u64, @bitCast(flipped))))),
        .u32 => @as(i64, @as(u32, @truncate(@as(u64, @bitCast(flipped))))),
        .u64, .usize => flipped,
        .f32, .f64, .fsize => unreachable,
    };
}

// --- Width-typed integer ops -----------------------------------------------
//
// Operands arrive as i64 carriers. Reinterpret the low bits as the declared
// native type, do the operation there, and return the carrier again. This keeps
// `u64` unsigned division/comparison exact and lets narrow checked ops use the
// widest-fitting `@*WithOverflow` instead of a 128-bit round trip.

pub const TypedKind = enum { add, sub, mul };

/// The Zig integer type backing a concrete declared width.
fn IntOf(comptime width: Width) type {
    return switch (width.concrete()) {
        .u1 => u1,
        .u8 => u8,
        .u16 => u16,
        .u32 => u32,
        .u64 => u64,
        .i8 => i8,
        .i16 => i16,
        .i32 => i32,
        .i64 => i64,
        .isize, .usize => unreachable,
        .f32, .f64, .fsize => unreachable,
    };
}

fn UnsignedOf(comptime bits: comptime_int) type {
    return switch (bits) {
        1 => u1,
        8 => u8,
        16 => u16,
        32 => u32,
        64 => u64,
        else => unreachable,
    };
}

inline fn isSignedInt(comptime T: type) bool {
    return @typeInfo(T).int.signedness == .signed;
}

/// Reinterpret the low bits of an i64 carrier as `T`.
inline fn toInt(comptime T: type, bits: i64) T {
    const U = UnsignedOf(@bitSizeOf(T));
    const low: U = @truncate(@as(u64, @bitCast(bits)));
    return @bitCast(low);
}

/// Normalise `T` back to the i64 carrier: sign-extend signed widths,
/// zero-extend unsigned ones, and bitcast 64-bit values.
inline fn fromInt(comptime T: type, value: T) i64 {
    if (comptime @bitSizeOf(T) == 64) {
        return if (comptime isSignedInt(T)) @as(i64, value) else @bitCast(value);
    }
    return @intCast(value);
}

/// Width-typed `+`/`-`/`*`. When `checked`, overflow at the declared width
/// traps; when wrapping, the low bits are kept (two's complement), matching
/// `+%`/`-%`/`*%`.
inline fn typedArith(
    comptime kind: TypedKind,
    comptime width: Width,
    a: i64,
    b: i64,
    comptime checked: bool,
) ArithError!i64 {
    const T = IntOf(width);
    const x = toInt(T, a);
    const y = toInt(T, b);
    switch (kind) {
        .add => {
            const r = @addWithOverflow(x, y);
            if (checked and r[1] != 0) return overflowFail(.add, width.name());
            return fromInt(T, r[0]);
        },
        .sub => {
            const r = @subWithOverflow(x, y);
            if (checked and r[1] != 0) return overflowFail(.sub, width.name());
            return fromInt(T, r[0]);
        },
        .mul => {
            const r = @mulWithOverflow(x, y);
            if (checked and r[1] != 0) return overflowFail(.mul, width.name());
            return fromInt(T, r[0]);
        },
    }
}

inline fn provenArith(comptime kind: TypedKind, comptime width: Width, a: i64, b: i64) i64 {
    if (builtin.mode == .debug) {
        const T = IntOf(width);
        const x = toInt(T, a);
        const y = toInt(T, b);
        const result = switch (kind) {
            .add => @addWithOverflow(x, y),
            .sub => @subWithOverflow(x, y),
            .mul => @mulWithOverflow(x, y),
        };
        if (result[1] != 0) @panic("native range proof violated");
        return fromInt(T, result[0]);
    }
    return typedArith(kind, width, a, b, false) catch unreachable;
}

/// Arithmetic whose statically inferred result interval fits `width`.
/// Debug builds verify the proof; optimized builds execute one wrapping op.
pub inline fn addProven(comptime width: Width, a: i64, b: i64) i64 {
    return provenArith(.add, width, a, b);
}

pub inline fn subProven(comptime width: Width, a: i64, b: i64) i64 {
    return provenArith(.sub, width, a, b);
}

pub inline fn mulProven(comptime width: Width, a: i64, b: i64) i64 {
    return provenArith(.mul, width, a, b);
}

pub inline fn addChecked(comptime width: Width, a: i64, b: i64) ArithError!i64 {
    return typedArith(.add, width, a, b, true);
}

pub inline fn addWrapped(comptime width: Width, a: i64, b: i64) i64 {
    return typedArith(.add, width, a, b, false) catch unreachable;
}

pub inline fn subChecked(comptime width: Width, a: i64, b: i64) ArithError!i64 {
    return typedArith(.sub, width, a, b, true);
}

pub inline fn subWrapped(comptime width: Width, a: i64, b: i64) i64 {
    return typedArith(.sub, width, a, b, false) catch unreachable;
}

pub inline fn mulChecked(comptime width: Width, a: i64, b: i64) ArithError!i64 {
    return typedArith(.mul, width, a, b, true);
}

pub inline fn mulWrapped(comptime width: Width, a: i64, b: i64) i64 {
    return typedArith(.mul, width, a, b, false) catch unreachable;
}

/// Width-typed truncating division. Unsigned widths divide unsigned (so
/// `u64` above `maxInt(i64)` is handled exactly); signed widths trap on
/// `minInt(T) / -1`, which has no result in `T`.
pub inline fn divWidth(comptime width: Width, a: i64, b: i64) ArithError!i64 {
    const T = IntOf(width);
    const x = toInt(T, a);
    const y = toInt(T, b);
    if (y == 0) return io.failMsg("Division by zero");
    if (comptime isSignedInt(T)) {
        if (x == std.math.minInt(T) and y == -1) return overflowFail(.div, width.name());
    }
    return fromInt(T, @divTrunc(x, y));
}

/// Width-typed remainder (`@rem`, keeping the dividend's sign).
pub inline fn remWidth(comptime width: Width, a: i64, b: i64) ArithError!i64 {
    const T = IntOf(width);
    const x = toInt(T, a);
    const y = toInt(T, b);
    if (y == 0) return io.failMsg("Division by zero");
    if (comptime isSignedInt(T)) {
        // `@rem(minInt(T), -1)` has no representable intermediate quotient.
        if (x == std.math.minInt(T) and y == -1) return 0;
    }
    return fromInt(T, @rem(x, y));
}

/// Width-typed ordering. Signedness and native width come from `width`, so
/// `u64` values above `maxInt(i64)` order correctly.
pub inline fn ltWidth(comptime width: Width, a: i64, b: i64) bool {
    const T = IntOf(width);
    return toInt(T, a) < toInt(T, b);
}

pub inline fn leWidth(comptime width: Width, a: i64, b: i64) bool {
    const T = IntOf(width);
    return toInt(T, a) <= toInt(T, b);
}

pub inline fn gtWidth(comptime width: Width, a: i64, b: i64) bool {
    const T = IntOf(width);
    return toInt(T, a) > toInt(T, b);
}

pub inline fn geWidth(comptime width: Width, a: i64, b: i64) bool {
    const T = IntOf(width);
    return toInt(T, a) >= toInt(T, b);
}

/// Width-typed left shift. Narrow results are range-checked after a wide
/// shift, so bits pushed past the declared width trap instead of vanishing;
/// 64-bit widths keep their two's-complement wrapping behaviour.
pub inline fn shlWidth(comptime width: Width, a: i64, b: i64) ArithError!i64 {
    if (b < 0 or b >= 64) {
        var buf: [64]u8 = undefined;
        const msg = formatShiftOutOfRange(&buf, b) catch return io.failMsg("Shift amount out of range");
        return io.fail("{s}", .{msg});
    }
    const T = IntOf(width);
    if (comptime @bitSizeOf(T) == 64) {
        return fromInt(T, toInt(T, a) << @intCast(b));
    }
    // Shift the carrier, not the narrowed operand: a literal such as `-128`
    // arrives as the positive value `128`, which has no `i8` representation but
    // is a perfectly valid shift operand.
    const wide = a << @intCast(b);
    if (!widths.i64Fits(width, wide)) {
        return io.failMsg("@as: value out of range for target width");
    }
    return fromInt(T, toInt(T, wide));
}

/// Width-typed right shift: logical for unsigned widths, arithmetic for
/// signed ones. Shifts at or past the native bit width collapse to the sign
/// fill (0 for unsigned, 0/-1 for signed).
pub inline fn shrWidth(comptime width: Width, a: i64, b: i64) ArithError!i64 {
    if (b < 0 or b >= 64) {
        var buf: [64]u8 = undefined;
        const msg = formatShiftOutOfRange(&buf, b) catch return io.failMsg("Shift amount out of range");
        return io.fail("{s}", .{msg});
    }
    const T = IntOf(width);
    const bits = @bitSizeOf(T);
    if (comptime bits == 64) {
        const x = toInt(T, a);
        return fromInt(T, x >> @intCast(b));
    }
    // Narrow widths shift the carrier. For unsigned widths the carrier is
    // non-negative, so an i64 arithmetic shift is the logical shift at the
    // declared width; a shift at or past that width collapses to zero.
    if (b >= bits) return if (comptime isSignedInt(T)) (if (a < 0) -1 else 0) else 0;
    const shifted = a >> @intCast(b);
    return fromInt(T, toInt(T, shifted));
}

/// Width-typed unary negation. Traps on `minInt(T)` and on any non-zero
/// unsigned operand, whose negation has no representation in `T`.
pub inline fn negWidth(comptime width: Width, a: i64) ArithError!i64 {
    const T = IntOf(width);
    if (comptime @bitSizeOf(T) == 64) {
        const x = toInt(T, a);
        if (comptime isSignedInt(T)) {
            if (x == std.math.minInt(T)) return overflowFail(.sub, width.name());
            return fromInt(T, -x);
        }
        if (x != 0) return overflowFail(.sub, width.name());
        return 0;
    }
    // Narrow widths: negate the i64 carrier, then range-check at the declared
    // width. Negating the carrier directly is important for a literal such as
    // `-128` on `i8`: the operand arrives as the positive value `128`.
    if (a == std.math.minInt(i64)) return overflowFail(.sub, width.name());
    const wide = -a;
    if (!widths.i64Fits(width, wide)) return overflowFail(.sub, width.name());
    return fromInt(T, toInt(T, wide));
}

/// Width-typed wrapping exponentiation (`powi` parity): negative exponents
/// yield 0 and the result is truncated to the declared width.
pub inline fn powWidth(comptime width: Width, base: i64, exp: i64) i64 {
    if (exp < 0) return 0;
    const T = IntOf(width);
    var result: T = 1;
    var b = toInt(T, base);
    var e: u64 = @intCast(exp);
    while (e > 0) : (e >>= 1) {
        if (e & 1 == 1) result *%= b;
        b *%= b;
    }
    return fromInt(T, result);
}

// --- Floats ----------------------------------------------------------------

/// f64 ops (`binArith` float path): div/mod trap on zero, pow via
/// std.math.pow, mod is `@mod` (floored) not `@rem`.
pub inline fn addF64(a: f64, b: f64) f64 {
    return a + b;
}

pub inline fn subF64(a: f64, b: f64) f64 {
    return a - b;
}

pub inline fn mulF64(a: f64, b: f64) f64 {
    return a * b;
}

pub fn divF64(a: f64, b: f64) ArithError!f64 {
    if (b == 0) return io.failMsg("Division by zero");
    return a / b;
}

pub fn modF64(a: f64, b: f64) ArithError!f64 {
    if (b == 0) return io.failMsg("Division by zero");
    return @mod(a, b);
}

pub fn powF64(a: f64, b: f64) f64 {
    return std.math.pow(f64, a, b);
}

pub inline fn negF64(a: f64) f64 {
    return -a;
}

/// f32 ops — preserve f32 arithmetic when both sides are f32.
pub inline fn addF32(a: f32, b: f32) f32 {
    return a + b;
}

pub inline fn subF32(a: f32, b: f32) f32 {
    return a - b;
}

pub inline fn mulF32(a: f32, b: f32) f32 {
    return a * b;
}

pub fn divF32(a: f32, b: f32) ArithError!f32 {
    if (b == 0) return io.failMsg("Division by zero");
    return a / b;
}

pub fn modF32(a: f32, b: f32) ArithError!f32 {
    if (b == 0) return io.failMsg("Division by zero");
    return @mod(a, b);
}

pub fn powF32(a: f32, b: f32) f32 {
    return @floatCast(std.math.pow(f64, a, b));
}

pub inline fn negF32(a: f32) f32 {
    return -a;
}

// --- Comparisons -----------------------------------------------------------

/// Numeric `<`/`<=`/`>`/`>=` on i64. Exact comparison, not routed through f64,
/// so values above 2^53 stay precise.
pub inline fn ltI64(a: i64, b: i64) bool {
    return a < b;
}

pub inline fn leI64(a: i64, b: i64) bool {
    return a <= b;
}

pub inline fn gtI64(a: i64, b: i64) bool {
    return a > b;
}

pub inline fn geI64(a: i64, b: i64) bool {
    return a >= b;
}

pub inline fn ltF64(a: f64, b: f64) bool {
    return a < b;
}

pub inline fn leF64(a: f64, b: f64) bool {
    return a <= b;
}

pub inline fn gtF64(a: f64, b: f64) bool {
    return a > b;
}

pub inline fn geF64(a: f64, b: f64) bool {
    return a >= b;
}

pub inline fn ltF32(a: f32, b: f32) bool {
    return a < b;
}

pub inline fn leF32(a: f32, b: f32) bool {
    return a <= b;
}

pub inline fn gtF32(a: f32, b: f32) bool {
    return a > b;
}

pub inline fn geF32(a: f32, b: f32) bool {
    return a >= b;
}

// --- Equality --------------------------------------------------------------

pub inline fn eqI64(a: i64, b: i64) bool {
    return a == b;
}

pub inline fn eqF64(a: f64, b: f64) bool {
    return a == b;
}

pub inline fn eqBool(a: bool, b: bool) bool {
    return a == b;
}

/// String equality by content (`stringEquals` parity).
pub fn eqStr(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
