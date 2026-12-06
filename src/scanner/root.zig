const std = @import("std");
const ctx = @import("ctx.zig");
const template = @import("template.zig");
const keywords = @import("keywords.zig");
const numbers = @import("numbers.zig");
const strings = @import("strings.zig");
const tokens = @import("tokens.zig");
const ops = @import("../shared/ops.zig");

pub const Token = tokens.Token;
pub const TokenType = tokens.TokenType;
pub const ScanResult = tokens.ScanResult;
pub const ScanError = ctx.ScanError;
pub const ScannerCtx = ctx.Scanner;
pub const isDigitFn = ctx.isDigit;

pub fn scan(allocator: std.mem.Allocator, source: []const u8, path: []const u8) ScanError!ScanResult {
    var sc: ctx.Scanner = .{
        .source = source,
        .path = path,
        .allocator = allocator,
    };
    // Most sources average several bytes per token; reserve enough to avoid
    // repeated ArrayList growth on large files without over-allocating tiny ones.
    const estimate = @max(16, source.len / 4);
    try sc.tokens.ensureTotalCapacity(allocator, estimate);
    try scanAll(&sc);
    return .{ .tokens = sc.tokens, .allocator = allocator };
}

pub fn deinitScanResult(result: *ScanResult) void {
    for (result.tokens.items) |t| {
        if (t.type == .string or t.type == .template) {
            result.allocator.free(t.value);
        }
        if (t.template_parts) |parts| {
            for (parts) |p| result.allocator.free(p.value);
            result.allocator.free(parts);
        }
    }
    result.tokens.deinit(result.allocator);
}

fn failScan(self: *ctx.Scanner, err: ScanError, message: []const u8) ScanError {
    const report = @import("../errors/report.zig");
    report.reportSourceErrorWithFrame(self.path, self.source, self.line, self.column, message, "<scan>");
    return err;
}

fn scanAll(self: *ctx.Scanner) ScanError!void {
    while (self.pos < self.source.len) {
        const before_pos = self.pos;
        scanNext(self) catch |err| {
            if (err == error.OutOfMemory) return err;
            // Recoverable scan error: already reported by failScan via the
            // active collector (or printed directly if none). Guarantee
            // forward progress so we don't loop on the same bad byte.
            if (self.pos == before_pos) {
                if (self.peek(0)) |_| {
                    _ = self.advance();
                }
            }
            continue;
        };
    }
    try self.pushToken(.eof, "", self.column, self.line);
}

fn scanNext(self: *ctx.Scanner) ScanError!void {
    const ch = self.peek(0) orelse return;
    if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
        _ = self.advance();
        return;
    }
    if (ch == '#') {
        while (self.peek(0)) |c| {
            if (c == '\n') break;
            _ = self.advance();
        }
        return;
    }
    if (ch == '"' or ch == '\'') {
        try strings.scanString(self);
        return;
    }
    if (ch == '`') {
        if (self.peek(1) == '`' and self.peek(2) == '`') {
            try template.scanTemplate(self);
            return;
        }
        return failScan(self, error.UnexpectedCharacter,
            \\unexpected backtick
            \\
            \\help: multiline strings use triple-backtick fences:
            \\
            \\    ```
            \\    line1
            \\    line2
            \\    ```;
            \\
            \\note: single-line strings still use "…" or '…'
        );
    }
    if (ch == '$') {
        try scanRegister(self);
        // `..` is a range / slice separator, not member access.
        if (self.peek(0) == '.' and self.peek(1) != '.') try scanMemberExpression(self);
        return;
    }
    if (ch == '@') {
        try scanCompilerKeyword(self);
        return;
    }
    if (ctx.isDigit(ch)) {
        try numbers.scanNumber(self);
        return;
    }
    if (ctx.isAlpha(ch)) {
        try scanIdentifierOrKeyword(self);
        // `..` is a range / slice separator, not member access.
        if (self.peek(0) == '.' and self.peek(1) != '.') try scanMemberExpression(self);
        return;
    }
    if (ch == '.' and self.peek(1) == '.' and self.peek(2) == '.') {
        const col = self.column;
        const line = self.line;
        _ = self.advance();
        _ = self.advance();
        _ = self.advance();
        try self.pushToken(.delimiter, "...", col, line);
        return;
    }

    // `.?` assertion-unwrap after any postfix (calls, indexes, …). Identifier /
    // register chains already emit this in `scanMemberExpression`; without this
    // branch, `.` and `?` tokenize separately and the parser reports
    // "Expected property name".
    if (ch == '.' and self.peek(1) == '?') {
        const col = self.column;
        const line = self.line;
        _ = self.advance();
        _ = self.advance();
        try self.pushToken(.delimiter, ".?", col, line);
        return;
    }

    if (self.peek(1)) |c2| {
        // Prefer 3-char assign ops (`<<=`, `>>=`) before 2-char (`<<`, `>>`, `<=`, …).
        if (self.peek(2)) |c3| {
            var three: [3]u8 = .{ ch, c2, c3 };
            if (ops.isAssignOp(three[0..])) {
                const col = self.column;
                const line = self.line;
                const val = self.source[self.pos .. self.pos + 3];
                _ = self.advance();
                _ = self.advance();
                _ = self.advance();
                try self.pushToken(.assign_op, val, col, line);
                return;
            }
        }
        var two: [2]u8 = .{ ch, c2 };
        if (ops.isAssignOp(two[0..])) {
            const col = self.column;
            const line = self.line;
            const val = self.source[self.pos .. self.pos + 2];
            _ = self.advance();
            _ = self.advance();
            try self.pushToken(.assign_op, val, col, line);
            return;
        }
        if (ops.isBinOp(two[0..])) {
            const col = self.column;
            const line = self.line;
            const val = self.source[self.pos .. self.pos + 2];
            _ = self.advance();
            _ = self.advance();
            try self.pushToken(.bin_op, val, col, line);
            return;
        }
    }

    const one = self.source[self.pos .. self.pos + 1];
    if (ops.isAssignOp(one) or ops.isBinOp(one) or ops.isUnaryOp(one)) {
        const col = self.column;
        const line = self.line;
        _ = self.advance();
        const typ: TokenType = if (ops.isBinOp(one))
            .bin_op
        else if (ops.isAssignOp(one))
            .assign_op
        else
            .unary_op;
        try self.pushToken(typ, one, col, line);
        return;
    }

    if (keywords.isDelimiter(ch)) {
        const col = self.column;
        const line = self.line;
        _ = self.advance();
        try self.pushToken(.delimiter, one, col, line);
        return;
    }

    return failScan(self, error.UnexpectedCharacter, "Unexpected character");
}

fn scanRegister(self: *ctx.Scanner) ScanError!void {
    const col = self.column;
    const line = self.line;
    _ = self.advance();
    const start = self.pos;
    while (self.peek(0)) |c| {
        if (!ctx.isAlphaNumeric(c)) break;
        _ = self.advance();
    }
    if (self.pos == start) return failScan(self, error.ExpectedRegister, "Expected register name after '$'");
    try self.pushToken(.v_register, self.source[start..self.pos], col, line);
}

fn scanCompilerKeyword(self: *ctx.Scanner) ScanError!void {
    const col = self.column;
    const line = self.line;
    _ = self.advance();
    const start = self.pos;
    while (self.peek(0)) |c| {
        if (!ctx.isAlphaNumeric(c)) break;
        _ = self.advance();
    }
    if (self.pos == start) return failScan(self, error.ExpectedCompilerKeyword, "Expected compiler keyword after '@'");
    const kw = self.source[start..self.pos];
    if (!keywords.isCompilerSymbol(kw)) {
        return failScan(self, error.InvalidCompilerKeyword, "Unknown compiler keyword");
    }
    try self.pushToken(.compiler_keyword, kw, col, line);
}

fn scanIdentifierOrKeyword(self: *ctx.Scanner) ScanError!void {
    const col = self.column;
    const line = self.line;
    const start = self.pos;
    while (self.peek(0)) |c| {
        if (!ctx.isAlphaNumeric(c)) break;
        _ = self.advance();
    }
    const word = self.source[start..self.pos];
    if (word.len == 0) return;
    if (std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false")) {
        try self.pushToken(.boolean, word, col, line);
        return;
    }
    const typ: TokenType = if (keywords.isKeyword(word)) .keyword else .identifier;
    try self.pushToken(typ, word, col, line);
}

fn scanMemberExpression(self: *ctx.Scanner) ScanError!void {
    const base = self.previous() orelse return failScan(self, error.InvalidMember, "Member access '.' must follow a register or identifier");
    if (base.type != .v_register and base.type != .identifier) return failScan(self, error.InvalidMember, "Member access '.' must follow a register or identifier");
    while (self.peek(0) == '.') {
        const col = self.column;
        const line = self.line;
        // `.?` is the assertion-unwrap postfix — emit it as a single ".?" delimiter
        // rather than splitting into "." + "?" so the parser can pattern-match it.
        if (self.peek(1) == '?') {
            _ = self.advance(); // '.'
            _ = self.advance(); // '?'
            try self.pushToken(.delimiter, ".?", col, line);
            return; // no further chaining after .?
        }
        _ = self.advance();
        try self.pushToken(.delimiter, ".", col, line);
        const ch = self.peek(0) orelse return failScan(self, error.InvalidMember, "Expected property name after '.'");
        if (!ctx.isAlphaNumeric(ch)) return failScan(self, error.InvalidMember, "Expected property name after '.'");
        try scanIdentifierOrKeyword(self);
    }
}

test "scan integers and registers" {
    const src = "$x = 42\n";
    var result = try scan(std.testing.allocator, src, "t.lls");
    defer deinitScanResult(&result);
    try std.testing.expect(result.tokens.items.len >= 4);
    try std.testing.expect(result.tokens.items[0].type == .v_register);
    try std.testing.expectEqualStrings("x", result.tokens.items[0].value);
}

test "scan .? after call and identifier" {
    var after_id = try scan(std.testing.allocator, "o.?", "t.lls");
    defer deinitScanResult(&after_id);
    try std.testing.expectEqualStrings(".?", after_id.tokens.items[1].value);

    var after_call = try scan(std.testing.allocator, "opt().?", "t.lls");
    defer deinitScanResult(&after_call);
    const toks = after_call.tokens.items;
    try std.testing.expectEqualStrings("(", toks[1].value);
    try std.testing.expectEqualStrings(")", toks[2].value);
    try std.testing.expectEqualStrings(".?", toks[3].value);
}

test "scan hex binary octal" {
    var result = try scan(std.testing.allocator, "0xFF 0b1010 0o77", "t.lls");
    defer deinitScanResult(&result);
    try std.testing.expect(result.tokens.items[0].type == .hex);
    try std.testing.expect(result.tokens.items[1].type == .binary);
    try std.testing.expect(result.tokens.items[2].type == .octal);
}

test "scan compiler keywords" {
    var result = try scan(std.testing.allocator, "@func @if @for @enum", "t.lls");
    defer deinitScanResult(&result);
    try std.testing.expect(result.tokens.items[0].type == .compiler_keyword);
    try std.testing.expectEqualStrings("func", result.tokens.items[0].value);
    try std.testing.expectEqualStrings("enum", result.tokens.items[3].value);
    try std.testing.expect(result.tokens.items[0].word == .func);
    try std.testing.expect(result.tokens.items[3].word == .@"enum");
}

test "scan tags delimiters and ops" {
    var result = try scan(std.testing.allocator, "( ) { } ; == +=", "t.lls");
    defer deinitScanResult(&result);
    try std.testing.expect(result.tokens.items[0].delim == .lparen);
    try std.testing.expect(result.tokens.items[1].delim == .rparen);
    try std.testing.expect(result.tokens.items[2].delim == .lbrace);
    try std.testing.expect(result.tokens.items[3].delim == .rbrace);
    try std.testing.expect(result.tokens.items[4].delim == .semicolon);
    try std.testing.expect(result.tokens.items[5].op == .eq_eq);
    try std.testing.expect(result.tokens.items[6].op == .plus_eq);
}

test "scan rejects unknown compiler keyword" {
    // Recovery skips the bad `@name` and continues; `@func` must still tokenize.
    var result = try scan(std.testing.allocator, "@notARealThing @func", "t.lls");
    defer deinitScanResult(&result);
    try std.testing.expect(result.tokens.items.len >= 2);
    try std.testing.expect(result.tokens.items[0].type == .compiler_keyword);
    try std.testing.expectEqualStrings("func", result.tokens.items[0].value);
}

test "scan simple template" {
    var result = try scan(std.testing.allocator, "```\nhi\n```", "t.lls");
    defer deinitScanResult(&result);
    try std.testing.expect(result.tokens.items[0].type == .template);
    try std.testing.expectEqualStrings("hi", result.tokens.items[0].value);
    const parts = result.tokens.items[0].template_parts.?;
    try std.testing.expectEqual(@as(usize, 1), parts.len);
    try std.testing.expect(!parts[0].is_hole);
}

test "scan template with hole" {
    var result = try scan(std.testing.allocator, "```\nhi ${name}!\n```", "t.lls");
    defer deinitScanResult(&result);
    try std.testing.expect(result.tokens.items[0].type == .template);
    const parts = result.tokens.items[0].template_parts.?;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expect(!parts[0].is_hole);
    try std.testing.expect(parts[1].is_hole);
    try std.testing.expectEqualStrings("name", parts[1].value);
    try std.testing.expect(!parts[2].is_hole);
    try std.testing.expectEqualStrings("!", parts[2].value);
}
