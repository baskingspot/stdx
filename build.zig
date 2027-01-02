const std = @import("std");
const Build = std.Build;

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The only exported module. Everything below is developer-only: returning
    // early for a consumer keeps testingx and the docs steps out of its fetch
    // graph.
    const mod = b.addModule("stdx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (b.pkg_hash.len != 0) return;

    // testingx provides the test runner and the bench engine. It is lazy
    // because only the root build uses it; a consumer never fetches it. On the
    // first configure pass it is not fetched yet, `dependencyLazy` returns
    // null, and the build runner fetches it and reruns this script.
    const testingx_dep = b.dependencyLazy("testingx", .{ .target = target }) catch null;
    const test_runner: ?Build.Step.Compile.TestRunner = if (testingx_dep) |dep|
        .{ .path = dep.path("src/runner.zig"), .mode = .simple }
    else
        null;

    // LLVM, so the Debug suite exercises the same vector kernels the release
    // builds get. The self-hosted x86-64 backend cannot assemble them.
    const mod_tests = b.addTest(.{
        .root_module = mod,
        .test_runner = test_runner,
        .use_llvm = true,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    // Only the module suite takes runner flags: a filter that matches none of
    // the examples' tests would fail that binary.
    run_mod_tests.addPassthruArgs();

    const test_step = b.step("test", "Run stdx tests");
    test_step.dependOn(&run_mod_tests.step);

    // The guide's examples (docs/examples) are real programs against the
    // public module, tested with everything else.
    const examples_mod = b.createModule(.{
        .root_source_file = b.path("docs/examples/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "stdx", .module = mod }},
    });
    const example_tests = b.addTest(.{
        .root_module = examples_mod,
        .test_runner = test_runner,
        .use_llvm = true,
    });
    const run_example_tests = b.addRunArtifact(example_tests);
    test_step.dependOn(&run_example_tests.step);

    // Compile-only gate: cross-target checks compile the test binaries only.
    const check_step = b.step("check", "Compile the tests without running (cross-target gate)");
    check_step.dependOn(&mod_tests.step);
    check_step.dependOn(&example_tests.step);

    // Fuzzing needs the built-in runner: testingx's main rejects fuzz mode
    // because the fuzzer speaks a private protocol. `just fuzz` drives this.
    const fuzz_tests = b.addTest(.{ .root_module = mod, .use_llvm = true });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    run_fuzz_tests.has_side_effects = true;
    const fuzz_step = b.step("fuzz", "Fuzz the module (built-in test runner)");
    fuzz_step.dependOn(&run_fuzz_tests.step);

    // `ct.valueBarrier` has to keep a select bitwise. Build the probe for both
    // architectures, then compare the emitted instruction lines of the plain
    // and barriered bodies. Size alone would not tell them apart.
    const checker = b.addExecutable(.{
        .name = "check-barrier",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_barrier.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const barrier_step = b.step("check-barrier", "Check that ct.valueBarrier keeps select bitwise");
    for ([_]struct { []const u8, []const u8 }{
        .{ "aarch64", "aarch64-linux-gnu" },
        .{ "x86_64", "x86_64-linux-gnu" },
    }) |row| {
        const resolved = b.resolveTargetQuery(std.Target.Query.parse(.{
            .arch_os_abi = row[1],
        }) catch unreachable);
        const obj = addAsmProbe(b, resolved);
        const run = b.addRunArtifact(checker);
        run.addArg(row[0]);
        run.addFileArg(obj.getEmittedAsm());
        barrier_step.dependOn(&run.step);
    }
    test_step.dependOn(barrier_step);

    // Assembly for the probe, for reading the lowering by hand.
    addAsmStep(b, target, "asm", "Emit assembly for the ct probe (the current target)");
    const asm_all_step = b.step("asm-all", "Emit assembly for the ct probe on every key target");
    for ([_][]const u8{
        "aarch64-linux-gnu",
        "x86_64-linux-gnu",
        "aarch64-macos-none",
        "wasm32-wasi-musl",
    }) |triple| {
        const resolved = b.resolveTargetQuery(std.Target.Query.parse(.{
            .arch_os_abi = triple,
        }) catch unreachable);
        const obj = addAsmProbe(b, resolved);
        var name_buf: [64]u8 = undefined;
        const name = std.mem.print(&name_buf, "asm/{s}.s", .{triple}) catch unreachable;
        var ll_buf: [64]u8 = undefined;
        const ll_name = std.mem.print(&ll_buf, "asm/{s}.ll", .{triple}) catch unreachable;
        const install_asm = b.addInstallFile(obj.getEmittedAsm(), name);
        const install_ll = b.addInstallFile(obj.getEmittedLlvmIr(), ll_name);
        install_ll.step.dependOn(&install_asm.step);
        asm_all_step.dependOn(&install_ll.step);
    }

    // The ct suite under Valgrind memcheck. `classify` marks the secret bytes
    // undefined, so a branch on one, or a load addressed by one, fails the
    // run. Linux only: there is no Valgrind elsewhere.
    const memcheck_step = b.step(
        "memcheck",
        "Run the ct suite under Valgrind memcheck (Linux only)",
    );
    if (b.graph.host.result.os.tag == .linux) {
        // Valgrind does not decode every instruction a native CPU model emits
        // (the pointer-authentication strip is one), so the lane uses the
        // baseline model. The barrier's own lowering does not depend on it.
        var host_query = b.graph.host.query;
        host_query.cpu_model = .baseline;
        const memcheck_target = b.resolveTargetQuery(host_query);
        // safe, not debug: the lane exists to catch a branch the
        // optimizer introduces, and debug does not optimize.
        const ct_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ct.zig"),
                .target = memcheck_target,
                .optimize = .safe,
                .valgrind = true,
            }),
            .use_llvm = true,
        });
        const run = b.addSystemCommand(&.{
            "valgrind",
            "--error-exitcode=1",
            "--leak-check=full",
            "--errors-for-leak-kinds=definite",
        });
        run.addFileArg(ct_tests.getEmittedBin());
        run.has_side_effects = true;
        memcheck_step.dependOn(&run.step);
    } else {
        const skip = b.addSystemCommand(&.{
            "sh",
            "-c",
            "echo 'memcheck: Linux only' >&2; exit 1",
        });
        memcheck_step.dependOn(&skip.step);
    }

    if (b.lazyImport(@This(), "testingx")) |testingx| {
        const testingx_dependency = testingx_dep orelse unreachable;
        // testingx builds the suite in fast and keeps each imported
        // module's own optimize mode. The exported `mod` follows `-Doptimize`
        // (debug by default), so bench gets its own fast build; sharing
        // `mod` would measure safety-checked code against the suite's
        // fast baselines.
        const bench_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .fast,
        });
        const run_bench = testingx.addBench(b, .{
            .module = testingx_dependency.module("testingx"),
            .root_source_file = b.path("src/bench.zig"),
            .imports = &.{.{ .name = "stdx", .module = bench_mod }},
            .target = target,
        });
        run_bench.addPassthruArgs();

        const bench_step = b.step("bench", "Run stdx benchmarks");
        bench_step.dependOn(&run_bench.step);
    }
}

/// One C-ABI probe object for the barrier check and the assembly steps.
fn addAsmProbe(b: *Build, target: Build.ResolvedTarget) *Build.Step.Compile {
    const stdx_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .fast,
    });
    return b.addObject(.{
        .name = "ct-asm-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/asm_probe.zig"),
            .target = target,
            .optimize = .fast,
            .imports = &.{.{ .name = "stdx", .module = stdx_mod }},
        }),
    });
}

fn addAsmStep(
    b: *Build,
    target: Build.ResolvedTarget,
    step_name: []const u8,
    description: []const u8,
) void {
    const obj = addAsmProbe(b, target);
    const install_asm = b.addInstallFile(obj.getEmittedAsm(), "asm/current.s");
    const install_ll = b.addInstallFile(obj.getEmittedLlvmIr(), "asm/current.ll");
    install_ll.step.dependOn(&install_asm.step);
    b.step(step_name, description).dependOn(&install_ll.step);
}
