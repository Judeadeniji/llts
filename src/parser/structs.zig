const std = @import("std");
const ctx = @import("ctx.zig");
const ast = @import("../ast/root.zig");
const decl = @import("decl.zig");
const expr = @import("expr.zig");
const types = @import("types.zig");

const Parser = ctx.Parser;
const ParseError = ctx.ParseError;
const Node = ast.Node;

pub fn parseCompilerStruct(self: *Parser) ParseError!*Node {
    return parseCompilerStructWithExtern(self, false, null);
}

/// Parses `@struct Name { ... }` or `@extern "<abi>" @struct Name { ... }`.
/// When `is_extern` is true, the struct represents an extern ABI aggregate
/// layout.
pub fn parseCompilerStructWithExtern(
    self: *Parser,
    is_extern: bool,
    abi: ?[]const u8,
) ParseError!*Node {
    const struct_token = self.previous() orelse return error.ParseFailed;
    const name = try self.consume(.identifier, "Expected struct name", null);
    // `@struct Name(T: type)` — generic struct template.
    var params: []ast.Param = &.{};
    if (self.checkDelim("(")) {
        _ = self.advance();
        params = (try decl.parseParamsList(self)).elements;
        // Extern ABI structs have fixed memory layouts and cannot be generic templates.
        if (is_extern and params.len > 0) {
            return self.failTokRaw(struct_token, "extern struct declarations cannot be generic");
        }
    }
    _ = try self.consume(.delimiter, "Expected '{' before struct body", "{");

    var fields: std.ArrayList(ast.StructField) = .empty;
    var methods: std.ArrayList(*Node) = .empty;

    while (!self.isAtEnd() and !self.checkDelim("}")) {
        var is_public = false;
        var is_static = false;

        // Optional `pub` (not a field named `pub:`).
        if (self.check(.keyword)) {
            if (self.peek(0)) |t| {
                if (std.mem.eql(u8, t.value, "pub")) {
                    const next_is_colon = if (self.peek(1)) |n| n.type == .delimiter and std.mem.eql(u8, n.value, ":") else false;
                    if (!next_is_colon) {
                        _ = self.advance();
                        is_public = true;
                    }
                }
            }
        }

        // Optional `static` — only valid before `@func`. Static methods are
        // always public (`static @func`; a leading `pub` is redundant).
        if (self.check(.keyword)) {
            if (self.peek(0)) |t| {
                if (std.mem.eql(u8, t.value, "static")) {
                    _ = self.advance();
                    is_static = true;
                }
            }
        }

        // Method: `[pub] [static] @func …`
        if (self.check(.compiler_keyword)) {
            if (self.peek(0)) |t| {
                if (std.mem.eql(u8, t.value, "func")) {
                    _ = self.advance();
                    const func = try decl.parseCompilerFunc(self);
                    if (func.* == .function_decl) {
                        func.function_decl.is_static = is_static;
                        // `static` implies cross-module visibility.
                        func.function_decl.is_public = is_public or is_static;
                    }
                    try methods.append(self.arena, func);
                    continue;
                }
            }
        }

        if (is_static) {
            const tok = self.peek(0) orelse struct_token;
            return self.failTokRaw(tok, "'static' is only valid before @func in a struct body");
        }

        var is_readonly = false;
        if (self.check(.identifier)) {
            if (self.peek(0)) |t| {
                if (std.mem.eql(u8, t.value, "readonly")) {
                    const next_is_colon = if (self.peek(1)) |n| n.type == .delimiter and std.mem.eql(u8, n.value, ":") else false;
                    if (!next_is_colon) {
                        _ = self.advance();
                        is_readonly = true;
                    }
                }
            }
        }

        const field_name = if (self.check(.keyword) and self.peek(0) != null and std.mem.eql(u8, self.peek(0).?.value, "pub"))
            self.advance().?
        else
            try self.consume(.identifier, "Expected field name in struct declaration", null);
        _ = try self.consume(.delimiter, "Expected ':' after field name", ":");
        const field_type = try types.parseType(self);
        var default_expr: ?*Node = null;
        if (self.check(.assign_op)) {
            if (self.peek(0)) |t| {
                if (std.mem.eql(u8, t.value, "=")) {
                    _ = self.advance();
                    default_expr = try expr.parseExpression(self);
                }
            }
        }
        _ = try self.consume(.delimiter, "Expected ';' after field declaration", ";");
        try fields.append(self.arena, .{
            .name = try self.dupe(field_name.value),
            .type_annotation = field_type,
            .is_public = is_public,
            .is_readonly = is_readonly,
            .default = default_expr,
        });
    }

    _ = try self.consume(.delimiter, "Expected '}' after struct body", "}");

    return self.create(.{ .struct_decl = .{
        .name = try self.dupe(name.value),
        .fields = try fields.toOwnedSlice(self.arena),
        .methods = try methods.toOwnedSlice(self.arena),
        .params = params,
        .is_extern = is_extern,
        .abi = if (abi) |a| try self.dupe(a) else null,
        .loc = self.locOf(struct_token),
    } });
}
