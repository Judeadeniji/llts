const std = @import("std");
const tokens_mod = @import("../scanner/tokens.zig");
const ast = @import("../ast/root.zig");
const report = @import("../errors/report.zig");

pub const Token = tokens_mod.Token;
pub const TokenType = tokens_mod.TokenType;
pub const Node = ast.Node;
pub const Location = ast.Location;
pub const Document = ast.Document;

pub const ParseError = error{
    ParseFailed,
    OutOfMemory,
};

pub const Parser = struct {
    tokens: []const Token,
    current: usize = 0,
    path: []const u8,
    source: []const u8,
    arena: std.mem.Allocator,
    diag_allocator: std.mem.Allocator,
    diagnostics: ?*std.ArrayList(ast.Diagnostic) = null,
    /// Inside a function declared `: type`, `return` takes a type expression.
    in_type_fn: bool = false,
    /// Nesting depth of `{ ... }` blocks. File-scope-only declarations such as
    /// `@extern` are rejected when this is non-zero.
    block_depth: usize = 0,

    pub fn peek(self: *const Parser, step: usize) ?Token {
        const i = self.current + step;
        if (i >= self.tokens.len) return null;
        return self.tokens[i];
    }

    pub fn previous(self: *const Parser) ?Token {
        if (self.current == 0) return null;
        return self.tokens[self.current - 1];
    }

    pub fn isAtEnd(self: *const Parser) bool {
        const next = self.peek(0) orelse return true;
        return next.type == .eof;
    }

    pub fn check(self: *const Parser, typ: TokenType) bool {
        if (self.isAtEnd()) return false;
        const next = self.peek(0) orelse return false;
        return next.type == typ;
    }

    pub fn checkDelim(self: *const Parser, value: []const u8) bool {
        const next = self.peek(0) orelse return false;
        if (!std.mem.eql(u8, next.value, value)) return false;
        if (next.type == .delimiter) return true;
        // `|` type-union / capture; `*` pointer type; `&` shape intersection — scanned as bin_op.
        if (next.type == .bin_op) {
            return std.mem.eql(u8, value, "|") or std.mem.eql(u8, value, "*") or std.mem.eql(u8, value, "**") or std.mem.eql(u8, value, "&");
        }
        return false;
    }

    pub fn checkKeyword(self: *const Parser, value: []const u8) bool {
        const next = self.peek(0) orelse return false;
        return (next.type == .keyword or next.type == .compiler_keyword) and std.mem.eql(u8, next.value, value);
    }

    pub fn advance(self: *Parser) ?Token {
        if (!self.isAtEnd()) self.current += 1;
        return self.previous();
    }

    pub fn match(self: *Parser, typ: TokenType) bool {
        if (self.check(typ)) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    /// Consume a delimiter (or dual-typed `|`/`*`/`&`/`**` bin_op) when present.
    pub fn matchDelim(self: *Parser, value: []const u8) bool {
        if (self.checkDelim(value)) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    /// Consume a language or compiler keyword when present.
    pub fn matchKeyword(self: *Parser, value: []const u8) bool {
        if (self.checkKeyword(value)) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    /// Require a delimiter; fail with `message` when absent (including at EOF).
    pub fn expectDelim(self: *Parser, value: []const u8, message: []const u8) ParseError!Token {
        return self.consume(.delimiter, message, value);
    }

    pub fn consume(
        self: *Parser,
        typ: TokenType,
        message: []const u8,
        value: ?[]const u8,
    ) ParseError!Token {
        if (value) |v| {
            const t = self.peek(0) orelse return self.failMsg(message);
            // EOF must not succeed a valued consume: isAtEnd() is true on
            // `.eof`, so advance() would return the previous token instead.
            if (t.type == .eof) return self.failTok(t, "{s}", .{message});
            const type_ok = self.check(typ) or
                (typ == .delimiter and t.type == .bin_op and
                    (std.mem.eql(u8, v, "|") or std.mem.eql(u8, v, "*") or std.mem.eql(u8, v, "&")));
            if (!(std.mem.eql(u8, t.value, v) and type_ok)) {
                return self.failTok(t, "{s}", .{message});
            }
            return self.advance() orelse return error.ParseFailed;
        }
        if (self.check(typ)) {
            return self.advance() orelse return error.ParseFailed;
        }
        const next = self.peek(0) orelse return self.failMsg(message);
        return self.failTok(next, "{s}", .{message});
    }

    pub fn failTok(self: *Parser, token: Token, comptime fmt: []const u8, args: anytype) ParseError {
        var msg_buf: [512]u8 = undefined;
        const message = std.fmt.bufPrint(&msg_buf, fmt, args) catch "parse error";

        if (self.diagnostics) |diags| {
            diags.append(self.diag_allocator, .{
                .line = token.line,
                .column = token.column,
                .message = self.arena.dupe(u8, message) catch "parse error",
            }) catch {};
            return error.ParseFailed;
        }

        report.reportSourceError(self.path, self.source, token.line, token.column, message);
        report.reportLocationFrameCol(self.path, token.line, token.column, "<parse>");
        return error.ParseFailed;
    }

    /// Emit a diagnostic without format-string interpolation (message may contain `{}`).
    pub fn failTokRaw(self: *Parser, token: Token, message: []const u8) ParseError {
        if (self.diagnostics) |diags| {
            diags.append(self.diag_allocator, .{
                .line = token.line,
                .column = token.column,
                .message = self.arena.dupe(u8, message) catch "parse error",
            }) catch {};
            return error.ParseFailed;
        }

        report.reportSourceError(self.path, self.source, token.line, token.column, message);
        report.reportLocationFrameCol(self.path, token.line, token.column, "<parse>");
        return error.ParseFailed;
    }

    pub fn synchronize(self: *Parser) void {
        _ = self.advance();
        while (!self.isAtEnd()) {
            const prev = self.previous().?;
            if (prev.type == .delimiter and std.mem.eql(u8, prev.value, ";")) return;
            const next = self.peek(0).?;
            if (next.type == .delimiter and std.mem.eql(u8, next.value, "}")) return;
            // Scanner stores compiler keywords without the leading '@'
            // (e.g. "func", not "@func"). Sync on declaration / control
            // starters so multi-error recovery can resume at the next stmt.
            if (next.type == .compiler_keyword) {
                if (std.mem.eql(u8, next.value, "func") or
                    std.mem.eql(u8, next.value, "const") or
                    std.mem.eql(u8, next.value, "struct") or
                    std.mem.eql(u8, next.value, "enum") or
                    std.mem.eql(u8, next.value, "error") or
                    std.mem.eql(u8, next.value, "type") or
                    std.mem.eql(u8, next.value, "alias") or
                    std.mem.eql(u8, next.value, "extern") or
                    std.mem.eql(u8, next.value, "for") or
                    std.mem.eql(u8, next.value, "if") or
                    std.mem.eql(u8, next.value, "switch") or
                    std.mem.eql(u8, next.value, "comptime")) return;
            }
            if (next.type == .keyword and std.mem.eql(u8, next.value, "return")) return;
            _ = self.advance();
        }
    }

    pub fn failMsg(self: *Parser, message: []const u8) ParseError {
        const t = self.peek(0) orelse Token{ .type = .eof, .value = "", .line = 0, .column = 0 };
        return self.failTok(t, "{s}", .{message});
    }

    pub fn rejectRegisterSigil(self: *Parser, token: Token, next: ?Token) ParseError {
        const name = token.value;
        if (next) |n| {
            if (n.type == .assign_op) {
                return self.failTok(token, "'$' is only used in declarations (@const $name / $name = ...); write '{s} {s} ...' without '$'", .{ name, n.value });
            }
        }
        return self.failTok(token, "'$' is only used in declarations (@const $name / $name = ...); write '{s}' without '$'", .{name});
    }

    pub fn locOf(self: *const Parser, token: Token) Location {
        return .{ .line = token.line, .column = token.column, .path = self.path };
    }

    pub fn dupe(self: *Parser, s: []const u8) ParseError![]const u8 {
        return self.arena.dupe(u8, s) catch return error.OutOfMemory;
    }

    pub fn create(self: *Parser, node: Node) ParseError!*Node {
        const n = self.arena.create(Node) catch return error.OutOfMemory;
        n.* = node;
        return n;
    }

    pub fn setPublic(node: *Node) void {
        switch (node.*) {
            .struct_decl => |*s| s.is_public = true,
            .enum_decl => |*e| e.is_public = true,
            .error_decl => |*e| e.is_public = true,
            .type_decl => |*t| t.is_public = true,
            .function_decl => |*f| f.is_public = true,
            .declaration => |*d| d.is_public = true,
            .extern_decl => |*e| e.is_public = true,
            else => {},
        }
    }
};
