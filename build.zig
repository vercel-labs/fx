const std = @import("std");
const test_env = @import("build_test_env.zig");
const std_tls = @import("build_std_tls.zig");

const UpdateChannel = enum { stable, dev };

const WasmSurface = enum {
    none,
    core,
    term,
};

const PgsoArtifact = enum {
    fx,
    file_index,
    ui_activity,
    approval_review,
    unit_tests,
};

const NapiSurface = enum {
    none,
    core,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const pgso_artifact = b.option(
        PgsoArtifact,
        "pgso-artifact",
        "Emit ReleaseSafe LLVM bitcode for one PGO/PGSO artifact",
    );
    const wasm_surface = b.option(
        WasmSurface,
        "wasm-surface",
        "Build a WASI WebAssembly surface for JavaScript hosts (core or term)",
    ) orelse .none;
    const napi_surface = b.option(
        NapiSurface,
        "napi-surface",
        "Build a Node-API addon surface (core)",
    ) orelse .none;
    const libfx_symbols = b.option(
        bool,
        "libfx-symbols",
        "Keep function names in the WebAssembly surfaces and the Node-API addon, for size reports",
    ) orelse false;

    const sanitize_thread = b.option(
        bool,
        "sanitize-thread",
        "Build fx and its tests with ThreadSanitizer",
    ) orelse false;
    // Binary Size's symbol attribution builds with -Dstrip=false
    // (scripts/binary_size_attribution.py).
    const strip = b.option(
        bool,
        "strip",
        "Strip the fx executable's symbols (default: on outside Debug and ThreadSanitizer builds)",
    ) orelse (optimize != .debug and !sanitize_thread);
    // The nightly coverage map's build (src/coverage_runtime.zig).
    const coverage_dir = b.option(
        []const u8,
        "coverage",
        "Record which code each fx process or libfx addon runs, into this folder",
    );

    const git_commit = readGitCommit(b);
    const build_number = readBuildNumber(b);
    const app_version = @import("src/version.zig").version;
    const update_channel = b.option(UpdateChannel, "update-channel", "Build update channel (stable or dev)") orelse .stable;

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "git_commit", git_commit);
    build_options.addOption(u32, "build_number", build_number);
    build_options.addOption([]const u8, "app_version", app_version);
    build_options.addOption([]const u8, "update_channel", @tagName(update_channel));
    build_options.addOption(bool, "include_experiments", update_channel == .dev);
    build_options.addOption(WasmSurface, "wasm_surface", .none);
    // Whether this is a libfx artifact, which leaves out what only the fx
    // binary uses, such as its E2E test controls.
    build_options.addOption(bool, "libfx", false);
    build_options.addOption(bool, "trace_log", true);
    build_options.addOption(bool, "builtin_tools", true);
    // Whether this build runs libfx's ACP kernel (fx-core.wasm and the
    // Node addon). Its switches are then constants, so the branches it
    // never takes are not compiled in. `fx acp` and fx-term.wasm run the
    // full kernel; unit tests set the switches per config
    // (src/core/cli/acp_runner.zig).
    build_options.addOption(bool, "libfx_kernel", false);
    build_options.addOption([]const u8, "google_oauth_client_secret", readGoogleOAuthClientSecret(b));

    const fuzz_target = b.option(
        []const u8,
        "fuzz-target",
        "Run only this fuzz target from " ++ fuzz_registry_path,
    );
    const fuzz_extra_input = b.option(
        []const u8,
        "fuzz-extra-input",
        "Replay this file as one more saved input of the -Dfuzz-target target",
    );
    const fuzz_corpora = withFuzzExtraInput(b, readFuzzCorpora(b), fuzz_target, fuzz_extra_input);
    const fuzz_corpus = addFuzzCorpusModule(b, fuzz_corpora);
    // Encodes the fuzz tests' inline seeds the way they read them.
    const fuzz_seed = b.createModule(.{
        .root_source_file = b.path("src/fuzz_seed.zig"),
        .target = target,
        .optimize = optimize,
    });
    // Cached test-only POSIX file mode bypass probe shared across fx and standalone modules.
    const testing_permissions = b.createModule(.{
        .root_source_file = b.path("src/core/shared/testing_permissions.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "fx",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .stack_check = false,
            .stack_protector = false,
            // A sanitized build keeps its frame pointers and symbols, so race
            // reports show whole stacks and name the code.
            .omit_frame_pointer = !sanitize_thread,
            .unwind_tables = .none,
            .error_tracing = false,
            .strip = strip,
            .sanitize_thread = sanitize_thread,
        }),
    });
    exe.root_module.addImport("build_options", build_options.createModule());
    exe.root_module.addImport("fuzz_corpus", fuzz_corpus);
    exe.root_module.addImport("fuzz_seed", fuzz_seed);
    exe.root_module.addImport("testing_permissions", testing_permissions);
    const session_manager = addSessionManager(b, exe.root_module, target, optimize, null, fuzz_corpora);
    session_manager.addImport("testing_permissions", testing_permissions);
    session_manager.sanitize_thread = sanitize_thread;

    attachColdBlobs(b, exe.root_module);
    attachProtocol(b, exe.root_module);
    attachLibfxHooks(b, exe.root_module);
    if (coverage_dir) |dir| {
        attachCoverage(b, exe, target, optimize, dir, null);
    }
    b.installArtifact(exe);

    // A single-threaded build that reaches the gateway's cancel watcher must
    // not compile, because the watcher runs beside its request
    // (`spawn_gateway_cancel_watcher` in src/gateway/client.zig). This step
    // builds one that reaches it and expects that refusal, so a change that
    // drops the refusal fails the step.
    const watcher_check = b.addObject(.{
        .name = "single-threaded-watcher-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/single_threaded_watcher_check.zig"),
            .target = target,
            .optimize = .debug,
            .single_threaded = true,
        }),
    });
    watcher_check.root_module.addImport("build_options", build_options.createModule());
    watcher_check.root_module.addImport("fuzz_corpus", fuzz_corpus);
    watcher_check.root_module.addImport("fuzz_seed", fuzz_seed);
    watcher_check.root_module.addImport("testing_permissions", testing_permissions);
    const watcher_session_manager = addSessionManager(b, watcher_check.root_module, target, .debug, null, fuzz_corpora);
    watcher_session_manager.addImport("testing_permissions", testing_permissions);
    attachColdBlobs(b, watcher_check.root_module);
    attachProtocol(b, watcher_check.root_module);
    attachLibfxHooks(b, watcher_check.root_module);
    watcher_check.expect_errors = .{ .contains = "a gateway request's watcher runs beside the request, so a single-threaded build cannot send one" };
    const watcher_check_step = b.step("check-single-threaded-watcher", "Check that a single-threaded build refuses the gateway's cancel watcher");
    watcher_check_step.dependOn(&watcher_check.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run fx");
    run_step.dependOn(&run_cmd.step);

    // CI splits fx's own unit tests into shards by name; scripts/unit_test_shards.py
    // gives each shard its filters. Zig applies them at compile time, so a
    // shard compiles only its own tests.
    const test_filters = b.option([]const []const u8, "test-filter", "Only build and run unit tests whose names contain one of these") orelse &.{};
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .filters = test_filters,
    });
    const run_exe_tests = runTests(b, exe_tests);
    run_exe_tests.step.dependOn(b.getInstallStep());
    // Tests launch the installed fx binary, and the session boundary test
    // walks the source tree. Local builds keep build-root paths; cross-compiled
    // CI bundles pass -Dportable-test-paths=true so paths resolve from repo root
    // on the target runner.
    const portable_test_paths = b.option(
        bool,
        "portable-test-paths",
        "Use repo-relative product_exe and source_root paths for cross-compiled test bundles",
    ) orelse false;
    const test_paths = b.addOptions();
    if (portable_test_paths) {
        test_paths.addOption([]const u8, "product_exe", "zig-out/bin/fx");
        test_paths.addOption([]const u8, "source_root", "src");
    } else {
        test_paths.addOptionPathUntracked("product_exe", b.graph.path(.install_bin, "fx"));
        test_paths.addOptionPathUntracked("source_root", b.path("src"));
    }
    const test_paths_module = test_paths.createModule();
    exe.root_module.addImport("test_paths", test_paths_module);
    addStagedLabs(b, exe.root_module, target, optimize);
    // The unit tests for the Linux PGSO step that relinks them from
    // transformed code. It builds them position independent: a test there
    // defines the wasm host's `extern "fx"` functions itself, and Zig rejects
    // a library extern in a static executable that is not. `install-test`
    // does not install fx, so the build links only the tests. Run it from the
    // repository root after `zig build` with the same prefix.
    const pgso_tests = b.addTest(.{
        .root_module = exe.root_module,
        .filters = test_filters,
    });
    pgso_tests.pie = true;
    const install_pgso_tests = b.addInstallArtifact(pgso_tests, .{ .dest_sub_path = "fx-test" });
    b.step("install-test", "Install the unit test executable without running it").dependOn(&install_pgso_tests.step);

    // The session manager's own tests, as fx compiles it (no hooks).
    const session_manager_tests = b.addTest(.{ .root_module = session_manager });

    const run_session_manager_tests = runTests(b, session_manager_tests);
    // And with its fault and trace hooks, whose tests fx's build leaves out.
    const session_manager_hook_tests = b.addTest(.{
        .root_module = sessionManagerModule(b, target, optimize, null, true, fuzz_corpora),
    });
    session_manager_hook_tests.root_module.addImport("testing_permissions", testing_permissions);
    session_manager_hook_tests.root_module.sanitize_thread = sanitize_thread;
    const session_manager_hook_surface_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/tla/session_manager/trace/hooks_surface_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    session_manager_hook_surface_tests.root_module.addImport("session_manager", session_manager_hook_tests.root_module);
    session_manager_hook_surface_tests.root_module.sanitize_thread = sanitize_thread;
    if (sanitize_thread and target.result.os.tag == .linux and
        (target.result.cpu.arch == .x86_64 or target.result.cpu.arch == .aarch64))
    {
        // Lets ThreadSanitizer see pages that `mremap` releases (see the
        // file). fx and its tests reach it through the session manager.
        const tsan_mremap = b.addObject(.{
            .name = "tsan_mremap",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tsan_mremap.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .sanitize_thread = true,
            }),
        });
        session_manager.addObject(tsan_mremap);
        session_manager_hook_tests.root_module.addObject(tsan_mremap);
    }
    const run_session_manager_hook_tests = runTests(b, session_manager_hook_tests);
    const run_session_manager_hook_surface_tests = runTests(b, session_manager_hook_surface_tests);
    const session_manager_test_step = b.step("test-session-manager", "Run the session manager's tests");
    session_manager_test_step.dependOn(&run_session_manager_tests.step);
    session_manager_test_step.dependOn(&run_session_manager_hook_tests.step);
    session_manager_test_step.dependOn(&run_session_manager_hook_surface_tests.step);

    const test_fx_step = b.step("test-fx", "Run fx's own unit tests, without the session manager and fuzz seed tests");
    test_fx_step.dependOn(&run_exe_tests.step);
    // The unit tests run threaded, so they cannot see the refusal; each unit
    // test run builds the check beside them.
    test_fx_step.dependOn(&watcher_check.step);

    const test_step = b.step("test", "Run tests");
    // Deferred, so it runs at the end of build(), after the last build joins
    // `test`, wherever that is.
    const test_other_step = b.step("test-other", "Run the test builds that `test` runs besides fx's own unit tests");
    defer addTestOtherStep(test_step, test_fx_step, test_other_step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&watcher_check.step);
    test_step.dependOn(&run_session_manager_tests.step);
    test_step.dependOn(&run_session_manager_hook_tests.step);
    test_step.dependOn(&run_session_manager_hook_surface_tests.step);
    test_step.dependOn(&runTests(b, b.addTest(.{ .root_module = fuzz_seed })).step);
    test_step.dependOn(&runTests(b, b.addTest(.{ .root_module = testing_permissions })).step);
    // The protocol module's tests (attachProtocol). Zig runs a test only in
    // the build whose root module holds its file, so fx's own tests skip them.
    const protocol_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/protocol/protocol.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&runTests(b, protocol_tests).step);
    // The libfx hooks module's tests (attachLibfxHooks). Zig runs a test only
    // in the build whose root module holds its file, so fx's own tests skip them.
    const libfx_hooks_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/libfx/hooks/hooks.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&runTests(b, libfx_hooks_tests).step);
    test_step.dependOn(&runTests(b, b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("build_test_env.zig"),
        .target = target,
        .optimize = optimize,
    }) })).step);

    const fuzz_step = b.step(
        "fuzz",
        "Replay the fuzz targets' saved inputs; add --fuzz=N to search N new inputs",
    );
    const build_options_module = build_options.createModule();
    const fuzz_root = createFuzzFxRoot(b, target, optimize, build_options_module, fuzz_corpus, fuzz_seed, testing_permissions, session_manager, test_paths_module);
    addFuzzStep(b, fuzz_step, fuzz_corpora, fuzz_target, .{
        .fx = fuzz_root,
        .session_manager = session_manager,
    });

    // Nightly coverage measurement builds one test executable per fuzz module
    // (fx and session_manager) with the coverage recorder linked in and a
    // runtime `--test-filter` runner, so every fuzz target replays its saved
    // corpus in normal test mode without recompiling or linking libfuzzer.
    const fuzz_coverage_step = b.step(
        "install-fuzz-coverage",
        "Install the coverage-instrumented fuzz replay test binaries",
    );
    const fuzz_coverage_session_manager = sessionManagerModule(b, target, optimize, null, false, fuzz_corpora);
    fuzz_coverage_session_manager.addImport("testing_permissions", testing_permissions);
    const fuzz_coverage_fx_root = createFuzzFxRoot(
        b,
        target,
        optimize,
        build_options_module,
        fuzz_corpus,
        fuzz_seed,
        testing_permissions,
        session_manager,
        test_paths_module,
    );
    addFuzzCoverageStep(b, fuzz_coverage_step, fuzz_corpora, .{
        .fx = fuzz_coverage_fx_root,
        .session_manager = fuzz_coverage_session_manager,
    }, target, optimize, coverage_dir);

    if (wasm_surface != .none) {
        addWasmArtifact(b, wasm_surface, git_commit, app_version, update_channel, libfx_symbols);
    }
    if (napi_surface != .none) {
        addNapiArtifact(b, napi_surface, target, git_commit, app_version, update_channel, libfx_symbols, coverage_dir);
    }

    // --- file_index search benchmark ---
    const benchmark_exports_mod = b.createModule(.{
        .root_source_file = b.path("src/benchmark_exports.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    benchmark_exports_mod.addImport("build_options", build_options.createModule());
    const file_index_bench = b.addExecutable(.{
        .name = "file-index-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/file_index_bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    file_index_bench.root_module.addImport("file_index", benchmark_exports_mod);
    const install_bench = b.addInstallArtifact(file_index_bench, .{});
    const bench_step = b.step("bench-file-index", "Build file_index search benchmark");
    bench_step.dependOn(&install_bench.step);

    // --- flight recorder lab (test-only executable) ---
    const flight_recorder_lab = b.addExecutable(.{
        .name = "flight-recorder-lab",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/flight_recorder/lab.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    flight_recorder_lab.root_module.addImport("testing_permissions", testing_permissions);
    const install_flight_recorder_lab = b.addInstallArtifact(flight_recorder_lab, .{});
    const flight_recorder_lab_step = b.step(
        "flight-recorder-lab",
        "Build the flight recorder test lab executable",
    );
    flight_recorder_lab_step.dependOn(&install_flight_recorder_lab.step);

    const flight_recorder_lab_tests = b.addTest(.{
        .root_module = flight_recorder_lab.root_module,
    });
    const run_flight_recorder_lab_tests = runTests(b, flight_recorder_lab_tests);
    test_step.dependOn(&run_flight_recorder_lab_tests.step);
    const test_flight_recorder_lab_step = b.step(
        "test-flight-recorder-lab",
        "Run the flight recorder lab tests",
    );
    test_flight_recorder_lab_step.dependOn(&run_flight_recorder_lab_tests.step);

    attachColdBlobs(b, benchmark_exports_mod);
    attachProtocol(b, benchmark_exports_mod);
    attachLibfxHooks(b, benchmark_exports_mod);
    const run_bench = b.addRunArtifact(file_index_bench);
    run_bench.step.dependOn(&install_bench.step);
    run_bench.addPassthruArgs();
    const run_bench_step = b.step("run-bench-file-index", "Build and run file_index search benchmark");
    run_bench_step.dependOn(&run_bench.step);

    const file_index_bench_tests = b.addTest(.{
        .root_module = file_index_bench.root_module,
    });
    const run_file_index_bench_tests = runTests(b, file_index_bench_tests);
    test_step.dependOn(&run_file_index_bench_tests.step);
    const test_file_index_bench_step = b.step(
        "test-bench-file-index",
        "Run the file_index search benchmark's tests",
    );
    test_file_index_bench_step.dependOn(&run_file_index_bench_tests.step);

    // --- grep_files scan benchmark ---
    const grep_bench = b.addExecutable(.{
        .name = "grep-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/grep_bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    grep_bench.root_module.addImport("benchmark_exports", benchmark_exports_mod);
    const install_grep_bench = b.addInstallArtifact(grep_bench, .{});
    const bench_grep_step = b.step("bench-grep", "Build the grep_files scan benchmark");
    bench_grep_step.dependOn(&install_grep_bench.step);

    const run_grep_bench = b.addRunArtifact(grep_bench);
    run_grep_bench.step.dependOn(&install_grep_bench.step);
    run_grep_bench.addPassthruArgs();
    const run_bench_grep_step = b.step("run-bench-grep", "Build and run the grep_files scan benchmark");
    run_bench_grep_step.dependOn(&run_grep_bench.step);

    // --- UI activity progress benchmark ---
    const ui_activity_bench = b.addExecutable(.{
        .name = "ui-activity-progress-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/activity_progress.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    ui_activity_bench.root_module.addImport(
        "benchmark_exports",
        benchmark_exports_mod,
    );
    const install_ui_activity_bench = b.addInstallArtifact(ui_activity_bench, .{});
    const ui_activity_bench_step = b.step(
        "bench-ui-activity",
        "Build the UI activity progress benchmark",
    );
    ui_activity_bench_step.dependOn(&install_ui_activity_bench.step);

    const run_ui_activity_bench = b.addRunArtifact(ui_activity_bench);
    run_ui_activity_bench.step.dependOn(&install_ui_activity_bench.step);
    const run_ui_activity_bench_step = b.step(
        "run-bench-ui-activity",
        "Build and run the UI activity progress benchmark",
    );
    run_ui_activity_bench_step.dependOn(&run_ui_activity_bench.step);

    const ui_activity_bench_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/activity_progress.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    ui_activity_bench_tests.root_module.addImport(
        "benchmark_exports",
        benchmark_exports_mod,
    );
    const run_ui_activity_bench_tests = runTests(b, ui_activity_bench_tests);
    test_step.dependOn(&run_ui_activity_bench_tests.step);
    const test_ui_activity_bench_step = b.step(
        "test-ui-activity-benchmark",
        "Run UI activity benchmark policy tests",
    );
    test_ui_activity_bench_step.dependOn(&run_ui_activity_bench_tests.step);

    // --- file-diff approval review benchmark ---
    const approval_review_bench = b.addExecutable(.{
        .name = "approval-review-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/approval_review.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    approval_review_bench.root_module.addImport(
        "benchmark_exports",
        benchmark_exports_mod,
    );
    const install_approval_review_bench = b.addInstallArtifact(
        approval_review_bench,
        .{},
    );
    const approval_review_bench_step = b.step(
        "bench-approval-review",
        "Build the file-diff approval review benchmark",
    );
    approval_review_bench_step.dependOn(&install_approval_review_bench.step);

    const run_approval_review_bench = b.addRunArtifact(approval_review_bench);
    run_approval_review_bench.step.dependOn(&install_approval_review_bench.step);
    run_approval_review_bench.addPassthruArgs();
    const run_approval_review_bench_step = b.step(
        "run-bench-approval-review",
        "Build and run the file-diff approval review benchmark",
    );
    run_approval_review_bench_step.dependOn(&run_approval_review_bench.step);

    const approval_review_bench_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/approval_review.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    approval_review_bench_tests.root_module.addImport(
        "benchmark_exports",
        benchmark_exports_mod,
    );
    const run_approval_review_bench_tests = runTests(b, approval_review_bench_tests);
    test_step.dependOn(&run_approval_review_bench_tests.step);
    const test_approval_review_bench_step = b.step(
        "test-approval-review-benchmark",
        "Run file-diff approval review benchmark qualification tests",
    );
    test_approval_review_bench_step.dependOn(
        &run_approval_review_bench_tests.step,
    );

    const pgso_ir_step = b.step(
        "pgso-ir",
        "Check the selected ReleaseSafe artifact and print its compile command for PGO/PGSO bitcode emission",
    );
    if (pgso_artifact) |artifact| {
        const selected: *std.Build.Step.Compile = switch (artifact) {
            .fx => exe,
            .file_index => file_index_bench,
            .ui_activity => ui_activity_bench,
            .approval_review => approval_review_bench,
            .unit_tests => pgso_tests,
        };
        // Zig 0.17.1 writes `-femit-llvm-bc` after LLVM's passes, so PGSO
        // reruns the printed compile with `--verbose-llvm-bc`. Build a no-emit
        // twin here so `zig build pgso-ir --verbose` prints the compile
        // command and updates its cache manifest without running LLVM -O2.
        const no_emit = switch (artifact) {
            .unit_tests => b.addTest(.{
                .name = selected.name,
                .root_module = selected.root_module,
                .filters = test_filters,
            }),
            else => b.addExecutable(.{
                .name = selected.name,
                .root_module = selected.root_module,
            }),
        };
        no_emit.pie = selected.pie;
        pgso_ir_step.dependOn(&no_emit.step);
        // The tests launch the fx installed under this build's prefix.
        if (artifact == .unit_tests) {
            no_emit.step.dependOn(b.getInstallStep());
            pgso_ir_step.dependOn(b.getInstallStep());
        }
    } else {
        const missing_artifact = b.addFail(
            "pgso-ir requires -Dpgso-artifact",
        );
        pgso_ir_step.dependOn(&missing_artifact.step);
    }

    addTestCompileStep(b, exe, test_step);
    addInstallTestBundleStep(b, exe, test_step, test_fx_step, test_filters);
    std_tls.attach(b);
    refuseTestRunsWithTmux(b);
}

/// `test-other` runs every build that `test` runs and `test-fx` does not: the
/// session manager's, fuzz seed's, lab's, and benchmark tests. build() defers
/// this call, so a build added to `test` anywhere in it lands in `test-other`
/// with no edit here. Then `test` is exactly `test-fx` and `test-other`
/// together, unless `test-fx` runs a build that `test` does not, which fails
/// the build here. Linux CI runs `test-other` in its own unit job, beside the
/// shards that each run `test-fx` with their filters
/// (.github/workflows/pr.yml, scripts/unit_test_shards.py).
fn addTestOtherStep(test_step: *std.Build.Step, test_fx_step: *std.Build.Step, test_other_step: *std.Build.Step) void {
    for (test_step.dependencies.items) |dependency| {
        if (std.mem.findScalar(*std.Build.Step, test_fx_step.dependencies.items, dependency) == null) test_other_step.dependOn(dependency);
    }
    for (test_fx_step.dependencies.items) |dependency| {
        if (std.mem.findScalar(*std.Build.Step, test_step.dependencies.items, dependency) == null) {
            std.debug.panic("test-fx runs '{s}', which test does not run, so test is not test-fx and test-other together", .{dependency.name});
        }
    }
}

/// `test-compile` compiles fx and every unit test binary that `test` runs, for
/// the build's target, and runs none of them. Each test binary gets a twin
/// with the same root module and filters that nothing runs or installs, so
/// Zig analyzes it with -fno-emit-bin: an error in code for that target fails
/// the step, and no LLVM pass or link runs. Linux CI runs it for the macOS
/// targets (.github/workflows/pr.yml), since a Run step of a macOS binary
/// fails on Linux.
fn addTestCompileStep(b: *std.Build, exe: *std.Build.Step.Compile, test_step: *std.Build.Step) void {
    const step = b.step("test-compile", "Compile fx and every unit test binary that `test` runs, without running or linking them");
    step.dependOn(&b.addExecutable(.{ .name = exe.name, .root_module = exe.root_module }).step);
    for (test_step.dependencies.items) |dependency| {
        if (dependency.cast(std.Build.Step.Run)) |run| {
            const tests = run.producer orelse std.debug.panic("test-compile: the test step runs '{s}', which is not a built binary", .{dependency.name});
            step.dependOn(&b.addTest(.{ .name = tests.name, .root_module = tests.root_module, .filters = tests.filters }).step);
        } else if (dependency.cast(std.Build.Step.Compile)) |compile| {
            // A compile that `test` checks itself, such as the single-threaded
            // watcher check, which expects its compile error.
            step.dependOn(&compile.step);
        } else {
            std.debug.panic("test-compile: no compile-only form for the test step's '{s}'", .{dependency.name});
        }
    }
}

/// `install-test-bundle` builds and installs `fx`, one unfiltered `fx-test`
/// executable wired to `src/ci_test_runner.zig` for runtime-filtered sharding,
/// and every `test-other` test binary under `zig-out/test-bundle/` alongside
/// `manifest.json`. Deriving the `other` binaries from `test_step` ensures any
/// test binary added to `zig build test` lands in the cross-compiled bundle.
fn addInstallTestBundleStep(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
    test_fx_step: *std.Build.Step,
    test_filters: []const []const u8,
) void {
    const step = b.step(
        "install-test-bundle",
        "Install fx, runtime-filtered fx-test, and every test-other binary under zig-out/test-bundle/",
    );
    step.dependOn(b.getInstallStep());

    const ci_runner: std.Build.Step.Compile.TestRunner = .{
        .path = b.path("src/ci_test_runner.zig"),
        .mode = .simple,
    };
    const bundle_fx_tests = b.addTest(.{
        .name = "fx-test",
        .root_module = exe.root_module,
        .filters = test_filters,
        .test_runner = ci_runner,
    });
    const install_fx_tests = b.addInstallArtifact(bundle_fx_tests, .{
        .dest_dir = .{ .override = .{ .custom = "test-bundle" } },
        .dest_sub_path = "fx-test",
    });
    // Separate step that installs only `fx-test` (for non-zero Linux cross-compile
    // shards that do not need to rebuild `fx` or `test-other`).
    const fx_only_step = b.step(
        "install-test-bundle-fx",
        "Install only fx-test under zig-out/test-bundle/ without rebuilding fx or test-other",
    );
    fx_only_step.dependOn(&install_fx_tests.step);

    // Serialize `fx-test` after `fx` and `test-other` inside `install-test-bundle`
    // so their LLVM peaks do not stack on 16 GiB CI runners.
    const full_fx_tests = b.addTest(.{
        .name = "fx-test",
        .root_module = exe.root_module,
        .filters = test_filters,
        .test_runner = ci_runner,
    });
    const install_full_fx_tests = b.addInstallArtifact(full_fx_tests, .{
        .dest_dir = .{ .override = .{ .custom = "test-bundle" } },
        .dest_sub_path = "fx-test",
    });
    full_fx_tests.step.dependOn(b.getInstallStep());
    step.dependOn(&install_full_fx_tests.step);

    var manifest_json: std.ArrayList(u8) = .empty;
    manifest_json.appendSlice(b.allocator, "{\"other\":[") catch @panic("OOM");
    var other_index: usize = 0;

    for (test_step.dependencies.items) |dependency| {
        if (std.mem.findScalar(*std.Build.Step, test_fx_step.dependencies.items, dependency) != null) {
            if (dependency.cast(std.Build.Step.Compile)) |compile| {
                step.dependOn(&compile.step);
            }
            continue;
        }
        if (dependency.cast(std.Build.Step.Run)) |run| {
            const tests = run.producer orelse std.debug.panic("install-test-bundle: '{s}' is not a built binary", .{dependency.name});
            const bin_name = b.fmt("other-{d:0>2}", .{other_index});
            const twin = b.addTest(.{
                .name = bin_name,
                .root_module = tests.root_module,
                .filters = tests.filters,
                .test_runner = ci_runner,
            });
            const install_twin = b.addInstallArtifact(twin, .{
                .dest_dir = .{ .override = .{ .custom = "test-bundle/other" } },
                .dest_sub_path = bin_name,
            });
            full_fx_tests.step.dependOn(&install_twin.step);
            step.dependOn(&install_twin.step);
            if (other_index > 0) manifest_json.append(b.allocator, ',') catch @panic("OOM");
            manifest_json.append(b.allocator, '"') catch @panic("OOM");
            manifest_json.appendSlice(b.allocator, bin_name) catch @panic("OOM");
            manifest_json.append(b.allocator, '"') catch @panic("OOM");
            other_index += 1;
        } else if (dependency.cast(std.Build.Step.Compile)) |compile| {
            step.dependOn(&compile.step);
        } else {
            std.debug.panic("install-test-bundle: no bundle form for '{s}'", .{dependency.name});
        }
    }

    manifest_json.appendSlice(b.allocator, "]}\n") catch @panic("OOM");
    const wf = b.addWriteFiles();
    const manifest_file = wf.add("manifest.json", manifest_json.items);
    const install_manifest = b.addInstallFile(manifest_file, "test-bundle/manifest.json");
    step.dependOn(&install_manifest.step);
}

fn addWasmArtifact(
    b: *std.Build,
    surface: WasmSurface,
    git_commit: []const u8,
    app_version: []const u8,
    update_channel: UpdateChannel,
    keep_symbols: bool,
) void {
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });
    const name = switch (surface) {
        .core => "fx-core",
        .term => "fx-term",
        .none => unreachable,
    };
    const description = switch (surface) {
        .core => "Build the headless fx WebAssembly artifact",
        .term => "Build the terminal fx WebAssembly artifact",
        .none => unreachable,
    };

    const wasm_options = b.addOptions();
    wasm_options.addOption([]const u8, "git_commit", git_commit);
    wasm_options.addOption([]const u8, "app_version", app_version);
    wasm_options.addOption([]const u8, "update_channel", @tagName(update_channel));
    wasm_options.addOption(WasmSurface, "wasm_surface", surface);
    wasm_options.addOption(bool, "libfx", true);
    // The core surface starts with `minimal_kernel`, which never reads
    // `FX_TRACE*`; only the term surface runs the full app, and the SDK tests
    // turn tracing on there through `env:`.
    wasm_options.addOption(bool, "trace_log", surface == .term);
    wasm_options.addOption(bool, "builtin_tools", surface == .term);
    wasm_options.addOption(bool, "libfx_kernel", surface == .core);
    // libfx has no Google plan sign-in, so it never carries the secret.
    wasm_options.addOption([]const u8, "google_oauth_client_secret", "");

    const wasm_root = switch (surface) {
        .core => "src/wasm_core_main.zig",
        .term => "src/wasm_term_main.zig",
        .none => unreachable,
    };
    const wasm_exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(wasm_root),
            .target = wasm_target,
            .optimize = .small,
            .single_threaded = true,
            .link_libc = true,
            .stack_check = false,
            .stack_protector = false,
            .omit_frame_pointer = true,
            .unwind_tables = .none,
            .error_tracing = false,
            .strip = !keep_symbols,
        }),
    });
    if (surface == .core) wasm_exe.stack_size = 1024 * 1024;
    wasm_exe.root_module.addImport("build_options", wasm_options.createModule());
    _ = addSessionManager(b, wasm_exe.root_module, wasm_target, .small, true, &.{});

    const install_wasm = b.addInstallArtifact(wasm_exe, .{});
    attachColdBlobs(b, wasm_exe.root_module);
    attachProtocol(b, wasm_exe.root_module);
    attachLibfxHooks(b, wasm_exe.root_module);
    const wasm_step = b.step(name ++ "-wasm", description);
    wasm_step.dependOn(&install_wasm.step);
    b.getInstallStep().dependOn(&install_wasm.step);
}

/// The Node addon's mode, whatever `-Doptimize` says. It parses untrusted
/// JavaScript and protocol input, so it keeps every safety check;
/// scripts/pgso/addon.py makes it smaller with a profile, not with ReleaseSmall.
const napi_optimize: std.lang.Optimize = .safe;

fn attachCoverage(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    coverage_dir: []const u8,
    pic: ?bool,
) void {
    const coverage_options = b.addOptions();
    coverage_options.addOption([]const u8, "dir", coverage_dir);
    const coverage_runtime = b.createModule(.{
        .root_source_file = b.path("src/coverage_runtime.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = pic,
    });
    coverage_runtime.addImport("coverage_options", coverage_options.createModule());
    compile.sanitize_coverage_trace_pc_guard = true;
    compile.root_module.addObject(b.addObject(.{ .name = "coverage_runtime", .root_module = coverage_runtime }));
}

fn addNapiArtifact(
    b: *std.Build,
    surface: NapiSurface,
    target: std.Build.ResolvedTarget,
    git_commit: []const u8,
    app_version: []const u8,
    update_channel: UpdateChannel,
    keep_symbols: bool,
    coverage_dir: ?[]const u8,
) void {
    const napi_options = b.addOptions();
    napi_options.addOption([]const u8, "git_commit", git_commit);
    napi_options.addOption([]const u8, "app_version", app_version);
    napi_options.addOption([]const u8, "update_channel", @tagName(update_channel));
    napi_options.addOption(NapiSurface, "napi_surface", surface);
    napi_options.addOption(bool, "libfx", true);
    // The addon starts with `minimal_kernel`, so startup never calls
    // `configureFromEnv` and nothing sets a log file
    // (`sdk/tests/test-native-core-misuse.mjs` holds that). The trace log
    // would only add its formatting at every call site.
    napi_options.addOption(bool, "trace_log", false);
    // libfx agents run only the host's tools, so the addon leaves fx's out.
    napi_options.addOption(bool, "builtin_tools", false);
    napi_options.addOption(bool, "libfx_kernel", true);
    napi_options.addOption(bool, "coverage", coverage_dir != null);
    napi_options.addOption([]const u8, "google_oauth_client_secret", "");

    const root = switch (surface) {
        .core => "src/napi_core_main.zig",
        .none => unreachable,
    };
    const lib = b.addLibrary(.{
        .name = "libfx",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = napi_optimize,
            .link_libc = true,
            // Node never unwinds C++ exceptions through the addon, and its Zig
            // code already bounds-checks in ReleaseSafe, so unwind tables and
            // stack canaries only add size. Unlike the fx executable, the
            // addon keeps frame pointers: Apple's arm64 ABI requires them,
            // crash reports and profilers of the app walk them through the
            // addon, and on x86-64 they make it about 0.2 MB smaller.
            .stack_check = false,
            .stack_protector = false,
            .omit_frame_pointer = false,
            .unwind_tables = .none,
            .error_tracing = false,
            .strip = !keep_symbols and coverage_dir == null,
        }),
    });
    lib.root_module.addImport("build_options", napi_options.createModule());
    _ = addSessionManager(b, lib.root_module, target, napi_optimize, null, &.{});
    const node_include = b.option(
        []const u8,
        "node-include-dir",
        "Directory containing node_api.h for the N-API addon",
    ) orelse discoverNodeIncludeDir(b);
    const node_api = b.addTranslateC(.{
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ node_include, "node_api.h" }) },
        .target = target,
        .optimize = napi_optimize,
    });
    node_api.addSystemIncludePath(.{ .cwd_relative = node_include });
    lib.root_module.addImport("node_api", node_api.createModule());
    lib.linker_allow_shlib_undefined = true;
    attachColdBlobs(b, lib.root_module);
    attachProtocol(b, lib.root_module);
    attachLibfxHooks(b, lib.root_module);
    if (coverage_dir) |dir| {
        attachCoverage(b, lib, target, napi_optimize, dir, true);
    }

    const install = b.addInstallArtifact(lib, .{ .dest_sub_path = "libfx.node" });
    const step = b.step("libfx-napi", "Build the libfx Node-API core addon");
    step.dependOn(&install.step);
    b.getInstallStep().dependOn(&install.step);
}

fn discoverNodeIncludeDir(b: *std.Build) []const u8 {
    const out = switch (b.runFallible(
        &.{ "node", "-p", "require('node:path').join(require('node:path').dirname(process.execPath), '..', 'include', 'node')" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .crashed => std.process.fatal("Node.js is required to locate node_api.h; pass -Dnode-include-dir=<path>", .{}),
        .bad_exit_code => std.process.fatal("could not locate node_api.h; pass -Dnode-include-dir=<path>", .{}),
    };
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    return b.allocator.dupe(u8, trimmed) catch std.process.fatal("could not allocate Node include path", .{});
}

fn readGitCommit(b: *std.Build) []const u8 {
    // The configure cache cannot see a new commit, so rerun configure.
    b.graph.poisonCache();
    const out = switch (b.runFallible(
        &.{ "git", "rev-parse", "--short=12", "HEAD" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .bad_exit_code, .crashed => return "unknown",
    };
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    return b.allocator.dupe(u8, trimmed) catch "unknown";
}

/// The build's number: how many commits main's first-parent history holds up
/// to HEAD, so a later commit on main always has a higher number. The dev
/// channel installs only a higher one (`update_target.Target.shouldInstall`).
/// 0 when unknown, such as in a shallow checkout, where the count is wrong.
fn readBuildNumber(b: *std.Build) u32 {
    const shallow = switch (b.runFallible(
        &.{ "git", "rev-parse", "--is-shallow-repository" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .bad_exit_code, .crashed => return 0,
    };
    if (!std.mem.eql(u8, std.mem.trim(u8, shallow, " \t\r\n"), "false")) return 0;
    const out = switch (b.runFallible(
        &.{ "git", "rev-list", "--count", "--first-parent", "HEAD" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .bad_exit_code, .crashed => return 0,
    };
    return std.fmt.parseInt(u32, std.mem.trim(u8, out, " \t\r\n"), 10) catch 0;
}

/// The session manager as its own module, rooted at its API. It imports
/// nothing but its own options, and a file cannot belong to two modules, so
/// fx reaches it only through `@import("session_manager")`. Its fuzz targets'
/// saved inputs travel in those options as `fuzz_corpus_<target>`.
fn addSessionManager(
    b: *std.Build,
    importer: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    single_threaded: ?bool,
    fuzz_corpora: []const FuzzCorpus,
) *std.Build.Module {
    const module = sessionManagerModule(b, target, optimize, single_threaded, false, fuzz_corpora);
    importer.addImport("session_manager", module);
    return module;
}

/// `hooks` compiles in the fault and trace hooks, which only tests use.
fn sessionManagerModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    single_threaded: ?bool,
    hooks: bool,
    fuzz_corpora: []const FuzzCorpus,
) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "hooks", hooks);
    options.addOptionPathUntracked("trace_dir", b.graph.path(.install_prefix, "session-manager-traces"));
    options.addOptionPathUntracked("src_dir", b.path("src/core/session_manager"));
    for (fuzz_corpora) |corpus| {
        if (corpus.target.module != .session_manager) continue;
        options.addOption(
            []const []const u8,
            b.fmt("fuzz_corpus_{s}", .{corpus.target.name}),
            corpus.inputs,
        );
    }
    const module = b.createModule(.{
        .root_source_file = b.path("src/core/session_manager/api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .single_threaded = single_threaded,
    });
    module.addImport("build_options", options.createModule());
    return module;
}

/// fx's Google Desktop OAuth client secret, which stays out of the source:
/// the `google-oauth-client-secret` option, else FX_GOOGLE_OAUTH_CLIENT_SECRET
/// (release workflows set it), else the git-ignored
/// `.google-oauth-client-secret` file for hand builds. Empty when none is
/// set; plan sign-in then says the build has no Google client secret.
fn readGoogleOAuthClientSecret(b: *std.Build) []const u8 {
    const value = b.option(
        []const u8,
        "google-oauth-client-secret",
        "fx's Google Desktop OAuth client secret, for Google AI Ultra plan sign-in",
    ) orelse b.graph.environ_map.get("FX_GOOGLE_OAUTH_CLIENT_SECRET") orelse readGoogleOAuthClientSecretFile(b);
    return std.mem.trim(u8, value, " \t\r\n");
}

fn readGoogleOAuthClientSecretFile(b: *std.Build) []const u8 {
    const path = b.pathJoin(&.{ b.root.sub_path, ".google-oauth-client-secret" });
    return b.root.root_dir.handle.readFileAlloc(b.graph.io, path, b.allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => std.debug.panic("could not read .google-oauth-client-secret: {t}", .{err}),
    };
}

const fuzz_registry_path = "tests/fuzz/targets.json";
const fuzz_corpus_dir = "tests/fuzz/corpus";
/// A saved input this large is almost certainly a mistake, such as a build
/// artifact copied into a corpus folder.
const max_fuzz_input_bytes = 1024 * 1024;

const FuzzModule = enum { fx, session_manager };

/// One entry in `tests/fuzz/targets.json`.
const FuzzTarget = struct {
    /// Names the target's corpus folder and its `fuzz_corpus` declaration.
    name: []const u8,
    /// The module whose test binary holds the fuzz test.
    module: FuzzModule,
    /// The fuzz test's exact name, used as the test filter.
    @"test": []const u8,
    /// Iterations for one nightly run. Only the nightly workflow reads it.
    iterations: u64,
};

const FuzzRegistry = struct {
    targets: []const FuzzTarget,
};

/// A registered fuzz target and its saved inputs, sorted by file name.
const FuzzCorpus = struct {
    target: FuzzTarget,
    inputs: []const []const u8,
};

const FuzzRoots = struct {
    fx: *std.Build.Module,
    session_manager: *std.Build.Module,
};

/// Reads the fuzz registry and each target's saved inputs. Configuration
/// reruns on every build (see `readGitCommit`), so a newly added input is
/// picked up without listing it anywhere.
fn readFuzzCorpora(b: *std.Build) []const FuzzCorpus {
    b.dependOnFileContents(b.path(fuzz_registry_path));
    const registry_bytes = b.root.root_dir.handle.readFileAlloc(
        b.graph.io,
        b.pathJoin(&.{ b.root.sub_path, fuzz_registry_path }),
        b.allocator,
        .limited(max_fuzz_input_bytes),
    ) catch |err| std.process.fatal("could not read {s}: {t}", .{ fuzz_registry_path, err });
    const registry = std.json.parseFromSliceLeaky(FuzzRegistry, b.allocator, registry_bytes, .{}) catch |err|
        std.process.fatal("{s} is not a valid fuzz registry: {t}", .{ fuzz_registry_path, err });

    const corpora = b.allocator.alloc(FuzzCorpus, registry.targets.len) catch |err|
        std.process.fatal("could not list the fuzz targets: {t}", .{err});
    for (registry.targets, corpora, 0..) |fuzz_target, *corpus, index| {
        if (!isFuzzTargetName(fuzz_target.name)) std.process.fatal(
            "{s}: fuzz target name '{s}' must start with a lowercase letter and use only lowercase letters, digits, and underscores",
            .{ fuzz_registry_path, fuzz_target.name },
        );
        for (registry.targets[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, fuzz_target.name)) std.process.fatal(
                "{s}: fuzz target '{s}' is listed twice",
                .{ fuzz_registry_path, fuzz_target.name },
            );
        }
        corpus.* = .{ .target = fuzz_target, .inputs = readFuzzInputs(b, fuzz_target.name) };
    }
    rejectUnregisteredCorpusFolders(b, registry.targets);
    return corpora;
}

/// `corpora` with the file at `path`, absolute or from the working folder,
/// as one more saved input of the target that `selected` names, after its
/// own. A caller such as scripts/fuzz_nightly.py replays an input this way
/// without writing it into tests/fuzz/corpus/, where a run stopped before
/// its cleanup would leave it for every later build to replay.
/// The file needs a selected target to join, and is held to a saved input's
/// size limit.
fn withFuzzExtraInput(
    b: *std.Build,
    corpora: []const FuzzCorpus,
    selected: ?[]const u8,
    path: ?[]const u8,
) []const FuzzCorpus {
    const extra_path = path orelse return corpora;
    const name = selected orelse
        std.process.fatal("-Dfuzz-extra-input needs -Dfuzz-target, the target whose saved inputs it joins", .{});
    for (corpora, 0..) |corpus, index| {
        if (!std.mem.eql(u8, corpus.target.name, name)) continue;
        const input = std.Io.Dir.cwd().readFileAlloc(b.graph.io, extra_path, b.allocator, .limited(max_fuzz_input_bytes + 1)) catch |err| switch (err) {
            error.StreamTooLong => std.process.fatal("{s} is larger than 1 MiB", .{extra_path}),
            else => std.process.fatal("could not read {s}: {t}", .{ extra_path, err }),
        };
        const joined = b.allocator.dupe(FuzzCorpus, corpora) catch |err|
            std.process.fatal("could not add {s} to {s}: {t}", .{ extra_path, name, err });
        joined[index].inputs = std.mem.concat(b.allocator, []const u8, &.{ corpus.inputs, &.{input} }) catch |err|
            std.process.fatal("could not add {s} to {s}: {t}", .{ extra_path, name, err });
        return joined;
    }
    // An unknown target fails the fuzz step itself (`addFuzzStep`).
    return corpora;
}

fn isFuzzTargetName(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isLower(name[0])) return false;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '_') return false;
    }
    return true;
}

/// Returns the files in `tests/fuzz/corpus/<name>/`, sorted by file name so
/// the generated module does not depend on directory order. A missing folder
/// means the target has no saved inputs yet. Dotfiles are skipped.
fn readFuzzInputs(b: *std.Build, name: []const u8) []const []const u8 {
    const io = b.graph.io;
    const folder = b.pathJoin(&.{ fuzz_corpus_dir, name });
    var dir = b.root.root_dir.handle.openDir(io, b.pathJoin(&.{ b.root.sub_path, folder }), .{
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => std.process.fatal("could not open {s}: {t}", .{ folder, err }),
    };
    defer dir.close(io);

    var file_names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (entries.next(io) catch |err| std.process.fatal("could not list {s}: {t}", .{ folder, err })) |entry| {
        if (entry.name[0] == '.') continue;
        if (entry.kind != .file) std.process.fatal(
            "{s}/{s}: saved fuzz inputs must be regular files",
            .{ folder, entry.name },
        );
        file_names.append(b.allocator, b.dupe(entry.name)) catch |err|
            std.process.fatal("could not list {s}: {t}", .{ folder, err });
    }
    std.mem.sort([]const u8, file_names.items, {}, lessThanBytes);

    const inputs = b.allocator.alloc([]const u8, file_names.items.len) catch |err|
        std.process.fatal("could not read {s}: {t}", .{ folder, err });
    for (file_names.items, inputs) |file_name, *input| {
        b.dependOnFileContents(b.path(b.pathJoin(&.{ folder, file_name })));
        input.* = dir.readFileAlloc(io, file_name, b.allocator, .limited(max_fuzz_input_bytes + 1)) catch |err| switch (err) {
            error.StreamTooLong => std.process.fatal("{s}/{s} is larger than 1 MiB", .{ folder, file_name }),
            else => std.process.fatal("could not read {s}/{s}: {t}", .{ folder, file_name, err }),
        };
    }
    return inputs;
}

/// Fails the build when a corpus folder has no registry entry, so a typo in
/// a folder name cannot leave saved inputs that never run.
fn rejectUnregisteredCorpusFolders(b: *std.Build, targets: []const FuzzTarget) void {
    const io = b.graph.io;
    var dir = b.root.root_dir.handle.openDir(io, b.pathJoin(&.{ b.root.sub_path, fuzz_corpus_dir }), .{
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => std.process.fatal("could not open {s}: {t}", .{ fuzz_corpus_dir, err }),
    };
    defer dir.close(io);

    var entries = dir.iterate();
    entries: while (entries.next(io) catch |err| std.process.fatal("could not list {s}: {t}", .{ fuzz_corpus_dir, err })) |entry| {
        if (entry.name[0] == '.') continue;
        for (targets) |fuzz_target| {
            if (entry.kind == .directory and std.mem.eql(u8, entry.name, fuzz_target.name)) continue :entries;
        }
        std.process.fatal(
            "{s}/{s} does not match a fuzz target in {s}",
            .{ fuzz_corpus_dir, entry.name, fuzz_registry_path },
        );
    }
}

fn lessThanBytes(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

/// The `fuzz_corpus` module: one `[]const []const u8` of saved inputs per fx
/// fuzz target, named after the target.
fn addFuzzCorpusModule(b: *std.Build, corpora: []const FuzzCorpus) *std.Build.Module {
    const options = b.addOptions();
    for (corpora) |corpus| {
        if (corpus.target.module != .fx) continue;
        options.addOption([]const []const u8, corpus.target.name, corpus.inputs);
    }
    return options.createModule();
}

/// Runs the selected fuzz targets, or all of them. Each module's test binary
/// is filtered to its targets' fuzz tests, so `--fuzz` spends every iteration
/// on them and ordinary unit tests never run here.
fn addFuzzStep(
    b: *std.Build,
    step: *std.Build.Step,
    corpora: []const FuzzCorpus,
    selected: ?[]const u8,
    roots: FuzzRoots,
) void {
    var fx_filters: std.ArrayList([]const u8) = .empty;
    var session_manager_filters: std.ArrayList([]const u8) = .empty;
    for (corpora) |corpus| {
        if (selected) |name| {
            if (!std.mem.eql(u8, name, corpus.target.name)) continue;
        }
        const filters = switch (corpus.target.module) {
            .fx => &fx_filters,
            .session_manager => &session_manager_filters,
        };
        filters.append(b.allocator, corpus.target.@"test") catch |err|
            std.process.fatal("could not select the fuzz tests: {t}", .{err});
    }
    if (fx_filters.items.len == 0 and session_manager_filters.items.len == 0) {
        const message = if (selected) |name|
            b.fmt("unknown fuzz target '{s}'; the targets are listed in {s}", .{ name, fuzz_registry_path })
        else
            "no fuzz targets are listed in " ++ fuzz_registry_path;
        step.dependOn(&b.addFail(message).step);
        return;
    }

    const binaries = [_]struct {
        name: []const u8,
        root: *std.Build.Module,
        filters: []const []const u8,
    }{
        .{ .name = "fuzz", .root = roots.fx, .filters = fx_filters.items },
        .{ .name = "fuzz-session-manager", .root = roots.session_manager, .filters = session_manager_filters.items },
    };
    for (binaries) |binary| {
        if (binary.filters.len == 0) continue;
        // Zig 0.17.1's self-hosted x86_64 backend records no fuzz coverage
        // (`pcs_len` 0), causing `--fuzz` to fail or panic in the build runner.
        const tests = b.addTest(.{
            .name = binary.name,
            .root_module = binary.root,
            .filters = binary.filters,
            .use_llvm = true,
        });
        step.dependOn(&runTests(b, tests).step);
    }
}

fn createFuzzFxRoot(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    build_options_module: *std.Build.Module,
    fuzz_corpus: *std.Build.Module,
    fuzz_seed: *std.Build.Module,
    testing_permissions: *std.Build.Module,
    session_manager: *std.Build.Module,
    test_paths_module: *std.Build.Module,
) *std.Build.Module {
    const fuzz_root = b.createModule(.{
        .root_source_file = b.path("src/fuzz_targets.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    attachColdBlobs(b, fuzz_root);
    attachProtocol(b, fuzz_root);
    attachLibfxHooks(b, fuzz_root);
    fuzz_root.addImport("build_options", build_options_module);
    fuzz_root.addImport("fuzz_corpus", fuzz_corpus);
    fuzz_root.addImport("fuzz_seed", fuzz_seed);
    fuzz_root.addImport("testing_permissions", testing_permissions);
    fuzz_root.addImport("session_manager", session_manager);
    fuzz_root.addImport("test_paths", test_paths_module);
    return fuzz_root;
}

/// Installs one coverage-instrumented test binary per fuzz module
/// (`fuzz-coverage-fx` and `fuzz-coverage-session-manager`) with
/// `src/coverage_test_runner.zig` so `scripts/coverage_map.py` can replay each
/// fuzz target's saved corpus individually via `--test-filter`.
fn addFuzzCoverageStep(
    b: *std.Build,
    step: *std.Build.Step,
    corpora: []const FuzzCorpus,
    roots: FuzzRoots,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    coverage_dir: ?[]const u8,
) void {
    var fx_filters: std.ArrayList([]const u8) = .empty;
    var session_manager_filters: std.ArrayList([]const u8) = .empty;
    for (corpora) |corpus| {
        const filters = switch (corpus.target.module) {
            .fx => &fx_filters,
            .session_manager => &session_manager_filters,
        };
        filters.append(b.allocator, corpus.target.@"test") catch |err|
            std.process.fatal("could not collect the fuzz coverage tests: {t}", .{err});
    }

    const binaries = [_]struct {
        name: []const u8,
        root: *std.Build.Module,
        filters: []const []const u8,
    }{
        .{ .name = "fuzz-coverage-fx", .root = roots.fx, .filters = fx_filters.items },
        .{ .name = "fuzz-coverage-session-manager", .root = roots.session_manager, .filters = session_manager_filters.items },
    };
    for (binaries) |binary| {
        if (binary.filters.len == 0) continue;
        const tests = b.addTest(.{
            .name = binary.name,
            .root_module = binary.root,
            .filters = binary.filters,
            .test_runner = .{ .path = b.path("src/coverage_test_runner.zig"), .mode = .simple },
            .use_llvm = true,
        });
        if (coverage_dir) |dir| {
            attachCoverage(b, tests, target, optimize, dir, null);
        }
        const install = b.addInstallArtifact(tests, .{ .dest_sub_path = binary.name });
        step.dependOn(&install.step);
    }
}

/// Runs the test binary `tests` outside the developer's tmux, with the
/// environment `build_test_env.zig` names: no `TMUX` or `TMUX_PANE`, and
/// `TMUX_TMPDIR` the build's cache folder, so tmux puts any server a test or
/// a program it starts reaches there and never finds the server the build
/// was started in. Every test run goes through here, and
/// `refuseTestRunsWithTmux` stops the build at a test run that does not.
fn runTests(b: *std.Build, tests: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(tests);
    for (test_env.removed) |name| run.removeEnvironmentVariable(name);
    run.setEnvironmentVariable("TMUX_TMPDIR", test_env.tmux_tmpdir);
    return run;
}

/// Stops the build, before any step runs, at a step that runs a test binary
/// and did not come from `runTests`, so a test run added later cannot reach
/// the developer's tmux. It reads every step that a top-level step depends
/// on, so it finds such a run however the build reaches it.
fn refuseTestRunsWithTmux(b: *std.Build) void {
    var seen: std.ArrayList(*std.Build.Step) = .empty;
    var pending: std.ArrayList(*std.Build.Step) = .empty;
    var refused: std.ArrayList(u8) = .empty;
    for (b.top_level_steps.values()) |top| pending.append(b.allocator, &top.step) catch @panic("OOM");
    while (pending.pop()) |step| {
        if (std.mem.findScalar(*std.Build.Step, seen.items, step) != null) continue;
        seen.append(b.allocator, step) catch @panic("OOM");
        pending.appendSlice(b.allocator, step.dependencies.items) catch @panic("OOM");
        const run = step.cast(std.Build.Step.Run) orelse continue;
        const producer = run.producer orelse continue;
        if (!producer.kind.isTest() or !test_env.keepsTmux(run.environ_map)) continue;
        const root = if (producer.root_module.root_source_file) |path| path.getDisplayName() else producer.name;
        refused.print(b.allocator, "\n  {s} ({s})", .{ step.name, root }) catch @panic("OOM");
    }
    if (refused.items.len != 0) {
        std.process.fatal("build.zig: these steps run a test binary with the developer's tmux environment (TMUX, TMUX_PANE, TMUX_TMPDIR); make each with runTests:{s}", .{refused.items});
    }
}

/// A lab a TLA+ driver builds from a staged copy of `src/`, some copies with
/// planted bugs, so the driver passes the lab's root file in. The lab imports
/// every module fx's own root module imports, so a module added to fx reaches
/// the lab too.
const StagedLab = struct {
    step: []const u8,
    root_option: []const u8,
    exe: []const u8,
    description: []const u8,
};

const staged_labs = [_]StagedLab{
    // The lab of `tests/tla/drivers/talker/driver.ts`.
    .{ .step = "talker-lab", .root_option = "talker-lab-root", .exe = "talker_lab", .description = "the Fast Talker attempts lab" },
    // The lab of `tests/tla/drivers/gateway_charge/walk.ts`.
    .{ .step = "gateway-charge-lab", .root_option = "gateway-charge-lab-root", .exe = "gateway_charge_lab", .description = "the Gateway charge walk lab" },
};

fn addStagedLabs(
    b: *std.Build,
    fx_root: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    for (staged_labs) |staged| {
        const step = b.step(staged.step, b.fmt("Build {s} from -D{s}", .{ staged.description, staged.root_option }));
        const root = b.option(
            std.Build.LazyPath,
            staged.root_option,
            b.fmt("Root file of {s}, in a staged copy of src/", .{staged.description}),
        ) orelse {
            step.dependOn(&b.addFail(b.fmt("{s} needs -D{s}=<staged src>/<lab root>.zig", .{ staged.step, staged.root_option })).step);
            continue;
        };
        const lab = b.addExecutable(.{
            .name = staged.exe,
            .root_module = b.createModule(.{
                .root_source_file = root,
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        for (fx_root.import_table.keys(), fx_root.import_table.values()) |name, module| {
            lab.root_module.addImport(name, module);
        }
        step.dependOn(&b.addInstallArtifact(lab, .{}).step);
    }
}

var cached_cold_blobs: ?*std.Build.Module = null;

fn attachColdBlobs(b: *std.Build, mod: *std.Build.Module) void {
    const cold_blobs = cached_cold_blobs orelse blk: {
        const created = @import("build_cold_blobs.zig").addModule(b);
        cached_cold_blobs = created;
        break :blk created;
    };
    mod.addImport("cold_blobs", cold_blobs);
}

var cached_protocol: ?*std.Build.Module = null;

/// Gives `mod` the module `protocol`, src/protocol/, which fx's files import
/// by name. A module's files can import only files in its own folder, so a
/// file in src/protocol/ that imports one outside it does not build. The
/// module takes its target and options from each root module that imports it.
fn attachProtocol(b: *std.Build, mod: *std.Build.Module) void {
    const protocol = cached_protocol orelse blk: {
        const created = b.createModule(.{
            .root_source_file = b.path("src/protocol/protocol.zig"),
        });
        cached_protocol = created;
        break :blk created;
    };
    mod.addImport("protocol", protocol);
}

var cached_libfx_hooks: ?*std.Build.Module = null;

/// Gives `mod` the module `libfx_hooks`, src/libfx/hooks/, which host code
/// imports by name. A module's files can import only files in its own folder,
/// so a file in src/libfx/hooks/ that imports one outside it does not build.
/// The module takes its target and options from each root module that imports it.
fn attachLibfxHooks(b: *std.Build, mod: *std.Build.Module) void {
    const libfx_hooks = cached_libfx_hooks orelse blk: {
        const created = b.createModule(.{
            .root_source_file = b.path("src/libfx/hooks/hooks.zig"),
        });
        cached_libfx_hooks = created;
        break :blk created;
    };
    mod.addImport("libfx_hooks", libfx_hooks);
}
