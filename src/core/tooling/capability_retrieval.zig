const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const lexical_relevance = @import("../shared/lexical_relevance.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const default_limit: usize = 5;
pub const max_limit: usize = 20;
pub const max_cursor_bytes: usize = 160;

const primary_weight: f64 = 3.0;
const k1: f64 = 1.2;
const b: f64 = 0.75;
const min_secondary_evidence_token_bytes: usize = 4;
const rare_short_token_catalog_divisor: usize = 32;

pub const Kind = enum {
    all,
    skill,
    mcp,

    pub fn includes(self: Kind, domain: Domain) bool {
        return self == .all or switch (domain) {
            .skill => self == .skill,
            .mcp => self == .mcp,
        };
    }
};

pub const Domain = enum {
    skill,
    mcp,
};

const RelevancePolicy = enum {
    compatible,
    intent,
};

pub const Request = struct {
    query: *const lexical_relevance.PreparedQuery,
    kind: Kind = .all,
    server: ?[]const u8 = null,
    limit: usize = default_limit,
    cursor: ?[]const u8 = null,
    relevance_policy: RelevancePolicy = .compatible,
    /// Whether an MCP search loads the schemas of the tools it finds, so
    /// they become callable on the next step. A toolbox search loads none:
    /// what it finds is opened and run through toolbox, and the tools fx
    /// sends never change.
    load_schemas: bool = true,
    /// Whether each MCP tool found carries its input schema as `arguments`
    /// in the result itself, so the model can run it next without opening
    /// it. The page's byte budget still holds: the last rows give up their
    /// arguments before any row is left out.
    schemas_in_result: bool = false,
    /// Whether a page that says a server needs a login carries `toolbox {open}`'s own sentence for it as its
    /// message, for a command to print as it is, and not the guidance toolbox search gives the model.
    login_sentence: bool = false,
    /// Whether an MCP search refreshes the queried servers' tool lists before
    /// ranking. `false` reuses the already-loaded catalog snapshot for
    /// continuation pages within a single operation.
    refresh: bool = true,

    pub fn validate(self: Request) ValidationError!void {
        if (self.limit == 0 or self.limit > max_limit) return error.InvalidLimit;
        if (self.server) |server| {
            if (server.len == 0) return error.InvalidServer;
            if (self.kind == .skill) return error.ServerRequiresMcp;
        }
        if (self.query.raw.len == 0 and self.server == null) {
            return error.QueryOrServerRequired;
        }
        if (self.cursor) |cursor| {
            if (cursor.len == 0 or cursor.len > max_cursor_bytes) {
                return error.InvalidCursor;
            }
            if (self.kind == .all and self.server == null) {
                return error.CursorRequiresDomain;
            }
        }
    }

    pub fn includes(self: Request, domain: Domain) bool {
        if (self.server != null and domain == .skill) return false;
        return self.kind.includes(domain);
    }
};

pub const ValidationError = error{
    QueryOrServerRequired,
    InvalidLimit,
    InvalidServer,
    ServerRequiresMcp,
    CursorRequiresDomain,
    InvalidCursor,
};

pub const Document = struct {
    identities: [2][]const u8 = .{ "", "" },
    stable_key: []const u8,
    primary: [4][]const u8 = .{ "", "", "", "" },
    primary_extra: []const []const u8 = &.{},
    secondary: [3][]const u8 = .{ "", "", "" },
};

pub const Match = struct {
    document_index: usize,
};

pub const Page = struct {
    matches: []Match,
    total_matches: usize,
    start_offset: usize,
    fingerprint: u64,
    request_hash: u64,
    domain: Domain,

    pub fn deinit(self: *Page, alloc: Allocator) void {
        alloc.free(self.matches);
        self.* = undefined;
    }

    /// Returns an owned continuation cursor after the retained prefix. Null
    /// means the retained prefix reaches the final match, or keeps none: a
    /// cursor after no match would start this same page again, so a caller
    /// could never get past it.
    pub fn cursorAfter(
        self: Page,
        alloc: Allocator,
        retained_count: usize,
    ) (Allocator.Error || error{InvalidRetainedCount})!?[]u8 {
        if (retained_count > self.matches.len) return error.InvalidRetainedCount;
        if (retained_count == 0) return null;
        const next_offset = std.math.add(usize, self.start_offset, retained_count) catch
            return error.InvalidRetainedCount;
        if (next_offset >= self.total_matches) return null;
        return try renderCursor(
            alloc,
            self.domain,
            self.fingerprint,
            self.request_hash,
            next_offset,
        );
    }
};

const RetrieveError = Allocator.Error || error{
    InvalidCursor,
    StaleCursor,
};

const Ranked = struct {
    document_index: usize,
    exact_identity: bool,
    score: f64,
    primary_hits: u8,
};

const CorpusStats = struct {
    primary_average_length: f64,
    secondary_average_length: f64,
};

const Cursor = struct {
    domain: Domain,
    fingerprint: u64,
    request_hash: u64,
    offset: usize,
};

pub fn retrieve(
    alloc: Allocator,
    request: Request,
    domain: Domain,
    documents: []const Document,
) RetrieveError!Page {
    const fingerprint = catalogFingerprint(documents);
    const request_hash = requestHash(request, domain);
    const start_offset = if (request.cursor) |raw_cursor| cursor: {
        const parsed = parseCursor(raw_cursor) catch return error.InvalidCursor;
        if (parsed.domain != domain or parsed.request_hash != request_hash) {
            return error.InvalidCursor;
        }
        if (parsed.fingerprint != fingerprint) return error.StaleCursor;
        break :cursor parsed.offset;
    } else 0;

    const ranking = try rankMatches(alloc, request, documents);
    defer ranking.deinit(alloc);
    const ranked = ranking.matches();
    if (start_offset > ranked.len) return error.InvalidCursor;
    const end = @min(
        std.math.add(usize, start_offset, request.limit) catch ranked.len,
        ranked.len,
    );
    const page_matches = try alloc.alloc(Match, end - start_offset);
    errdefer alloc.free(page_matches);
    for (ranked[start_offset..end], 0..) |match, index| {
        page_matches[index] = .{
            .document_index = match.document_index,
        };
    }
    return .{
        .matches = page_matches,
        .total_matches = ranked.len,
        .start_offset = start_offset,
        .fingerprint = fingerprint,
        .request_hash = request_hash,
        .domain = domain,
    };
}

/// The indexes of the documents that match `query`, best first, by the rules
/// `retrieve` ranks with, for a list too short to page, such as the built-in
/// tools behind toolbox. The caller owns the result.
pub fn rankAll(
    alloc: Allocator,
    query: *const lexical_relevance.PreparedQuery,
    relevance_policy: RelevancePolicy,
    documents: []const Document,
) Allocator.Error![]usize {
    const ranking = try rankMatches(alloc, .{ .query = query, .relevance_policy = relevance_policy }, documents);
    defer ranking.deinit(alloc);
    const indexes = try alloc.alloc(usize, ranking.count);
    for (ranking.matches(), indexes) |match, *index| index.* = match.document_index;
    return indexes;
}

/// The documents that match a query, best first: `buffer` has a slot for
/// each document, and the first `count` hold the matches.
const Ranking = struct {
    buffer: []Ranked,
    count: usize,

    fn matches(self: Ranking) []const Ranked {
        return self.buffer[0..self.count];
    }

    fn deinit(self: Ranking, alloc: Allocator) void {
        alloc.free(self.buffer);
    }
};

/// Which words of a query are its server's. In a search of one server, a word
/// of its name chose the server, so it counts only where a tool's own text
/// holds it (`tool_search.rank` leaves the server's name, the aliases, the
/// tags, and the instructions out of such a search's documents), and it can
/// add a match but never take one away: a tool matches when the other words
/// match it, or when they do with the name's words its own text holds. A
/// query of every word of the name and nothing else lists the server's tools.
/// A query of only part of the name, such as `billing` of `acme-billing`, can
/// be a word of the tools as well, so it searches as other words do, and it
/// lists the tools when no tool holds it.
const QueryWords = struct {
    of_server: [lexical_relevance.max_query_tokens]bool,
    other_count: usize,
    names_server: bool,
    part_of_server_name: bool,
};

fn queryWords(request: Request) QueryWords {
    var words: QueryWords = .{ .of_server = undefined, .other_count = 0, .names_server = false, .part_of_server_name = false };
    const token_count = request.query.token_count;
    for (0..token_count) |index| {
        words.of_server[index] = if (request.server) |server|
            lexical_relevance.wordFrequency(server, request.query.tokenAt(index)) > 0
        else
            false;
        if (!words.of_server[index]) words.other_count += 1;
    }
    if (token_count == 0 or words.other_count > 0) return words;
    if (holdsEveryWord(request.query, request.server.?)) {
        words.names_server = true;
        return words;
    }
    @memset(words.of_server[0..token_count], false);
    words.other_count = token_count;
    words.part_of_server_name = true;
    return words;
}

/// The query words a document holds, and how many of them are evidence
/// (`clearMatch`). A query holds up to `lexical_relevance.max_query_tokens`
/// words, more than these counters hold, so they saturate.
const Evidence = struct {
    held: u8 = 0,
    hits: u8 = 0,
};

/// Whether `query` holds every word of `text`, ignoring ASCII case.
fn holdsEveryWord(query: *const lexical_relevance.PreparedQuery, text: []const u8) bool {
    // A text too long to split as a query is never named whole, so its
    // words search as words.
    const text_words = lexical_relevance.prepare(text) catch return false;
    next_word: for (0..text_words.token_count) |text_index| {
        for (0..query.token_count) |query_index| {
            if (std.ascii.eqlIgnoreCase(text_words.tokenAt(text_index), query.tokenAt(query_index))) continue :next_word;
        }
        return false;
    }
    return true;
}

/// Every document that matches `request`'s query, best first; an empty query
/// lists every document in stable-key order. The caller frees the result
/// with `deinit`.
fn rankMatches(alloc: Allocator, request: Request, documents: []const Document) Allocator.Error!Ranking {
    const ranked = try alloc.alloc(Ranked, documents.len);
    var ranked_count: usize = 0;
    const stats = corpusStats(documents);
    var document_frequencies: [lexical_relevance.max_query_tokens]usize = undefined;
    for (0..request.query.token_count) |index| {
        document_frequencies[index] = corpusDocumentFrequency(documents, request.query.tokenAt(index));
    }
    const words = queryWords(request);
    var lists_all = request.query.raw.len == 0 or words.names_server;

    for (documents, 0..) |document, document_index| {
        // In a search of every server, a server's name selects its tools.
        const exact_identity = lexical_relevance.containsCompleteIdentity(
            request.query.raw,
            &document.identities,
        ) or (request.server == null and lexical_relevance.containsCompleteIdentity(
            request.query.raw,
            document.primary[0..1],
        ));
        // Saturates, as `Evidence` does.
        var primary_hits: u8 = 0;
        var other: Evidence = .{};
        var name: Evidence = .{};
        var score: f64 = 0;
        const primary_length = primaryLength(document);
        const secondary_length = secondaryLength(document);
        for (0..request.query.token_count) |token_index| {
            const token = request.query.tokenAt(token_index);
            const primary_tf = primaryTermFrequency(document, token);
            const secondary_tf = secondaryTermFrequency(document, token);
            if (primary_tf > 0) primary_hits +|= 1;
            if (primary_tf == 0 and secondary_tf == 0) continue;
            const evidence = if (words.of_server[token_index]) &name else &other;
            evidence.held +|= 1;
            if (primary_tf > 0) evidence.hits +|= 1;
            if (secondary_tf > 0 and secondaryTokenProvidesEvidence(
                token,
                document_frequencies[token_index],
                documents.len,
                request.relevance_policy,
                request.server != null,
            )) evidence.hits +|= 1;

            const idf = inverseDocumentFrequency(
                documents.len,
                document_frequencies[token_index],
            );
            score += idf * (primary_weight * bm25Term(
                primary_tf,
                primary_length,
                stats.primary_average_length,
            ) +
                bm25Term(
                    secondary_tf,
                    secondary_length,
                    stats.secondary_average_length,
                ));
        }

        const clear_match = clearMatch(
            words.other_count,
            exact_identity,
            other.held,
            other.hits,
        ) or (name.held > 0 and clearMatch(
            words.other_count + name.held,
            exact_identity,
            other.held +| name.held,
            other.hits +| name.hits,
        ));
        if (!lists_all and !clear_match) continue;
        ranked[ranked_count] = .{
            .document_index = document_index,
            .exact_identity = exact_identity,
            .score = score,
            .primary_hits = primary_hits,
        };
        ranked_count += 1;
    }
    if (ranked_count == 0 and words.part_of_server_name) {
        for (ranked, 0..) |*slot, document_index| {
            slot.* = .{ .document_index = document_index, .exact_identity = false, .score = 0, .primary_hits = 0 };
        }
        ranked_count = documents.len;
        lists_all = true;
    }

    if (lists_all) {
        sort_utils.sort(Ranked, ranked[0..ranked_count], documents, lessInventory);
    } else {
        sort_utils.sort(Ranked, ranked[0..ranked_count], documents, lessRelevance);
    }
    return .{ .buffer = ranked, .count = ranked_count };
}

fn corpusStats(documents: []const Document) CorpusStats {
    if (documents.len == 0) {
        return .{
            .primary_average_length = 1,
            .secondary_average_length = 1,
        };
    }
    var primary_total: usize = 0;
    var secondary_total: usize = 0;
    for (documents) |document| {
        primary_total +|= primaryLength(document);
        secondary_total +|= secondaryLength(document);
    }
    const count: f64 = @floatFromInt(documents.len);
    return .{
        .primary_average_length = @max(1, @as(f64, @floatFromInt(primary_total)) / count),
        .secondary_average_length = @max(1, @as(f64, @floatFromInt(secondary_total)) / count),
    };
}

fn inverseDocumentFrequency(document_count: usize, document_frequency: usize) f64 {
    const count: f64 = @floatFromInt(document_count);
    const frequency: f64 = @floatFromInt(document_frequency);
    return @log(@as(f32, @floatCast(1.0 + (count - frequency + 0.5) / (frequency + 0.5))));
}

fn bm25Term(term_frequency: usize, document_length: usize, average_length: f64) f64 {
    if (term_frequency == 0) return 0;
    const tf: f64 = @floatFromInt(term_frequency);
    const length: f64 = @floatFromInt(document_length);
    const normalization = 1.0 - b + b * length / average_length;
    return tf * (k1 + 1.0) / (tf + k1 * normalization);
}

fn corpusDocumentFrequency(documents: []const Document, token: []const u8) usize {
    var count: usize = 0;
    for (documents) |document| {
        if (primaryTermFrequency(document, token) > 0 or
            secondaryTermFrequency(document, token) > 0)
        {
            count += 1;
        }
    }
    return count;
}

fn primaryTermFrequency(document: Document, token: []const u8) usize {
    var count: usize = 0;
    for (document.primary) |field| count +|= lexical_relevance.wordFrequency(field, token);
    for (document.primary_extra) |field| count +|= lexical_relevance.wordFrequency(field, token);
    return count;
}

fn secondaryTermFrequency(document: Document, token: []const u8) usize {
    var count: usize = 0;
    for (document.secondary) |field| count +|= lexical_relevance.wordFrequency(field, token);
    return count;
}

fn secondaryTokenProvidesEvidence(
    token: []const u8,
    document_frequency: usize,
    document_count: usize,
    relevance_policy: RelevancePolicy,
    server_scoped: bool,
) bool {
    if (token.len < min_secondary_evidence_token_bytes) {
        return document_frequency <= document_count / rare_short_token_catalog_divisor;
    }
    return relevance_policy == .compatible or
        server_scoped or
        document_frequency < document_count;
}

/// Whether a document matches a query: it names an identity the query
/// holds, or it holds a one-word query's word whole, in a name or a
/// description, since that word is the whole intent. A longer query needs
/// two of its words as evidence (`secondaryTokenProvidesEvidence`), so one
/// generic word that rides along with others never matches alone.
fn clearMatch(
    query_token_count: usize,
    exact_identity: bool,
    held_tokens: u8,
    evidence_hits: u8,
) bool {
    if (exact_identity) return true;
    if (query_token_count == 1) return held_tokens > 0;
    return evidence_hits >= 2;
}

fn primaryLength(document: Document) usize {
    var count: usize = 0;
    for (document.primary) |field| count +|= lexical_relevance.wordCount(field);
    for (document.primary_extra) |field| count +|= lexical_relevance.wordCount(field);
    return count;
}

fn secondaryLength(document: Document) usize {
    var count: usize = 0;
    for (document.secondary) |field| count +|= lexical_relevance.wordCount(field);
    return count;
}

fn lessInventory(
    documents: []const Document,
    lhs: Ranked,
    rhs: Ranked,
) bool {
    return lessStableKey(documents, lhs.document_index, rhs.document_index);
}

fn lessRelevance(
    documents: []const Document,
    lhs: Ranked,
    rhs: Ranked,
) bool {
    if (lhs.exact_identity != rhs.exact_identity) return lhs.exact_identity;
    if (lhs.score != rhs.score) return lhs.score > rhs.score;
    if (lhs.primary_hits != rhs.primary_hits) return lhs.primary_hits > rhs.primary_hits;
    return lessStableKey(documents, lhs.document_index, rhs.document_index);
}

fn lessStableKey(
    documents: []const Document,
    lhs_index: usize,
    rhs_index: usize,
) bool {
    const lhs = documents[lhs_index].stable_key;
    const rhs = documents[rhs_index].stable_key;
    const shared = @min(lhs.len, rhs.len);
    for (lhs[0..shared], rhs[0..shared]) |lhs_byte, rhs_byte| {
        const lhs_lower = std.ascii.toLower(lhs_byte);
        const rhs_lower = std.ascii.toLower(rhs_byte);
        if (lhs_lower != rhs_lower) return lhs_lower < rhs_lower;
    }
    if (lhs.len != rhs.len) return lhs.len < rhs.len;
    return lhs_index < rhs_index;
}

fn catalogFingerprint(documents: []const Document) u64 {
    var xor_digest: u64 = 0;
    var sum_digest: u64 = 0;
    for (documents) |document| {
        var hash = std.hash.Wyhash.init(0x6361706162696c69);
        updateHashField(&hash, document.stable_key);
        for (document.identities) |field| updateHashField(&hash, field);
        for (document.primary) |field| updateHashField(&hash, field);
        for (document.primary_extra) |field| updateHashField(&hash, field);
        for (document.secondary) |field| updateHashField(&hash, field);
        const digest = hash.final();
        xor_digest ^= digest;
        sum_digest +%= digest *% 0x9e3779b97f4a7c15;
    }
    return xor_digest ^ std.math.rotl(u64, sum_digest, 17) ^ @as(u64, @intCast(documents.len));
}

fn requestHash(request: Request, domain: Domain) u64 {
    var hash = std.hash.Wyhash.init(0x7265717565737421);
    updateHashField(&hash, request.query.raw);
    hash.update(&.{@backingInt(domain)});
    hash.update(&.{@backingInt(request.relevance_policy)});
    if (request.server) |server| updateHashField(&hash, server);
    return hash.final();
}

fn updateHashField(hash: *std.hash.Wyhash, field: []const u8) void {
    const length: u64 = @intCast(field.len);
    hash.update(std.mem.asBytes(&length));
    hash.update(field);
}

fn renderCursor(
    alloc: Allocator,
    domain: Domain,
    fingerprint: u64,
    request_hash: u64,
    offset: usize,
) Allocator.Error![]u8 {
    return fmt_rt.allocPrint(
        alloc,
        "c1:{c}:{x}:{x}:{d}",
        .{
            if (domain == .skill) @as(u8, 's') else @as(u8, 'm'),
            fingerprint,
            request_hash,
            offset,
        },
    );
}

fn parseCursor(raw: []const u8) error{InvalidCursor}!Cursor {
    if (raw.len == 0 or raw.len > max_cursor_bytes) return error.InvalidCursor;
    var parts = std.mem.splitScalar(u8, raw, ':');
    const version = parts.next() orelse return error.InvalidCursor;
    const domain_raw = parts.next() orelse return error.InvalidCursor;
    const fingerprint_raw = parts.next() orelse return error.InvalidCursor;
    const request_hash_raw = parts.next() orelse return error.InvalidCursor;
    const offset_raw = parts.next() orelse return error.InvalidCursor;
    if (parts.next() != null or !std.mem.eql(u8, version, "c1") or domain_raw.len != 1) {
        return error.InvalidCursor;
    }
    const domain: Domain = switch (domain_raw[0]) {
        's' => .skill,
        'm' => .mcp,
        else => return error.InvalidCursor,
    };
    return .{
        .domain = domain,
        .fingerprint = std.fmt.parseInt(u64, fingerprint_raw, 16) catch
            return error.InvalidCursor,
        .request_hash = std.fmt.parseInt(u64, request_hash_raw, 16) catch
            return error.InvalidCursor,
        .offset = std.fmt.parseInt(usize, offset_raw, 10) catch
            return error.InvalidCursor,
    };
}

test "request validation rejects invalid source and cursor states" {
    const query = try lexical_relevance.prepare("monitor incidents");
    const empty = try lexical_relevance.prepare("");

    try (Request{ .query = &query }).validate();
    try (Request{ .query = &empty, .kind = .mcp, .server = "datadog" }).validate();
    try std.testing.expectError(
        error.QueryOrServerRequired,
        (Request{ .query = &empty }).validate(),
    );
    try std.testing.expectError(
        error.ServerRequiresMcp,
        (Request{ .query = &query, .kind = .skill, .server = "datadog" }).validate(),
    );
    try std.testing.expectError(
        error.InvalidLimit,
        (Request{ .query = &query, .limit = max_limit + 1 }).validate(),
    );
    try std.testing.expectError(
        error.InvalidCursor,
        (Request{ .query = &query, .cursor = "" }).validate(),
    );
    try std.testing.expectError(
        error.CursorRequiresDomain,
        (Request{ .query = &query, .cursor = "c1:s:1:1:1" }).validate(),
    );
}

test "corpus relevance prefers identities and rejects one weak generic hit" {
    const query = try lexical_relevance.prepare("datadog monitor incidents");
    const documents = [_]Document{
        .{
            .identities = .{ "prompt-master", "" },
            .stable_key = "skill:prompt-master",
            .primary = .{ "prompt-master", "", "", "" },
            .secondary = .{ "Write prompts for tools", "", "" },
        },
        .{
            .identities = .{ "mcp_datadog_list_monitors", "list_monitors" },
            .stable_key = "mcp:datadog:list_monitors",
            .primary = .{ "datadog", "list_monitors", "mcp_datadog_list_monitors", "" },
            .secondary = .{ "List Datadog monitors and incidents", "", "" },
        },
        .{
            .identities = .{ "mcp_other_list_tools", "list_tools" },
            .stable_key = "mcp:other:list_tools",
            .primary = .{ "other", "list_tools", "mcp_other_list_tools", "" },
            .secondary = .{ "Return tools from a server", "", "" },
        },
    };
    var page = try retrieve(
        std.testing.allocator,
        .{ .query = &query },
        .mcp,
        &documents,
    );
    defer page.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), page.total_matches);
    try std.testing.expectEqual(@as(usize, 1), page.matches.len);
    try std.testing.expectEqual(@as(usize, 1), page.matches[0].document_index);
}

test "relevance rejects isolated generic primary and short secondary evidence" {
    const documents = [_]Document{
        .{
            .identities = .{ "strategy-website", "" },
            .stable_key = "skill:strategy-website",
            .primary = .{ "strategy-website", "", "", "" },
            .secondary = .{
                "Website content, conversion optimization, and call-to-action guidance. Triggers on landing-page requests.",
                "",
                "",
            },
        },
        .{
            .identities = .{ "mcp_context7_query-docs", "" },
            .stable_key = "mcp:context7:query-docs",
            .primary = .{ "context7", "query-docs", "", "" },
            .secondary = .{ "Call this tool on every documentation request.", "", "" },
        },
    };
    const queries = [_][]const u8{
        "query production monitoring alerts and open incidents datadog pagerduty grafana sentry status page",
        "incident management on-call alerts",
    };
    for (queries) |raw_query| {
        const query = try lexical_relevance.prepare(raw_query);
        var page = try retrieve(
            std.testing.allocator,
            .{ .query = &query },
            .skill,
            &documents,
        );
        defer page.deinit(std.testing.allocator);

        try std.testing.expectEqual(@as(usize, 0), page.total_matches);
        try std.testing.expectEqual(@as(usize, 0), page.matches.len);
    }
}

test "exact server identity bypasses the two-hit relevance floor" {
    const query = try lexical_relevance.prepare("datadog");
    const documents = [_]Document{
        .{
            .identities = .{ "mcp_context7_query-docs", "" },
            .stable_key = "mcp:context7:query-docs",
            .primary = .{ "context7", "query-docs", "", "" },
        },
        .{
            .identities = .{ "mcp_datadog_list-monitors", "" },
            .stable_key = "mcp:datadog:list-monitors",
            .primary = .{ "datadog", "list-monitors", "", "" },
        },
    };
    var page = try retrieve(
        std.testing.allocator,
        .{ .query = &query, .kind = .mcp },
        .mcp,
        &documents,
    );
    defer page.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), page.total_matches);
    try std.testing.expectEqual(@as(usize, 1), page.matches.len);
    try std.testing.expectEqual(@as(usize, 1), page.matches[0].document_index);
}

test "rare short technical terms remain secondary evidence" {
    const query = try lexical_relevance.prepare("aws deployment");
    var documents: [rare_short_token_catalog_divisor]Document = undefined;
    for (&documents, 0..) |*document, index| {
        document.* = .{
            .identities = .{ "generic-helper", "" },
            .stable_key = if (index == 0) "skill:cloud-helper" else "skill:generic-helper",
            .primary = .{ if (index == 0) "cloud-helper" else "generic-helper", "", "", "" },
            .secondary = .{
                if (index == 0) "AWS deployment guidance" else "General workflow guidance",
                "",
                "",
            },
        };
    }
    var page = try retrieve(
        std.testing.allocator,
        .{ .query = &query, .kind = .skill },
        .skill,
        &documents,
    );
    defer page.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), page.total_matches);
    try std.testing.expectEqual(@as(usize, 1), page.matches.len);
    try std.testing.expectEqual(@as(usize, 0), page.matches[0].document_index);
}

test "intent relevance rejects corpus-wide procedural description terms" {
    const query = try lexical_relevance.prepare("query list production monitors");
    const documents = [_]Document{
        .{
            .identities = .{ "mcp_context7_query-docs", "" },
            .stable_key = "mcp:context7:query-docs",
            .primary = .{ "context7", "query-docs", "", "" },
            .secondary = .{ "Query and list documentation", "", "" },
        },
        .{
            .identities = .{ "mcp_context7_resolve-library-id", "" },
            .stable_key = "mcp:context7:resolve-library-id",
            .primary = .{ "context7", "resolve-library-id", "", "" },
            .secondary = .{ "Query and list documentation", "", "" },
        },
    };
    var page = try retrieve(
        std.testing.allocator,
        .{ .query = &query, .kind = .mcp, .relevance_policy = .intent },
        .mcp,
        &documents,
    );
    defer page.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), page.total_matches);
    try std.testing.expectEqual(@as(usize, 0), page.matches.len);
}

/// The indexes of `page`'s matches, in order.
fn matchIndexes(buffer: []usize, page: Page) []const usize {
    for (page.matches, buffer[0..page.matches.len]) |match, *index| index.* = match.document_index;
    return buffer[0..page.matches.len];
}

test "one word finds each entry whose description holds it whole, after an entry named by it" {
    const alloc = std.testing.allocator;
    const query = try lexical_relevance.prepare("invoice");
    const documents = [_]Document{
        .{
            .identities = .{ "get_receipt", "mcp_shop_get_receipt" },
            .stable_key = "mcp_shop_get_receipt",
            .primary = .{ "shop", "get_receipt", "mcp_shop_get_receipt", "" },
            .secondary = .{ "Return a printable invoice for one order.", "", "" },
        },
        .{
            .identities = .{ "invoice", "mcp_shop_invoice" },
            .stable_key = "mcp_shop_invoice",
            .primary = .{ "shop", "invoice", "mcp_shop_invoice", "" },
            .secondary = .{ "Bill one customer.", "", "" },
        },
        // Only a longer word holds it, so it is no match.
        .{
            .identities = .{ "list_orders", "mcp_shop_list_orders" },
            .stable_key = "mcp_shop_list_orders",
            .primary = .{ "shop", "list_orders", "mcp_shop_list_orders", "" },
            .secondary = .{ "List the invoices and orders of one customer.", "", "" },
        },
    };
    for ([_]RelevancePolicy{ .compatible, .intent }) |policy| {
        var page = try retrieve(alloc, .{ .query = &query, .kind = .mcp, .relevance_policy = policy }, .mcp, &documents);
        defer page.deinit(alloc);
        var indexes: [documents.len]usize = undefined;
        try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, matchIndexes(&indexes, page));
        try std.testing.expectEqual(@as(usize, 2), page.total_matches);
    }
}

test "one word finds the only entry, every entry that holds it, and a short word" {
    const alloc = std.testing.allocator;
    const only = [_]Document{.{
        .identities = .{ "ledger-keeper", "" },
        .stable_key = "skill:ledger-keeper",
        .primary = .{ "ledger-keeper", "", "", "" },
        .secondary = .{ "Keep quarterly bookkeeping tidy.", "", "" },
    }};
    const both = [_]Document{
        .{
            .identities = .{ "mcp_context7_query-docs", "" },
            .stable_key = "mcp:context7:query-docs",
            .primary = .{ "context7", "query-docs", "", "" },
            .secondary = .{ "Query and list documentation", "", "" },
        },
        .{
            .identities = .{ "mcp_context7_resolve-library-id", "" },
            .stable_key = "mcp:context7:resolve-library-id",
            .primary = .{ "context7", "resolve-library-id", "", "" },
            .secondary = .{ "Query and list documentation", "", "" },
        },
        .{
            .identities = .{ "mcp_files_convert", "" },
            .stable_key = "mcp:files:convert",
            .primary = .{ "files", "convert", "", "" },
            .secondary = .{ "Turn a page into a PDF.", "", "" },
        },
    };
    const Case = struct { query: []const u8, documents: []const Document, found: []const usize };
    const cases = [_]Case{
        .{ .query = "bookkeeping", .documents = &only, .found = &.{0} },
        .{ .query = "documentation", .documents = both[0..2], .found = &.{ 0, 1 } },
        .{ .query = "pdf", .documents = &both, .found = &.{2} },
        .{ .query = "page", .documents = &both, .found = &.{2} },
        .{ .query = "web", .documents = &both, .found = &.{} },
    };
    for (cases) |case| {
        const query = try lexical_relevance.prepare(case.query);
        var page = try retrieve(alloc, .{ .query = &query, .relevance_policy = .intent }, .mcp, case.documents);
        defer page.deinit(alloc);
        var indexes: [both.len]usize = undefined;
        try std.testing.expectEqualSlices(usize, case.found, matchIndexes(&indexes, page));
    }
}

/// A document for MCP tool `name` as `tool_search.rank` builds it for a
/// search of one server: no server field, and its alias only as an identity.
fn scopedToolDocument(name: []const u8, alias: []const u8, description: []const u8) Document {
    return .{
        .identities = .{ name, alias },
        .stable_key = alias,
        .primary = .{ "", name, "", "" },
        .secondary = .{ description, "", "" },
    };
}

test "in a search of one server, a word of its name counts only for a tool whose own text holds it" {
    const alloc = std.testing.allocator;
    const shop = [_]Document{
        scopedToolDocument("get_receipt", "mcp_shop_get_receipt", "Return a printable invoice for one order."),
        scopedToolDocument("list_orders", "mcp_shop_list_orders", "List the orders of one customer."),
        scopedToolDocument("echo", "mcp_shop_echo", "Echo shop text back."),
    };
    const acme = [_]Document{
        scopedToolDocument("get_receipt", "mcp_acme-billing_get_receipt", "Return a printable invoice for one order."),
        scopedToolDocument("billing_report", "mcp_acme-billing_billing_report", "Sum up a month."),
    };
    const api = [_]Document{
        scopedToolDocument("get_receipt", "mcp_api_get_receipt", "Return the api invoice for one order."),
        scopedToolDocument("get_plain", "mcp_api_get_plain", "Return a plain invoice."),
    };
    const shop_ids = [_]Document{
        scopedToolDocument("echo", "mcp_shop_echo", "Echo a shop invoice back by id."),
        scopedToolDocument("lookup", "mcp_shop_lookup", "Look up an order by id."),
        scopedToolDocument("list_orders", "mcp_shop_list_orders", "List the orders of one customer."),
    };
    const Case = struct { server: []const u8, documents: []const Document, query: []const u8, found: []const usize };
    const cases = [_]Case{
        .{ .server = "shop", .documents = &shop, .query = "shop whalebone zzz", .found = &.{} },
        .{ .server = "shop", .documents = &shop, .query = "whalebone zzz", .found = &.{} },
        .{ .server = "shop", .documents = &shop, .query = "shop invoice", .found = &.{0} },
        // As without the server's name: one word of evidence is too little.
        .{ .server = "shop", .documents = &shop, .query = "SHOP invoice extra", .found = &.{} },
        // A tool's own description holds the server's name, which counts there.
        .{ .server = "shop", .documents = &shop, .query = "shop text", .found = &.{2} },
        // Only its name: the server's tools, as a list.
        .{ .server = "shop", .documents = &shop, .query = "shop", .found = &.{ 2, 0, 1 } },
        .{ .server = "shop", .documents = &shop, .query = "mcp_shop_echo", .found = &.{2} },
        // Every word of a longer name is the server's, and counts where a tool's name holds it.
        .{ .server = "acme-billing", .documents = &acme, .query = "acme billing invoice", .found = &.{0} },
        .{ .server = "acme-billing", .documents = &acme, .query = "acme-billing report", .found = &.{1} },
        .{ .server = "acme-billing", .documents = &acme, .query = "acme-billing", .found = &.{ 1, 0 } },
        // Part of the name searches by its words, and lists the tools when none holds them.
        .{ .server = "acme-billing", .documents = &acme, .query = "billing", .found = &.{1} },
        .{ .server = "acme-billing", .documents = &acme, .query = "acme", .found = &.{ 1, 0 } },
        // The server's name finds what the other words find, ranking first a
        // tool whose own text holds it, also when a word is too short to be
        // evidence alone.
        .{ .server = "api", .documents = &api, .query = "invoice", .found = &.{ 1, 0 } },
        .{ .server = "api", .documents = &api, .query = "api invoice", .found = &.{ 0, 1 } },
        .{ .server = "shop", .documents = &shop_ids, .query = "id", .found = &.{ 1, 0 } },
        .{ .server = "shop", .documents = &shop_ids, .query = "shop id", .found = &.{ 0, 1 } },
        // Its own text holds the name and one other word: two words of evidence.
        .{ .server = "shop", .documents = &shop_ids, .query = "invoice extra", .found = &.{} },
        .{ .server = "shop", .documents = &shop_ids, .query = "shop invoice extra", .found = &.{0} },
    };
    for (cases) |case| {
        const query = try lexical_relevance.prepare(case.query);
        const request: Request = .{ .query = &query, .kind = .mcp, .server = case.server, .limit = max_limit, .relevance_policy = .intent };
        var page = try retrieve(alloc, request, .mcp, case.documents);
        defer page.deinit(alloc);
        var indexes: [shop.len]usize = undefined;
        std.testing.expectEqualSlices(usize, case.found, matchIndexes(&indexes, page)) catch |err| {
            std.debug.print("server={s} query=\"{s}\"\n", .{ case.server, case.query });
            return err;
        };
    }
}

test "rankAll lists a short list's matches by retrieve's rules, and none for an unrelated query" {
    const alloc = std.testing.allocator;
    const documents = [_]Document{
        .{
            .identities = .{ "install_skill", "" },
            .stable_key = "install_skill",
            .primary = .{ "install_skill", "", "", "" },
            .secondary = .{ "Install a skill into fx's skill storage when the user asks.", "", "" },
        },
        .{
            .identities = .{ "monitor", "" },
            .stable_key = "monitor",
            .primary = .{ "monitor", "", "", "" },
            .secondary = .{ "Watch a background command and report each line it prints.", "", "" },
        },
    };
    const Case = struct { query: []const u8, found: []const usize };
    const cases = [_]Case{
        .{ .query = "what is the weather", .found = &.{} },
        .{ .query = "is it going to rain", .found = &.{} },
        .{ .query = "install a skill", .found = &.{0} },
        .{ .query = "storage", .found = &.{0} },
        .{ .query = "monitor", .found = &.{1} },
        .{ .query = "watch the background command", .found = &.{1} },
    };
    for (cases) |case| {
        const query = try lexical_relevance.prepare(case.query);
        const found = try rankAll(alloc, &query, .compatible, &documents);
        defer alloc.free(found);
        try std.testing.expectEqualSlices(usize, case.found, found);
    }
}

test "a query of more words than a hit counter holds, each in a description, matches without overflow" {
    const alloc = std.testing.allocator;
    const words = 300;
    var text_buffer: [words * "word000 ".len]u8 = undefined;
    var text: std.Io.Writer = .fixed(&text_buffer);
    for (0..words) |index| try text.print("word{d:0>3} ", .{index});
    const query = try lexical_relevance.prepare(text.buffered());
    try std.testing.expectEqual(@as(usize, words), query.token_count);
    const documents = [_]Document{
        .{
            .identities = .{ "every-word", "" },
            .stable_key = "skill:every-word",
            .primary = .{ "every-word", "", "", "" },
            .secondary = .{ text.buffered(), "", "" },
        },
        .{
            .identities = .{ "other", "" },
            .stable_key = "skill:other",
            .primary = .{ "other", "", "", "" },
            .secondary = .{ "Nothing alike.", "", "" },
        },
    };
    var page = try retrieve(alloc, .{ .query = &query, .relevance_policy = .intent }, .skill, &documents);
    defer page.deinit(alloc);
    var indexes: [documents.len]usize = undefined;
    try std.testing.expectEqualSlices(usize, &.{0}, matchIndexes(&indexes, page));
}

test "words of any script find the entries whose descriptions hold them" {
    const alloc = std.testing.allocator;
    const documents = [_]Document{
        .{
            .identities = .{ "order-history", "" },
            .stable_key = "skill:order-history",
            .primary = .{ "order-history", "", "", "" },
            .secondary = .{ "注文履歴を検索します。", "", "" },
        },
        .{
            .identities = .{ "reservations", "" },
            .stable_key = "skill:reservations",
            .primary = .{ "reservations", "", "", "" },
            .secondary = .{ "Faire une réservation d'hôtel.", "", "" },
        },
        .{
            .identities = .{ "changelog-helper", "" },
            .stable_key = "skill:changelog-helper",
            .primary = .{ "changelog-helper", "", "", "" },
            .secondary = .{ "Keep the changelog.", "", "" },
        },
    };
    const Case = struct { query: []const u8, found: []const usize };
    const cases = [_]Case{
        .{ .query = "検索", .found = &.{0} },
        .{ .query = "検索 注文 履歴", .found = &.{0} },
        .{ .query = "注文履歴　検索", .found = &.{0} },
        .{ .query = "réservation", .found = &.{1} },
        .{ .query = "log", .found = &.{} },
    };
    for (cases) |case| {
        const query = try lexical_relevance.prepare(case.query);
        var page = try retrieve(alloc, .{ .query = &query, .relevance_policy = .intent }, .skill, &documents);
        defer page.deinit(alloc);
        var indexes: [documents.len]usize = undefined;
        try std.testing.expectEqualSlices(usize, case.found, matchIndexes(&indexes, page));
    }
}

test "inventory cursor partitions twenty eight tools without gaps" {
    const alloc = std.testing.allocator;
    const query = try lexical_relevance.prepare("");
    var name_storage: [28][24]u8 = undefined;
    var documents: [28]Document = undefined;
    for (&documents, 0..) |*document, index| {
        const name = try std.mem.print(&name_storage[index], "mcp_datadog_tool_{d:0>2}", .{index});
        document.* = .{
            .identities = .{ name, "" },
            .stable_key = name,
            .primary = .{ "datadog", name, "", "" },
        };
    }

    var seen: [28]bool = @splat(false);
    var cursor: ?[]u8 = null;
    defer if (cursor) |value| alloc.free(value);
    var total_seen: usize = 0;
    while (true) {
        var page = try retrieve(
            alloc,
            .{
                .query = &query,
                .kind = .mcp,
                .server = "datadog",
                .limit = 5,
                .cursor = cursor,
            },
            .mcp,
            &documents,
        );
        defer page.deinit(alloc);
        for (page.matches) |match| {
            try std.testing.expect(!seen[match.document_index]);
            seen[match.document_index] = true;
            total_seen += 1;
        }
        const next = try page.cursorAfter(alloc, page.matches.len);
        if (cursor) |value| alloc.free(value);
        cursor = next;
        if (cursor == null) break;
    }
    try std.testing.expectEqual(@as(usize, 28), total_seen);
    for (seen) |value| try std.testing.expect(value);
}

test "a page offers a cursor only after a match it keeps, so every cursor moves on" {
    const alloc = std.testing.allocator;
    const query = try lexical_relevance.prepare("");
    var documents: [3]Document = undefined;
    const names = [_][]const u8{ "mcp_datadog_a", "mcp_datadog_b", "mcp_datadog_c" };
    for (&documents, names) |*document, name| document.* = .{
        .identities = .{ name, "" },
        .stable_key = name,
        .primary = .{ "datadog", name, "", "" },
    };
    const request: Request = .{ .query = &query, .kind = .mcp, .server = "datadog", .limit = 2 };
    var first = try retrieve(alloc, request, .mcp, &documents);
    defer first.deinit(alloc);
    try std.testing.expect(try first.cursorAfter(alloc, 0) == null);
    const cursor = (try first.cursorAfter(alloc, 1)).?;
    defer alloc.free(cursor);

    var next = request;
    next.cursor = cursor;
    var second = try retrieve(alloc, next, .mcp, &documents);
    defer second.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), second.start_offset);
    // A cursor that keeps no match would start this same page again.
    try std.testing.expect(try second.cursorAfter(alloc, 0) == null);
    const last = (try second.cursorAfter(alloc, 1)).?;
    defer alloc.free(last);
    try std.testing.expectEqualStrings(cursor[0 .. cursor.len - 1], last[0 .. last.len - 1]);
    try std.testing.expectEqual(@as(u8, '2'), last[last.len - 1]);
}

test "cursor is bound to request and catalog fingerprint" {
    const alloc = std.testing.allocator;
    const query = try lexical_relevance.prepare("monitor incidents");
    const changed_query = try lexical_relevance.prepare("security signals");
    const documents = [_]Document{
        .{
            .identities = .{ "mcp_datadog_monitors", "" },
            .stable_key = "mcp:datadog:monitors",
            .primary = .{ "datadog", "monitors", "", "" },
            .secondary = .{ "Monitor incidents", "", "" },
        },
        .{
            .identities = .{ "mcp_datadog_incidents", "" },
            .stable_key = "mcp:datadog:incidents",
            .primary = .{ "datadog", "incidents", "", "" },
            .secondary = .{ "Monitor incidents", "", "" },
        },
    };
    var first = try retrieve(
        alloc,
        .{ .query = &query, .kind = .mcp, .server = "datadog", .limit = 1 },
        .mcp,
        &documents,
    );
    defer first.deinit(alloc);
    const cursor = (try first.cursorAfter(alloc, first.matches.len)).?;
    defer alloc.free(cursor);

    try std.testing.expectError(
        error.InvalidCursor,
        retrieve(
            alloc,
            .{
                .query = &changed_query,
                .kind = .mcp,
                .server = "datadog",
                .limit = 1,
                .cursor = cursor,
            },
            .mcp,
            &documents,
        ),
    );

    var changed_documents = documents;
    changed_documents[1].secondary[0] = "Changed catalog";
    try std.testing.expectError(
        error.StaleCursor,
        retrieve(
            alloc,
            .{
                .query = &query,
                .kind = .mcp,
                .server = "datadog",
                .limit = 1,
                .cursor = cursor,
            },
            .mcp,
            &changed_documents,
        ),
    );
}

test "large catalog retrieval remains bounded to the requested page" {
    const alloc = std.testing.allocator;
    const query = try lexical_relevance.prepare("monitor incidents");
    const documents = try alloc.alloc(Document, 10_000);
    defer alloc.free(documents);
    for (documents, 0..) |*document, index| {
        document.* = .{
            .identities = .{ "monitor", "" },
            .stable_key = if (index % 2 == 0) "monitor-even" else "monitor-odd",
            .primary = .{ "datadog", "monitor", "", "" },
            .secondary = .{ "Read monitor incidents", "", "" },
        };
    }
    var page = try retrieve(
        alloc,
        .{ .query = &query, .kind = .mcp, .server = "datadog", .limit = max_limit },
        .mcp,
        documents,
    );
    defer page.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 10_000), page.total_matches);
    try std.testing.expectEqual(max_limit, page.matches.len);
    const cursor = (try page.cursorAfter(alloc, page.matches.len)).?;
    defer alloc.free(cursor);
    try std.testing.expect(cursor.len <= max_cursor_bytes);
}

test "retrieval releases every allocation failure" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            const query = try lexical_relevance.prepare("monitor incidents");
            const documents = [_]Document{
                .{
                    .identities = .{ "monitor", "" },
                    .stable_key = "mcp:datadog:monitor",
                    .primary = .{ "datadog", "monitor", "", "" },
                    .secondary = .{ "Read monitor incidents", "", "" },
                },
                .{
                    .identities = .{ "incident", "" },
                    .stable_key = "mcp:datadog:incident",
                    .primary = .{ "datadog", "incident", "", "" },
                    .secondary = .{ "Read monitor incidents", "", "" },
                },
            };
            var page = try retrieve(
                alloc,
                .{ .query = &query, .kind = .mcp, .server = "datadog", .limit = 1 },
                .mcp,
                &documents,
            );
            defer page.deinit(alloc);
            const cursor = (try page.cursorAfter(alloc, page.matches.len)).?;
            alloc.free(cursor);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{});
}
