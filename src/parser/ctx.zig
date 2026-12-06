const std = @import("std");
const tokens_mod = @import("../scanner/tokens.zig");
const ast = @import("../ast/root.zig");
const report = @import("../errors/report.zig");

pub const Token = tokens_mod.Token;
pub const TokenType = tokens_mod.TokenType;
pub const Delim = tokens_mod.Delim;
pub const Op = tokens_mod.Op;
pub const Word = tokens_mod.Word;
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

    pub fn checkDelimTag(self: *const Parser, want: Delim) bool {
        if (want == .none) return false;
        const next = self.peek(0) orelse return false;
        if (next.type == .delimiter) return next.delim == want;
        return false;
    }

    pub fn checkDelim(self: *const Parser, value: []const u8) bool {
        const next = self.peek(0) orelse return false;
        if (next.type == .delimiter) {
            const want = tokens_mod.delimFromValue(value);
            if (want != .none) return next.delim == want;
            return std.mem.eql(u8, next.value, value);
        }
        // `|` type-union / capture; `*` pointer type; `&` shape intersection — scanned as bin_op.
        if (next.type == .bin_op) {
            return switch (next.op) {
                .pipe => std.mem.eql(u8, value, "|"),
                .star => std.mem.eql(u8, value, "*"),
                .star_star => std.mem.eql(u8, value, "**"),
                .amp => std.mem.eql(u8, value, "&"),
                else => false,
            };
        }
        return false;
    }

    pub fn checkKeyword(self: *const Parser, value: []const u8) bool {
        const next = self.peek(0) orelse return false;
        if (next.type != .keyword and next.type != .compiler_keyword) return false;
        const want = tokens_mod.wordFromValue(value);
        if (want != .none) return next.word == want;
        return std.mem.eql(u8, next.value, value);
    }

    pub fn checkWord(self: *const Parser, want: Word) bool {
        if (want == .none) return false;
        const next = self.peek(0) orelse return false;
        return (next.type == .keyword or next.type == .compiler_keyword) and next.word == want;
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
            if (typ == .delimiter) {
                if (!self.checkDelim(v)) return self.failTok(t, "{s}", .{message});
                return self.advance() orelse return error.ParseFailed;
            }
            const type_ok = self.check(typ);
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
        // If the failing token was the statement terminator itself, the next
        // token already starts a fresh statement: resume there instead of
        // scanning ahead to that statement's own semicolon.
        if (self.previous()) |prev| {
            if (prev.type == .delimiter and prev.delim == .semicolon) return;
        }
        // Nesting of `()` / `[]` from the error forward. Closers at depth 0
        // belong to an outer construct (call, index, block) — leave them.
        var group_depth: i32 = 0;
        while (!self.isAtEnd()) {
            const next = self.peek(0).?;
            if (next.type == .delimiter) {
                switch (next.delim) {
                    .lparen, .lbracket => {},
                    .rparen, .rbracket => {
                        if (group_depth == 0) return;
                    },
                    .rbrace => {
                        // Always leave `}` for parseBlock / outer consumers.
                        if (group_depth == 0) return;
                    },
                    .semicolon => {
                        _ = self.advance();
                        return;
                    },
                    .comma => {
                        // At depth 0 a comma separates sibling list/call args;
                        // stop before it so a future list-level recover can resume.
                        if (group_depth == 0) return;
                    },
                    else => {},
                }
            }
            // Scanner stores compiler keywords without the leading '@'.
            if (group_depth == 0 and next.type == .compiler_keyword) {
                switch (next.word) {
                    .func, .@"const", .@"struct", .@"enum", .@"error", .type, .alias, .@"extern", .@"for", .@"if", .@"switch", .comptime_ => return,
                    else => {},
                }
            }
            if (group_depth == 0 and next.type == .keyword and next.word == .@"return") return;
            // `$name` only opens a declaration, so it starts a new statement.
            if (group_depth == 0 and next.type == .v_register) return;

            _ = self.advance();
            if (next.type == .delimiter) {
                switch (next.delim) {
                    .lparen, .lbracket => group_depth += 1,
                    .rparen, .rbracket => group_depth -= 1,
                    else => {},
                }
            }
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
