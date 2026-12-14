const std = @import("std");
const flate = std.compress.flate;

pub const theme_names = [_][]const u8{
    "geist",
    "breadbin",
    "dotmatrix",
    "beige",
};

const review_data_marker = "{{REVIEW_DATA}}";

const Span = struct {
    offset: u32,
    len: u32,
};

pub fn addModule(b: *std.Build) *std.Build.Module {
    const wf = b.addWriteFiles();
    var generated: std.Io.Writer.Allocating = .init(b.allocator);
    const w = &generated.writer;

    w.writeAll(
        \\pub const Span = struct {
        \\    offset: u32,
        \\    len: u32,
        \\};
        \\
    ) catch @panic("OOM");

    emitThemesPack(b, wf, w);
    emitReviewPolicy(b, wf, w);
    emitPack(b, wf, w, "shell_capture", &.{
        "src/core/terminal/capture_zsh_script.txt",
        "src/core/terminal/capture_bash_script.txt",
    });
    emitPack(b, wf, w, "completion_scripts", &.{
        "src/core/cli/completion_bash_template.txt",
        "src/core/cli/completion_zsh_template.txt",
        "src/core/cli/completion_fish_template.txt",
    });
    emitPack(b, wf, w, "browser_callback", &.{
        "src/core/auth/callback_logo_shapes.txt",
        "src/core/auth/callback_page_template.txt",
    });
    emitPack(b, wf, w, "sandbox_helper", &.{
        "src/core/sandbox/helper.sh",
    });
    emitPack(b, wf, w, "sandbox_provider_template", &.{
        "src/core/sandbox/provider_template.sh",
    });

    const root_file = wf.add("cold_blobs.zig", generated.written());
    return b.createModule(.{
        .root_source_file = root_file,
    });
}

fn emitThemesPack(b: *std.Build, wf: *std.Build.Step.WriteFile, w: *std.Io.Writer) void {
    var raw: std.ArrayList(u8) = .empty;
    var spans: [theme_names.len * 2]Span = undefined;
    var slot: usize = 0;

    for (theme_names) |name| {
        for ([_][]const u8{ "dark", "light" }) |mode| {
            const rel = b.fmt("src/core/shared/themes/{s}-{s}.json", .{ name, mode });
            const json = readProjectFile(b, rel);
            const start: u32 = @intCast(raw.items.len);
            appendWithoutJsonSpace(b.allocator, &raw, json);
            spans[slot] = .{
                .offset = start,
                .len = @intCast(raw.items.len - start),
            };
            slot += 1;
        }
    }

    const compressed = compressRawDeflate(b.allocator, raw.items);
    _ = wf.add("themes.deflate", compressed);

    w.print(
        \\pub const themes_compressed = @embedFile("themes.deflate");
        \\pub const themes_raw_len: usize = {d};
        \\pub const themes_spans = [_]Span{{
        \\
    , .{raw.items.len}) catch @panic("OOM");
    for (spans) |span| {
        w.print("    .{{ .offset = {d}, .len = {d} }},\n", .{ span.offset, span.len }) catch @panic("OOM");
    }
    w.writeAll("};\n") catch @panic("OOM");
    w.writeAll(
        \\pub fn themeIndex(comptime name: []const u8) u8 {
        \\    const names = [_][]const u8{ "geist", "breadbin", "dotmatrix", "beige" };
        \\    inline for (names, 0..) |entry, idx| {
        \\        if (comptime eql(name, entry)) return @intCast(idx);
        \\    }
        \\    @compileError("unknown shipped theme: " ++ name);
        \\}
        \\fn eql(comptime a: []const u8, comptime b: []const u8) bool {
        \\    if (a.len != b.len) return false;
        \\    for (a, b) |ca, cb| if (ca != cb) return false;
        \\    return true;
        \\}
        \\
    ) catch @panic("OOM");
}

fn emitReviewPolicy(b: *std.Build, wf: *std.Build.Step.WriteFile, w: *std.Io.Writer) void {
    const raw = readProjectFile(b, "src/core/permissions/review_policy_template.txt");
    const marker_index = std.mem.find(u8, raw, review_data_marker) orelse
        @panic("review_policy_template.txt is missing its review-data marker");
    if (std.mem.find(u8, raw[marker_index + review_data_marker.len ..], review_data_marker) != null) {
        @panic("review_policy_template.txt repeats its review-data marker");
    }
    const compressed = compressRawDeflate(b.allocator, raw);
    _ = wf.add("review_policy.deflate", compressed);
    w.print(
        \\pub const review_policy_compressed = @embedFile("review_policy.deflate");
        \\pub const review_policy_raw_len: usize = {d};
        \\pub const review_policy_marker_index: usize = {d};
        \\
    , .{ raw.len, marker_index }) catch @panic("OOM");
}

fn emitSingleFile(
    b: *std.Build,
    wf: *std.Build.Step.WriteFile,
    w: *std.Io.Writer,
    comptime name: []const u8,
    rel_path: []const u8,
) void {
    const raw = readProjectFile(b, rel_path);
    const compressed = compressRawDeflate(b.allocator, raw);
    _ = wf.add(name ++ ".deflate", compressed);
    w.print(
        \\pub const {s}_compressed = @embedFile("{s}.deflate");
        \\pub const {s}_raw_len: usize = {d};
        \\
    , .{ name, name, name, raw.len }) catch @panic("OOM");
}

fn emitPack(
    b: *std.Build,
    wf: *std.Build.Step.WriteFile,
    w: *std.Io.Writer,
    comptime name: []const u8,
    rel_paths: []const []const u8,
) void {
    var raw: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(Span) = .empty;
    for (rel_paths) |rel_path| {
        const bytes = readProjectFile(b, rel_path);
        const start: u32 = @intCast(raw.items.len);
        raw.appendSlice(b.allocator, bytes) catch @panic("OOM");
        spans.append(b.allocator, .{
            .offset = start,
            .len = @intCast(bytes.len),
        }) catch @panic("OOM");
    }
    const compressed = compressRawDeflate(b.allocator, raw.items);
    _ = wf.add(name ++ ".deflate", compressed);
    w.print(
        \\pub const {s}_compressed = @embedFile("{s}.deflate");
        \\pub const {s}_raw_len: usize = {d};
        \\pub const {s}_spans = [_]Span{{
        \\
    , .{ name, name, name, raw.items.len, name }) catch @panic("OOM");
    for (spans.items) |span| {
        w.print("    .{{ .offset = {d}, .len = {d} }},\n", .{ span.offset, span.len }) catch @panic("OOM");
    }
    w.writeAll("};\n") catch @panic("OOM");
}

fn readProjectFile(b: *std.Build, rel_path: []const u8) []const u8 {
    b.dependOnFileContents(b.path(rel_path));
    const full_path = b.pathJoin(&.{ b.root.sub_path, rel_path });
    return b.root.root_dir.handle.readFileAlloc(
        b.graph.io,
        full_path,
        b.allocator,
        .limited(4 * 1024 * 1024),
    ) catch |err| std.debug.panic("could not read {s}: {t}", .{ rel_path, err });
}

fn appendWithoutJsonSpace(alloc: std.mem.Allocator, out: *std.ArrayList(u8), json: []const u8) void {
    var in_string = false;
    var escaped = false;
    for (json) |byte| {
        if (in_string) {
            out.append(alloc, byte) catch @panic("OOM");
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                in_string = false;
            }
        } else if (!std.ascii.isWhitespace(byte)) {
            out.append(alloc, byte) catch @panic("OOM");
            if (byte == '"') in_string = true;
        }
    }
}

fn compressRawDeflate(alloc: std.mem.Allocator, input: []const u8) []u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    out.ensureUnusedCapacity(64) catch @panic("OOM");
    const window = alloc.alloc(u8, flate.max_window_len) catch @panic("OOM");
    defer alloc.free(window);
    const comp = alloc.create(flate.Compress) catch @panic("OOM");
    defer alloc.destroy(comp);
    comp.* = flate.Compress.init(&out.writer, window, .raw, .best) catch @panic("flate init failed");
    comp.writer.writeAll(input) catch @panic("flate write failed");
    comp.finish() catch @panic("flate finish failed");
    return out.toOwnedSlice() catch @panic("OOM");
}
