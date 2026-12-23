const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const sse = @import("sse.zig");
const function_tools = @import("function_tools.zig");
const json_depth = @import("../core/shared/json_depth.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const served_model = @import("../core/config/served_model.zig");
const request_fragment = @import("../core/config/request_fragment.zig");
const model_provider = @import("../core/config/model_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const url_reader = @import("../core/shared/url_reader.zig");
const secret_wipe = @import("../core/auth/secret.zig");

const Allocator = std.mem.Allocator;

pub const ToolChoiceMode = configured_provider.ToolChoiceMode;
pub const Options = struct {
    tool_choice_mode: ToolChoiceMode = .omit,
    /// Borrowed only during serialization; includes the configured authority binding.
    provider: ?*const model_provider.ProviderId = null,
    /// The field that carries the output limit; servers differ on which they read.
    output_limit_field: configured_provider.OutputLimitField = .max_tokens,
    /// The model's own request fields, from the connection's settings.
    request_fields: request_fragment.Fragment = .{},
    /// The fields of the effort level the request carries, from the
    /// connection's settings. Null when the model does not declare that
    /// level: a request that names one anyway is refused, never sent without
    /// it (`tests/tla/configured_provider/ConfiguredRequest.tla`
    /// EffortOnlyWhenDeclared).
    effort_fields: ?request_fragment.Fragment = null,
};

pub const Error = error{
    OutOfMemory,
    InvalidProviderPrompt,
    InvalidModel,
    UnsupportedProviderOption,
    UnsupportedVision,
    UnsupportedResponseFormat,
    UnsupportedReplay,
    InvalidProviderState,
    ReplayTooLarge,
    UnsupportedToolProvenance,
    InvalidOutputLimit,
    InvalidToolSelection,
    InvalidToolSchema,
    InvalidToolCallId,
    InvalidToolName,
    InvalidToolArguments,
    InvalidToolHistory,
    ImageUnavailable,
    RequiredToolMissing,
    UnexpectedToolCall,
    InvalidChunk,
    MalformedChatCompletionsChunk,
    ConflictingIdentity,
    InvalidFinishReason,
    InconsistentFinishReason,
    IncompleteStream,
    StreamClosed,
    ProviderError,
    ContentFiltered,
    Refused,
    EventTooLarge,
    StreamTooLarge,
    TooManyEvents,
    TooManyTools,
    IdentityTooLarge,
    ArgumentsTooLarge,
    ContentTooLarge,
    JsonTooDeep,
    Cancelled,
    ReadFailed,
};

const max_selected_tools = function_tools.max_selected_tools;
const max_name_bytes = function_tools.max_name_bytes;
const max_history_arguments_bytes = 1024 * 1024;
const max_json_depth = json_depth.max_depth;

fn validate_request(request: stream_provider.RequestData, effort_declared: bool) Error!void {
    try request.validatePrompt();
    configured_provider.validate_model_id(request.model) catch return error.InvalidModel;
    const options = request.provider_options;
    if (options.reasoning != null and !effort_declared) return error.UnsupportedProviderOption;
    if (options.fast or options.prompt_caching) return error.UnsupportedProviderOption;
    if (options.provider_order.len != 0) return error.UnsupportedProviderOption;
    // A structured reply travels as a JSON schema, which needs an object.
    if (request.response_format) |format| if (format.schema != .object) return error.UnsupportedResponseFormat;
    // The vision tool runs through a separate provider request; inline image
    // content on user and tool-result messages serializes natively below.
    // Verified snapshots come from the vision executor's structured request
    // and travel on its last user message.
    if (request.verified_images) |images| if (images.len != 0) {
        if (request.response_format == null or function_tools.last_user_index(request.messages) == null) return error.UnsupportedVision;
    };
    if (request.max_output_tokens == 0) return error.InvalidOutputLimit;
    for (request.messages) |message| {
        if (message.images.len != 0 and message.role != .user) return error.InvalidProviderPrompt;
        if (message.provider_replay != null and message.role != .assistant) return error.InvalidProviderState;
        if (message.role != .assistant and message.tool_calls.len != 0) return error.InvalidToolHistory;
        if (message.role != .tool and message.tool_call_id != null) return error.InvalidToolHistory;
        if (message.role != .assistant and message.content == null) return error.InvalidProviderPrompt;
        if (message.role == .assistant and message.content == null and message.tool_calls.len == 0 and message.provider_replay == null) return error.InvalidProviderPrompt;
    }
}

fn check_json_depth(text: []const u8) Error!void {
    if (json_depth.exceeds(text)) return error.JsonTooDeep;
}

/// Takes ownership of `body`, wipes it, and returns the caller-owned copy
/// that `redact_error_detail` makes, with `credential` masked when there is
/// one: the detail reaches the turn, its events, and the saved session, so a
/// server that quotes a key back must not put it there. A host-managed
/// request holds no credential, and its body is masked all the same.
pub fn redactOwnedErrorBody(alloc: Allocator, body: []u8, credential: ?[]const u8) Allocator.Error![]u8 {
    var slot: [1][]const u8 = undefined;
    return redactOwnedErrorBodyKeys(alloc, body, secretList(&slot, credential));
}

/// Like `redactOwnedErrorBody`, masking every secret in `secrets` together (for
/// example both a loaded replacement key and the prior credential after a 401
/// replay).
pub fn redactOwnedErrorBodyKeys(alloc: Allocator, body: []u8, secrets: []const []const u8) Allocator.Error![]u8 {
    defer secret_wipe.zeroAndFree(alloc, body);
    return redact_error_detail(alloc, body, secrets);
}

/// Masks `credential` in the provider failure detail that `completion` owns,
/// as `redactOwnedErrorBody` masks an error body: an error event in a reply
/// can quote the key as an error body can, and the detail reaches the
/// transcript, the trace, and `fx ask --json`. The unmasked detail goes back
/// wiped, on failure too, which leaves the completion without one.
pub fn redactCompletionFailureDetail(alloc: Allocator, completion: *types.ModelCompletion, credential: ?[]const u8) Allocator.Error!void {
    var slot: [1][]const u8 = undefined;
    return redactCompletionFailureDetailKeys(alloc, completion, secretList(&slot, credential));
}

/// Like `redactCompletionFailureDetail`, masking every secret in `secrets`
/// together.
pub fn redactCompletionFailureDetailKeys(alloc: Allocator, completion: *types.ModelCompletion, secrets: []const []const u8) Allocator.Error!void {
    const detail = completion.provider_failure_detail orelse return;
    completion.provider_failure_detail = null;
    completion.provider_failure_detail = try redactOwnedErrorBodyKeys(alloc, @constCast(detail), secrets);
}

test "an owned error body loses the credential it quotes, and stays bounded" {
    const alloc = std.testing.allocator;
    const echoed = try alloc.dupe(u8, "{\"error\":{\"message\":\"refused secret-token\"}}");
    const masked = try redactOwnedErrorBody(alloc, echoed, "secret-token");
    defer alloc.free(masked);
    try std.testing.expect(std.mem.find(u8, masked, "secret-token") == null);
    try std.testing.expect(std.mem.find(u8, masked, "refused") != null);

    // A body past the local limit becomes a fixed message.
    const huge = try alloc.alloc(u8, 1 << 20);
    @memset(huge, 'x');
    const bounded = try redactOwnedErrorBody(alloc, huge, "secret-token");
    defer alloc.free(bounded);
    try std.testing.expect(bounded.len < 128);

    const empty = try redactOwnedErrorBody(alloc, try alloc.dupe(u8, ""), "");
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

test "an owned error body with no credential still loses every known token shape, and stays bounded" {
    // A host-managed request holds no credential, and its refusal can quote
    // tokens JSON-escaped in any field.
    const alloc = std.testing.allocator;
    const quoting = "{\"detail\":\"rejected \\u0076ck_HostCustomLeak01234567890 and 1\\/\\/0gHostCustomRefresh0123456789abcde\"}";
    const masked = try redactOwnedErrorBody(alloc, try alloc.dupe(u8, quoting), null);
    defer alloc.free(masked);
    try std.testing.expectEqualStrings("{\"detail\":\"rejected [redacted] and [redacted]\"}", masked);

    const plain = try redactOwnedErrorBody(alloc, try alloc.dupe(u8, "refused AIzaSyHostCustomLeak0123456789abcdefghij"), null);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("refused [redacted]", plain);

    const huge = try alloc.alloc(u8, 1 << 20);
    @memset(huge, 'x');
    const bounded = try redactOwnedErrorBody(alloc, huge, null);
    defer alloc.free(bounded);
    try std.testing.expect(bounded.len < 128);
}

/// The longest provider error detail fx decodes and masks; a longer one
/// becomes a fixed message.
const max_error_detail_bytes: usize = 64 * 1024;
/// The longest held secret fx masks in an error detail; with a longer one the
/// detail becomes a fixed message.
const max_masked_secret_bytes: usize = secret_wipe.max_active_host_managed_token_bytes;

/// Caller owns the bounded diagnostic, which holds none of `secrets` and no
/// secret of a shape `text_utils.maskSecretsCutShort` knows. Each JSON string and key
/// is masked after it is decoded, so later diagnostic decoding cannot restore
/// an escaped secret, and the detail stays valid JSON; the parse reads the
/// whole text and cuts none of it. `secrets` are masked with asterisks first,
/// then the other shapes, and once more over the whole detail.
pub fn redact_error_detail(alloc: Allocator, raw: []const u8, secrets: []const []const u8) Allocator.Error![]u8 {
    if (secret_wipe.hasUnredactedHostManagedTokens()) return alloc.dupe(u8, text_utils.redaction_marker);
    if (raw.len > max_error_detail_bytes) return alloc.dupe(u8, "Provider error details exceeded the local limit");
    for (secrets) |value| if (value.len > max_masked_secret_bytes) return alloc.dupe(u8, "Provider error details exceeded the local limit");
    check_json_depth(raw) catch return alloc.dupe(u8, "Provider error details exceeded the nesting limit");
    // Built through Wiping: the parse tree and the growing writers give back blocks that hold the credential.
    var wiping: secret_wipe.Wiping = .init(alloc);
    const wiped = wiping.allocator();
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const json_shaped = trimmed.len != 0 and (trimmed[0] == '{' or trimmed[0] == '[' or trimmed[0] == '"');
    var parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, wiped, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => if (json_shaped) return alloc.dupe(u8, "Provider error details could not be decoded") else null,
    };
    defer if (parsed) |*value| value.deinit();
    // Include every active host-managed token across live owners alongside
    // explicit secrets so host-managed error bodies echoing them are redacted
    // even when `secrets` does not carry them (`RULES.md` R4.8). Declared
    // before `held` so LIFO teardown releases `held` before wiping the tokens.
    const active_host_tokens = try secret_wipe.copyActiveHostManagedTokens(wiped);
    defer secret_wipe.freeActiveHostManagedTokens(alloc, active_host_tokens);
    if (secret_wipe.hasUnredactedHostManagedTokens()) return alloc.dupe(u8, text_utils.redaction_marker);
    // Each secret's forms are built once for the whole detail, and each
    // string's copies live in `scratch` only while it is masked, so what this
    // holds grows with `raw` and `secrets`, not with their product.
    const held = try HeldForms.init(alloc, secrets, active_host_tokens);
    defer held.deinit(alloc);
    var scratch: std.heap.ArenaAllocator = .init(wiped);
    defer scratch.deinit();
    const detail = if (parsed) |*value| detail: {
        // Pre-mask JSON string literals containing `\u00` before JSON decoding
        // turns escapes like `\u0027` or `\u0022` into literal quotes that
        // would end a quoted secret field early.
        switch (try preMaskJsonStrings(wiped, &scratch, raw, held.forms)) {
            .invalid => return alloc.dupe(u8, "Provider error details could not be decoded"),
            .masked => |rewritten| {
                defer secret_wipe.zeroAndFree(alloc, rewritten);
                var reparsed = std.json.parseFromSlice(std.json.Value, wiped, rewritten, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return alloc.dupe(u8, "Provider error details could not be decoded"),
                };
                defer reparsed.deinit();
                try maskJsonSecrets(reparsed.arena.allocator(), &scratch, &reparsed.value, held.forms);
                break :detail try std.json.Stringify.valueAlloc(wiped, reparsed.value, .{});
            },
            .unchanged => {
                try maskJsonSecrets(value.arena.allocator(), &scratch, &value.value, held.forms);
                break :detail try std.json.Stringify.valueAlloc(wiped, value.value, .{});
            },
        }
    } else try maskSecretText(alloc, &scratch, raw, held.forms);
    if (detail.len > max_error_detail_bytes) {
        secret_wipe.zeroAndFree(alloc, detail);
        return alloc.dupe(u8, "Provider error details exceeded the local limit");
    }
    errdefer secret_wipe.zeroAndFree(alloc, detail);
    try maskHeldForms(alloc, detail, held.forms);
    return detail;
}

/// Masks each held secret, given by its `forms`, and every other secret in
/// every string of `value`, object keys included, in place. `arena` owns the
/// masked strings and the rebuilt objects.
fn maskJsonSecrets(arena: Allocator, scratch: *std.heap.ArenaAllocator, value: *std.json.Value, forms: []const []const u8) Allocator.Error!void {
    switch (value.*) {
        .string => |text| value.* = .{ .string = try maskSecretText(arena, scratch, text, forms) },
        .array => |*items| for (items.items) |*item| try maskJsonSecrets(arena, scratch, item, forms),
        .object => |*fields| {
            var masked: std.json.ObjectMap = .empty;
            for (fields.keys(), fields.values()) |key, *field| {
                if (isSecretField(key, field.*)) {
                    field.* = .{ .string = text_utils.redaction_marker };
                } else try maskJsonSecrets(arena, scratch, field, forms);
                try masked.put(arena, try maskSecretText(arena, scratch, key, forms), field.*);
            }
            value.* = .{ .object = masked };
        },
        else => {},
    }
}

/// Whether `value` is a secret by the name of its field alone: a string or a
/// number under a decoded `key` that the one key rule names
/// (`text_utils.isSecretKey`), other than a count such as `max_tokens`. Each
/// string is masked apart from its key, so an opaque password of no known
/// shape is found only here.
fn isSecretField(key: []const u8, value: std.json.Value) bool {
    switch (value) {
        .string, .number_string, .integer, .float => {},
        else => return false,
    }
    return text_utils.isSecretKey(key) and !text_utils.isCountKey(key);
}

/// `text` with each held secret, given by its `forms`, masked first, with
/// asterisks of its length, then every secret `text_utils.maskSecretsCutShort`
/// knows, whole or ended by a cut marker, after each URL with a key in a host
/// (`url_reader.hideUrlsWithKeyHosts`). `alloc` owns the result. The work is
/// done in `scratch`, which is reset before this returns.
fn maskSecretText(alloc: Allocator, scratch: *std.heap.ArenaAllocator, text: []const u8, forms: []const []const u8) Allocator.Error![]u8 {
    defer _ = scratch.reset(.retain_capacity);
    const work = scratch.allocator();
    const copy = try work.dupe(u8, text);
    try maskHeldForms(work, copy, forms);
    // Mask `\u00XX`-obfuscated occurrences of explicit held secrets without
    // decoding unrelated escapes, then apply URL and contextual masking to the
    // raw text before decoding printable ASCII escapes. This keeps an escaped
    // quote or delimiter (such as `\u0027` inside `password: 'a\u0027b'`) from
    // ending a quoted secret field early, while still masking held tokens whose
    // prefix would otherwise be split by `maskSecretsCutShort`.
    const raw_for_contextual = if (forms.len > 0 and std.mem.find(u8, copy, "\\u00") != null)
        try maskHeldFormsAcrossUnicodeEscapes(work, copy, forms, false, null)
    else
        copy;
    const pre_masked = try maskContextualStagedUnicode(work, raw_for_contextual, false);
    if (try decodePrintableAsciiUnicodeEscapes(work, pre_masked)) |decoded| {
        try maskHeldForms(work, decoded, forms);
        return alloc.dupe(u8, try text_utils.maskSecretsCutShort(work, try url_reader.hideUrlsWithKeyHosts(work, decoded)));
    }
    return alloc.dupe(u8, pre_masked);
}

/// Applies URL and contextual secret masking across three stages without
/// decoding quote or backslash escapes (`'`, `"`, `` ` ``, `\`) early:
/// 1. Raw text (protects unquoted values containing `\u0020` and quoted values
///    containing `\u0027`/`\u0022`/`\u0060`).
/// 2. Non-quote, non-space `\u00XX` decoded (catches escaped contextual keys or
///    colons such as `\u0070assword\u003a secret\u0020tail`).
/// 3. Non-quote `\u00XX` including `\u0020` decoded (catches
///    `\u0070assword\u003a\u0020'a\u0027b'` before the inner quote is decoded).
fn maskContextualStagedUnicode(
    work: Allocator,
    text: []const u8,
    respect_json_escapes: bool,
) Allocator.Error![]const u8 {
    var current = try text_utils.maskSecretsCutShort(work, try url_reader.hideUrlsWithKeyHosts(work, text));
    if (std.mem.find(u8, current, "\\u00") == null) return current;
    if (try decodeNonQuoteUnicodeEscapes(work, current, false, respect_json_escapes)) |no_space| {
        const masked = try text_utils.maskSecretsCutShort(work, try url_reader.hideUrlsWithKeyHosts(work, no_space));
        if (!std.mem.eql(u8, masked, no_space)) current = masked;
    }
    if (std.mem.find(u8, current, "\\u00") != null) {
        if (try decodeNonQuoteUnicodeEscapes(work, current, true, respect_json_escapes)) |with_space| {
            const masked = try text_utils.maskSecretsCutShort(work, try url_reader.hideUrlsWithKeyHosts(work, with_space));
            if (!std.mem.eql(u8, masked, with_space)) current = masked;
        }
    }
    return current;
}

const PreMaskedJson = union(enum) {
    unchanged,
    masked: []u8,
    invalid,
};

/// Walks a validated JSON document `raw` and masks each raw string literal that
/// contains `\u00` before JSON decoding expands escapes. Returns `.unchanged`
/// with no output allocation when no string literal changes, `.invalid` if
/// masking breaks a JSON string escape or quote boundary, or `.masked` with an
/// owned slice allocated through `wiped`.
fn preMaskJsonStrings(
    wiped: Allocator,
    scratch: *std.heap.ArenaAllocator,
    raw: []const u8,
    forms: []const []const u8,
) Allocator.Error!PreMaskedJson {
    if (std.mem.find(u8, raw, "\\u00") == null) return .unchanged;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(wiped);
    var copied: usize = 0;
    var changed = false;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '"') {
            i += 1;
            continue;
        }
        const inner_start = i + 1;
        var j = inner_start;
        while (j < raw.len) {
            if (raw[j] == '\\') {
                if (j + 1 >= raw.len) {
                    out.deinit(wiped);
                    return .invalid;
                }
                j += 2;
                continue;
            }
            if (raw[j] == '"') break;
            j += 1;
        }
        if (j >= raw.len) {
            out.deinit(wiped);
            return .invalid;
        }
        const inner = raw[inner_start..j];
        if (std.mem.find(u8, inner, "\\u00") != null) {
            defer _ = scratch.reset(.retain_capacity);
            const work = scratch.allocator();
            const union_plain = (try preMaskJsonStringUnion(work, inner, forms)) orelse {
                out.deinit(wiped);
                return .invalid;
            };
            if (union_plain) |plain_masked| {
                try out.appendSlice(wiped, raw[copied..inner_start]);
                try appendJsonEscaped(wiped, &out, plain_masked);
                copied = j;
                changed = true;
            }
        }
        i = j + 1;
    }
    if (!changed) {
        out.deinit(wiped);
        return .unchanged;
    }
    try out.appendSlice(wiped, raw[copied..]);
    return .{ .masked = try out.toOwnedSlice(wiped) };
}

const RedactMark = enum(u2) { none, held, redacted_url, redacted };

const DecodedJsonString = struct {
    plain: []u8,
    raw_to_plain_start: []u32,
    raw_to_plain_end: []u32,
};

fn parseHex4(slice: []const u8) ?u16 {
    const a: u16 = hexValue(slice[0]) orelse return null;
    const b: u16 = hexValue(slice[1]) orelse return null;
    const c: u16 = hexValue(slice[2]) orelse return null;
    const d: u16 = hexValue(slice[3]) orelse return null;
    return (a << 12) | (b << 8) | (c << 4) | d;
}

fn decodeJsonStringMapped(work: Allocator, inner: []const u8) Allocator.Error!?DecodedJsonString {
    const plain = try work.alloc(u8, inner.len);
    const starts = try work.alloc(u32, inner.len);
    const ends = try work.alloc(u32, inner.len);
    var r: usize = 0;
    var p: usize = 0;
    while (r < inner.len) {
        const b = inner[r];
        if (b < 0x20 or b == '"') return null;
        if (b != '\\') {
            const p0: u32 = @intCast(p);
            plain[p] = b;
            p += 1;
            starts[r] = p0;
            ends[r] = @intCast(p);
            r += 1;
            continue;
        }
        if (r + 1 >= inner.len) return null;
        const r0 = r;
        const p0: u32 = @intCast(p);
        switch (inner[r + 1]) {
            '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => |esc| {
                plain[p] = switch (esc) {
                    '"' => '"',
                    '\\' => '\\',
                    '/' => '/',
                    'b' => 0x08,
                    'f' => 0x0c,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    else => unreachable,
                };
                p += 1;
                r += 2;
            },
            'u' => {
                if (r + 6 > inner.len) return null;
                const unit0 = parseHex4(inner[r + 2 .. r + 6]) orelse return null;
                var cp: u21 = unit0;
                r += 6;
                if (unit0 >= 0xD800 and unit0 <= 0xDBFF) {
                    if (r + 6 > inner.len or inner[r] != '\\' or inner[r + 1] != 'u') return null;
                    const unit1 = parseHex4(inner[r + 2 .. r + 6]) orelse return null;
                    if (unit1 < 0xDC00 or unit1 > 0xDFFF) return null;
                    cp = 0x10000 + (@as(u21, unit0 - 0xD800) << 10) + @as(u21, unit1 - 0xDC00);
                    r += 6;
                } else if (unit0 >= 0xDC00 and unit0 <= 0xDFFF) {
                    return null;
                }
                const encoded = std.unicode.utf8Encode(cp, plain[p..]) catch return null;
                p += encoded;
            },
            else => return null,
        }
        const p1: u32 = @intCast(p);
        @memset(starts[r0..r], p0);
        @memset(ends[r0..r], p1);
    }
    return .{
        .plain = plain[0..p],
        .raw_to_plain_start = starts,
        .raw_to_plain_end = ends,
    };
}

fn buildNonQuoteStage(
    work: Allocator,
    src: []const u8,
    src_starts: []const u32,
    src_ends: []const u32,
    decode_space: bool,
) Allocator.Error!?struct { text: []u8, starts: []u32, ends: []u32 } {
    if (std.mem.find(u8, src, "\\u00") == null) return null;
    const text = try work.alloc(u8, src.len);
    const starts = try work.alloc(u32, src.len);
    const ends = try work.alloc(u32, src.len);
    var r: usize = 0;
    var w: usize = 0;
    const min_byte: u8 = if (decode_space) 0x20 else 0x21;
    while (r < src.len) {
        if (src[r] == '\\' and r + 1 < src.len and src[r + 1] != 'u') {
            text[w] = src[r];
            starts[w] = src_starts[r];
            ends[w] = src_ends[r];
            text[w + 1] = src[r + 1];
            starts[w + 1] = src_starts[r + 1];
            ends[w + 1] = src_ends[r + 1];
            w += 2;
            r += 2;
            continue;
        }
        if (r + 6 <= src.len and src[r] == '\\' and src[r + 1] == 'u' and src[r + 2] == '0' and src[r + 3] == '0') {
            if (hexValue(src[r + 4])) |hi| if (hexValue(src[r + 5])) |lo| {
                const decoded: u8 = (hi << 4) | lo;
                if (decoded >= min_byte and decoded <= 0x7e and
                    decoded != '\'' and decoded != '"' and decoded != '`' and decoded != '\\')
                {
                    text[w] = decoded;
                    starts[w] = src_starts[r];
                    ends[w] = src_ends[r + 5];
                    w += 1;
                    r += 6;
                    continue;
                }
            };
        }
        text[w] = src[r];
        starts[w] = src_starts[r];
        ends[w] = src_ends[r];
        w += 1;
        r += 1;
    }
    if (w == src.len) return null;
    return .{ .text = text[0..w], .starts = starts[0..w], .ends = ends[0..w] };
}

fn markRange(marks: []RedactMark, start: usize, end: usize, kind: RedactMark) void {
    const lo = @min(start, marks.len);
    const hi = @min(end, marks.len);
    for (marks[lo..hi]) |*slot| {
        if (@backingInt(kind) > @backingInt(slot.*)) slot.* = kind;
    }
}

fn nextMarkerPos(slice: []const u8) ?usize {
    const a = std.mem.find(u8, slice, "[redacted URL]");
    const b = std.mem.find(u8, slice, text_utils.redaction_marker);
    if (a != null and b != null) return @min(a.?, b.?);
    return a orelse b;
}

fn mergeMaskedDiff(
    src: []const u8,
    masked: []const u8,
    starts: ?[]const u32,
    ends: ?[]const u32,
    marks: []RedactMark,
) bool {
    if (std.mem.eql(u8, src, masked)) return false;
    var s_i: usize = 0;
    var m_i: usize = 0;
    while (m_i < masked.len) {
        // Match full redaction markers before literal bytes so a secret
        // starting with `[` cannot consume the marker opener and leak bytes.
        const marker: ?struct { len: usize, kind: RedactMark } = if (std.mem.startsWith(u8, masked[m_i..], "[redacted URL]"))
            .{ .len = "[redacted URL]".len, .kind = .redacted_url }
        else if (std.mem.startsWith(u8, masked[m_i..], text_utils.redaction_marker))
            .{ .len = text_utils.redaction_marker.len, .kind = .redacted }
        else
            null;
        if (marker) |mk| {
            m_i += mk.len;
            const anchor_len = nextMarkerPos(masked[m_i..]) orelse (masked.len - m_i);
            const anchor = masked[m_i .. m_i + anchor_len];
            const next_s = if (anchor.len == 0)
                src.len
            else if (m_i + anchor.len == masked.len)
                if (std.mem.findLast(u8, src[s_i..], anchor)) |off| s_i + off else src.len
            else if (std.mem.find(u8, src[s_i..], anchor)) |off|
                s_i + off
            else
                src.len;
            if (starts != null and ends != null) {
                for (s_i..next_s) |k| markRange(marks, starts.?[k], ends.?[k], mk.kind);
            } else {
                markRange(marks, s_i, next_s, mk.kind);
            }
            s_i = next_s;
            continue;
        }
        if (s_i < src.len and src[s_i] == masked[m_i]) {
            s_i += 1;
            m_i += 1;
            continue;
        }
        // Unrecognized non-marker diff: fail closed over the remaining tail.
        break;
    }
    if (s_i < src.len) {
        const from = if (starts != null) starts.?[s_i] else s_i;
        markRange(marks, from, marks.len, .redacted);
    }
    return true;
}

/// Evaluates contextual masking independently across four views of `inner`
/// (raw JSON inner, non-quote non-space decoded, non-quote decoded, and full
/// RFC 8259 decoded) and takes the byte-wise union of redacted spans in decoded
/// space so an earlier pre-mask pass can never break quote or backslash-escape
/// boundaries for a later pass (e.g. `token=\u0022A B\u0022` or
/// `password: \"A\u005c\"B\"`), while still blocking `\u0027`/`\u0022` split
/// quotes and escaped prefixes. Returns `null` on invalid JSON string syntax,
/// `null` inner option when unchanged, or the masked decoded bytes.
fn preMaskJsonStringUnion(work: Allocator, inner: []const u8, forms: []const []const u8) Allocator.Error!??[]u8 {
    const decoded = (try decodeJsonStringMapped(work, inner)) orelse return null;
    const copy = try work.dupe(u8, inner);
    const matched_raw: ?[]bool = if (forms.len > 0) blk: {
        const buf = try work.alloc(bool, inner.len);
        @memset(buf, false);
        break :blk buf;
    } else null;
    const with_held = if (forms.len > 0)
        try maskHeldFormsAcrossUnicodeEscapes(work, copy, forms, true, matched_raw)
    else
        copy;
    std.debug.assert(with_held.len == inner.len);
    const marks = try work.alloc(RedactMark, decoded.plain.len);
    @memset(marks, .none);
    var any = false;
    if (matched_raw) |raw_marks| {
        for (raw_marks, 0..) |is_held, k| {
            if (is_held) {
                markRange(marks, decoded.raw_to_plain_start[k], decoded.raw_to_plain_end[k], .held);
                any = true;
            }
        }
    }
    const raw_masked = try text_utils.maskSecretsCutShort(work, try url_reader.hideUrlsWithKeyHosts(work, with_held));
    any = mergeMaskedDiff(with_held, raw_masked, decoded.raw_to_plain_start, decoded.raw_to_plain_end, marks) or any;

    if (try buildNonQuoteStage(work, with_held, decoded.raw_to_plain_start, decoded.raw_to_plain_end, false)) |ns| {
        const ns_masked = try text_utils.maskSecretsCutShort(work, try url_reader.hideUrlsWithKeyHosts(work, ns.text));
        any = mergeMaskedDiff(ns.text, ns_masked, ns.starts, ns.ends, marks) or any;
    }
    if (try buildNonQuoteStage(work, with_held, decoded.raw_to_plain_start, decoded.raw_to_plain_end, true)) |ws| {
        const ws_masked = try text_utils.maskSecretsCutShort(work, try url_reader.hideUrlsWithKeyHosts(work, ws.text));
        any = mergeMaskedDiff(ws.text, ws_masked, ws.starts, ws.ends, marks) or any;
    }
    const plain_masked = try text_utils.maskSecretsCutShort(work, try url_reader.hideUrlsWithKeyHosts(work, decoded.plain));
    any = mergeMaskedDiff(decoded.plain, plain_masked, null, null, marks) or any;

    if (!any) return @as(?[]u8, null);
    var out: std.ArrayList(u8) = .empty;
    var p: usize = 0;
    while (p < decoded.plain.len) {
        if (marks[p] == .none) {
            try out.append(work, decoded.plain[p]);
            p += 1;
            continue;
        }
        if (marks[p] == .held) {
            while (p < decoded.plain.len and marks[p] == .held) : (p += 1) {
                try out.append(work, '*');
            }
            continue;
        }
        var kind = marks[p];
        while (p < decoded.plain.len and (marks[p] == .redacted or marks[p] == .redacted_url)) : (p += 1) {
            if (marks[p] == .redacted) kind = .redacted;
        }
        try out.appendSlice(work, if (kind == .redacted_url) "[redacted URL]" else text_utils.redaction_marker);
    }
    return @as(?[]u8, try out.toOwnedSlice(work));
}

fn appendJsonEscaped(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8) Allocator.Error!void {
    const hex = "0123456789abcdef";
    for (bytes) |b| {
        switch (b) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            0x08 => try out.appendSlice(alloc, "\\b"),
            0x0c => try out.appendSlice(alloc, "\\f"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            0x00...0x07, 0x0b, 0x0e...0x1f => try out.appendSlice(alloc, &.{ '\\', 'u', '0', '0', hex[b >> 4], hex[b & 0xf] }),
            else => try out.append(alloc, b),
        }
    }
}

fn maskHeldFormsAcrossUnicodeEscapes(
    work: Allocator,
    copy: []u8,
    forms: []const []const u8,
    respect_json_escapes: bool,
    matched_raw: ?[]bool,
) Allocator.Error![]u8 {
    std.debug.assert(copy.len <= std.math.maxInt(u32));
    std.debug.assert(matched_raw == null or matched_raw.?.len == copy.len);
    const decoded = try work.alloc(u8, copy.len);
    const src_start = try work.alloc(u32, copy.len);
    const src_len = try work.alloc(u8, copy.len);
    var read: usize = 0;
    var write: usize = 0;
    while (read < copy.len) {
        if (respect_json_escapes and read + 1 < copy.len and copy[read] == '\\') {
            // Keep two-byte JSON escapes (such as `\\` or `\n`) atomic so a
            // double-escaped `\u00XX` or a match after `\` cannot leave a stray `\`.
            const escaped: ?u8 = switch (copy[read + 1]) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'b' => 0x08,
                'f' => 0x0c,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => null,
            };
            if (escaped) |value| {
                decoded[write] = value;
                src_start[write] = @intCast(read);
                src_len[write] = 2;
                write += 1;
                read += 2;
                continue;
            }
        }
        if (read + 6 <= copy.len and
            copy[read] == '\\' and copy[read + 1] == 'u' and copy[read + 2] == '0' and copy[read + 3] == '0')
        {
            if (hexValue(copy[read + 4])) |hi| if (hexValue(copy[read + 5])) |lo| {
                const value: u8 = (hi << 4) | lo;
                if (value >= 0x20 and value <= 0x7e) {
                    decoded[write] = value;
                    src_start[write] = @intCast(read);
                    src_len[write] = 6;
                    write += 1;
                    read += 6;
                    continue;
                }
            };
        }
        decoded[write] = copy[read];
        src_start[write] = @intCast(read);
        src_len[write] = 1;
        write += 1;
        read += 1;
    }
    const decoded_slice = decoded[0..write];
    const matched = try work.alloc(bool, write);
    @memset(matched, false);
    var any_matched = false;
    for (forms) |form| {
        if (form.len == 0) continue;
        var start: usize = 0;
        while (std.mem.findPos(u8, decoded_slice, start, form)) |at| : (start = at + 1) {
            @memset(matched[at..][0..form.len], true);
            any_matched = true;
        }
    }
    if (!any_matched) return copy;
    const out = try work.alloc(u8, copy.len);
    var out_len: usize = 0;
    for (0..write) |idx| {
        const len: usize = src_len[idx];
        if (matched[idx]) {
            @memset(out[out_len .. out_len + len], '*');
            if (matched_raw) |raw_marks| @memset(raw_marks[out_len .. out_len + len], true);
            out_len += len;
        } else {
            const start: usize = src_start[idx];
            @memcpy(out[out_len .. out_len + len], copy[start .. start + len]);
            out_len += len;
        }
    }
    std.debug.assert(out_len == copy.len);
    return out[0..out_len];
}

fn hexValue(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

/// Decodes `\u00XX` escapes for printable ASCII (`0x20..=0x7e`) into `work`
/// (backed by `secret.Wiping`) so non-JSON or double-escaped error bodies
/// cannot hide a secret from matching. Other escapes, control bytes, and
/// non-ASCII code points stay untouched. Returns `null` when nothing decoded.
fn decodeNonQuoteUnicodeEscapes(
    work: Allocator,
    text: []const u8,
    decode_space: bool,
    respect_json_escapes: bool,
) Allocator.Error!?[]u8 {
    if (std.mem.find(u8, text, "\\u00") == null) return null;
    const out = try work.alloc(u8, text.len);
    var read: usize = 0;
    var write: usize = 0;
    while (read < text.len) {
        if (respect_json_escapes and text[read] == '\\' and read + 1 < text.len and text[read + 1] != 'u') {
            out[write] = text[read];
            out[write + 1] = text[read + 1];
            write += 2;
            read += 2;
            continue;
        }
        if (read + 6 <= text.len and
            text[read] == '\\' and text[read + 1] == 'u' and text[read + 2] == '0' and text[read + 3] == '0')
        {
            if (hexValue(text[read + 4])) |hi| if (hexValue(text[read + 5])) |lo| {
                const decoded: u8 = (hi << 4) | lo;
                const min_byte: u8 = if (decode_space) 0x20 else 0x21;
                if (decoded >= min_byte and decoded <= 0x7e and
                    decoded != '\'' and decoded != '"' and decoded != '`' and decoded != '\\')
                {
                    out[write] = decoded;
                    write += 1;
                    read += 6;
                    continue;
                }
            };
        }
        out[write] = text[read];
        write += 1;
        read += 1;
    }
    if (write == text.len) return null;
    return out[0..write];
}

fn decodePrintableAsciiUnicodeEscapes(work: Allocator, text: []const u8) Allocator.Error!?[]u8 {
    if (std.mem.find(u8, text, "\\u00") == null) return null;
    const out = try work.alloc(u8, text.len);
    var read: usize = 0;
    var write: usize = 0;
    while (read < text.len) {
        if (read + 6 <= text.len and
            text[read] == '\\' and text[read + 1] == 'u' and text[read + 2] == '0' and text[read + 3] == '0')
        {
            if (hexValue(text[read + 4])) |hi| if (hexValue(text[read + 5])) |lo| {
                const decoded: u8 = (hi << 4) | lo;
                if (decoded >= 0x20 and decoded <= 0x7e) {
                    out[write] = decoded;
                    write += 1;
                    read += 6;
                    continue;
                }
            };
        }
        out[write] = text[read];
        write += 1;
        read += 1;
    }
    if (write == text.len) return null;
    return out[0..write];
}

/// Each held secret in both forms a server can quote one: as sent and
/// JSON-escaped, built once for every text it masks.
const HeldForms = struct {
    /// Borrowed from the secrets and `quoted`: as sent, then escaped.
    forms: []const []const u8,
    /// Each secret JSON-quoted, owned and wiped on `deinit`.
    quoted: [][]u8,

    fn init(alloc: Allocator, secrets: []const []const u8, extras: []const []u8) Allocator.Error!HeldForms {
        var extra_count: usize = 0;
        for (extras, 0..) |candidate, i| {
            if (candidate.len == 0) continue;
            var dup = false;
            for (secrets) |existing| if (std.mem.eql(u8, existing, candidate)) {
                dup = true;
                break;
            };
            if (!dup) for (extras[0..i]) |earlier| if (std.mem.eql(u8, earlier, candidate)) {
                dup = true;
                break;
            };
            if (!dup) extra_count += 1;
        }
        const total = secrets.len + extra_count;
        // Built through Wiping: the growing writers give back blocks that hold a secret.
        var wiping: secret_wipe.Wiping = .init(alloc);
        const quoted = try alloc.alloc([]u8, total);
        var quoted_count: usize = 0;
        errdefer {
            for (quoted[0..quoted_count]) |form| secret_wipe.zeroAndFree(alloc, form);
            alloc.free(quoted);
        }
        const forms = try alloc.alloc([]const u8, 2 * total);
        errdefer alloc.free(forms);
        for (secrets) |value| {
            const form = try std.json.Stringify.valueAlloc(wiping.allocator(), value, .{});
            quoted[quoted_count] = form;
            forms[2 * quoted_count] = value;
            forms[2 * quoted_count + 1] = form[1 .. form.len - 1];
            quoted_count += 1;
        }
        for (extras, 0..) |candidate, i| {
            if (candidate.len == 0) continue;
            var dup = false;
            for (secrets) |existing| if (std.mem.eql(u8, existing, candidate)) {
                dup = true;
                break;
            };
            if (!dup) for (extras[0..i]) |earlier| if (std.mem.eql(u8, earlier, candidate)) {
                dup = true;
                break;
            };
            if (dup) continue;
            const form = try std.json.Stringify.valueAlloc(wiping.allocator(), candidate, .{});
            quoted[quoted_count] = form;
            forms[2 * quoted_count] = candidate;
            forms[2 * quoted_count + 1] = form[1 .. form.len - 1];
            quoted_count += 1;
        }
        return .{ .forms = forms, .quoted = quoted };
    }

    fn deinit(self: HeldForms, alloc: Allocator) void {
        for (self.quoted) |form| secret_wipe.zeroAndFree(alloc, form);
        alloc.free(self.quoted);
        alloc.free(self.forms);
    }
};

/// Masks each of `secrets` and every active host-managed token in the whole of
/// `text`, in place, in both forms a server can quote one: as sent and
/// JSON-escaped. When any host-managed token could not be stored for redaction,
/// overwrites all of `text` with asterisks. This is the one way error text is
/// masked before it is bounded, trimmed, parsed, decoded or cut (RULES.md R4.8):
/// a cut made first can split a key and leave its first bytes, which no mask
/// finds after.
fn maskHeldSecrets(alloc: Allocator, text: []u8, secrets: []const []const u8) Allocator.Error!void {
    if (text.len == 0) return;
    if (secret_wipe.hasUnredactedHostManagedTokens()) {
        @memset(text, '*');
        return;
    }
    var wiping: secret_wipe.Wiping = .init(alloc);
    const active_host_tokens = try secret_wipe.copyActiveHostManagedTokens(wiping.allocator());
    defer secret_wipe.freeActiveHostManagedTokens(alloc, active_host_tokens);
    if (secret_wipe.hasUnredactedHostManagedTokens()) {
        @memset(text, '*');
        return;
    }
    if (secrets.len == 0 and active_host_tokens.len == 0) return;
    const held = try HeldForms.init(alloc, secrets, active_host_tokens);
    defer held.deinit(alloc);
    try maskHeldForms(alloc, text, held.forms);
}

/// Masks every one of `forms` in the whole of `text`, in place, with
/// asterisks. Every form is found in an unmasked copy of `text`, so a secret
/// that holds a shorter one, or overlaps another, is masked whole in any
/// order.
fn maskHeldForms(alloc: Allocator, text: []u8, forms: []const []const u8) Allocator.Error!void {
    if (text.len == 0 or forms.len == 0) return;
    const unmasked = try alloc.dupe(u8, text);
    defer secret_wipe.zeroAndFree(alloc, unmasked);
    for (forms) |form| {
        if (form.len == 0) continue;
        var start: usize = 0;
        while (std.mem.findPos(u8, unmasked, start, form)) |at| : (start = at + 1) {
            @memset(text[at..][0..form.len], '*');
        }
    }
}

/// A copy of `text` with each of `secrets` masked in the whole of it, as
/// `maskHeldSecrets` masks them, for a caller that bounds, trims or cuts it
/// next: a cut of this copy shows only asterisks of a secret it splits. The
/// caller frees it with `zeroAndFree`.
pub fn maskedForCut(alloc: Allocator, text: []const u8, secrets: []const []const u8) Allocator.Error![]u8 {
    if (text.len != 0 and secret_wipe.hasUnredactedHostManagedTokens()) {
        return alloc.dupe(u8, text_utils.redaction_marker);
    }
    const copy = try alloc.dupe(u8, text);
    var keep_copy = false;
    defer if (!keep_copy) secret_wipe.zeroAndFree(alloc, copy);
    try maskHeldSecrets(alloc, copy, secrets);
    if (text.len != 0 and secret_wipe.hasUnredactedHostManagedTokens()) {
        return alloc.dupe(u8, text_utils.redaction_marker);
    }
    keep_copy = true;
    return copy;
}

/// `key` as a list of one secret, held in `slot`, or no secrets without a key.
pub fn secretList(slot: *[1][]const u8, key: ?[]const u8) []const []const u8 {
    slot[0] = key orelse return &.{};
    return slot;
}

test "a copy for a cut masks a secret the cut splits, and leaves text without one as it is" {
    const alloc = std.testing.allocator;
    const filler: [20]u8 = @splat('x');
    const text: []const u8 = &filler ++ " refused SECRET_MARK, then more";
    // The key starts at byte 29, so a cut at 33 lands in it: the copy masks
    // it whole, and the cut shows no byte of it.
    const masked = try maskedForCut(alloc, text, &.{"SECRET_MARK"});
    defer secret_wipe.zeroAndFree(alloc, masked);
    try std.testing.expectEqualStrings(&filler ++ " refused ****", masked[0..33]);
    try std.testing.expectEqualStrings(&filler ++ " refused ***********, then more", masked);
    // A rendered JSON value quotes the key JSON-escaped.
    const escaped = try maskedForCut(alloc, "refused \"SECRET\\\\MARK\"", &.{"SECRET\\MARK"});
    defer secret_wipe.zeroAndFree(alloc, escaped);
    try std.testing.expectEqualStrings("refused \"************\"", escaped);
    // With no secret in it, the copy is the text.
    const plain = try maskedForCut(alloc, text, &.{"OTHER_KEY"});
    defer secret_wipe.zeroAndFree(alloc, plain);
    try std.testing.expectEqualStrings(text, plain);
    const none = try maskedForCut(alloc, text, &.{});
    defer secret_wipe.zeroAndFree(alloc, none);
    try std.testing.expectEqualStrings(text, none);
}

test "held secrets are masked whole when one sits inside another or overlaps it, in any order" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { secrets: []const []const u8, text: []const u8, masked: []const u8 }{
        .{ .secrets = &.{ "inner", "outer-inner-tail" }, .text = "x outer-inner-tail y", .masked = "x **************** y" },
        .{ .secrets = &.{ "outer-inner-tail", "inner" }, .text = "x outer-inner-tail y inner", .masked = "x **************** y *****" },
        .{ .secrets = &.{ "abcd", "cdef" }, .text = "x abcdef y", .masked = "x ****** y" },
        // A secret that overlaps itself, and one with no bytes.
        .{ .secrets = &.{ "aa", "" }, .text = "aaa b", .masked = "*** b" },
        // The JSON-escaped form of one secret holds another.
        .{ .secrets = &.{ "a\"b", "\\\"" }, .text = "x a\\\"b y", .masked = "x **** y" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.text});
        const text = try alloc.dupe(u8, case.text);
        defer alloc.free(text);
        try maskHeldSecrets(alloc, text, case.secrets);
        try std.testing.expectEqualStrings(case.masked, text);
    }
}

test "maskHeldSecrets wipes its unmasked copy and the escaped forms it builds" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var text = "refused SECRET_MARK and SECRET\\\\MARK_TWO".*;
    try maskHeldSecrets(scan.allocator(), &text, &.{ "SECRET_MARK", "SECRET\\MARK_TWO" });
    try std.testing.expectEqualStrings("refused *********** and ****************", &text);
    try scan.expectWiped();
}

test "chat completions error masking survives JSON and recovery decoding" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { raw: []const u8, key: []const u8 }{
        .{ .raw = "{\"error\":{\"message\":\"rejected alpha\\/beta\",\"code\":\"alpha\\/beta\"}}", .key = "alpha/beta" },
        .{ .raw = "{\"error\":{\"message\":\"rejected \\u0061lpha\"}}", .key = "alpha" },
        .{ .raw = "{\"error\":{\"message\":\"rejected alpha\\\"beta\"}}", .key = "alpha\"beta" },
        .{ .raw = "rejected alpha/beta", .key = "alpha/beta" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.raw});
        const detail = try redact_error_detail(alloc, case.raw, &.{case.key});
        defer alloc.free(detail);
        const message = try @import("../core/shared/gateway_error_format.zig").formatHttpRecoveryDiagnostic(alloc, .bad_request, detail);
        defer alloc.free(message);
        try std.testing.expect(std.mem.find(u8, message, case.key) == null);
        try std.testing.expect(std.mem.find(u8, message, "rejected") != null);
    }
    const duplicate = try redact_error_detail(alloc, "{\"error\":{\"message\":\"alpha\\/beta\"},\"alpha/beta\":0,\"alpha\\/beta\":1}", &.{"alpha/beta"});
    defer alloc.free(duplicate);
    try std.testing.expectEqualStrings("Provider error details could not be decoded", duplicate);
    const nested = text_utils.repeat("[", 65) ++ "0" ++ text_utils.repeat("]", 65);
    const bounded = try redact_error_detail(alloc, nested, &.{"alpha"});
    defer alloc.free(bounded);
    try std.testing.expectEqualStrings("Provider error details exceeded the nesting limit", bounded);
}

test "redact_error_detail masks every known token shape, in JSON strings and keys and in plain text" {
    const alloc = std.testing.allocator;
    const github = "ghp_" ++ text_utils.repeat("Fk0", 12);
    const json_detail = try redact_error_detail(
        alloc,
        "{\"error\":{\"message\":\"rejected \\u0076ck_fxsentinel0d7shapes00000001 and " ++ github ++ "\",\"sk-fxsentinel0d7shape0002\":1}}",
        &.{"credential-not-quoted"},
    );
    defer alloc.free(json_detail);
    for ([_][]const u8{ "ck_fxsentinel0d7shapes00000001", github, "sk-fxsentinel0d7shape0002" }) |token| {
        try std.testing.expect(std.mem.find(u8, json_detail, token) == null);
    }
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_detail, .{});
    defer parsed.deinit();
    const error_object = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("rejected [redacted] and [redacted]", error_object.get("message").?.string);
    try std.testing.expect(error_object.get("[redacted]") != null);

    const plain = try redact_error_detail(alloc, "rejected AIzaSyD-fake0fake1fake2fake3fake4fake56 here", &.{"credential-not-quoted"});
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("rejected [redacted] here", plain);
}

test "redact_error_detail masks the value of a secret-named JSON field" {
    const alloc = std.testing.allocator;
    const raw = "{\"error\":{\"type\":\"upstream_auth\",\"password\":\"opaque-pass-value-7Qm2\",\"max_tokens\":4096}}";
    const detail = try redact_error_detail(alloc, raw, &.{"fixture-secret-key"});
    defer alloc.free(detail);
    try std.testing.expect(std.mem.find(u8, detail, "opaque-pass-value-7Qm2") == null);
    try std.testing.expect(std.mem.find(u8, detail, "upstream_auth") != null);
    try std.testing.expect(std.mem.find(u8, detail, "4096") != null);
}

test "redact_error_detail masks a key that a cut marker ends, in JSON strings and in plain text" {
    const alloc = std.testing.allocator;
    const json_detail = try redact_error_detail(alloc, "{\"error\":{\"message\":\"rejected ghp_SplitValue123456... and sk-proj-abc\\u2026\"}}", &.{"credential-not-quoted"});
    defer alloc.free(json_detail);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_detail, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("rejected [redacted]... and [redacted]\u{2026}", parsed.value.object.get("error").?.object.get("message").?.string);

    const plain = try redact_error_detail(alloc, "rejected ghp_SplitValue123456... here", &.{"credential-not-quoted"});
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("rejected [redacted]... here", plain);

    // A URL whose host holds a key in a later label hides whole.
    const host = try redact_error_detail(alloc, "{\"error\":{\"message\":\"no route to https://api.sk-proj-abc.../v1 or https://AKIAIOSFODNN7EXAMPLE.example.com/v1\"}}", &.{"credential-not-quoted"});
    defer alloc.free(host);
    try std.testing.expect(std.mem.find(u8, host, "sk-proj") == null);
    try std.testing.expect(std.mem.find(u8, host, "IOSFODNN7") == null);
    try std.testing.expect(std.mem.find(u8, host, "no route to [redacted URL] or [redacted URL]") != null);
}

test "redact_error_detail holds a bounded amount of memory for many strings and large held secrets" {
    // A small error body of many short strings, with
    // several large headers, must not make fx hold a copy of every secret
    // for each string.
    const string_count = 2000;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    try body.append(std.testing.allocator, '[');
    for (0..string_count) |index| {
        if (index != 0) try body.append(std.testing.allocator, ',');
        try body.appendSlice(std.testing.allocator, "\"x\"");
    }
    try body.append(std.testing.allocator, ']');
    var secrets: [4][]const u8 = undefined;
    var storage: [secrets.len][max_masked_secret_bytes]u8 = undefined;
    for (&storage, &secrets, 0..) |*bytes, *secret, index| {
        @memset(bytes, @intCast('a' + index));
        secret.* = bytes;
    }
    const without = try redactPeakBytes(body.items, &.{});
    const with = try redactPeakBytes(body.items, &secrets);
    // The secrets may add their escaped forms and a little more, once.
    errdefer std.debug.print("peak live bytes: {d} without secrets, {d} with them\n", .{ without, with });
    try std.testing.expect(with <= without + 4 * secrets.len * max_masked_secret_bytes);
}

/// The most bytes `redact_error_detail` held at once for `raw` and `secrets`.
fn redactPeakBytes(raw: []const u8, secrets: []const []const u8) !usize {
    var live: testing_allocator.LiveBytes = .{ .child = std.testing.allocator };
    const detail = try redact_error_detail(live.allocator(), raw, secrets);
    defer live.allocator().free(detail);
    try std.testing.expectEqualStrings(raw, detail);
    return live.peak;
}

test "redact_error_detail wipes its JSON-quoted credential copy before it is freed" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const detail = try redact_error_detail(scan.allocator(), "{\"error\":{\"message\":\"bad key\"}}", &.{"SECRET_MARK"});
    scan.allocator().free(detail);
    try scan.expectWiped();
}

test "redactOwnedErrorBody wipes the body it replaces, echoed credential included" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const alloc = scan.allocator();
    const plain = try redactOwnedErrorBody(alloc, try alloc.dupe(u8, "refused SECRET_MARK"), "SECRET_MARK");
    alloc.free(plain);
    const escaped = try redactOwnedErrorBody(alloc, try alloc.dupe(u8, "{\"error\":{\"message\":\"refused \\u0053ECRET_MARK\"}}"), "SECRET_MARK");
    alloc.free(escaped);
    const filler: [3000]u8 = @splat('x');
    const long_text = try std.testing.allocator.print("{{\"error\":{{\"message\":\"refused SECRET_MARK {s}\"}}}}", .{filler[0..]});
    defer std.testing.allocator.free(long_text);
    const long = try redactOwnedErrorBody(alloc, try alloc.dupe(u8, long_text), "SECRET_MARK");
    alloc.free(long);
    try scan.expectWiped();
}

test "redact_error_detail wipes an echoed credential it builds and frees" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const filler: [3000]u8 = @splat('x');
    const long_text = try std.testing.allocator.print("{{\"error\":{{\"message\":\"rejected SECRET_MARK {s}\"}}}}", .{filler[0..]});
    defer std.testing.allocator.free(long_text);
    const long = try redact_error_detail(scan.allocator(), long_text, &.{"SECRET_MARK"});
    scan.allocator().free(long);
    const escaped = try redact_error_detail(scan.allocator(), "{\"error\":{\"message\":\"rejected \\u0053ECRET_MARK\"}}", &.{"SECRET_MARK"});
    const escaped_has_secret = std.mem.find(u8, escaped, "SECRET_MARK") != null;
    scan.allocator().free(escaped);
    try std.testing.expect(!escaped_has_secret);
    try scan.expectWiped();
}

test "chat completions error masking releases partial allocations" {
    const Probe = struct {
        fn run(alloc: Allocator) !void {
            const detail = try redact_error_detail(alloc, "{\"error\":{\"message\":\"alpha\\/beta\"}}", &.{"alpha/beta"});
            defer alloc.free(detail);
            const invalid = try redact_error_detail(alloc, "{\"x\":0,\"x\":1}", &.{"alpha/beta"});
            defer alloc.free(invalid);
            const plain = try redact_error_detail(alloc, "rejected alpha/beta", &.{ "alpha/beta", "beta" });
            defer alloc.free(plain);
            var text = "rejected alpha/beta".*;
            try maskHeldSecrets(alloc, &text, &.{ "alpha", "alpha/beta" });
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Probe.run, .{});
}

test "redact_error_detail decodes printable ASCII unicode escapes in non-JSON and double-escaped JSON" {
    const alloc = std.testing.allocator;
    const plain = try redact_error_detail(alloc, "rejected v\\u0063k_SecretLeak01234567 and \\u0076cr_RefreshLeak012345", &.{});
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("rejected [redacted] and [redacted]", plain);

    const double_escaped = try redact_error_detail(alloc, "{\"error\":\"rejected \\\\u0076ck_DoubleEsc01234567\"}", &.{});
    defer alloc.free(double_escaped);
    try std.testing.expectEqualStrings("{\"error\":\"rejected [redacted]\"}", double_escaped);

    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const held_escaped = try redact_error_detail(scan.allocator(), "rejected \\u0053ECRET_MARK \\u001b \\u00e9", &.{"SECRET_MARK"});
    const matches = std.mem.eql(u8, held_escaped, "rejected **************** \\u001b \\u00e9");
    scan.allocator().free(held_escaped);
    try std.testing.expect(matches);
    try scan.expectWiped();

    // Escaped quotes/spaces inside password fields must not end masking early.
    const quoted_cases = [_][]const u8{
        "password: 'secret\\u0027suffix'",
        "password: \"secret\\u0022suffix\"",
        "password: `secret\\u0060suffix`",
        "password: secret\\u0020suffix",
        "{\"error\":\"password: 'secret\\\\u0027suffix'\"}",
    };
    for (quoted_cases) |case| {
        const masked = try redact_error_detail(alloc, case, &.{});
        defer alloc.free(masked);
        try std.testing.expect(std.mem.find(u8, masked, "secret") == null);
        try std.testing.expect(std.mem.find(u8, masked, "suffix") == null);
    }

    // Held token containing an escaped quote still hides the trailing password suffix.
    const partial_held = try redact_error_detail(alloc, "password: 'alpha\\u0027suffix'", &.{"alpha'"});
    defer alloc.free(partial_held);
    try std.testing.expect(std.mem.find(u8, partial_held, "alpha") == null);
    try std.testing.expect(std.mem.find(u8, partial_held, "suffix") == null);

    // Held token matching a known prefix stays masked whole across \u00XX tail escapes.
    const split_held = try redact_error_detail(alloc, "rejected vcr_0123456789\\u0041\\u0042\\u0043\\u0044", &.{"vcr_0123456789ABCD"});
    defer alloc.free(split_held);
    try std.testing.expect(std.mem.find(u8, split_held, "0123456789") == null);
    try std.testing.expect(std.mem.find(u8, split_held, "ABCD") == null);

    // Mid-line quoted password fields following a prefixed token are masked in both text and JSON bodies.
    const midline_cases = [_][]const u8{
        "err vcr_CANARY1234567890abcdef password: 'secret'",
        "err vcr_CANARY1234567890abcdef password: 'secret\\u0027suffix'",
        "{\"error\":{\"message\":\"failed with vcr_CANARY1234567890abcdef and password: 'secret'\"}}",
        "{\"error\":{\"message\":\"failed with vcr_CANARY1234567890abcdef and password: 'secret\\\\u0027suffix'\"}}",
    };
    for (midline_cases) |case| {
        const masked = try redact_error_detail(alloc, case, &.{});
        defer alloc.free(masked);
        try std.testing.expect(std.mem.find(u8, masked, "vcr_CANARY") == null);
        try std.testing.expect(std.mem.find(u8, masked, "secret") == null);
        try std.testing.expect(std.mem.find(u8, masked, "suffix") == null);
    }
}

test "redact_error_detail pre-masks single-escaped JSON unicode quotes before decoding" {
    const alloc = std.testing.allocator;

    const single_quoted = try redact_error_detail(alloc, "{\"error\":{\"message\":\"password: 'secret\\u0027suffix'\"}}", &.{});
    defer alloc.free(single_quoted);
    try std.testing.expect(std.mem.find(u8, single_quoted, "secret") == null);
    try std.testing.expect(std.mem.find(u8, single_quoted, "suffix") == null);
    try std.testing.expectEqualStrings("{\"error\":{\"message\":\"password: '[redacted]'\"}}", single_quoted);

    const double_quoted = try redact_error_detail(alloc, "{\"error\":{\"message\":\"password: \\\"a\\u0022b\\\"\"}}", &.{});
    defer alloc.free(double_quoted);
    try std.testing.expectEqualStrings("{\"error\":{\"message\":\"password: \\\"[redacted]\\\"\"}}", double_quoted);

    const spaced = try redact_error_detail(alloc, "{\"error\":{\"message\":\"password: 'a\\u0020b'\"}}", &.{});
    defer alloc.free(spaced);
    try std.testing.expectEqualStrings("{\"error\":{\"message\":\"password: '[redacted]'\"}}", spaced);

    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const held_json = try redact_error_detail(scan.allocator(), "{\"error\":{\"message\":\"rejected \\u0053ECRET_MARK\"}}", &.{"SECRET_MARK"});
    const held_leaked = std.mem.find(u8, held_json, "SECRET_MARK") != null;
    scan.allocator().free(held_json);
    try std.testing.expect(!held_leaked);
    try scan.expectWiped();

    const combined = try redact_error_detail(
        alloc,
        "{\"error\":{\"message\":\"password: 'secret\\u0027suffix' and \\\\u0053ECRET_MARK\"}}",
        &.{"SECRET_MARK"},
    );
    defer alloc.free(combined);
    try std.testing.expect(std.mem.find(u8, combined, "secret") == null);
    try std.testing.expect(std.mem.find(u8, combined, "suffix") == null);
    try std.testing.expect(std.mem.find(u8, combined, "SECRET_MARK") == null);

    const double_escaped = try redact_error_detail(alloc, "{\"error\":\"rejected \\\\u0076ck_DoubleEsc01234567\"}", &.{});
    defer alloc.free(double_escaped);
    try std.testing.expectEqualStrings("{\"error\":\"rejected [redacted]\"}", double_escaped);

    const secret_field = try redact_error_detail(alloc, "{\"password\":\"secret\"}", &.{});
    defer alloc.free(secret_field);
    try std.testing.expectEqualStrings("{\"password\":\"[redacted]\"}", secret_field);

    const escaped_key = try redact_error_detail(alloc, "{\"pa\\u0073sword\":\"secret\"}", &.{});
    defer alloc.free(escaped_key);
    try std.testing.expectEqualStrings("{\"password\":\"[redacted]\"}", escaped_key);
}

test "redactOwnedErrorBodyKeys masks every supplied key and wipes the owned body" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "old-opaque-key" };
    const alloc = scan.allocator();
    const body = try alloc.dupe(u8, "{\"error\":\"rejected old-opaque-key and new-opaque-key\"}");
    const masked = try redactOwnedErrorBodyKeys(alloc, body, &.{ "old-opaque-key", "new-opaque-key" });
    const leaked = std.mem.find(u8, masked, "old-opaque-key") != null or std.mem.find(u8, masked, "new-opaque-key") != null;
    alloc.free(masked);
    try std.testing.expect(!leaked);
    try scan.expectWiped();
}

test "redact_error_detail masks the active host-managed token slot and stops after clear" {
    const alloc = std.testing.allocator;
    defer secret_wipe.clearActiveHostManagedToken();

    const token = "opaque-host-managed-token-987654";
    secret_wipe.setActiveHostManagedToken(token);
    var scan: testing_allocator.ReleaseScan = .{ .needle = token };
    const masked = try redact_error_detail(scan.allocator(), "refused opaque-host-managed-token-987654", &.{});
    const leaked = std.mem.find(u8, masked, token) != null;
    scan.allocator().free(masked);
    try std.testing.expect(!leaked);
    try scan.expectWiped();

    secret_wipe.clearActiveHostManagedToken();
    try std.testing.expectEqual(@as(?[]u8, null), try secret_wipe.copyActiveHostManagedToken(alloc));
    const after_clear = try redact_error_detail(alloc, "refused opaque-host-managed-token-987654", &.{});
    defer alloc.free(after_clear);
    try std.testing.expectEqualStrings("refused opaque-host-managed-token-987654", after_clear);
}

test "redact_error_detail masks unicode-escaped held secrets without leaking bytes or asterisks" {
    const alloc = std.testing.allocator;
    const held = "qZ9kLmNp2xRv4wYt";
    const json_only = try redact_error_detail(
        alloc,
        "{\"error\":\"rejected qZ9\\u006bLmNp\\u0032xRv4wYt\"}",
        &.{held},
    );
    defer alloc.free(json_only);
    try std.testing.expectEqualStrings("{\"error\":\"rejected ****************\"}", json_only);

    const json_with_contextual = try redact_error_detail(
        alloc,
        "{\"error\":\"rejected qZ9\\u006bLmNp\\u0032xRv4wYt password: 'tail\\u0027leak'\"}",
        &.{held},
    );
    defer alloc.free(json_with_contextual);
    try std.testing.expectEqualStrings("{\"error\":\"rejected **************** password: '[redacted]'\"}", json_with_contextual);

    const star_secret = "ab*cd1234567890*";
    const star_json = try redact_error_detail(
        alloc,
        "{\"error\":\"rejected ab\\u002acd1234567890\\u002a and ab*cd1234567890\\u002a\"}",
        &.{star_secret},
    );
    defer alloc.free(star_json);
    try std.testing.expectEqualStrings("{\"error\":\"rejected **************** and ****************\"}", star_json);

    const star_plain = try redact_error_detail(alloc, "rejected ab\\u002acd", &.{"ab*cd"});
    defer alloc.free(star_plain);
    try std.testing.expectEqualStrings("rejected **********", star_plain);
}

test "mergeMaskedDiff matches markers before literal brackets and fails closed on tails" {
    // Secret starting with `[` matching the exact length of `[redacted]`.
    {
        const src = "password: [r_secret]";
        const masked = "password: [redacted]";
        var marks: [src.len]RedactMark = @splat(.none);
        try std.testing.expect(mergeMaskedDiff(src, masked, null, null, &marks));
        for (marks[0..10]) |m| try std.testing.expectEqual(RedactMark.none, m);
        for (marks[10..]) |m| try std.testing.expectEqual(RedactMark.redacted, m);
    }
    // Secret starting with `[` followed by trailing unmasked text.
    {
        const src = "password: '[secret]' ok";
        const masked = "password: '[redacted]' ok";
        var marks: [src.len]RedactMark = @splat(.none);
        try std.testing.expect(mergeMaskedDiff(src, masked, null, null, &marks));
        for (marks[0..11]) |m| try std.testing.expectEqual(RedactMark.none, m);
        for (marks[11..19]) |m| try std.testing.expectEqual(RedactMark.redacted, m);
        for (marks[19..]) |m| try std.testing.expectEqual(RedactMark.none, m);
    }
    // Same-length unrecognized diff fails closed instead of comparing byte-by-byte.
    {
        const src = "abc[123]";
        const masked = "abcX1Y3]";
        var marks: [src.len]RedactMark = @splat(.none);
        try std.testing.expect(mergeMaskedDiff(src, masked, null, null, &marks));
        for (marks[0..3]) |m| try std.testing.expectEqual(RedactMark.none, m);
        for (marks[3..]) |m| try std.testing.expectEqual(RedactMark.redacted, m);
    }
    // Truncated masked output leaves a trailing source span that fails closed.
    {
        const src = "abc_secret";
        const masked = "abc_";
        var marks: [src.len]RedactMark = @splat(.none);
        try std.testing.expect(mergeMaskedDiff(src, masked, null, null, &marks));
        for (marks[0..4]) |m| try std.testing.expectEqual(RedactMark.none, m);
        for (marks[4..]) |m| try std.testing.expectEqual(RedactMark.redacted, m);
    }
}

test "redact_error_detail and maskHeldSecrets fail closed when a host-managed token is unredacted" {
    const alloc = std.testing.allocator;
    defer secret_wipe.clearActiveHostManagedToken();

    const oversized: [secret_wipe.max_active_host_managed_token_bytes + 1]u8 = @splat('k');
    secret_wipe.setActiveHostManagedToken(&oversized);
    try std.testing.expect(secret_wipe.hasUnredactedHostManagedTokens());

    const detail = try redact_error_detail(alloc, "{\"error\":\"possible leak\"}", &.{});
    defer alloc.free(detail);
    try std.testing.expectEqualStrings(text_utils.redaction_marker, detail);

    const cut = try maskedForCut(alloc, "possible leak", &.{});
    defer secret_wipe.zeroAndFree(alloc, cut);
    try std.testing.expectEqualStrings(text_utils.redaction_marker, cut);

    var buf = "secret".*;
    try maskHeldSecrets(alloc, &buf, &.{});
    try std.testing.expectEqualStrings("******", &buf);

    secret_wipe.clearActiveHostManagedToken();
    try std.testing.expect(!secret_wipe.hasUnredactedHostManagedTokens());
}

test "maskHeldSecrets masks active host-managed tokens when explicit secrets are empty" {
    const token = "opaque-host-managed-sse-token-42";
    defer secret_wipe.clearActiveHostManagedToken();
    secret_wipe.setActiveHostManagedToken(token);

    var scan: testing_allocator.ReleaseScan = .{ .needle = token };
    const alloc = scan.allocator();
    const cut = try maskedForCut(alloc, "refused opaque-host-managed-sse-token-42 tail", &.{});
    const matches = std.mem.eql(u8, cut, "refused ******************************** tail");
    secret_wipe.zeroAndFree(alloc, cut);
    try std.testing.expect(matches);
    try scan.expectWiped();
}

fn validate_arguments(alloc: Allocator, text: []const u8) Error!void {
    try check_json_depth(text);
    if (try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, text) != .valid) return error.InvalidToolArguments;
}

fn validate_history(alloc: Allocator, messages: []const types.ChatMessage) Error!void {
    var pending: collections.StringArrayMap([]const u8) = .empty;
    defer pending.deinit(alloc);
    for (messages) |message| {
        if (message.role == .tool) {
            const id = message.tool_call_id orelse return error.InvalidToolCallId;
            const name = pending.get(id) orelse return error.InvalidToolHistory;
            if (message.tool_name) |tool_name| if (!std.mem.eql(u8, tool_name, name)) return error.InvalidToolHistory;
            _ = pending.remove(id);
            continue;
        }
        if (pending.count() != 0) return error.InvalidToolHistory;
        if (message.tool_calls.len > max_selected_tools) return error.TooManyTools;
        for (message.tool_calls) |call| {
            if (call.provenance != .fx_local or call.provider_result != null) return error.UnsupportedToolProvenance;
            if (call.id.len == 0 or call.final_identity != .valid) return error.InvalidToolCallId;
            try function_tools.validate_name(call.name);
            if (call.arguments_json.len > max_history_arguments_bytes) return error.ArgumentsTooLarge;
            try validate_arguments(alloc, call.arguments_json);
            const entry = try pending.getOrPut(alloc, call.id);
            if (entry.found_existing) return error.InvalidToolHistory;
            entry.value_ptr.* = call.name;
        }
    }
    if (pending.count() != 0) return error.InvalidToolHistory;
}

const reasoning_fields = [_][]const u8{ "reasoning", "reasoning_content" };
const association_field = "_tool_call_ids";

// The private association list never reaches the wire. Signed/encrypted metadata
// is indivisible: filtering an associated call must drop the entire sequence.
fn parse_replay(alloc: Allocator, raw: []const u8) Error!std.json.Parsed(std.json.Value) {
    if (raw.len > types.ProviderReplay.max_bytes) return error.ReplayTooLarge;
    try check_json_depth(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProviderState,
    };
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidProviderState;
    const fields = parsed.value.object;
    var metadata_seen = false;
    var iterator = fields.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (function_tools.contains_name(&reasoning_fields, key)) {
            if (value != .string and value != .null) return error.InvalidProviderState;
            metadata_seen = true;
        } else if (std.mem.eql(u8, key, "reasoning_details")) {
            if (value != .null) {
                if (value != .array) return error.InvalidProviderState;
                for (value.array.items) |item| if (item != .object) return error.InvalidProviderState;
            }
            metadata_seen = true;
        } else if (std.mem.eql(u8, key, association_field)) {
            if (value != .array or value.array.items.len > max_selected_tools) return error.InvalidProviderState;
            for (value.array.items, 0..) |id, index| {
                if (id != .string or id.string.len == 0 or id.string.len > 256) return error.InvalidProviderState;
                for (value.array.items[0..index]) |prior| if (std.mem.eql(u8, id.string, prior.string)) return error.InvalidProviderState;
            }
        } else return error.InvalidProviderState;
    }
    if (!metadata_seen or !fields.contains(association_field)) return error.InvalidProviderState;
    return parsed;
}

fn replay_calls_match(fields: std.json.ObjectMap, calls: []const types.ToolCall) bool {
    const ids = fields.get(association_field).?.array.items;
    if (ids.len != calls.len) return false;
    for (ids, calls) |id, call| if (!std.mem.eql(u8, id.string, call.id)) return false;
    return true;
}

/// Borrows the whole validated sequence or drops it; never edits opaque blocks.
pub fn project_replay(alloc: Allocator, replay: ?types.ProviderReplay, calls: []const types.ToolCall, _: bool, reasoning: bool) Error!?types.ProviderReplay {
    const value = replay orelse return null;
    if (!reasoning) return null;
    var parsed = try parse_replay(alloc, value.parts_json);
    defer parsed.deinit();
    return if (replay_calls_match(parsed.value.object, calls)) value else null;
}

fn write_replay(writer: *std.Io.Writer, alloc: Allocator, message: types.ChatMessage) (Error || std.Io.Writer.Error)!void {
    const replay = message.provider_replay orelse return;
    var parsed = try parse_replay(alloc, replay.parts_json);
    defer parsed.deinit();
    if (!replay_calls_match(parsed.value.object, message.tool_calls)) return error.InvalidProviderState;
    var fields = parsed.value.object.iterator();
    while (fields.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, association_field)) continue;
        try writer.writeByte(',');
        try text_utils.writeJsonCompact(entry.key_ptr.*, writer);
        try writer.writeByte(':');
        try text_utils.writeJsonCompact(entry.value_ptr.*, writer);
    }
}

/// Pure Chat Completions serialization. Caller owns the returned bytes. Model
/// IDs are opaque: no catalog lookup, prefix inference, or provider defaults.
/// max_output_tokens maps to max_tokens unless `options.output_limit_field`
/// names max_completion_tokens.
/// Deadline enforcement and prepared-body reuse belong to the transport owner.
pub fn build_request(alloc: Allocator, input: stream_provider.RequestData, options: Options) Error![]u8 {
    try validate_request(input, options.effort_fields != null);
    var projected: ?[]types.ChatMessage = null;
    if (options.provider) |provider| {
        projected = try types.projectProviderReplay(alloc, input.messages, .{ .provider = provider.*, .model = input.model });
    } else {
        for (input.messages) |message| if (message.provider_replay != null) return error.UnsupportedReplay;
    }
    defer if (projected) |messages| alloc.free(messages);
    var request = input;
    request.messages = projected orelse input.messages;
    try validate_history(alloc, request.messages);
    var functions = try function_tools.select_functions(alloc, request.tools, request.tool_choice, request.vision_mode);
    defer functions.deinit(alloc);
    var projection = tool_call_ids.Projection.init(alloc, request.messages) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidToolCallId,
    };
    defer projection.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    write_request(&out.writer, alloc, request, options, functions.items, &projection) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        error.InvalidProviderState, error.ReplayTooLarge, error.JsonTooDeep, error.ImageUnavailable, error.InvalidProviderPrompt => |failure| return failure,
        else => return error.InvalidToolSchema,
    };
    return out.toOwnedSlice();
}

/// Writes one OpenAI-style image_url part. `base64_data` is already encoded.
fn write_image_url_part_encoded(writer: *std.Io.Writer, media_type: []const u8, base64_data: []const u8) !void {
    try writer.writeAll("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
    try writer.writeAll(media_type);
    try writer.writeAll(";base64,");
    try writer.writeAll(base64_data);
    try writer.writeAll("\"}}");
}

/// Writes one OpenAI-style image_url part from raw bytes, encoding in chunks.
fn write_image_url_part_raw(writer: *std.Io.Writer, media_type: []const u8, bytes: []const u8) !void {
    try writer.writeAll("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
    try writer.writeAll(media_type);
    try writer.writeAll(";base64,");
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = @min(offset + 3 * 1024, bytes.len);
        try std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encodeWriter(writer, bytes[offset..end]);
        offset = end;
    }
    try writer.writeAll("\"}}");
}

/// User messages carry image attachments as content parts instead of a plain
/// string so vision-capable chat-completions models receive the pixels.
/// `verified` are snapshots already read and checked, sent after them.
fn write_user_content_parts(
    writer: *std.Io.Writer,
    alloc: Allocator,
    message: types.ChatMessage,
    verified: []const image_attachments.VerifiedSnapshot,
) !void {
    try writer.writeByte('[');
    var wrote_part = false;
    if (message.content) |content| {
        if (content.len > 0) {
            try writer.writeAll("{\"type\":\"text\",\"text\":");
            try text_utils.writeJsonCompact(content, writer);
            try writer.writeByte('}');
            wrote_part = true;
        }
    }
    for (message.images) |image| {
        if (wrote_part) try writer.writeByte(',');
        var snapshot = image_attachments.loadVerifiedSnapshot(alloc, image, .{}) catch return error.ImageUnavailable;
        defer snapshot.deinit(alloc);
        try write_image_url_part_raw(writer, snapshot.media_type, snapshot.bytes);
        wrote_part = true;
    }
    for (verified) |snapshot| {
        if (wrote_part) try writer.writeByte(',');
        try write_image_url_part_raw(writer, snapshot.media_type, snapshot.bytes);
        wrote_part = true;
    }
    try writer.writeByte(']');
}

/// Emits retained tool-result images as one user message after a contiguous
/// run of tool messages; chat-completions tool messages cannot carry image
/// parts, and strict providers require tool messages to stay adjacent to the
/// assistant tool-call message they answer.
fn write_tool_image_follow_up(writer: *std.Io.Writer, alloc: Allocator, tool_names: []const []const u8, images: []const types.ToolImage) !void {
    const label = if (tool_names.len == 1)
        try alloc.print("The tool \"{s}\" returned {d} image(s).", .{ tool_names[0], images.len })
    else
        try alloc.print("Tool results returned {d} image(s).", .{images.len});
    defer alloc.free(label);
    try writer.writeAll("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":");
    try text_utils.writeJsonCompact(label, writer);
    try writer.writeByte('}');
    for (images) |image| {
        try writer.writeByte(',');
        try write_image_url_part_encoded(writer, image.mime_type, image.data);
    }
    try writer.writeAll("]}");
}

fn flush_tool_image_follow_up(
    writer: *std.Io.Writer,
    alloc: Allocator,
    count: *usize,
    pending_names: *std.ArrayList([]const u8),
    pending_images: *std.ArrayList(types.ToolImage),
) !void {
    if (pending_images.items.len == 0) return;
    if (count.* != 0) try writer.writeByte(',');
    count.* += 1;
    try write_tool_image_follow_up(writer, alloc, pending_names.items, pending_images.items);
    pending_names.clearRetainingCapacity();
    pending_images.clearRetainingCapacity();
}

fn write_request(writer: *std.Io.Writer, alloc: Allocator, request: stream_provider.RequestData, options: Options, functions: []const function_tools.Function, projection: *const tool_call_ids.Projection) !void {
    try writer.writeAll("{\"model\":");
    try text_utils.writeJsonCompact(request.model, writer);
    try writer.writeAll(",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[");
    var count: usize = 0;
    // Images from tool results buffer across each contiguous tool-message run
    // and flush as one user message when the run ends, so tool messages stay
    // adjacent to the assistant tool-call message they answer.
    var pending_names: std.ArrayList([]const u8) = .empty;
    defer pending_names.deinit(alloc);
    var pending_images: std.ArrayList(types.ToolImage) = .empty;
    defer pending_images.deinit(alloc);
    const verified = request.verified_images orelse &.{};
    const verified_at = if (verified.len != 0) function_tools.last_user_index(request.messages) else null;
    const lanes = [_][]const types.ChatMessage{ request.instructions, request.messages };
    for (lanes, 0..) |lane, lane_index| {
        for (lane, 0..) |message, message_index| {
            const carries_verified = lane_index == 1 and verified_at == message_index;
            // Source validation rejects empty assistants; only stripped replay can leave one here.
            if (message.role == .assistant and message.content == null and message.tool_calls.len == 0 and message.provider_replay == null) continue;
            if (message.role != .tool) try flush_tool_image_follow_up(writer, alloc, &count, &pending_names, &pending_images);
            if (count != 0) try writer.writeByte(',');
            count += 1;
            try writer.writeAll("{\"role\":");
            try text_utils.writeJsonCompact(@tagName(message.role), writer);
            try writer.writeAll(",\"content\":");
            if (message.role == .user and (message.images.len != 0 or carries_verified)) {
                try write_user_content_parts(writer, alloc, message, if (carries_verified) verified else &.{});
            } else {
                try text_utils.writeJsonCompact(message.content, writer);
            }
            try write_replay(writer, alloc, message);
            if (message.role == .tool) {
                try writer.writeAll(",\"tool_call_id\":");
                try text_utils.writeJsonCompact(projection.resolve(message.tool_call_id.?), writer);
            }
            if (message.tool_calls.len != 0) {
                try writer.writeAll(",\"tool_calls\":[");
                for (message.tool_calls, 0..) |call, index| {
                    if (index != 0) try writer.writeByte(',');
                    try writer.writeAll("{\"id\":");
                    try text_utils.writeJsonCompact(projection.resolve(call.id), writer);
                    try writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
                    try text_utils.writeJsonCompact(call.name, writer);
                    try writer.writeAll(",\"arguments\":");
                    try text_utils.writeJsonCompact(call.arguments_json, writer);
                    try writer.writeAll("}}");
                }
                try writer.writeByte(']');
            }
            try writer.writeByte('}');
            if (message.role == .tool) {
                const tool_images = if (message.tool_result_memory) |memory| memory.tool_images else &.{};
                if (tool_images.len != 0 and !function_tools.toolResultDenied(message)) {
                    try pending_names.append(alloc, message.tool_name orelse "unknown");
                    try pending_images.appendSlice(alloc, tool_images);
                }
            }
        }
        // Lane boundary: flush before the next lane starts.
        try flush_tool_image_follow_up(writer, alloc, &count, &pending_names, &pending_images);
    }
    try writer.writeByte(']');
    if (functions.len != 0) {
        try writer.writeAll(",\"tools\":[");
        for (functions, 0..) |function, index| {
            if (index != 0) try writer.writeByte(',');
            try writer.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
            try text_utils.writeJsonCompact(function.name, writer);
            try writer.writeAll(",\"description\":");
            try model_tool_schema.writeCappedDescriptionJsonString(alloc, writer, function.description);
            try writer.writeAll(",\"parameters\":");
            switch (function.schema) {
                .builtin => |schema| try model_tool_schema.writeObjectSchema(alloc, writer, schema),
                .dynamic => |schema| try text_utils.writeJsonCompact(schema, writer),
            }
            try writer.writeAll("}}");
        }
        try writer.writeByte(']');
    }
    if (functions.len != 0) {
        if (options.tool_choice_mode == .send) {
            const choice: types.ToolChoice = if (request.vision_mode == .required) .required else request.tool_choice;
            try writer.writeAll(",\"tool_choice\":");
            try text_utils.writeJsonCompact(@tagName(choice), writer);
        }
        if (request.provider_options.parallel_tool_calls) |parallel| {
            try writer.writeAll(",\"parallel_tool_calls\":");
            try text_utils.writeJsonCompact(parallel, writer);
        }
    }
    if (request.max_output_tokens) |limit| try writer.print(",\"{s}\":{d}", .{ @tagName(options.output_limit_field), limit });
    if (request.response_format) |format| {
        try writer.writeAll(",\"response_format\":{\"type\":\"json_schema\",\"json_schema\":{\"name\":");
        try text_utils.writeJsonCompact(format.name, writer);
        if (format.description.len != 0) {
            try writer.writeAll(",\"description\":");
            try text_utils.writeJsonCompact(format.description, writer);
        }
        try writer.writeAll(",\"schema\":");
        try text_utils.writeJsonCompact(format.schema, writer);
        try writer.writeAll("}}");
    }
    // Last, so every field above is fx's own: the settings cannot name one.
    const effort_fields = if (request.provider_options.reasoning != null) options.effort_fields orelse request_fragment.Fragment{} else request_fragment.Fragment{};
    try request_fragment.write(writer, options.request_fields, effort_fields);
    try writer.writeByte('}');
}

pub const Limits = struct {
    event_bytes: usize = 1024 * 1024,
    total_wire_bytes: usize = 32 * 1024 * 1024,
    events: usize = 100_000,
    tool_calls: usize = 128,
    identity_bytes: usize = 256,
    arguments_bytes: usize = 1024 * 1024,
    content_bytes: usize = 8 * 1024 * 1024,
    reasoning_bytes: usize = types.ProviderReplay.max_bytes,
};

const ReasoningPart = struct {
    presence: enum { absent, null_value, value } = .absent,
    bytes: std.ArrayList(u8) = .empty,
};

const ToolEvent = union(enum) {
    started: struct {
        index: usize,
        has_valid_args: bool = false,
    },
    input_delta: struct {
        index: usize,
        start: usize,
        len: usize,
    },
    input_progress: struct {
        index: usize,
    },
};

const Deltas = struct {
    content: ?[]const u8 = null,
    /// This chunk holds the reply's first reasoning text or detail.
    reasoning_started: bool = false,
    reasoning: [2]?[]const u8 = @splat(null),
    tool_events: []const ToolEvent = &.{},
};

const Tool = struct {
    id: ?[]u8 = null,
    /// The id emitted on `tool_started` / `tool_input_progress` before `finish`.
    live_id: ?[]u8 = null,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,

    fn deinit(self: *Tool, alloc: Allocator) void {
        if (self.id) |id| alloc.free(id);
        if (self.live_id) |id| alloc.free(id);
        self.name.deinit(alloc);
        self.arguments.deinit(alloc);
    }
};

/// Single-owner, request-local state machine. No I/O, callbacks, tool execution,
/// or hidden cancellation reads. Owns all retained input until deinit, and
/// borrows the request's model. Any accept/finish failure poisons the reducer;
/// deinit remains mandatory. A successful finish transfers independent owned
/// results.
pub const Reducer = struct {
    alloc: Allocator,
    limits: Limits,
    choice: types.ToolChoice,
    requested_model: []const u8,
    call_ids: tool_call_ids.ReplyIds,
    /// Tool names advertised on this request (owned by `call_ids.arena`), used
    /// to avoid emitting a premature `tool_started` for a split or ambiguous
    /// `function.name` prefix before the full name arrives.
    advertised_names: []const []const u8 = &.{},
    tools: std.ArrayList(Tool) = .empty,
    pending_tool_events: std.ArrayList(ToolEvent) = .empty,
    next_live_id: usize = 1,
    content: std.ArrayList(u8) = .empty,
    generation_id: ?[]u8 = null,
    response_model: ?[]u8 = null,
    usage: types.Usage = .{},
    usage_total: ?u64 = null,
    usage_final_fields: packed struct(u3) {
        input: bool = false,
        output: bool = false,
        total: bool = false,
    } = .{},
    reasoning: [2]ReasoningPart = @splat(.{}),
    reasoning_details: ReasoningPart = .{},
    reasoning_bytes: usize = 0,
    /// A reasoning text or detail of this reply arrived. Chat Completions has
    /// no start event, so the first one is the start.
    reasoning_seen: bool = false,
    refusal_seen: bool = false,
    finish_reason: ?types.ProviderFinishReason = null,
    phase: enum { receiving, finished, done, closed } = .receiving,
    event_count: usize = 0,
    json_bytes: usize = 0,

    pub fn init(alloc: Allocator, request: stream_provider.RequestData, limits: Limits) Error!Reducer {
        // The reply answers a request `build_request` already let through, so
        // an effort it carries was declared.
        try validate_request(request, true);
        var call_ids = try tool_call_ids.ReplyIds.init(alloc, .{ .messages = request.messages, .current_turn_messages = request.current_turn_messages });
        errdefer call_ids.deinit();
        const advertised_names = try collect_advertised_names(call_ids.arena.allocator(), request);
        return .{
            .alloc = alloc,
            .limits = limits,
            .choice = request.tool_choice,
            .requested_model = request.model,
            .call_ids = call_ids,
            .advertised_names = advertised_names,
        };
    }

    fn collect_advertised_names(arena: Allocator, request: stream_provider.RequestData) Allocator.Error![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (request.tools.advertised_names) |name| try append_unique_name(arena, &names, name);
        for (request.tools.advertised_functions) |func| try append_unique_name(arena, &names, func.name);
        for (request.tools.additional_functions) |func| try append_unique_name(arena, &names, func.name);
        for (request.tools.selected_dynamic) |func| try append_unique_name(arena, &names, func.name);
        if (request.vision_mode != .unavailable) try append_unique_name(arena, &names, "vision");
        return names.items;
    }

    fn append_unique_name(arena: Allocator, names: *std.ArrayList([]const u8), name: []const u8) Allocator.Error!void {
        if (name.len == 0 or function_tools.contains_name(names.items, name)) return;
        try names.append(arena, try arena.dupe(u8, name));
    }

    pub fn deinit(self: *Reducer) void {
        self.call_ids.deinit();
        for (self.tools.items) |*tool| tool.deinit(self.alloc);
        self.tools.deinit(self.alloc);
        self.pending_tool_events.deinit(self.alloc);
        self.content.deinit(self.alloc);
        for (&self.reasoning) |*part| part.bytes.deinit(self.alloc);
        self.reasoning_details.bytes.deinit(self.alloc);
        if (self.generation_id) |id| self.alloc.free(id);
        if (self.response_model) |model| self.alloc.free(model);
        self.* = undefined;
    }

    /// Accepts one already-framed data event. Presentation slices borrow reducer
    /// storage, not parsed JSON, until the next mutation or deinit. JSON-only
    /// callers must also bound framing wire; consume_stream includes comments.
    pub fn accept(self: *Reducer, data: []const u8, cancelled: bool) Error!Deltas {
        self.pending_tool_events.clearRetainingCapacity();
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        if (self.phase == .closed or self.phase == .done) return error.StreamClosed;
        if (data.len > self.limits.event_bytes) return error.EventTooLarge;
        if (data.len > self.limits.total_wire_bytes - self.json_bytes) return error.StreamTooLarge;
        self.json_bytes += data.len;
        if (self.event_count == self.limits.events) return error.TooManyEvents;
        self.event_count += 1;
        if (std.mem.eql(u8, data, "[DONE]")) {
            if (self.phase != .finished) return error.IncompleteStream;
            self.phase = .done;
            return .{};
        }
        try check_json_depth(data);
        // The parse decodes every string, escapes too, before the chunk says
        // it is an error that can quote the key, so its blocks go back wiped.
        var wiping: secret_wipe.Wiping = .init(self.alloc);
        var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), data, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Valid JSON that fx refuses ends the turn. Text that is not JSON
            // at all was damaged on the way, so the request is resent.
            error.DuplicateField => return error.InvalidChunk,
            else => return error.MalformedChatCompletionsChunk,
        };
        defer parsed.deinit();
        const root = try object(parsed.value);
        if (non_null(root, "error") != null) return error.ProviderError;
        try self.accept_identity(&self.generation_id, non_null(root, "id"), self.limits.identity_bytes);
        // An empty model carries no identity, like an omitted or null model.
        if (non_null(root, "model")) |model| {
            if ((try string(model)).len != 0) try self.accept_identity(&self.response_model, model, configured_provider.max_model_bytes);
        }
        const choices_value = root.get("choices") orelse return error.InvalidChunk;
        if (choices_value != .array) return error.InvalidChunk;
        const choices = choices_value.array.items;
        if (choices.len > 1) return error.InvalidChunk;
        if (choices.len == 0) {
            if (self.phase != .finished) return error.InvalidChunk;
            try self.accept_usage(non_null(root, "usage") orelse return error.InvalidChunk, true);
            return .{};
        }
        const choice = try object(choices[0]);
        if (try index_value(choice.get("index") orelse return error.InvalidChunk) != 0) return error.InvalidChunk;
        const delta = try object(choice.get("delta") orelse return error.InvalidChunk);
        if (self.phase == .finished) {
            // Some proxies send the usage trailer as the finished choice
            // again without its finish_reason. A reason that is present must
            // still match.
            if (non_null(choice, "finish_reason")) |value| {
                if (!std.mem.eql(u8, try string(value), @tagName(self.finish_reason.?))) return error.InconsistentFinishReason;
            }
            var fields = delta.iterator();
            while (fields.next()) |field| {
                if (std.mem.eql(u8, field.key_ptr.*, "role")) {
                    if (field.value_ptr.* != .string or !std.mem.eql(u8, field.value_ptr.string, "assistant")) return error.InconsistentFinishReason;
                } else if (std.mem.eql(u8, field.key_ptr.*, "content")) {
                    if (field.value_ptr.* != .null and (field.value_ptr.* != .string or field.value_ptr.string.len != 0)) return error.InconsistentFinishReason;
                } else if (std.mem.eql(u8, field.key_ptr.*, "function_call")) {
                    if (field.value_ptr.* != .null and !empty_function_call(field.value_ptr.*)) return error.InconsistentFinishReason;
                } else return error.InconsistentFinishReason;
            }
            try self.accept_usage(non_null(root, "usage") orelse return error.InconsistentFinishReason, true);
            return .{};
        }
        if (non_null(delta, "role")) |role| if (!std.mem.eql(u8, try string(role), "assistant")) return error.InvalidChunk;
        // These fields carry semantics outside this codec's text/function
        // subset. Some servers put an all-empty legacy function_call on every
        // chunk; it says nothing, so it counts as absent.
        if (non_null(delta, "function_call")) |value| if (!empty_function_call(value)) return error.InvalidChunk;
        if (non_null(delta, "audio") != null) return error.InvalidChunk;
        const details_start = self.reasoning_details.bytes.items.len;
        const reasoning_delta = try self.accept_reasoning(delta);
        const reasoned = reasoning_delta[0] != null or reasoning_delta[1] != null or
            self.reasoning_details.bytes.items.len > details_start;
        const reasoning_started = reasoned and !self.reasoning_seen;
        self.reasoning_seen = self.reasoning_seen or reasoned;
        const content_start = self.content.items.len;
        if (non_null(delta, "content")) |value| try append_bounded(self.alloc, &self.content, try string(value), self.limits.content_bytes, error.ContentTooLarge);
        if (non_null(delta, "refusal")) |value| {
            const refusal = try string(value);
            self.refusal_seen = self.refusal_seen or refusal.len != 0;
        }
        if (non_null(delta, "tool_calls")) |value| try self.accept_tools(value);
        if (non_null(root, "usage")) |usage| try self.accept_usage(usage, non_null(choice, "finish_reason") != null);
        if (non_null(choice, "finish_reason")) |value| {
            const reason = try string(value);
            self.finish_reason = if (std.mem.eql(u8, reason, "stop")) .stop else if (std.mem.eql(u8, reason, "tool_calls")) .tool_calls else if (std.mem.eql(u8, reason, "length")) .length else if (std.mem.eql(u8, reason, "content_filter")) .content_filter else return error.InvalidFinishReason;
            self.phase = .finished;
            // No later tool deltas can arrive after finish_reason; flush any
            // deferred ambiguous or unadvertised tool starts now before [DONE].
            for (self.tools.items, 0..) |tool, index| {
                if (tool.live_id != null or tool.name.items.len == 0) continue;
                if (function_tools.validate_name(tool.name.items)) |_| {
                    try self.emit_tool_start(index, 0, 0);
                } else |_| {}
            }
        }
        return .{
            .content = if (self.content.items.len > content_start) self.content.items[content_start..] else null,
            .reasoning_started = reasoning_started,
            .reasoning = reasoning_delta,
            .tool_events = self.pending_tool_events.items,
        };
    }

    fn accept_reasoning(self: *Reducer, fields: std.json.ObjectMap) Error![2]?[]const u8 {
        var deltas: [2]?[]const u8 = @splat(null);
        for (reasoning_fields, &self.reasoning, 0..) |key, *part, index| {
            const value = fields.get(key) orelse continue;
            if (value == .null) {
                if (part.presence == .absent) part.presence = .null_value;
                continue;
            }
            const text = try string(value);
            const encoded = try std.json.Stringify.valueAlloc(self.alloc, value, .{});
            defer self.alloc.free(encoded);
            try self.count_reasoning(encoded.len);
            const start = part.bytes.items.len;
            try part.bytes.appendSlice(self.alloc, text);
            part.presence = .value;
            if (text.len != 0) deltas[index] = part.bytes.items[start..];
        }
        if (fields.get("reasoning_details")) |value| {
            const part = &self.reasoning_details;
            if (value == .null) {
                if (part.presence == .absent) part.presence = .null_value;
            } else {
                if (value != .array) return error.InvalidChunk;
                part.presence = .value;
                for (value.array.items) |item| {
                    if (item != .object) return error.InvalidChunk;
                    const encoded = try std.json.Stringify.valueAlloc(self.alloc, item, .{});
                    defer self.alloc.free(encoded);
                    try self.count_reasoning(encoded.len + 1);
                    if (part.bytes.items.len != 0) try part.bytes.append(self.alloc, ',');
                    try part.bytes.appendSlice(self.alloc, encoded);
                }
            }
        }
        return deltas;
    }

    fn count_reasoning(self: *Reducer, bytes: usize) Error!void {
        const limit = @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes);
        if (bytes > limit - self.reasoning_bytes) return error.ReplayTooLarge;
        self.reasoning_bytes += bytes;
    }

    /// Caller owns the bounded replay envelope; accumulators remain reducer-owned.
    fn reasoning_state(self: *const Reducer) (Error || std.Io.Writer.Error)!?[]u8 {
        if (self.reasoning[0].presence == .absent and self.reasoning[1].presence == .absent and self.reasoning_details.presence == .absent) return null;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try out.writer.writeByte('{');
        for (reasoning_fields, self.reasoning) |key, part| {
            if (part.presence == .absent) continue;
            try text_utils.writeJsonCompact(key, &out.writer);
            try out.writer.writeByte(':');
            try text_utils.writeJsonCompact(if (part.presence == .value) part.bytes.items else @as(?[]const u8, null), &out.writer);
            try out.writer.writeByte(',');
        }
        const details = self.reasoning_details;
        if (details.presence != .absent) {
            try out.writer.writeAll("\"reasoning_details\":");
            if (details.presence == .null_value) {
                try out.writer.writeAll("null");
            } else {
                try out.writer.writeByte('[');
                try out.writer.writeAll(details.bytes.items);
                try out.writer.writeByte(']');
            }
            try out.writer.writeByte(',');
        }
        try out.writer.writeAll("\"" ++ association_field ++ "\":[");
        for (self.tools.items, 0..) |tool, index| {
            if (index != 0) try out.writer.writeByte(',');
            try text_utils.writeJsonCompact(tool.id.?, &out.writer);
        }
        try out.writer.writeAll("]}");
        if (out.written().len > @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes)) return error.ReplayTooLarge;
        return try out.toOwnedSlice();
    }

    fn accept_identity(self: *Reducer, destination: *?[]u8, value: ?std.json.Value, max_bytes: usize) Error!void {
        const text = try string(value orelse return);
        if (text.len == 0) return error.InvalidChunk;
        if (text.len > max_bytes) return error.IdentityTooLarge;
        if (destination.*) |prior| {
            if (!std.mem.eql(u8, prior, text)) return error.ConflictingIdentity;
        } else destination.* = try self.alloc.dupe(u8, text);
    }

    /// A call's id may come in any delta, but stays the same. An empty or
    /// oversized one is no id: the call gets an fx id when the reply ends.
    fn accept_tool_id(self: *Reducer, tool: *Tool, value: ?std.json.Value) Error!void {
        const text = try string(value orelse return);
        if (text.len == 0 or text.len > self.limits.identity_bytes) return;
        if (tool.id) |prior| {
            if (!std.mem.eql(u8, prior, text)) return error.ConflictingIdentity;
        } else tool.id = try self.alloc.dupe(u8, text);
    }

    /// Gives every call the id it keeps in fx (`tool_call_ids.ReplyIds`).
    fn assign_tool_ids(self: *Reducer) Error!void {
        // Live ids belong to the calls that published them, not to the lowest index.
        for (self.tools.items) |tool| {
            const live = tool.live_id orelse continue;
            if (self.call_ids.taken.contains(live)) {
                // A repeat may publish an earlier id only while its name and arguments still match.
                if (!try self.call_ids.sameCallAgain(live, tool.name.items, tool.arguments.items)) return error.ConflictingIdentity;
            } else try self.call_ids.keep(live);
        }
        for (self.tools.items) |*tool| {
            if (tool.live_id) |live| if (tool.id) |source| if (std.mem.eql(u8, source, live)) continue;
            if (try self.call_ids.sameCallAgain(tool.id, tool.name.items, tool.arguments.items)) continue;
            const id = try self.call_ids.assign(tool.id);
            if (tool.id) |source| if (std.mem.eql(u8, source, id)) continue;
            const owned = try self.alloc.dupe(u8, id);
            if (tool.id) |source| self.alloc.free(source);
            tool.id = owned;
        }
    }

    const AdvertisedMatch = enum {
        none,
        prefix_only,
        ambiguous_exact,
        unambiguous_exact,
    };

    fn match_advertised_name(self: *const Reducer, name: []const u8) AdvertisedMatch {
        var exact = false;
        var has_longer_prefix = false;
        for (self.advertised_names) |candidate| {
            if (std.mem.eql(u8, candidate, name)) {
                exact = true;
            } else if (candidate.len > name.len and std.mem.startsWith(u8, candidate, name)) {
                has_longer_prefix = true;
            }
        }
        if (exact) return if (has_longer_prefix) .ambiguous_exact else .unambiguous_exact;
        return if (has_longer_prefix) .prefix_only else .none;
    }

    fn live_id_claimed_in_reply(self: *const Reducer, candidate: []const u8, skip_index: ?usize) bool {
        for (self.tools.items, 0..) |tool, i| {
            if (skip_index != null and i == skip_index.?) continue;
            if (tool.live_id) |live| if (std.mem.eql(u8, live, candidate)) return true;
            if (tool.id) |id| if (std.mem.eql(u8, id, candidate)) return true;
        }
        return false;
    }

    fn live_id_used(self: *const Reducer, candidate: []const u8, skip_index: ?usize) bool {
        if (self.call_ids.taken.contains(candidate)) return true;
        return self.live_id_claimed_in_reply(candidate, skip_index);
    }

    fn assign_live_id(self: *Reducer, tool_index: usize, has_valid_args: bool) Error!void {
        const tool = &self.tools.items[tool_index];
        if (tool.id) |source| {
            const usable_id = types.ConversationIdentity.invalidReason(source) == null and
                !types.ConversationIdentity.isBlank(source);
            const can_reuse_source = usable_id and (!self.live_id_used(source, tool_index) or
                (has_valid_args and
                    !self.live_id_claimed_in_reply(source, tool_index) and
                    try self.call_ids.isEarlierCall(self.alloc, source, tool.name.items, tool.arguments.items)));
            if (can_reuse_source) {
                tool.live_id = try self.alloc.dupe(u8, source);
                return;
            }
        }
        var buffer: [64]u8 = undefined;
        while (true) {
            const candidate = std.mem.print(&buffer, "fx_stream_{d}", .{self.next_live_id}) catch unreachable;
            self.next_live_id += 1;
            if (!self.live_id_used(candidate, null)) {
                tool.live_id = try self.alloc.dupe(u8, candidate);
                return;
            }
        }
    }

    fn emit_tool_start(self: *Reducer, index: usize, args_start: usize, args_len: usize) Error!void {
        const tool = &self.tools.items[index];
        const has_valid_args = tool.arguments.items.len > 0 and
            !json_depth.exceeds(tool.arguments.items) and
            (try types.ToolArgumentIntegrity.classifyFunctionInput(self.alloc, tool.arguments.items)) == .valid;
        try self.assign_live_id(index, has_valid_args);
        try self.pending_tool_events.append(self.alloc, .{ .started = .{ .index = index, .has_valid_args = has_valid_args } });
        if (args_len > 0) {
            try self.pending_tool_events.append(self.alloc, .{ .input_delta = .{ .index = index, .start = args_start, .len = args_len } });
        }
        if (!has_valid_args and tool.arguments.items.len > 0) {
            try self.pending_tool_events.append(self.alloc, .{ .input_progress = .{ .index = index } });
        }
    }

    fn accept_tools(self: *Reducer, value: std.json.Value) Error!void {
        if (value != .array) return error.InvalidChunk;
        if (value.array.items.len > self.limits.tool_calls) return error.TooManyTools;
        if (value.array.items.len != 0 and self.choice == .none) return error.UnexpectedToolCall;
        for (value.array.items, 0..) |item, delta_index| {
            const delta = try object(item);
            const index = try index_value(delta.get("index") orelse return error.InvalidChunk);
            if (index >= self.limits.tool_calls) return error.TooManyTools;
            for (value.array.items[0..delta_index]) |prior| {
                if (try index_value((try object(prior)).get("index") orelse return error.InvalidChunk) == index) return error.ConflictingIdentity;
            }
            while (self.tools.items.len <= index) try self.tools.append(self.alloc, .{});
            const tool = &self.tools.items[index];
            if (non_null(delta, "type")) |kind| if (!std.mem.eql(u8, try string(kind), "function")) return error.InvalidChunk;
            try self.accept_tool_id(tool, non_null(delta, "id"));
            const args_start = tool.arguments.items.len;
            var name_fragment_len: usize = 0;
            if (non_null(delta, "function")) |function_value| {
                const function = try object(function_value);
                if (non_null(function, "name")) |name_value| {
                    const fragment = try string(name_value);
                    name_fragment_len = fragment.len;
                    try append_bounded(self.alloc, &tool.name, fragment, @min(max_name_bytes, self.limits.identity_bytes), error.IdentityTooLarge);
                }
                if (non_null(function, "arguments")) |arguments| try append_bounded(self.alloc, &tool.arguments, try string(arguments), self.limits.arguments_bytes, error.ArgumentsTooLarge);
            }
            const args_len = tool.arguments.items.len - args_start;
            if (tool.live_id == null) {
                // Only emit mid-stream once `function.name` is an exact advertised tool:
                // immediately when unambiguous, or on an arguments-only follow-up when
                // another advertised tool extends it. Incomplete prefixes and unadvertised
                // names never emit speculatively and flush only at `finish_reason`.
                const name_stable = switch (self.match_advertised_name(tool.name.items)) {
                    .unambiguous_exact => true,
                    .ambiguous_exact => name_fragment_len == 0 and args_len > 0,
                    .prefix_only, .none => false,
                };
                if (tool.name.items.len > 0 and name_stable) {
                    if (function_tools.validate_name(tool.name.items)) |_| {
                        try self.emit_tool_start(index, args_start, args_len);
                        continue;
                    } else |_| {}
                }
                if (args_len > 0) {
                    try self.pending_tool_events.append(self.alloc, .{ .input_delta = .{ .index = index, .start = args_start, .len = args_len } });
                }
            } else if (args_len > 0) {
                try self.pending_tool_events.append(self.alloc, .{ .input_delta = .{ .index = index, .start = args_start, .len = args_len } });
                try self.pending_tool_events.append(self.alloc, .{ .input_progress = .{ .index = index } });
            }
        }
    }

    fn accept_usage(self: *Reducer, value: std.json.Value, final: bool) Error!void {
        const fields = try object(value);
        var incoming = types.Usage{
            .input_tokens = try token_count(fields, "prompt_tokens"),
            .output_tokens = try token_count(fields, "completion_tokens"),
        };
        const incoming_total = try token_count(fields, "total_tokens");
        // A model that thinks before it answers, such as Gemini on Google's and
        // Vertex's OpenAI-compatible endpoints, counts its thinking in
        // total_tokens but not in completion_tokens. Those tokens are output
        // the server left out, so a chunk whose total is more than its prompt
        // and completion makes the rest output, and reasoning unless it counts
        // reasoning itself. A total below them is still refused below.
        var uncounted_reasoning: ?u64 = null;
        if (incoming.input_tokens) |input| if (incoming.output_tokens) |output| if (incoming_total) |tokens| {
            const counted = std.math.add(u64, input, output) catch return error.InvalidChunk;
            if (tokens > counted) {
                incoming.output_tokens = tokens - input;
                uncounted_reasoning = tokens - counted;
            }
        };
        var usage = types.Usage{
            .input_tokens = incoming.input_tokens orelse self.usage.input_tokens,
            .output_tokens = incoming.output_tokens orelse self.usage.output_tokens,
        };
        // Details a server may add. They are part of the counts above, not
        // more tokens, so one that is malformed or larger than its count is
        // left out and the reply stands.
        usage.cache_read_tokens = detail_count(fields, "prompt_tokens_details", "cached_tokens", usage.input_tokens) orelse self.usage.cache_read_tokens;
        usage.reasoning_tokens = detail_count(fields, "completion_tokens_details", "reasoning_tokens", usage.output_tokens) orelse uncounted_reasoning orelse self.usage.reasoning_tokens;
        const total = incoming_total orelse self.usage_total;
        var final_fields = self.usage_final_fields;
        if (final) {
            final_fields.input = final_fields.input or incoming.input_tokens != null;
            final_fields.output = final_fields.output or incoming.output_tokens != null;
            final_fields.total = final_fields.total or incoming_total != null;
        }
        // Carried progress values are lower bounds, not current or final assertions.
        if (total) |tokens| {
            const sum = std.math.add(u64, usage.input_tokens orelse 0, usage.output_tokens orelse 0) catch return error.InvalidChunk;
            const exact = (incoming.input_tokens != null and incoming.output_tokens != null) or (final_fields.input and final_fields.output);
            if (incoming_total != null or final_fields.total) {
                if (tokens < sum or (exact and tokens != sum)) return error.InvalidChunk;
            } else if (exact and sum < tokens) return error.InvalidChunk;
        }
        for (
            [_]?u64{ self.usage.input_tokens, self.usage.output_tokens, self.usage_total },
            [_]?u64{ usage.input_tokens, usage.output_tokens, total },
            [_]bool{ self.usage_final_fields.input, self.usage_final_fields.output, self.usage_final_fields.total },
        ) |previous, current, was_final| {
            if (previous) |prior| {
                if (current.? < prior or (was_final and current.? != prior)) return error.ConflictingIdentity;
            }
        }
        self.usage = usage;
        self.usage_total = total;
        self.usage_final_fields = final_fields;
    }

    /// Requires finish_reason followed by [DONE], or by the end of the stream
    /// when consume_stream reads it. Filter and refusal are explicit errors.
    /// A reply the output limit cut off returns with the
    /// `length` reason, as the Gateway and Responses providers return it, so
    /// the agent loop can resend it; it never runs that reply's partial calls.
    /// Results use stream_provider.Result.deinit with this reducer's allocator.
    pub fn finish(self: *Reducer, cancelled: bool) Error!stream_provider.Result {
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        if (self.phase == .closed) return error.StreamClosed;
        if (self.phase != .done) return error.IncompleteStream;
        const reason = self.finish_reason.?;
        switch (reason) {
            .content_filter => return error.ContentFiltered,
            .stop, .tool_calls, .length => {},
            else => return error.InvalidFinishReason,
        }
        if (self.refusal_seen) return error.Refused;
        // A cut-off reply may stop anywhere, so only a finished one has to
        // agree with its tool calls.
        if (reason != .length) {
            if ((reason == .tool_calls) != (self.tools.items.len != 0)) return error.InconsistentFinishReason;
            if (self.choice == .required and self.tools.items.len == 0) return error.RequiredToolMissing;
        }
        // Unadvertised names and invalid arguments are returned as sent. The tool
        // loop decides whether such a call runs and answers the rest, and the
        // permission reviewer retries a malformed decision.
        for (self.tools.items) |tool| {
            try function_tools.validate_name(tool.name.items);
            try check_json_depth(tool.arguments.items);
        }
        try self.assign_tool_ids();
        const provider_state = self.reasoning_state() catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |failure| return failure,
        };
        errdefer if (provider_state) |state| self.alloc.free(state);
        var calls: std.ArrayList(types.ToolCall) = .empty;
        errdefer {
            for (calls.items) |call| types.freeToolCall(self.alloc, call);
            calls.deinit(self.alloc);
        }
        for (self.tools.items) |*tool| {
            // finish() is terminal: ownership moves to the result and the
            // emptied accumulators cost nothing at reducer deinit.
            const id = tool.id.?;
            tool.id = null;
            errdefer self.alloc.free(id);
            const name = try tool.name.toOwnedSlice(self.alloc);
            errdefer self.alloc.free(name);
            const arguments = try tool.arguments.toOwnedSlice(self.alloc);
            errdefer self.alloc.free(arguments);
            const provisional_id: ?[]u8 = if (tool.live_id) |live| blk: {
                tool.live_id = null;
                if (std.mem.eql(u8, live, id)) {
                    self.alloc.free(live);
                    break :blk null;
                }
                break :blk live;
            } else null;
            errdefer if (provisional_id) |pid| self.alloc.free(pid);
            try calls.append(self.alloc, .{ .id = id, .name = name, .arguments_json = arguments, .provisional_id = provisional_id });
        }
        const content = if (self.content.items.len != 0) try self.content.toOwnedSlice(self.alloc) else null;
        errdefer if (content) |text| self.alloc.free(text);
        const generation_id = self.generation_id;
        self.generation_id = null;
        errdefer if (generation_id) |id| self.alloc.free(id);
        const served = try served_model.fromReply(self.alloc, self.requested_model, self.response_model);
        errdefer if (served) |model| self.alloc.free(model);
        const owned_calls = try calls.toOwnedSlice(self.alloc);
        self.phase = .closed;
        return .{ .completed = .{
            .completion = .{ .content = content, .tool_calls = owned_calls, .generation_id = generation_id, .served_model = served, .finish_reason = reason, .usage = self.usage, .provider_state_json = provider_state },
            .ownership = .owned,
        } };
    }
};

fn object(value: std.json.Value) Error!std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidChunk;
}

/// A legacy function_call placeholder: an object whose only fields, name and
/// arguments, are absent, null, or empty.
fn empty_function_call(value: std.json.Value) bool {
    if (value != .object) return false;
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        if (!std.mem.eql(u8, field.key_ptr.*, "name") and !std.mem.eql(u8, field.key_ptr.*, "arguments")) return false;
        switch (field.value_ptr.*) {
            .null => {},
            .string => |text| if (text.len != 0) return false,
            else => return false,
        }
    }
    return true;
}

fn string(value: std.json.Value) Error![]const u8 {
    return if (value == .string) value.string else error.InvalidChunk;
}

fn non_null(fields: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    const value = fields.get(key) orelse return null;
    return if (value == .null) null else value;
}

fn integer(value: std.json.Value) Error!i64 {
    // Keep opaque metadata numbers lossless, but retain integer-only counters
    // and indexes with the same range as the ordinary JSON integer parser.
    return switch (value) {
        .integer => value.integer,
        .number_string => std.fmt.parseInt(i64, value.number_string, 10) catch error.InvalidChunk,
        else => error.InvalidChunk,
    };
}

fn index_value(value: std.json.Value) Error!usize {
    return std.math.cast(usize, try integer(value)) orelse error.InvalidChunk;
}

fn token_count(fields: std.json.ObjectMap, key: []const u8) Error!?u64 {
    const value = non_null(fields, key) orelse return null;
    return std.math.cast(u64, try integer(value)) orelse error.InvalidChunk;
}

/// `fields[details][key]` when it is a count no larger than `whole`, the
/// count it is a part of.
fn detail_count(fields: std.json.ObjectMap, details: []const u8, key: []const u8, whole: ?u64) ?u64 {
    const group = non_null(fields, details) orelse return null;
    if (group != .object) return null;
    const value = non_null(group.object, key) orelse return null;
    const count = std.math.cast(u64, integer(value) catch return null) orelse return null;
    if (count > (whole orelse return null)) return null;
    return count;
}

fn append_bounded(alloc: Allocator, destination: *std.ArrayList(u8), text: []const u8, limit: usize, failure: Error) Error!void {
    if (text.len > limit - destination.items.len) return failure;
    try destination.appendSlice(alloc, text);
}

/// Thin stream consumer, not a network transport. The source owns blocking-I/O
/// cancellation. EventSink receives synchronous presentation-only text. Stops
/// exactly at framed [DONE], without waiting for EOF or consuming another event.
/// A stream that ends after the finished choice without [DONE] also completes;
/// one that ends before any finish_reason is IncompleteStream.
/// event_bytes also bounds all wire between dispatched data events (including
/// ignored fields/comments); total_wire_bytes bounds the entire consumed stream.
/// `progress`, when set, is told about each data event.
pub fn consume_stream(alloc: Allocator, source: *std.Io.Reader, request: stream_provider.RequestData, limits: Limits, events: ?stream_provider.EventSink, cancel_flag: *const std.atomic.Value(bool), progress: ?sse.Progress) Error!stream_provider.Result {
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    var reducer = try Reducer.init(alloc, request, limits);
    defer reducer.deinit();
    var framing = sse.Reader{ .max_event_bytes = limits.event_bytes, .progress = progress };
    defer framing.deinit(alloc);
    while (true) {
        const remaining = limits.total_wire_bytes - framing.total_bytes;
        const event_limited = limits.event_bytes < remaining;
        framing.max_total_bytes = framing.total_bytes + @min(limits.event_bytes, remaining);
        const data = framing.next(alloc, source, cancel_flag) catch |err| switch (err) {
            error.StreamTooLarge => return if (event_limited) error.EventTooLarge else error.StreamTooLarge,
            else => return err,
        };
        const chunk = data orelse {
            // Some servers close the stream after the finished choice without
            // [DONE]. That reply is whole; one that ends before it is not.
            if (reducer.phase != .finished) return error.IncompleteStream;
            reducer.phase = .done;
            return reducer.finish(cancel_flag.load(.seq_cst));
        };
        const deltas = try reducer.accept(chunk, cancel_flag.load(.seq_cst));
        if (events) |sink| {
            if (deltas.reasoning_started) {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                sink.emit(.reasoning_started);
            }
            for (deltas.reasoning) |delta| if (delta) |text| {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                sink.emit(.{ .reasoning_delta = text });
            };
            if (deltas.content) |text| {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                sink.emit(.{ .content_delta = text });
            }
            for (deltas.tool_events) |event| {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                switch (event) {
                    .started => |started| {
                        const tool = &reducer.tools.items[started.index];
                        sink.emit(.{ .tool_started = .{
                            .id = tool.live_id.?,
                            .name = tool.name.items,
                            .arguments_json = if (started.has_valid_args) tool.arguments.items else null,
                            .early_request = true,
                        } });
                    },
                    .input_delta => |delta| {
                        const tool = &reducer.tools.items[delta.index];
                        sink.emit(.{ .tool_input_delta = tool.arguments.items[delta.start .. delta.start + delta.len] });
                    },
                    .input_progress => |progress_event| {
                        const tool = &reducer.tools.items[progress_event.index];
                        sink.emit(.{ .tool_input_progress = .{
                            .id = tool.live_id.?,
                            .arguments = tool.arguments.items,
                        } });
                    },
                }
            }
        }
        if (reducer.phase == .done) return reducer.finish(cancel_flag.load(.seq_cst));
    }
}

const test_functions = [_]model_tool_schema.FunctionSchema{
    .{ .name = "read_file", .description = "Read a file.", .input_schema = model_tool_schema.ObjectSchema.pack(.{
        .properties = &.{.{ .name = "path", .json_type = .string }},
        .required = &.{"path"},
        .additional_properties = false,
    }) },
    .{ .name = "shell", .description = "Run a command.", .input_schema = model_tool_schema.ObjectSchema.pack(.{
        .properties = &.{.{ .name = "request", .json_type = .object, .shape = &.{ .object = &.{
            .properties = &.{.{ .name = "command", .json_type = .string }},
            .required = &.{"command"},
        } } }},
    }) },
};

fn test_request() stream_provider.RequestData {
    return .{
        .model = "opaque/local-model:8b",
        .instructions = &.{ .{ .role = .system, .content = "first" }, .{ .role = .system, .content = "second" } },
        .messages = &.{.{ .role = .user, .content = "hi" }},
        .tool_choice = .auto,
        .provider_options = .{},
    };
}

fn test_tool_request() stream_provider.RequestData {
    var request = test_request();
    request.tools = .{ .advertised_names = &.{ "read_file", "shell" }, .advertised_functions = &test_functions };
    return request;
}

const test_stop = "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}";
const test_tools_finish = "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}";
const test_text = "{\"id\":\"chat-1\",\"model\":\"resolved-model\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hello\"},\"finish_reason\":null}]}";
const test_call = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"x\\\"}\"}}]}}]}";

fn test_accept(reducer: *Reducer, data: []const u8) Error!void {
    _ = try reducer.accept(data, false);
}

fn test_finish(reducer: *Reducer, terminal: []const u8) Error!stream_provider.Result {
    try test_accept(reducer, terminal);
    try test_accept(reducer, "[DONE]");
    return reducer.finish(false);
}

test "chat completions reasoning fields survive a completed response" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "reasoning", "reasoning_content" }) |field| {
        errdefer std.debug.print("failed case: {s}\n", .{field});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        for ([_][]const u8{ "think ", "carefully" }) |fragment| {
            const chunk = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{\"{s}\":\"{s}\"}}}}]}}", .{ field, fragment });
            defer alloc.free(chunk);
            try test_accept(&reducer, chunk);
        }
        try test_accept(&reducer, test_text);
        var result = try test_finish(&reducer, test_stop);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
        try std.testing.expect(result.completed.completion.provider_state_json != null);
        var state = try std.json.parseFromSlice(std.json.Value, alloc, result.completed.completion.provider_state_json.?, .{});
        defer state.deinit();
        try std.testing.expectEqualStrings("think carefully", state.value.object.get(field).?.string);
    }
}

test "chat completions preserves structured reasoning sequence with opaque signatures" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"Inspect the file.\",\"signature\":\"opaque-signature\",\"format\":\"anthropic-claude-v1\",\"index\":0}]}}]}");
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"opaque-encrypted-data\",\"id\":\"reasoning-1\",\"index\":1}]}}]}");
    try test_accept(&reducer, test_call);
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    try std.testing.expect(result.completed.completion.provider_state_json != null);
    var state = try std.json.parseFromSlice(std.json.Value, alloc, result.completed.completion.provider_state_json.?, .{});
    defer state.deinit();
    const details = state.value.object.get("reasoning_details").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), details.len);
    try std.testing.expectEqualStrings("opaque-signature", details[0].object.get("signature").?.string);
    try std.testing.expectEqualStrings("opaque-encrypted-data", details[1].object.get("data").?.string);
    try std.testing.expectEqualStrings("reasoning-1", details[1].object.get("id").?.string);
}

test "chat completions cumulative usage advances to final counts without double counting" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\"}}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}}");
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\" world\"}}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":2,\"total_tokens\":12}}");
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}}");
    try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}}");
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, 10), result.completed.completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), result.completed.completion.usage.output_tokens);
    try std.testing.expectEqualStrings("hello world", result.completed.completion.content.?);
}

test "chat completions reasoning deltas own decoded text and preserve null empty aliases" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":null,\"reasoning_content\":\"\",\"reasoning_details\":null}}]}");
    const chunk = try alloc.dupe(u8, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"think\\n\",\"reasoning_content\":\"other\\t\",\"content\":\"answer\"}}]}");
    defer alloc.free(chunk);
    const deltas = try reducer.accept(chunk, false);
    @memset(chunk, 'x');
    try std.testing.expectEqualStrings("think\n", deltas.reasoning[0].?);
    try std.testing.expectEqualStrings("other\t", deltas.reasoning[1].?);
    try std.testing.expectEqualStrings("answer", deltas.content.?);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":null,\"reasoning_content\":null}}]}");
    var result = try test_finish(&reducer, test_stop);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("{\"reasoning\":\"think\\n\",\"reasoning_content\":\"other\\t\",\"reasoning_details\":null,\"_tool_call_ids\":[]}", result.completed.completion.provider_state_json.?);
}

const test_reasoning = "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"inspect\",\"reasoning_content\":\"carefully\",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"first\",\"index\":0,\"signature\":\"signed\"}]}}]}";
const test_reasoning_continuation = "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"second\",\"index\":0},{\"type\":\"reasoning.encrypted\",\"data\":\"opaque\",\"extra\":{\"signature\":\"nested\",\"number\":0.12345678901234567890,\"large\":18446744073709551616}}]}}]}";

fn test_provider() model_provider.ProviderId {
    var provider = model_provider.parse("local").?;
    provider.configured.binding = @splat(1);
    return provider;
}

test "chat completions replay-only assistant supports silent-tool continuation and allocation failures" {
    const Probe = struct {
        fn run(alloc: Allocator) !void {
            const provider = test_provider();
            var first = try Reducer.init(alloc, test_request(), .{});
            defer first.deinit();
            try test_accept(&first, test_reasoning);
            var completion = try test_finish(&first, test_stop);
            defer completion.deinit(alloc);
            try std.testing.expect(completion.completed.completion.content == null);
            const replay: types.ProviderReplay = .{
                .source = .{ .provider = provider, .model = test_request().model },
                .parts_json = completion.completed.completion.provider_state_json.?,
            };
            var request = test_request();
            request.messages = &.{
                .{ .role = .assistant, .provider_replay = replay },
                .{ .role = .user, .content = "Summarize what you just did." },
            };
            const body = try build_request(alloc, request, .{ .provider = &provider });
            defer alloc.free(body);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
            defer parsed.deinit();
            const messages = parsed.value.object.get("messages").?.array.items;
            try std.testing.expectEqual(@as(usize, 4), messages.len);
            try std.testing.expect(messages[2].object.get("content").? == .null);
            try std.testing.expectEqualStrings("inspect", messages[2].object.get("reasoning").?.string);
            try std.testing.expect(messages[2].object.get("tool_calls") == null);
            try std.testing.expect(messages[2].object.get(association_field) == null);
            try std.testing.expectEqualStrings("Summarize what you just did.", messages[3].object.get("content").?.string);
            var continuation = try Reducer.init(alloc, request, .{});
            defer continuation.deinit();
            try test_accept(&continuation, test_text);
            var result = try test_finish(&continuation, test_stop);
            defer result.deinit(alloc);
            try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
            request.model = "another-model";
            const stripped = try build_request(alloc, request, .{ .provider = &provider });
            defer alloc.free(stripped);
            try std.testing.expect(std.mem.find(u8, stripped, "\"role\":\"assistant\"") == null);
            try std.testing.expect(request.messages[0].content == null);
            try std.testing.expect(request.messages[0].provider_replay.?.parts_json.ptr == replay.parts_json.ptr);
        }
    };
    try Probe.run(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Probe.run, .{});
}

test "chat completions stripped replay-only rows are omitted without changing canonical history" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var changed = provider;
    changed.configured.binding.?[0] ^= 1;
    const replay: types.ProviderReplay = .{
        .source = .{ .provider = provider, .model = test_request().model },
        .parts_json = "{\"reasoning_details\":[{\"signature\":\"signed\"}],\"_tool_call_ids\":[]}",
    };
    for ([_]model_provider.ProviderSelection{
        .{ .provider = changed, .model = replay.source.model },
        .{ .provider = provider, .model = "another-model" },
    }) |target| for ([_]bool{ false, true }) |with_instructions| {
        errdefer std.debug.print("failed case: model={s} with_instructions={}\n", .{ target.model, with_instructions });
        var request = test_request();
        request.model = target.model;
        if (!with_instructions) request.instructions = &.{};
        request.messages = &.{
            .{ .role = .assistant, .provider_replay = replay },
            .{ .role = .assistant, .provider_replay = replay },
            .{ .role = .user, .content = "Summarize what you just did." },
        };
        const body = try build_request(alloc, request, .{ .provider = &target.provider });
        defer alloc.free(body);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const messages = parsed.value.object.get("messages").?.array.items;
        try std.testing.expectEqual(request.instructions.len + 1, messages.len);
        try std.testing.expectEqualStrings("user", messages[messages.len - 1].object.get("role").?.string);
        try std.testing.expectEqualStrings("Summarize what you just did.", messages[messages.len - 1].object.get("content").?.string);
        try std.testing.expect(std.mem.find(u8, body, "reasoning_details") == null);
        try std.testing.expectEqual(@as(usize, 3), request.messages.len);
        for (request.messages[0..2]) |message| {
            try std.testing.expect(message.content == null);
            try std.testing.expect(message.provider_replay.?.parts_json.ptr == replay.parts_json.ptr);
            try std.testing.expect(message.provider_replay.?.matches(replay.source));
        }
    };
}

test "chat completions replay-only input rejects missing malformed over-limit or unpaired replay" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var request = test_request();
    request.messages = &.{.{ .role = .assistant }};
    try std.testing.expectError(error.InvalidProviderPrompt, build_request(alloc, request, .{ .provider = &provider }));
    try std.testing.expectError(error.InvalidProviderPrompt, Reducer.init(alloc, request, .{}));
    const oversized = try alloc.alloc(u8, types.ProviderReplay.max_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    for ([_]struct { name: []const u8, raw: []const u8, failure: Error }{
        .{ .name = "unclosed JSON", .raw = "{", .failure = error.InvalidProviderState },
        .{ .name = "an empty object", .raw = "{}", .failure = error.InvalidProviderState },
        .{ .name = "reasoning as a list", .raw = "{\"reasoning\":[],\"_tool_call_ids\":[]}", .failure = error.InvalidProviderState },
        .{ .name = "a tool call id with no call", .raw = "{\"reasoning\":\"text\",\"_tool_call_ids\":[\"missing-call\"]}", .failure = error.InvalidProviderState },
        .{ .name = "a system role", .raw = "{\"reasoning\":\"text\",\"_tool_call_ids\":[],\"role\":\"system\"}", .failure = error.InvalidProviderState },
        .{ .name = "nesting too deep", .raw = "{\"reasoning_details\":[" ++ text_utils.repeat("{\"nested\":", 64) ++ "0" ++ text_utils.repeat("}", 64) ++ "],\"_tool_call_ids\":[]}", .failure = error.JsonTooDeep },
        .{ .name = "over the size limit", .raw = oversized, .failure = error.ReplayTooLarge },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        request.messages = &.{.{ .role = .assistant, .provider_replay = .{
            .source = .{ .provider = provider, .model = request.model },
            .parts_json = case.raw,
        } }};
        try std.testing.expectError(case.failure, build_request(alloc, request, .{ .provider = &provider }));
    }
}

test "chat completions replay preserves sequence protected IDs affinity and canonical history" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_reasoning);
    try test_accept(&reducer, test_reasoning_continuation);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"functions/read:0\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    const replay: types.ProviderReplay = .{ .source = .{ .provider = provider, .model = test_request().model }, .parts_json = completion.provider_state_json.? };
    var request = test_request();
    request.messages = &.{
        .{ .role = .assistant, .tool_calls = completion.tool_calls, .provider_replay = replay },
        .{ .role = .tool, .tool_call_id = completion.tool_calls[0].id, .content = "result" },
    };
    const body = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const assistant = messages[2].object;
    const details = assistant.get("reasoning_details").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), details.len);
    try std.testing.expectEqualStrings("first", details[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("signed", details[0].object.get("signature").?.string);
    try std.testing.expectEqualStrings("second", details[1].object.get("text").?.string);
    try std.testing.expectEqualStrings("nested", details[2].object.get("extra").?.object.get("signature").?.string);
    try std.testing.expectEqualStrings("functions/read:0", assistant.get("tool_calls").?.array.items[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("functions/read:0", messages[3].object.get("tool_call_id").?.string);
    try std.testing.expect(assistant.get(association_field) == null);
    try std.testing.expectEqualStrings("inspect", assistant.get("reasoning").?.string);
    try std.testing.expectEqualStrings("carefully", assistant.get("reasoning_content").?.string);
    try std.testing.expect(std.mem.find(u8, body, "\"number\":0.12345678901234567890,\"large\":18446744073709551616") != null);
    var changed = provider;
    changed.configured.binding.?[0] ^= 1;
    for ([_]model_provider.ProviderId{ changed, model_provider.parse("local").?, .gateway }, [_][]const u8{ "changed binding", "unbound local", "gateway" }) |other, name| {
        errdefer std.debug.print("failed case: {s}\n", .{name});
        const stripped = try build_request(alloc, request, .{ .provider = &other });
        defer alloc.free(stripped);
        try std.testing.expect(std.mem.find(u8, stripped, "reasoning") == null);
        try std.testing.expect(std.mem.find(u8, stripped, "fx_") != null);
    }
    request.model = "another-model";
    const stripped = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(stripped);
    try std.testing.expect(std.mem.find(u8, stripped, "reasoning") == null);
    try std.testing.expectEqualStrings("functions/read:0", completion.tool_calls[0].id);
    try std.testing.expect(request.messages[0].provider_replay.?.parts_json.ptr == replay.parts_json.ptr);
}

test "chat completions projection keeps indivisible reasoning only with all associated calls" {
    const alloc = std.testing.allocator;
    const calls = [_]types.ToolCall{
        .{ .id = "vision:0", .name = "vision", .arguments_json = "{}" },
        .{ .id = "read:1", .name = "read_file", .arguments_json = "{}" },
    };
    const replay: types.ProviderReplay = .{ .source = .{ .provider = test_provider(), .model = "model" }, .parts_json = "{\"reasoning_details\":[{\"signature\":\"opaque\"}],\"_tool_call_ids\":[\"vision:0\",\"read:1\"]}" };
    const retained = (try project_replay(alloc, replay, &calls, false, true)).?;
    try std.testing.expect(retained.parts_json.ptr == replay.parts_json.ptr);
    try std.testing.expect(try project_replay(alloc, replay, calls[1..], true, true) == null);
    try std.testing.expect(try project_replay(alloc, replay, &.{}, true, true) == null);
    try std.testing.expect(try project_replay(alloc, replay, &calls, true, false) == null);
    try std.testing.expect(try project_replay(alloc, null, &calls, true, true) == null);
    const standalone: types.ProviderReplay = .{ .source = replay.source, .parts_json = "{\"reasoning\":\"thinking\",\"_tool_call_ids\":[]}" };
    try std.testing.expectEqualStrings(standalone.parts_json, (try project_replay(alloc, standalone, &.{}, false, true)).?.parts_json);
    var filtered = test_request();
    filtered.model = replay.source.model;
    filtered.messages = &.{
        .{ .role = .assistant, .tool_calls = calls[1..], .provider_replay = replay },
        .{ .role = .tool, .tool_call_id = calls[1].id, .content = "result" },
    };
    try std.testing.expectError(error.InvalidProviderState, build_request(alloc, filtered, .{ .provider = &replay.source.provider }));
}

test "chat completions recovered replay rejects injection malformed associations and depth" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    for ([_][]const u8{
        "[]",                                                           "{",                                                                       "{}",                                                                  "{\"reasoning\":\"missing association\"}",
        "{\"reasoning\":[],\"_tool_call_ids\":[]}",                     "{\"reasoning_details\":[\"not an object\"],\"_tool_call_ids\":[]}",       "{\"reasoning_details\":{},\"_tool_call_ids\":[]}",                    "{\"reasoning\":null,\"_tool_call_ids\":[1]}",
        "{\"reasoning\":null,\"_tool_call_ids\":[\"x\",\"x\"]}",        "{\"reasoning\":null,\"_tool_call_ids\":[\"\"]}",                          "{\"reasoning\":\"one\",\"reasoning\":\"two\",\"_tool_call_ids\":[]}", "{\"reasoning\":null,\"_tool_call_ids\":[],\"role\":\"system\"}",
        "{\"reasoning\":null,\"_tool_call_ids\":[],\"tool_calls\":[]}", "{\"reasoning\":null,\"_tool_call_ids\":[],\"tool_choice\":\"required\"}",
    }) |raw| {
        errdefer std.debug.print("failed case: {s}\n", .{raw});
        var request = test_request();
        const replay: types.ProviderReplay = .{ .source = .{ .provider = provider, .model = request.model }, .parts_json = raw };
        request.messages = &.{.{ .role = .assistant, .content = "answer", .provider_replay = replay }};
        try std.testing.expectError(error.InvalidProviderState, build_request(alloc, request, .{ .provider = &provider }));
        try std.testing.expectError(error.InvalidProviderState, project_replay(alloc, replay, &.{}, true, true));
    }
    const deep = "{\"reasoning_details\":[" ++ text_utils.repeat("{\"nested\":", 64) ++ "0" ++ text_utils.repeat("}", 64) ++ "],\"_tool_call_ids\":[]}";
    try std.testing.expectError(error.JsonTooDeep, parse_replay(alloc, deep));
    const oversized = try alloc.alloc(u8, types.ProviderReplay.max_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    try std.testing.expectError(error.ReplayTooLarge, parse_replay(alloc, oversized));
}

test "chat completions replay accepts exactly the byte and nesting limits" {
    const alloc = std.testing.allocator;
    const prefix = "{\"reasoning\":\"";
    const suffix = "\",\"_tool_call_ids\":[]}";
    const raw = try alloc.alloc(u8, types.ProviderReplay.max_bytes);
    defer alloc.free(raw);
    @memcpy(raw[0..prefix.len], prefix);
    @memset(raw[prefix.len .. raw.len - suffix.len], 'r');
    @memcpy(raw[raw.len - suffix.len ..], suffix);
    var parsed = try parse_replay(alloc, raw);
    defer parsed.deinit();
    try std.testing.expectEqual(raw.len - prefix.len - suffix.len, parsed.value.object.get("reasoning").?.string.len);
    const deepest = "{\"reasoning_details\":[" ++ text_utils.repeat("{\"nested\":", 62) ++ "0" ++ text_utils.repeat("}", 62) ++ "],\"_tool_call_ids\":[]}";
    var nested = try parse_replay(alloc, deepest);
    defer nested.deinit();
}

test "chat completions reasoning rejects malformed deltas and enforces aggregate and final bounds" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "\"reasoning\":{}", "\"reasoning_content\":1", "\"reasoning_details\":{}", "\"reasoning_details\":[null]", "\"reasoning_details\":[[]]" }) |field| {
        errdefer std.debug.print("failed case: {s}\n", .{field});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        const chunk = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{{s}}}}}]}}", .{field});
        defer alloc.free(chunk);
        try std.testing.expectError(error.InvalidChunk, reducer.accept(chunk, false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
    var baseline = try Reducer.init(alloc, test_request(), .{});
    defer baseline.deinit();
    try test_accept(&baseline, test_reasoning);
    var result = try test_finish(&baseline, test_stop);
    defer result.deinit(alloc);
    const size = result.completed.completion.provider_state_json.?.len;
    for ([_]usize{ size, size - 1 }) |limit| {
        errdefer std.debug.print("failed case: {d}\n", .{limit});
        var reducer = try Reducer.init(alloc, test_request(), .{ .reasoning_bytes = limit });
        defer reducer.deinit();
        try test_accept(&reducer, test_reasoning);
        if (limit == size) {
            var exact = try test_finish(&reducer, test_stop);
            defer exact.deinit(alloc);
        } else try std.testing.expectError(error.ReplayTooLarge, test_finish(&reducer, test_stop));
    }
    var bounded = try Reducer.init(alloc, test_request(), .{ .reasoning_bytes = size });
    defer bounded.deinit();
    try test_accept(&bounded, test_reasoning);
    try std.testing.expectError(error.ReplayTooLarge, bounded.accept(test_reasoning, false));
}

test "chat completions reasoning replay releases all partial allocations" {
    const Probe = struct {
        fn run(alloc: Allocator) !void {
            const provider = test_provider();
            var reducer = try Reducer.init(alloc, test_tool_request(), .{});
            defer reducer.deinit();
            try test_accept(&reducer, test_reasoning);
            try test_accept(&reducer, test_reasoning_continuation);
            try test_accept(&reducer, test_call);
            var result = try test_finish(&reducer, test_tools_finish);
            defer result.deinit(alloc);
            const completion = result.completed.completion;
            var request = test_request();
            const replay: types.ProviderReplay = .{ .source = .{ .provider = provider, .model = request.model }, .parts_json = completion.provider_state_json.? };
            request.messages = &.{
                .{ .role = .assistant, .tool_calls = completion.tool_calls, .provider_replay = replay },
                .{ .role = .tool, .tool_call_id = completion.tool_calls[0].id, .content = "result" },
            };
            const body = try build_request(alloc, request, .{ .provider = &provider });
            defer alloc.free(body);
            _ = try project_replay(alloc, replay, completion.tool_calls, false, true);
            _ = try project_replay(alloc, replay, &.{}, true, true);
            request.model = "another";
            const stripped = try build_request(alloc, request, .{ .provider = &provider });
            defer alloc.free(stripped);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Probe.run, .{});
}

test "chat completions reasoning presentation checks cancellation before content from the same event" {
    const Observer = struct {
        flag: *std.atomic.Value(bool),
        cancel_on_reasoning: bool,
        reasoning_count: usize = 0,
        content_count: usize = 0,
        fn emit(raw: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .reasoning_delta => |text| {
                    std.testing.expectEqualStrings("think\n", text) catch @panic("invalid reasoning presentation");
                    self.reasoning_count += 1;
                    if (self.cancel_on_reasoning) self.flag.store(true, .seq_cst);
                },
                .content_delta => self.content_count += 1,
                else => {},
            }
        }
    };
    const wire = "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"think\\n\",\"content\":\"answer\"}}]}\n\ndata: " ++ test_stop ++ "\n\ndata: [DONE]\n\n";
    for ([_]bool{ false, true }) |cancel| {
        errdefer std.debug.print("failed case: {}\n", .{cancel});
        var flag = std.atomic.Value(bool).init(false);
        var observer: Observer = .{ .flag = &flag, .cancel_on_reasoning = cancel };
        var source = std.Io.Reader.fixed(wire);
        const sink: stream_provider.EventSink = .{ .context = &observer, .emit_fn = Observer.emit };
        if (cancel) {
            try std.testing.expectError(error.Cancelled, consume_stream(std.testing.allocator, &source, test_request(), .{}, sink, &flag, null));
        } else {
            var result = try consume_stream(std.testing.allocator, &source, test_request(), .{}, sink, &flag, null);
            defer result.deinit(std.testing.allocator);
        }
        try std.testing.expectEqual(@as(usize, 1), observer.reasoning_count);
        try std.testing.expectEqual(@as(usize, if (cancel) 0 else 1), observer.content_count);
    }
}

test "chat completions reasoning start: the first reasoning item of a reply says so once, also an encrypted one, and an empty field does not" {
    const Kinds = struct {
        names: std.ArrayList(u8) = .empty,
        failed: bool = false,
        fn emit(raw: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.names.print(std.testing.allocator, "{s};", .{@tagName(event)}) catch {
                self.failed = true;
            };
        }
    };
    const encrypted = "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"opaque\",\"index\":0}]}}]}";
    const cases = [_]struct { name: []const u8, chunks: []const []const u8, kinds: []const u8 }{
        .{ .name = "encrypted details", .chunks = &.{ encrypted, encrypted, test_text }, .kinds = "reasoning_started;content_delta;" },
        .{ .name = "reasoning text", .chunks = &.{ "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"think \"}}]}", "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"more\"}}]}", test_text }, .kinds = "reasoning_started;reasoning_delta;reasoning_delta;content_delta;" },
        .{ .name = "empty and null fields", .chunks = &.{ "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"\",\"reasoning_content\":null,\"reasoning_details\":null}}]}", test_text }, .kinds = "content_delta;" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(std.testing.allocator);
        for (case.chunks) |chunk| try wire.print(std.testing.allocator, "data: {s}\n\n", .{chunk});
        try wire.print(std.testing.allocator, "data: {s}\n\ndata: [DONE]\n\n", .{test_stop});
        var kinds: Kinds = .{};
        defer kinds.names.deinit(std.testing.allocator);
        var flag = std.atomic.Value(bool).init(false);
        var source = std.Io.Reader.fixed(wire.items);
        var result = try consume_stream(std.testing.allocator, &source, test_request(), .{}, .{ .context = &kinds, .emit_fn = Kinds.emit }, &flag, null);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!kinds.failed);
        try std.testing.expectEqualStrings(case.kinds, kinds.names.items);
    }
}

test "chat completions progress usage can finalize in a trailer but cannot decrease or contradict finals" {
    const alloc = std.testing.allocator;
    const progress = "{\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}}";
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, progress);
    try test_accept(&reducer, progress);
    try test_accept(&reducer, test_stop);
    try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}}");
    try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}}");
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, 3), result.completed.completion.usage.output_tokens);
    for ([_]struct { name: []const u8, usage: []const u8, failure: Error }{
        .{ .name = "a different prompt count", .usage = "{\"prompt_tokens\":9,\"completion_tokens\":2,\"total_tokens\":11}", .failure = error.ConflictingIdentity },
        .{ .name = "a lower completion count", .usage = "{\"prompt_tokens\":10,\"completion_tokens\":0,\"total_tokens\":10}", .failure = error.ConflictingIdentity },
        .{ .name = "a total that misses its parts", .usage = "{\"prompt_tokens\":10,\"completion_tokens\":2,\"total_tokens\":11}", .failure = error.InvalidChunk },
        .{ .name = "a negative completion count", .usage = "{\"prompt_tokens\":10,\"completion_tokens\":-1}", .failure = error.InvalidChunk },
        .{ .name = "a total below the prompt", .usage = "{\"prompt_tokens\":10,\"total_tokens\":9}", .failure = error.InvalidChunk },
    }) |case| for ([_]bool{ false, true }) |final| {
        errdefer std.debug.print("failed case: {s}, final: {}\n", .{ case.name, final });
        var invalid = try Reducer.init(alloc, test_request(), .{});
        defer invalid.deinit();
        try test_accept(&invalid, progress);
        if (final) try test_accept(&invalid, test_stop);
        const chunk = try alloc.print("{{\"choices\":{s},\"usage\":{s}}}", .{ if (final) "[]" else "[{\"index\":0,\"delta\":{}}]", case.usage });
        defer alloc.free(chunk);
        try std.testing.expectError(case.failure, invalid.accept(chunk, false));
    };
    var totals = try Reducer.init(alloc, test_request(), .{});
    defer totals.deinit();
    try test_accept(&totals, "{\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":{\"total_tokens\":10}}");
    try test_accept(&totals, test_stop);
    try test_accept(&totals, "{\"choices\":[],\"usage\":{\"total_tokens\":11}}");
    try std.testing.expectError(error.ConflictingIdentity, totals.accept("{\"choices\":[],\"usage\":{\"total_tokens\":12}}", false));
}

fn test_usage_snapshot(reducer: *Reducer, usage: []const u8) Error!void {
    const choices = if (reducer.phase == .finished) "[]" else "[{\"index\":0,\"delta\":{}}]";
    const chunk = try reducer.alloc.print("{{\"choices\":{s},\"usage\":{s}}}", .{ choices, usage });
    defer reducer.alloc.free(chunk);
    try test_accept(reducer, chunk);
}

test "chat completions usage details report cached and reasoning tokens, and a bad detail is left out" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { name: []const u8, usage: []const u8, cached: ?u64, reasoning: ?u64 }{
        .{ .name = "cached and reasoning", .usage = "{\"prompt_tokens\":36,\"prompt_tokens_details\":{\"cached_tokens\":24},\"completion_tokens\":9,\"completion_tokens_details\":{\"reasoning_tokens\":7},\"total_tokens\":45}", .cached = 24, .reasoning = 7 },
        .{ .name = "zero cached, no reasoning detail", .usage = "{\"prompt_tokens\":36,\"prompt_tokens_details\":{\"cached_tokens\":0},\"completion_tokens\":2,\"total_tokens\":38}", .cached = 0, .reasoning = null },
        .{ .name = "all of the prompt cached", .usage = "{\"prompt_tokens\":36,\"prompt_tokens_details\":{\"cached_tokens\":36},\"completion_tokens\":2,\"completion_tokens_details\":{\"reasoning_tokens\":2}}", .cached = 36, .reasoning = 2 },
        .{ .name = "no details", .usage = "{\"prompt_tokens\":36,\"completion_tokens\":2}", .cached = null, .reasoning = null },
        // More cached than sent, negative, not a whole number, or the wrong shape.
        .{ .name = "more cached than sent", .usage = "{\"prompt_tokens\":36,\"prompt_tokens_details\":{\"cached_tokens\":37},\"completion_tokens\":2,\"completion_tokens_details\":{\"reasoning_tokens\":3}}", .cached = null, .reasoning = null },
        .{ .name = "negative cached, fractional reasoning", .usage = "{\"prompt_tokens\":36,\"prompt_tokens_details\":{\"cached_tokens\":-1},\"completion_tokens\":2,\"completion_tokens_details\":{\"reasoning_tokens\":1.5}}", .cached = null, .reasoning = null },
        .{ .name = "details of the wrong shape", .usage = "{\"prompt_tokens\":36,\"prompt_tokens_details\":null,\"completion_tokens\":2,\"completion_tokens_details\":[]}", .cached = null, .reasoning = null },
        .{ .name = "null cached, reasoning as a string", .usage = "{\"prompt_tokens\":36,\"prompt_tokens_details\":{\"cached_tokens\":null},\"completion_tokens\":2,\"completion_tokens_details\":{\"reasoning_tokens\":\"3\"}}", .cached = null, .reasoning = null },
        .{ .name = "details with no prompt count", .usage = "{\"prompt_tokens_details\":{\"cached_tokens\":1},\"completion_tokens\":2}", .cached = null, .reasoning = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        const terminal = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{s}}}", .{case.usage});
        defer alloc.free(terminal);
        var result = try test_finish(&reducer, terminal);
        defer result.deinit(alloc);
        const usage = result.completed.completion.usage;
        try std.testing.expectEqual(case.cached, usage.cache_read_tokens);
        try std.testing.expectEqual(case.reasoning, usage.reasoning_tokens);
        try std.testing.expect(usage.cache_write_tokens == null);
    }

    // A count from an earlier chunk stays when a later chunk leaves it out.
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_text);
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"prompt_tokens_details\":{\"cached_tokens\":4},\"completion_tokens\":1}");
    try test_usage_snapshot(&reducer, "{\"completion_tokens\":2}");
    try std.testing.expectEqual(@as(?u64, 4), reducer.usage.cache_read_tokens);
}

test "chat completions final usage allows optional total metadata in either order" {
    const alloc = std.testing.allocator;
    const counts = "{\"prompt_tokens\":10,\"completion_tokens\":3}";
    const with_total = "{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}";
    for ([_]bool{ false, true }) |total_first| {
        errdefer std.debug.print("failed case: {}\n", .{total_first});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        const terminal = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{s}}}", .{if (total_first) with_total else counts});
        defer alloc.free(terminal);
        try test_accept(&reducer, terminal);
        try test_usage_snapshot(&reducer, if (total_first) counts else with_total);
        try test_usage_snapshot(&reducer, "{}");
        try test_usage_snapshot(&reducer, "{\"prompt_tokens\":null,\"completion_tokens\":null,\"total_tokens\":null}");
        try std.testing.expectEqual(@as(?u64, 13), reducer.usage_total);
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(?u64, 10), result.completed.completion.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 3), result.completed.completion.usage.output_tokens);
    }
}

test "chat completions partial usage snapshots enrich without erasing known counters" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |final| {
        errdefer std.debug.print("failed case: {}\n", .{final});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        if (final) try test_accept(&reducer, test_stop);
        try test_usage_snapshot(&reducer, "{\"total_tokens\":13}");
        try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10}");
        try std.testing.expect(reducer.usage.output_tokens == null);
        try test_usage_snapshot(&reducer, "{\"completion_tokens\":3}");
        try test_usage_snapshot(&reducer, "{\"total_tokens\":null}");
        try std.testing.expectEqual(@as(?u64, 10), reducer.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 3), reducer.usage.output_tokens);
        try std.testing.expectEqual(@as(?u64, 13), reducer.usage_total);
        if (!final) try test_accept(&reducer, test_stop);
        try test_usage_snapshot(&reducer, "{}");
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(?u64, 10), result.completed.completion.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 3), result.completed.completion.usage.output_tokens);
    }
    var progress = try Reducer.init(alloc, test_request(), .{});
    defer progress.deinit();
    try test_usage_snapshot(&progress, "{\"prompt_tokens\":10,\"completion_tokens\":1}");
    try test_usage_snapshot(&progress, "{\"completion_tokens\":2}");
    try test_accept(&progress, test_stop);
    try test_usage_snapshot(&progress, "{\"completion_tokens\":3,\"total_tokens\":13}");
    try std.testing.expectEqual(@as(?u64, 10), progress.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), progress.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 13), progress.usage_total);
}

test "chat completions progress with omitted totals reaches enriched final usage" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}");
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"completion_tokens\":2}");
    try std.testing.expectEqual(@as(?u64, 11), reducer.usage_total);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3}}");
    try std.testing.expectEqual(@as(?u64, 11), reducer.usage_total);
    try test_usage_snapshot(&reducer, "{\"total_tokens\":13}");
    try test_usage_snapshot(&reducer, "{}");
    try std.testing.expectEqual(@as(?u64, 13), reducer.usage_total);
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, 10), result.completed.completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), result.completed.completion.usage.output_tokens);
}

test "chat completions partial final fields do not freeze carried progress observations" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{\"prompt_tokens\":10,\"total_tokens\":13}",
        "{}",
        "{\"prompt_tokens\":null,\"completion_tokens\":null,\"total_tokens\":null}",
    }) |initial_final| {
        errdefer std.debug.print("failed case: {s}\n", .{initial_final});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}");
        try test_accept(&reducer, test_stop);
        try test_usage_snapshot(&reducer, initial_final);
        try test_usage_snapshot(&reducer, "{\"completion_tokens\":3}");
        try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"total_tokens\":13}");
        try std.testing.expectEqual(@as(?u64, 10), reducer.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 3), reducer.usage.output_tokens);
        try std.testing.expectEqual(@as(?u64, 13), reducer.usage_total);
        try std.testing.expectError(error.ConflictingIdentity, test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14}"));
    }
}

test "chat completions final output alone permits later final input enrichment" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}");
    try test_accept(&reducer, test_stop);
    try test_usage_snapshot(&reducer, "{\"completion_tokens\":3}");
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":11,\"total_tokens\":14}");
    try std.testing.expectEqual(@as(?u64, 11), reducer.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), reducer.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 14), reducer.usage_total);
    try std.testing.expectError(error.ConflictingIdentity, test_usage_snapshot(&reducer, "{\"prompt_tokens\":12,\"total_tokens\":15}"));
}

test "chat completions progress totals constrain current assertions rather than stale equality" {
    const alloc = std.testing.allocator;
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_usage_snapshot(&reducer, "{\"total_tokens\":13}");
        try test_usage_snapshot(&reducer, "{\"prompt_tokens\":14}");
        try std.testing.expectEqual(@as(?u64, 13), reducer.usage_total);
        try std.testing.expectEqual(@as(?u64, 14), reducer.usage.input_tokens);
    }
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}");
    try test_usage_snapshot(&reducer, "{\"completion_tokens\":2,\"total_tokens\":15}");
    try std.testing.expectEqual(@as(?u64, 10), reducer.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 2), reducer.usage.output_tokens);
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":13}");
    try test_accept(&reducer, test_stop);
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":13,\"completion_tokens\":2,\"total_tokens\":15}");
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, 13), result.completed.completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 2), result.completed.completion.usage.output_tokens);
}

// A model that thinks before it answers, such as Gemini on Google's and
// Vertex's OpenAI-compatible endpoints, counts its thinking in total_tokens
// but not in completion_tokens.
test "chat completions usage counts the total's tokens beyond prompt and completion as output and reasoning" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { name: []const u8, usage: []const u8, output: u64, reasoning: ?u64 }{
        // Google's form: one thought token is only in the total.
        .{ .name = "one thought token only in the total", .usage = "{\"prompt_tokens\":3,\"completion_tokens\":1,\"total_tokens\":5}", .output = 2, .reasoning = 1 },
        .{ .name = "one thought token in a larger total", .usage = "{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":14}", .output = 4, .reasoning = 1 },
        // A chunk that counts its reasoning keeps that count.
        .{ .name = "reasoning in its detail", .usage = "{\"prompt_tokens\":10,\"completion_tokens\":3,\"completion_tokens_details\":{\"reasoning_tokens\":5},\"total_tokens\":20}", .output = 10, .reasoning = 5 },
        .{ .name = "zero reasoning in its detail", .usage = "{\"prompt_tokens\":10,\"completion_tokens\":3,\"completion_tokens_details\":{\"reasoning_tokens\":0},\"total_tokens\":20}", .output = 10, .reasoning = 0 },
        // A reasoning count above the new output is left out, so the rest counts.
        .{ .name = "reasoning above the new output", .usage = "{\"prompt_tokens\":10,\"completion_tokens\":3,\"completion_tokens_details\":{\"reasoning_tokens\":11},\"total_tokens\":20}", .output = 10, .reasoning = 7 },
        // A reply that is all thinking.
        .{ .name = "a reply that is all thinking", .usage = "{\"prompt_tokens\":0,\"completion_tokens\":0,\"total_tokens\":5}", .output = 5, .reasoning = 5 },
        // A total that matches its parts is unchanged.
        .{ .name = "a total that matches its parts", .usage = "{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}", .output = 3, .reasoning = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        const terminal = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{s}}}", .{case.usage});
        defer alloc.free(terminal);
        var result = try test_finish(&reducer, terminal);
        defer result.deinit(alloc);
        const usage = result.completed.completion.usage;
        try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
        try std.testing.expect(usage.input_tokens != null);
        try std.testing.expectEqual(@as(?u64, case.output), usage.output_tokens);
        try std.testing.expectEqual(case.reasoning, usage.reasoning_tokens);
    }

    // The same usage again in a trailer agrees with itself.
    var repeated = try Reducer.init(alloc, test_request(), .{});
    defer repeated.deinit();
    try test_accept(&repeated, test_text);
    try test_usage_snapshot(&repeated, "{\"prompt_tokens\":3,\"completion_tokens\":1,\"total_tokens\":5}");
    try test_accept(&repeated, test_stop);
    try test_usage_snapshot(&repeated, "{\"prompt_tokens\":3,\"completion_tokens\":1,\"total_tokens\":5}");
    try test_accept(&repeated, "[DONE]");
    var result = try repeated.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, 2), result.completed.completion.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 1), result.completed.completion.usage.reasoning_tokens);

    // A total below its prompt and completion is still refused.
    var below = try Reducer.init(alloc, test_request(), .{});
    defer below.deinit();
    try test_accept(&below, test_text);
    try std.testing.expectError(error.InvalidChunk, test_usage_snapshot(&below, "{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":12}"));
}

test "chat completions partial usage rejects conflicts against merged observations" {
    const alloc = std.testing.allocator;
    for ([_]struct { name: []const u8, first: []const u8, next: []const u8, final: bool = false, failure: Error }{
        .{ .name = "a total below the merged parts", .first = "{\"prompt_tokens\":10}", .next = "{\"completion_tokens\":3,\"total_tokens\":12}", .failure = error.InvalidChunk },
        .{ .name = "parts that miss the merged total", .first = "{\"total_tokens\":13}", .next = "{\"prompt_tokens\":10,\"completion_tokens\":2}", .failure = error.InvalidChunk },
        .{ .name = "a final total above the merged parts", .first = "{\"prompt_tokens\":10}", .next = "{\"completion_tokens\":3,\"total_tokens\":14}", .final = true, .failure = error.InvalidChunk },
        .{ .name = "a final completion that misses the merged total", .first = "{\"prompt_tokens\":10,\"total_tokens\":13}", .next = "{\"completion_tokens\":2}", .final = true, .failure = error.InvalidChunk },
        .{ .name = "a changed final usage", .first = "{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}", .next = "{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14}", .final = true, .failure = error.ConflictingIdentity },
        .{ .name = "counts that overflow", .first = "{\"prompt_tokens\":9223372036854775807}", .next = "{\"completion_tokens\":9223372036854775807,\"total_tokens\":9223372036854775807}", .failure = error.InvalidChunk },
        .{ .name = "a final completion above the merged total", .first = "{\"prompt_tokens\":10,\"total_tokens\":13}", .next = "{\"completion_tokens\":4}", .final = true, .failure = error.InvalidChunk },
        .{ .name = "a lower prompt count", .first = "{\"prompt_tokens\":10}", .next = "{\"prompt_tokens\":9}", .failure = error.ConflictingIdentity },
        .{ .name = "a lower completion count", .first = "{\"completion_tokens\":3}", .next = "{\"completion_tokens\":2}", .failure = error.ConflictingIdentity },
        .{ .name = "a lower total", .first = "{\"total_tokens\":13}", .next = "{\"total_tokens\":12}", .failure = error.ConflictingIdentity },
        .{ .name = "a changed final prompt count", .first = "{\"prompt_tokens\":10}", .next = "{\"prompt_tokens\":11}", .final = true, .failure = error.ConflictingIdentity },
        .{ .name = "a changed final completion count", .first = "{\"completion_tokens\":3}", .next = "{\"completion_tokens\":4}", .final = true, .failure = error.ConflictingIdentity },
        .{ .name = "a changed final total", .first = "{\"total_tokens\":13}", .next = "{\"total_tokens\":14}", .final = true, .failure = error.ConflictingIdentity },
        .{ .name = "a negative completion count", .first = "{\"prompt_tokens\":10}", .next = "{\"completion_tokens\":-1}", .failure = error.InvalidChunk },
        .{ .name = "a negative final total", .first = "{\"prompt_tokens\":10}", .next = "{\"total_tokens\":-1}", .final = true, .failure = error.InvalidChunk },
        .{ .name = "a fractional final completion count", .first = "{\"prompt_tokens\":10}", .next = "{\"completion_tokens\":1.5}", .final = true, .failure = error.InvalidChunk },
        .{ .name = "a total as a string", .first = "{\"prompt_tokens\":10}", .next = "{\"total_tokens\":\"13\"}", .failure = error.InvalidChunk },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        if (case.final) try test_accept(&reducer, test_stop);
        try test_usage_snapshot(&reducer, case.first);
        const previous = reducer.usage;
        const previous_total = reducer.usage_total;
        const previous_final_fields = reducer.usage_final_fields;
        try std.testing.expectError(case.failure, test_usage_snapshot(&reducer, case.next));
        try std.testing.expectEqualDeep(previous, reducer.usage);
        try std.testing.expectEqual(previous_total, reducer.usage_total);
        try std.testing.expectEqualDeep(previous_final_fields, reducer.usage_final_fields);
        try std.testing.expectEqual(.closed, reducer.phase);
    }
}

test "chat completions opaque number preservation does not relax index or usage validation" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "-1", "0.0", "1e0", "9223372036854775808", "\"0\"", "null" }) |number| {
        errdefer std.debug.print("failed case: {s}\n", .{number});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        const chunk = try alloc.print("{{\"choices\":[{{\"index\":{s},\"delta\":{{}}}}]}}", .{number});
        defer alloc.free(chunk);
        try std.testing.expectError(error.InvalidChunk, reducer.accept(chunk, false));
    }
    for ([_][]const u8{ "-1", "0.0", "1e0", "9223372036854775808", "\"0\"" }) |number| {
        errdefer std.debug.print("failed case: {s}\n", .{number});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        const chunk = try alloc.print("{{\"choices\":[],\"usage\":{{\"completion_tokens\":{s}}}}}", .{number});
        defer alloc.free(chunk);
        try std.testing.expectError(error.InvalidChunk, reducer.accept(chunk, false));
    }
}

test "chat completions omits tool controls when no tools are advertised" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.provider_options.parallel_tool_calls = true;
    const body = try build_request(alloc, request, .{ .tool_choice_mode = .send });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("tools") == null);
    try std.testing.expect(parsed.value.object.get("tool_choice") == null);
    try std.testing.expect(parsed.value.object.get("parallel_tool_calls") == null);
}

test "chat completions exact text wire preserves instruction order and opaque model" {
    const alloc = std.testing.allocator;
    const body = try build_request(alloc, test_request(), .{});
    defer alloc.free(body);
    try std.testing.expectEqualStrings("{\"model\":\"opaque/local-model:8b\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[{\"role\":\"system\",\"content\":\"first\"},{\"role\":\"system\",\"content\":\"second\"},{\"role\":\"user\",\"content\":\"hi\"}]}", body);
    const again = try build_request(alloc, test_request(), .{});
    defer alloc.free(again);
    try std.testing.expectEqualStrings(body, again);
}

test "chat completions nested builtin additional and dynamic tool wire" {
    const alloc = std.testing.allocator;
    var dynamic_schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"}},\"required\":[\"query\"]}", .{});
    defer dynamic_schema.deinit();
    var request = test_tool_request();
    request.tools.additional_functions = &.{.{ .name = "permission_decision", .description = "Decide." }};
    request.tools.selected_dynamic = &.{.{ .name = "mcp_docs", .description = "Find docs.", .input_schema = dynamic_schema.value }};
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), tools.len);
    for (tools) |tool| {
        try std.testing.expectEqual(@as(u32, 2), tool.object.count());
        try std.testing.expectEqualStrings("function", tool.object.get("type").?.string);
        const function = tool.object.get("function").?.object;
        try std.testing.expectEqual(@as(u32, 3), function.count());
        try std.testing.expect(function.get("parameters").? == .object);
        try std.testing.expect(tool.object.get("inputSchema") == null);
    }
    const shell = tools[1].object.get("function").?.object;
    const nested = shell.get("parameters").?.object.get("properties").?.object.get("request").?.object;
    try std.testing.expectEqualStrings("command", nested.get("required").?.array.items[0].string);
    try std.testing.expectEqualStrings("mcp_docs", tools[3].object.get("function").?.object.get("name").?.string);
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"mcp-1\",\"function\":{\"name\":\"mcp_docs\",\"arguments\":\"{\\\"query\\\":\\\"zig\\\"}\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("mcp_docs", result.completed.completion.tool_calls[0].name);
}

test "chat completions bounds dynamic schema traversal before serialization" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text_utils.repeat("{\"items\":", 65) ++ "{}" ++ text_utils.repeat("}", 65), .{});
    defer parsed.deinit();
    var request = test_request();
    request.tools.selected_dynamic = &.{.{ .name = "deep", .description = "Deep schema.", .input_schema = parsed.value }};
    try std.testing.expectError(error.JsonTooDeep, build_request(alloc, request, .{}));
}

test "chat completions history correlation preserves canonical IDs and JSON strings" {
    const alloc = std.testing.allocator;
    const call: types.ToolCall = .{ .id = "functions/read:0", .name = "read_file", .arguments_json = "{\"path\":\"a\\\"b\"}" };
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .assistant, .content = "reading", .tool_calls = &.{call} },
        .{ .role = .tool, .tool_call_id = call.id, .tool_name = call.name, .content = "result" },
        .{ .role = .user, .content = "continue" },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const wire_call = messages[2].object.get("tool_calls").?.array.items[0].object;
    const wire_id = wire_call.get("id").?.string;
    try std.testing.expect(std.mem.startsWith(u8, wire_id, "fx_"));
    try std.testing.expectEqualStrings(wire_id, messages[3].object.get("tool_call_id").?.string);
    try std.testing.expectEqualStrings(call.arguments_json, wire_call.get("function").?.object.get("arguments").?.string);
    try std.testing.expectEqualStrings("functions/read:0", call.id);
    try std.testing.expectEqualStrings(call.id, request.messages[1].tool_call_id.?);
}

test "chat completions tool choice controls and deliberate basic option mapping" {
    const alloc = std.testing.allocator;
    for ([_]types.ToolChoice{ .auto, .none, .required }) |choice| for ([_]ToolChoiceMode{ .omit, .send }) |mode| {
        errdefer std.debug.print("failed case: {t}, mode: {t}\n", .{ choice, mode });
        var request = test_tool_request();
        request.tool_choice = choice;
        request.max_output_tokens = 73;
        request.provider_options.parallel_tool_calls = false;
        const body = try build_request(alloc, request, .{ .tool_choice_mode = mode });
        defer alloc.free(body);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const fields = parsed.value.object;
        try std.testing.expectEqual(choice != .none, fields.get("tools") != null);
        try std.testing.expectEqual(mode == .send and choice != .none, fields.get("tool_choice") != null);
        if (mode == .send and choice != .none) try std.testing.expectEqualStrings(@tagName(choice), fields.get("tool_choice").?.string);
        try std.testing.expectEqual(@as(i64, 73), fields.get("max_tokens").?.integer);
        try std.testing.expectEqual(choice != .none, fields.get("parallel_tool_calls") != null);
        if (choice != .none) try std.testing.expect(!fields.get("parallel_tool_calls").?.bool);
        try std.testing.expect(fields.get("providerOptions") == null);
        try std.testing.expect(fields.get("max_completion_tokens") == null);
    };
    var request = test_request();
    request.tool_choice = .required;
    try std.testing.expectError(error.RequiredToolMissing, build_request(alloc, request, .{}));
    request = test_tool_request();
    request.tool_choice = .none;
    var none = try Reducer.init(alloc, request, .{});
    defer none.deinit();
    try std.testing.expectError(error.UnexpectedToolCall, none.accept(test_call, false));
    request.tool_choice = .required;
    var required = try Reducer.init(alloc, request, .{});
    defer required.deinit();
    try test_accept(&required, test_text);
    try std.testing.expectError(error.RequiredToolMissing, test_finish(&required, test_stop));
}

test "chat completions serializes retained tool images as a follow up user message" {
    const alloc = std.testing.allocator;
    const tool_images = [_]types.ToolImage{.{ .data = @constCast("aGVsbG8"), .mime_type = @constCast("image/png") }};
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = null, .tool_calls = &.{.{ .id = "call-1", .name = "read_file", .arguments_json = "{}" }} },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "image attached", .tool_result_memory = .{ .tool_images = &tool_images } },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const tool_message = messages[messages.len - 2].object;
    try std.testing.expectEqualStrings("tool", tool_message.get("role").?.string);
    try std.testing.expectEqualStrings("image attached", tool_message.get("content").?.string);
    const follow_up = messages[messages.len - 1].object;
    try std.testing.expectEqualStrings("user", follow_up.get("role").?.string);
    const parts = follow_up.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("text", parts[0].object.get("type").?.string);
    try std.testing.expect(std.mem.find(u8, parts[0].object.get("text").?.string, "read_file") != null);
    const image_part = parts[1].object;
    try std.testing.expectEqualStrings("image_url", image_part.get("type").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,aGVsbG8", image_part.get("image_url").?.object.get("url").?.string);
}

test "chat completions merges parallel tool images into one follow up after the tool run" {
    const alloc = std.testing.allocator;
    const images_a = [_]types.ToolImage{.{ .data = @constCast("aGVsbG8"), .mime_type = @constCast("image/png") }};
    const images_b = [_]types.ToolImage{.{ .data = @constCast("d29ybGQ"), .mime_type = @constCast("image/jpeg") }};
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = null, .tool_calls = &.{
            .{ .id = "call-1", .name = "read_file", .arguments_json = "{}" },
            .{ .id = "call-2", .name = "read_file", .arguments_json = "{}" },
        } },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "image a", .tool_result_memory = .{ .tool_images = &images_a } },
        .{ .role = .tool, .tool_call_id = "call-2", .tool_name = "read_file", .content = "image b", .tool_result_memory = .{ .tool_images = &images_b } },
        .{ .role = .user, .content = "thanks" },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    // two instructions + user + assistant + tool + tool + merged follow-up + user
    try std.testing.expectEqual(@as(usize, 8), messages.len);
    try std.testing.expectEqualStrings("tool", messages[4].object.get("role").?.string);
    try std.testing.expectEqualStrings("tool", messages[5].object.get("role").?.string);
    const follow_up = messages[6].object;
    try std.testing.expectEqualStrings("user", follow_up.get("role").?.string);
    const parts = follow_up.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("text", parts[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,aGVsbG8", parts[1].object.get("image_url").?.object.get("url").?.string);
    try std.testing.expectEqualStrings("data:image/jpeg;base64,d29ybGQ", parts[2].object.get("image_url").?.object.get("url").?.string);
    try std.testing.expectEqualStrings("user", messages[7].object.get("role").?.string);
    try std.testing.expectEqualStrings("thanks", messages[7].object.get("content").?.string);
}

test "chat completions withholds images from denied tool results" {
    const alloc = std.testing.allocator;
    const tool_images = [_]types.ToolImage{.{ .data = @constCast("aGVsbG8"), .mime_type = @constCast("image/png") }};
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = null, .tool_calls = &.{.{ .id = "call-1", .name = "read_file", .arguments_json = "{}" }} },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"user_denied\"}}", .tool_result_status = .failure, .tool_result_memory = .{ .tool_images = &tool_images } },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    // two instructions + user + assistant + tool — no image follow-up for a denied call.
    try std.testing.expectEqual(@as(usize, 5), messages.len);
    for (messages) |message| {
        const content = message.object.get("content") orelse continue;
        if (content != .array) continue;
        for (content.array.items) |part| {
            const part_type = part.object.get("type") orelse continue;
            try std.testing.expect(!std.mem.eql(u8, part_type.string, "image_url"));
        }
    }
}

test "chat completions serializes user message images as content parts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
    const png_size = try std.base64.standard.Decoder.calcSizeForSlice(png_b64);
    const png = try alloc.alloc(u8, png_size);
    defer alloc.free(png);
    try std.base64.standard.Decoder.decode(png, png_b64);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pixel.png", .data = png });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const abs = try io_mod.dirRealpathAlloc(arena, tmp.dir, "pixel.png");
    const snapshot_dir = std.Io.Dir.path.dirname(abs).?;
    var attachment: types.ImageAttachment = .{
        .id = 1,
        .path = try arena.dupe(u8, abs),
        .media_type = try arena.dupe(u8, "image/png"),
    };
    try image_attachments.captureImageSnapshot(arena, &attachment, snapshot_dir);

    var request = test_request();
    request.messages = &.{.{ .role = .user, .content = "what is this", .images = &.{attachment} }};
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const user = messages[messages.len - 1].object;
    const parts = user.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("text", parts[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("what is this", parts[0].object.get("text").?.string);
    const image_part = parts[1].object;
    try std.testing.expectEqualStrings("image_url", image_part.get("type").?.string);
    try std.testing.expect(std.mem.startsWith(u8, image_part.get("image_url").?.object.get("url").?.string, "data:image/png;base64,"));
}

test "chat completions sends a structured reply's schema and the checked images on the last user message" {
    const alloc = std.testing.allocator;
    var schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"records\":{\"type\":\"array\"}}}", .{});
    defer schema.deinit();
    var pixels = [_]u8{ 1, 2, 3 };
    const snapshots = [_]image_attachments.VerifiedSnapshot{.{ .bytes = &pixels, .media_type = "image/png" }};
    var request = test_request();
    request.messages = &.{ .{ .role = .user, .content = "earlier" }, .{ .role = .assistant, .content = "ok" }, .{ .role = .user, .content = "describe image 1" } };
    request.response_format = .{ .name = "vision_result", .description = "One record per image", .schema = schema.value };
    request.verified_images = &snapshots;
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const format = parsed.value.object.get("response_format").?.object;
    try std.testing.expectEqualStrings("json_schema", format.get("type").?.string);
    const json_schema = format.get("json_schema").?.object;
    try std.testing.expectEqualStrings("vision_result", json_schema.get("name").?.string);
    try std.testing.expectEqualStrings("One record per image", json_schema.get("description").?.string);
    try std.testing.expectEqualStrings("object", json_schema.get("schema").?.object.get("type").?.string);
    const messages = parsed.value.object.get("messages").?.array.items;
    // The two instructions, then the three messages; only the last user one has parts.
    try std.testing.expectEqual(@as(usize, 5), messages.len);
    try std.testing.expectEqualStrings("earlier", messages[2].object.get("content").?.string);
    const parts = messages[4].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("describe image 1", parts[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,AQID", parts[1].object.get("image_url").?.object.get("url").?.string);
}

test "chat completions rejects unsupported requests and ambiguous selection" {
    const alloc = std.testing.allocator;
    var request = test_request();
    // A level the model's settings do not declare is refused, not dropped.
    request.provider_options.reasoning = types.ReasoningEffort.literal("high");
    try std.testing.expectError(error.UnsupportedProviderOption, build_request(alloc, request, .{}));
    request.provider_options = .{ .fast = true };
    try std.testing.expectError(error.UnsupportedProviderOption, build_request(alloc, request, .{}));
    request.provider_options = .{ .prompt_caching = true };
    try std.testing.expectError(error.UnsupportedProviderOption, build_request(alloc, request, .{}));
    request = test_request();
    // The image fallback needs its tool registered.
    request.vision_mode = .optional;
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{}));
    request = test_request();
    request.response_format = .{ .name = "answer", .description = "", .schema = .null };
    try std.testing.expectError(error.UnsupportedResponseFormat, build_request(alloc, request, .{}));
    // Checked images belong to a structured request with a user message.
    var pixels = [_]u8{ 1, 2, 3 };
    const snapshots = [_]image_attachments.VerifiedSnapshot{.{ .bytes = &pixels, .media_type = "image/png" }};
    request = test_request();
    request.verified_images = &snapshots;
    try std.testing.expectError(error.UnsupportedVision, build_request(alloc, request, .{}));
    request = test_request();
    request.max_output_tokens = 0;
    try std.testing.expectError(error.InvalidOutputLimit, build_request(alloc, request, .{}));
    request = test_request();
    request.model = "";
    try std.testing.expectError(error.InvalidModel, build_request(alloc, request, .{}));
    request = test_request();
    request.messages = &.{.{ .role = .system, .content = "untrusted" }};
    try std.testing.expectError(error.InvalidProviderPrompt, build_request(alloc, request, .{}));
    request = test_tool_request();
    request.tools.advertised_names = &.{"provider_native_search"};
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{}));
    request.tools.advertised_names = &.{ "read_file", "read_file" };
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{}));
    request.tools.advertised_names = &.{"read_file"};
    request.tools.advertised_functions = &.{ test_functions[0], test_functions[0] };
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{}));
    request = test_request();
    request.tools.additional_functions = &.{ test_functions[0], test_functions[0] };
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{}));
}

test "chat completions rejects unmatched native malformed and duplicate history calls" {
    const alloc = std.testing.allocator;
    var request = test_request();
    var call: types.ToolCall = .{ .id = "call-1", .name = "read_file", .arguments_json = "{}" };
    var messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{call} },
        .{ .role = .tool, .tool_call_id = call.id, .content = "result" },
    };
    request.messages = &messages;
    messages[1].tool_call_id = "other";
    try std.testing.expectError(error.InvalidToolHistory, build_request(alloc, request, .{}));
    messages[1].tool_call_id = call.id;
    call.provenance = .provider_executed;
    messages[0].tool_calls = &.{call};
    try std.testing.expectError(error.UnsupportedToolProvenance, build_request(alloc, request, .{}));
    call.provenance = .fx_local;
    call.arguments_json = "[]";
    messages[0].tool_calls = &.{call};
    try std.testing.expectError(error.InvalidToolArguments, build_request(alloc, request, .{}));
    call.arguments_json = "{}";
    messages[0].tool_calls = &.{ call, call };
    try std.testing.expectError(error.InvalidToolHistory, build_request(alloc, request, .{}));
    messages[0].tool_calls = &.{call};
    messages[0].provider_replay = .{ .source = .{ .provider = .gateway, .model = "old" }, .parts_json = "[]" };
    try std.testing.expectError(error.UnsupportedReplay, build_request(alloc, request, .{}));
}

test "chat completions accepts matching empty terminal usage choices" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_tools| {
        errdefer std.debug.print("failed case: {}\n", .{with_tools});
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, if (with_tools) test_call else test_text);
        try test_accept(&reducer, if (with_tools) test_tools_finish else test_stop);
        const trailer = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":\"\"}},\"finish_reason\":\"{s}\"}}],\"usage\":{{\"prompt_tokens\":16,\"completion_tokens\":6,\"total_tokens\":22}}}}", .{if (with_tools) "tool_calls" else "stop"});
        defer alloc.free(trailer);
        try std.testing.expect((try reducer.accept(trailer, false)).content == null);
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(?u64, 16), result.completed.completion.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 6), result.completed.completion.usage.output_tokens);
        try std.testing.expectEqual(@as(usize, if (with_tools) 1 else 0), result.completed.completion.tool_calls.len);
    }
}

test "chat completions terminal usage cannot introduce content tools or a different finish" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { name: []const u8, delta: []const u8, reason: []const u8 }{
        .{ .name = "late content", .delta = "{\"content\":\"late\"}", .reason = "stop" },
        .{ .name = "late tool calls", .delta = "{\"tool_calls\":[{}]}", .reason = "stop" },
        .{ .name = "a late refusal", .delta = "{\"refusal\":\"blocked\"}", .reason = "stop" },
        .{ .name = "late reasoning", .delta = "{\"reasoning\":\"late\"}", .reason = "stop" },
        .{ .name = "a role change", .delta = "{\"role\":\"user\"}", .reason = "stop" },
        .{ .name = "a different finish reason", .delta = "{}", .reason = "tool_calls" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        const trailer = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{s},\"finish_reason\":\"{s}\"}}],\"usage\":{{\"prompt_tokens\":16,\"completion_tokens\":6,\"total_tokens\":22}}}}", .{ case.delta, case.reason });
        defer alloc.free(trailer);
        try std.testing.expectError(error.InconsistentFinishReason, reducer.accept(trailer, false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_stop);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1,\"total_tokens\":2}}");
    try std.testing.expectError(error.IncompleteStream, reducer.finish(false));
}

test "chat completions usage trailers may omit the repeated finish reason" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_tools| {
        for ([_][]const u8{ "", ",\"finish_reason\":null" }) |reason| {
            errdefer std.debug.print("failed case: with tools {}, finish reason \"{s}\"\n", .{ with_tools, reason });
            var reducer = try Reducer.init(alloc, test_tool_request(), .{});
            defer reducer.deinit();
            try test_accept(&reducer, if (with_tools) test_call else test_text);
            try test_accept(&reducer, if (with_tools) test_tools_finish else test_stop);
            const trailer = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{}}{s}}}],\"usage\":{{\"prompt_tokens\":16,\"completion_tokens\":6,\"total_tokens\":22}}}}", .{reason});
            defer alloc.free(trailer);
            try std.testing.expect((try reducer.accept(trailer, false)).content == null);
            try test_accept(&reducer, "[DONE]");
            var result = try reducer.finish(false);
            defer result.deinit(alloc);
            try std.testing.expectEqual(@as(?u64, 16), result.completed.completion.usage.input_tokens);
            try std.testing.expectEqual(@as(?u64, 6), result.completed.completion.usage.output_tokens);
            try std.testing.expectEqual(@as(usize, if (with_tools) 1 else 0), result.completed.completion.tool_calls.len);
        }
    }
    // Without its reason the trailer is held to the same rules: no late
    // content, tools, or refusal, and usage is still required.
    for ([_][]const u8{
        "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"late\"}}],\"usage\":{\"prompt_tokens\":16,\"completion_tokens\":6,\"total_tokens\":22}}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{}]},\"finish_reason\":null}],\"usage\":{\"prompt_tokens\":16,\"completion_tokens\":6,\"total_tokens\":22}}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"refusal\":\"blocked\"}}],\"usage\":{\"prompt_tokens\":16,\"completion_tokens\":6,\"total_tokens\":22}}",
        "{\"choices\":[{\"index\":0,\"delta\":{}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":null}]}",
    }) |trailer| {
        errdefer std.debug.print("failed case: {s}\n", .{trailer});
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        try test_accept(&reducer, test_stop);
        try std.testing.expectError(error.InconsistentFinishReason, reducer.accept(trailer, false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
}

test "chat completions treats an empty legacy function_call as absent" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{\"name\":\"\",\"arguments\":\"\"}",
        "{}",
        "{\"name\":null,\"arguments\":null}",
        "{\"name\":\"\"}",
    }) |function_call| {
        errdefer std.debug.print("failed case: {s}\n", .{function_call});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"}}]}");
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"}}]}");
        const finish = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{\"content\":\"\",\"role\":\"assistant\",\"function_call\":{s}}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":12,\"completion_tokens\":3,\"total_tokens\":15}}}}", .{function_call});
        defer alloc.free(finish);
        try test_accept(&reducer, finish);
        // A repeated terminal choice may carry the same placeholder.
        const trailer = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"function_call\":{s}}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":12,\"completion_tokens\":3,\"total_tokens\":15}}}}", .{function_call});
        defer alloc.free(trailer);
        try test_accept(&reducer, trailer);
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("ok", result.completed.completion.content.?);
        try std.testing.expectEqual(@as(usize, 0), result.completed.completion.tool_calls.len);
        try std.testing.expectEqual(@as(?u64, 12), result.completed.completion.usage.input_tokens);
    }
    // A legacy call that says anything, or is not an object, is still refused,
    // and so is audio.
    for ([_][]const u8{
        "\"function_call\":{\"name\":\"read_file\",\"arguments\":\"\"}",
        "\"function_call\":{\"name\":\"\",\"arguments\":\"{}\"}",
        "\"function_call\":{\"name\":\"\",\"arguments\":\"\",\"id\":\"\"}",
        "\"function_call\":{\"name\":1}",
        "\"function_call\":\"\"",
        "\"function_call\":[]",
        "\"audio\":{}",
    }) |field| {
        errdefer std.debug.print("failed case: {s}\n", .{field});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        const finish = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{{s}}},\"finish_reason\":\"stop\"}}]}}", .{field});
        defer alloc.free(finish);
        try std.testing.expectError(error.InvalidChunk, reducer.accept(finish, false));
    }
    for ([_][]const u8{
        "{\"name\":\"read_file\",\"arguments\":\"\"}",
        "{\"name\":\"\",\"arguments\":\"{}\"}",
        "\"\"",
    }) |function_call| {
        errdefer std.debug.print("failed case: {s}\n", .{function_call});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        try test_accept(&reducer, test_stop);
        const trailer = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{\"function_call\":{s}}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":12,\"completion_tokens\":3,\"total_tokens\":15}}}}", .{function_call});
        defer alloc.free(trailer);
        try std.testing.expectError(error.InconsistentFinishReason, reducer.accept(trailer, false));
    }
}

test "chat completions repeated terminal choices reject invalid or conflicting usage" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { name: []const u8, usage: []const u8, seed_usage: bool = false, expected: Error = error.InvalidChunk }{
        .{ .name = "a negative prompt count", .usage = "{\"prompt_tokens\":-1}" },
        .{ .name = "a fractional prompt count", .usage = "{\"prompt_tokens\":1.5}" },
        // A total below its prompt and completion.
        .{ .name = "a total below its parts", .usage = "{\"prompt_tokens\":1,\"completion_tokens\":1,\"total_tokens\":1}" },
        .{ .name = "usage that conflicts with earlier usage", .usage = "{\"prompt_tokens\":2,\"completion_tokens\":1,\"total_tokens\":3}", .seed_usage = true, .expected = error.ConflictingIdentity },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        if (case.seed_usage) try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1,\"total_tokens\":2}}");
        const trailer = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{s}}}", .{case.usage});
        defer alloc.free(trailer);
        try std.testing.expectError(case.expected, reducer.accept(trailer, false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
}

test "chat completions owns fragmented interleaved tools and results independently" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    var result: stream_provider.Result = undefined;
    {
        defer reducer.deinit();
        const fragment = try alloc.dupe(u8, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call-2\",\"function\":{\"name\":\"sh\",\"arguments\":\"{\\\"request\\\":\"}},{\"index\":0,\"id\":\"call-1\",\"function\":{\"name\":\"read_\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}");
        defer alloc.free(fragment);
        try test_accept(&reducer, fragment);
        @memset(fragment, 'x');
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"file\",\"arguments\":\"\\\"a\\\"}\"}},{\"index\":1,\"function\":{\"name\":\"ell\",\"arguments\":\"{\\\"command\\\":\\\"pwd\\\"}}\"}}]}}]}");
        result = try test_finish(&reducer, test_tools_finish);
    }
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqualStrings("call-1", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"a\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqualStrings("{\"request\":{\"command\":\"pwd\"}}", completion.tool_calls[1].arguments_json);
    try std.testing.expectEqual(types.ToolExecutionProvenance.fx_local, completion.tool_calls[1].provenance);
}

test "chat completions returns unadvertised names and invalid arguments as sent" {
    // The tool loop and the permission reviewer decide what happens to these
    // calls, so the stream must not fail here.
    const alloc = std.testing.allocator;
    const cases = [_]struct { name: []const u8, arguments: []const u8 }{
        .{ .name = "not_advertised", .arguments = "{\"path\":\"a\"}" },
        .{ .name = "read_file", .arguments = "" },
        .{ .name = "read_file", .arguments = "{" },
        .{ .name = "read_file", .arguments = "[]" },
        .{ .name = "read_file", .arguments = "null" },
        .{ .name = "read_file", .arguments = "3" },
        .{ .name = "read_file", .arguments = "{}junk" },
        .{ .name = "read_file", .arguments = "{\"x\":1,\"x\":2}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: tool {s}, arguments {s}\n", .{ case.name, case.arguments });
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"function\":{\"name\":");
        try text_utils.writeJsonCompact(case.name, &out.writer);
        try out.writer.writeAll(",\"arguments\":");
        try text_utils.writeJsonCompact(case.arguments, &out.writer);
        try out.writer.writeAll("}}]}}]}");
        try test_accept(&reducer, out.written());
        var result = try test_finish(&reducer, test_tools_finish);
        defer result.deinit(alloc);
        const call = result.completed.completion.tool_calls[0];
        try std.testing.expectEqualStrings(case.name, call.name);
        try std.testing.expectEqualStrings(case.arguments, call.arguments_json);
    }
}

test "chat completions history replays a call the tool loop blocked" {
    // dupeBlockedToolCall keeps the rejected integrity and replays `{}`.
    const alloc = std.testing.allocator;
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "call-1", .name = "read_file", .arguments_json = "{}", .argument_integrity = .malformed_json }} },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "Tool arguments were not valid JSON." },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"arguments\":\"{}\"") != null);
}

test "chat completions terminal evidence and finish reasons are strict" {
    const alloc = std.testing.allocator;
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try std.testing.expectError(error.IncompleteStream, reducer.accept("[DONE]", false));
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        try std.testing.expectError(error.IncompleteStream, reducer.finish(false));
    }
    // A cut-off reply returns as such, with or without the call it cut off,
    // for the agent loop to resend; the loop never runs its calls.
    const test_length = "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}";
    for ([_]?[]const u8{ test_call, null }) |call| {
        errdefer std.debug.print("failed case: {?s}\n", .{call});
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        if (call) |chunk| try test_accept(&reducer, chunk);
        var result = try test_finish(&reducer, test_length);
        defer result.deinit(alloc);
        try std.testing.expectEqual(types.ProviderFinishReason.length, result.completed.completion.finish_reason.?);
        try std.testing.expectEqual(@as(usize, if (call != null) 1 else 0), result.completed.completion.tool_calls.len);
    }
    for ([_]struct { reason: []const u8, failure: Error }{
        .{ .reason = "content_filter", .failure = error.ContentFiltered },
        .{ .reason = "stop", .failure = error.InconsistentFinishReason },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.reason});
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_call);
        const terminal = try alloc.print("{{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"{s}\"}}]}}", .{case.reason});
        defer alloc.free(terminal);
        try std.testing.expectError(case.failure, test_finish(&reducer, terminal));
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"refusal\":\"No.\"},\"finish_reason\":\"stop\"}]}");
        try test_accept(&reducer, "[DONE]");
        try std.testing.expectError(error.Refused, reducer.finish(false));
    }
    {
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try std.testing.expectError(error.InconsistentFinishReason, test_finish(&reducer, test_tools_finish));
    }
}

test "chat completions rejects malformed chunks contradictory identities and extra choices" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { name: []const u8, first: ?[]const u8 = null, chunk: []const u8, failure: Error }{
        .{ .name = "not JSON", .chunk = "not JSON", .failure = error.MalformedChatCompletionsChunk },
        .{ .name = "choices twice", .chunk = "{\"choices\":[],\"choices\":[]}", .failure = error.InvalidChunk },
        .{ .name = "an error object", .chunk = "{\"error\":{\"message\":\"bad request\"}}", .failure = error.ProviderError },
        .{ .name = "a choice index that skips 0", .chunk = "{\"choices\":[{\"index\":1,\"delta\":{}}]}", .failure = error.InvalidChunk },
        .{ .name = "a second choice", .chunk = "{\"choices\":[{\"index\":0,\"delta\":{}},{\"index\":1,\"delta\":{}}]}", .failure = error.InvalidChunk },
        .{ .name = "an unknown finish reason", .chunk = "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"unknown\"}]}", .failure = error.InvalidFinishReason },
        .{ .name = "a second finish", .first = test_stop, .chunk = test_stop, .failure = error.InconsistentFinishReason },
        .{ .name = "a different response id", .first = test_text, .chunk = "{\"id\":\"other\",\"choices\":[]}", .failure = error.ConflictingIdentity },
        .{ .name = "a different model", .first = test_text, .chunk = "{\"model\":\"other\",\"choices\":[]}", .failure = error.ConflictingIdentity },
        .{ .name = "a different tool call id", .first = test_call, .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"other\"}]}}]}", .failure = error.ConflictingIdentity },
        .{ .name = "a negative tool call index", .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":-1}]}}]}", .failure = error.InvalidChunk },
        .{ .name = "a tool call index twice", .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0},{\"index\":0}]}}]}", .failure = error.ConflictingIdentity },
        .{ .name = "a tool call of another type", .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"type\":\"web_search\"}]}}]}", .failure = error.InvalidChunk },
        .{ .name = "reasoning content as an object", .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":{}}}]}", .failure = error.InvalidChunk },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        if (case.first) |first| try test_accept(&reducer, first);
        try std.testing.expectError(case.failure, reducer.accept(case.chunk, false));
        try std.testing.expectError(error.StreamClosed, reducer.accept(test_stop, false));
    }
}

test "chat completions usage trailers preserve observations" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_text);
    try test_accept(&reducer, test_stop);
    const usage = "{\"choices\":[],\"usage\":{\"prompt_tokens\":17,\"completion_tokens\":3,\"total_tokens\":20}}";
    try test_accept(&reducer, usage);
    try test_accept(&reducer, usage);
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqualStrings("hello", completion.content.?);
    try std.testing.expectEqualStrings("chat-1", completion.generation_id.?);
    try std.testing.expectEqual(@as(?u64, 17), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), completion.usage.output_tokens);
    try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    for ([_][]const u8{
        "{\"choices\":[],\"usage\":{\"prompt_tokens\":-1}}",
        "{\"choices\":[],\"usage\":{\"completion_tokens\":1.5}}",
        "{\"choices\":[],\"usage\":{\"prompt_tokens\":2,\"completion_tokens\":3,\"total_tokens\":4}}",
    }) |invalid| {
        errdefer std.debug.print("failed case: {s}\n", .{invalid});
        var bad = try Reducer.init(alloc, test_request(), .{});
        defer bad.deinit();
        try test_accept(&bad, test_stop);
        try std.testing.expectError(error.InvalidChunk, bad.accept(invalid, false));
    }
}

test "chat completions stream framing handles chunks trailers truncation and wire caps" {
    const alloc = std.testing.allocator;
    const wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n";
    const cancelled = std.atomic.Value(bool).init(false);
    for ([_]usize{ 1, 2, 7, 31, 1024 }) |size| {
        errdefer std.debug.print("failed case: {d}\n", .{size});
        const buffer = try alloc.alloc(u8, size);
        defer alloc.free(buffer);
        var fixed = std.Io.Reader.fixed(wire);
        var source = fixed.limited(.unlimited, buffer);
        var result = try consume_stream(alloc, &source.interface, test_request(), .{}, null, &cancelled, null);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
        try std.testing.expectEqual(@as(?u64, 5), result.completed.completion.usage.input_tokens);
    }
    // A stream that ends after the finished choice completes without [DONE],
    // with the usage of any trailer that arrived whole. A [DONE] cut short
    // is dropped at EOF like any other unterminated event.
    for ([_]struct { name: []const u8, wire: []const u8, input_tokens: ?u64 }{
        .{ .name = "no usage trailer", .wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\n", .input_tokens = null },
        .{ .name = "a whole usage trailer", .wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":1}}\n\n", .input_tokens = 5 },
        .{ .name = "a usage trailer cut short", .wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":1}}", .input_tokens = null },
        .{ .name = "a [DONE] with no newline", .wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: [DONE]", .input_tokens = null },
        .{ .name = "a [DONE] with one newline", .wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: [DONE]\n", .input_tokens = null },
    }) |case| {
        for ([_]usize{ 1, 7, 1024 }) |size| {
            errdefer std.debug.print("failed case: {s}, read size: {d}\n", .{ case.name, size });
            const buffer = try alloc.alloc(u8, size);
            defer alloc.free(buffer);
            var fixed = std.Io.Reader.fixed(case.wire);
            var source = fixed.limited(.unlimited, buffer);
            var result = try consume_stream(alloc, &source.interface, test_request(), .{}, null, &cancelled, null);
            defer result.deinit(alloc);
            try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
            try std.testing.expectEqual(types.ProviderFinishReason.stop, result.completed.completion.finish_reason.?);
            try std.testing.expectEqual(case.input_tokens, result.completed.completion.usage.input_tokens);
        }
    }
    // A stream that ends before any finish_reason is still cut off, including
    // one whose finish event never got its blank line.
    for ([_]struct { name: []const u8, wire: []const u8 }{
        .{ .name = "no bytes", .wire = "" },
        .{ .name = "only [DONE]", .wire = "data: [DONE]\n\n" },
        .{ .name = "text with no finish", .wire = "data: " ++ test_text ++ "\n\n" },
        .{ .name = "text and a [DONE] with no finish", .wire = "data: " ++ test_text ++ "\n\ndata: [DONE]" },
        .{ .name = "a finish event with no line end", .wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop },
        .{ .name = "a finish event with no blank line", .wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n" },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var source = std.Io.Reader.fixed(case.wire);
        try std.testing.expectError(error.IncompleteStream, consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null));
    }
    {
        var source = std.Io.Reader.fixed(text_utils.repeat(": comment\n", 20));
        try std.testing.expectError(error.EventTooLarge, consume_stream(alloc, &source, test_request(), .{ .event_bytes = 30 }, null, &cancelled, null));
    }
    {
        var source = std.Io.Reader.fixed(text_utils.repeat(": comment\n\n", 20));
        try std.testing.expectError(error.StreamTooLarge, consume_stream(alloc, &source, test_request(), .{ .total_wire_bytes = 30 }, null, &cancelled, null));
    }
    {
        var source = std.Io.Reader.fixed(wire);
        try std.testing.expectError(error.StreamTooLarge, consume_stream(alloc, &source, test_request(), .{ .total_wire_bytes = wire.len - 1 }, null, &cancelled, null));
    }
    // A terminal delimiter is sufficient: never wait for a failing next read.
    var source = std.Io.Reader.failing;
    source.buffer = @constCast(wire);
    source.end = wire.len;
    var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
    defer result.deinit(alloc);
}

test "chat completions consume_stream wipes the framing of an error event that quotes the key, cut off and read in small pieces" {
    // The stream ends inside the event, so no parse sees it: only the
    // framing's lines hold the key, and they grow as the pieces arrive.
    const wire = "data: " ++ test_text ++ "\n\n" ++
        "data: {\"error\":{\"message\":\"refused SECRET_MARK" ++ text_utils.repeat("x", 512) ++ "\",\n" ++
        "data: \"code\":\"invalid_api_key\"}}\n";
    for ([_]usize{ 1, 7, 64 }) |size| {
        errdefer std.debug.print("failed case: {d}\n", .{size});
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var buffer: [64]u8 = undefined;
        var fixed = std.Io.Reader.fixed(wire);
        var source = fixed.limited(.unlimited, buffer[0..size]);
        const cancelled = std.atomic.Value(bool).init(false);
        try std.testing.expectError(error.IncompleteStream, consume_stream(scan.allocator(), &source.interface, test_request(), .{}, null, &cancelled, null));
        try scan.expectWiped();
    }
}

test "chat completions consume_stream wipes the parse of an error chunk that quotes the key, plain or as a JSON escape" {
    // The framing holds an escaped key only as `\u0053ECRET_MARK`, so only
    // the parse, which decodes it, can give the key back.
    for ([_][]const u8{
        "{\"error\":{\"message\":\"refused SECRET_MARK\",\"code\":\"invalid_api_key\"}}",
        "{\"error\":{\"message\":\"refused \\u0053ECRET_MARK\",\"code\":\"invalid_api_key\"}}",
    }) |event| {
        for ([_]usize{ 1, 7, 64 }) |size| {
            errdefer std.debug.print("failed case: {s}, read size: {d}\n", .{ event, size });
            var wire: std.ArrayList(u8) = .empty;
            defer wire.deinit(std.testing.allocator);
            try wire.print(std.testing.allocator, "data: {s}\n\ndata: {s}\n\n", .{ test_text, event });
            var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
            var buffer: [64]u8 = undefined;
            var fixed = std.Io.Reader.fixed(wire.items);
            var source = fixed.limited(.unlimited, buffer[0..size]);
            const cancelled = std.atomic.Value(bool).init(false);
            try std.testing.expectError(error.ProviderError, consume_stream(scan.allocator(), &source.interface, test_request(), .{}, null, &cancelled, null));
            try scan.expectWiped();
        }
    }
}

const stream_fuzz = @import("stream_fuzz_testing.zig");

fn fuzzChunkedStream(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var reasoning: stream_fuzz.Text = .{};
    try reasoning.generate(arena, smith, "", "", false);
    var content: stream_fuzz.Text = .{};
    try content.generate(arena, smith, "", "", false);
    const with_tool = smith.boolWeighted(1, 1);
    var arguments: stream_fuzz.Text = .{};
    try arguments.generate(arena, smith, "{\"path\":\"", "\"}", true);
    // The benign shapes some servers send: an empty model, an empty legacy
    // function_call on the finish, a usage trailer with or without the
    // finished choice, and no [DONE].
    const empty_model = smith.boolWeighted(1, 1);
    const with_placeholder = smith.boolWeighted(1, 1);
    const trailer = smith.valueRangeAtMost(u8, 0, 2);
    // The trailer's usage: a total that may count thinking the completion
    // leaves out, and a reasoning count that may be listed, and may be larger
    // than the output.
    const prompt_tokens = smith.valueRangeAtMost(u16, 0, 1000);
    const completion_tokens = smith.valueRangeAtMost(u16, 0, 1000);
    const with_total = smith.boolWeighted(1, 1);
    const uncounted: u16 = if (with_total) smith.valueRangeAtMost(u16, 0, 1000) else 0;
    const listed_reasoning: ?u16 = if (smith.boolWeighted(1, 1)) smith.valueRangeAtMost(u16, 0, 2000) else null;
    const without_done = smith.boolWeighted(1, 1);

    var wire_buffer: std.Io.Writer.Allocating = .init(arena);
    const wire = &wire_buffer.writer;
    if (reasoning.text.items.len > 0) {
        for (try reasoning.pieces(arena)) |piece| {
            try stream_fuzz.appendEvent(wire, smith, "{{\"choices\":[{{\"index\":0,\"delta\":{{\"reasoning\":{f}}}}}]}}", piece);
        }
    }
    for (try content.pieces(arena), 0..) |piece, index| {
        if (index == 0 and empty_model) {
            try stream_fuzz.appendEvent(wire, smith, "{{\"id\":\"chat-1\",\"model\":\"\",\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":{f}}},\"finish_reason\":null}}]}}", piece);
        } else if (index == 0) {
            try stream_fuzz.appendEvent(wire, smith, "{{\"id\":\"chat-1\",\"model\":\"resolved-model\",\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":{f}}},\"finish_reason\":null}}]}}", piece);
        } else {
            try stream_fuzz.appendEvent(wire, smith, "{{\"choices\":[{{\"index\":0,\"delta\":{{\"content\":{f}}}}}]}}", piece);
        }
    }
    if (with_tool) {
        for (try arguments.pieces(arena), 0..) |piece, index| {
            if (index == 0) {
                try stream_fuzz.appendEvent(wire, smith, "{{\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"function\":{{\"name\":\"read_file\",\"arguments\":{f}}}}}]}}}}]}}", piece);
            } else {
                try stream_fuzz.appendEvent(wire, smith, "{{\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":0,\"function\":{{\"arguments\":{f}}}}}]}}}}]}}", piece);
            }
        }
    }
    const reason = if (with_tool) "tool_calls" else "stop";
    const placeholder = if (with_placeholder) "\"function_call\":{\"name\":\"\",\"arguments\":\"\"}" else "";
    try wire.print("data: {{\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{{s}}},\"finish_reason\":\"{s}\"}}]}}\n\n", .{ if (empty_model) "" else "resolved-model", placeholder, reason });
    if (trailer != 0) {
        const choices = if (trailer == 1) "[]" else "[{\"index\":0,\"delta\":{}}]";
        try wire.print("data: {{\"choices\":{s},\"usage\":{{\"prompt_tokens\":{d},\"completion_tokens\":{d}", .{ choices, prompt_tokens, completion_tokens });
        if (with_total) try wire.print(",\"total_tokens\":{d}", .{@as(u32, prompt_tokens) + completion_tokens + uncounted});
        if (listed_reasoning) |count| try wire.print(",\"completion_tokens_details\":{{\"reasoning_tokens\":{d}}}", .{count});
        try wire.writeAll("}}\n\n");
    }
    if (!without_done) try wire.writeAll("data: [DONE]\n\n");

    const read_buffer = try stream_fuzz.readBuffer(arena, smith);
    var fixed = std.Io.Reader.fixed(wire_buffer.written());
    var source = fixed.limited(.unlimited, read_buffer);
    var deltas: stream_fuzz.Deltas = .{ .alloc = arena };
    const cancelled = std.atomic.Value(bool).init(false);
    var result = try consume_stream(std.testing.allocator, &source.interface, test_tool_request(), .{}, deltas.sink(), &cancelled, null);
    defer result.deinit(std.testing.allocator);

    if (result != .completed) return error.TestStreamFailed;
    const completion = result.completed.completion;
    try std.testing.expectEqualStrings(content.text.items, completion.content orelse "");
    try deltas.expectEqual(content.text.items, reasoning.text.items);
    try stream_fuzz.expectToolCall(completion.tool_calls, with_tool, "call-1", arguments.text.items);
    const usage = completion.usage;
    if (trailer == 0) {
        try std.testing.expectEqual(@as(?u64, null), usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, null), usage.output_tokens);
        try std.testing.expectEqual(@as(?u64, null), usage.reasoning_tokens);
        return;
    }
    // Tokens only the total counts are output, and reasoning unless the
    // trailer lists a reasoning count that fits in the output.
    const output: u64 = @as(u64, completion_tokens) + uncounted;
    const kept_listed: ?u64 = if (listed_reasoning) |count| (if (count <= output) count else null) else null;
    const reasoning_tokens: ?u64 = kept_listed orelse (if (uncounted > 0) @as(u64, uncounted) else null);
    try std.testing.expectEqual(@as(?u64, prompt_tokens), usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, output), usage.output_tokens);
    try std.testing.expectEqual(reasoning_tokens, usage.reasoning_tokens);
}

test "chat completions streams give the same result however they are cut into events and reads" {
    try std.testing.fuzz({}, fuzzChunkedStream, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").chat_completions_stream.*),
    });
}

test "chat completions streams that end after the finished choice keep every finish rule" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    {
        var source = std.Io.Reader.fixed("data: " ++ test_call ++ "\n\ndata: " ++ test_tools_finish ++ "\n\n");
        var result = try consume_stream(alloc, &source, test_tool_request(), .{}, null, &cancelled, null);
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), result.completed.completion.tool_calls.len);
        try std.testing.expectEqualStrings("{\"path\":\"x\"}", result.completed.completion.tool_calls[0].arguments_json);
    }
    {
        var source = std.Io.Reader.fixed("data: " ++ test_text ++ "\n\ndata: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\n");
        var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
        defer result.deinit(alloc);
        try std.testing.expectEqual(types.ProviderFinishReason.length, result.completed.completion.finish_reason.?);
    }
    for ([_]struct { name: []const u8, wire: []const u8, failure: Error }{
        // A call delivered without its finish never runs.
        .{ .name = "a call with no finish", .wire = "data: " ++ test_call ++ "\n\n", .failure = error.IncompleteStream },
        .{ .name = "a call whose tools finish has no line end", .wire = "data: " ++ test_call ++ "\n\ndata: " ++ test_tools_finish, .failure = error.IncompleteStream },
        .{ .name = "a content filter finish", .wire = "data: " ++ test_text ++ "\n\ndata: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"content_filter\"}]}\n\n", .failure = error.ContentFiltered },
        .{ .name = "a call with a stop finish", .wire = "data: " ++ test_call ++ "\n\ndata: " ++ test_stop ++ "\n\n", .failure = error.InconsistentFinishReason },
        .{ .name = "a refusal", .wire = "data: {\"choices\":[{\"index\":0,\"delta\":{\"refusal\":\"no\"},\"finish_reason\":\"stop\"}]}\n\n", .failure = error.Refused },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var source = std.Io.Reader.fixed(case.wire);
        try std.testing.expectError(case.failure, consume_stream(alloc, &source, test_tool_request(), .{}, null, &cancelled, null));
    }
}

test "chat completions accepts every benign stream variant in one reply" {
    const alloc = std.testing.allocator;
    // An empty model in every chunk, an empty legacy function_call on the
    // finish, a usage trailer without its finish_reason, and no [DONE].
    const wire = "data: {\"id\":\"chat-1\",\"model\":\"\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"}}]}\n\n" ++
        "data: {\"id\":\"chat-1\",\"model\":\"\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\"}}]}\n\n" ++
        "data: {\"id\":\"chat-1\",\"model\":\"\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\",\"role\":\"assistant\",\"function_call\":{\"name\":\"\",\"arguments\":\"\"}},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: {\"id\":\"chat-1\",\"model\":\"\",\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":3,\"total_tokens\":15}}\n\n";
    const cancelled = std.atomic.Value(bool).init(false);
    var source = std.Io.Reader.fixed(wire);
    var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
    try std.testing.expectEqualStrings("chat-1", result.completed.completion.generation_id.?);
    try std.testing.expectEqual(@as(?u64, 12), result.completed.completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), result.completed.completion.usage.output_tokens);
}

test "chat completions reducer caps events content identities arguments tools and nesting" {
    const alloc = std.testing.allocator;
    for ([_]struct { limits: Limits, chunk: []const u8, failure: Error }{
        .{ .limits = .{ .event_bytes = 1 }, .chunk = test_text, .failure = error.EventTooLarge },
        .{ .limits = .{ .total_wire_bytes = 1 }, .chunk = test_text, .failure = error.StreamTooLarge },
        .{ .limits = .{ .events = 0 }, .chunk = test_text, .failure = error.TooManyEvents },
        .{ .limits = .{ .identity_bytes = 2 }, .chunk = test_text, .failure = error.IdentityTooLarge },
        .{ .limits = .{ .content_bytes = 4 }, .chunk = test_text, .failure = error.ContentTooLarge },
        .{ .limits = .{ .arguments_bytes = 2 }, .chunk = test_call, .failure = error.ArgumentsTooLarge },
        .{ .limits = .{ .tool_calls = 0 }, .chunk = test_call, .failure = error.TooManyTools },
        .{ .limits = .{}, .chunk = text_utils.repeat("[", 65) ++ text_utils.repeat("]", 65), .failure = error.JsonTooDeep },
    }, 0..) |case, index| {
        errdefer std.debug.print("failed case: {d}, {t}\n", .{ index, case.failure });
        var reducer = try Reducer.init(alloc, test_tool_request(), case.limits);
        defer reducer.deinit();
        try std.testing.expectError(case.failure, reducer.accept(case.chunk, false));
    }
    var reducer = try Reducer.init(alloc, test_request(), .{ .content_bytes = 5, .events = 3 });
    defer reducer.deinit();
    try test_accept(&reducer, test_text);
    var result = try test_finish(&reducer, test_stop);
    defer result.deinit(alloc);
}

test "chat completions cancellation poisons retained state and progress cannot execute tools" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_call);
    try std.testing.expectError(error.Cancelled, reducer.accept(test_tools_finish, true));
    try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    var cancelled = std.atomic.Value(bool).init(true);
    var source = std.Io.Reader.fixed("data: " ++ test_text ++ "\n\n");
    try std.testing.expectError(error.Cancelled, consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null));
    var request = test_request();
    request.budget = .{ .cancel_flag = &cancelled };
    const serialized = try build_request(alloc, request, .{});
    defer alloc.free(serialized);
    const Observer = struct {
        flag: *std.atomic.Value(bool),
        count: usize = 0,
        fn emit(context: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (event == .content_delta) self.count += 1;
            self.flag.store(true, .seq_cst);
        }
    };
    var observer = Observer{ .flag = &cancelled };
    cancelled.store(false, .seq_cst);
    source = std.Io.Reader.fixed("data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: [DONE]\n\n");
    try std.testing.expectError(error.Cancelled, consume_stream(alloc, &source, test_request(), .{}, .{ .context = &observer, .emit_fn = Observer.emit }, &cancelled, null));
    try std.testing.expectEqual(@as(usize, 1), observer.count);
}

fn test_allocation_paths(alloc: Allocator) !void {
    var request = test_tool_request();
    request.tool_choice = .required;
    const call: types.ToolCall = .{ .id = "functions/read:0", .name = "read_file", .arguments_json = "{\"path\":\"x\"}" };
    request.messages = &.{ .{ .role = .assistant, .tool_calls = &.{call} }, .{ .role = .tool, .tool_call_id = call.id, .content = "result" } };
    const body = try build_request(alloc, request, .{ .tool_choice_mode = .send });
    defer alloc.free(body);
    var source = std.Io.Reader.fixed("data: " ++ test_text ++ "\n\ndata: " ++ test_call ++ "\n\ndata: " ++ test_tools_finish ++ "\n\ndata: [DONE]\n\n");
    const cancelled = std.atomic.Value(bool).init(false);
    var result = try consume_stream(alloc, &source, request, .{}, null, &cancelled, null);
    defer result.deinit(alloc);
}

test "chat completions allocation failure cleanup covers serialization framing reduction and result transfer" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, test_allocation_paths, .{});
}

test "chat completions name fragments preserve repeated bytes and shared prefixes" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.tools.additional_functions = &.{
        .{ .name = "read", .description = "Read." },
        .{ .name = "read_file", .description = "Read file." },
        .{ .name = "aa", .description = "Repeated bytes." },
    };
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"one\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}},{\"index\":1,\"id\":\"two\",\"function\":{\"name\":\"a\",\"arguments\":\"{}\"}}]}}]}");
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"_file\"}},{\"index\":1,\"function\":{\"name\":\"a\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("read_file", result.completed.completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("aa", result.completed.completion.tool_calls[1].name);
}

test "chat completions accepts empty name fragments without losing arguments" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\"}}]}}]}");
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"\",\"arguments\":\"\\\"path\\\":\\\"x\\\"}\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("read_file", result.completed.completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"x\"}", result.completed.completion.tool_calls[0].arguments_json);
}

test "chat completions empty models carry no identity" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_model| {
        errdefer std.debug.print("failed case: {}\n", .{with_model});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, "{\"id\":\"a\",\"model\":\"\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"}}]}");
        try std.testing.expectEqual(null, reducer.response_model);
        if (with_model) try test_accept(&reducer, "{\"id\":\"a\",\"model\":\"served-model\",\"choices\":[{\"index\":0,\"delta\":{}}]}");
        try test_accept(&reducer, "{\"id\":\"a\",\"model\":\"\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}");
        try test_accept(&reducer, "{\"id\":\"a\",\"model\":\"\",\"choices\":[],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":3,\"total_tokens\":15}}");
        if (with_model) {
            try std.testing.expectEqualStrings("served-model", reducer.response_model.?);
        } else try std.testing.expectEqual(null, reducer.response_model);
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("ok", result.completed.completion.content.?);
        try std.testing.expectEqual(@as(?u64, 12), result.completed.completion.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 3), result.completed.completion.usage.output_tokens);
    }
}

test "chat completions reply model reaches the completion as a bounded, safe served_model" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    var result = try test_finish(&reducer, "{\"id\":\"a\",\"model\":\"llama3\\u001b[2J\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}");
    defer result.deinit(alloc);
    const served = result.completed.completion.served_model.?;
    try std.testing.expect(std.mem.startsWith(u8, served, "llama3"));
    try std.testing.expect(std.mem.findScalar(u8, served, 0x1b) == null);
    try std.testing.expect(types.validModelCallText(served));
}

test "chat completions empty models keep identity validation" {
    const alloc = std.testing.allocator;
    for ([_]struct { name: []const u8, chunk: []const u8, failure: Error }{
        .{ .name = "a model that is not a string", .chunk = "{\"model\":7,\"choices\":[{\"index\":0,\"delta\":{}}]}", .failure = error.InvalidChunk },
        .{ .name = "an empty id and model", .chunk = "{\"id\":\"\",\"model\":\"\",\"choices\":[{\"index\":0,\"delta\":{}}]}", .failure = error.InvalidChunk },
        .{ .name = "a model past the size limit", .chunk = "{\"model\":\"" ++ text_utils.repeat("m", configured_provider.max_model_bytes + 1) ++ "\",\"choices\":[{\"index\":0,\"delta\":{}}]}", .failure = error.IdentityTooLarge },
        .{ .name = "another model", .chunk = "{\"model\":\"other\",\"choices\":[{\"index\":0,\"delta\":{}}]}", .failure = error.ConflictingIdentity },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        try test_accept(&reducer, "{\"model\":\"\",\"choices\":[{\"index\":0,\"delta\":{}}]}");
        try std.testing.expectError(case.failure, reducer.accept(case.chunk, false));
    }
}

test "chat completions accepts echoed models up to the request model limit" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.model = text_utils.repeat("m", configured_provider.max_model_bytes);
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    const chunk = try alloc.print("{{\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{\"content\":\"ok\"}},\"finish_reason\":\"stop\"}}]}}", .{request.model});
    defer alloc.free(chunk);
    try test_accept(&reducer, chunk);
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("ok", result.completed.completion.content.?);
}

test "chat completions keeps no served model when the reply echoes a requested model longer than the bound" {
    const alloc = std.testing.allocator;
    const long_model = text_utils.repeat("m", 300);
    var request = test_request();
    request.model = long_model;
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"model\":\"" ++ long_model ++ "\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}");
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("ok", result.completed.completion.content.?);
    try std.testing.expect(result.completed.completion.served_model == null);
}

test "chat completions model bounds and serializer ignore external cancellation state" {
    const alloc = std.testing.allocator;
    var request = test_request();
    for ([_][]const u8{ " leading", "trailing ", "bad\xff", text_utils.repeat("m", configured_provider.max_model_bytes + 1) }) |invalid| {
        errdefer std.debug.print("failed case: {s}\n", .{invalid});
        request.model = invalid;
        try std.testing.expectError(error.InvalidModel, build_request(alloc, request, .{}));
    }
    request.model = text_utils.repeat("m", configured_provider.max_model_bytes);
    var cancelled = std.atomic.Value(bool).init(false);
    request.budget = .{ .cancel_flag = &cancelled };
    const before = try build_request(alloc, request, .{});
    defer alloc.free(before);
    cancelled.store(true, .seq_cst);
    const after = try build_request(alloc, request, .{});
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "chat completions missing tool fields sparse indexes and invalid identities fail closed" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { name: []const u8, delta: []const u8, failure: Error, at_finish: bool = false }{
        .{ .name = "a call with no name", .delta = "{\"index\":0,\"id\":\"x\",\"function\":{\"arguments\":\"{}\"}}", .failure = error.InvalidToolName, .at_finish = true },
        .{ .name = "a name with a space", .delta = "{\"index\":0,\"id\":\"x\",\"function\":{\"name\":\"read file\",\"arguments\":\"{}\"}}", .failure = error.InvalidToolName, .at_finish = true },
        // The skipped index 0 is a call with no name.
        .{ .name = "a skipped call index", .delta = "{\"index\":1,\"id\":\"x\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}", .failure = error.InvalidToolName, .at_finish = true },
        .{ .name = "an id as a number", .delta = "{\"index\":0,\"id\":7}", .failure = error.InvalidChunk },
        .{ .name = "a name as a number", .delta = "{\"index\":0,\"function\":{\"name\":3}}", .failure = error.InvalidChunk },
        .{ .name = "arguments as an object", .delta = "{\"index\":0,\"function\":{\"arguments\":{}}}", .failure = error.InvalidChunk },
        .{ .name = "a call index past the limit", .delta = "{\"index\":999999999}", .failure = error.TooManyTools },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        const chunk = try std.mem.concat(alloc, u8, &.{ "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[", case.delta, "]}}]}" });
        defer alloc.free(chunk);
        if (case.at_finish) {
            try test_accept(&reducer, chunk);
            try std.testing.expectError(case.failure, test_finish(&reducer, test_tools_finish));
        } else try std.testing.expectError(case.failure, reducer.accept(chunk, false));
    }
}

fn test_tool_delta(comptime index: []const u8, comptime id_field: []const u8) []const u8 {
    return "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":" ++ index ++ id_field ++ ",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}]}}]}";
}

fn test_call_ids(alloc: Allocator, calls: []const types.ToolCall) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (calls) |call| try out.print(alloc, "{s};", .{call.id});
    return out.toOwnedSlice(alloc);
}

test "chat completions gives a call the id an earlier step used an fx id" {
    const alloc = std.testing.allocator;
    var request = test_tool_request();
    const earlier = [_]types.ToolCall{.{ .id = "dup", .name = "read_file", .arguments_json = "{\"path\":\"old\"}" }};
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "dup", .tool_name = "read_file", .content = "read" },
    };
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    try test_accept(&reducer, comptime test_tool_delta("0", ",\"id\":\"dup\""));
    try test_accept(&reducer, comptime test_tool_delta("1", ",\"id\":\"call-2\""));
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    const ids = try test_call_ids(alloc, result.completed.completion.tool_calls);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("fx_call_1;call-2;", ids);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(result.completed.completion));
}

test "chat completions keeps the id of a call sent again with an earlier call's id, tool, and arguments" {
    const alloc = std.testing.allocator;
    var request = test_tool_request();
    const earlier = [_]types.ToolCall{.{ .id = "dup", .name = "read_file", .arguments_json = "{\"path\":\"x\",\"n\":1}" }};
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "dup", .tool_name = "read_file", .content = "read" },
    };
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    // The same arguments with other whitespace and key order, twice.
    const again = ",\"id\":\"dup\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{ \\\"n\\\": 1, \\\"path\\\": \\\"x\\\" }\"}}]}}]}";
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0" ++ again);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1" ++ again);
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    const ids = try test_call_ids(alloc, result.completed.completion.tool_calls);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("dup;fx_call_1;", ids);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(result.completed.completion));
}

test "chat completions gives repeated, missing, empty, and oversized call ids fx ids, and sends them back" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_reasoning);
    try test_accept(&reducer, comptime test_tool_delta("0", ",\"id\":\"same\""));
    try test_accept(&reducer, comptime test_tool_delta("1", ",\"id\":\"same\""));
    try test_accept(&reducer, comptime test_tool_delta("2", ""));
    try test_accept(&reducer, comptime test_tool_delta("3", ",\"id\":\"\""));
    try test_accept(&reducer, comptime test_tool_delta("4", ",\"id\":\"" ++ text_utils.repeat("i", 257) ++ "\""));
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    const ids = try test_call_ids(alloc, completion.tool_calls);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("same;fx_call_1;fx_call_2;fx_call_3;fx_call_4;", ids);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(completion));
    try std.testing.expect(std.mem.endsWith(u8, completion.provider_state_json.?, "\"_tool_call_ids\":[\"same\",\"fx_call_1\",\"fx_call_2\",\"fx_call_3\",\"fx_call_4\"]}"));

    var results: [5]types.ChatMessage = undefined;
    for (completion.tool_calls, &results) |call, *message| message.* = .{ .role = .tool, .tool_call_id = call.id, .tool_name = call.name, .content = "result" };
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try messages.append(alloc, .{ .role = .user, .content = "hi" });
    try messages.append(alloc, .{ .role = .assistant, .tool_calls = completion.tool_calls, .provider_replay = .{ .source = .{ .provider = provider, .model = test_request().model }, .parts_json = completion.provider_state_json.? } });
    try messages.appendSlice(alloc, &results);
    var request = test_tool_request();
    request.messages = messages.items;
    const body = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const wire = parsed.value.object.get("messages").?.array.items;
    const sent_calls = wire[3].object.get("tool_calls").?.array.items;
    for (completion.tool_calls, sent_calls, wire[4..9]) |call, sent, answer| {
        try std.testing.expectEqualStrings(call.id, sent.object.get("id").?.string);
        try std.testing.expectEqualStrings(call.id, answer.object.get("tool_call_id").?.string);
    }
}

test "chat completions repeated consistent identity preserves one call" {
    const alloc = std.testing.allocator;
    var request = test_request();
    const function: model_tool_schema.FunctionSchema = .{ .name = "read_file", .description = "Read." };
    request.tools.additional_functions = &.{function};
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_call);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"arguments\":\"\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), result.completed.completion.tool_calls.len);
    try std.testing.expectEqualStrings("{\"path\":\"x\"}", result.completed.completion.tool_calls[0].arguments_json);
}

test "chat completions usage conflicts late errors and post terminal data cannot succeed" {
    const alloc = std.testing.allocator;
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":1}}");
        try std.testing.expectError(error.ConflictingIdentity, reducer.accept("{\"choices\":[],\"usage\":{\"prompt_tokens\":2}}", false));
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        try std.testing.expectError(error.ProviderError, reducer.accept("{\"error\":{\"message\":\"late error\"}}", false));
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        try std.testing.expectError(error.InconsistentFinishReason, reducer.accept(test_text, false));
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        try test_accept(&reducer, "[DONE]");
        try std.testing.expectError(error.StreamClosed, reducer.accept("[DONE]", false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
}

test "chat completions exact wire and aggregate delta bounds include the terminal marker" {
    const alloc = std.testing.allocator;
    const wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: [DONE]\n\n";
    const cancelled = std.atomic.Value(bool).init(false);
    var source = std.Io.Reader.fixed(wire);
    var result = try consume_stream(alloc, &source, test_request(), .{ .total_wire_bytes = wire.len }, null, &cancelled, null);
    defer result.deinit(alloc);
    for ([_]struct { limits: Limits, failure: Error }{
        .{ .limits = .{ .total_wire_bytes = test_text.len }, .failure = error.StreamTooLarge },
        .{ .limits = .{ .events = 1 }, .failure = error.TooManyEvents },
        .{ .limits = .{ .content_bytes = 9 }, .failure = error.ContentTooLarge },
    }, 0..) |case, index| {
        errdefer std.debug.print("failed case: {d}, {t}\n", .{ index, case.failure });
        var reducer = try Reducer.init(alloc, test_request(), case.limits);
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        try std.testing.expectError(case.failure, reducer.accept(test_text, false));
    }
    var reducer = try Reducer.init(alloc, test_tool_request(), .{ .arguments_bytes = 12 });
    defer reducer.deinit();
    try test_accept(&reducer, test_call);
    try std.testing.expectError(error.ArgumentsTooLarge, reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\" \"}}]}}]}", false));
}

test "chat completions prose resembling a call stays prose and cancellation after DONE wins" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"{\\\"name\\\":\\\"shell\\\",\\\"arguments\\\":{}}\"}}]}");
    var result = try test_finish(&reducer, test_stop);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.completed.completion.tool_calls.len);
    try std.testing.expectEqualStrings("{\"name\":\"shell\",\"arguments\":{}}", result.completed.completion.content.?);
    var cancelled = try Reducer.init(alloc, test_request(), .{});
    defer cancelled.deinit();
    try test_accept(&cancelled, test_stop);
    try test_accept(&cancelled, "[DONE]");
    try std.testing.expectError(error.Cancelled, cancelled.finish(true));
}

test "chat completions reports each identifiable tool request once before finish" {
    const alloc = std.testing.allocator;
    const Sink = struct {
        alloc: Allocator,
        started: std.ArrayList(u8) = .empty,
        progress: std.ArrayList(u8) = .empty,
        input_bytes: usize = 0,

        fn deinit(self: *@This()) void {
            self.started.deinit(self.alloc);
            self.progress.deinit(self.alloc);
        }

        fn emit(raw: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .tool_started => |tool| {
                    std.debug.assert(tool.early_request);
                    self.started.print(self.alloc, "{s}:{s}:{s};", .{ tool.id, tool.name, tool.arguments_json orelse "" }) catch @panic("test oom");
                },
                .tool_input_delta => |delta| self.input_bytes += delta.len,
                .tool_input_progress => |p| self.progress.print(self.alloc, "{s}={s};", .{ p.id, p.arguments }) catch @panic("test oom"),
                else => {},
            }
        }
    };

    var request = test_tool_request();
    request.tools.additional_functions = &.{
        .{ .name = "write_file", .description = "Write file." },
        .{ .name = "grep_files", .description = "Grep files." },
    };
    const earlier = [_]types.ToolCall{.{ .id = "dup", .name = "read_file", .arguments_json = "{\"path\":\"old.txt\"}" }};
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "dup", .tool_name = "read_file", .content = "old" },
    };

    const wire =
        // Call 0: complete call in one delta.
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"write_file\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}]}}]}\n\n" ++
        // Call 1: start without arguments, then partial argument deltas.
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"c2\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"{\\\"path\\\":\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"\\\"b.txt\\\"}\"}}]}}]}\n\n" ++
        // Call 2: repeats earlier call id+name+args (sameCallAgain) as a complete call: reuses canonical id without same-turn collision.
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":2,\"id\":\"dup\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"old.txt\\\"}\"}}]}}]}\n\n" ++
        // Call 3: second repeat of `dup` in the same reply gets synthesized live id and reconciles to fx_call_1.
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":3,\"id\":\"dup\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"old.txt\\\"}\"}}]}}]}\n\n" ++
        // Call 4: arrives without name first, then receives name in next chunk.
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":4,\"id\":\"c4\",\"type\":\"function\",\"function\":{\"arguments\":\"{\\\"pattern\\\":\\\"x\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":4,\"function\":{\"name\":\"grep_files\"}}]}}]}\n\n" ++
        "data: " ++ test_tools_finish ++ "\n\n" ++
        "data: [DONE]\n\n";

    var sink: Sink = .{ .alloc = alloc };
    defer sink.deinit();
    var source = std.Io.Reader.fixed(wire);
    const cancelled = std.atomic.Value(bool).init(false);
    var result = try consume_stream(alloc, &source, request, .{}, .{ .context = &sink, .emit_fn = Sink.emit }, &cancelled, null);
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings(
        "c1:write_file:{\"path\":\"a.txt\"};c2:read_file:;dup:read_file:{\"path\":\"old.txt\"};fx_stream_1:read_file:{\"path\":\"old.txt\"};c4:grep_files:{\"pattern\":\"x\"};",
        sink.started.items,
    );
    try std.testing.expectEqualStrings(
        "c2={\"path\":;c2={\"path\":\"b.txt\"};",
        sink.progress.items,
    );
    try std.testing.expect(sink.input_bytes > 0);
    const calls = result.completed.completion.tool_calls;
    try std.testing.expectEqual(@as(usize, 5), calls.len);
    try std.testing.expectEqualStrings("c1", calls[0].id);
    try std.testing.expect(calls[0].provisional_id == null);
    try std.testing.expectEqualStrings("c2", calls[1].id);
    try std.testing.expect(calls[1].provisional_id == null);
    try std.testing.expectEqualStrings("dup", calls[2].id);
    try std.testing.expect(calls[2].provisional_id == null);
    try std.testing.expectEqualStrings("fx_call_1", calls[3].id);
    try std.testing.expectEqualStrings("fx_stream_1", calls[3].provisional_id.?);
    try std.testing.expectEqualStrings("c4", calls[4].id);
    try std.testing.expect(calls[4].provisional_id == null);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(result.completed.completion));
}

fn test_live_id_owner(comptime scenario: enum { duplicate, late, repeated, generated }) !void {
    const alloc = std.testing.allocator;
    var request = test_tool_request();
    if (scenario == .repeated) request.messages = &.{
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "read_file", .arguments_json = "{}" }} },
        .{ .role = .tool, .tool_call_id = "c1", .tool_name = "read_file", .content = "old" },
    };
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    const owner_id = if (scenario == .generated) "fx_call_1" else "c1";
    if (scenario == .late) try test_accept(&reducer, test_tool_delta("0", ""));
    try test_accept(&reducer, test_tool_delta("1", ",\"id\":\"" ++ owner_id ++ "\""));
    try test_accept(&reducer, switch (scenario) {
        .duplicate, .repeated => test_tool_delta("0", ",\"id\":\"c1\""),
        .generated => test_tool_delta("0", ""),
        .late =>
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c1"}]}}]}
        ,
    });
    try std.testing.expectEqualStrings("fx_stream_1", reducer.tools.items[0].live_id.?);
    try std.testing.expectEqualStrings(owner_id, reducer.tools.items[1].live_id.?);

    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    const calls = completion.tool_calls;
    try std.testing.expectEqual(2, calls.len);
    try std.testing.expectEqualStrings(owner_id, calls[1].id);
    try std.testing.expect(calls[1].provisional_id == null);
    try std.testing.expectEqualStrings(if (scenario == .generated) "fx_call_2" else "fx_call_1", calls[0].id);
    try std.testing.expectEqualStrings("fx_stream_1", calls[0].provisional_id.?);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(completion));
}

test "chat completions preserves live id ownership for out-of-order duplicate ids" {
    try test_live_id_owner(.duplicate);
}

test "chat completions preserves live id ownership for a late duplicate id" {
    try test_live_id_owner(.late);
}

test "chat completions preserves live id ownership for out-of-order repeats of an earlier call" {
    try test_live_id_owner(.repeated);
}

test "chat completions preserves live id ownership when generating a missing id" {
    try test_live_id_owner(.generated);
}

test "chat completions rejects a repeated id when the published call changes identity" {
    const alloc = std.testing.allocator;
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "read_file", .arguments_json = "{}" }} },
        .{ .role = .tool, .tool_call_id = "c1", .tool_name = "read_file", .content = "old" },
    };
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_tool_delta("1", ",\"id\":\"c1\""));
    try test_accept(&reducer,
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"function":{"name":"_changed"}}]}}]}
    );
    try test_accept(&reducer, test_tool_delta("0", ",\"id\":\"c1\""));
    try std.testing.expectError(error.ConflictingIdentity, test_finish(&reducer, test_tools_finish));
}

test "chat completions waits for unambiguous split tool names and avoids late wire id collisions" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.tools.additional_functions = &.{
        .{ .name = "read", .description = "Read." },
        .{ .name = "read_file", .description = "Read file." },
        .{ .name = "shell", .description = "Shell." },
    };

    // 1. Split name fragment `read_` and ambiguous prefix `read` wait before emitting tool_started.
    {
        var reducer = try Reducer.init(alloc, request, .{});
        defer reducer.deinit();

        // Call 0: split `read_` + partial args, followed by an arguments-only delta while
        // `read_` is still an incomplete non-name prefix, must NOT emit a bogus `read_` start.
        var deltas = try reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"read_\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}", false);
        try std.testing.expectEqual(@as(usize, 1), deltas.tool_events.len);
        try std.testing.expect(deltas.tool_events[0] == .input_delta);

        deltas = try reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"a.txt\\\"\"}}]}}]}", false);
        try std.testing.expectEqual(@as(usize, 1), deltas.tool_events.len);
        try std.testing.expect(deltas.tool_events[0] == .input_delta);

        // Completing `file` resolves `read_file` unambiguously before finish_reason.
        deltas = try reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"file\",\"arguments\":\"}\"}}]}}]}", false);
        try std.testing.expect(deltas.tool_events.len >= 1);
        try std.testing.expect(deltas.tool_events[0] == .started);
        try std.testing.expectEqualStrings("read_file", reducer.tools.items[0].name.items);
        try std.testing.expect(deltas.tool_events[0].started.has_valid_args);

        // Call 1: ambiguous prefix `read` with `{}` waits while held.
        deltas = try reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"c2\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}", false);
        for (deltas.tool_events) |ev| try std.testing.expect(ev != .started);
        // Suffix `_file` resolves to `read_file` once.
        deltas = try reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"name\":\"_file\"}}]}}]}", false);
        try std.testing.expectEqual(@as(usize, 1), deltas.tool_events.len);
        try std.testing.expect(deltas.tool_events[0] == .started);
        try std.testing.expectEqualStrings("read_file", reducer.tools.items[1].name.items);

        // Call 2: ambiguous prefix `read` resolved by arguments-only follow-up delta.
        deltas = try reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":2,\"id\":\"c3\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"\"}}]}}]}", false);
        try std.testing.expectEqual(@as(usize, 0), deltas.tool_events.len);
        deltas = try reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":2,\"function\":{\"arguments\":\"{\\\"path\\\":\\\"b.txt\\\"}\"}}]}}]}", false);
        try std.testing.expect(deltas.tool_events.len >= 1);
        try std.testing.expect(deltas.tool_events[0] == .started);
        try std.testing.expectEqualStrings("read", reducer.tools.items[2].name.items);
        try std.testing.expect(deltas.tool_events[0].started.has_valid_args);

        // Call 3: empty name start then valid final name.
        deltas = try reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":3,\"id\":\"c4\",\"type\":\"function\",\"function\":{\"name\":\"\",\"arguments\":\"\"}}]}}]}", false);
        try std.testing.expectEqual(@as(usize, 0), deltas.tool_events.len);
        deltas = try reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":3,\"function\":{\"name\":\"shell\",\"arguments\":\"{}\"}}]}}]}", false);
        try std.testing.expect(deltas.tool_events.len >= 1);
        try std.testing.expect(deltas.tool_events[0] == .started);
        try std.testing.expectEqualStrings("shell", reducer.tools.items[3].name.items);

        // Call 4: ambiguous prefix `read` with `{}` and no later deltas flushes at finish_reason.
        deltas = try reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":4,\"id\":\"c5\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}", false);
        for (deltas.tool_events) |ev| try std.testing.expect(ev != .started);
        deltas = try reducer.accept(test_tools_finish, false);
        try std.testing.expectEqual(@as(usize, 1), deltas.tool_events.len);
        try std.testing.expect(deltas.tool_events[0] == .started);
        try std.testing.expectEqualStrings("read", reducer.tools.items[4].name.items);

        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        const calls = result.completed.completion.tool_calls;
        try std.testing.expectEqual(@as(usize, 5), calls.len);
        try std.testing.expectEqualStrings("read_file", calls[0].name);
        try std.testing.expectEqualStrings("read_file", calls[1].name);
        try std.testing.expectEqualStrings("read", calls[2].name);
        try std.testing.expectEqualStrings("shell", calls[3].name);
        try std.testing.expectEqualStrings("read", calls[4].name);
    }

    // 2. Late wire id equal to another call's synthesized live id never collides at finish.
    {
        var reducer = try Reducer.init(alloc, request, .{});
        defer reducer.deinit();
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}]}}]}");
        try std.testing.expectEqualStrings("fx_stream_1", reducer.tools.items[0].live_id.?);
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"fx_stream_1\",\"type\":\"function\",\"function\":{\"name\":\"shell\",\"arguments\":\"{}\"}}]}}]}");
        try std.testing.expectEqualStrings("fx_stream_2", reducer.tools.items[1].live_id.?);
        var result = try test_finish(&reducer, test_tools_finish);
        defer result.deinit(alloc);
        const calls = result.completed.completion.tool_calls;
        try std.testing.expectEqual(@as(usize, 2), calls.len);
        try std.testing.expectEqualStrings("fx_stream_1", calls[0].provisional_id.?);
        try std.testing.expect(!std.mem.eql(u8, calls[1].id, calls[0].provisional_id.?));
        try std.testing.expect(!std.mem.eql(u8, calls[0].id, calls[1].id));
        try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(result.completed.completion));
    }

    // 3. Same-tool late wire id equal to its own synthesized live id stays clean without provisional_id.
    {
        var reducer = try Reducer.init(alloc, request, .{});
        defer reducer.deinit();
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"\"}}]}}]}");
        try std.testing.expectEqualStrings("fx_stream_1", reducer.tools.items[0].live_id.?);
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"fx_stream_1\",\"function\":{\"arguments\":\"{}\"}}]}}]}");
        var result = try test_finish(&reducer, test_tools_finish);
        defer result.deinit(alloc);
        const calls = result.completed.completion.tool_calls;
        try std.testing.expectEqualStrings("fx_stream_1", calls[0].id);
        try std.testing.expect(calls[0].provisional_id == null);
    }
}

fn fuzzRedactionUnicodeEscapes(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [4096]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const bounded = buffer[0..len];
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const work = scratch.allocator();

    const decoded: []const u8 = (try decodePrintableAsciiUnicodeEscapes(work, bounded)) orelse bounded;
    try std.testing.expect(decoded.len <= bounded.len);

    const decoded_again: []const u8 = (try decodePrintableAsciiUnicodeEscapes(work, decoded)) orelse decoded;
    try std.testing.expect(decoded_again.len <= decoded.len);

    const forms = [_][]const u8{"fxsentinel-fuzz-secret-token"};
    const masked = try maskSecretText(alloc, &scratch, bounded, &forms);
    defer alloc.free(masked);
    try std.testing.expect(std.mem.find(u8, masked, forms[0]) == null);
}

test "redaction_unicode_escapes: ASCII unicode escape decoding stays bounded on fuzzed bytes" {
    const seeds = @import("fuzz_seed").slices(.{
        "",
        "\\u0041\\u007a",
        "\\u001f\\u0020\\u007e\\u007f",
        "\\u00",
        "\\u00zz",
        "\\u0066xsentinel-fuzz-secret-token",
        "\\\\u0041",
        "password: 'secret\\u0027suffix'",
        "password: \"secret\\u0022suffix\"",
        "vcr_0123456789\\u0041\\u0042\\u0043\\u0044",
    });
    try std.testing.fuzz({}, fuzzRedactionUnicodeEscapes, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").redaction_unicode_escapes.*),
    });
}

test "redact_error_detail masks escaped contextual prefix alongside escaped inner quote" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "{\"error\":{\"message\":\"\\u0070assword: 'alpha\\u0027omega'\"}}",
        "{\"error\":{\"message\":\"password\\u003a 'alpha\\u0027omega'\"}}",
        "{\"error\":{\"message\":\"\\u0070assword\\u003a\\u0020'alpha\\u0027omega'\"}}",
        "{\"error\":{\"message\":\"\\u0070assword: alpha\\u0020omega\"}}",
        "{\"error\":{\"message\":\"token=\\u0022alpha omega\\u0022\"}}",
        "{\"error\":{\"message\":\"password=\\u0027alpha omega\\u0027\"}}",
        "{\"error\":{\"message\":\"secret=\\u0022alpha omega\\u0022\"}}",
        "{\"error\":{\"message\":\"api_key=\\u0027alpha omega\\u0027\"}}",
        "{\"error\":{\"message\":\"password: \\\"alpha\\u005c\\\"omega\\\"\"}}",
        "{\"error\":{\"message\":\"password: 'alpha\\u0027beta' token=\\u0022gamma omega\\u0022\"}}",
    };
    for (cases) |raw| {
        const redacted = try redact_error_detail(alloc, raw, &.{});
        defer alloc.free(redacted);
        try std.testing.expect(std.mem.find(u8, redacted, "alpha") == null);
        try std.testing.expect(std.mem.find(u8, redacted, "omega") == null);
    }
}
