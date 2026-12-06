const std = @import("std");

/// Operator precedence for Pratt / climb parsing. Higher binds tighter.
/// C / Zig-ish: logical → bitwise → compare → shift → arith → power.
/// Range binds looser than every non-assignment binary operator so bounds
/// can be ordinary expressions: `0..n + 1` is `0..(n + 1)`, not `(0..n) + 1`.
/// `??` is below `||` so `a || b ?? c` is `(a || b) ?? c`.
const precedence_map = std.StaticStringMap(i32).initComptime(.{
    .{ "..", 1 },
    .{ "=", 1 },   .{ "+=", 1 },  .{ "-=", 1 }, .{ "*=", 1 }, .{ "**=", 1 },
    .{ "/=", 1 },  .{ "%=", 1 },  .{ "^=", 1 }, .{ "&&=", 1 }, .{ "||=", 1 },
    .{ "&=", 1 },  .{ "|=", 1 },  .{ "~=", 1 }, .{ "<<=", 1 }, .{ ">>=", 1 },
    .{ "??", 2 },
    .{ "||", 3 },
    .{ "&&", 4 },
    .{ "|", 5 },
    .{ "~", 6 }, // binary XOR (`^` stays power)
    .{ "&", 7 },
    .{ "==", 8 }, .{ "!=", 8 },
    .{ ">", 9 },  .{ ">=", 9 }, .{ "<", 9 }, .{ "<=", 9 },
    .{ "<<", 10 }, .{ ">>", 10 },
    .{ "+", 11 }, .{ "-", 11 }, .{ "|>", 11 }, .{ "+%", 11 }, .{ "-%", 11 },
    .{ "*", 12 }, .{ "/", 12 }, .{ "%", 12 }, .{ "**", 12 }, .{ "*%", 12 },
    .{ "^", 13 },
});

pub const PRECEDENCE = struct {
    pub fn of(op: []const u8) i32 {
        return precedence_map.get(op) orelse -1;
    }
};
