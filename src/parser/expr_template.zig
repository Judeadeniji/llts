const std = @import("std");
const ctx = @import("ctx.zig");
const ast = @import("../ast/root.zig");
const expr = @import("expr.zig");

const Parser = ctx.Parser;
const ParseError = ctx.ParseError;
const Node = ast.Node;

fn isOctal(c: u8) bool {
    return c >= '0' and c <= '7';
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Cook template-body escapes (same set as `"…"` plus `\$` → `$`).
pub fn cookTemplateText(self: *Parser, raw: []const u8) ParseError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            const esc = raw[i + 1];
            switch (esc) {
                'a' => {
                    try buf.append(self.arena, 0x07);
                    i += 2;
                },
                'b' => {
                    try buf.append(self.arena, 0x08);
                    i += 2;
                },
                'e' => {
                    try buf.append(self.arena, 0x1B);
                    i += 2;
                },
                'f' => {
                    try buf.append(self.arena, 0x0C);
                    i += 2;
                },
                'n' => {
                    try buf.append(self.arena, '\n');
                    i += 2;
                },
                'r' => {
                    try buf.append(self.arena, '\r');
                    i += 2;
                },
                't' => {
                    try buf.append(self.arena, '\t');
                    i += 2;
                },
                'v' => {
                    try buf.append(self.arena, 0x0B);
                    i += 2;
                },
                '\\' => {
                    try buf.append(self.arena, '\\');
                    i += 2;
                },
                '"' => {
                    try buf.append(self.arena, '"');
                    i += 2;
                },
                '\'' => {
                    try buf.append(self.arena, '\'');
                    i += 2;
                },
                '$' => {
                    try buf.append(self.arena, '$');
                    i += 2;
                },
                'x' => {
                    if (i + 3 < raw.len) {
                        const h0 = hexVal(raw[i + 2]);
                        const h1 = hexVal(raw[i + 3]);
                        if (h0 != null and h1 != null) {
                            try buf.append(self.arena, (@as(u8, h0.?) << 4) | h1.?);
                            i += 4;
                            continue;
                        }
                    }
                    try buf.append(self.arena, '\\');
                    try buf.append(self.arena, esc);
                    i += 2;
                },
                'u' => {
                    if (i + 5 < raw.len) {
                        var cp: u32 = 0;
                        var valid = true;
                        var j: usize = 0;
                        while (j < 4) : (j += 1) {
                            if (hexVal(raw[i + 2 + j])) |h| {
                                cp = (cp << 4) | h;
                            } else {
                                valid = false;
                                break;
                            }
                        }
                        if (valid and !(cp >= 0xD800 and cp <= 0xDFFF)) {
                            var utf8_buf: [4]u8 = undefined;
                            if (std.unicode.utf8Encode(@intCast(cp), &utf8_buf)) |len| {
                                try buf.appendSlice(self.arena, utf8_buf[0..len]);
                                i += 6;
                                continue;
                            } else |_| {}
                        }
                    }
                    try buf.append(self.arena, '\\');
                    try buf.append(self.arena, esc);
                    i += 2;
                },
                'U' => {
                    if (i + 9 < raw.len) {
                        var cp: u32 = 0;
                        var valid = true;
                        var j: usize = 0;
                        while (j < 8) : (j += 1) {
                            if (hexVal(raw[i + 2 + j])) |h| {
                                cp = (cp << 4) | h;
                            } else {
                                valid = false;
                                break;
                            }
                        }
                        if (valid and cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xDFFF)) {
                            var utf8_buf: [4]u8 = undefined;
                            if (std.unicode.utf8Encode(@intCast(cp), &utf8_buf)) |len| {
                                try buf.appendSlice(self.arena, utf8_buf[0..len]);
                                i += 10;
                                continue;
                            } else |_| {}
                        }
                    }
                    try buf.append(self.arena, '\\');
                    try buf.append(self.arena, esc);
                    i += 2;
                },
                '0'...'7' => {
                    if (esc == '0' and (i + 3 >= raw.len or !isOctal(raw[i + 2]) or !isOctal(raw[i + 3]))) {
                        try buf.append(self.arena, 0);
                        i += 2;
                        continue;
                    }
                    if (i + 3 < raw.len and isOctal(raw[i + 2]) and isOctal(raw[i + 3])) {
                        const d0: u32 = esc - '0';
                        const d1: u32 = raw[i + 2] - '0';
                        const d2: u32 = raw[i + 3] - '0';
                        const val: u32 = (d0 * 64) + (d1 * 8) + d2;
                        if (val <= 255) {
                            try buf.append(self.arena, @intCast(val));
                            i += 4;
                            continue;
                        }
                    }
                    try buf.append(self.arena, '\\');
                    try buf.append(self.arena, esc);
                    i += 2;
                },
                else => {
                    try buf.append(self.arena, '\\');
                    try buf.append(self.arena, esc);
                    i += 2;
                },
            }
            continue;
        }
        try buf.append(self.arena, raw[i]);
        i += 1;
    }
    return buf.toOwnedSlice(self.arena) catch return error.OutOfMemory;
}

fn stringLiteralNode(self: *Parser, value: []const u8, loc: ast.Location) ParseError!*Node {
    const owned = try self.dupe(value);
    return self.create(.{ .literal = .{
        .literal_type = .string,
        .value = owned,
        .loc = loc,
    } });
}

/// Parse a fenced template token and desugar to a left-folded `@concat(0, …, …)` chain.
pub fn parseTemplate(self: *Parser, token: ctx.Token) ParseError!*Node {
    _ = self.advance(); // consume .template
    const parts = token.template_parts orelse {
        return self.failTok(token, "internal: template token missing parts", .{});
    };

    var pieces: std.ArrayList(*Node) = .empty;
    const base_loc = self.locOf(token);
    var has_hole = false;

    for (parts) |part| {
        const part_loc = ast.Location{
            .line = part.line,
            .column = part.column,
            .path = self.path,
        };
        if (part.is_hole) {
            if (part.value.len == 0) {
                return self.failTokRaw(.{ .type = .template, .value = "", .line = part.line, .column = part.column },
                    \\empty `${}` interpolation
                    \\
                    \\help: put a single expression inside the braces:
                    \\
                    \\    ```
                    \\    hello ${name}
                    \\    ```;
                    \\
                    \\note: declarations (`$x = …`) are not allowed here; declare outside the template
                );
            }
            has_hole = true;
            const hole_node = try parseHoleExpression(self, part.value, part_loc);
            try pieces.append(self.arena, hole_node);
        } else {
            if (part.value.len == 0) continue;
            const cooked = try cookTemplateText(self, part.value);
            if (cooked.len == 0) continue;
            try pieces.append(self.arena, try stringLiteralNode(self, cooked, part_loc));
        }
    }

    if (pieces.items.len == 0) {
        return stringLiteralNode(self, "", base_loc);
    }
    // Pure text → string literal(s). Any `${…}` → `@concat(0, "", …)` so a lone
    // hole still yields a string (`${n}` → `@concat(0, "", n)`).
    if (pieces.items.len == 1 and !has_hole) {
        return pieces.items[0];
    }

    var acc = if (has_hole)
        try stringLiteralNode(self, "", base_loc)
    else
        pieces.items[0];
    const start: usize = if (has_hole) 0 else 1;
    for (pieces.items[start..]) |right| {
        acc = try concatCallNode(self, acc, right, base_loc);
    }
    return acc;
}

/// `@concat(0, left, right)` — `0` selects the current frame-backed concat
/// path until allocation moves to the standard library.
fn concatCallNode(self: *Parser, left: *Node, right: *Node, loc: ast.Location) ParseError!*Node {
    const callee = try self.create(.{ .primary = .{
        .name = try self.dupe("@concat"),
        .kind = .identifier,
        .loc = loc,
    } });
    const zero = try self.create(.{ .literal = .{
        .value = try self.dupe("0"),
        .literal_type = .number,
        .loc = loc,
    } });
    const args = try self.arena.alloc(*Node, 3);
    args[0] = zero;
    args[1] = left;
    args[2] = right;
    return self.create(.{ .call = .{
        .callee = callee,
        .args = args,
        .loc = loc,
    } });
}

/// Parse a single-expression `${…}` hole. Simple idents / registers / literals
/// skip a full re-lex; richer holes still scan, then free the scratch tokens.
pub fn parseHoleExpression(self: *Parser, src: []const u8, loc: ast.Location) ParseError!*Node {
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    if (trimmed.len == 0) {
        return self.failTokRaw(.{ .type = .template, .value = "", .line = loc.line, .column = loc.column },
            \\empty `${}` interpolation
            \\
            \\help: put a single expression inside the braces:
            \\
            \\    ```
            \\    hello ${name}
            \\    ```;
            \\
            \\note: declarations (`$x = …`) are not allowed here; declare outside the template
        );
    }
    if (try parseSimpleHole(self, trimmed, loc)) |node| return node;

    const scanner = @import("../scanner/root.zig");
    // Scratch tokens on the diagnostic allocator so we can free them after parse
    // instead of parking a token ArrayList in the document arena.
    var scan_result = scanner.scan(self.diag_allocator, trimmed, self.path) catch {
        return self.failTokRaw(.{ .type = .template, .value = "", .line = loc.line, .column = loc.column },
            \\could not scan `${…}` interpolation
            \\
            \\help: a hole must be a single expression (call, identifier, literal, @if, …)
        );
    };
    defer scanner.deinitScanResult(&scan_result);

    // Offset hole token positions to the real source location.
    for (scan_result.tokens.items) |*t| {
        const rel_line = t.line;
        t.line = loc.line + rel_line - 1;
        if (rel_line == 1) {
            t.column = loc.column + t.column - 1;
        }
    }

    var hole_parser: Parser = .{
        .tokens = scan_result.tokens.items,
        .current = 0,
        .path = self.path,
        .source = self.source,
        .arena = self.arena,
        .diag_allocator = self.diag_allocator,
        .diagnostics = self.diagnostics,
        .in_type_fn = self.in_type_fn,
    };

    if (hole_parser.isAtEnd()) {
        return self.failTokRaw(.{ .type = .template, .value = "", .line = loc.line, .column = loc.column },
            \\empty `${}` interpolation
            \\
            \\help: put a single expression inside the braces:
            \\
            \\    ```
            \\    hello ${name}
            \\    ```;
            \\
            \\note: declarations (`$x = …`) are not allowed here; declare outside the template
        );
    }

    const node = try expr.parseExpression(&hole_parser);

    // A hole is a single expression — no statements, no `$` declarations, no `;`.
    if (!hole_parser.isAtEnd()) {
        const bad = hole_parser.peek(0).?;
        return hole_parser.failTokRaw(bad,
            \\unexpected token in `${…}` interpolation
            \\
            \\help: a hole holds exactly one expression, for example:
            \\
            \\    $name = "world";
            \\    $s = ```
            \\    hello ${name}
            \\    ```;
            \\
            \\note: no `;` inside ${} — declare `$` variables outside the template
            \\note: no multi-statement holes
            \\note: `"` / `'` strings and nested `{…}` inside a call are fine
        );
    }

    if (node.* == .assignment) {
        return self.failTokRaw(.{ .type = .template, .value = "", .line = node.loc().line, .column = node.loc().column },
            \\assignment is not allowed in `${…}`
            \\
            \\help: assign before the template, then interpolate the variable:
            \\
            \\    $name = "world";
            \\    $s = ```
            \\    hello ${name}
            \\    ```;
        );
    }

    if (node.* == .declaration) {
        return self.failTokRaw(.{ .type = .template, .value = "", .line = node.loc().line, .column = node.loc().column },
            \\variable declaration is not allowed in `${…}`
            \\
            \\help: declare outside the template, then interpolate:
            \\
            \\    $name = "world";
            \\    $s = ```
            \\    hello ${name}
            \\    ```;
        );
    }

    return node;
}

/// `name` / `42` / `true` without a nested scan. Returns null when the hole
/// needs the full expression parser (calls, operators, `@…`, `$…`, …).
fn parseSimpleHole(self: *Parser, src: []const u8, loc: ast.Location) ParseError!?*Node {
    if (src.len == 0) return null;

    if (std.mem.eql(u8, src, "true") or std.mem.eql(u8, src, "false")) {
        return self.create(.{ .literal = .{
            .literal_type = .boolean,
            .value = try self.dupe(src),
            .loc = loc,
        } });
    }
    if (std.mem.eql(u8, src, "null")) {
        return self.create(.{ .literal = .{
            .literal_type = .null,
            .value = try self.dupe("null"),
            .loc = loc,
        } });
    }

    var all_ident = std.ascii.isAlphabetic(src[0]) or src[0] == '_';
    if (all_ident) {
        for (src[1..]) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') {
                all_ident = false;
                break;
            }
        }
        if (all_ident) {
            return self.create(.{ .primary = .{
                .kind = .identifier,
                .name = try self.dupe(src),
                .loc = loc,
            } });
        }
    }

    var all_digits = true;
    for (src) |c| {
        if (!std.ascii.isDigit(c)) {
            all_digits = false;
            break;
        }
    }
    if (all_digits) {
        return self.create(.{ .literal = .{
            .literal_type = .number,
            .value = try self.dupe(src),
            .loc = loc,
        } });
    }

    return null;
}
