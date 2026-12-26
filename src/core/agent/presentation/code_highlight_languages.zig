const std = @import("std");

const Allocator = std.mem.Allocator;

pub const KeywordCase = enum {
    sensitive,
    ascii_insensitive,
};

pub const BlockComment = struct {
    start: []const u8,
    end: []const u8,
};

const BlockCommentKind = enum(u8) {
    none,
    c_style,
    xml,
    powershell,
    haskell,
    lua,

    fn fromSpec(spec: ?*const BlockComment) BlockCommentKind {
        const delimiters = spec orelse return .none;
        if (std.mem.eql(u8, delimiters.start, "/*") and std.mem.eql(u8, delimiters.end, "*/")) return .c_style;
        if (std.mem.eql(u8, delimiters.start, "<!--") and std.mem.eql(u8, delimiters.end, "-->")) return .xml;
        if (std.mem.eql(u8, delimiters.start, "<#") and std.mem.eql(u8, delimiters.end, "#>")) return .powershell;
        if (std.mem.eql(u8, delimiters.start, "{-") and std.mem.eql(u8, delimiters.end, "-}")) return .haskell;
        if (std.mem.eql(u8, delimiters.start, "--[[") and std.mem.eql(u8, delimiters.end, "]]")) return .lua;
        @compileError("unsupported block comment delimiter pair");
    }

    fn comment(self: BlockCommentKind) ?BlockComment {
        const table = [_]struct { start_off: u8, start_len: u8, end_off: u8, end_len: u8 }{
            .{ .start_off = 0, .start_len = 2, .end_off = 2, .end_len = 2 }, // /* */
            .{ .start_off = 4, .start_len = 4, .end_off = 8, .end_len = 3 }, // <!-- -->
            .{ .start_off = 11, .start_len = 2, .end_off = 13, .end_len = 2 }, // <# #>
            .{ .start_off = 15, .start_len = 2, .end_off = 17, .end_len = 2 }, // {- -}
            .{ .start_off = 19, .start_len = 4, .end_off = 23, .end_len = 2 }, // --[[ ]]
        };
        const bytes = "/**/" ++ "<!---->" ++ "<##>" ++ "{--}" ++ "--[[]]";
        const idx = @backingInt(self);
        if (idx == 0) return null;
        const entry = table[idx - 1];
        return .{
            .start = bytes[entry.start_off..][0..entry.start_len],
            .end = bytes[entry.end_off..][0..entry.end_len],
        };
    }
};

pub const Detection = enum(u8) {
    none,
    typescript_assertion,
    json,
    shell_shebang,
    python_header,
    sql_select,
    dockerfile_from,
    go_package,
    rust_function,
    diff_patch,
};

const ProfileSpec = struct {
    label: []const u8,
    aliases: []const u8,
    line_comments: []const u8 = "",
    block_comment: ?*const BlockComment = null,
    quotes: []const u8 = &.{},
    operators: []const u8 = &.{},
    dollar_vars: bool = false,
    dash_flags: bool = false,
    command_words: bool = false,
    bare_numbers: bool = true,
    diff_lines: bool = false,
    keywords: []const u8 = "",
    literals: []const u8 = "",
    keyword_case: KeywordCase = .sensitive,
    detection: Detection = .none,
};

pub const Profile = struct {
    label_off: u16,
    aliases_off: u16,
    line_comments_off: u16,
    quotes_off: u16,
    operators_off: u16,
    keywords_off: u16,
    literals_off: u16,
    keywords_len: u16,
    literals_len: u16,
    label_len: u8,
    aliases_len: u8,
    line_comments_len: u8,
    quotes_len: u8,
    operators_len: u8,
    block_comment_kind: BlockCommentKind,
    keyword_case: KeywordCase,
    detection: Detection,
    /// `$name`-style variables take the keyword color.
    dollar_vars: bool,
    /// A dash at a word boundary opens a flag token (`-n`, `--json`) in the
    /// number color.
    dash_flags: bool,
    /// The first word of each command (after start, a pipe or logical
    /// operator, `;`, `&`, `$(`, or a control keyword) takes the keyword
    /// color. Mirrors how the bash grammar scopes command words vs arguments.
    command_words: bool,
    /// When false, bare number arguments stay plain and only file
    /// descriptors glued to a redirect take the number color.
    bare_numbers: bool,
    /// Diff patches paint line-wise (+/-, hunks, file headers) instead of
    /// running the tokenizer.
    diff_lines: bool,

    pub fn label(self: Profile) []const u8 {
        return poolSlice(self.label_off, self.label_len);
    }

    pub fn aliases(self: Profile) []const u8 {
        return poolSlice(self.aliases_off, self.aliases_len);
    }

    pub fn lineComments(self: Profile) []const u8 {
        return poolSlice(self.line_comments_off, self.line_comments_len);
    }

    pub fn blockComment(self: Profile) ?BlockComment {
        return self.block_comment_kind.comment();
    }

    pub fn quotes(self: Profile) []const u8 {
        return poolSlice(self.quotes_off, self.quotes_len);
    }

    pub fn operators(self: Profile) []const u8 {
        return poolSlice(self.operators_off, self.operators_len);
    }

    pub fn keywords(self: Profile) []const u8 {
        return poolSlice(self.keywords_off, self.keywords_len);
    }

    pub fn literals(self: Profile) []const u8 {
        return poolSlice(self.literals_off, self.literals_len);
    }
};

// Kept out of line so callers that never highlight a code block do not pin `pool`.
noinline fn poolSlice(off: u16, len: usize) []const u8 {
    return pool[off..][0..len];
}

const double_quote = &[_]u8{'"'};
const double_single_quotes = &[_]u8{ '"', '\'' };
const shell_quotes = &[_]u8{ '"', '\'', '`' };

fn packedWordsLen(comptime words: anytype) usize {
    @setEvalBranchQuota(10_000);
    comptime var len: usize = 0;
    inline for (words) |word| {
        if (word.len > std.math.maxInt(u8)) @compileError("syntax word is too long");
        len += 1 + word.len;
    }
    return len;
}

pub fn packWords(comptime words: anytype) [packedWordsLen(words)]u8 {
    @setEvalBranchQuota(100_000);
    var result: [packedWordsLen(words)]u8 = undefined;
    comptime var offset: usize = 0;
    inline for (words) |word| {
        result[offset] = word.len;
        offset += 1;
        @memcpy(result[offset..][0..word.len], word);
        offset += word.len;
    }
    return result;
}

test "packed syntax words retain exact boundaries" {
    for (profiles) |profile| {
        for ([_][]const u8{ profile.aliases(), profile.lineComments(), profile.keywords(), profile.literals() }) |words| {
            var offset: usize = 0;
            while (offset < words.len) {
                const len = words[offset];
                offset += 1;
                const end = offset + len;
                try std.testing.expect(end <= words.len);
                try std.testing.expect(len > 0);
                offset = end;
            }
            try std.testing.expectEqual(words.len, offset);
        }
    }
}

const profile_specs = [_]ProfileSpec{
    .{
        .label = "zig",
        .aliases = &packWords(.{"zig"}),
        .line_comments = &packWords(.{"//"}),
        .quotes = double_quote,
        .keywords = &packWords(.{ "const", "var", "fn", "pub", "return", "if", "else", "while", "for", "struct", "enum", "union", "try", "catch", "comptime", "defer", "errdefer", "async", "await", "anytype", "void" }),
    },
    .{
        .label = "ts",
        .aliases = &packWords(.{ "js", "jsx", "javascript", "ts", "tsx", "typescript" }),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = shell_quotes,
        .keywords = &packWords(.{ "const", "let", "var", "function", "class", "interface", "type", "export", "import", "from", "return", "if", "else", "for", "while", "async", "await", "new", "extends", "implements", "public", "private", "readonly" }),
        .literals = &packWords(.{ "true", "false", "null", "undefined" }),
        .detection = .typescript_assertion,
    },
    .{
        .label = "json",
        .aliases = &packWords(.{"json"}),
        .quotes = double_quote,
        .literals = &packWords(.{ "true", "false", "null" }),
        .detection = .json,
    },
    .{
        .label = "sh",
        .aliases = &packWords(.{ "sh", "bash", "zsh", "shell", "shellscript" }),
        .line_comments = &packWords(.{"#"}),
        // Backticks are code, not strings, in shell.
        .quotes = double_single_quotes,
        .operators = "&|;<>*",
        .dollar_vars = true,
        .dash_flags = true,
        .command_words = true,
        .bare_numbers = false,
        .detection = .shell_shebang,
    },
    .{
        .label = "python",
        .aliases = &packWords(.{ "python", "py" }),
        .line_comments = &packWords(.{"#"}),
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "def", "class", "return", "if", "elif", "else", "for", "while", "in", "import", "from", "as", "try", "except", "with", "lambda", "async", "await", "pass", "raise", "yield", "match", "case" }),
        .literals = &packWords(.{ "True", "False", "None" }),
        .detection = .python_header,
    },
    .{
        .label = "yaml",
        .aliases = &packWords(.{ "yaml", "yml" }),
        .line_comments = &packWords(.{"#"}),
        .quotes = double_single_quotes,
        .literals = &packWords(.{ "true", "false", "null", "yes", "no", "on", "off" }),
    },
    .{
        .label = "toml",
        .aliases = &packWords(.{"toml"}),
        .line_comments = &packWords(.{"#"}),
        .quotes = double_single_quotes,
        .literals = &packWords(.{ "true", "false" }),
    },
    .{
        .label = "sql",
        .aliases = &packWords(.{"sql"}),
        .line_comments = &packWords(.{"--"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "select", "from", "where", "join", "left", "right", "inner", "outer", "on", "insert", "into", "values", "update", "set", "delete", "create", "alter", "drop", "table", "index", "group", "by", "order", "having", "limit", "as", "and", "or", "not", "distinct", "union" }),
        .literals = &packWords(.{ "true", "false", "null" }),
        .keyword_case = .ascii_insensitive,
        .detection = .sql_select,
    },
    .{
        .label = "dockerfile",
        .aliases = &packWords(.{ "dockerfile", "docker" }),
        .line_comments = &packWords(.{"#"}),
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "from", "run", "cmd", "entrypoint", "copy", "add", "workdir", "env", "arg", "expose", "volume", "user", "label", "onbuild", "stopsignal", "healthcheck", "shell", "maintainer" }),
        .keyword_case = .ascii_insensitive,
        .detection = .dockerfile_from,
    },
    .{
        .label = "rust",
        .aliases = &packWords(.{ "rust", "rs" }),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "fn", "let", "mut", "pub", "struct", "enum", "impl", "trait", "use", "mod", "crate", "return", "if", "else", "match", "for", "while", "loop", "async", "await", "move", "where", "self", "super" }),
        .literals = &packWords(.{ "true", "false", "None", "Some" }),
        .detection = .rust_function,
    },
    .{
        .label = "go",
        .aliases = &packWords(.{"go"}),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = &[_]u8{ '"', '`' },
        .keywords = &packWords(.{ "package", "import", "func", "var", "const", "type", "struct", "interface", "return", "if", "else", "for", "range", "switch", "case", "go", "defer", "select", "chan", "map" }),
        .literals = &packWords(.{ "true", "false", "nil" }),
        .detection = .go_package,
    },
    .{
        .label = "c",
        .aliases = &packWords(.{ "c", "h", "m", "mm" }),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern", "float", "for", "goto", "if", "int", "long", "return", "short", "signed", "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned", "void", "volatile", "while" }),
        .literals = &packWords(.{ "true", "false", "NULL" }),
    },
    .{
        .label = "cpp",
        .aliases = &packWords(.{ "cpp", "c++", "cc", "cxx", "hpp" }),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "auto", "bool", "class", "const", "constexpr", "decltype", "delete", "enum", "explicit", "friend", "inline", "namespace", "new", "nullptr", "private", "protected", "public", "template", "this", "typename", "using", "virtual", "void" }),
        .literals = &packWords(.{ "true", "false", "nullptr", "NULL" }),
    },
    .{
        .label = "csharp",
        .aliases = &packWords(.{ "csharp", "cs" }),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "class", "namespace", "using", "public", "private", "protected", "internal", "static", "void", "string", "int", "var", "new", "return", "if", "else", "for", "foreach", "while", "async", "await", "interface", "record", "get", "set" }),
        .literals = &packWords(.{ "true", "false", "null" }),
    },
    .{
        .label = "java",
        .aliases = &packWords(.{"java"}),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "class", "interface", "package", "import", "public", "private", "protected", "static", "final", "void", "new", "return", "if", "else", "for", "while", "try", "catch", "throws", "extends", "implements", "record", "var" }),
        .literals = &packWords(.{ "true", "false", "null" }),
    },
    .{
        .label = "kotlin",
        .aliases = &packWords(.{ "kotlin", "kt", "kts" }),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "fun", "val", "var", "class", "object", "interface", "package", "import", "public", "private", "return", "if", "else", "when", "for", "while", "try", "catch", "data", "sealed", "suspend" }),
        .literals = &packWords(.{ "true", "false", "null" }),
    },
    .{
        .label = "php",
        .aliases = &packWords(.{"php"}),
        .line_comments = &packWords(.{ "//", "#" }),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "function", "class", "public", "private", "protected", "namespace", "use", "return", "if", "else", "foreach", "for", "while", "try", "catch", "new", "static", "const", "echo", "yield" }),
        .literals = &packWords(.{ "true", "false", "null" }),
    },
    .{
        .label = "ruby",
        .aliases = &packWords(.{ "ruby", "rb" }),
        .line_comments = &packWords(.{"#"}),
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "def", "class", "module", "end", "return", "if", "elsif", "else", "unless", "case", "when", "do", "while", "for", "in", "begin", "rescue", "require", "attr_reader" }),
        .literals = &packWords(.{ "true", "false", "nil" }),
    },
    .{
        .label = "swift",
        .aliases = &packWords(.{"swift"}),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "func", "let", "var", "class", "struct", "enum", "protocol", "extension", "import", "public", "private", "return", "if", "else", "guard", "for", "while", "switch", "case", "async", "await", "throws", "try" }),
        .literals = &packWords(.{ "true", "false", "nil" }),
    },
    .{
        .label = "powershell",
        .aliases = &packWords(.{ "powershell", "ps1", "pwsh", "ps" }),
        .line_comments = &packWords(.{"#"}),
        .block_comment = &.{ .start = "<#", .end = "#>" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "function", "param", "if", "else", "elseif", "foreach", "for", "while", "switch", "return", "throw", "try", "catch", "finally", "begin", "process", "end", "filter", "class", "enum" }),
        .literals = &packWords(.{ "true", "false", "null" }),
        .keyword_case = .ascii_insensitive,
    },
    .{
        .label = "lua",
        .aliases = &packWords(.{"lua"}),
        .line_comments = &packWords(.{"--"}),
        .block_comment = &.{ .start = "--[[", .end = "]]" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while" }),
        .literals = &packWords(.{ "true", "false", "nil" }),
    },
    .{
        .label = "html",
        .aliases = &packWords(.{ "html", "htm", "vue", "svelte" }),
        .block_comment = &.{ .start = "<!--", .end = "-->" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "html", "head", "body", "main", "header", "footer", "section", "article", "div", "span", "a", "p", "script", "style", "link", "meta", "title", "button", "input", "form", "img", "ul", "li" }),
    },
    .{
        .label = "xml",
        .aliases = &packWords(.{"xml"}),
        .block_comment = &.{ .start = "<!--", .end = "-->" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "xml", "version", "encoding", "DOCTYPE", "CDATA" }),
    },
    .{
        .label = "css",
        .aliases = &packWords(.{"css"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "color", "background", "display", "position", "margin", "padding", "border", "font", "width", "height", "flex", "grid", "align", "justify", "transition", "transform", "animation", "media" }),
    },
    .{
        .label = "hcl",
        .aliases = &packWords(.{ "hcl", "terraform", "tf" }),
        .line_comments = &packWords(.{ "#", "//" }),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "resource", "module", "variable", "output", "provider", "terraform", "locals", "data", "dynamic", "for_each", "count" }),
        .literals = &packWords(.{ "true", "false", "null" }),
    },
    .{
        .label = "make",
        .aliases = &packWords(.{ "make", "makefile", "mk" }),
        .line_comments = &packWords(.{"#"}),
        .dollar_vars = true,
    },
    .{
        .label = "ini",
        .aliases = &packWords(.{ "ini", "conf", "cfg", "editorconfig" }),
        .line_comments = &packWords(.{ "#", ";" }),
    },
    .{
        .label = "dotenv",
        .aliases = &packWords(.{ "dotenv", "env" }),
        .line_comments = &packWords(.{"#"}),
    },
    .{
        .label = "graphql",
        .aliases = &packWords(.{ "graphql", "gql" }),
        .line_comments = &packWords(.{"#"}),
        .quotes = double_quote,
        .keywords = &packWords(.{ "query", "mutation", "subscription", "fragment", "on", "type", "input", "interface", "enum", "union", "scalar", "schema", "extend", "implements", "directive" }),
        .literals = &packWords(.{ "true", "false", "null" }),
    },
    .{
        .label = "dart",
        .aliases = &packWords(.{"dart"}),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "const", "final", "var", "class", "extends", "with", "implements", "mixin", "enum", "if", "else", "for", "while", "return", "async", "await", "new", "static", "import", "export", "void" }),
        .literals = &packWords(.{ "true", "false", "null" }),
    },
    .{
        .label = "scala",
        .aliases = &packWords(.{ "scala", "sc" }),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_quote,
        .keywords = &packWords(.{ "val", "var", "def", "class", "object", "trait", "extends", "with", "package", "import", "if", "else", "for", "while", "yield", "match", "case", "return", "new", "type", "given", "override" }),
        .literals = &packWords(.{ "true", "false", "null" }),
    },
    .{
        .label = "elixir",
        .aliases = &packWords(.{ "elixir", "ex", "exs" }),
        .line_comments = &packWords(.{"#"}),
        .quotes = double_quote,
        .keywords = &packWords(.{ "def", "defmodule", "defp", "defmacro", "defguard", "do", "end", "fn", "if", "else", "unless", "case", "cond", "when", "with", "for", "try", "rescue", "after", "alias", "import", "require", "use" }),
        .literals = &packWords(.{ "true", "false", "nil" }),
    },
    .{
        .label = "haskell",
        .aliases = &packWords(.{ "haskell", "hs" }),
        .line_comments = &packWords(.{"--"}),
        .block_comment = &.{ .start = "{-", .end = "-}" },
        .quotes = double_quote,
        .keywords = &packWords(.{ "module", "where", "import", "data", "type", "newtype", "class", "instance", "deriving", "if", "then", "else", "case", "of", "do", "let", "in", "infix", "infixl", "infixr" }),
        .literals = &packWords(.{ "True", "False" }),
    },
    .{
        .label = "perl",
        .aliases = &packWords(.{ "perl", "pl", "pm" }),
        .line_comments = &packWords(.{"#"}),
        .quotes = shell_quotes,
        .dollar_vars = true,
        .keywords = &packWords(.{ "my", "our", "sub", "use", "package", "if", "else", "elsif", "unless", "while", "for", "foreach", "return", "local", "state", "say", "print", "die", "warn", "eval", "do", "require" }),
        .literals = &packWords(.{"undef"}),
    },
    .{
        .label = "r",
        .aliases = &packWords(.{"r"}),
        .line_comments = &packWords(.{"#"}),
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "function", "if", "else", "for", "while", "repeat", "break", "next", "return", "in", "library", "require" }),
        .literals = &packWords(.{ "TRUE", "FALSE", "NULL", "NA" }),
    },
    .{
        .label = "groovy",
        .aliases = &packWords(.{ "groovy", "gradle" }),
        .line_comments = &packWords(.{"//"}),
        .block_comment = &.{ .start = "/*", .end = "*/" },
        .quotes = double_single_quotes,
        .keywords = &packWords(.{ "def", "class", "interface", "enum", "if", "else", "for", "while", "return", "new", "try", "catch", "finally", "throw", "package", "import", "extends", "implements", "static", "final", "void" }),
        .literals = &packWords(.{ "true", "false", "null" }),
    },
    .{
        .label = "nginx",
        .aliases = &packWords(.{"nginx"}),
        .line_comments = &packWords(.{"#"}),
        .keywords = &packWords(.{ "server", "location", "listen", "root", "proxy_pass", "set", "return", "rewrite", "if", "error_page", "access_log", "include", "upstream", "worker_processes", "events", "http" }),
    },
    .{
        // Inline code spans color as strings; prose numbers stay plain.
        .label = "markdown",
        .aliases = &packWords(.{ "md", "markdown", "mdx" }),
        .block_comment = &.{ .start = "<!--", .end = "-->" },
        .quotes = &.{'`'},
        .bare_numbers = false,
    },
    .{
        // Explicit opt-out of highlighting; kept byte-identical.
        .label = "text",
        .aliases = &packWords(.{ "text", "txt", "plain", "plaintext" }),
        .bare_numbers = false,
    },
    .{
        .label = "diff",
        .aliases = &packWords(.{ "diff", "patch" }),
        .diff_lines = true,
        .detection = .diff_patch,
    },
};

fn rawPoolCapacity(comptime specs: []const ProfileSpec) usize {
    var total: usize = 0;
    for (specs) |spec| {
        total += spec.label.len + spec.aliases.len + spec.line_comments.len +
            spec.quotes.len + spec.operators.len + spec.keywords.len + spec.literals.len;
    }
    return total;
}

fn packProfileTable(comptime specs: []const ProfileSpec) struct {
    blob_len: usize,
    blob: [rawPoolCapacity(specs)]u8,
    entries: [specs.len]Profile,
} {
    @setEvalBranchQuota(2_000_000);
    var blob: [rawPoolCapacity(specs)]u8 = undefined;
    var blob_len: usize = 0;
    var entries: [specs.len]Profile = undefined;

    const intern = struct {
        fn put(buf: []u8, len: *usize, bytes: []const u8) u16 {
            if (bytes.len == 0) return 0;
            if (std.mem.find(u8, buf[0..len.*], bytes)) |existing| {
                return @intCast(existing);
            }
            const off = len.*;
            if (off + bytes.len > std.math.maxInt(u16)) @compileError("packed language pool exceeds u16");
            @memcpy(buf[off..][0..bytes.len], bytes);
            len.* = off + bytes.len;
            return @intCast(off);
        }
    }.put;

    for (specs, 0..) |spec, i| {
        if (spec.label.len > std.math.maxInt(u8)) @compileError("profile label exceeds u8");
        if (spec.aliases.len > std.math.maxInt(u8)) @compileError("profile aliases exceed u8");
        if (spec.line_comments.len > std.math.maxInt(u8)) @compileError("profile line_comments exceed u8");
        if (spec.quotes.len > std.math.maxInt(u8)) @compileError("profile quotes exceed u8");
        if (spec.operators.len > std.math.maxInt(u8)) @compileError("profile operators exceed u8");
        if (spec.keywords.len > std.math.maxInt(u16)) @compileError("profile keywords exceed u16");
        if (spec.literals.len > std.math.maxInt(u16)) @compileError("profile literals exceed u16");

        entries[i] = .{
            .label_off = intern(&blob, &blob_len, spec.label),
            .aliases_off = intern(&blob, &blob_len, spec.aliases),
            .line_comments_off = intern(&blob, &blob_len, spec.line_comments),
            .quotes_off = intern(&blob, &blob_len, spec.quotes),
            .operators_off = intern(&blob, &blob_len, spec.operators),
            .keywords_off = intern(&blob, &blob_len, spec.keywords),
            .literals_off = intern(&blob, &blob_len, spec.literals),
            .keywords_len = @intCast(spec.keywords.len),
            .literals_len = @intCast(spec.literals.len),
            .label_len = @intCast(spec.label.len),
            .aliases_len = @intCast(spec.aliases.len),
            .line_comments_len = @intCast(spec.line_comments.len),
            .quotes_len = @intCast(spec.quotes.len),
            .operators_len = @intCast(spec.operators.len),
            .block_comment_kind = BlockCommentKind.fromSpec(spec.block_comment),
            .keyword_case = spec.keyword_case,
            .detection = spec.detection,
            .dollar_vars = spec.dollar_vars,
            .dash_flags = spec.dash_flags,
            .command_words = spec.command_words,
            .bare_numbers = spec.bare_numbers,
            .diff_lines = spec.diff_lines,
        };
    }

    return .{
        .blob_len = blob_len,
        .blob = blob,
        .entries = entries,
    };
}

const packed_table = packProfileTable(&profile_specs);
const pool: [packed_table.blob_len]u8 = packed_table.blob[0..packed_table.blob_len].*;
const profiles: [profile_specs.len]Profile = packed_table.entries;

// Kept out of line so cold-rodata pruning can compress `profiles` and `pool` when uncalled.
pub noinline fn resolve(label: []const u8) ?*const Profile {
    for (&profiles) |*profile| {
        const alias_bytes = profile.aliases();
        var offset: usize = 0;
        while (offset < alias_bytes.len) {
            const len = alias_bytes[offset];
            offset += 1;
            const alias = alias_bytes[offset..][0..len];
            offset += len;
            if (std.ascii.eqlIgnoreCase(label, alias)) return profile;
        }
    }
    return null;
}

pub noinline fn infer(alloc: Allocator, source: []const u8) ?*const Profile {
    for (&profiles) |*profile| {
        if (matchesDetection(alloc, profile.detection, source)) return profile;
    }
    return null;
}

fn matchesDetection(alloc: Allocator, detection: Detection, source: []const u8) bool {
    return switch (detection) {
        .none => false,
        .typescript_assertion => matchesTypeScriptAssertion(source),
        .json => isValidJson(alloc, source),
        .shell_shebang => matchesShellShebang(source),
        .python_header => matchesPythonHeader(source),
        .sql_select => matchesSqlSelect(source),
        .dockerfile_from => startsWithIgnoreCase(firstNonblankLine(source), "from "),
        .go_package => startsWith(firstNonblankLine(source), "package ") and containsLineStart(source, "func "),
        .rust_function => matchesRustFunction(source),
        .diff_patch => matchesDiffPatch(source),
    };
}

fn matchesDiffPatch(source: []const u8) bool {
    const line = firstNonblankLine(source);
    if (std.mem.startsWith(u8, line, "diff --git ") or std.mem.startsWith(u8, line, "@@ ")) return true;
    return std.mem.startsWith(u8, line, "--- ") and std.mem.find(u8, source, "\n+++ ") != null;
}

fn matchesTypeScriptAssertion(source: []const u8) bool {
    var start: usize = 0;
    while (std.mem.findPos(u8, source, start, "} as ")) |assertion_start| {
        const type_start = assertion_start + "} as ".len;
        if (type_start < source.len and std.ascii.isUpper(source[type_start])) return true;
        start = type_start;
    }
    return false;
}

fn isValidJson(alloc: Allocator, source: []const u8) bool {
    const trimmed = std.mem.trim(u8, source, " \t\r\n");
    if (trimmed.len == 0 or (trimmed[0] != '{' and trimmed[0] != '[')) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{}) catch return false;
    defer parsed.deinit();
    return parsed.value == .object or parsed.value == .array;
}

fn matchesShellShebang(source: []const u8) bool {
    const line = firstNonblankLine(source);
    return std.mem.startsWith(u8, line, "#!") and
        (std.mem.find(u8, line, "bash") != null or std.mem.find(u8, line, "zsh") != null or std.mem.find(u8, line, "/sh") != null);
}

fn matchesPythonHeader(source: []const u8) bool {
    const line = firstNonblankLine(source);
    return (std.mem.startsWith(u8, line, "def ") or std.mem.startsWith(u8, line, "class ")) and std.mem.endsWith(u8, line, ":");
}

fn matchesSqlSelect(source: []const u8) bool {
    const line = firstNonblankLine(source);
    return startsWithIgnoreCase(line, "select ") and containsWordIgnoreCase(source, "from");
}

fn matchesRustFunction(source: []const u8) bool {
    const line = firstNonblankLine(source);
    if (!std.mem.startsWith(u8, line, "fn ") and !std.mem.startsWith(u8, line, "pub fn ")) return false;
    return std.mem.find(u8, source, "let ") != null or std.mem.find(u8, source, "println!") != null or std.mem.find(u8, line, "->") != null;
}

fn firstNonblankLine(source: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

fn containsLineStart(source: []const u8, prefix: []const u8) bool {
    if (std.mem.startsWith(u8, source, prefix)) return true;
    var start: usize = 0;
    while (std.mem.findPos(u8, source, start, "\n")) |newline| {
        const line_start = newline + 1;
        if (std.mem.startsWith(u8, source[line_start..], prefix)) return true;
        start = line_start;
    }
    return false;
}

fn startsWith(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.mem.eql(u8, text[0..prefix.len], prefix);
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

fn containsWordIgnoreCase(source: []const u8, word: []const u8) bool {
    if (word.len > source.len) return false;
    var index: usize = 0;
    while (index + word.len <= source.len) : (index += 1) {
        const end = index + word.len;
        if (std.ascii.eqlIgnoreCase(source[index..end], word) and
            (index == 0 or !isWordByte(source[index - 1])) and
            (end == source.len or !isWordByte(source[end]))) return true;
    }
    return false;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

test "TypeScript assertions infer the canonical TypeScript label" {
    const source =
        "const hook = await resumeHook(token, { cleanup: true } as CleanupSignal);";

    try std.testing.expectEqualStrings("ts", infer(std.testing.allocator, source).?.label());
    try std.testing.expect(infer(std.testing.allocator, "const value = 1;") == null);
    try std.testing.expect(infer(std.testing.allocator, "const value = {} as cleanupSignal;") == null);
}

test "supported code fence labels resolve case insensitively" {
    const cases = [_]struct { label: []const u8, profile: []const u8 }{
        .{ .label = "Zig", .profile = "zig" },
        .{ .label = "js", .profile = "ts" },
        .{ .label = "JSX", .profile = "ts" },
        .{ .label = "javascript", .profile = "ts" },
        .{ .label = "TS", .profile = "ts" },
        .{ .label = "tsx", .profile = "ts" },
        .{ .label = "TypeScript", .profile = "ts" },
        .{ .label = "JSON", .profile = "json" },
        .{ .label = "sh", .profile = "sh" },
        .{ .label = "BASH", .profile = "sh" },
        .{ .label = "zsh", .profile = "sh" },
        .{ .label = "Shell", .profile = "sh" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.profile, resolve(case.label).?.label());
    try std.testing.expect(resolve("") == null);
    // text resolves to a deliberate plain profile; rendering stays byte-identical.
    try std.testing.expectEqualStrings("text", resolve("text").?.label());
}

test "expanded code fence labels resolve through the language registry" {
    const cases = [_]struct { label: []const u8, profile: []const u8 }{
        .{ .label = "python", .profile = "python" },         .{ .label = "py", .profile = "python" },
        .{ .label = "yaml", .profile = "yaml" },             .{ .label = "yml", .profile = "yaml" },
        .{ .label = "toml", .profile = "toml" },             .{ .label = "sql", .profile = "sql" },
        .{ .label = "dockerfile", .profile = "dockerfile" }, .{ .label = "rust", .profile = "rust" },
        .{ .label = "rs", .profile = "rust" },               .{ .label = "go", .profile = "go" },
        .{ .label = "c", .profile = "c" },                   .{ .label = "cpp", .profile = "cpp" },
        .{ .label = "c++", .profile = "cpp" },               .{ .label = "csharp", .profile = "csharp" },
        .{ .label = "cs", .profile = "csharp" },             .{ .label = "java", .profile = "java" },
        .{ .label = "kotlin", .profile = "kotlin" },         .{ .label = "php", .profile = "php" },
        .{ .label = "ruby", .profile = "ruby" },             .{ .label = "swift", .profile = "swift" },
        .{ .label = "powershell", .profile = "powershell" }, .{ .label = "ps1", .profile = "powershell" },
        .{ .label = "lua", .profile = "lua" },               .{ .label = "html", .profile = "html" },
        .{ .label = "xml", .profile = "xml" },               .{ .label = "css", .profile = "css" },
        .{ .label = "hcl", .profile = "hcl" },               .{ .label = "terraform", .profile = "hcl" },
        .{ .label = "tf", .profile = "hcl" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.profile, resolve(case.label).?.label());
}

test "high-confidence source shapes infer registered profiles" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { source: []const u8, profile: []const u8 }{
        .{ .source = "{\"ready\": true}", .profile = "json" },
        .{ .source = "#!/usr/bin/env bash\necho ready", .profile = "sh" },
        .{ .source = "def render(value):\n    return value", .profile = "python" },
        .{ .source = "SELECT id FROM users", .profile = "sql" },
        .{ .source = "FROM alpine:3.20\nRUN echo ready", .profile = "dockerfile" },
        .{ .source = "package main\nfunc main() {}", .profile = "go" },
        .{ .source = "fn main() { println!(\"ready\"); }", .profile = "rust" },
    };

    for (cases) |case| try std.testing.expectEqualStrings(case.profile, infer(alloc, case.source).?.label());
    try std.testing.expect(infer(alloc, "const value = 1;") == null);
    try std.testing.expect(infer(alloc, "title: ready") == null);
}

test "aliases do not collide across profiles" {
    for (profiles, 0..) |profile, profile_index| {
        const aliases1 = profile.aliases();
        var off1: usize = 0;
        while (off1 < aliases1.len) {
            const len1 = aliases1[off1];
            off1 += 1;
            const alias = aliases1[off1..][0..len1];
            off1 += len1;
            for (profiles[profile_index + 1 ..]) |other| {
                const aliases2 = other.aliases();
                var off2: usize = 0;
                while (off2 < aliases2.len) {
                    const len2 = aliases2[off2];
                    off2 += 1;
                    const other_alias = aliases2[off2..][0..len2];
                    off2 += len2;
                    try std.testing.expect(!std.ascii.eqlIgnoreCase(alias, other_alias));
                }
            }
        }
    }
}

test "resolve covers the added languages and aliases" {
    const cases = [_]struct { alias: []const u8, label: []const u8 }{
        .{ .alias = "makefile", .label = "make" },
        .{ .alias = "conf", .label = "ini" },
        .{ .alias = "env", .label = "dotenv" },
        .{ .alias = "gql", .label = "graphql" },
        .{ .alias = "dart", .label = "dart" },
        .{ .alias = "sc", .label = "scala" },
        .{ .alias = "exs", .label = "elixir" },
        .{ .alias = "hs", .label = "haskell" },
        .{ .alias = "pl", .label = "perl" },
        .{ .alias = "r", .label = "r" },
        .{ .alias = "gradle", .label = "groovy" },
        .{ .alias = "nginx", .label = "nginx" },
        .{ .alias = "md", .label = "markdown" },
        .{ .alias = "txt", .label = "text" },
        .{ .alias = "patch", .label = "diff" },
        .{ .alias = "shellscript", .label = "sh" },
        .{ .alias = "mm", .label = "c" },
        .{ .alias = "vue", .label = "html" },
    };
    for (cases) |case| {
        const profile = resolve(case.alias).?;
        try std.testing.expectEqualStrings(case.label, profile.label());
    }
}

test "infer detects diff patches without a fence label" {
    const alloc = std.testing.allocator;
    const profile = infer(alloc, "--- a/main.zig\n+++ b/main.zig\n@@ -1 +1 @@\n-old\n+new").?;
    try std.testing.expectEqualStrings("diff", profile.label());
    try std.testing.expect(infer(alloc, "plain prose about --- things") == null);
}

fn typeContainsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |opt| typeContainsPointer(opt.child),
        .@"struct" => |info| inline for (info.field_types) |field_type| {
            if (typeContainsPointer(field_type)) break true;
        } else false,
        .array => |arr| typeContainsPointer(arr.child),
        else => false,
    };
}

test "Profile holds no pointers or slices" {
    try std.testing.expect(!typeContainsPointer(Profile));
}

test "packed profiles match source specs entry by entry" {
    try std.testing.expectEqual(profile_specs.len, profiles.len);
    for (profile_specs, &profiles) |spec, *packed_profile| {
        try std.testing.expectEqualStrings(spec.label, packed_profile.label());
        try std.testing.expectEqualStrings(spec.aliases, packed_profile.aliases());
        try std.testing.expectEqualStrings(spec.line_comments, packed_profile.lineComments());
        try std.testing.expectEqualStrings(spec.quotes, packed_profile.quotes());
        try std.testing.expectEqualStrings(spec.operators, packed_profile.operators());
        try std.testing.expectEqualStrings(spec.keywords, packed_profile.keywords());
        try std.testing.expectEqualStrings(spec.literals, packed_profile.literals());
        if (spec.block_comment) |expected| {
            const actual = packed_profile.blockComment().?;
            try std.testing.expectEqualStrings(expected.start, actual.start);
            try std.testing.expectEqualStrings(expected.end, actual.end);
        } else {
            try std.testing.expect(packed_profile.blockComment() == null);
        }
        try std.testing.expectEqual(spec.dollar_vars, packed_profile.dollar_vars);
        try std.testing.expectEqual(spec.dash_flags, packed_profile.dash_flags);
        try std.testing.expectEqual(spec.command_words, packed_profile.command_words);
        try std.testing.expectEqual(spec.bare_numbers, packed_profile.bare_numbers);
        try std.testing.expectEqual(spec.diff_lines, packed_profile.diff_lines);
        try std.testing.expectEqual(spec.keyword_case, packed_profile.keyword_case);
        try std.testing.expectEqual(spec.detection, packed_profile.detection);

        var off: usize = 0;
        while (off < spec.aliases.len) {
            const len = spec.aliases[off];
            off += 1;
            const alias = spec.aliases[off..][0..len];
            off += len;
            try std.testing.expectEqual(packed_profile, resolve(alias).?);
        }
    }
}
