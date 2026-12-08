const std = @import("std");
const ctx = @import("ctx.zig");
const ast = @import("../ast/root.zig");
const stmt_mod = @import("stmt.zig");
const expr = @import("expr.zig");
const types = @import("types.zig");

const Parser = ctx.Parser;
const ParseError = ctx.ParseError;
const Node = ast.Node;

pub fn parseBlock(self: *Parser) ParseError!*Node {
    _ = try self.consume(.delimiter, "Expected '{'", "{");
    self.block_depth += 1;
    defer self.block_depth -= 1;
    var statements: std.ArrayList(*Node) = .empty;
    while (!self.isAtEnd() and !self.checkDelim("}")) {
        const s = stmt_mod.parseStatement(self);
        if (s) |node| {
            try statements.append(self.arena, node);
        } else |err| {
            if (err == error.ParseFailed) {
                // Don't synchronize past `}` — leave it for parseBlock to
                // consume so we don't report a spurious "Unclosed block".
                if (self.checkDelim("}")) break;
                self.synchronize();
                continue;
            }
            return err;
        }
    }
    if (self.isAtEnd() and !self.checkDelim("}")) {
        return self.failMsg("Unclosed block: expected '}' before end of file");
    }
    _ = try self.consume(.delimiter, "Expected '}'", "}");
    const peek = self.peek(0);
    const loc: ast.Location = if (peek) |t| self.locOf(t) else .{};
    return self.create(.{ .block = .{
        .statements = try statements.toOwnedSlice(self.arena),
        .loc = loc,
    } });
}

pub fn parseLabeledBlock(self: *Parser, label: []const u8) ParseError!*Node {
    const block = try parseBlock(self);
    block.block.label = try self.dupe(label);
    return block;
}

pub fn parseSwitchExpression(self: *Parser) ParseError!*Node {
    const switch_token = self.previous() orelse return error.ParseFailed;
    _ = try self.consume(.delimiter, "Expected '('", "(");
    const cond = try expr.parseExpression(self);
    _ = try self.consume(.delimiter, "Expected ')'", ")");
    _ = try self.consume(.delimiter, "Expected '{' before switch body", "{");

    var prongs: std.ArrayList(ast.SwitchProng) = .empty;
    var saw_else = false;
    while (!self.isAtEnd() and !self.checkDelim("}")) {
        const prong_loc = if (self.peek(0)) |t| self.locOf(t) else ast.Location{};
        var is_else = false;
        var patterns: std.ArrayList(*Node) = .empty;

        if (self.check(.compiler_keyword)) {
            if (self.peek(0)) |t| {
                if (std.mem.eql(u8, t.value, "else")) {
                    _ = self.advance();
                    is_else = true;
                    saw_else = true;
                }
            }
        }

        if (!is_else) {
            if (saw_else) {
                return self.failMsg("Additional switch prongs are not allowed after '@else'");
            }
            while (true) {
                try patterns.append(self.arena, try expr.parseExpression(self));
                if (self.checkDelim(",")) {
                    _ = self.advance();
                    // Trailing comma before `=>` is not allowed; require another pattern.
                    if (self.check(.bin_op) and self.peek(0) != null and std.mem.eql(u8, self.peek(0).?.value, "=>")) {
                        return self.failMsg("Expected pattern after ',' in switch prong");
                    }
                    continue;
                }
                break;
            }
        }

        // `=>` is scanned as bin_op
        const arrow = self.peek(0) orelse return self.failMsg("Expected '=>' in switch prong");
        if (arrow.type != .bin_op or !std.mem.eql(u8, arrow.value, "=>")) {
            return self.failTok(arrow, "Expected '=>' in switch prong", .{});
        }
        _ = self.advance();

        const body = try parseBlock(self);
        if (self.checkDelim(",")) _ = self.advance();

        try prongs.append(self.arena, .{
            .patterns = try patterns.toOwnedSlice(self.arena),
            .is_else = is_else,
            .body = body,
            .loc = prong_loc,
        });
    }

    _ = try self.consume(.delimiter, "Expected '}' after switch body", "}");
    return self.create(.{ .switch_expr = .{
        .condition = cond,
        .prongs = try prongs.toOwnedSlice(self.arena),
        .loc = self.locOf(switch_token),
    } });
}

pub fn parseIfExpression(self: *Parser) ParseError!*Node {
    const if_token = self.previous() orelse return error.ParseFailed;
    _ = try self.consume(.delimiter, "Expected '('", "(");
    const cond = try expr.parseExpression(self);
    _ = try self.consume(.delimiter, "Expected ')'", ")");

    var pipe_value: ?*Node = null;
    if (self.checkDelim("|")) {
        _ = self.advance();
        pipe_value = try expr.parsePrimary(self);
        _ = try self.consume(.delimiter, "Expected '|' after pipe capture", "|");
    }

    const body = try parseBlock(self);
    var else_body: ?*Node = null;

    if (self.check(.compiler_keyword)) {
        if (self.peek(0)) |t| {
            if (std.mem.eql(u8, t.value, "else")) {
                _ = self.advance();
                if (self.check(.compiler_keyword)) {
                    if (self.peek(0)) |t2| {
                        if (std.mem.eql(u8, t2.value, "if")) {
                            _ = self.advance();
                            else_body = try parseIfExpression(self);
                        } else {
                            else_body = try parseBlock(self);
                        }
                    }
                } else {
                    else_body = try parseBlock(self);
                }
            }
        }
    }

    return self.create(.{ .if_expr = .{
        .condition = cond,
        .pipe_value = pipe_value,
        .body = body,
        .else_body = else_body,
        .loc = self.locOf(if_token),
    } });
}

/// Skip the remainder of a `@for (...)` header after a C-style loop error.
///
/// Stops after the header's closing `)` (or before a `}` that would close the
/// enclosing block) so the parser reports one C-style diagnostic instead of
/// one per leftover separator.
fn skipForHeader(self: *Parser) void {
    // Track `(`/`[` and in-header `{` separately: a stray `}` inside a
    // parenthesised expression must not be mistaken for a brace opened in the
    // header, or recovery would swallow the enclosing block's closing brace.
    var group_depth: i32 = 0;
    var brace_depth: i32 = 0;
    while (!self.isAtEnd()) {
        const t = self.peek(0).?;
        if (t.type == .delimiter) {
            switch (t.delim) {
                .lparen, .lbracket => group_depth += 1,
                .rparen => {
                    if (group_depth == 0) {
                        _ = self.advance();
                        return;
                    }
                    group_depth -= 1;
                },
                .rbracket => {
                    if (group_depth == 0) return;
                    group_depth -= 1;
                },
                .lbrace => brace_depth += 1,
                .rbrace => {
                    if (brace_depth == 0) return;
                    brace_depth -= 1;
                },
                else => {},
            }
        }
        _ = self.advance();
    }
}

pub fn parseForExpression(self: *Parser) ParseError!*Node {
    const for_token = self.previous() orelse return error.ParseFailed;
    _ = try self.consume(.delimiter, "Expected '('", "(");
    const expr1 = try expr.parseExpression(self);

    if (self.checkDelim(";")) {
        // Consume the rest of the C-style header before reporting so recovery
        // does not turn every remaining `;` into an extra "Unexpected token"
        // diagnostic. Sibling statement recovery stays untouched.
        skipForHeader(self);
        return self.failTok(for_token, "C-style 'for' loops are not supported; use '@for (0..N) |i|' for ranges or '@for (condition)' for conditions", .{});
    }

    if (self.checkDelim(",")) {
        _ = self.advance();
        _ = try self.consume(.number, "Expected '0' for array index range", "0");
        _ = try self.consume(.bin_op, "Expected '..' for array index range", "..");
    }

    _ = try self.consume(.delimiter, "Expected ')'", ")");

    var captures: std.ArrayList(ast.Capture) = .empty;
    if (self.checkDelim("|")) {
        _ = self.advance();
        while (true) {
            const name = try self.consume(.identifier, "Expected capture name", null);
            try captures.append(self.arena, .{ .name = try self.dupe(name.value), .by_ref = false });
            if (self.checkDelim(",")) {
                _ = self.advance();
            } else break;
        }
        _ = try self.consume(.delimiter, "Expected '|' to close captures", "|");
    }

    const body = try parseBlock(self);
    const caps = try captures.toOwnedSlice(self.arena);

    return self.create(.{ .for_expr = .{
        .expr = expr1,
        .captures = caps,
        .label = null,
        .body = body,
        .loc = self.locOf(for_token),
    } });
}

pub fn parseReturnStatement(self: *Parser) ParseError!*Node {
    const keyword = try self.consume(.keyword, "Expected 'return'", "return");
    var return_value: ?*Node = null;
    if (!self.checkDelim(";")) {
        return_value = if (self.in_type_fn) try types.parseType(self) else try expr.parseExpression(self);
    }
    _ = try self.consume(.delimiter, "Expected ';'", ";");
    return self.create(.{ .return_expr = .{
        .return_value = return_value,
        .loc = self.locOf(keyword),
    } });
}

pub fn parseDeferStatement(self: *Parser, is_errdefer: bool) ParseError!*Node {
    const kw = if (is_errdefer) "errdefer" else "defer";
    const keyword = try self.consume(.keyword, "Expected keyword", kw);
    const body: *Node = if (self.checkDelim("{"))
        try parseBlock(self)
    else blk: {
        const e = try expr.parseExpression(self);
        _ = try self.consume(.delimiter, "Expected ';' after defer", ";");
        break :blk e;
    };
    return self.create(.{ .defer_stmt = .{ .body = body, .is_errdefer = is_errdefer, .loc = self.locOf(keyword) } });
}

pub fn parseBreakStatement(self: *Parser) ParseError!*Node {
    const keyword = try self.consume(.keyword, "Expected 'break'", "break");
    var label: ?[]const u8 = null;
    if (self.checkDelim(":")) {
        _ = self.advance();
        const lab = try self.consume(.identifier, "Expected label after ':' in break statement", null);
        label = try self.dupe(lab.value);
    }
    var value: ?*Node = null;
    if (!self.checkDelim(";")) {
        value = try expr.parseExpression(self);
    }
    _ = try self.consume(.delimiter, "Expected ';'", ";");
    return self.create(.{ .break_expr = .{
        .label = label,
        .value = value,
        .loc = self.locOf(keyword),
    } });
}

pub fn parseContinueStatement(self: *Parser) ParseError!*Node {
    const keyword = try self.consume(.keyword, "Expected 'continue'", "continue");
    var label: ?[]const u8 = null;
    if (self.checkDelim(":")) {
        _ = self.advance();
        const lab = try self.consume(.identifier, "Expected label after ':' in continue statement", null);
        label = try self.dupe(lab.value);
    }
    // Labeled switch continue: `continue :sw new_value;`.
    var value: ?*Node = null;
    if (!self.checkDelim(";")) {
        value = try expr.parseExpression(self);
    }
    _ = try self.consume(.delimiter, "Expected ';'", ";");
    return self.create(.{ .continue_expr = .{ .label = label, .value = value, .loc = self.locOf(keyword) } });
}
