const std = @import("std");
const tokens = @import("tokens.zig");

pub const Token = tokens.Token;
pub const TokenType = tokens.TokenType;
pub const ScanError = error{
    UnexpectedCharacter,
    UnterminatedString,
    MultilineString,
    InvalidEscapeSequence,
    UnterminatedTemplate,
    TemplateFence,
    ExpectedType,
    ExpectedRegister,
    ExpectedCompilerKeyword,
    InvalidCompilerKeyword,
    InvalidMember,
    OutOfMemory,
};

pub const Scanner = struct {
    source: []const u8,
    path: []const u8,
    allocator: std.mem.Allocator,
    pos: usize = 0,
    line: u32 = 1,
    column: u32 = 1,
    tokens: std.ArrayList(Token) = .empty,

    pub fn peek(self: *const Scanner, step: usize) ?u8 {
        const i = self.pos + step;
        if (i >= self.source.len) return null;
        return self.source[i];
    }

    pub fn advance(self: *Scanner) u8 {
        const ch = self.source[self.pos];
        self.pos += 1;
        if (ch == '\n') {
            self.line += 1;
            self.column = 1;
        } else {
            self.column += 1;
        }
        return ch;
    }

    pub fn pushToken(self: *Scanner, typ: TokenType, value: []const u8, col: u32, line: u32) !void {
        return self.pushTokenOwned(typ, value, col, line, false);
    }

    pub fn pushTokenOwned(self: *Scanner, typ: TokenType, value: []const u8, col: u32, line: u32, owned_value: bool) !void {
        var tok: Token = .{
            .type = typ,
            .value = value,
            .line = line,
            .column = col,
            .owned_value = owned_value,
        };
        switch (typ) {
            .delimiter => tok.delim = tokens.delimFromValue(value),
            .bin_op, .unary_op, .assign_op => tok.op = tokens.opFromValue(value),
            .keyword, .compiler_keyword, .boolean => tok.word = tokens.wordFromValue(value),
            else => {},
        }
        try self.tokens.append(self.allocator, tok);
    }

    pub fn pushTemplateToken(
        self: *Scanner,
        value: []const u8,
        parts: []tokens.TemplatePart,
        col: u32,
        line: u32,
        owned_value: bool,
    ) !void {
        try self.tokens.append(self.allocator, .{
            .type = .template,
            .value = value,
            .line = line,
            .column = col,
            .template_parts = parts,
            .owned_value = owned_value,
        });
    }

    pub fn previous(self: *const Scanner) ?Token {
        if (self.tokens.items.len == 0) return null;
        return self.tokens.items[self.tokens.items.len - 1];
    }
};

pub fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
pub fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}
pub fn isAlphaNumeric(c: u8) bool {
    return isAlpha(c) or isDigit(c);
}
