const std = @import("std");

/// Install stdlib + runtime next to the tools so `bin/llts` → `../lib/llts`.
/// Repo layout matches the installed layout exactly: `std/` is copied as-is
/// (each library is a package dir with its own `llts.mod`), no flattening,
/// no special `std.lls` barrel.
fn installLibraryRoot(b: *std.Build) void {
    b.installDirectory(.{
        .source_dir = b.path("std"),
        .install_dir = .prefix,
        .install_subdir = "lib/llts",
        // Tests ship in the repository, not in an installed toolchain.
        .exclude_extensions = &.{"_test.lls"},
    });
    b.installDirectory(.{
        .source_dir = b.path("src/runtime"),
        .install_dir = .prefix,
        .install_subdir = "lib/llts/runtime",
    });
}

/// In-process tests use a zig-cache test binary (not `bin/llts`), so point
/// them at this build's installed library root via the env override — never
/// bake that absolute path into the shipped `llts` binary.
fn setTestLibHome(b: *std.Build, run: *std.Build.Step.Run) void {
    // Zig 0.17 no longer exposes the install prefix at configure time, so the
    // tests use the default `zig-out` prefix (their cwd is the repo root).
    run.setEnvironmentVariable("LLTS_HOME", "zig-out/lib/llts");
    // Tests that run `llts` from another directory (e.g. /tmp) would otherwise
    // resolve `zig` through the zvm shim, which has no `.zig-version` there and
    // falls back to an older toolchain. Pin the test runs to this build's Zig.
    run.setEnvironmentVariable("LLTS_ZIG_BIN", b.graph.zig_exe);
}

/// Builds each tool a second time in ReleaseSafe and registers the `release`
/// step that installs them over zig-out/. Modules are separate instances from
/// the Debug ones because optimize mode is baked into a module at creation time.
/// Returns the install step so test runners can reuse the fast binaries.
fn addReleaseTools(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step {
    const opt: std.builtin.OptimizeMode = .ReleaseSafe;
    const release = b.step("release", "Build llts and llts-lsp in ReleaseSafe and install");

    const zli = b.dependency("zli", .{ .target = target, .optimize = opt });

    const llts_mod = b.addModule("llts-rel", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = opt,
    });
    llts_mod.link_libc = true;

    const tools = [_]struct { name: []const u8, root: []const u8 }{
        .{ .name = "llts", .root = "src/main.zig" },
        .{ .name = "llts-lsp", .root = "src/lsp/server.zig" },
    };

    for (tools) |t| {
        const exe = b.addExecutable(.{
            .name = t.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(t.root),
                .target = target,
                .optimize = opt,
                .imports = &.{
                    .{ .name = "llts", .module = llts_mod },
                    .{ .name = "zli", .module = zli.module("zli") },
                },
            }),
        });
        exe.root_module.link_libc = true;
        const install = b.addInstallArtifact(exe, .{});
        release.dependOn(&install.step);
    }
    return release;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zli = b.dependency("zli", .{
        .target = target,
        .optimize = optimize,
    });
    const zli_mod = zli.module("zli");

    const runtime_mod = b.addModule("runtime", .{
        .root_source_file = b.path("src/runtime/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    runtime_mod.link_libc = true;

    const llts_mod = b.addModule("llts", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    llts_mod.link_libc = true;

    const support_mod = b.createModule(.{
        .root_source_file = b.path("tests/support.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "llts", .module = llts_mod },
        },
    });
    support_mod.link_libc = true;
    installLibraryRoot(b);

    const exe = b.addExecutable(.{
        .name = "llts",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "llts", .module = llts_mod },
                .{ .name = "zli", .module = zli_mod },
            },
        }),
    });
    exe.root_module.link_libc = true;

    b.installArtifact(exe);

    const lsp_exe = b.addExecutable(.{
        .name = "llts-lsp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lsp/server.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "llts", .module = llts_mod },
            },
        }),
    });
    lsp_exe.root_module.link_libc = true;
    b.installArtifact(lsp_exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run llts");
    run_step.dependOn(&run_cmd.step);

    // `zig build release` — same tools built in ReleaseSafe and installed
    // over zig-out/.
    _ = addReleaseTools(b, target);

    // const mod_tests = b.addTest(.{
    //     .root_module = llts_mod,
    // });
    // const run_mod_tests = b.addRunArtifact(mod_tests);

    const integration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "support", .module = support_mod },
            },
        }),
    });
    const run_integration = b.addRunArtifact(integration_tests);
    run_integration.step.dependOn(b.getInstallStep());
    run_integration.setCwd(b.path("."));
    setTestLibHome(b, run_integration);

    const lsp_e2e_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/lsp_e2e.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "support", .module = support_mod },
            },
        }),
    });
    const run_lsp_e2e = b.addRunArtifact(lsp_e2e_tests);
    run_lsp_e2e.step.dependOn(b.getInstallStep());
    run_lsp_e2e.setCwd(b.path("."));
    setTestLibHome(b, run_lsp_e2e);

    const lsp_unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lsp/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "llts", .module = llts_mod },
            },
        }),
    });
    const run_lsp_unit = b.addRunArtifact(lsp_unit_tests);
    run_lsp_unit.step.dependOn(b.getInstallStep());
    run_lsp_unit.setCwd(b.path("."));
    setTestLibHome(b, run_lsp_unit);

    const runtime_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runtime/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "runtime", .module = runtime_mod },
            },
        }),
    });
    runtime_tests.root_module.link_libc = true;
    const run_runtime_tests = b.addRunArtifact(runtime_tests);

    const runtime_test_step = b.step("runtime-test", "Run native runtime unit tests");
    runtime_test_step.dependOn(&run_runtime_tests.step);

    const native_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/native.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "llts", .module = llts_mod },
                .{ .name = "support", .module = support_mod },
            },
        }),
    });
    native_tests.root_module.link_libc = true;
    const run_native_tests = b.addRunArtifact(native_tests);
    run_native_tests.step.dependOn(b.getInstallStep());
    run_native_tests.setCwd(b.path("."));
    setTestLibHome(b, run_native_tests);

    const native_test_step = b.step("native-test", "Run native backend suite");
    native_test_step.dependOn(&run_native_tests.step);

    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose names contain this substring");
    const suite_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/suite/runner.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "llts", .module = llts_mod },
                .{ .name = "support", .module = support_mod },
            },
        }),
        .filters = if (test_filter) |f| b.dupeStrings(&.{f}) else &.{},
    });
    suite_tests.root_module.link_libc = true;
    const run_suite_tests = b.addRunArtifact(suite_tests);
    run_suite_tests.step.dependOn(b.getInstallStep());
    run_suite_tests.setCwd(b.path("."));
    setTestLibHome(b, run_suite_tests);

    const suite_test_step = b.step("suite-test", "Run compiler pipeline suite (scanner, parser, compiler, typecheck, pipeline)");
    suite_test_step.dependOn(&run_suite_tests.step);

    // `zig build lang-test` — the language-level suite, written in LLTS and run
    // through `llts test` (one native compile for the whole suite).
    const lang_test_cmd = b.addSystemCommand(&.{ "zig-out/bin/llts", "test", "std/test", "tests/lang" });
    lang_test_cmd.step.dependOn(b.getInstallStep());
    lang_test_cmd.setEnvironmentVariable("LLTS_ZIG_BIN", b.graph.zig_exe);
    const lang_test_step = b.step("lang-test", "Run the language-level LLTS suite (including std/test self-tests)");
    lang_test_step.dependOn(&lang_test_cmd.step);

    const test_step = b.step("test", "Run unit tests");
    // test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_integration.step);
    test_step.dependOn(&run_lsp_e2e.step);
    test_step.dependOn(&run_lsp_unit.step);
    test_step.dependOn(&run_runtime_tests.step);
    test_step.dependOn(&run_native_tests.step);
    test_step.dependOn(&run_suite_tests.step);
    test_step.dependOn(&lang_test_cmd.step);
}
