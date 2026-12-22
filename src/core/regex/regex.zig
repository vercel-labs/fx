//! Linear-time regular expression compiler and matcher.
//!
//! Compiles a pattern into a bounded Pike VM program and searches for a match
//! anywhere in `text` (use `^` and `$` to anchor). Matching runs in linear time
//! in `text.len`, allocates nothing, and is safe to call from many threads at
//! once.
//!
//! Supported syntax: literals (valid multi-byte UTF-8 sequences parse as single
//! atoms), `.` (any byte), `^`, `$`, `(...)`, `(?:...)`, `|`, `*`, `+`, `?`,
//! lazy `*?`, `+?`, `??`, byte classes `[a-z]`, `[^a]`, `\d`, `\w`, `\s`,
//! `\D`, `\W`, `\S`, and escaped punctuation. Unsupported escapes (`\b`, `\n`,
//! `\1`), `{...}` bounds, and lookarounds return `error.InvalidPattern`.
//!
//! Imports only `std` and performs no I/O, clock reads, or global mutation.

const std = @import("std");

/// The most bytes one pattern may hold.
pub const max_pattern_bytes: usize = 1024;

/// The most instructions one compiled program may hold.
const max_program_insts: usize = 4096;

/// The deepest group nesting a pattern may use.
const max_group_depth: usize = 32;

/// Errors from compiling a regular expression.
pub const CompileError = std.mem.Allocator.Error || error{ InvalidPattern, PatternTooLong };

/// Why a pattern was refused by `compile`.
const ProblemKind = enum {
    inline_flag,
    word_boundary,
    counted_repeat,
    lookaround,
    backreference,
    unmatched_close,
    unclosed_group,
    unclosed_class,
    dangling_quantifier,
    other,
};

/// The first syntax problem found in a pattern, with its byte offset and length.
pub const Problem = struct {
    kind: ProblemKind,
    offset: usize,
    len: usize,
};

/// Returns the first syntax problem in `pattern`, or null when `pattern` is
/// syntactically valid (ignoring `max_pattern_bytes` and `max_program_insts`).
/// Allocates nothing and runs in linear time.
pub fn diagnose(pattern: []const u8) ?Problem {
    var parser: Parser(false) = .{ .alloc = {}, .pattern = pattern, .classes = {} };
    parser.parseAlt() catch return parser.problem orelse .{
        .kind = .other,
        .offset = parser.index,
        .len = @min(1, pattern.len - parser.index),
    };
    if (parser.index != pattern.len) {
        const kind: ProblemKind = if (pattern[parser.index] == ')') .unmatched_close else .other;
        return .{ .kind = kind, .offset = parser.index, .len = @min(1, pattern.len - parser.index) };
    }
    return null;
}

const ClassSet = std.bit_set.Static(256);
const StateSet = std.bit_set.Static(max_program_insts);

const Inst = union(enum) {
    byte: u8,
    any,
    class: u16,
    split: struct { a: u16, b: u16 },
    jmp: u16,
    match,
    assert_start,
    assert_end,
};

/// A compiled regular expression. Owns its memory; free it with `deinit`.
/// Callers use only the methods on this type, never its fields.
pub const Regex = struct {
    program: []Inst,
    classes: []ClassSet,

    pub fn deinit(self: *Regex, alloc: std.mem.Allocator) void {
        if (self.program.len > 0) alloc.free(self.program);
        if (self.classes.len > 0) alloc.free(self.classes);
        self.* = undefined;
    }

    /// Whether `text` contains a match. Allocates nothing; safe to call from many threads at once.
    pub fn matches(self: *const Regex, text: []const u8) bool {
        var current: StateList = .{ .states = undefined, .count = 0, .seen = StateSet.empty };
        var next: StateList = current;
        var stack: [max_program_insts]u16 = undefined;

        var pos: usize = 0;
        while (true) {
            addState(self.program, &current, &stack, 0, pos, text.len);
            for (current.states[0..current.count]) |pc| {
                if (self.program[pc] == .match) return true;
            }
            if (pos == text.len) return false;

            next.count = 0;
            next.seen = StateSet.empty;
            const byte = text[pos];
            for (current.states[0..current.count]) |pc| {
                if (self.takes(pc, byte)) addState(self.program, &next, &stack, pc + 1, pos + 1, text.len);
            }

            const held = current;
            current = next;
            next = held;
            pos += 1;
        }
    }

    fn takes(self: *const Regex, pc: u16, byte: u8) bool {
        return switch (self.program[pc]) {
            .byte => |wanted| wanted == byte,
            .any => true,
            .class => |i| self.classes[i].isSet(byte),
            else => false,
        };
    }
};

/// The same state machine as matches, but the caller supplies the end of
/// the text separately. Borrows the compiled regex. Reuse for each line.
pub const Stream = struct {
    re: Regex,
    lists: [2]StateList = undefined,
    stack: [max_program_insts]u16 = undefined,
    active: u1 = 0,
    pos: usize = 0,

    pub fn reset(self: *Stream) void {
        self.pos = 0;
        const current = &self.lists[self.active];
        current.clear();
        addState(self.re.program, current, &self.stack, 0, 0, null);
    }

    pub fn isDead(self: *const Stream) bool {
        return self.lists[self.active].count == 0;
    }

    pub fn isMatched(self: *const Stream) bool {
        // The compiler emits exactly one match instruction, at the end.
        return self.lists[self.active].seen.isSet(self.re.program.len - 1);
    }

    pub fn feedByte(self: *Stream, byte: u8) void {
        if (self.isMatched() or self.isDead()) return;
        const current = &self.lists[self.active];
        self.active ^= 1;
        const next = &self.lists[self.active];
        next.clear();
        self.pos += 1;
        for (current.states[0..current.count]) |pc| {
            if (self.re.takes(pc, byte)) addState(self.re.program, next, &self.stack, pc + 1, self.pos, null);
        }
        addState(self.re.program, next, &self.stack, 0, self.pos, null);
    }

    pub fn finish(self: *Stream) bool {
        if (self.isMatched()) return true;
        const current = &self.lists[self.active];
        self.active ^= 1;
        const next = &self.lists[self.active];
        next.clear();
        for (current.states[0..current.count]) |pc| {
            if (self.re.program[pc] == .assert_end) addState(self.re.program, next, &self.stack, pc + 1, self.pos, self.pos);
        }
        return self.isMatched();
    }
};

const StateList = struct {
    states: [max_program_insts]u16,
    count: usize,
    seen: StateSet,

    fn clear(self: *StateList) void {
        self.count = 0;
        self.seen = StateSet.empty;
    }
};

fn addState(
    program: []const Inst,
    list: *StateList,
    stack: *[max_program_insts]u16,
    start: u16,
    pos: usize,
    len: ?usize,
) void {
    if (list.seen.isSet(start)) return;
    list.seen.set(start);
    var top: usize = 1;
    stack[0] = start;
    while (top > 0) {
        top -= 1;
        var pc = stack[top];
        while (true) {
            switch (program[pc]) {
                .jmp => |target| {
                    if (list.seen.isSet(target)) break;
                    list.seen.set(target);
                    pc = target;
                },
                .split => |split| {
                    if (!list.seen.isSet(split.b)) {
                        list.seen.set(split.b);
                        stack[top] = split.b;
                        top += 1;
                    }
                    if (list.seen.isSet(split.a)) break;
                    list.seen.set(split.a);
                    pc = split.a;
                },
                .assert_start => {
                    if (pos != 0) break;
                    const target = pc + 1;
                    if (list.seen.isSet(target)) break;
                    list.seen.set(target);
                    pc = target;
                },
                .assert_end => {
                    if (len == null) {
                        // Only a real end of line can advance this assertion.
                        list.states[list.count] = pc;
                        list.count += 1;
                        break;
                    }
                    if (pos != len.?) break;
                    const target = pc + 1;
                    if (list.seen.isSet(target)) break;
                    list.seen.set(target);
                    pc = target;
                },
                else => {
                    list.states[list.count] = pc;
                    list.count += 1;
                    break;
                },
            }
        }
    }
}

/// Options for `compileWithOptions`.
pub const CompileOptions = struct {
    /// Folds ASCII letter case in literals and character classes. Multi-byte
    /// UTF-8 sequences keep their exact bytes, as ASCII case-insensitive
    /// literal search does.
    case_insensitive: bool = false,
};

/// Compiles `pattern`. The caller owns the result and frees it with `deinit`.
pub fn compile(alloc: std.mem.Allocator, pattern: []const u8) CompileError!Regex {
    return compileWithOptions(alloc, pattern, .{});
}

/// Compiles `pattern` with `options`. The caller owns the result and frees it
/// with `deinit`.
pub fn compileWithOptions(alloc: std.mem.Allocator, pattern: []const u8, options: CompileOptions) CompileError!Regex {
    if (pattern.len > max_pattern_bytes) return error.PatternTooLong;
    return compileProgram(alloc, pattern, options);
}

fn compileProgram(alloc: std.mem.Allocator, pattern: []const u8, options: CompileOptions) CompileError!Regex {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parser: Parser(true) = .{ .alloc = arena, .pattern = pattern, .classes = .empty, .case_insensitive = options.case_insensitive };
    const tree = try parser.parseAlt();
    if (parser.index != pattern.len) return error.InvalidPattern;

    var emitter: Emitter = .{ .alloc = alloc, .arena = arena };
    errdefer emitter.program.deinit(alloc);
    try emitter.emit(tree);
    _ = try emitter.append(.match);

    const classes = try alloc.dupe(ClassSet, parser.classes.items);
    errdefer alloc.free(classes);
    const program = try emitter.program.toOwnedSlice(alloc);

    return .{ .program = program, .classes = classes };
}

const Node = union(enum) {
    empty,
    literal: u8,
    bytes: []const u8,
    any,
    class: u16,
    assert_start,
    assert_end,
    alt: []*Node,
    concat: []*Node,
    repeat: struct { node: *Node, kind: RepeatKind },
};

const RepeatKind = enum { star, plus, optional };

const ClassItem = union(enum) { byte: u8, set: ClassSet };

fn Parser(comptime build_tree: bool) type {
    const Out = if (build_tree) *Node else void;
    const AllocField = if (build_tree) std.mem.Allocator else void;
    const ClassesField = if (build_tree) std.ArrayList(ClassSet) else void;

    return struct {
        const Self = @This();

        alloc: AllocField,
        pattern: []const u8,
        index: usize = 0,
        depth: usize = 0,
        classes: ClassesField,
        case_insensitive: bool = false,
        problem: ?Problem = null,

        fn peek(self: *const Self) ?u8 {
            if (self.index >= self.pattern.len) return null;
            return self.pattern[self.index];
        }

        fn fail(self: *Self, kind: ProblemKind, offset: usize, len: usize) CompileError {
            if (self.problem == null) {
                self.problem = .{ .kind = kind, .offset = offset, .len = len };
            }
            return error.InvalidPattern;
        }

        fn node(self: *Self, value: Node) CompileError!Out {
            if (!build_tree) return {};
            const created = try self.alloc.create(Node);
            created.* = value;
            return created;
        }

        fn literalNode(self: *Self, byte: u8) CompileError!Out {
            if (!build_tree) return {};
            if (self.case_insensitive and (std.ascii.isUpper(byte) or std.ascii.isLower(byte))) {
                var set = ClassSet.empty;
                set.set(byte);
                set.set(swappedCase(byte));
                return self.classNode(set);
            }
            return self.node(.{ .literal = byte });
        }

        fn foldSet(self: *Self, set: *ClassSet) void {
            if (!self.case_insensitive) return;
            for (0..256) |value| {
                const byte: u8 = @intCast(value);
                if ((std.ascii.isUpper(byte) or std.ascii.isLower(byte)) and set.isSet(byte)) set.set(swappedCase(byte));
            }
        }

        fn parseAlt(self: *Self) CompileError!Out {
            if (!build_tree) {
                try self.parseConcat();
                while (self.peek() == '|') {
                    self.index += 1;
                    try self.parseConcat();
                }
                return {};
            }
            var branches: std.ArrayList(*Node) = .empty;
            try branches.append(self.alloc, try self.parseConcat());
            while (self.peek() == '|') {
                self.index += 1;
                try branches.append(self.alloc, try self.parseConcat());
            }
            if (branches.items.len == 1) return branches.items[0];
            return self.node(.{ .alt = try branches.toOwnedSlice(self.alloc) });
        }

        fn parseConcat(self: *Self) CompileError!Out {
            if (!build_tree) {
                while (self.index < self.pattern.len) {
                    const c = self.pattern[self.index];
                    if (c == '|' or c == ')') break;
                    try self.parseRepeat();
                }
                return {};
            }
            var items: std.ArrayList(*Node) = .empty;
            while (self.index < self.pattern.len) {
                const c = self.pattern[self.index];
                if (c == '|' or c == ')') break;
                try items.append(self.alloc, try self.parseRepeat());
            }
            if (items.items.len == 0) return self.node(.empty);
            if (items.items.len == 1) return items.items[0];
            return self.node(.{ .concat = try items.toOwnedSlice(self.alloc) });
        }

        fn parseRepeat(self: *Self) CompileError!Out {
            const atom = try self.parseAtom();
            const kind: RepeatKind = switch (self.peek() orelse return atom) {
                '*' => .star,
                '+' => .plus,
                '?' => .optional,
                else => return atom,
            };
            self.index += 1;
            if (self.peek()) |lazy| {
                if (lazy == '?') self.index += 1;
            }
            if (self.peek()) |again| {
                if (again == '*' or again == '+' or again == '?') return self.fail(.dangling_quantifier, self.index, 1);
            }
            if (!build_tree) return {};
            return self.node(.{ .repeat = .{ .node = atom, .kind = kind } });
        }

        fn parseAtom(self: *Self) CompileError!Out {
            const c = self.peek() orelse return self.fail(.other, self.index, 0);
            switch (c) {
                '.' => {
                    self.index += 1;
                    return self.node(.any);
                },
                '^' => {
                    self.index += 1;
                    return self.node(.assert_start);
                },
                '$' => {
                    self.index += 1;
                    return self.node(.assert_end);
                },
                '(' => return self.parseGroup(),
                '[' => return self.parseClass(),
                '\\' => return self.parseEscape(),
                '{' => {
                    if (countedRepeatLen(self.pattern[self.index..])) |repeat_len| {
                        return self.fail(.counted_repeat, self.index, repeat_len);
                    }
                    return self.fail(.other, self.index, 1);
                },
                '*', '+', '?' => return self.fail(.dangling_quantifier, self.index, 1),
                ')' => return self.fail(.unmatched_close, self.index, 1),
                '|', '}' => return self.fail(.other, self.index, 1),
                else => {
                    const start = self.index;
                    const seq_len = utf8SequenceLen(self.pattern[start..]);
                    self.index += seq_len;
                    if (!build_tree) return {};
                    if (seq_len == 1) return self.literalNode(c);
                    return self.node(.{ .bytes = self.pattern[start .. start + seq_len] });
                },
            }
        }

        fn parseGroup(self: *Self) CompileError!Out {
            const start = self.index;
            self.index += 1;
            if (self.peek() == '?') {
                if (self.index + 1 >= self.pattern.len) return self.fail(.other, start, self.pattern.len - start);
                switch (self.pattern[self.index + 1]) {
                    ':' => self.index += 2,
                    '=', '!' => return self.fail(.lookaround, start, 3),
                    '<' => {
                        if (self.index + 2 < self.pattern.len and (self.pattern[self.index + 2] == '=' or self.pattern[self.index + 2] == '!')) {
                            return self.fail(.lookaround, start, 4);
                        }
                        return self.fail(.other, start, 3);
                    },
                    else => return self.fail(.inline_flag, start, inlineFlagLen(self.pattern[start..])),
                }
            }
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_group_depth) return self.fail(.other, start, 1);

            const inner = try self.parseAlt();
            const closing = self.peek() orelse return self.fail(.unclosed_group, start, 1);
            if (closing != ')') return self.fail(.unclosed_group, start, 1);
            self.index += 1;
            return inner;
        }

        fn parseEscape(self: *Self) CompileError!Out {
            return switch (try self.readEscape(false)) {
                .byte => |b| try self.literalNode(b),
                .set => |set| self.classNode(set),
            };
        }

        fn classNode(self: *Self, set: ClassSet) CompileError!Out {
            if (!build_tree) return {};
            if (self.classes.items.len >= max_program_insts) return error.PatternTooLong;
            const index: u16 = @intCast(self.classes.items.len);
            try self.classes.append(self.alloc, set);
            return self.node(.{ .class = index });
        }

        // An escaped letter or digit other than the character classes below is invalid,
        // so `\b`, `\n`, and `\1` never silently match as literal letters.
        fn readEscape(self: *Self, in_class: bool) CompileError!ClassItem {
            const start = self.index;
            if (self.index + 1 >= self.pattern.len) return self.fail(.other, start, 1);
            const c = self.pattern[self.index + 1];
            self.index += 2;
            return switch (c) {
                'd' => .{ .set = digitSet() },
                'w' => .{ .set = wordSet() },
                's' => .{ .set = spaceSet() },
                'D' => .{ .set = complement(digitSet()) },
                'W' => .{ .set = complement(wordSet()) },
                'S' => .{ .set = complement(spaceSet()) },
                'b', 'B' => self.fail(if (in_class) .other else .word_boundary, start, 2),
                '1'...'9' => self.fail(if (in_class) .other else .backreference, start, 2),
                else => blk: {
                    if (std.ascii.isAlphanumeric(c)) return self.fail(.other, start, 2);
                    break :blk .{ .byte = c };
                },
            };
        }

        fn parseClass(self: *Self) CompileError!Out {
            const start = self.index;
            self.index += 1;
            var negated = false;
            if (self.peek() == '^') {
                negated = true;
                self.index += 1;
            }

            var set = ClassSet.empty;
            var first = true;
            var closed = false;
            while (self.index < self.pattern.len) {
                const c = self.pattern[self.index];
                if (c == ']' and !first) {
                    self.index += 1;
                    closed = true;
                    break;
                }
                first = false;

                switch (try self.classItem()) {
                    .set => |extra| if (build_tree) mergeSet(&set, extra),
                    .byte => |low| {
                        if (self.isRangeStart()) {
                            self.index += 1;
                            const high = switch (try self.classItem()) {
                                .byte => |b| b,
                                .set => return self.fail(.other, start, 1),
                            };
                            if (low > high) return self.fail(.other, start, 1);
                            if (build_tree) addRange(&set, low, high);
                        } else {
                            if (build_tree) set.set(low);
                        }
                    },
                }
            }
            if (!closed) return self.fail(.unclosed_class, start, 1);
            if (!build_tree) return {};
            self.foldSet(&set);
            if (negated) set.toggleAll();
            return self.classNode(set);
        }

        // A `-` right before `]` is a literal hyphen, not a range operator.
        fn isRangeStart(self: *const Self) bool {
            if (self.peek() != '-') return false;
            if (self.index + 1 >= self.pattern.len) return false;
            return self.pattern[self.index + 1] != ']';
        }

        fn classItem(self: *Self) CompileError!ClassItem {
            const c = self.peek() orelse return self.fail(.other, self.index, 0);
            if (c == '\\') return self.readEscape(true);
            self.index += 1;
            return .{ .byte = c };
        }
    };
}

/// Length of a `{n}`, `{n,}`, or `{n,m}` counted repeat at the start of `slice`,
/// or null if `slice` does not start with one.
fn countedRepeatLen(slice: []const u8) ?usize {
    if (slice.len < 3 or slice[0] != '{') return null;
    var i: usize = 1;
    while (i < slice.len and std.ascii.isDigit(slice[i])) : (i += 1) {}
    if (i == 1 or i >= slice.len) return null;
    if (slice[i] == '}') return i + 1;
    if (slice[i] != ',') return null;
    i += 1;
    while (i < slice.len and std.ascii.isDigit(slice[i])) : (i += 1) {}
    if (i < slice.len and slice[i] == '}') return i + 1;
    return null;
}

/// Length of an unsupported `(?...` inline flag snippet at the start of `slice`.
fn inlineFlagLen(slice: []const u8) usize {
    const limit = @min(slice.len, 12);
    var i: usize = 2;
    while (i < limit) : (i += 1) {
        if (slice[i] == ')' or slice[i] == ':') return i + 1;
    }
    return @min(slice.len, 4);
}

const Emitter = struct {
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    program: std.ArrayList(Inst) = .empty,

    fn here(self: *const Emitter) u16 {
        return @intCast(self.program.items.len);
    }

    fn append(self: *Emitter, inst: Inst) CompileError!u16 {
        if (self.program.items.len >= max_program_insts) return error.PatternTooLong;
        const at = self.here();
        try self.program.append(self.alloc, inst);
        return at;
    }

    fn emit(self: *Emitter, node: *const Node) CompileError!void {
        switch (node.*) {
            .empty => {},
            .literal => |b| _ = try self.append(.{ .byte = b }),
            .bytes => |slice| for (slice) |b| {
                _ = try self.append(.{ .byte = b });
            },
            .any => _ = try self.append(.any),
            .class => |index| _ = try self.append(.{ .class = index }),
            .assert_start => _ = try self.append(.assert_start),
            .assert_end => _ = try self.append(.assert_end),
            .concat => |items| for (items) |item| try self.emit(item),
            .alt => |branches| try self.emitAlt(branches),
            .repeat => |rep| try self.emitRepeat(rep.node, rep.kind),
        }
    }

    fn emitAlt(self: *Emitter, branches: []const *Node) CompileError!void {
        const jumps = try self.arena.alloc(u16, branches.len - 1);
        for (branches[0 .. branches.len - 1], 0..) |branch, i| {
            const split_at = try self.append(.{ .split = .{ .a = 0, .b = 0 } });
            const left = self.here();
            try self.emit(branch);
            jumps[i] = try self.append(.{ .jmp = 0 });
            const right = self.here();
            self.program.items[split_at] = .{ .split = .{ .a = left, .b = right } };
        }
        try self.emit(branches[branches.len - 1]);
        const end = self.here();
        for (jumps) |jump_at| {
            self.program.items[jump_at] = .{ .jmp = end };
        }
    }

    fn emitRepeat(self: *Emitter, inner: *const Node, kind: RepeatKind) CompileError!void {
        switch (kind) {
            .star => {
                const split_at = try self.append(.{ .split = .{ .a = 0, .b = 0 } });
                const body = self.here();
                try self.emit(inner);
                _ = try self.append(.{ .jmp = split_at });
                const end = self.here();
                self.program.items[split_at] = .{ .split = .{ .a = body, .b = end } };
            },
            .plus => {
                const body = self.here();
                try self.emit(inner);
                const split_at = try self.append(.{ .split = .{ .a = 0, .b = 0 } });
                const end = self.here();
                self.program.items[split_at] = .{ .split = .{ .a = body, .b = end } };
            },
            .optional => {
                const split_at = try self.append(.{ .split = .{ .a = 0, .b = 0 } });
                const body = self.here();
                try self.emit(inner);
                const end = self.here();
                self.program.items[split_at] = .{ .split = .{ .a = body, .b = end } };
            },
        }
    }
};

fn utf8SequenceLen(slice: []const u8) usize {
    if (slice[0] < 0x80) return 1;
    const seq_len = std.unicode.utf8ByteSequenceLength(slice[0]) catch return 1;
    if (seq_len == 1 or seq_len > slice.len) return 1;
    const decoded = switch (seq_len) {
        2 => std.unicode.utf8Decode2(slice[0..2].*),
        3 => std.unicode.utf8Decode3(slice[0..3].*),
        4 => std.unicode.utf8Decode4(slice[0..4].*),
        else => return 1,
    };
    _ = decoded catch return 1;
    return seq_len;
}

fn swappedCase(byte: u8) u8 {
    return if (std.ascii.isUpper(byte)) std.ascii.toLower(byte) else std.ascii.toUpper(byte);
}

fn addRange(set: *ClassSet, low: u8, high: u8) void {
    var index: usize = low;
    const last: usize = high;
    while (index <= last) : (index += 1) set.set(index);
}

fn mergeSet(target: *ClassSet, extra: ClassSet) void {
    const byte_values = std.math.maxInt(u8) + 1;
    var index: usize = 0;
    while (index < byte_values) : (index += 1) {
        if (extra.isSet(index)) target.set(index);
    }
}

fn digitSet() ClassSet {
    var set = ClassSet.empty;
    addRange(&set, '0', '9');
    return set;
}

fn wordSet() ClassSet {
    var set = ClassSet.empty;
    addRange(&set, '0', '9');
    addRange(&set, 'A', 'Z');
    addRange(&set, 'a', 'z');
    set.set('_');
    return set;
}

fn spaceSet() ClassSet {
    var set = ClassSet.empty;
    set.set(' ');
    set.set('\t');
    set.set('\n');
    set.set('\r');
    set.set(0x0b);
    set.set(0x0c);
    return set;
}

fn complement(set: ClassSet) ClassSet {
    var flipped = set;
    flipped.toggleAll();
    return flipped;
}

fn expectMatches(alloc: std.mem.Allocator, pattern: []const u8, text: []const u8, want: bool) !void {
    var re = try compile(alloc, pattern);
    defer re.deinit(alloc);
    try std.testing.expectEqual(want, re.matches(text));
}

fn expectInvalid(alloc: std.mem.Allocator, pattern: []const u8) !void {
    if (compile(alloc, pattern)) |value| {
        var re = value;
        re.deinit(alloc);
        return error.ExpectedInvalidPattern;
    } else |err| {
        try std.testing.expectEqual(error.InvalidPattern, err);
    }
}

fn expectTooLong(alloc: std.mem.Allocator, pattern: []const u8) !void {
    if (compile(alloc, pattern)) |value| {
        var re = value;
        re.deinit(alloc);
        return error.ExpectedPatternTooLong;
    } else |err| {
        try std.testing.expectEqual(error.PatternTooLong, err);
    }
}

test "empty pattern and literal text match anywhere" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "", "", true);
    try expectMatches(alloc, "", "anything", true);
    try expectMatches(alloc, "abc", "abc", true);
    try expectMatches(alloc, "abc", "xxabcxx", true);
    try expectMatches(alloc, "abc", "ab", false);
    try expectMatches(alloc, "abc", "", false);
    // Plain alternation is unanchored regex matching, not a hooks whole-name list.
    try expectMatches(alloc, "a|b", "a", true);
    try expectMatches(alloc, "a|b", "b", true);
    try expectMatches(alloc, "a|b", "xax", true);
    try expectMatches(alloc, "a|b", "xbx", true);
    try expectMatches(alloc, "a|b", "xyz", false);
    try expectMatches(alloc, "a|b", "", false);
}

test "compileWithOptions case_insensitive folds ASCII literals and classes" {
    const alloc = std.testing.allocator;
    var folded = try compileWithOptions(alloc, "Alpha|BETA[0-9]", .{ .case_insensitive = true });
    defer folded.deinit(alloc);
    try std.testing.expect(folded.matches("xxaLPHAyy"));
    try std.testing.expect(folded.matches("beta7"));
    try std.testing.expect(!folded.matches("betaX"));

    var negated = try compileWithOptions(alloc, "^[^a]$", .{ .case_insensitive = true });
    defer negated.deinit(alloc);
    try std.testing.expect(negated.matches("B"));
    try std.testing.expect(!negated.matches("A"));
    try std.testing.expect(!negated.matches("a"));

    var plain = try compile(alloc, "Alpha");
    defer plain.deinit(alloc);
    try std.testing.expect(!plain.matches("alpha"));
}

test "alternation and grouping" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "cat|dog|bird", "cat", true);
    try expectMatches(alloc, "cat|dog|bird", "my dog", true);
    try expectMatches(alloc, "cat|dog|bird", "bird", true);
    try expectMatches(alloc, "cat|dog|bird", "fish", false);
    try expectMatches(alloc, "(Edit|Write)$", "MultiEdit", true);
    try expectMatches(alloc, "(Edit|Write)$", "Editor", false);
    try expectMatches(alloc, "(?:Read|Grep)", "Grep", true);
    try expectMatches(alloc, "(?:Read|Grep)", "xReadx", true);
    try expectMatches(alloc, "(?:Read|Grep)", "Write", false);
    try expectMatches(alloc, "x(a|b)*y", "xy", true);
    try expectMatches(alloc, "x(a|b)*y", "xababy", true);
    try expectMatches(alloc, "x(a|b)*y", "xcy", false);
    try expectMatches(alloc, "a(b(c|d)e)f", "abcef", true);
    try expectMatches(alloc, "a(b(c|d)e)f", "abdef", true);
    try expectMatches(alloc, "a(b(c|d)e)f", "abgef", false);
    try expectMatches(alloc, "a|", "", true);
    try expectMatches(alloc, "|a", "x", true);
    try expectMatches(alloc, "|", "x", true);
}

test "anchors bind to start and end of text" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "^mcp__", "mcp__a__b", true);
    try expectMatches(alloc, "^mcp__", "x_mcp__a", false);
    try expectMatches(alloc, "_file$", "edit_file", true);
    try expectMatches(alloc, "_file$", "edit_file2", false);
    try expectMatches(alloc, "^exact$", "exact", true);
    try expectMatches(alloc, "^exact$", "exact2", false);
    try expectMatches(alloc, "^exact$", "0exact", false);
    try expectMatches(alloc, "^exact$", "", false);
    try expectMatches(alloc, "^$", "", true);
    try expectMatches(alloc, "^$", "a", false);
    try expectMatches(alloc, "a^b", "ab", false);
    try expectMatches(alloc, "a$b", "ab", false);
    try expectMatches(alloc, "^a|^b", "ax", true);
    try expectMatches(alloc, "^a|^b", "bx", true);
    try expectMatches(alloc, "^a|^b", "xa", false);
}

test "classes and escapes" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "[a-c]x", "ax", true);
    try expectMatches(alloc, "[a-c]x", "bx", true);
    try expectMatches(alloc, "[a-c]x", "dx", false);
    try expectMatches(alloc, "[^a]b", "cb", true);
    try expectMatches(alloc, "[^a]b", "ab", false);
    try expectMatches(alloc, "[^a]b", "b", false);
    try expectMatches(alloc, "[]a]", "]", true);
    try expectMatches(alloc, "[^]a]", "b", true);
    try expectMatches(alloc, "[^]a]", "]", false);
    try expectMatches(alloc, "[a-]", "-", true);
    try expectMatches(alloc, "[-a]", "-", true);
    try expectMatches(alloc, "\\d+", "abc123", true);
    try expectMatches(alloc, "\\d+", "abc", false);
    try expectMatches(alloc, "\\D+", "abc", true);
    try expectMatches(alloc, "\\D+", "123", false);
    try expectMatches(alloc, "\\w\\s\\W\\S", "a !x", true);
    try expectMatches(alloc, "\\w\\s\\W\\S", "a bx", false);
    try expectMatches(alloc, "\\w\\s\\W\\S", "a ! ", false);
    try expectMatches(alloc, "a\\.b", "a.b", true);
    try expectMatches(alloc, "a\\.b", "axb", false);
    try expectMatches(alloc, "a\\|b", "a|b", true);
    try expectMatches(alloc, "a\\(b\\)", "a(b)", true);
    try expectMatches(alloc, "a\\\\b", "a\\b", true);
    try expectMatches(alloc, "a\\/b", "a/b", true);
    try expectMatches(alloc, "a\\-b", "a-b", true);
    try expectMatches(alloc, "a\\{2\\}", "a{2}", true);
    try expectMatches(alloc, "a.b", "axb", true);
    try expectMatches(alloc, "a.b", "a\nb", true);
    try expectMatches(alloc, "a.b", "ab", false);
}

test "repetition quantifiers" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "colou?r", "color", true);
    try expectMatches(alloc, "colou?r", "colour", true);
    try expectMatches(alloc, "colou?r", "colouur", false);
    try expectMatches(alloc, "ab+c", "abc", true);
    try expectMatches(alloc, "ab+c", "abbc", true);
    try expectMatches(alloc, "ab+c", "ac", false);
    try expectMatches(alloc, "ab*c", "ac", true);
    try expectMatches(alloc, "ab*c", "abbbc", true);
    try expectMatches(alloc, "ab*c", "adc", false);
    try expectMatches(alloc, "a*?b", "aab", true);
    try expectMatches(alloc, "a+?b", "ab", true);
    try expectMatches(alloc, "a+?b", "b", false);
    try expectMatches(alloc, "a??b", "b", true);
    try expectMatches(alloc, "^(ab)+$", "abab", true);
    try expectMatches(alloc, "^(ab)+$", "aba", false);
}

test "invalid patterns are rejected" {
    const alloc = std.testing.allocator;
    const bad = [_][]const u8{
        "(",     ")",    "(a",  "[a",    "[]",      "[^]",
        "*",     "*a",   "+a",  "?a",    "a|*",     "a**",
        "a+*",   "a???", "\\",  "[z-a]", "[a-\\d]", "(?=a)",
        "(?i)a", "\\b",  "\\B", "\\n",   "\\t",     "\\1",
        "a{2}",  "a{",   "}",   "[\\b]",
    };
    for (bad) |pattern| {
        try expectInvalid(alloc, pattern);
    }
}

test "size and nesting limits" {
    const alloc = std.testing.allocator;

    var too_deep: [max_group_depth * 2 + 3]u8 = undefined;
    @memset(too_deep[0 .. max_group_depth + 1], '(');
    too_deep[max_group_depth + 1] = 'a';
    @memset(too_deep[max_group_depth + 2 ..], ')');
    try expectInvalid(alloc, &too_deep);

    var max_deep: [max_group_depth * 2 + 1]u8 = undefined;
    @memset(max_deep[0..max_group_depth], '(');
    max_deep[max_group_depth] = 'a';
    @memset(max_deep[max_group_depth + 1 ..], ')');
    try expectMatches(alloc, &max_deep, "a", true);

    var at_limit: [max_pattern_bytes]u8 = @splat('a');
    try expectMatches(alloc, &at_limit, &at_limit, true);

    var over_limit: [max_pattern_bytes + 1]u8 = @splat('a');
    try expectTooLong(alloc, &over_limit);

    // 1024 pipes emit 2049 instructions, within max_program_insts.
    var max_pipes: [max_pattern_bytes]u8 = @splat('|');
    try expectMatches(alloc, &max_pipes, "x", true);

    // Exercise max_program_insts directly: 2047 pipes emit 4095 instructions
    // (fits in 4096), while 2048 pipes emit 4097 instructions (past 4096).
    var fits_program: [max_program_insts / 2 - 1]u8 = @splat('|');
    var compiled_max = try compileProgram(alloc, &fits_program);
    defer compiled_max.deinit(alloc);
    try std.testing.expect(compiled_max.matches("x"));

    var over_program: [max_program_insts / 2]u8 = @splat('|');
    if (compileProgram(alloc, &over_program)) |value| {
        var re = value;
        re.deinit(alloc);
        return error.ExpectedPatternTooLong;
    } else |err| {
        try std.testing.expectEqual(error.PatternTooLong, err);
    }

    // Wide alternation inside limits compiles without deep recursion.
    var wide_buf: [601]u8 = undefined;
    var i: usize = 0;
    while (i < 600) : (i += 2) {
        wide_buf[i] = 'a';
        wide_buf[i + 1] = '|';
    }
    wide_buf[600] = 'z';
    try expectMatches(alloc, &wide_buf, "z", true);
    try expectMatches(alloc, &wide_buf, "q", false);
}

test "utf-8 literals, quantifiers, and invalid bytes" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "café", "my café", true);
    try expectMatches(alloc, "café", "my cafe", false);
    try expectMatches(alloc, "^日本語$", "日本語", true);
    try expectMatches(alloc, "^日本語$", "x日本語", false);
    try expectMatches(alloc, "✓ ready", "build ✓ ready", true);
    try expectMatches(alloc, "(café|naïve)", "naïve", true);
    try expectMatches(alloc, "(café|naïve)", "other", false);

    // Quantifiers repeat a whole valid UTF-8 sequence, not only its last byte.
    try expectMatches(alloc, "^café?$", "caf", true);
    try expectMatches(alloc, "^café?$", "café", true);
    try expectMatches(alloc, "^café?$", "caf\xc3", false);
    try expectMatches(alloc, "^é+$", "é", true);
    try expectMatches(alloc, "^é+$", "éé", true);
    try expectMatches(alloc, "^é+$", "\xc3\xa9\xa9", false);

    // Raw invalid UTF-8 bytes never crash or hang.
    try expectMatches(alloc, ".*", "\xff\xfe\xc3", true);
    try expectMatches(alloc, "ready", "\xffready\xfe", true);
    try expectMatches(alloc, "^\xff+$", "\xff\xff", true);
    try expectMatches(alloc, "^\xff+$", "\xfe", false);
}

test "pathological patterns run in linear time" {
    const alloc = std.testing.allocator;

    const many_a = try alloc.alloc(u8, 20_000);
    defer alloc.free(many_a);
    @memset(many_a, 'a');

    for ([_][]const u8{ "(a*)*b", "(a+)+b", "((a|a)+)+b" }) |pattern| {
        var re = try compile(alloc, pattern);
        defer re.deinit(alloc);
        try std.testing.expect(!re.matches(many_a));
    }

    // Classic exponential backtracking trap: a?^30 a^30 against a^30.
    const n = 30;
    var trap: [n * 3]u8 = undefined;
    for (0..n) |idx| {
        trap[idx * 2] = 'a';
        trap[idx * 2 + 1] = '?';
    }
    @memset(trap[n * 2 ..], 'a');

    var re = try compile(alloc, &trap);
    defer re.deinit(alloc);
    try std.testing.expect(re.matches(many_a[0..n]));
    try std.testing.expect(!re.matches(many_a[0 .. n - 1]));
}

test "matches is repeatable without allocation" {
    const alloc = std.testing.allocator;
    var re = try compile(alloc, "^(ready|listening on \\d+)$");
    defer re.deinit(alloc);

    try std.testing.expect(re.matches("ready"));
    try std.testing.expect(re.matches("listening on 8080"));
    try std.testing.expect(!re.matches("not ready"));
    try std.testing.expect(re.matches("ready"));
}

test "compile frees all memory on allocation failure" {
    const NoResize = struct {
        child: std.mem.Allocator,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawAlloc(len, alignment, ret_addr);
        }

        fn resizeFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }

        fn remapFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };

    const run = struct {
        fn check(alloc: std.mem.Allocator) !void {
            var re = try compile(alloc, "^(?:[a-z]+|\\d+)_end$");
            defer re.deinit(alloc);
            try std.testing.expect(re.matches("abc_end"));
        }
    }.check;

    var no_resize: NoResize = .{ .child = std.testing.allocator };
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), run, .{});
}

test "diagnose identifies unsupported constructs with exact byte offsets and returns null for valid patterns" {
    const cases = [_]struct { pattern: []const u8, kind: ProblemKind, offset: usize, snippet: []const u8 }{
        .{ .pattern = "(?i)error", .kind = .inline_flag, .offset = 0, .snippet = "(?i)" },
        .{ .pattern = "(?i)\\bfail\\b", .kind = .inline_flag, .offset = 0, .snippet = "(?i)" },
        .{ .pattern = "(?i).*(error|failed|failure).*", .kind = .inline_flag, .offset = 0, .snippet = "(?i)" },
        .{ .pattern = "(?i)(migration.*(complete|finished)|\\b(error|fatal)\\b|^done[.!]?$)", .kind = .inline_flag, .offset = 0, .snippet = "(?i)" },
        .{ .pattern = "foo(?m)bar", .kind = .inline_flag, .offset = 3, .snippet = "(?m)" },
        .{ .pattern = "(?s)a", .kind = .inline_flag, .offset = 0, .snippet = "(?s)" },
        .{ .pattern = "(?x)a", .kind = .inline_flag, .offset = 0, .snippet = "(?x)" },
        .{ .pattern = "^(STATE=(MERGED|CLOSED)\\b|CHECK_FAILED|ERROR:)", .kind = .word_boundary, .offset = 23, .snippet = "\\b" },
        .{ .pattern = "\\Bfoo", .kind = .word_boundary, .offset = 0, .snippet = "\\B" },
        .{ .pattern = "^\\s*(10[1-9]|1[1-9][0-9]|[2-9][0-9]{2}|[1-9][0-9]{3,})\\s*$", .kind = .counted_repeat, .offset = 35, .snippet = "{2}" },
        .{ .pattern = "[1-9][0-9]{3,}", .kind = .counted_repeat, .offset = 10, .snippet = "{3,}" },
        .{ .pattern = "a{2,4}", .kind = .counted_repeat, .offset = 1, .snippet = "{2,4}" },
        .{ .pattern = "status=(?!200$)", .kind = .lookaround, .offset = 7, .snippet = "(?!" },
        .{ .pattern = "^.*status=(?!200$).*$", .kind = .lookaround, .offset = 10, .snippet = "(?!" },
        .{ .pattern = "(?=foo)bar", .kind = .lookaround, .offset = 0, .snippet = "(?=" },
        .{ .pattern = "(?<=foo)bar", .kind = .lookaround, .offset = 0, .snippet = "(?<=" },
        .{ .pattern = "(?<!foo)bar", .kind = .lookaround, .offset = 0, .snippet = "(?<!" },
        .{ .pattern = "(a)\\1", .kind = .backreference, .offset = 3, .snippet = "\\1" },
        .{ .pattern = "(a)(b)\\9", .kind = .backreference, .offset = 6, .snippet = "\\9" },
        .{ .pattern = "a)", .kind = .unmatched_close, .offset = 1, .snippet = ")" },
        .{ .pattern = "foo(bar", .kind = .unclosed_group, .offset = 3, .snippet = "(" },
        .{ .pattern = "foo[a-z", .kind = .unclosed_class, .offset = 3, .snippet = "[" },
        .{ .pattern = "*a", .kind = .dangling_quantifier, .offset = 0, .snippet = "*" },
        .{ .pattern = "a**", .kind = .dangling_quantifier, .offset = 2, .snippet = "*" },
        .{ .pattern = "|+", .kind = .dangling_quantifier, .offset = 1, .snippet = "+" },
        .{ .pattern = "[0-9]{2\x1b}", .kind = .other, .offset = 5, .snippet = "{" },
        .{ .pattern = "[z-a]", .kind = .other, .offset = 0, .snippet = "[" },
        .{ .pattern = "(?<name>a)", .kind = .other, .offset = 0, .snippet = "(?<" },
        .{ .pattern = "[\\b]", .kind = .other, .offset = 1, .snippet = "\\b" },
    };

    for (cases) |case| {
        const problem = diagnose(case.pattern) orelse return error.ExpectedProblem;
        try std.testing.expectEqual(case.kind, problem.kind);
        try std.testing.expectEqual(case.offset, problem.offset);
        try std.testing.expectEqualStrings(case.snippet, case.pattern[problem.offset .. problem.offset + problem.len]);
    }

    for ([_][]const u8{ "", "(?:foo|bar)", "\\(", "[{]", "a\\{", "[Ee]rror", "^done[.!]?$", "a\\{2\\}" }) |valid| {
        try std.testing.expect(diagnose(valid) == null);
    }
}

test "regex stream agrees with whole text on anchors across repeated resets" {
    const alloc = std.testing.allocator;
    const patterns = [_][]const u8{ "", "^$", "$^", "$", "^a$", "a$b", "^(a$)+$", "^($+)*$", "a$$", "foo\\d+$" };
    const inputs = [_][]const u8{ "", "a", "aa", "ab", "foo42", "xfoo42y" };
    for (patterns) |pattern| {
        var re = try compile(alloc, pattern);
        defer re.deinit(alloc);
        var stream: Stream = .{ .re = re };
        for (inputs) |text| {
            stream.reset();
            for (text) |byte| stream.feedByte(byte);
            try std.testing.expectEqual(re.matches(text), stream.finish());
        }
    }
}
