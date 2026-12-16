const std = @import("std");
const helpers = @import("helpers.zig");
const compiler = @import("llts").compiler;

test "compiler: reachability marks only called functions reachable" {
    const allocator = std.testing.allocator;
    const src =
        \\@func used(): int { return 10; }
        \\@func unused(): int { return 20; }
        \\pub @func main() {
        \\    print(used());
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    const reach = analyzed.state.reachability orelse return error.MissingReachability;
    try std.testing.expect(reach.isFunctionReachable("main"));
    try std.testing.expect(reach.isFunctionReachable("used"));
    try std.testing.expect(!reach.isFunctionReachable("unused"));
}

test "compiler: binding facts track read, assigned, and reassigned" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $x = 10;
        \\    x = 20;
        \\    $y = 30;
        \\    print(x);
        \\    _ = y;
        \\}
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    try std.testing.expect(analyzed.state.binding_facts.count() > 0);
}

test "compiler: strict reachability drops instances used only by dead code" {
    const allocator = std.testing.allocator;
    const src =
        \\@func id(T: type, x: T): T { return x; }
        \\@func used(): i32 { return id(i32, 1); }
        \\@func unused(): i64 { return id(i64, 2); }
        \\pub @func main() { print(used()); }
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    const reach = analyzed.state.reachability orelse return error.MissingReachability;
    try std.testing.expect(!reach.isFunctionReachable("unused"));

    var reachable_instances: usize = 0;
    var iit = analyzed.state.instance_fns.keyIterator();
    while (iit.next()) |name| {
        if (reach.isFunctionReachable(name.*)) reachable_instances += 1;
    }
    try std.testing.expectEqual(1, reachable_instances);
}

test "compiler: TargetArch and TargetOs enums registered" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() { 1; }
    ;
    var analyzed = try helpers.analyzeSource(allocator, src, null, true);
    defer analyzed.deinit();

    const arch_def = analyzed.state.enums.get("TargetArch") orelse return error.MissingTargetArchEnum;
    try std.testing.expectEqual(compiler.state_mod.target_arch_variants.len, arch_def.variants.count());
    try std.testing.expectEqual(@as(i32, 0), arch_def.variants.get("X86_64").?);
    try std.testing.expectEqual(@as(i32, 1), arch_def.variants.get("Aarch64").?);

    const os_def = analyzed.state.enums.get("TargetOs") orelse return error.MissingTargetOsEnum;
    try std.testing.expectEqual(compiler.state_mod.target_os_variants.len, os_def.variants.count());
    try std.testing.expectEqual(@as(i32, 0), os_def.variants.get("Linux").?);
    try std.testing.expectEqual(@as(i32, 1), os_def.variants.get("Macos").?);
}

test "compiler: target triple parsing" {
    const allocator = std.testing.allocator;
    var state = try compiler.state_mod.create(allocator);
    defer compiler.state_mod.deinit(&state);

    try state.setTargetTriple("x86_64-windows-gnu");
    try std.testing.expectEqualStrings("X86_64", state.target_arch);
    try std.testing.expectEqualStrings("Windows", state.target_os);
    try std.testing.expectEqual(@as(i32, 0), state.targetArchTag());
    try std.testing.expectEqual(@as(i32, 2), state.targetOsTag());

    try state.setTargetTriple("aarch64-linux-gnu");
    try std.testing.expectEqualStrings("Aarch64", state.target_arch);
    try std.testing.expectEqualStrings("Linux", state.target_os);
    try std.testing.expectEqual(@as(i32, 1), state.targetArchTag());
    try std.testing.expectEqual(@as(i32, 0), state.targetOsTag());

    try state.setTargetTriple("riscv64-macos");
    try std.testing.expectEqualStrings("Riscv64", state.target_arch);
    try std.testing.expectEqualStrings("Macos", state.target_os);
}

const target_asm_src =
    \\pub @func main() {
    \\    @if (@targetArch() == TargetArch.X86_64) {
    \\        @asm(```
    \\            movq $60, %%rax
    \\            movq $42, %%rdi
    \\            syscall
    \\        ```);
    \\    } @else @if (@targetArch() == TargetArch.Aarch64) {
    \\        @asm(```
    \\            mov x8, #93
    \\            mov x0, #42
    \\            svc #0
    \\        ```);
    \\    } @else {
    \\        @fail("unsupported architecture");
    \\    }
    \\}
;

test "compiler: @targetArch @if emits only x86_64 asm for x86_64 target" {
    const allocator = std.testing.allocator;
    const emitted = try helpers.emitZigStringWithTarget(allocator, target_asm_src, true, "x86_64-linux");
    defer allocator.free(emitted);

    try std.testing.expect(std.mem.indexOf(u8, emitted, "movq $60") != null);
    try std.testing.expect(std.mem.indexOf(u8, emitted, "svc #0") == null);
}

test "compiler: @targetArch @if emits only aarch64 asm for aarch64 target" {
    const allocator = std.testing.allocator;
    const emitted = try helpers.emitZigStringWithTarget(allocator, target_asm_src, true, "aarch64-linux-gnu");
    defer allocator.free(emitted);

    try std.testing.expect(std.mem.indexOf(u8, emitted, "svc #0") != null);
    try std.testing.expect(std.mem.indexOf(u8, emitted, "movq $60") == null);
}

test "compiler: @targetArch @else @fail fires for unsupported target" {
    const allocator = std.testing.allocator;
    var analyzed = helpers.analyzeSourceWithTarget(allocator, target_asm_src, null, true, "riscv64-linux") catch return;
    analyzed.deinit();
    return error.ExpectedCompileFailure;
}
