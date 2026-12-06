const std = @import("std");

pub const BinOps = struct {
    pub const values = [_][]const u8{
        "+",  "-",  "*",  "/",  "%",  "^",  "==", "!=", ">", ">=", "<",  "<=",
        "&&", "||", "**", "|>", "..", "=>", "??", "&",  "|", "~",  "<<", ">>",
        // Wrapping arithmetic (`+%`, `-%`, `*%`): two's-complement wrap on
        // overflow. Plain `+`/`-`/`*` are checked and trap on overflow.
        "+%", "-%", "*%",
    };
};

pub const UnaryOps = struct {
    pub const values = [_][]const u8{ "!", "-", "~" };
};

pub const AssignOps = struct {
    pub const values = [_][]const u8{
        "=",   "+=",  "-=", "*=", "**=", "/=", "%=", "^=", "&&=", "||=",
        "&=",  "|=",  "~=", "<<=", ">>=",
    };
};

const bin_map = std.StaticStringMap(void).initComptime(.{
    .{ "+", {} },  .{ "-", {} },  .{ "*", {} },  .{ "/", {} },  .{ "%", {} },  .{ "^", {} },
    .{ "==", {} }, .{ "!=", {} }, .{ ">", {} },  .{ ">=", {} }, .{ "<", {} },  .{ "<=", {} },
    .{ "&&", {} }, .{ "||", {} }, .{ "**", {} }, .{ "|>", {} }, .{ "..", {} }, .{ "=>", {} },
    .{ "??", {} }, .{ "&", {} },  .{ "|", {} },  .{ "~", {} },  .{ "<<", {} }, .{ ">>", {} },
    .{ "+%", {} }, .{ "-%", {} }, .{ "*%", {} },
});

const unary_map = std.StaticStringMap(void).initComptime(.{
    .{ "!", {} }, .{ "-", {} }, .{ "~", {} },
});

const assign_map = std.StaticStringMap(void).initComptime(.{
    .{ "=", {} },   .{ "+=", {} },  .{ "-=", {} }, .{ "*=", {} }, .{ "**=", {} },
    .{ "/=", {} },  .{ "%=", {} },  .{ "^=", {} }, .{ "&&=", {} }, .{ "||=", {} },
    .{ "&=", {} },  .{ "|=", {} },  .{ "~=", {} }, .{ "<<=", {} }, .{ ">>=", {} },
});

pub fn isBinOp(s: []const u8) bool {
    return bin_map.has(s);
}

pub fn isUnaryOp(s: []const u8) bool {
    return unary_map.has(s);
}

pub fn isAssignOp(s: []const u8) bool {
    return assign_map.has(s);
}
