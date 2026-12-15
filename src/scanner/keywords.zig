const std = @import("std");

/// Bare names after `@` that the language recognizes (decls, control, intrinsics).
/// Keep in sync with `src/compiler/intrinsics.zig` and parser `@` forms.
const compiler_map = std.StaticStringMap(void).initComptime(.{
    // Declarations / control
    .{ "import", {} }, .{ "const", {} }, .{ "func", {} }, .{ "task", {} }, .{ "for", {} }, .{ "if", {} }, .{ "else", {} },
    .{ "switch", {} }, .{ "struct", {} }, .{ "enum", {} }, .{ "error", {} }, .{ "type", {} }, .{ "alias", {} },
    .{ "extern", {} }, .{ "comptime", {} }, .{ "new", {} },
    // Intrinsics (see docs/intrinsics.md)
    .{ "asm", {} }, .{ "as", {} }, .{ "typeOf", {} }, .{ "isError", {} }, .{ "sizeOf", {} }, .{ "sendable", {} }, .{ "spawn", {} }, .{ "alignOf", {} },
    .{ "zeroed", {} }, .{ "uninit", {} }, .{ "nameOf", {} }, .{ "fieldCount", {} }, .{ "fieldName", {} }, .{ "fieldType", {} },
    .{ "fieldOffset", {} }, .{ "addrOf", {} }, .{ "sliceOf", {} }, .{ "bytesOf", {} },
    .{ "fromBytes", {} }, .{ "ptrFromInt", {} }, .{ "memcpy", {} }, .{ "memset", {} }, .{ "fail", {} },
    .{ "targetArch", {} }, .{ "targetOs", {} }, .{ "targetFamily", {} },
    .{ "targetBits", {} }, .{ "targetTriple", {} },
    // Cast helpers recognized by analyze (even when not fully intrinsic-backed)
    .{ "constCast", {} }, .{ "alignCast", {} },
});

const keyword_map = std.StaticStringMap(void).initComptime(.{
    .{ "true", {} },     .{ "false", {} }, .{ "return", {} },   .{ "pub", {} },   .{ "break", {} },
    .{ "continue", {} }, .{ "defer", {} }, .{ "errdefer", {} }, .{ "error", {} }, .{ "null", {} },
    .{ "static", {} },
    // Expression-level literal assertion: `const "x"` → type `"x"`.
    .{ "const", {} },
});

pub fn isCompilerSymbol(w: []const u8) bool {
    return compiler_map.has(w);
}

pub fn isKeyword(w: []const u8) bool {
    return keyword_map.has(w);
}

pub fn isDelimiter(c: u8) bool {
    return switch (c) {
        ',', ';', ':', '(', ')', '{', '}', '[', ']', '.', '?' => true,
        else => false,
    };
}
