const std = @import("std");
const ctx = @import("ctx.zig");
const ast = @import("../ast/root.zig");
const precedence = @import("../shared/precedence.zig");
const types = @import("types.zig");
const control = @import("control.zig");
const decl = @import("decl.zig");
const expr_asm = @import("expr_asm.zig");
const expr_template = @import("expr_template.zig");

const Parser = ctx.Parser;
const ParseError = ctx.ParseError;
const Node = ast.Node;

pub fn parseExpression(self: *Parser) ParseError!*Node {
    return parseAssignment(self);
}

fn parseAssignment(self: *Parser) ParseError!*Node {
    const left = try parseBinary(self, 0);
    const tok = self.peek(0) orelse return left;
    if (tok.type == .assign_op) {
        _ = self.advance();
        const right = try parseAssignment(self);
        return self.create(.{ .assignment = .{
            .left = left,
            .operator = try self.dupe(tok.value),
            .right = right,
            .loc = left.loc(),
        } });
    }
    return left;
}

fn parseBinary(self: *Parser, min_prec: i32) ParseError!*Node {
    return parseBinaryInternal(self, min_prec, true);
}

fn parseBinaryInternal(self: *Parser, min_prec: i32, allow_range: bool) ParseError!*Node {
    var left = try parseUnary(self);
    while (true) {
        const tok = self.peek(0) orelse break;
        if (tok.type != .bin_op) break;
        if (!allow_range and std.mem.eql(u8, tok.value, "..")) break;
        const prec = precedence.PRECEDENCE.of(tok.value);
        if (prec < 0 or prec < min_prec) break;
        _ = self.advance();
        const right = try parseBinaryInternal(self, prec + 1, allow_range);
        left = try self.create(.{ .binary = .{
            .left = left,
            .operator = try self.dupe(tok.value),
            .right = right,
            .loc = left.loc(),
        } });
    }
    return left;
}

fn parseUnary(self: *Parser) ParseError!*Node {
    const tok = self.peek(0) orelse return parsePostfix(self);
    if (tok.type == .unary_op) {
        _ = self.advance();
        const arg = try parseUnary(self);
        return self.create(.{ .unary = .{
            .operator = try self.dupe(tok.value),
            .arg = arg,
            .loc = arg.loc(),
        } });
    }
    // `**p` lexes as one token but means `*(*p)`: two nested dereferences.
    if (tok.type == .bin_op and std.mem.eql(u8, tok.value, "**")) {
        _ = self.advance();
        const arg = try parseUnary(self);
        const inner = try self.create(.{ .unary = .{
            .operator = try self.dupe("*"),
            .arg = arg,
            .loc = arg.loc(),
        } });
        return self.create(.{ .unary = .{
            .operator = try self.dupe("*"),
            .arg = inner,
            .loc = arg.loc(),
        } });
    }
    if (tok.type == .bin_op and (std.mem.eql(u8, tok.value, "+") or std.mem.eql(u8, tok.value, "-") or
        std.mem.eql(u8, tok.value, "~") or std.mem.eql(u8, tok.value, "&") or
        std.mem.eql(u8, tok.value, "*")))
    {
        _ = self.advance();
        const arg = try parseUnary(self);
        return self.create(.{ .unary = .{
            .operator = try self.dupe(tok.value),
            .arg = arg,
            .loc = arg.loc(),
        } });
    }
    // `const "x"` / `const [1, "a"]` — keep singleton / deep literal types.
    if (tok.type == .keyword and std.mem.eql(u8, tok.value, "const")) {
        _ = self.advance();
        const arg = try parseUnary(self);
        return self.create(.{ .unary = .{
            .operator = try self.dupe("const"),
            .arg = arg,
            .loc = arg.loc(),
        } });
    }
    return parsePostfix(self);
}

fn parsePostfix(self: *Parser) ParseError!*Node {
    var e = try parsePrimary(self);
    while (true) {
        const tok = self.peek(0) orelse break;
        if (tok.type == .delimiter and std.mem.eql(u8, tok.value, "(")) {
            e = try finishCall(self, e);
            continue;
        }
        if (tok.type == .delimiter and std.mem.eql(u8, tok.value, ".")) {
            _ = self.advance();
            // Tuple fields `.0` / `.1` use number tokens; structs use identifiers.
            const prop = self.peek(0) orelse return self.failMsg("Expected property name");
            if (prop.type == .number or prop.type == .hex or prop.type == .octal or prop.type == .binary) {
                _ = self.advance();
                const prop_node = try self.create(.{ .primary = .{
                    .kind = .identifier,
                    .name = try self.dupe(prop.value),
                    .loc = self.locOf(prop),
                } });
                e = try self.create(.{ .member = .{
                    .object = e,
                    .property = prop_node,
                    .loc = e.loc(),
                } });
                continue;
            }
            const prop_tok = try self.consume(.identifier, "Expected property name", null);
            const prop_node = try self.create(.{ .primary = .{
                .kind = .identifier,
                .name = try self.dupe(prop_tok.value),
                .loc = self.locOf(prop_tok),
            } });
            e = try self.create(.{ .member = .{
                .object = e,
                .property = prop_node,
                .loc = e.loc(),
            } });
            continue;
        }
        if (tok.type == .delimiter and std.mem.eql(u8, tok.value, "[")) {
            const start_tok = tok;
            _ = self.advance();
            // Bounds must not consume `..` (range is slice syntax here, not a binary expr).
            var start_expr: ?*Node = null;
            var end_expr: ?*Node = null;
            var is_slice = false;

            if (self.check(.bin_op) and self.peek(0) != null and std.mem.eql(u8, self.peek(0).?.value, "..")) {
                // `[..j]` or `[..]`
                is_slice = true;
                _ = self.advance(); // '..'
                if (!(self.checkDelim("]"))) {
                    end_expr = try parseBinaryInternal(self, 0, false);
                }
            } else {
                start_expr = try parseBinaryInternal(self, 0, false);
                if (self.check(.bin_op) and self.peek(0) != null and std.mem.eql(u8, self.peek(0).?.value, "..")) {
                    is_slice = true;
                    _ = self.advance(); // '..'
                    if (!(self.checkDelim("]"))) {
                        end_expr = try parseBinaryInternal(self, 0, false);
                    }
                }
            }
            _ = try self.consume(.delimiter, "Expected ']'", "]");
            if (!is_slice and start_expr == null) {
                return self.failTok(start_tok, "Expected index expression", .{});
            }
            e = try self.create(.{ .index = .{
                .object = e,
                .index = start_expr,
                .end = end_expr,
                .is_slice = is_slice,
                .loc = e.loc(),
            } });
            continue;
        }
        if (tok.type == .delimiter and std.mem.eql(u8, tok.value, "{")) {
            if (e.* == .primary or e.* == .member) {
                e = try finishStructInit(self, e, tok);
                continue;
            }
            // `Type(T) { field: value }` — an object literal whose type is an
            // instantiation. Require field-init shape so a call followed by a
            // block (`f(x) { … }`) still parses as two statements.
            if (e.* == .call and looksLikeFieldInitObject(self)) {
                e = try finishStructInit(self, e, tok);
                continue;
            }
        }
        // `.?` assertion-unwrap: panics if the value is null, otherwise unwraps.
        if (tok.type == .delimiter and std.mem.eql(u8, tok.value, ".?")) {
            _ = self.advance();
            e = try self.create(.{ .unwrap_expr = .{ .expression = e, .loc = e.loc() } });
            continue;
        }
        if (tok.type == .delimiter and std.mem.eql(u8, tok.value, "?")) {
            _ = self.advance();
            e = try self.create(.{ .try_expr = .{ .expression = e, .loc = e.loc() } });
            continue;
        }
        break;
    }
    return e;
}

fn finishStructInit(self: *Parser, type_expr: ?*Node, tok: ctx.Token) ParseError!*Node {
    _ = self.advance(); // '{'
    var fields: std.ArrayList(ast.StructFieldInit) = .empty;
    while (!self.isAtEnd() and !self.checkDelim("}")) {
        const field_name = try self.consume(.identifier, "Expected field name in struct initialization", null);
        _ = try self.consume(.delimiter, "Expected ':' after field name", ":");
        const field_value = try parseExpression(self);
        try fields.append(self.arena, .{
            .name = try self.dupe(field_name.value),
            .value = field_value,
        });
        if (self.checkDelim(",")) {
            _ = self.advance();
        } else break;
    }
    _ = try self.consume(.delimiter, "Expected '}' after struct initialization", "}");
    return self.create(.{ .struct_init = .{
        .type_expr = type_expr,
        .fields = try fields.toOwnedSlice(self.arena),
        .loc = self.locOf(tok),
    } });
}

/// `{ ident: …` — object/struct field init, not a block.
pub fn looksLikeFieldInitObject(self: *const Parser) bool {
    const brace = self.peek(0) orelse return false;
    if (brace.type != .delimiter or !std.mem.eql(u8, brace.value, "{")) return false;
    const name = self.peek(1) orelse return false;
    if (name.type != .identifier) return false;
    const colon = self.peek(2) orelse return false;
    return colon.type == .delimiter and std.mem.eql(u8, colon.value, ":");
}

/// `Type { f: v, … }` with an already-parsed type node (e.g. `$p: Point = { … }`).
pub fn parseStructInitWithType(self: *Parser, type_expr: *Node) ParseError!*Node {
    const tok = self.peek(0) orelse return self.failMsg("Expected '{' for object initialization");
    if (tok.type != .delimiter or !std.mem.eql(u8, tok.value, "{")) {
        return self.failTok(tok, "Expected '{{' for object initialization", .{});
    }
    return finishStructInit(self, type_expr, tok);
}

/// Intrinsics whose argument is a type rather than a value. Their arguments
/// must parse in type position so inline types work: `@zeroed({x: i64})`,
/// `@zeroed(?*T)`, `@zeroed([4]u8)`, `@zeroed(A | B)`. Parsed as an expression,
/// `{x: i64}` would become a struct initializer instead of a shape type.
fn takesTypeArgs(callee: *const Node) bool {
    if (callee.* != .primary) return false;
    return std.mem.eql(u8, callee.primary.name, "@zeroed") or
        std.mem.eql(u8, callee.primary.name, "@sizeOf") or
        std.mem.eql(u8, callee.primary.name, "@alignOf") or
        std.mem.eql(u8, callee.primary.name, "@fromBytes") or
        std.mem.eql(u8, callee.primary.name, "@ptrFromInt");
}

pub fn finishCall(self: *Parser, callee: *Node) ParseError!*Node {
    _ = try self.consume(.delimiter, "Expected '('", "(");
    if (callee.* == .primary and std.mem.eql(u8, callee.primary.name, "@asm") and
        !self.check(.string) and !self.check(.template))
    {
        return expr_asm.finishExtendedAsmCall(self, callee);
    }
    const type_args = takesTypeArgs(callee);
    var args: std.ArrayList(*Node) = .empty;
    if (!self.checkDelim(")")) {
        while (true) {
            // Only the leading argument of a type-taking intrinsic is a type:
            // `@fromBytes(T, bytes)` mixes a type with a runtime byte slice.
            const arg = if (type_args and args.items.len == 0) try types.parseType(self) else try parseExpression(self);
            try args.append(self.arena, arg);
            if (self.checkDelim(",")) {
                _ = self.advance();
            } else break;
        }
    }
    _ = try self.consume(.delimiter, "Expected ')'", ")");
    return self.create(.{ .call = .{
        .callee = callee,
        .args = try args.toOwnedSlice(self.arena),
        .loc = callee.loc(),
    } });
}


pub fn parsePrimary(self: *Parser) ParseError!*Node {
    const token = self.peek(0) orelse return self.failMsg("Unexpected end of expression");
    switch (token.type) {
        .boolean, .string, .number, .hex, .binary, .octal => return parseLiteral(self),
        .template => return expr_template.parseTemplate(self, token),
        .keyword => {
            if (std.mem.eql(u8, token.value, "error")) {
                _ = self.advance();
                _ = try self.consume(.delimiter, "Expected '(' after error", "(");
                var args: std.ArrayList(*Node) = .empty;
                if (!self.checkDelim(")")) {
                    while (true) {
                        try args.append(self.arena, try parseExpression(self));
                        if (self.checkDelim(",")) {
                            _ = self.advance();
                        } else break;
                    }
                }
                _ = try self.consume(.delimiter, "Expected ')' after error(...)", ")");
                return self.create(.{ .error_expr = .{
                    .args = try args.toOwnedSlice(self.arena),
                    .loc = self.locOf(token),
                } });
            }
            if (std.mem.eql(u8, token.value, "null")) {
                _ = self.advance();
                return self.create(.{ .literal = .{
                    .literal_type = .null,
                    .value = try self.dupe("null"),
                    .loc = self.locOf(token),
                } });
            }
        },
        .compiler_keyword => {
            if (std.mem.eql(u8, token.value, "if")) {
                _ = self.advance();
                return control.parseIfExpression(self);
            }
            if (std.mem.eql(u8, token.value, "switch")) {
                _ = self.advance();
                return control.parseSwitchExpression(self);
            }
            if (std.mem.eql(u8, token.value, "for")) {
                _ = self.advance();
                return control.parseForExpression(self);
            }
            if (std.mem.eql(u8, token.value, "func")) {
                _ = self.advance();
                return decl.parseCompilerFunc(self);
            }
            if (std.mem.eql(u8, token.value, "comptime")) {
                const comptime_tok = token;
                _ = self.advance();
                const next = self.peek(0) orelse return self.failMsg("Expected block or expression after @comptime");
                const inner = if (next.type == .delimiter and std.mem.eql(u8, next.value, "{"))
                    try control.parseBlock(self)
                else
                    try parseExpression(self);
                return self.create(.{ .comptime_expr = .{
                    .expr = inner,
                    .loc = self.locOf(comptime_tok),
                } });
            }
            _ = self.advance();
            const name = try std.fmt.allocPrint(self.arena, "@{s}", .{token.value});
            return self.create(.{ .primary = .{
                .kind = .identifier,
                .name = name,
                .loc = self.locOf(token),
            } });
        },
        .identifier => {
            if (self.peek(1)) |n| {
                if (n.type == .delimiter and std.mem.eql(u8, n.value, ":")) {
                    if (self.peek(2)) |n2| {
                        if (n2.type == .delimiter and std.mem.eql(u8, n2.value, "{")) {
                            const label = token.value;
                            _ = self.advance();
                            _ = self.advance();
                            return control.parseLabeledBlock(self, label);
                        }
                    }
                }
            }
            _ = self.advance();
            return self.create(.{ .primary = .{
                .kind = .identifier,
                .name = try self.dupe(token.value),
                .loc = self.locOf(token),
            } });
        },
        .v_register => return self.rejectRegisterSigil(token, self.peek(1)),
        .delimiter => {
            if (std.mem.eql(u8, token.value, "(")) {
                _ = self.advance();
                const inner = try parseExpression(self);
                _ = try self.consume(.delimiter, "Expected ')'", ")");
                return inner;
            }
            if (std.mem.eql(u8, token.value, "[")) return parseBracketPrimary(self, token);
            if (std.mem.eql(u8, token.value, "{")) {
                // `{ field: value }` in expression position is an inferred
                // object literal, not a block.
                if (looksLikeFieldInitObject(self)) return finishStructInit(self, null, token);
                return control.parseBlock(self);
            }
            if (std.mem.eql(u8, token.value, "?") and looksLikeTypeContinuation(self.peek(1))) {
                return types.parseType(self);
            }
        },
        .bin_op => {
            // `*T` as a type expression (e.g. `@sizeOf(*Point)`).
            if (std.mem.eql(u8, token.value, "*") and looksLikeTypeContinuation(self.peek(1))) {
                return types.parseType(self);
            }
        },
        else => {},
    }
    return self.failTok(token, "Unexpected token in expression: '{s}'", .{token.value});
}

/// `[` … `]` in expression position: array type (`[]T`, `[N]T`) or array literal (`[1, 2]`).
fn parseBracketPrimary(self: *Parser, token: ctx.Token) ParseError!*Node {
    const t1 = self.peek(1) orelse return parseArrayLiteral(self, token);

    // `[]T` vs `[]`
    if (t1.type == .delimiter and std.mem.eql(u8, t1.value, "]")) {
        if (looksLikeTypeContinuation(self.peek(2))) return parseTypedLiteralOrType(self);
        return parseArrayLiteral(self, token);
    }

    // `[N]T` vs `[N]` / `[N, …]`
    if (isArrayLengthToken(t1)) {
        const t2 = self.peek(2) orelse return parseArrayLiteral(self, token);
        if (t2.type == .delimiter and std.mem.eql(u8, t2.value, "]")) {
            if (looksLikeTypeContinuation(self.peek(3))) return parseTypedLiteralOrType(self);
        }
    }

    return parseArrayLiteral(self, token);
}

/// `[4]u8 { 1, 2, 3, 4 }` — an explicitly typed array literal. Without a
/// following `{` this is just the array type node.
fn parseTypedLiteralOrType(self: *Parser) ParseError!*Node {
    const type_node = try types.parseType(self);
    const tok = self.peek(0) orelse return type_node;
    if (tok.type != .delimiter or !std.mem.eql(u8, tok.value, "{")) return type_node;
    _ = self.advance();
    var elements: std.ArrayList(*Node) = .empty;
    while (!self.isAtEnd() and !self.checkDelim("}")) {
        try elements.append(self.arena, try parseExpression(self));
        if (self.checkDelim(",")) {
            _ = self.advance();
        } else break;
    }
    _ = try self.consume(.delimiter, "Expected '}' after typed array literal", "}");
    return self.create(.{ .array_literal = .{
        .elements = try elements.toOwnedSlice(self.arena),
        .type_annotation = type_node,
        .loc = type_node.loc(),
    } });
}

fn isArrayLengthToken(tok: ctx.Token) bool {
    return tok.type == .number or tok.type == .hex or tok.type == .binary or tok.type == .octal;
}

fn looksLikeTypeContinuation(tok: ?ctx.Token) bool {
    const t = tok orelse return false;
    if (t.type == .delimiter and (std.mem.eql(u8, t.value, "[") or std.mem.eql(u8, t.value, "?"))) return true;
    if (t.type == .bin_op and std.mem.eql(u8, t.value, "*")) return true;
    if (t.type == .identifier) return true;
    return t.type == .keyword and (std.mem.eql(u8, t.value, "error") or std.mem.eql(u8, t.value, "null"));
}

fn parseArrayLiteral(self: *Parser, token: ctx.Token) ParseError!*Node {
    _ = self.advance();
    var elements: std.ArrayList(*Node) = .empty;
    if (!self.checkDelim("]")) {
        while (true) {
            try elements.append(self.arena, try parseExpression(self));
            if (self.checkDelim(",")) {
                _ = self.advance();
                if (self.checkDelim("]")) break; // trailing comma
                continue;
            }
            break;
        }
    }
    _ = try self.consume(.delimiter, "Expected ']'", "]");
    return self.create(.{ .array_literal = .{
        .elements = try elements.toOwnedSlice(self.arena),
        .loc = self.locOf(token),
    } });
}

fn parseLiteral(self: *Parser) ParseError!*Node {
    const token = self.advance() orelse return error.ParseFailed;
    const kind: ast.LiteralKind = switch (token.type) {
        .boolean => .boolean,
        .string => .string,
        .hex => .hex,
        .binary => .binary,
        .octal => .octal,
        .number => .number,
        else => return self.failTok(token, "Invalid literal '{s}'", .{token.value}),
    };
    return self.create(.{ .literal = .{
        .literal_type = kind,
        .value = try self.dupe(token.value),
        .loc = self.locOf(token),
    } });
}
