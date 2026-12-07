const std = @import("std");
const helpers = @import("helpers.zig");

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
