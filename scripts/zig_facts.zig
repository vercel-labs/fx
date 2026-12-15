//! Facts about Zig files, read with Zig's own parser, for the repository's
//! Python checks. scripts/zig_facts.py builds and runs it:
//!
//!     zig run scripts/zig_facts.zig -- ROOT LIST OUTPUT [--code] [--calls] [--strings] [--lookups] [--names]
//!
//! LIST holds the paths of the files to read, relative to ROOT, each ended
//! by a NUL byte. OUTPUT gets one JSON line for each path, in the same
//! order. Every name, path, and text in it is the exact bytes as hex, so a
//! byte that is not UTF-8 reaches the check as it is:
//!
//!     {"path": HEX, "error": HEX or null,
//!      "imports": [[LINE, HEX], ...],      each @import and its decoded path
//!      "tests": [[FIRST, LAST, NAME], ...], each top-level test: its lines,
//!                                          and its name as Zig names it,
//!                                          HEX, or null for an unnamed test
//!      "tests_start": START or null,     the byte the first one starts at
//!      "test_bytes": [[START, END], ...],  each top-level test's bytes, from
//!                                          its first byte to the byte after
//!                                          its last token
//!      "globals": [[LINE, START], ...],    each container-level var
//!      "eql": [[LINE, IN_TEST, [VALUE, ...]], ...],
//!      "decls": [[FIRST, LAST, TEST, PUB, HEX or null], ...],
//!      "const_strings": [[LINE, PUB, NAME, TEXT], ...],
//!      "uses": [[LINE, HEX], ...],
//!      "starts": [[LINE, IN_TEST, FUNCTION, TESTING, [PART, ...]], ...],
//!      "fields": [[LINE, IN_TEST, [NAME, ...]], ...],    each @field call
//!      "switches": [[LINE, IN_TEST, [NAME, ...]], ...],  each switch
//!      "calls": [[LINE, FN, CALLEE, [ARG, ...], START], ...],  only with --calls
//!      "functions": [[FIRST, LAST, HEX], ...],          only with --calls
//!      "names": [[START, NAME, [OBJECT, ...]], ...],    only with --names
//!      "fn_spans": [[START, END, LINE, NAME, IN_TEST], ...], only with --names
//!      "bindings": [[NAME, START, END, KIND, WRAPPED, IN_TEST], ...], only with --names
//!      "code": HEX,                        only with --code
//!      "strings": HEX,                     only with --strings
//!      "lookups": COUNT}                   only with --lookups
//!
//! `eql` holds each call of std.mem.eql, through any name the file gives
//! std, std.mem, or std.mem.eql, with each value its arguments name: every
//! name, field, string, and import inside them, resolved through the
//! constants and variables in scope at that point, as
//! ["import", PATH, FIELD...], ["str", BYTES], or ["other"]. A name reads
//! as the value it is declared with: a var given a value later, a value from
//! a labeled block or a function call, or a chain of names that names
//! itself reads as ["other"]; a chain of any other length is read whole,
//! through parentheses and `comptime`, and each name of it once for the
//! whole file, whichever fact reads it first.
//!
//! `globals` holds each container-level var, in source order, with its line
//! and START, the byte its declaration starts at.
//!
//! `decls` holds each top-level declaration, in source order: its first and
//! last lines, whether it is a test and whether code outside the file can
//! reach it, as `pub` or `export` (1 or 0), and the name it declares, or null
//! for a test or a `comptime` block. `uses` holds each name the parser reads
//! as a reference to something in scope, and that a top-level declaration of
//! this file declares, with its line, in no order. A field's or a
//! declaration's own name, an enum value, and a name after a dot are not
//! references. A quoted name, such as `@"wait"`, is held as Zig reads it, so
//! it is the same name as `wait`.
//!
//! `const_strings` holds each top-level `const` whose value Zig reads as a
//! string, in source order: the line it starts on, whether it is `pub` (1 or
//! 0), its name as `decls` holds it, and its text, with escapes and a
//! multiline string decoded, read through the constants it names as `eql`
//! reads them, each constant of a chain once for the whole file. Its type,
//! and any comment between its tokens, do not change what it holds. A value
//! Zig builds, such as with `++` or a branch, is not held, nor is a
//! `comptime` value, which Zig rejects at container level, or a `var`'s,
//! which Zig rejects in a constant there.
//!
//! `calls` holds every call, in source order: the line of its first token,
//! the name of the innermost function it is in ("" outside one), and its
//! callee and each argument as their tokens joined, without the spaces and
//! comments between them, each cut to its first 256 bytes, and the byte its
//! first token starts at. A call that zig fmt splits over several lines is
//! one call. `functions` holds every
//! named function, in source order: its first and last lines and its name.
//!
//! `starts` holds each call that starts a process (`startsProcess`): a std
//! spawn, run, exec, or fork, named through any constants as `eql` reads
//! them, with the name of the innermost function it is in (null when none),
//! whether an argument names something in std.testing, and the call's path.
//!
//! `fields` holds each @field call, in source order: the line of its first
//! token, whether that token is in a top-level test (1 or 0), and each
//! field name its second argument can give (`fieldNames`): a string with
//! its escapes decoded, either branch of an `if` or side of an `orelse` or
//! a `catch`, the parts of `++` joined, and a constant bound to any of
//! these, each as HEX; none for any other argument. `switches` holds each
//! switch, in source order: the line of its first token, whether that token
//! is in a top-level test, and each name its operand can end in
//! (`operandNames`): a field's name, such as `sink` in
//! `app.session().sink`, or a plain name, through `try`, `comptime`, `.*`,
//! `.?`, parentheses, either branch of an `if`, and either side of an
//! `orelse` or a `catch`, each as HEX; none for any other operand, such as
//! a call. A call or an operand that zig fmt splits over lines, or that
//! holds a comment, is one. A chain of branches, constants, or `++` of any
//! length, nested either way, is read whole. Each node of one argument's
//! branches is read once, and each `++` once in a file, so constants that
//! name each other end the walk, and each `++` gives the same names
//! whichever call reads it first. A joined name longer than
//! `max_name_bytes` is no name. A file with a `++` that can give more than
//! `max_joined` distinct names, or whose joins build more than
//! `max_joined_bytes`, has an error: a name past a limit is never dropped
//! from a result that reads as whole.
//!
//! `code` is the file with every comment, doc comment, string, char literal,
//! and multiline string line blanked to spaces, and its line breaks kept.
//! `strings` is its other side for strings: the file with everything but
//! its strings and multiline string lines blanked, comments too.
//!
//! `lookups` is how many times the file's names were looked up in their
//! scope, for the tests, which hold it to a bound: each name at most twice.
//! `names` holds each name in the file as Zig reads it, by START, the byte
//! it starts at, in that order: each identifier, a quoted one such as
//! `@"open"` decoded, and, at its `@field` token, each name an @field call
//! can give, as `fields` reads them. OBJECT is each name of what the name
//! is a field of: `a` for `b` in `a.b`, and for `@field(x, "b")` each name
//! `x` ends in, a plain name, a field's name, or an @field call's names,
//! read through parentheses, `comptime`, and each side of an `if`,
//! `orelse`, or `catch`, each name once; none for any other name.
//! `fn_spans` holds each function, a member's too, by START: its bytes from
//! START to END, the byte after its last token, the line and the name of
//! its name, and whether a test holds it (1 or 0). `bindings` holds each
//! `const` or `var` with a value, by START: its name, its value's bytes and
//! KIND, both read through parentheses, `comptime`, and `@as(T, x)`, which
//! gives `x`: its node's tag such as `field_access` or, for a builtin call,
//! the builtin's name such as `@field`; whether parentheses or `comptime`
//! wrap the value anywhere on the way to it, also inside `@as` (1 or 0); and
//! whether a test holds it. A test here is any `test` block, a member's too.
//!
//! A file that Zig cannot parse, or whose @import path Zig rejects, has an
//! error and no other facts, as does a path that is not a regular file,
//! such as a named pipe, which a read would wait on forever.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const usage = "usage: zig run scripts/zig_facts.zig -- ROOT LIST OUTPUT [--code] [--calls] [--strings] [--lookups] [--names]\n";

/// Which facts beyond the default ones a run reports.
const Wanted = struct {
    code: bool = false,
    calls: bool = false,
    strings: bool = false,
    lookups: bool = false,
    names: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var wanted: Wanted = .{};
    var flags_known = args.len >= 4;
    if (flags_known) for (args[4..]) |flag| {
        if (std.mem.eql(u8, flag, "--code")) {
            wanted.code = true;
        } else if (std.mem.eql(u8, flag, "--calls")) {
            wanted.calls = true;
        } else if (std.mem.eql(u8, flag, "--strings")) {
            wanted.strings = true;
        } else if (std.mem.eql(u8, flag, "--lookups")) {
            wanted.lookups = true;
        } else if (std.mem.eql(u8, flag, "--names")) {
            wanted.names = true;
        } else flags_known = false;
    };
    if (!flags_known) {
        var stderr_buffer: [256]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
        try stderr.interface.writeAll(usage);
        try stderr.interface.flush();
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    var root = try cwd.openDir(io, args[1], .{});
    defer root.close(io);
    const list = try cwd.readFileAlloc(io, args[2], arena, .limited(max_file_bytes));
    var file = try cwd.createFile(io, args[3], .{});
    defer file.close(io);
    var buffer: [1 << 16]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    const out = &file_writer.interface;

    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var paths = std.mem.splitScalar(u8, list, 0);
    while (paths.next()) |path| {
        if (path.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        const gpa = scratch.allocator();
        const source = readRegular(io, root, path, gpa) catch |err| {
            const message = switch (err) {
                error.NotRegularFile => "is not a regular file",
                else => try gpa.print("cannot be read: {s}", .{@errorName(err)}),
            };
            try writeError(out, path, message);
            continue;
        };
        try writeFacts(gpa, out, path, source, wanted);
    }
    try out.flush();
}

/// The largest file the tool reads.
const max_file_bytes = 1 << 30;

/// The bytes of the regular file `path` under `root`, NUL-ended. Anything
/// else, such as a named pipe that a read would wait on forever, is refused
/// before it is opened. Caller owns the bytes.
fn readRegular(io: std.Io, root: std.Io.Dir, path: []const u8, gpa: Allocator) ![:0]u8 {
    if ((try root.statFile(io, path, .{})).kind != .file) return error.NotRegularFile;
    return root.readFileAllocOptions(io, path, gpa, .limited(max_file_bytes), .of(u8), 0);
}

/// A name in scope from token `first` to token `last`, its value, and
/// whether a `const` declares it, not a `var`.
const Decl = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    value: Ast.Node.OptionalIndex,
    is_const: bool,
};

/// What a name, field, string, or import in an argument stands for.
const Value = union(enum) {
    /// An import's path, then each field read from it.
    import: []const []const u8,
    str: []const u8,
    other,
};

/// One top-level test: its first and last tokens, and its name token, a
/// string literal or an identifier, or null for an unnamed test.
const Test = struct { first: Ast.TokenIndex, last: Ast.TokenIndex, name: ?Ast.TokenIndex };

/// One parsed file. Every allocation is the caller's arena's.
const Source = struct {
    gpa: Allocator,
    tree: Ast,
    line_starts: []const u32,
    resolving: *ResolveLists,
    /// Each declared name, with every declaration of it.
    decls: std.StringHashMapUnmanaged(std.ArrayList(Decl)) = .empty,
    /// The top-level test blocks.
    tests: std.ArrayList(Test) = .empty,

    fn line(source: *const Source, token: Ast.TokenIndex) u32 {
        const offset = source.tree.tokenStart(token);
        // The last line start at or before the token.
        var low: usize = 0;
        var high: usize = source.line_starts.len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (source.line_starts[middle] <= offset) low = middle else high = middle;
        }
        return @intCast(low + 1);
    }

    /// The name an identifier token spells: `@"tb"` is `tb`.
    fn name(source: *const Source, token: Ast.TokenIndex) Allocator.Error![]const u8 {
        const slice = source.tree.tokenSlice(token);
        if (slice.len < 2 or slice[0] != '@') return slice;
        return std.zig.string_literal.parseAlloc(source.gpa, slice[1..]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Zig rejects the quoted name when it compiles the file; read it as written.
            error.InvalidLiteral => slice,
        };
    }

    /// The name a test's name token gives it, as Zig names the test: a
    /// string's text with its escapes decoded, or an identifier's name. A
    /// string Zig rejects, which fails the build, reads as written between
    /// its quotes.
    fn testName(source: *const Source, token: Ast.TokenIndex) Allocator.Error![]const u8 {
        if (source.tree.tokenTag(token) != .string_literal) return source.name(token);
        const slice = source.tree.tokenSlice(token);
        return std.zig.string_literal.parseAlloc(source.gpa, slice) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => slice[1 .. slice.len - 1],
        };
    }

    /// Declares the name after `mut_token`, the `const` or `var` of its
    /// declaration.
    fn declare(source: *Source, mut_token: Ast.TokenIndex, first: Ast.TokenIndex, last: Ast.TokenIndex, value: Ast.Node.OptionalIndex) Allocator.Error!void {
        const entry = try source.decls.getOrPut(source.gpa, try source.name(mut_token + 1));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(source.gpa, .{
            .first = first,
            .last = last,
            .value = value,
            .is_const = source.tree.tokenTag(mut_token) == .keyword_const,
        });
    }

    /// The declaration that `name` at `token` refers to: of the ones in
    /// scope there, the innermost, which starts last.
    fn lookup(source: *const Source, name_text: []const u8, token: Ast.TokenIndex) ?Decl {
        source.resolving.lookups += 1;
        const decls = source.decls.get(name_text) orelse return null;
        var found: ?Decl = null;
        for (decls.items) |decl| {
            if (decl.first <= token and token <= decl.last and (found == null or decl.first > found.?.first)) found = decl;
        }
        return found;
    }

    fn inTest(source: *const Source, token: Ast.TokenIndex) bool {
        for (source.tests.items) |found| {
            if (found.first <= token and token <= found.last) return true;
        }
        return false;
    }

    /// The value the name `name_node` stands for: the first value its chain
    /// of constants reaches, through parentheses and `comptime`, that is not
    /// a name, or null when a name on the way has no declaration or value,
    /// or the chain names itself. `resolving.ends` keeps each name's end, so
    /// a chain is read once for the whole file, whichever fact reads it first.
    fn nameEnd(source: *const Source, name_node: Ast.Node.Index) Allocator.Error!?Ast.Node.Index {
        const tree = &source.tree;
        const ends = &source.resolving.ends;
        const walked = &source.resolving.walked;
        walked.clearRetainingCapacity();
        var next = name_node;
        const end: ?Ast.Node.Index = while (true) {
            const node = withoutComptime(tree, next);
            if (tree.nodeTag(node) != .identifier) break node;
            const entry = try ends.getOrPut(source.gpa, node);
            // A name read before, or one this chain already holds.
            if (entry.found_existing) break entry.value_ptr.*;
            entry.value_ptr.* = null;
            try walked.append(source.gpa, node);
            const token = tree.nodeMainToken(node);
            const decl = source.lookup(try source.name(token), token) orelse break null;
            next = decl.value.unwrap() orelse break null;
        };
        for (walked.items) |node| try ends.put(source.gpa, node, end);
        return end;
    }

    /// The value `written` names, through parentheses, `comptime`, and the
    /// constants in scope (`nameEnd`), with the fields read on the way. It
    /// is read in a loop, and each node once, so a chain of constants of any
    /// length is read whole and one that names itself reads as `.other`. An
    /// `.import`'s list is valid until the next call; the names in it stay.
    fn resolve(source: *const Source, written: Ast.Node.Index) Allocator.Error!Value {
        const tree = &source.tree;
        const seen = &source.resolving.seen;
        // The fields read on the way, the last one read first: `a.b.c` is c, b.
        const fields = &source.resolving.fields;
        seen.clearRetainingCapacity();
        fields.clearRetainingCapacity();
        var next = written;
        const path = while (true) {
            const node = withoutComptime(tree, next);
            if ((try seen.getOrPut(source.gpa, node)).found_existing) return .other;
            switch (tree.nodeTag(node)) {
                .identifier => next = (try source.nameEnd(node)) orelse return .other,
                .field_access => {
                    const object, const field = tree.nodeData(node).node_and_token;
                    try fields.append(source.gpa, try source.name(field));
                    next = object;
                },
                .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return .other;
                    break (try source.importText(node)) orelse return .other;
                },
                .string_literal => {
                    if (fields.items.len > 0) return .other;
                    const text = std.zig.string_literal.parseAlloc(source.gpa, tree.tokenSlice(tree.nodeMainToken(node))) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidLiteral => return .other,
                    };
                    return .{ .str = text };
                },
                .multiline_string_literal => {
                    if (fields.items.len > 0) return .other;
                    return .{ .str = try multilineText(source, node) };
                },
                else => return .other,
            }
        };
        const parts = &source.resolving.parts;
        parts.clearRetainingCapacity();
        try parts.ensureTotalCapacity(source.gpa, fields.items.len + 1);
        parts.appendAssumeCapacity(path);
        var n = fields.items.len;
        while (n > 0) {
            n -= 1;
            parts.appendAssumeCapacity(fields.items[n]);
        }
        return .{ .import = parts.items };
    }

    /// The path of the @import call `node`, or null when Zig rejects it,
    /// decoded once for the file (`resolving.imports`): every value read
    /// through an import reads its path.
    fn importText(source: *const Source, node: Ast.Node.Index) Allocator.Error!?[]const u8 {
        const entry = try source.resolving.imports.getOrPut(source.gpa, node);
        if (entry.found_existing) return entry.value_ptr.*;
        // writeFacts gave the file an error for an @import Zig rejects
        // before any value is read.
        entry.value_ptr.* = importPath(source, node) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotOneString, error.BadEscape => null,
        };
        return entry.value_ptr.*;
    }
};

/// What one file's names are read with: where each name read so far ends
/// (`Source.nameEnd`), each import path decoded so far
/// (`Source.importText`), and how many lookups the file took, kept for the
/// whole file; and the lists `Source.resolve` and `Source.nameEnd` clear
/// for each name, so a file that names many values does not keep one of
/// each.
const ResolveLists = struct {
    ends: std.AutoHashMapUnmanaged(Ast.Node.Index, ?Ast.Node.Index) = .empty,
    imports: std.AutoHashMapUnmanaged(Ast.Node.Index, ?[]const u8) = .empty,
    lookups: usize = 0,
    seen: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty,
    fields: std.ArrayList([]const u8) = .empty,
    walked: std.ArrayList(Ast.Node.Index) = .empty,
    parts: std.ArrayList([]const u8) = .empty,
};

/// `node` without the parentheses around it: `((x))` is `x`. Every place
/// that reads what kind of expression a value is reads it through this.
fn ungrouped(tree: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
    var inner = node;
    while (tree.nodeTag(inner) == .grouped_expression) inner = tree.nodeData(inner).node_and_token[0];
    return inner;
}

const ImportError = error{ OutOfMemory, NotOneString, BadEscape };

/// The decoded path of the @import call `node`, or null when the call is
/// some other builtin.
fn importPath(source: *const Source, node: Ast.Node.Index) ImportError!?[]const u8 {
    const tree = &source.tree;
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return null;
    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, node) orelse return null;
    if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return error.NotOneString;
    return std.zig.string_literal.parseAlloc(source.gpa, tree.tokenSlice(tree.nodeMainToken(params[0]))) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidLiteral => error.BadEscape,
    };
}

/// The text of a multiline string, as AstGen reads it: each line after its
/// `\\`, joined by line feeds.
fn multilineText(source: *const Source, node: Ast.Node.Index) Allocator.Error![]const u8 {
    const tree = &source.tree;
    const first, const last = tree.nodeData(node).token_and_token;
    var text: std.ArrayList(u8) = .empty;
    var token = first;
    while (token <= last) : (token += 1) {
        if (token != first) try text.append(source.gpa, '\n');
        try text.appendSlice(source.gpa, tree.tokenSlice(token)[2..]);
    }
    return text.items;
}

/// Declares each `const` or `var` that the destructuring statement `node`
/// names, in scope up to token `last`, with the element of the value it
/// takes: the one at its place in a list `.{ a, b }`, through parentheses
/// and `comptime`, that has one element for each, and none otherwise, which
/// reads as other.
fn declareDestructure(source: *Source, node: Ast.Node.Index, last: Ast.TokenIndex) Allocator.Error!void {
    const tree = &source.tree;
    const destructure = tree.assignDestructure(node);
    const variables = destructure.ast.variables;
    var buffer: [2]Ast.Node.Index = undefined;
    const elements: []const Ast.Node.Index = if (tree.fullArrayInit(&buffer, withoutComptime(tree, destructure.ast.value_expr))) |list| list.ast.elements else &.{};
    for (variables, 0..) |variable, index| {
        const decl = tree.fullVarDecl(variable) orelse continue;
        const value: Ast.Node.OptionalIndex = if (elements.len == variables.len) elements[index].toOptional() else .none;
        try source.declare(decl.ast.mut_token, decl.ast.mut_token, last, value);
    }
}

fn isBuiltinCall(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => true,
        else => false,
    };
}

fn isValue(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .identifier, .field_access, .string_literal, .multiline_string_literal => true,
        else => isBuiltinCall(tag),
    };
}

fn nodeAt(i: usize) Ast.Node.Index {
    return @fromBackingInt(@as(u32, @intCast(i)));
}

fn writeFacts(gpa: Allocator, out: *Writer, path: []const u8, text: [:0]const u8, wanted: Wanted) !void {
    var resolving: ResolveLists = .{};
    var source: Source = .{
        .gpa = gpa,
        .resolving = &resolving,
        .tree = try Ast.parse(gpa, text, .{ .mode = .zig }),
        .line_starts = try lineStarts(gpa, text),
    };
    const tree = &source.tree;
    if (tree.errors.len > 0) {
        var message: Writer.Allocating = .init(gpa);
        const first = tree.errors[0];
        try message.writer.print("Zig cannot parse it: line {d}: ", .{source.line(first.token)});
        try tree.renderError(first, &message.writer);
        return writeError(out, path, message.written());
    }
    const node_count = tree.nodes.len;
    const last_token: Ast.TokenIndex = @intCast(tree.tokens.len - 1);

    // Each @import, decoded as Zig decodes it.
    var imports: std.ArrayList(struct { u32, []const u8 }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        if (!isBuiltinCall(tree.nodeTag(node))) continue;
        const target = importPath(&source, node) catch |err| {
            const line_number = source.line(tree.nodeMainToken(node));
            const message = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotOneString => try gpa.print("Zig rejects the @import on line {d}: it takes one string literal", .{line_number}),
                error.BadEscape => try gpa.print("Zig rejects the @import on line {d}: its path has an escape that is not valid", .{line_number}),
            };
            return writeError(out, path, message);
        } orelse continue;
        try imports.append(gpa, .{ source.line(tree.nodeMainToken(node)), target });
    }
    // Imports in source order: the parser stores nodes in no such order.
    std.mem.sort(struct { u32, []const u8 }, imports.items, {}, struct {
        fn lessThan(_: void, a: struct { u32, []const u8 }, b: struct { u32, []const u8 }) bool {
            return a[0] < b[0];
        }
    }.lessThan);

    // Every declaration with the tokens it is in scope for: a container's
    // in all of its container, a block's from itself to the block's end.
    var globals: std.ArrayList(struct { u32, u32 }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, node)) |container| {
            const first: Ast.TokenIndex = if (tree.nodeTag(node) == .root) 0 else tree.firstToken(node);
            const last = if (tree.nodeTag(node) == .root) last_token else tree.lastToken(node);
            for (container.ast.members) |member| {
                const decl = tree.fullVarDecl(member) orelse continue;
                try source.declare(decl.ast.mut_token, first, last, decl.ast.init_node);
                if (std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token), "var")) {
                    try globals.append(gpa, .{ source.line(decl.firstToken()), tree.tokenStart(decl.firstToken()) });
                }
            }
        } else if (tree.blockStatements(&buffer, node)) |statements| {
            const last = tree.lastToken(node);
            for (statements) |statement| {
                if (tree.fullVarDecl(statement)) |decl| {
                    try source.declare(decl.ast.mut_token, decl.ast.mut_token, last, decl.ast.init_node);
                } else if (tree.nodeTag(statement) == .assign_destructure) {
                    try declareDestructure(&source, statement, last);
                }
            }
        }
    }
    std.mem.sort(struct { u32, u32 }, globals.items, {}, struct {
        fn lessThan(_: void, a: struct { u32, u32 }, b: struct { u32, u32 }) bool {
            return a[1] < b[1];
        }
    }.lessThan);

    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) == .test_decl) try source.tests.append(gpa, .{
            .first = tree.firstToken(decl),
            .last = tree.lastToken(decl),
            .name = tree.nodeData(decl).opt_token_and_node[0].unwrap(),
        });
    }

    // The nodes that can name a value, by their main token, so the ones in
    // an argument are found by its token span.
    var values: std.ArrayList(struct { Ast.TokenIndex, Ast.Node.Index }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        if (isValue(tree.nodeTag(node))) try values.append(gpa, .{ tree.nodeMainToken(node), node });
    }
    std.mem.sort(struct { Ast.TokenIndex, Ast.Node.Index }, values.items, {}, struct {
        fn lessThan(_: void, a: struct { Ast.TokenIndex, Ast.Node.Index }, b: struct { Ast.TokenIndex, Ast.Node.Index }) bool {
            return a[0] < b[0];
        }
    }.lessThan);

    const fields = fieldFacts(&source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyNames => return writeError(out, path, try gpa.print("a ++ in its @field names can give more than {d} names", .{max_joined})),
        error.TooManyBytes => return writeError(out, path, try gpa.print("its @field names join to more than {d} bytes", .{max_joined_bytes})),
    };

    try out.writeAll("{\"path\":");
    try writeHex(out, path);
    try out.writeAll(",\"error\":null,\"imports\":[");
    for (imports.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        try out.print("[{d},", .{entry[0]});
        try writeHex(out, entry[1]);
        try out.writeByte(']');
    }
    try out.writeAll("],\"tests\":[");
    for (source.tests.items, 0..) |found, n| {
        if (n > 0) try out.writeByte(',');
        try out.print("[{d},{d},", .{ source.line(found.first), source.line(found.last) });
        if (found.name) |name| try writeHex(out, try source.testName(name)) else try out.writeAll("null");
        try out.writeByte(']');
    }
    try out.writeAll("],\"tests_start\":");
    if (source.tests.items.len > 0) {
        try out.print("{d}", .{tree.tokenStart(source.tests.items[0].first)});
    } else {
        try out.writeAll("null");
    }
    try out.writeAll(",\"test_bytes\":[");
    for (source.tests.items, 0..) |found, n| {
        if (n > 0) try out.writeByte(',');
        const end = tree.tokenStart(found.last) + tree.tokenSlice(found.last).len;
        try out.print("[{d},{d}]", .{ tree.tokenStart(found.first), end });
    }
    try out.writeByte(']');
    try out.writeAll(",\"globals\":[");
    for (globals.items, 0..) |global, n| {
        if (n > 0) try out.writeByte(',');
        try out.print("[{d},{d}]", .{ global[0], global[1] });
    }
    try out.writeAll("],\"eql\":[");
    var calls: std.ArrayList(struct { u32, Ast.Node.Index }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        if (!isMemEql(try source.resolve(call.ast.fn_expr))) continue;
        try calls.append(gpa, .{ source.line(tree.firstToken(node)), node });
    }
    sortByLine(calls.items);
    for (calls.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        const node = entry[1];
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        try out.print("[{d},{d},[", .{ entry[0], @intFromBool(source.inTest(tree.nodeMainToken(node))) });
        var written: usize = 0;
        for (call.ast.params) |param| {
            const low = tree.firstToken(param);
            const high = tree.lastToken(param);
            var at = lowerBound(values.items, low);
            while (at < values.items.len and values.items[at][0] <= high) : (at += 1) {
                if (written > 0) try out.writeByte(',');
                written += 1;
                try writeValue(out, try source.resolve(values.items[at][1]));
            }
        }
        try out.writeAll("]]");
    }
    try out.writeAll("],\"decls\":[");
    var top_names: std.StringHashMapUnmanaged(void) = .empty;
    for (tree.rootDecls(), 0..) |decl, n| {
        if (n > 0) try out.writeByte(',');
        const named = declName(tree, decl);
        try out.print("[{d},{d},{d},{d},", .{
            source.line(tree.firstToken(decl)),
            source.line(tree.lastToken(decl)),
            @intFromBool(tree.nodeTag(decl) == .test_decl),
            @intFromBool(named.public),
        });
        if (named.token) |token| {
            // `@"wait"` and `wait` are one name, as Zig reads them.
            const name = try source.name(token);
            try writeHex(out, name);
            try top_names.put(gpa, name, {});
        } else {
            try out.writeAll("null");
        }
        try out.writeByte(']');
    }
    // In an enum or a union, a field written as a bare name, such as
    // `enum { idle, wait }`, parses as the field's type, but it names the
    // field, as AstGen reads it (`full.ContainerField.convertToNonTupleLike`).
    var field_names: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        var buffer: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, node) orelse continue;
        if (tree.nodeTag(node) == .root) continue;
        switch (tree.tokenTag(container.ast.main_token)) {
            .keyword_enum, .keyword_union => {},
            else => continue,
        }
        for (container.ast.members) |member| {
            const field = tree.fullContainerField(member) orelse continue;
            if (!field.ast.tuple_like) continue;
            const type_expr = field.ast.type_expr.unwrap() orelse continue;
            if (tree.nodeTag(type_expr) == .identifier) try field_names.put(gpa, type_expr, {});
        }
    }
    try out.writeAll("],\"const_strings\":[");
    try writeConstStrings(out, &source);
    try out.writeAll("],\"uses\":[");
    var uses: usize = 0;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        if (tree.nodeTag(node) != .identifier or field_names.contains(node)) continue;
        const token = tree.nodeMainToken(node);
        const name = try source.name(token);
        if (!top_names.contains(name)) continue;
        if (uses > 0) try out.writeByte(',');
        uses += 1;
        try out.print("[{d},", .{source.line(token)});
        try writeHex(out, name);
        try out.writeByte(']');
    }
    try out.writeByte(']');
    try writeStarts(gpa, out, &source);
    try writeFields(out, fields);
    try writeSwitches(gpa, out, &source);
    if (wanted.calls) try writeCalls(gpa, out, &source);
    if (wanted.names) try writeNameFacts(gpa, out, &source, fields);
    if (wanted.code) {
        try out.writeAll(",\"code\":");
        try writeHex(out, try codeView(gpa, text));
    }
    if (wanted.strings) {
        try out.writeAll(",\"strings\":");
        try writeHex(out, try stringsView(gpa, text));
    }
    if (wanted.lookups) try out.print(",\"lookups\":{d}", .{resolving.lookups});
    try out.writeAll("}\n");
}

/// The name token of a top-level declaration and whether code outside the
/// file can reach it: it is `pub`, or `export` gives it to the linker. No
/// token for a test or a `comptime` block.
fn declName(tree: *const Ast, decl: Ast.Node.Index) struct { token: ?Ast.TokenIndex, public: bool } {
    if (tree.fullVarDecl(decl)) |var_decl| return .{
        .token = var_decl.ast.mut_token + 1,
        .public = var_decl.visib_token != null or isExport(tree, var_decl.extern_export_token),
    };
    var buffer: [1]Ast.Node.Index = undefined;
    if (tree.fullFnProto(&buffer, decl)) |proto| return .{
        .token = proto.name_token,
        .public = proto.visib_token != null or isExport(tree, proto.extern_export_inline_token),
    };
    return .{ .token = null, .public = false };
}

/// Writes the items of `const_strings`: each top-level `const` whose value
/// Zig reads as a string, as the file's comment says.
fn writeConstStrings(out: *Writer, source: *const Source) !void {
    const tree = &source.tree;
    var known: std.AutoHashMapUnmanaged(Ast.Node.Index, ?[]const u8) = .empty;
    var walked: std.ArrayList(Ast.Node.Index) = .empty;
    var written: usize = 0;
    for (tree.rootDecls()) |decl| {
        const var_decl = tree.fullVarDecl(decl) orelse continue;
        if (tree.tokenTag(var_decl.ast.mut_token) != .keyword_const) continue;
        const value = var_decl.ast.init_node.unwrap() orelse continue;
        const text = (try constText(source, &known, &walked, value)) orelse continue;
        if (written > 0) try out.writeByte(',');
        written += 1;
        try out.print("[{d},{d},", .{ source.line(tree.firstToken(decl)), @intFromBool(var_decl.visib_token != null) });
        try writeHex(out, try source.name(var_decl.ast.mut_token + 1));
        try out.writeByte(',');
        try writeHex(out, text);
        try out.writeByte(']');
    }
}

/// The text a top-level const's value gives as a string, or null: a string
/// or multiline string, read through the constants it names. `known` holds
/// each value node read so far in the file and its text, so the constants
/// of a chain are each read once for the whole file, not once for every
/// constant that names the chain. A chain that names itself reads as null,
/// as do a `comptime` value, which Zig rejects at container level, a
/// `var`, which Zig rejects in a constant there, and any other value, such
/// as a field or an import, which is never a string. `walked` is the
/// caller's list for the nodes of one chain, cleared here.
fn constText(source: *const Source, known: *std.AutoHashMapUnmanaged(Ast.Node.Index, ?[]const u8), walked: *std.ArrayList(Ast.Node.Index), value: Ast.Node.Index) Allocator.Error!?[]const u8 {
    const tree = &source.tree;
    walked.clearRetainingCapacity();
    var next = value;
    const text: ?[]const u8 = while (true) {
        const node = ungrouped(tree, next);
        const entry = try known.getOrPut(source.gpa, node);
        // A node read in an earlier chain, or one this chain already holds.
        if (entry.found_existing) break entry.value_ptr.*;
        entry.value_ptr.* = null;
        try walked.append(source.gpa, node);
        switch (tree.nodeTag(node)) {
            .identifier => {
                const token = tree.nodeMainToken(node);
                const decl = source.lookup(try source.name(token), token) orelse break null;
                if (!decl.is_const) break null;
                next = decl.value.unwrap() orelse break null;
            },
            .string_literal, .multiline_string_literal => break switch (try source.resolve(node)) {
                .str => |found| found,
                .import, .other => null,
            },
            else => break null,
        }
    };
    for (walked.items) |node| try known.put(source.gpa, node, text);
    return text;
}

fn isExport(tree: *const Ast, token: ?Ast.TokenIndex) bool {
    return if (token) |at| tree.tokenTag(at) == .keyword_export else false;
}

/// How many bytes of a callee or an argument `calls` keeps.
const max_call_text_bytes = 256;

/// Writes `,"calls":[...]`: every call in source order, with the function
/// it is in, its callee, and its arguments, as the file's comment says.
fn writeCalls(gpa: Allocator, out: *Writer, source: *const Source) !void {
    const tree = &source.tree;
    // Each function's name and token span, so a call finds the innermost.
    const Function = struct { first: Ast.TokenIndex, last: Ast.TokenIndex, name: []const u8 };
    var functions: std.ArrayList(Function) = .empty;
    var calls: std.ArrayList(struct { u32, Ast.Node.Index }) = .empty;
    for (0..tree.nodes.len) |i| {
        const node = nodeAt(i);
        if (tree.nodeTag(node) == .fn_decl) {
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, node) orelse continue;
            const name_token = proto.name_token orelse continue;
            try functions.append(gpa, .{ .first = tree.firstToken(node), .last = tree.lastToken(node), .name = try source.name(name_token) });
            continue;
        }
        var buffer: [1]Ast.Node.Index = undefined;
        if (tree.fullCall(&buffer, node) == null) continue;
        try calls.append(gpa, .{ source.line(tree.firstToken(node)), node });
    }
    sortByLine(calls.items);
    try out.writeAll(",\"calls\":[");
    // Each call's text is written at once, so one buffer serves them all.
    var text: std.ArrayList(u8) = .empty;
    for (calls.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        const node = entry[1];
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        const at = tree.firstToken(node);
        var inside: ?Function = null;
        for (functions.items) |function| {
            if (function.first > at or function.last < at) continue;
            if (inside == null or function.first > inside.?.first) inside = function;
        }
        try out.print("[{d},", .{entry[0]});
        try writeHex(out, if (inside) |function| function.name else "");
        try out.writeByte(',');
        try writeHex(out, try tokenText(gpa, tree, call.ast.fn_expr, &text));
        try out.writeAll(",[");
        for (call.ast.params, 0..) |param, k| {
            if (k > 0) try out.writeByte(',');
            try writeHex(out, try tokenText(gpa, tree, param, &text));
        }
        try out.print("],{d}]", .{tree.tokenStart(at)});
    }
    try out.writeAll("],\"functions\":[");
    for (functions.items, 0..) |function, n| {
        if (n > 0) try out.writeByte(',');
        try out.print("[{d},{d},", .{ source.line(function.first), source.line(function.last) });
        try writeHex(out, function.name);
        try out.writeByte(']');
    }
    try out.writeByte(']');
}

/// Writes `"starts"`: each call that starts a process, through any name the
/// file gives std or the function, as [LINE, IN_TEST, FUNCTION, TESTING,
/// [PART, ...]]: the innermost function it is in (null at container level),
/// whether an argument names something in std.testing, and the call's path.
fn writeStarts(gpa: Allocator, out: *Writer, source: *const Source) !void {
    const tree = &source.tree;
    const node_count = tree.nodes.len;
    // Each function body's tokens, with the function's name token.
    var functions: std.ArrayList(struct { Ast.TokenIndex, Ast.TokenIndex, Ast.TokenIndex }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        if (tree.nodeTag(node) != .fn_decl) continue;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, node) orelse continue;
        const name_token = proto.name_token orelse continue;
        _, const body = tree.nodeData(node).node_and_node;
        try functions.append(gpa, .{ tree.firstToken(body), tree.lastToken(body), name_token });
    }
    var starts: std.ArrayList(struct { u32, Ast.Node.Index, []const []const u8 }) = .empty;
    for (0..node_count) |i| {
        const node = nodeAt(i);
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        const parts = switch (try source.resolve(call.ast.fn_expr)) {
            .import => |parts| parts,
            else => continue,
        };
        if (!startsProcess(parts)) continue;
        // resolve's list is valid until its next call; a start keeps a copy.
        try starts.append(gpa, .{ source.line(tree.firstToken(node)), node, try gpa.dupe([]const u8, parts) });
    }
    std.mem.sort(struct { u32, Ast.Node.Index, []const []const u8 }, starts.items, {}, struct {
        fn lessThan(_: void, a: struct { u32, Ast.Node.Index, []const []const u8 }, b: struct { u32, Ast.Node.Index, []const []const u8 }) bool {
            return a[0] < b[0];
        }
    }.lessThan);
    try out.writeAll(",\"starts\":[");
    for (starts.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        const node = entry[1];
        const token = tree.nodeMainToken(node);
        try out.print("[{d},{d},", .{ entry[0], @intFromBool(source.inTest(token)) });
        // The innermost function: of the bodies that hold the call, the one
        // that starts last.
        var inner: ?struct { Ast.TokenIndex, Ast.TokenIndex } = null;
        for (functions.items) |function| {
            if (function[0] <= token and token <= function[1] and (inner == null or function[0] > inner.?[0])) inner = .{ function[0], function[2] };
        }
        if (inner) |function| try writeHex(out, try source.name(function[1])) else try out.writeAll("null");
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        var testing = false;
        for (call.ast.params) |param| {
            switch (try source.resolve(param)) {
                .import => |parts| if (parts.len >= 2 and std.mem.eql(u8, parts[0], "std") and std.mem.eql(u8, parts[1], "testing")) {
                    testing = true;
                },
                else => {},
            }
        }
        try out.print(",{d},[", .{@intFromBool(testing)});
        for (entry[2], 0..) |part, k| {
            if (k > 0) try out.writeByte(',');
            try writeHex(out, part);
        }
        try out.writeAll("]]");
    }
    try out.writeByte(']');
}

/// One @field call: the line of its first token, whether that token is in
/// a top-level test, and the field names its second argument can give.
const FieldFact = struct { line: u32, in_test: bool, names: []const []const u8, node: Ast.Node.Index };

/// Each @field call in source order, as the file's comment says.
fn fieldFacts(source: *const Source) FieldError![]const FieldFact {
    const tree = &source.tree;
    var fields: std.ArrayList(struct { u32, Ast.Node.Index }) = .empty;
    for (0..tree.nodes.len) |i| {
        const node = nodeAt(i);
        if (!isBuiltinCall(tree.nodeTag(node))) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@field")) continue;
        try fields.append(source.gpa, .{ source.line(tree.firstToken(node)), node });
    }
    sortByLine(fields.items);
    var walk: FieldWalk = .{ .source = source };
    const facts = try source.gpa.alloc(FieldFact, fields.items.len);
    for (fields.items, facts) |entry, *fact| {
        var buffer: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, entry[1]).?;
        var names: std.ArrayList([]const u8) = .empty;
        if (params.len == 2) try fieldNames(&walk, params[1], &names);
        fact.* = .{ .line = entry[0], .in_test = source.inTest(tree.firstToken(entry[1])), .names = names.items, .node = entry[1] };
    }
    return facts;
}

/// Writes `,"fields":[...]` from `fieldFacts`.
fn writeFields(out: *Writer, fields: []const FieldFact) Writer.Error!void {
    try out.writeAll(",\"fields\":[");
    for (fields, 0..) |fact, n| {
        if (n > 0) try out.writeByte(',');
        try out.print("[{d},{d},", .{ fact.line, @intFromBool(fact.in_test) });
        try writeNames(out, fact.names);
        try out.writeByte(']');
    }
    try out.writeByte(']');
}

/// Writes `,"switches":[...]`: each switch and the name its operand ends
/// in, as the file's comment says.
fn writeSwitches(gpa: Allocator, out: *Writer, source: *const Source) !void {
    const tree = &source.tree;
    var switches: std.ArrayList(struct { u32, Ast.Node.Index }) = .empty;
    for (0..tree.nodes.len) |i| {
        const node = nodeAt(i);
        if (tree.fullSwitch(node) == null) continue;
        try switches.append(gpa, .{ source.line(tree.firstToken(node)), node });
    }
    sortByLine(switches.items);
    try out.writeAll(",\"switches\":[");
    // Cleared for each switch, so a file of many switches keeps one of each.
    var names: std.ArrayList([]const u8) = .empty;
    var pending: std.ArrayList(Ast.Node.Index) = .empty;
    for (switches.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        names.clearRetainingCapacity();
        try operandNames(source, tree.fullSwitch(entry[1]).?.ast.condition, &pending, &names);
        try out.print("[{d},{d},", .{ entry[0], @intFromBool(source.inTest(tree.firstToken(entry[1]))) });
        try writeNames(out, names.items);
        try out.writeByte(']');
    }
    try out.writeByte(']');
}

/// One name of `names`: the byte it starts at, the name, and the names of
/// what it is a field of.
const NameAt = struct { start: u32, name: []const u8, objects: []const []const u8 };

/// Writes `,"names":[...],"fn_spans":[...],"bindings":[...]`, as the file's
/// comment says. `fields` holds each @field call's names.
fn writeNameFacts(gpa: Allocator, out: *Writer, source: *const Source, fields: []const FieldFact) !void {
    const tree = &source.tree;
    var field_names: std.AutoHashMapUnmanaged(Ast.Node.Index, []const []const u8) = .empty;
    for (fields) |fact| try field_names.put(gpa, fact.node, fact.names);
    // The object of each field's name token: `a` for `b` in `a.b`.
    var objects: std.AutoHashMapUnmanaged(Ast.TokenIndex, Ast.Node.Index) = .empty;
    var tests: std.ArrayList([2]Ast.TokenIndex) = .empty;
    for (0..tree.nodes.len) |i| {
        const node = nodeAt(i);
        switch (tree.nodeTag(node)) {
            .field_access => {
                const object, const field = tree.nodeData(node).node_and_token;
                try objects.put(gpa, field, object);
            },
            .test_decl => try tests.append(gpa, .{ tree.firstToken(node), tree.lastToken(node) }),
            else => {},
        }
    }

    var names: std.ArrayList(NameAt) = .empty;
    // objectNames' work list, cleared at each object, so a file of many
    // objects keeps one.
    var pending: std.ArrayList(Ast.Node.Index) = .empty;
    for (0..tree.tokens.len) |index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (tree.tokenTag(token) != .identifier) continue;
        const of: []const []const u8 = if (objects.get(token)) |object| try objectNames(source, &field_names, &pending, object) else &.{};
        try names.append(gpa, .{ .start = tree.tokenStart(token), .name = try source.name(token), .objects = of });
    }
    for (fields) |fact| {
        var buffer: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, fact.node).?;
        const of: []const []const u8 = if (params.len == 2) try objectNames(source, &field_names, &pending, params[0]) else &.{};
        const start = tree.tokenStart(tree.nodeMainToken(fact.node));
        for (fact.names) |name| try names.append(gpa, .{ .start = start, .name = name, .objects = of });
    }
    std.mem.sort(NameAt, names.items, {}, struct {
        fn lessThan(_: void, a: NameAt, b: NameAt) bool {
            return a.start < b.start;
        }
    }.lessThan);
    try out.writeAll(",\"names\":[");
    for (names.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        try out.print("[{d},", .{entry.start});
        try writeHex(out, entry.name);
        try out.writeByte(',');
        try writeNames(out, entry.objects);
        try out.writeByte(']');
    }

    var spans: std.ArrayList(struct { u32, Ast.Node.Index }) = .empty;
    var bindings: std.ArrayList(struct { u32, Ast.Node.Index }) = .empty;
    for (0..tree.nodes.len) |i| {
        const node = nodeAt(i);
        if (tree.nodeTag(node) == .fn_decl) {
            try spans.append(gpa, .{ tree.tokenStart(tree.firstToken(node)), node });
        } else if (tree.fullVarDecl(node)) |decl| {
            if (decl.ast.init_node != .none) try bindings.append(gpa, .{ tree.tokenStart(tree.firstToken(node)), node });
        }
    }
    sortByLine(spans.items);
    sortByLine(bindings.items);
    try out.writeAll("],\"fn_spans\":[");
    var written: usize = 0;
    for (spans.items) |entry| {
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, entry[1]) orelse continue;
        const name_token = proto.name_token orelse continue;
        if (written > 0) try out.writeByte(',');
        written += 1;
        try out.print("[{d},{d},{d},", .{ entry[0], tokenEnd(tree, tree.lastToken(entry[1])), source.line(name_token) });
        try writeHex(out, try source.name(name_token));
        try out.print(",{d}]", .{@intFromBool(inAnyTest(tests.items, tree.firstToken(entry[1])))});
    }
    try out.writeAll("],\"bindings\":[");
    for (bindings.items, 0..) |entry, n| {
        if (n > 0) try out.writeByte(',');
        const decl = tree.fullVarDecl(entry[1]).?;
        const as_written = decl.ast.init_node.unwrap().?;
        const value, const wrapped = bindingValue(tree, as_written);
        try out.writeByte('[');
        try writeHex(out, try source.name(decl.ast.mut_token + 1));
        try out.print(",{d},{d},", .{ tree.tokenStart(tree.firstToken(value)), tokenEnd(tree, tree.lastToken(value)) });
        const tag = tree.nodeTag(value);
        try writeHex(out, if (isBuiltinCall(tag)) tree.tokenSlice(tree.nodeMainToken(value)) else @tagName(tag));
        try out.print(",{d},{d}]", .{ @intFromBool(wrapped), @intFromBool(inAnyTest(tests.items, tree.firstToken(entry[1]))) });
    }
    try out.writeByte(']');
}

/// Each name `node`, the object of a field, ends in: a plain name, a
/// field's name, or an @field call's names, through parentheses,
/// `comptime`, and each side of an `if`, `orelse`, or `catch`, as
/// `operandNames` reads them; none for anything else. `pending` is the
/// caller's work list, cleared here.
fn objectNames(
    source: *const Source,
    field_names: *const std.AutoHashMapUnmanaged(Ast.Node.Index, []const []const u8),
    pending: *std.ArrayList(Ast.Node.Index),
    node: Ast.Node.Index,
) Allocator.Error![]const []const u8 {
    const tree = &source.tree;
    const gpa = source.gpa;
    var names: std.ArrayList([]const u8) = .empty;
    pending.clearRetainingCapacity();
    var next: ?Ast.Node.Index = node;
    while (next) |at| : (next = pending.pop()) {
        const inner = withoutComptime(tree, at);
        switch (tree.nodeTag(inner)) {
            .identifier => try appendNewName(gpa, &names, try source.name(tree.nodeMainToken(inner))),
            .field_access => try appendNewName(gpa, &names, try source.name(tree.nodeData(inner).node_and_token[1])),
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                for (field_names.get(inner) orelse &.{}) |name| try appendNewName(gpa, &names, name);
            },
            .@"orelse", .@"catch" => {
                const left, const right = tree.nodeData(inner).node_and_node;
                try pending.appendSlice(gpa, &.{ right, left });
            },
            .@"if", .if_simple => {
                const branches = tree.fullIf(inner).?.ast;
                if (branches.else_expr.unwrap()) |other| try pending.append(gpa, other);
                try pending.append(gpa, branches.then_expr);
            },
            else => {},
        }
    }
    return names.toOwnedSlice(gpa);
}

/// Appends `name` to `names` unless it is there.
fn appendNewName(gpa: Allocator, names: *std.ArrayList([]const u8), name: []const u8) Allocator.Error!void {
    for (names.items) |have| {
        if (std.mem.eql(u8, have, name)) return;
    }
    try names.append(gpa, name);
}

/// A binding's value as `bindings` reads it: through parentheses,
/// `comptime`, and `@as(T, x)`, which gives `x`; and whether parentheses
/// or `comptime` wrap it anywhere on the way, such as inside the `@as`.
fn bindingValue(tree: *const Ast, node: Ast.Node.Index) struct { Ast.Node.Index, bool } {
    var inner = withoutComptime(tree, node);
    var wrapped = inner != node;
    while (isBuiltinCall(tree.nodeTag(inner)) and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(inner)), "@as")) {
        var buffer: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, inner) orelse break;
        if (params.len != 2) break;
        inner = withoutComptime(tree, params[1]);
        if (inner != params[1]) wrapped = true;
    }
    return .{ inner, wrapped };
}

/// The byte after `token`.
fn tokenEnd(tree: *const Ast, token: Ast.TokenIndex) u32 {
    return tree.tokenStart(token) + @as(u32, @intCast(tree.tokenSlice(token).len));
}

/// Whether one of `tests`, each a test's first and last tokens, holds `token`.
fn inAnyTest(tests: []const [2]Ast.TokenIndex, token: Ast.TokenIndex) bool {
    for (tests) |range| if (range[0] <= token and token <= range[1]) return true;
    return false;
}

/// The most distinct joined names one `++` can give. Each part can give
/// several names, so the joined names of a long `++` could grow without end.
/// A file with a `++` that can give more has an error, since the names it
/// would drop could hold the one a rule looks for.
const max_joined = 256;

/// The longest joined name a `++` keeps. A join only makes a name longer,
/// and no field is this long, so a longer name can never become one. The
/// boundary tests check that every field name a rule looks for is shorter.
const max_name_bytes = 1024;

/// The most bytes the `++` joins of one file build: each name a join tries
/// counts its bytes and one more, and a name too long to keep counts one.
/// A graph of `++` whose names grow at each step could build without end,
/// so a file that needs more has an error: the check neither stalls on it
/// nor misses a name in it.
const max_joined_bytes = 16 << 20;

const FieldError = Allocator.Error || error{ TooManyNames, TooManyBytes };

/// What `fieldNames` keeps for one file: the names of each `++` it read, so
/// a `++` that many constants share is read once, and the bytes its joins
/// built.
const FieldWalk = struct {
    source: *const Source,
    joins: std.AutoHashMapUnmanaged(Ast.Node.Index, []const []const u8) = .empty,
    built: usize = 0,
    /// `fieldLeaves`' own lists, cleared for each walk, so a file of many
    /// calls does not keep one of each.
    seen: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty,
    pending: std.ArrayList(Ast.Node.Index) = .empty,
    /// The other walks' lists, each cleared where it is used, for the same
    /// reason: `fieldNames`' leaves, which it reads while `joinedNames`
    /// runs; the leaves of one part for `startVisit` and `partNames`, which
    /// never run inside each other; `joinedParts`' result and work list;
    /// `partNames`' result and its seen names; and the seen names of a
    /// `joinOnce` part and of a `readCycle` member.
    field_leaves: std.ArrayList(Ast.Node.Index) = .empty,
    part_leaves: std.ArrayList(Ast.Node.Index) = .empty,
    parts: std.ArrayList(Ast.Node.Index) = .empty,
    parts_pending: std.ArrayList(Ast.Node.Index) = .empty,
    values: std.ArrayList([]const u8) = .empty,
    value_seen: std.StringHashMapUnmanaged(void) = .empty,
    join_seen: std.StringHashMapUnmanaged(void) = .empty,
    cycle_seen: std.StringHashMapUnmanaged(void) = .empty,
    /// `joinedNames`' numbers, open and unread `++`, and visits, which
    /// Tarjan's algorithm keeps for one root; `joinOnce`'s text and the two
    /// lists it builds the names of each part in by turns; and the names a
    /// `readCycle` pass adds to a member.
    join_number: std.AutoHashMapUnmanaged(Ast.Node.Index, u32) = .empty,
    join_open: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty,
    join_unread: std.ArrayList(Ast.Node.Index) = .empty,
    join_visits: std.ArrayList(JoinVisit) = .empty,
    join_text: std.ArrayList(u8) = .empty,
    join_turns: [2]std.ArrayList([]const u8) = .{ .empty, .empty },
    cycle_added: std.ArrayList([]const u8) = .empty,
    /// The `++` each visit's parts name, one stack for every visit of a
    /// root, each visit's at the end while it is read (`JoinVisit.next_start`).
    join_next: std.ArrayList(Ast.Node.Index) = .empty,
    /// One copy of each name the `++` of the cycle being read gave, so a
    /// name joined again in a later pass is not copied again; cleared for
    /// each cycle. Outside a cycle each `++` is read once.
    cycle_names: std.StringHashMapUnmanaged(void) = .empty,
    in_cycle: bool = false,
};

/// `node` without its parentheses and a `comptime` before it.
fn withoutComptime(tree: *const Ast, node: Ast.Node.Index) Ast.Node.Index {
    var inner = ungrouped(tree, node);
    while (tree.nodeTag(inner) == .@"comptime") inner = ungrouped(tree, tree.nodeData(inner).node);
    return inner;
}

/// Appends to `names` each field name `node` can give, as the file's
/// comment says.
fn fieldNames(walk: *FieldWalk, node: Ast.Node.Index, names: *std.ArrayList([]const u8)) FieldError!void {
    const source = walk.source;
    const leaves = &walk.field_leaves;
    leaves.clearRetainingCapacity();
    try fieldLeaves(walk, node, leaves);
    for (leaves.items) |leaf| {
        if (source.tree.nodeTag(leaf) == .array_cat) {
            try names.appendSlice(source.gpa, try joinedNames(walk, leaf));
        } else if (try leafText(source, leaf)) |text| try names.append(source.gpa, text);
    }
}

/// Appends to `leaves`, in source order, each value `node` can be that is
/// not a branch: through parentheses, `comptime`, either branch of an `if`,
/// either side of an `orelse` or a `catch`, and the constants they name.
/// Each node is read once, so constants that name each other end the walk,
/// and each branch is read however many constants the ones before it name.
/// A name's chain of constants is read once for the whole file (`nameEnd`).
fn fieldLeaves(walk: *FieldWalk, node: Ast.Node.Index, leaves: *std.ArrayList(Ast.Node.Index)) Allocator.Error!void {
    const source = walk.source;
    const tree = &source.tree;
    const seen = &walk.seen;
    const pending = &walk.pending;
    seen.clearRetainingCapacity();
    pending.clearRetainingCapacity();
    try pending.append(source.gpa, node);
    while (pending.pop()) |next| {
        const inner = withoutComptime(tree, next);
        if ((try seen.getOrPut(source.gpa, inner)).found_existing) continue;
        switch (tree.nodeTag(inner)) {
            .@"orelse", .@"catch" => {
                const left, const right = tree.nodeData(inner).node_and_node;
                try pending.appendSlice(source.gpa, &.{ right, left });
            },
            .@"if", .if_simple => {
                const branches = tree.fullIf(inner).?.ast;
                if (branches.else_expr.unwrap()) |other| try pending.append(source.gpa, other);
                try pending.append(source.gpa, branches.then_expr);
            },
            .identifier => try pending.append(source.gpa, (try source.nameEnd(inner)) orelse continue),
            else => try leaves.append(source.gpa, inner),
        }
    }
}

/// The string a leaf of `fieldLeaves` is, if it is one.
fn leafText(source: *const Source, leaf: Ast.Node.Index) Allocator.Error!?[]const u8 {
    return switch (try source.resolve(leaf)) {
        .str => |text| text,
        else => null,
    };
}

/// The parts of the `++` chain `node` in order: `(a ++ b) ++ (c ++ d)` is
/// a, b, c, d. It is taken apart in a loop, nested either way, so its length
/// and its nesting have no limit. The result is valid until the next call.
fn joinedParts(walk: *FieldWalk, node: Ast.Node.Index) Allocator.Error![]const Ast.Node.Index {
    const source = walk.source;
    const tree = &source.tree;
    const parts = &walk.parts;
    const pending = &walk.parts_pending;
    parts.clearRetainingCapacity();
    pending.clearRetainingCapacity();
    try pending.append(source.gpa, node);
    while (pending.pop()) |next| {
        const inner = withoutComptime(tree, next);
        if (tree.nodeTag(inner) == .array_cat) {
            const left, const right = tree.nodeData(inner).node_and_node;
            try pending.appendSlice(source.gpa, &.{ right, left });
        } else try parts.append(source.gpa, inner);
    }
    return parts.items;
}

/// The names the `++` chain `root` can give: every name of each part joined
/// in order. A part can name another `++` through constants, so the `++`
/// are a graph, and its cycles are found as Tarjan's algorithm finds them,
/// in a loop and not by recursion. A `++` on no cycle is read once, after
/// the ones it names. The `++` of a cycle are read together until their
/// names stop growing (`readCycle`). Each is read once in the file, and its
/// names do not depend on the `@field` call that reached it first.
fn joinedNames(walk: *FieldWalk, root: Ast.Node.Index) FieldError![]const []const u8 {
    if (walk.joins.get(root)) |names| return names;
    const gpa = walk.source.gpa;
    const number = &walk.join_number;
    const open = &walk.join_open;
    const unread = &walk.join_unread;
    const visits = &walk.join_visits;
    const next_joins = &walk.join_next;
    number.clearRetainingCapacity();
    open.clearRetainingCapacity();
    unread.clearRetainingCapacity();
    visits.clearRetainingCapacity();
    next_joins.clearRetainingCapacity();
    try visits.append(gpa, try startVisit(walk, root, number, open, unread));
    while (visits.items.len > 0) {
        const top = &visits.items[visits.items.len - 1];
        if (top.next_start + top.at < top.next_end) {
            const next = next_joins.items[top.next_start + top.at];
            top.at += 1;
            if (walk.joins.contains(next)) continue;
            if (number.get(next)) |index| {
                if (open.contains(next)) top.low = @min(top.low, index);
                continue;
            }
            const visit = try startVisit(walk, next, number, open, unread);
            try visits.append(gpa, visit);
            continue;
        }
        const done = visits.pop().?;
        // Its visits read, its `++` are the end of the stack.
        const names_itself = std.mem.findScalar(Ast.Node.Index, next_joins.items[done.next_start..done.next_end], done.join) != null;
        next_joins.shrinkRetainingCapacity(done.next_start);
        if (visits.items.len > 0) {
            const parent = &visits.items[visits.items.len - 1];
            parent.low = @min(parent.low, done.low);
        }
        if (done.low != done.index) continue;
        const first = std.mem.findScalarLast(Ast.Node.Index, unread.items, done.join).?;
        // The group is the end of `unread`, read in place: readCycle sorts
        // it, and nothing it calls touches `unread`.
        const members = unread.items[first..];
        for (members) |member| _ = open.remove(member);
        if (members.len == 1 and !names_itself) {
            try walk.joins.put(gpa, done.join, try gpa.dupe([]const u8, try joinOnce(walk, done.join)));
        } else try readCycle(walk, members);
        unread.shrinkRetainingCapacity(first);
    }
    return walk.joins.get(root).?;
}

/// One `++` that `joinedNames` is reading: where the `++` its parts name are
/// in `FieldWalk.join_next`, the next of them to read, and the numbers
/// Tarjan's algorithm keeps for it.
const JoinVisit = struct {
    join: Ast.Node.Index,
    next_start: usize,
    next_end: usize,
    at: usize = 0,
    index: u32,
    low: u32,
};

fn startVisit(
    walk: *FieldWalk,
    join: Ast.Node.Index,
    number: *std.AutoHashMapUnmanaged(Ast.Node.Index, u32),
    open: *std.AutoHashMapUnmanaged(Ast.Node.Index, void),
    unread: *std.ArrayList(Ast.Node.Index),
) Allocator.Error!JoinVisit {
    const gpa = walk.source.gpa;
    const index: u32 = number.count();
    try number.put(gpa, join, index);
    try open.put(gpa, join, {});
    try unread.append(gpa, join);
    const next = &walk.join_next;
    const next_start = next.items.len;
    for (try joinedParts(walk, join)) |part| {
        const leaves = &walk.part_leaves;
        leaves.clearRetainingCapacity();
        try fieldLeaves(walk, part, leaves);
        for (leaves.items) |leaf| {
            if (walk.source.tree.nodeTag(leaf) == .array_cat) try next.append(gpa, leaf);
        }
    }
    return .{ .join = join, .next_start = next_start, .next_end = next.items.len, .index = index, .low = index };
}

/// Reads the `++` of one cycle, which name each other through constants.
/// Each starts with no names; each pass, in the order of the nodes in the
/// file, adds to each the names its parts give from what the others have,
/// until a pass adds none. So every `++` of the cycle has the same names
/// whichever one a `@field` call named. A `++` that would get more than
/// `max_joined` names is an error, never a result, so the passes end, and
/// `max_joined_bytes` bounds their work. Each `++`'s names grow in place in
/// a list of its own, which the memo holds.
fn readCycle(walk: *FieldWalk, members: []Ast.Node.Index) FieldError!void {
    const gpa = walk.source.gpa;
    std.mem.sort(Ast.Node.Index, members, {}, struct {
        fn lessThan(_: void, a: Ast.Node.Index, b: Ast.Node.Index) bool {
            return @backingInt(a) < @backingInt(b);
        }
    }.lessThan);
    for (members) |member| try walk.joins.put(gpa, member, &.{});
    walk.cycle_names.clearRetainingCapacity();
    walk.in_cycle = true;
    defer walk.in_cycle = false;
    const lists = try gpa.alloc(std.ArrayList([]const u8), members.len);
    @memset(lists, .empty);
    var grew = true;
    while (grew) {
        grew = false;
        for (members, lists) |member, *list| {
            const had = list.items;
            const found = try joinOnce(walk, member);
            const seen = &walk.cycle_seen;
            const added = &walk.cycle_added;
            seen.clearRetainingCapacity();
            added.clearRetainingCapacity();
            for (had) |name| try seen.put(gpa, name, {});
            for (found) |name| {
                if ((try seen.getOrPut(gpa, name)).found_existing) continue;
                if (had.len + added.items.len == max_joined) return error.TooManyNames;
                try added.append(gpa, name);
            }
            if (added.items.len == 0) continue;
            grew = true;
            try list.appendSlice(gpa, added.items);
            try walk.joins.put(gpa, member, list.items);
        }
    }
}

/// The names of `join` once each `++` its parts name is read. More than
/// `max_joined` distinct ones is an error. The list is valid until the
/// next call; the names in it stay.
fn joinOnce(walk: *FieldWalk, join: Ast.Node.Index) FieldError![]const []const u8 {
    const gpa = walk.source.gpa;
    var joined = &walk.join_turns[0];
    var longer = &walk.join_turns[1];
    joined.clearRetainingCapacity();
    try joined.append(gpa, "");
    const text = &walk.join_text;
    for (try joinedParts(walk, join)) |part| {
        const values = try partNames(walk, part);
        longer.clearRetainingCapacity();
        const seen = &walk.join_seen;
        seen.clearRetainingCapacity();
        for (joined.items) |first| for (values) |last| {
            const length = first.len + last.len;
            const kept = length <= max_name_bytes;
            walk.built += if (kept) length + 1 else 1;
            if (walk.built > max_joined_bytes) return error.TooManyBytes;
            if (!kept) continue;
            text.clearRetainingCapacity();
            try text.appendSlice(gpa, first);
            try text.appendSlice(gpa, last);
            const found = try seen.getOrPut(gpa, text.items);
            if (found.found_existing) continue;
            if (longer.items.len == max_joined) return error.TooManyNames;
            if (walk.in_cycle) {
                const copy = try walk.cycle_names.getOrPut(gpa, text.items);
                if (!copy.found_existing) copy.key_ptr.* = try gpa.dupe(u8, text.items);
                found.key_ptr.* = copy.key_ptr.*;
            } else found.key_ptr.* = try gpa.dupe(u8, text.items);
            try longer.append(gpa, found.key_ptr.*);
        };
        std.mem.swap(*std.ArrayList([]const u8), &joined, &longer);
        if (joined.items.len == 0) break;
    }
    return joined.items;
}

/// Each distinct name one part of a `++` can give. A part that names a `++`
/// of the cycle being read gets the names that `++` has so far. The result
/// is valid until the next call.
fn partNames(walk: *FieldWalk, part: Ast.Node.Index) FieldError![]const []const u8 {
    const source = walk.source;
    const leaves = &walk.part_leaves;
    leaves.clearRetainingCapacity();
    try fieldLeaves(walk, part, leaves);
    const values = &walk.values;
    const seen = &walk.value_seen;
    values.clearRetainingCapacity();
    seen.clearRetainingCapacity();
    for (leaves.items) |leaf| {
        var single: [1][]const u8 = undefined;
        const names: []const []const u8 = if (source.tree.nodeTag(leaf) == .array_cat)
            walk.joins.get(leaf) orelse &.{}
        else if (try leafText(source, leaf)) |text| blk: {
            single[0] = text;
            break :blk &single;
        } else &.{};
        for (names) |name| {
            if ((try seen.getOrPut(source.gpa, name)).found_existing) continue;
            try values.append(source.gpa, name);
        }
    }
    return values.items;
}

/// Appends to `names` each name a switch's operand can end in, as the
/// file's comment says. Each node is read once, so the walk ends.
fn operandNames(source: *const Source, operand: Ast.Node.Index, pending: *std.ArrayList(Ast.Node.Index), names: *std.ArrayList([]const u8)) Allocator.Error!void {
    const tree = &source.tree;
    pending.clearRetainingCapacity();
    try pending.append(source.gpa, operand);
    while (pending.pop()) |next| {
        const node = ungrouped(tree, next);
        switch (tree.nodeTag(node)) {
            .@"try", .@"comptime", .deref => try pending.append(source.gpa, tree.nodeData(node).node),
            .unwrap_optional => try pending.append(source.gpa, tree.nodeData(node).node_and_token[0]),
            .@"orelse", .@"catch" => {
                const left, const right = tree.nodeData(node).node_and_node;
                try pending.appendSlice(source.gpa, &.{ right, left });
            },
            .@"if", .if_simple => {
                const branches = tree.fullIf(node).?.ast;
                if (branches.else_expr.unwrap()) |other| try pending.append(source.gpa, other);
                try pending.append(source.gpa, branches.then_expr);
            },
            .identifier => try names.append(source.gpa, try source.name(tree.nodeMainToken(node))),
            .field_access => try names.append(source.gpa, try source.name(tree.nodeData(node).node_and_token[1])),
            else => {},
        }
    }
}

/// Writes `names` as a JSON list of HEX.
fn writeNames(out: *Writer, names: []const []const u8) Writer.Error!void {
    try out.writeByte('[');
    for (names, 0..) |name, n| {
        if (n > 0) try out.writeByte(',');
        try writeHex(out, name);
    }
    try out.writeByte(']');
}

/// Sorts `items` by line, then by node, so the output is in source order.
fn sortByLine(items: []struct { u32, Ast.Node.Index }) void {
    std.mem.sort(struct { u32, Ast.Node.Index }, items, {}, struct {
        fn lessThan(_: void, a: struct { u32, Ast.Node.Index }, b: struct { u32, Ast.Node.Index }) bool {
            return a[0] < b[0] or (a[0] == b[0] and @backingInt(a[1]) < @backingInt(b[1]));
        }
    }.lessThan);
}

/// The tokens of `node` joined, without the spaces and comments between
/// them, cut to `max_call_text_bytes`, in `text`, which it clears first:
/// the result is valid until the next call.
fn tokenText(gpa: Allocator, tree: *const Ast, node: Ast.Node.Index, text: *std.ArrayList(u8)) Allocator.Error![]const u8 {
    text.clearRetainingCapacity();
    var token = tree.firstToken(node);
    const last = tree.lastToken(node);
    while (token <= last and text.items.len < max_call_text_bytes) : (token += 1) {
        try text.appendSlice(gpa, tree.tokenSlice(token));
    }
    return text.items[0..@min(text.items.len, max_call_text_bytes)];
}

/// Whether the std function that `parts` names starts a process: a spawn,
/// a run, an exec, or a fork, of std.process, std.posix, std.c, or std.os.
fn startsProcess(parts: []const []const u8) bool {
    if (parts.len < 3 or !std.mem.eql(u8, parts[0], "std")) return false;
    const last = parts[parts.len - 1];
    if (std.mem.eql(u8, parts[1], "process")) {
        for ([_][]const u8{ "spawn", "spawnPath", "run", "replace", "replacePath" }) |name| {
            if (parts.len == 3 and std.mem.eql(u8, last, name)) return true;
        }
        return false;
    }
    for ([_][]const u8{ "posix", "c", "os" }) |place| {
        if (!std.mem.eql(u8, parts[1], place)) continue;
        if (std.mem.startsWith(u8, last, "exec")) return true;
        for ([_][]const u8{ "fork", "vfork", "clone", "clone3", "posix_spawn", "posix_spawnp", "system", "popen" }) |name| {
            if (std.mem.eql(u8, last, name)) return true;
        }
    }
    return false;
}

fn isMemEql(value: Value) bool {
    const parts = switch (value) {
        .import => |parts| parts,
        else => return false,
    };
    return parts.len == 3 and std.mem.eql(u8, parts[0], "std") and std.mem.eql(u8, parts[1], "mem") and std.mem.eql(u8, parts[2], "eql");
}

/// The first index of `items`, sorted by token, whose token is `token` or later.
fn lowerBound(items: []const struct { Ast.TokenIndex, Ast.Node.Index }, token: Ast.TokenIndex) usize {
    var low: usize = 0;
    var high: usize = items.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (items[middle][0] < token) low = middle + 1 else high = middle;
    }
    return low;
}

fn lineStarts(gpa: Allocator, text: []const u8) Allocator.Error![]const u32 {
    var starts: std.ArrayList(u32) = .empty;
    try starts.append(gpa, 0);
    for (text, 0..) |byte, i| {
        if (byte == '\n') try starts.append(gpa, @intCast(i + 1));
    }
    return starts.items;
}

/// The file with every comment, doc comment, string, char literal, and
/// multiline string line blanked, as the tokenizer reads it.
fn codeView(gpa: Allocator, text: [:0]const u8) Allocator.Error![]const u8 {
    const view = try gpa.alloc(u8, text.len);
    for (text, view) |byte, *shown| shown.* = if (byte == '\n') '\n' else ' ';
    var tokenizer = std.zig.Tokenizer.init(text);
    while (true) {
        const token = tokenizer.next();
        switch (token.tag) {
            .eof => break,
            .string_literal, .char_literal, .multiline_string_literal_line, .doc_comment, .container_doc_comment => {},
            else => @memcpy(view[token.loc.start..token.loc.end], text[token.loc.start..token.loc.end]),
        }
    }
    return view;
}

/// The file with everything but its strings and multiline string lines
/// blanked, as the tokenizer reads it: a comment is never a token, so it is
/// blanked too.
fn stringsView(gpa: Allocator, text: [:0]const u8) Allocator.Error![]const u8 {
    const view = try gpa.alloc(u8, text.len);
    for (text, view) |byte, *shown| shown.* = if (byte == '\n') '\n' else ' ';
    var tokenizer = std.zig.Tokenizer.init(text);
    while (true) {
        const token = tokenizer.next();
        switch (token.tag) {
            .eof => break,
            .string_literal, .multiline_string_literal_line => @memcpy(view[token.loc.start..token.loc.end], text[token.loc.start..token.loc.end]),
            else => {},
        }
    }
    return view;
}

fn writeValue(out: *Writer, value: Value) Writer.Error!void {
    switch (value) {
        .import => |parts| {
            try out.writeAll("[\"import\"");
            for (parts) |part| {
                try out.writeByte(',');
                try writeHex(out, part);
            }
            try out.writeByte(']');
        },
        .str => |text| {
            try out.writeAll("[\"str\",");
            try writeHex(out, text);
            try out.writeByte(']');
        },
        .other => try out.writeAll("[\"other\"]"),
    }
}

fn writeError(out: *Writer, path: []const u8, message: []const u8) Writer.Error!void {
    try out.writeAll("{\"path\":");
    try writeHex(out, path);
    try out.writeAll(",\"error\":");
    try writeHex(out, message);
    try out.writeAll("}\n");
}

fn writeHex(out: *Writer, bytes: []const u8) Writer.Error!void {
    try out.writeByte('"');
    for (bytes) |byte| try out.print("{x:0>2}", .{byte});
    try out.writeByte('"');
}
