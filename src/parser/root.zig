const std = @import("std");
const ctx = @import("ctx.zig");
const ast = @import("../ast/root.zig");
const stmt = @import("stmt.zig");

pub const Document = ast.Document;
pub const ParseError = ctx.ParseError;
pub const Parser = ctx.Parser;

const decl = @import("decl.zig");
const expr = @import("expr.zig");
const control = @import("control.zig");
const types = @import("types.zig");
const structs = @import("structs.zig");
const enums = @import("enums.zig");

pub fn parse(
    allocator: std.mem.Allocator,
    tokens: []const ctx.Token,
    path: []const u8,
    source: []const u8,
    diagnostics_array: ?*std.ArrayList(ast.Diagnostic),
) ParseError!Document {
    var doc: Document = .{
        .path = path,
        .source = source,
        .statements = &.{},
        .arena = std.heap.ArenaAllocator.init(allocator),
    };
    errdefer doc.deinit();

    var p: Parser = .{
        .tokens = tokens,
        .path = path,
        .source = source,
        .arena = doc.arena.allocator(),
        .diag_allocator = allocator,
        .diagnostics = diagnostics_array,
    };

    doc.statements = try buildAst(&p);
    if (diagnostics_array) |diags| {
        // Caller owns the list storage; messages live in the document arena.
        doc.diagnostics = diags.items;
    }
    return doc;
}

fn buildAst(self: *Parser) ParseError![]*ast.Node {
    var list: std.ArrayList(*ast.Node) = .empty;
    while (!self.isAtEnd()) {
        const s = stmt.parseStatement(self) catch |err| {
            if (err == error.ParseFailed and self.diagnostics != null) {
                self.synchronize();
                continue;
            }
            return err;
        };
        try list.append(self.arena, s);
    }
    return list.toOwnedSlice(self.arena) catch return error.OutOfMemory;
}

// Re-exports for internal modules / tests
pub const parseStatement = stmt.parseStatement;
pub const parseExpression = expr.parseExpression;
pub const parseType = types.parseType;
pub const parseBlock = control.parseBlock;
pub const parseDeclaration = decl.parseDeclaration;
pub const parseCompilerStruct = structs.parseCompilerStruct;
pub const parseCompilerEnum = enums.parseCompilerEnum;

test "parse simple declaration" {
    const scanner = @import("../scanner/root.zig");
    const src = "$x = 1;\n";
    var scan_result = try scanner.scan(std.testing.allocator, src, "t.lls");
    defer scanner.deinitScanResult(&scan_result);
    var doc = try parse(std.testing.allocator, scan_result.tokens.items, "t.lls", src, null);
    defer doc.deinit();
    try std.testing.expect(doc.statements.len == 1);
    try std.testing.expect(doc.statements[0].* == .declaration);
}

test "parse func if for and reject dollar" {
    const scanner = @import("../scanner/root.zig");
    const src =
        \\pub @func main() {
        \\  @if (true) { return 1; }
        \\  @for (0..3) |i| { }
        \\}
        \\
    ;
    var scan_result = try scanner.scan(std.testing.allocator, src, "t.lls");
    defer scanner.deinitScanResult(&scan_result);
    var doc = try parse(std.testing.allocator, scan_result.tokens.items, "t.lls", src, null);
    defer doc.deinit();
    try std.testing.expect(doc.statements[0].* == .function_decl);

    const bad = "$y;\n";
    var bad_scan = try scanner.scan(std.testing.allocator, bad, "t.lls");
    defer scanner.deinitScanResult(&bad_scan);
    try std.testing.expectError(error.ParseFailed, parse(std.testing.allocator, bad_scan.tokens.items, "t.lls", bad, null));
}

test "parse enum declaration" {
    const scanner = @import("../scanner/root.zig");
    const src = "@enum Color { Red, Green, Blue }\n";
    var scan_result = try scanner.scan(std.testing.allocator, src, "t.lls");
    defer scanner.deinitScanResult(&scan_result);
    var doc = try parse(std.testing.allocator, scan_result.tokens.items, "t.lls", src, null);
    defer doc.deinit();
    try std.testing.expect(doc.statements.len == 1);
    try std.testing.expect(doc.statements[0].* == .enum_decl);
    try std.testing.expectEqual(@as(usize, 3), doc.statements[0].enum_decl.variants.len);
    try std.testing.expectEqualStrings("Red", doc.statements[0].enum_decl.variants[0].name);
    try std.testing.expect(doc.statements[0].enum_decl.variants[0].value == null);
}

test "synchronize resumes at next compiler keyword" {
    const scanner = @import("../scanner/root.zig");
    // Broken first statement, then a valid @func. With a diagnostics sink,
    // recovery must land on "func" (scanner drops the '@') and still parse it.
    const src =
        \\$bad;
        \\@func ok() { return 1; }
        \\
    ;
    var scan_result = try scanner.scan(std.testing.allocator, src, "t.lls");
    defer scanner.deinitScanResult(&scan_result);
    var diags: std.ArrayList(ast.Diagnostic) = .empty;
    defer diags.deinit(std.testing.allocator);
    var doc = try parse(std.testing.allocator, scan_result.tokens.items, "t.lls", src, &diags);
    defer doc.deinit();
    try std.testing.expect(diags.items.len >= 1);
    try std.testing.expect(doc.statements.len == 1);
    try std.testing.expect(doc.statements[0].* == .function_decl);
    try std.testing.expectEqualStrings("ok", doc.statements[0].function_decl.name);
}

test "synchronize leaves closing paren for outer parse" {
    // After a bad token inside `(…)`, sync must not consume the `)` so a
    // surrounding statement/block can still see it.
    var p: Parser = .{
        .tokens = &.{
            .{ .type = .identifier, .value = "x", .line = 1, .column = 1 },
            .{ .type = .delimiter, .value = ")", .line = 1, .column = 2, .delim = .rparen },
            .{ .type = .delimiter, .value = ";", .line = 1, .column = 3, .delim = .semicolon },
            .{ .type = .eof, .value = "", .line = 1, .column = 4 },
        },
        .path = "t.lls",
        .source = "x);",
        .arena = std.testing.allocator,
        .diag_allocator = std.testing.allocator,
    };
    // Pretend we failed on `x` and are synchronizing from there.
    p.synchronize();
    try std.testing.expect(p.checkDelim(")"));
}
