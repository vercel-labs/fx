const std = @import("std");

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

    const git_commit = readGitCommit(b);
    const build_number = readBuildNumber(b);
    const app_version = readAppVersion(b);
    const update_channel = b.option(UpdateChannel, "update-channel", "Build update channel (stable or dev)") orelse .stable;

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "git_commit", git_commit);
    build_options.addOption(u32, "build_number", build_number);
    build_options.addOption([]const u8, "app_version", app_version);
    build_options.addOption([]const u8, "update_channel", @tagName(update_channel));
    build_options.addOption(WasmSurface, "wasm_surface", .none);
    // Whether this is a libfx artifact, which leaves out what only the fx
    // binary uses, such as its E2E test controls.
    build_options.addOption(bool, "libfx", false);
    // Whether sessions are saved and resumed. The engine reads it, and
    // src/core/hosts/runtime_profile.zig checks it against the artifact's
    // profile, so the two cannot disagree.
    build_options.addOption(bool, "durable_sessions", true);
    build_options.addOption(bool, "trace_log", true);
    build_options.addOption(bool, "builtin_tools", true);
    // Whether this build runs libfx's ACP kernel (fx-core.wasm and the
    // Node addon). Its switches are then constants, so the branches it
    // never takes are not compiled in. `fx acp` and fx-term.wasm run the
    // full kernel; unit tests set the switches per config
    // (src/core/cli/acp_runner.zig).
    build_options.addOption(bool, "libfx_kernel", false);
    build_options.addOption([]const u8, "google_oauth_client_secret", readGoogleOAuthClientSecret(b));

    // The ACP and sh.fx message types and the JSON-RPC codec, for clients in
    // other repositories that add fx as a Zig dependency. src/protocol/
    // imports only std, so the module needs nothing else
    // (scripts/check-protocol-boundary.sh).
    _ = b.addModule("protocol", .{
        .root_source_file = b.path("src/protocol/protocol.zig"),
    });

    const fuzz_corpora = readFuzzCorpora(b);
    const fuzz_corpus = addFuzzCorpusModule(b, fuzz_corpora);
    // Encodes the fuzz tests' inline seeds the way they read them.
    const fuzz_seed = b.createModule(.{
        .root_source_file = b.path("src/fuzz_seed.zig"),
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
            .strip = optimize != .debug and !sanitize_thread,
            .sanitize_thread = sanitize_thread,
        }),
    });
    exe.root_module.addImport("build_options", build_options.createModule());
    exe.root_module.addImport("fuzz_corpus", fuzz_corpus);
    exe.root_module.addImport("fuzz_seed", fuzz_seed);
    const session_manager = addSessionManager(b, exe.root_module, target, optimize, null, fuzz_corpora);
    session_manager.sanitize_thread = sanitize_thread;

    b.installArtifact(exe);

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
    const run_exe_tests = b.addRunArtifact(exe_tests);
    run_exe_tests.step.dependOn(b.getInstallStep());
    // Tests launch the installed fx binary, and the session boundary test
    // walks the source tree.
    const test_paths = b.addOptions();
    test_paths.addOptionPathUntracked("product_exe", b.graph.path(.install_bin, "fx"));
    test_paths.addOptionPathUntracked("source_root", b.path("src"));
    const test_paths_module = test_paths.createModule();
    exe.root_module.addImport("test_paths", test_paths_module);
    addShared(b, exe.root_module);
    addHooks(b, exe.root_module);
    // The unit tests for the Linux PGSO step that relinks them from
    // transformed code. It builds them position independent: a test there
    // defines the wasm host's `extern "fx"` functions itself, and Zig rejects
    // a library extern in a static executable that is not. `install-test`
    // does not install fx, so the build links only the tests. Run it from the
    // repository root after `zig build` with the same prefix.
    const pgso_tests = b.addTest(.{ .root_module = exe.root_module });
    pgso_tests.pie = true;
    const install_pgso_tests = b.addInstallArtifact(pgso_tests, .{ .dest_sub_path = "fx-test" });
    b.step("install-test", "Install the unit test executable without running it").dependOn(&install_pgso_tests.step);

    // The session manager's own tests, as fx compiles it (no hooks), and the
    // tests of the file system that fills its storage socket.
    const session_manager_test_modules = sessionManagerTestModules(b, target, optimize, null, false, fuzz_corpora);
    const session_manager_tests = b.addTest(.{ .root_module = session_manager_test_modules.session_manager });
    session_manager_tests.root_module.sanitize_thread = sanitize_thread;
    const session_storage_tests = b.addTest(.{ .root_module = session_manager_test_modules.session_storage });
    session_storage_tests.root_module.sanitize_thread = sanitize_thread;

    const run_session_manager_tests = b.addRunArtifact(session_manager_tests);
    const run_session_storage_tests = b.addRunArtifact(session_storage_tests);
    // And with its fault and trace hooks, whose tests fx's build leaves out.
    const session_manager_hook_test_modules = sessionManagerTestModules(b, target, optimize, null, true, fuzz_corpora);
    const session_manager_hook_tests = b.addTest(.{ .root_module = session_manager_hook_test_modules.session_manager });
    session_manager_hook_tests.root_module.sanitize_thread = sanitize_thread;
    const session_storage_hook_tests = b.addTest(.{ .root_module = session_manager_hook_test_modules.session_storage });
    session_storage_hook_tests.root_module.sanitize_thread = sanitize_thread;
    if (sanitize_thread and target.result.os.tag == .linux and
        (target.result.cpu.arch == .x86_64 or target.result.cpu.arch == .aarch64))
    {
        // Lets ThreadSanitizer see pages that `mremap` releases (see the
        // file). fx and its tests reach it through the session manager. Only
        // the session manager modules carry it: each storage module imports
        // its session manager, and each session manager test module imports
        // its storage module, so a second copy would link `mremap` twice.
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
        session_manager_tests.root_module.addObject(tsan_mremap);
        session_manager_hook_tests.root_module.addObject(tsan_mremap);
    }
    const run_session_manager_hook_tests = b.addRunArtifact(session_manager_hook_tests);
    const run_session_storage_hook_tests = b.addRunArtifact(session_storage_hook_tests);
    const session_manager_test_step = b.step("test-session-manager", "Run the session manager's tests");
    session_manager_test_step.dependOn(&run_session_manager_tests.step);
    session_manager_test_step.dependOn(&run_session_storage_tests.step);
    session_manager_test_step.dependOn(&run_session_manager_hook_tests.step);
    session_manager_test_step.dependOn(&run_session_storage_hook_tests.step);

    // The shared module's own tests, with the modules they import. CI's shard
    // 0 passes its fx filters to `zig build test`, so `test` runs every
    // shared test whatever the filters say; `test-shared` takes them.
    const shared_test_module = b.createModule(.{
        .root_source_file = b.path("src/core/shared/shared.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = sanitize_thread,
    });
    addSharedImports(shared_test_module, exe.root_module);
    const shared_tests_all = b.addTest(.{ .root_module = shared_test_module });
    const run_shared_tests_all = b.addRunArtifact(shared_tests_all);
    run_shared_tests_all.step.dependOn(b.getInstallStep());
    const shared_tests = b.addTest(.{ .root_module = shared_test_module, .filters = test_filters });
    const run_shared_tests = b.addRunArtifact(shared_tests);
    run_shared_tests.step.dependOn(b.getInstallStep());
    b.step("test-shared", "Run the shared module's tests").dependOn(&run_shared_tests.step);

    // The hooks engine's own tests, the same way: `test` runs all of them,
    // and `test-hooks` takes the filters.
    const hooks_test_module = b.createModule(.{
        .root_source_file = b.path("src/hooks/hooks.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_thread = sanitize_thread,
    });
    const hooks_tests_all = b.addTest(.{ .root_module = hooks_test_module });
    const run_hooks_tests_all = b.addRunArtifact(hooks_tests_all);
    const hooks_tests = b.addTest(.{ .root_module = hooks_test_module, .filters = test_filters });
    const run_hooks_tests = b.addRunArtifact(hooks_tests);
    b.step("test-hooks", "Run the hooks engine's tests").dependOn(&run_hooks_tests.step);

    const test_fx_step = b.step("test-fx", "Run fx's own unit tests, without the session manager, shared module, hooks engine and fuzz seed tests");
    test_fx_step.dependOn(&run_exe_tests.step);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_session_manager_tests.step);
    test_step.dependOn(&run_session_storage_tests.step);
    test_step.dependOn(&run_session_manager_hook_tests.step);
    test_step.dependOn(&run_session_storage_hook_tests.step);
    test_step.dependOn(&run_shared_tests_all.step);
    test_step.dependOn(&run_hooks_tests_all.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fuzz_seed })).step);

    const fuzz_step = b.step(
        "fuzz",
        "Replay the fuzz targets' saved inputs; add --fuzz=N to search N new inputs",
    );
    const fuzz_target = b.option(
        []const u8,
        "fuzz-target",
        "Run only this fuzz target from " ++ fuzz_registry_path,
    );
    const fuzz_root = b.createModule(.{
        .root_source_file = b.path("src/fuzz_targets.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    fuzz_root.addImport("build_options", build_options.createModule());
    fuzz_root.addImport("fuzz_corpus", fuzz_corpus);
    fuzz_root.addImport("fuzz_seed", fuzz_seed);
    fuzz_root.addImport("session_manager", session_manager);
    fuzz_root.addImport("session_storage", exe.root_module.import_table.get("session_storage").?);
    fuzz_root.addImport("test_paths", test_paths_module);
    addShared(b, fuzz_root);
    addHooks(b, fuzz_root);
    addFuzzStep(b, fuzz_step, fuzz_corpora, fuzz_target, .{
        .fx = fuzz_root,
        .session_manager = session_manager_test_modules.session_manager,
        .shared = shared_test_module,
    });

    if (wasm_surface != .none) {
        addWasmArtifact(b, wasm_surface, git_commit, app_version, update_channel, libfx_symbols);
    }
    if (napi_surface != .none) {
        addNapiArtifact(b, napi_surface, target, git_commit, app_version, update_channel, libfx_symbols);
    }

    // --- file_index search benchmark ---
    const benchmark_exports_mod = b.createModule(.{
        .root_source_file = b.path("src/benchmark_exports.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    benchmark_exports_mod.addImport("build_options", build_options.createModule());
    addShared(b, benchmark_exports_mod);
    addHooks(b, benchmark_exports_mod);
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

    // --- storage socket lab (test-only executable) ---
    // The real session manager over the file system host, with or without a
    // planted storage defect (`tests/tla/drivers/session_manager/storage-socket.test.ts`).
    const storage_socket_lab_modules = sessionManagerTestModules(b, target, optimize, null, true, fuzz_corpora);
    const storage_socket_lab = b.addExecutable(.{
        .name = "storage-socket-lab",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/tla/drivers/session_manager/storage_socket_lab.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    storage_socket_lab.root_module.addImport("session_manager", storage_socket_lab_modules.session_manager);
    storage_socket_lab.root_module.addImport("session_storage", storage_socket_lab_modules.session_storage);
    b.step("storage-socket-lab", "Build the storage socket driver's lab executable")
        .dependOn(&b.addInstallArtifact(storage_socket_lab, .{}).step);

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
    const install_flight_recorder_lab = b.addInstallArtifact(flight_recorder_lab, .{});
    const flight_recorder_lab_step = b.step(
        "flight-recorder-lab",
        "Build the flight recorder test lab executable",
    );
    flight_recorder_lab_step.dependOn(&install_flight_recorder_lab.step);

    const flight_recorder_lab_tests = b.addTest(.{
        .root_module = flight_recorder_lab.root_module,
    });
    const run_flight_recorder_lab_tests = b.addRunArtifact(flight_recorder_lab_tests);
    test_step.dependOn(&run_flight_recorder_lab_tests.step);
    const test_flight_recorder_lab_step = b.step(
        "test-flight-recorder-lab",
        "Run the flight recorder lab tests",
    );
    test_flight_recorder_lab_step.dependOn(&run_flight_recorder_lab_tests.step);

    const run_bench = b.addRunArtifact(file_index_bench);
    run_bench.step.dependOn(&install_bench.step);
    run_bench.addPassthruArgs();
    const run_bench_step = b.step("run-bench-file-index", "Build and run file_index search benchmark");
    run_bench_step.dependOn(&run_bench.step);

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
    const run_ui_activity_bench_tests = b.addRunArtifact(ui_activity_bench_tests);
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
    const run_approval_review_bench_tests = b.addRunArtifact(
        approval_review_bench_tests,
    );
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
        "Emit selected ReleaseSafe LLVM bitcode for PGO/PGSO qualification",
    );
    if (pgso_artifact) |artifact| {
        const selected: *std.Build.Step.Compile = switch (artifact) {
            .fx => exe,
            .file_index => file_index_bench,
            .ui_activity => ui_activity_bench,
            .approval_review => approval_review_bench,
            .unit_tests => pgso_tests,
        };
        const output_name = switch (artifact) {
            .fx => "pgso/fx.bc",
            .file_index => "pgso/file-index.bc",
            .ui_activity => "pgso/ui-activity.bc",
            .approval_review => "pgso/approval-review.bc",
            .unit_tests => "pgso/unit-tests.bc",
        };
        // Zig 0.17.1 writes this bitcode after LLVM's passes. PGSO needs the
        // module before them, so scripts/pgso/pipeline.py runs this compile
        // again with --verbose-llvm-bc (`emit_bitcode`).
        const install_ir = b.addInstallFile(
            selected.getEmittedLlvmBc(),
            output_name,
        );
        pgso_ir_step.dependOn(&install_ir.step);
        // The tests launch the fx installed under this build's prefix.
        if (artifact == .unit_tests) pgso_ir_step.dependOn(b.getInstallStep());
    } else {
        const missing_artifact = b.addFail(
            "pgso-ir requires -Dpgso-artifact",
        );
        pgso_ir_step.dependOn(&missing_artifact.step);
    }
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
    wasm_options.addOption(bool, "durable_sessions", false);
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
    addShared(b, wasm_exe.root_module);
    addHooks(b, wasm_exe.root_module);
    _ = addSessionManager(b, wasm_exe.root_module, wasm_target, .small, true, &.{});

    const install_wasm = b.addInstallArtifact(wasm_exe, .{});
    const wasm_step = b.step(name ++ "-wasm", description);
    wasm_step.dependOn(&install_wasm.step);
    b.getInstallStep().dependOn(&install_wasm.step);
}

fn addNapiArtifact(
    b: *std.Build,
    surface: NapiSurface,
    target: std.Build.ResolvedTarget,
    git_commit: []const u8,
    app_version: []const u8,
    update_channel: UpdateChannel,
    keep_symbols: bool,
) void {
    const napi_options = b.addOptions();
    napi_options.addOption([]const u8, "git_commit", git_commit);
    napi_options.addOption([]const u8, "app_version", app_version);
    napi_options.addOption([]const u8, "update_channel", @tagName(update_channel));
    napi_options.addOption(NapiSurface, "napi_surface", surface);
    napi_options.addOption(bool, "libfx", true);
    napi_options.addOption(bool, "durable_sessions", true);
    // The addon starts with `minimal_kernel`, so startup never calls
    // `configureFromEnv` and nothing sets a log file
    // (`sdk/tests/test-native-core-misuse.mjs` holds that). The trace log
    // would only add its formatting at every call site.
    napi_options.addOption(bool, "trace_log", false);
    // libfx agents run only the host's tools, so the addon leaves fx's out.
    napi_options.addOption(bool, "builtin_tools", false);
    napi_options.addOption(bool, "libfx_kernel", true);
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
            .optimize = .safe,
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
            .strip = !keep_symbols,
        }),
    });
    lib.root_module.addImport("build_options", napi_options.createModule());
    addShared(b, lib.root_module);
    addHooks(b, lib.root_module);
    _ = addSessionManager(b, lib.root_module, target, .safe, null, &.{});
    const node_include = b.option(
        []const u8,
        "node-include-dir",
        "Directory containing node_api.h for the N-API addon",
    ) orelse discoverNodeIncludeDir(b);
    const node_api = b.addTranslateC(.{
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ node_include, "node_api.h" }) },
        .target = target,
        .optimize = .safe,
    });
    node_api.addSystemIncludePath(.{ .cwd_relative = node_include });
    lib.root_module.addImport("node_api", node_api.createModule());
    lib.linker_allow_shlib_undefined = true;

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
/// saved inputs travel in those options as `fuzz_corpus_<target>`. The
/// importer also gets `session_storage`, the file system that fills the
/// session manager's storage socket.
/// Gives `importer` the `shared` module (src/core/shared/shared.zig), the
/// helpers that the engine, the host and the screen all use. `importer` is
/// an artifact's root module, or the one module its src/ files live in, so
/// each artifact gets one instance, and state such as the theme's
/// `current()` exists once in it. Zig refuses an artifact whose files sit in
/// two instances ("file exists in modules"). The module's code options are
/// left unset, so it takes its importer's: target, optimize mode, strip,
/// single-threaded, frame pointers and the rest.
fn addShared(b: *std.Build, importer: *std.Build.Module) void {
    const module = b.createModule(.{ .root_source_file = b.path("src/core/shared/shared.zig") });
    addSharedImports(module, importer);
    importer.addImport("shared", module);
}

/// Gives `importer` the hooks engine (src/hooks/hooks.zig) as the named module
/// `hooks`, one instance per artifact, as `addShared` does. Its files import
/// only `std` and each other (scripts/check-hooks-boundary.sh), so it needs no
/// imports, and its code options are its importer's.
fn addHooks(b: *std.Build, importer: *std.Build.Module) void {
    importer.addImport("hooks", b.createModule(.{ .root_source_file = b.path("src/hooks/hooks.zig") }));
}

/// Gives the shared module the named modules its files import, from `from`
/// where it has them. Only their tests import fuzz_corpus, fuzz_seed and
/// test_paths, so the WebAssembly and addon roots need only build_options.
fn addSharedImports(module: *std.Build.Module, from: *std.Build.Module) void {
    for ([_][]const u8{ "build_options", "fuzz_corpus", "fuzz_seed", "test_paths" }) |name| {
        if (from.import_table.get(name)) |dependency| module.addImport(name, dependency);
    }
}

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
    importer.addImport("session_storage", sessionStorageModule(b, module, target, optimize, single_threaded));
    return module;
}

/// The file system under the session manager's storage socket
/// (`src/libfx/session_manager/storage_socket.zig`). It imports the session
/// manager for the socket's types and shares its options, so both agree on
/// `hooks`. The session manager itself never imports it outside its own
/// test builds: it reaches storage only through the socket.
fn sessionStorageModule(
    b: *std.Build,
    session_manager: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    single_threaded: ?bool,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/core/session_storage/session_storage.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .single_threaded = single_threaded,
    });
    module.addImport("session_manager", session_manager);
    module.addImport("build_options", session_manager.import_table.get("build_options").?);
    return module;
}

const SessionManagerTestModules = struct {
    session_manager: *std.Build.Module,
    session_storage: *std.Build.Module,
};

/// The session manager and its file system for their own test builds. Only
/// here does the session manager import `session_storage`, which its tests
/// fill the storage socket with.
fn sessionManagerTestModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    single_threaded: ?bool,
    hooks: bool,
    fuzz_corpora: []const FuzzCorpus,
) SessionManagerTestModules {
    const session_manager = sessionManagerModule(b, target, optimize, single_threaded, hooks, fuzz_corpora);
    const session_storage = sessionStorageModule(b, session_manager, target, optimize, single_threaded);
    session_manager.addImport("session_storage", session_storage);
    return .{ .session_manager = session_manager, .session_storage = session_storage };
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
    options.addOptionPathUntracked("src_dir", b.path("src/libfx/session_manager"));
    for (fuzz_corpora) |corpus| {
        if (corpus.target.module != .session_manager) continue;
        options.addOption(
            []const []const u8,
            b.fmt("fuzz_corpus_{s}", .{corpus.target.name}),
            corpus.inputs,
        );
    }
    const module = b.createModule(.{
        .root_source_file = b.path("src/libfx/session_manager/api.zig"),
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

fn readAppVersion(b: *std.Build) []const u8 {
    b.dependOnFileContents(b.path("src/main.zig"));
    const main_path = b.pathJoin(&.{ b.root.sub_path, "src/main.zig" });
    const bytes = b.root.root_dir.handle.readFileAlloc(b.graph.io, main_path, b.allocator, .limited(1024 * 1024)) catch
        @panic("could not read src/main.zig to resolve app version");
    defer b.allocator.free(bytes);

    const prefix = "pub const version = \"";
    const start = (std.mem.find(u8, bytes, prefix) orelse
        @panic("could not find pub const version in src/main.zig")) + prefix.len;
    const end_rel = std.mem.findScalar(u8, bytes[start..], '"') orelse
        @panic("could not parse pub const version in src/main.zig");
    return b.allocator.dupe(u8, bytes[start .. start + end_rel]) catch
        @panic("could not allocate app version");
}

const fuzz_registry_path = "tests/fuzz/targets.json";
const fuzz_corpus_dir = "tests/fuzz/corpus";
/// A saved input this large is almost certainly a mistake, such as a build
/// artifact copied into a corpus folder.
const max_fuzz_input_bytes = 1024 * 1024;

const FuzzModule = enum { fx, session_manager, shared };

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
    shared: *std.Build.Module,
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
/// and shared module fuzz target, named after the target.
fn addFuzzCorpusModule(b: *std.Build, corpora: []const FuzzCorpus) *std.Build.Module {
    const options = b.addOptions();
    for (corpora) |corpus| {
        if (corpus.target.module == .session_manager) continue;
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
    var shared_filters: std.ArrayList([]const u8) = .empty;
    for (corpora) |corpus| {
        if (selected) |name| {
            if (!std.mem.eql(u8, name, corpus.target.name)) continue;
        }
        const filters = switch (corpus.target.module) {
            .fx => &fx_filters,
            .session_manager => &session_manager_filters,
            .shared => &shared_filters,
        };
        filters.append(b.allocator, corpus.target.@"test") catch |err|
            std.process.fatal("could not select the fuzz tests: {t}", .{err});
    }
    if (fx_filters.items.len == 0 and session_manager_filters.items.len == 0 and shared_filters.items.len == 0) {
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
        .{ .name = "fuzz-shared", .root = roots.shared, .filters = shared_filters.items },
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
        step.dependOn(&b.addRunArtifact(tests).step);
    }
}
