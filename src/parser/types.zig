const std = @import("std");
const ctx = @import("ctx.zig");
const ast = @import("../ast/root.zig");
const expr = @import("expr.zig");

const Parser = ctx.Parser;
const ParseError = ctx.ParseError;
const Node = ast.Node;

/// Parse a type: `?T`, `*T`, `[]T`, `[N]T`, `[T, U, …]`, `{ f: T; … }`, `@func(…): R`, nested `[2][3]int`, `Name`, `T & U`, or `T | U`.
/// `?T` is sugar for `T | null`. `?` and `*` bind tighter than `&` / `|`; `&` binds tighter than `|`.
/// `?*T` parses as optional-of-pointer.
pub fn parseType(self: *Parser) ParseError!*Node {
    var left = try parseIntersection(self);
    while (self.checkDelim("|")) {
        _ = self.advance();
        const right = try parseIntersection(self);
        const peek = self.peek(0) orelse self.previous().?;
        left = try self.create(.{ .union_type = .{
            .left = left,
            .right = right,
            .loc = self.locOf(peek),
        } });
    }
    return left;
}

fn parseIntersection(self: *Parser) ParseError!*Node {
    var left = try parseTypeOperand(self);
    while (self.checkDelim("&")) {
        _ = self.advance();
        const right = try parseTypeOperand(self);
        const peek = self.peek(0) orelse self.previous().?;
        left = try self.create(.{ .intersection_type = .{
            .left = left,
            .right = right,
            .loc = self.locOf(peek),
        } });
    }
    return left;
}

fn parseTypeOperand(self: *Parser) ParseError!*Node {
    if (self.checkDelim("?")) {
        const start = self.peek(0).?;
        _ = self.advance();
        const inner = try parseTypeOperand(self);
        const null_node = try self.create(.{ .primary = .{
            .kind = .identifier,
            .name = try self.dupe("null"),
            .loc = self.locOf(start),
        } });
        return self.create(.{ .union_type = .{
            .left = inner,
            .right = null_node,
            .loc = self.locOf(start),
        } });
    }

    if (self.checkDelim("**")) {
        const start = self.peek(0).?;
        _ = self.advance();
        const inner = try parseTypeOperand(self);
        const inner_ptr = try self.create(.{ .pointer_type = .{
            .elem = inner,
            .loc = self.locOf(start),
        } });
        return self.create(.{ .pointer_type = .{
            .elem = inner_ptr,
            .loc = self.locOf(start),
        } });
    }

    if (self.checkDelim("*")) {
        const start = self.peek(0).?;
        _ = self.advance();
        const elem = try parseTypeOperand(self);
        return self.create(.{ .pointer_type = .{
            .elem = elem,
            .loc = self.locOf(start),
        } });
    }

    if (self.checkKeyword("const")) {
        const tok = self.advance().?;
        const inner = try parseTypeOperand(self);
        if (inner.* != .array_type) {
            return self.failTok(tok, "'const' can only qualify slice or array types", .{});
        }
        inner.array_type.is_const = true;
        return inner;
    }

    if (self.checkDelim("[")) {
        const start = self.peek(0).?;
        _ = self.advance();

        // `[]T` or `[]const T`
        if (self.checkDelim("]")) {
            _ = self.advance();
            var has_const = false;
            if (self.checkKeyword("const")) {
                _ = self.advance();
                has_const = true;
            }
            // `|` is the outermost type operator: `[]u8 | E` is a fallible
            // slice, not a slice of `u8 | E`. `&` still binds inside.
            const elem = try parseIntersection(self);
            var is_const = false;
            if (has_const) {
                // `[]const []T` qualifies the element; `[]const u8` is spelled
                // canonically as `const []u8`.
                if (elem.* == .array_type) {
                    elem.array_type.is_const = true;
                } else {
                    is_const = true;
                }
            }
            return self.create(.{ .array_type = .{
                .elem = elem,
                .length_text = null,
                .is_const = is_const,
                .loc = self.locOf(start),
            } });
        }

        // `[N]T` — length token immediately followed by `]`. The length is an
        // integer literal or a name (a generic struct's value parameter).
        if (self.check(.number) or self.check(.hex) or self.check(.octal) or self.check(.binary)) {
            if (self.peek(1)) |n1| {
                if (n1.type == .delimiter and std.mem.eql(u8, n1.value, "]")) {
                    const num_tok = self.advance().?;
                    _ = self.advance(); // `]`
                    return try parseArrayElem(self, start, num_tok.value);
                }
            }
        }
        if (self.check(.identifier)) {
            if (self.peek(1)) |n1| {
                if (n1.type == .delimiter and std.mem.eql(u8, n1.value, "]")) {
                    // `[T]` alone is a one-tuple; `[T]U` sizes an array.
                    const sized = if (self.peek(2)) |after| startsTypeAtom(after) else false;
                    if (sized) {
                        const name_tok = self.advance().?;
                        _ = self.advance(); // `]`
                        return try parseArrayElem(self, start, name_tok.value);
                    }
                }
            }
        }

        // `[T, U, …]` or `[T]` one-tuple
        var elems: std.ArrayList(*Node) = .empty;
        while (true) {
            try elems.append(self.arena, try parseType(self));
            if (self.checkDelim(",")) {
                _ = self.advance();
                if (self.checkDelim("]")) break; // trailing comma
                continue;
            }
            break;
        }
        _ = try self.consume(.delimiter, "Expected ']' in tuple type", "]");
        return self.create(.{ .tuple_type = .{
            .elems = try elems.toOwnedSlice(self.arena),
            .loc = self.locOf(start),
        } });
    }

    return parseTypeAtom(self);
}

fn parseTypeAtom(self: *Parser) ParseError!*Node {
    const peek = self.peek(0) orelse return self.failMsg("Expected type name");

    // `{ field: T; … }` object / shape type (type position only — not an expression block).
    if (peek.type == .delimiter and std.mem.eql(u8, peek.value, "{")) {
        return parseShapeType(self);
    }

    // `@func(T, U): R` / `@task(T, U): R` — types only (no param names).
    // Named `@func foo` is a declaration. `@task` marks an escaping function.
    if (peek.type == .compiler_keyword and
        (std.mem.eql(u8, peek.value, "func") or std.mem.eql(u8, peek.value, "task")))
    {
        if (self.peek(1)) |next| {
            if (next.type == .delimiter and std.mem.eql(u8, next.value, "(")) {
                return parseFuncType(self, std.mem.eql(u8, peek.value, "task"));
            }
        }
        return self.failMsg("Expected '(' after @func/@task in type position");
    }

    // `@typeOf(x)` or any other intrinsic call: typecheck requires it to yield a `type`.
    if (peek.type == .compiler_keyword) {
        if (self.peek(1)) |next| {
            if (next.type == .delimiter and std.mem.eql(u8, next.value, "(")) {
                _ = self.advance();
                const callee = try self.create(.{ .primary = .{
                    .kind = .identifier,
                    .name = try std.fmt.allocPrint(self.arena, "@{s}", .{peek.value}),
                    .loc = self.locOf(peek),
                } });
                return expr.finishCall(self, callee);
            }
        }
    }

    // Literal types: `"a"`, `0`, `0x10`, `true`, `false`
    if (peek.type == .string) {
        const tok = self.advance().?;
        return self.create(.{ .literal = .{
            .literal_type = .string,
            .value = try self.dupe(tok.value),
            .loc = self.locOf(tok),
        } });
    }
    if (peek.type == .number or peek.type == .hex or peek.type == .octal or peek.type == .binary) {
        const tok = self.advance().?;
        const kind: ast.LiteralKind = switch (peek.type) {
            .hex => .hex,
            .octal => .octal,
            .binary => .binary,
            else => .number,
        };
        return self.create(.{ .literal = .{
            .literal_type = kind,
            .value = try self.dupe(tok.value),
            .loc = self.locOf(tok),
        } });
    }
    if (peek.type == .boolean) {
        const tok = self.advance().?;
        return self.create(.{ .literal = .{
            .literal_type = .boolean,
            .value = try self.dupe(tok.value),
            .loc = self.locOf(tok),
        } });
    }
    if (peek.type == .keyword and (std.mem.eql(u8, peek.value, "error") or std.mem.eql(u8, peek.value, "null"))) {
        _ = self.advance();
        return self.create(.{ .primary = .{
            .kind = .identifier,
            .name = try self.dupe(peek.value),
            .loc = self.locOf(peek),
        } });
    }
    const type_name = try self.consume(.identifier, "Expected type name", null);
    var node = try self.create(.{ .primary = .{
        .kind = .identifier,
        .name = try self.dupe(type_name.value),
        .loc = self.locOf(type_name),
    } });
    // `mem.Arena`, `lib.Point`, `ExprKind.Literal`
    while (self.checkDelim(".")) {
        _ = self.advance();
        const prop = try self.consume(.identifier, "Expected type name after '.'", null);
        const prop_node = try self.create(.{ .primary = .{
            .kind = .identifier,
            .name = try self.dupe(prop.value),
            .loc = self.locOf(prop),
        } });
        node = try self.create(.{ .member = .{
            .object = node,
            .property = prop_node,
            .loc = node.loc(),
        } });
    }
    // `Opt(i64)` / `mod.Opt(?i64)`: a type-function call. Its arguments are
    // types (type functions take only `type` params), so composites parse here.
    if (self.checkDelim("(")) {
        const open = self.advance().?;
        var args: std.ArrayList(*Node) = .empty;
        if (!self.checkDelim(")")) {
            while (true) {
                try args.append(self.arena, try parseType(self));
                if (!self.checkDelim(",")) break;
                _ = self.advance();
            }
        }
        _ = try self.consume(.delimiter, "Expected ')' after type arguments", ")");
        return self.create(.{ .call = .{
            .callee = node,
            .args = try args.toOwnedSlice(self.arena),
            .loc = self.locOf(open),
        } });
    }
    return node;
}

/// `const?` element type of `[<length>]` — shared by the literal-length and
/// named-length forms.
fn parseArrayElem(self: *Parser, start: ctx.Token, length_text: []const u8) ParseError!*Node {
    var has_const = false;
    if (self.checkKeyword("const")) {
        _ = self.advance();
        has_const = true;
    }
    const elem = try parseIntersection(self);
    var is_const = false;
    if (has_const) {
        if (elem.* == .array_type) {
            elem.array_type.is_const = true;
        } else {
            is_const = true;
        }
    }
    return self.create(.{ .array_type = .{
        .elem = elem,
        .length_text = try self.dupe(length_text),
        .is_const = is_const,
        .loc = self.locOf(start),
    } });
}

/// Does `tok` begin a type atom? Distinguishes `[T]U` (array sized by `T`)
/// from `[T]` (one-tuple type).
fn startsTypeAtom(tok: ctx.Token) bool {
    return switch (tok.type) {
        .identifier, .string, .number, .boolean => true,
        .compiler_keyword => std.mem.eql(u8, tok.value, "func") or std.mem.eql(u8, tok.value, "task"),
        .delimiter => std.mem.eql(u8, tok.value, "[") or std.mem.eql(u8, tok.value, "*") or
            std.mem.eql(u8, tok.value, "?") or std.mem.eql(u8, tok.value, "{"),
        else => false,
    };
}

/// `{ name: Type; … }` — same field syntax as `@struct`, no methods.
fn parseShapeType(self: *Parser) ParseError!*Node {
    const start = self.advance().?; // `{`
    var fields: std.ArrayList(ast.ShapeField) = .empty;

    while (!self.isAtEnd() and !self.checkDelim("}")) {
        const field_name = try self.consume(.identifier, "Expected field name in shape type", null);
        _ = try self.consume(.delimiter, "Expected ':' after field name", ":");
        const field_type = try parseType(self);
        // The separator is optional: `{ x: i64; y: i64 }` and `{ x: i64 }`.
        if (self.checkDelim(";")) _ = self.advance();
        try fields.append(self.arena, .{
            .name = try self.dupe(field_name.value),
            .type_annotation = field_type,
        });
    }

    _ = try self.consume(.delimiter, "Expected '}' after shape type", "}");
    return self.create(.{ .shape_type = .{
        .fields = try fields.toOwnedSlice(self.arena),
        .loc = self.locOf(start),
    } });
}

/// `@func(T, U, ...V): R` — parameter types only; `...` marks the last param as rest.
/// `@task(...)` is the escaping variant.
fn parseFuncType(self: *Parser, is_escaping: bool) ParseError!*Node {
    const start = self.advance().?; // `@func`
    _ = try self.consume(.delimiter, "Expected '(' after @func", "(");

    var params: std.ArrayList(*Node) = .empty;
    var is_variadic = false;

    if (!self.checkDelim(")")) {
        while (true) {
            if (self.checkDelim("...")) {
                _ = self.advance();
                is_variadic = true;
            }
            const ty = try parseType(self);
            try params.append(self.arena, ty);
            if (is_variadic) {
                _ = try self.consume(.delimiter, "Expected ')' after variadic parameter type", ")");
                break;
            }
            if (self.checkDelim(",")) {
                _ = self.advance();
                continue;
            }
            _ = try self.consume(.delimiter, "Expected ',' or ')' in function type", ")");
            break;
        }
    } else {
        _ = self.advance();
    }

    var return_type: ?*Node = null;
    if (self.checkDelim(":")) {
        _ = self.advance();
        return_type = try parseType(self);
    }

    return self.create(.{ .func_type = .{
        .params = try params.toOwnedSlice(self.arena),
        .return_type = return_type,
        .is_variadic = is_variadic,
        .is_escaping = is_escaping,
        .loc = self.locOf(start),
    } });
}
