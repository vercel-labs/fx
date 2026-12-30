const std = @import("std");
const fmt_rt = @import("fmt_rt.zig");
const mem_utils = @import("mem_utils.zig");
const text_utils = @import("text_utils.zig");
const url_reader = @import("url_reader.zig");
const types = @import("types.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");

const Allocator = std.mem.Allocator;
const max_published_error_bytes: usize = 1024;
const max_recovery_diagnostic_bytes = types.provider_failure_detail_max_bytes;

pub fn formatSchemaDiagnostic(alloc: Allocator, detail: []const u8) !?[]u8 {
    if (detail.len == 0) return null;

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch return null;
    defer mem_utils.deinitParsed(parsed);

    const root = objectValue(parsed.value) orelse return null;
    const error_value = root.get("error") orelse return null;
    const error_object = objectValue(error_value) orelse return null;
    const message = stringField(error_object, "message");

    const param_path = if (error_object.get("param")) |param_value|
        try formatParamPath(alloc, param_value)
    else
        null;
    defer if (param_path) |path| alloc.free(path);

    const expected = stringField(error_object, "expected") orelse schemaKindAfter(message, "expected ");
    const received = stringField(error_object, "received") orelse schemaKindAfter(message, "received ");

    if (param_path == null and expected == null and received == null) return null;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);
    var wrote = false;
    if (param_path) |path| {
        if (path.len > 0) {
            try out.writer.writeAll("path=");
            try appendSafeToken(&out.writer, path);
            wrote = true;
        }
    }
    if (expected) |kind| {
        if (kind.len > 0) {
            if (wrote) try out.writer.writeByte(' ');
            try out.writer.writeAll("expected=");
            try appendSafeToken(&out.writer, kind);
            wrote = true;
        }
    }
    if (received) |kind| {
        if (kind.len > 0) {
            if (wrote) try out.writer.writeByte(' ');
            try out.writer.writeAll("received=");
            try appendSafeToken(&out.writer, kind);
            wrote = true;
        }
    }
    if (!wrote) {
        mem_utils.deinit_writer_allocating(&out);
        return null;
    }
    return try out.toOwnedSlice();
}

fn httpErrorTitle(status_code: u16) []const u8 {
    return if (status_code == 401 or status_code == 403) "API access denied" else "API request failed";
}

pub fn formatHttpErrorMessage(alloc: Allocator, status: std.http.Status, detail: []const u8) ![]u8 {
    const status_code = @backingInt(status);
    return formatHttpDiagnostic(alloc, status, detail, httpErrorTitle(status_code), max_published_error_bytes);
}

const HttpErrorNotice = struct {
    body: []u8,
    codes: []u8,
    /// The Token Pass cause a 403's JSON error message names, read from the
    /// provider's reply, never from a notice's text.
    denied: ?token_pass.DeniedCause = null,

    pub fn deinit(self: HttpErrorNotice, alloc: Allocator) void {
        alloc.free(self.body);
        alloc.free(self.codes);
    }
};

/// The provider's message for the transcript and the codes for its full-transcript row. Both are owned by `alloc`.
pub fn formatHttpErrorNotice(alloc: Allocator, status: std.http.Status, detail: []const u8) !HttpErrorNotice {
    const status_code = @backingInt(status);
    const parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch null;
    defer if (parsed) |value| mem_utils.deinitParsed(value);

    const error_object = if (parsed) |value| errorObjectOf(value.value) else null;
    const fields = if (error_object) |object| errorCodeAndMessage(object) else null;
    const message = nonEmptyText(if (fields) |found| found.message else null);
    const code = if (fields) |found| found.code else null;
    const provider = if (error_object) |object| (stringField(object, "provider") orelse providerFromGatewayMessage(message)) else null;

    const title = httpErrorTitle(status_code);
    const body_source = message orelse (if (error_object == null and detail.len > 0) detail else title);
    var body = try sanitizeExternalText(alloc, body_source, max_published_error_bytes);
    errdefer alloc.free(body);
    var denied: ?token_pass.DeniedCause = null;
    if (message) |text| {
        if (refusalCause(status_code, text)) |cause| {
            denied = cause;
            const with_rows = try fmt_rt.allocPrint(alloc, "{s}\n{s}", .{ body, token_pass.deniedActionRows(cause) });
            alloc.free(body);
            body = with_rows;
        }
    }

    var codes_out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&codes_out);
    try fmt_rt.print(&codes_out.writer, "HTTP {d}", .{status_code});
    if (code) |text| try fmt_rt.print(&codes_out.writer, " · {s}", .{text});
    if (provider) |text| try fmt_rt.print(&codes_out.writer, " · Provider: {s}", .{text});
    const codes_raw = try codes_out.toOwnedSlice();
    defer alloc.free(codes_raw);
    const codes = try sanitizeExternalText(alloc, codes_raw, max_published_error_bytes);

    return .{ .body = body, .codes = codes, .denied = denied };
}

fn errorObjectOf(root: std.json.Value) ?std.json.ObjectMap {
    const root_object = objectValue(root) orelse return null;
    const error_value = root_object.get("error") orelse return null;
    return objectValue(error_value);
}

const CodeAndMessage = struct { code: ?[]const u8, message: ?[]const u8 };

/// Some providers put their code and message only under `error.param`, so each falls back to it.
fn errorCodeAndMessage(error_object: std.json.ObjectMap) CodeAndMessage {
    const param_object = if (error_object.get("param")) |param_value| objectValue(param_value) else null;
    const code = stringField(error_object, "code") orelse
        stringField(error_object, "type") orelse
        if (param_object) |param| stringField(param, "name") else null;
    const message = nonEmptyText(stringField(error_object, "message")) orelse
        if (param_object) |param| nonEmptyText(stringField(param, "message")) else null;
    return .{ .code = code, .message = message };
}

fn nonEmptyText(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len > 0) value else null;
}

pub fn formatHttpRecoveryDiagnostic(alloc: Allocator, status: std.http.Status, detail: []const u8) ![]u8 {
    return formatHttpDiagnostic(alloc, status, detail, null, max_recovery_diagnostic_bytes);
}

/// The codes an error body uses when the account is out of credits or quota:
/// OpenAI's used-up quota, the AI Gateway's credits requirement, and the AI
/// Gateway's HTTP 402 for a team whose credit balance is not positive.
const out_of_credits_codes = [_][]const u8{ "insufficient_quota", "credit_card_required", "insufficient_funds" };

/// Whether an HTTP error body says the account is out of credits or quota,
/// read from the `error.code` or `error.type` its message shows.
pub fn namesOutOfCredits(alloc: Allocator, detail: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch return false;
    defer mem_utils.deinitParsed(parsed);
    const root = objectValue(parsed.value) orelse return false;
    const error_object = objectValue(root.get("error") orelse return false) orelse return false;
    const code = stringField(error_object, "code") orelse stringField(error_object, "type") orelse return false;
    for (out_of_credits_codes) |known| {
        if (std.mem.eql(u8, code, known)) return true;
    }
    return false;
}

/// Whether an HTTP error response definitively reports that `rejected_model`
/// is unavailable or missing: a supported rejection status (400, 404, or 422)
/// carrying a structured `model_not_found` code/type without a conflicting code,
/// or an HTTP 404 with no conflicting code whose message names `rejected_model`
/// directly as missing or unavailable.
pub fn namesModelNotFound(alloc: Allocator, status: std.http.Status, detail: []const u8, rejected_model: []const u8) bool {
    return modelNotFound(alloc, status, detail, rejected_model, .any);
}

/// Whether a refusal surely names `rejected_model` as missing: a structured
/// `model_not_found` code or type, or a message that ends with "not found" or
/// "does not exist". Any other wording, such as `Model '<id>' is not available
/// for image input`, can mean the model is there and refuses something the
/// request carries.
pub fn namesModelSurelyMissing(alloc: Allocator, status: std.http.Status, detail: []const u8, rejected_model: []const u8) bool {
    return modelNotFound(alloc, status, detail, rejected_model, .surely_missing);
}

/// Which message endings name the model as missing.
const MessageTail = enum {
    /// Every ending in `isExactModelMissingMessage`, with any text after it.
    any,
    /// "not found", "was not found", or "does not exist", with nothing after
    /// it but punctuation.
    surely_missing,
};

fn modelNotFound(alloc: Allocator, status: std.http.Status, detail: []const u8, rejected_model: []const u8, tail: MessageTail) bool {
    switch (status) {
        .not_found, .bad_request, .unprocessable_entity => {},
        else => return false,
    }
    if (detail.len == 0) return false;
    const parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch null;
    defer if (parsed) |value| mem_utils.deinitParsed(value);

    if (parsed) |value| {
        if (errorObjectOf(value.value)) |error_object| {
            const fields = errorCodeAndMessage(error_object);
            const err_type = stringField(error_object, "type");
            if (fields.code) |code| {
                if (std.mem.eql(u8, code, "model_not_found")) return true;
                if (status != .not_found or !isGenericNotFoundCode(code)) return false;
            }
            if (err_type) |kind| {
                if (std.mem.eql(u8, kind, "model_not_found")) return true;
                if (status != .not_found or !isGenericNotFoundType(kind)) return false;
            }
            if (status != .not_found) return false;
            const message = fields.message orelse return false;
            return isExactModelMissingMessage(message, rejected_model, tail);
        }
    }
    if (status != .not_found) return false;
    return isExactModelMissingMessage(detail, rejected_model, tail);
}

fn isGenericNotFoundCode(code: []const u8) bool {
    return std.mem.eql(u8, code, "not_found") or
        std.mem.eql(u8, code, "not_found_error") or
        std.mem.eql(u8, code, "invalid_request_error") or
        std.mem.eql(u8, code, "error");
}

fn isGenericNotFoundType(kind: []const u8) bool {
    return isGenericNotFoundCode(kind) or std.mem.eql(u8, kind, "AI_APICallError");
}

/// Matches only a precise 404 message naming `rejected_model` as missing
/// (e.g. `Model '<id>' not found` or `The model <id> does not exist`), never
/// unrelated sentences such as `Model configuration file not found` or
/// `Model pricing is not available`.
fn isExactModelMissingMessage(raw: []const u8, rejected_model: []const u8, tail: MessageTail) bool {
    if (rejected_model.len == 0) return false;
    var rest = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.startsWithIgnoreCase(rest, "the ")) {
        rest = std.mem.trimStart(u8, rest["the ".len..], " \t");
    }
    if (!std.ascii.startsWithIgnoreCase(rest, "model ")) return false;
    rest = std.mem.trimStart(u8, rest["model ".len..], " \t");

    // Strip optional matching quotes around the model ID.
    if (rest.len > 0 and (rest[0] == '\'' or rest[0] == '"' or rest[0] == '`')) {
        const quote = rest[0];
        rest = rest[1..];
        if (!std.mem.startsWith(u8, rest, rejected_model)) return false;
        rest = rest[rejected_model.len..];
        if (rest.len == 0 or rest[0] != quote) return false;
        rest = rest[1..];
    } else {
        if (!std.mem.startsWith(u8, rest, rejected_model)) return false;
        rest = rest[rejected_model.len..];
    }

    if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) return false;
    rest = std.mem.trimStart(u8, rest, " \t");
    const suffixes = [_][]const u8{
        "not found",
        "was not found",
        "does not exist",
        "is not available",
        "is unavailable",
        "no longer available",
    };
    for (suffixes) |suffix| {
        if (std.ascii.startsWithIgnoreCase(rest, suffix)) {
            const after = rest[suffix.len..];
            if (after.len == 0 or after[0] == '.' or after[0] == ' ' or after[0] == ',' or after[0] == ';' or after[0] == ':') {
                return switch (tail) {
                    .any => true,
                    .surely_missing => saysMissing(suffix) and std.mem.trim(u8, after, " \t\r\n.!,;:").len == 0,
                };
            }
        }
    }
    return false;
}

test "namesModelNotFound matches definitive model_not_found rejections only" {
    const alloc = std.testing.allocator;
    const alpha = "alpha-provider/model-alpha";
    try std.testing.expect(namesModelNotFound(alloc, .not_found,
        \\{"error":{"message":"Model 'alpha-provider/model-alpha' not found","type":"model_not_found","code":"model_not_found"}}
    , alpha));
    try std.testing.expect(namesModelNotFound(alloc, .bad_request,
        \\{"error":{"code":"model_not_found","message":"Model missing"}}
    , alpha));
    try std.testing.expect(namesModelNotFound(alloc, .unprocessable_entity,
        \\{"error":{"type":"model_not_found","message":"Model unavailable"}}
    , alpha));
    try std.testing.expect(namesModelNotFound(alloc, .not_found,
        \\{"error":{"type":"not_found_error","message":"The model alpha-provider/model-alpha does not exist"}}
    , alpha));
    try std.testing.expect(namesModelNotFound(alloc, .not_found, "Model 'alpha-provider/model-alpha' not found.", alpha));

    // Ordinary non-model refusals, non-model 404s, keyword-only 404s, wrong-model 404s, conflicting codes, and 5xx must not match.
    try std.testing.expect(!namesModelNotFound(alloc, .bad_request,
        \\{"error":{"message":"unsupported parameter"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .bad_request,
        \\{"error":{"type":"invalid_request_error","message":"Gateway-executed tool(s) are not available for this team"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found,
        \\{"error":{"type":"not_found_error","message":"Endpoint not found"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found, "Model configuration file not found", alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found, "Model pricing is not available", alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found,
        \\{"error":{"message":"Model configuration file not found"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found,
        \\{"error":{"message":"Model pricing is not available"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found,
        \\{"error":{"message":"Model catalog endpoint not found"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found,
        \\{"error":{"message":"No route for model list"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found,
        \\{"error":{"message":"Project not found for model alpha-provider/model-alpha"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found,
        \\{"error":{"message":"Model 'other/model' not found"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found,
        \\{"error":{"code":"endpoint_not_found","message":"Model 'alpha-provider/model-alpha' not found"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .service_unavailable,
        \\{"error":{"code":"model_not_found","message":"Model 'alpha-provider/model-alpha' not found"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .internal_server_error,
        \\{"error":{"type":"model_not_found","message":"Model 'alpha-provider/model-alpha' not found"}}
    , alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .service_unavailable, "Model temporarily unavailable", alpha));
    try std.testing.expect(!namesModelNotFound(alloc, .not_found, "", alpha));
}

fn saysMissing(ending: []const u8) bool {
    return std.mem.eql(u8, ending, "not found") or std.mem.eql(u8, ending, "was not found") or std.mem.eql(u8, ending, "does not exist");
}

test "only a structured code or a message that ends in not found surely names a missing model" {
    const alloc = std.testing.allocator;
    const alpha = "alpha-provider/model-alpha";
    const missing = [_][]const u8{
        \\{"error":{"message":"Model 'alpha-provider/model-alpha' not found","type":"model_not_found","param":{"modelId":"alpha-provider/model-alpha"}}}
        ,
        \\{"error":{"code":"model_not_found","message":"Model 'alpha-provider/model-alpha' is not available for image input"}}
        ,
        \\{"error":{"type":"not_found_error","message":"The model alpha-provider/model-alpha does not exist."}}
        ,
        "Model 'alpha-provider/model-alpha' not found.",
        "Model 'alpha-provider/model-alpha' was not found",
        "The model alpha-provider/model-alpha does not exist",
    };
    for (missing) |detail| try std.testing.expect(namesModelSurelyMissing(alloc, .not_found, detail, alpha));
    // A model id that names an input kind is still a missing model.
    try std.testing.expect(namesModelSurelyMissing(alloc, .not_found, "Model 'x/vision-file-1' not found", "x/vision-file-1"));
    // Any other wording may be about something the request carries.
    const maybe_input = [_][]const u8{
        "Model 'alpha-provider/model-alpha' is not available for image input",
        \\{"error":{"type":"not_found_error","message":"Model 'alpha-provider/model-alpha' is not available for image input"}}
        ,
        \\{"error":{"message":"Model 'alpha-provider/model-alpha' is unavailable with PDF files."}}
        ,
        "Model 'alpha-provider/model-alpha' not found for vision requests",
        "Model 'alpha-provider/model-alpha' is not available for multimodal requests",
        "Model 'alpha-provider/model-alpha' is not available with this content type",
        "Model 'alpha-provider/model-alpha' is not available for photos",
        "Model 'alpha-provider/model-alpha' is not available in this region",
        "Model 'alpha-provider/model-alpha' no longer available",
    };
    for (maybe_input) |detail| {
        try std.testing.expect(!namesModelSurelyMissing(alloc, .not_found, detail, alpha));
        // The model-pick wait reads them as before.
        try std.testing.expect(namesModelNotFound(alloc, .not_found, detail, alpha));
    }
}

test "namesOutOfCredits reads the credits and quota codes only" {
    const alloc = std.testing.allocator;
    try std.testing.expect(namesOutOfCredits(alloc,
        \\{"error":{"code":"credit_card_required","message":"Buy credits to use AI Gateway."}}
    ));
    try std.testing.expect(namesOutOfCredits(alloc,
        \\{"error":{"message":"AI Gateway requires a positive credit balance for all requests (including BYOK requests). Buy AI Gateway Credit at vercel.com.","type":"insufficient_funds"}}
    ));
    try std.testing.expect(namesOutOfCredits(alloc,
        \\{"error":{"type":"insufficient_quota","message":"You exceeded your current quota."}}
    ));
    try std.testing.expect(!namesOutOfCredits(alloc,
        \\{"error":{"code":"invalid_api_key","message":"Bad key."}}
    ));
    try std.testing.expect(!namesOutOfCredits(alloc, "credit_card_required"));
    try std.testing.expect(!namesOutOfCredits(alloc, ""));
}

/// Whether an HTTP error is AI Gateway's 429 for a used-up Token Pass 5-hour
/// limit, read from the message its body shows. Such a refusal lasts until
/// the window's reset, as a daily limit does until its own.
pub fn namesTokenPassWindowLimit(alloc: Allocator, status: std.http.Status, detail: []const u8) bool {
    if (status != .too_many_requests) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch return false;
    defer mem_utils.deinitParsed(parsed);
    const error_object = errorObjectOf(parsed.value) orelse return false;
    const message = errorCodeAndMessage(error_object).message orelse return false;
    return token_pass.namesWindowLimit(message);
}

test "namesTokenPassWindowLimit reads only AI Gateway's 429 for a used-up 5-hour limit" {
    const alloc = std.testing.allocator;
    const window_body =
        \\{"error":{"message":"Your Vercel Token Pass 5-hour limit is used up. It resets in 3h 13m (2026-12-14T23:12:30Z). Upgrade to Token Pass Plus to remove the 5-hour limit: https://vercel.com/acme/~/ai-gateway/token-pass.","type":"rate_limit_exceeded","param":{"name":"RateLimitExceededError","statusCode":429}}}
    ;
    try std.testing.expect(namesTokenPassWindowLimit(alloc, .too_many_requests, window_body));
    // Every other rate limit shares the window's type.
    try std.testing.expect(!namesTokenPassWindowLimit(alloc, .too_many_requests,
        \\{"error":{"message":"Rate limit exceeded","type":"rate_limit_exceeded"}}
    ));
    try std.testing.expect(!namesTokenPassWindowLimit(alloc, .forbidden, window_body));
    try std.testing.expect(!namesTokenPassWindowLimit(alloc, .too_many_requests, "Your Vercel Token Pass 5-hour limit is used up."));
    try std.testing.expect(!namesTokenPassWindowLimit(alloc, .too_many_requests, ""));
}

/// What an error body's message says when it gives no reason: nothing, or
/// only the words of HTTP 400 itself.
const no_cause_messages = [_][]const u8{ "", "Bad Request" };
/// The AI SDK names its error before the provider's message.
const sdk_error_prefix = "AI_APICallError:";

/// Whether an HTTP error body gives no reason for the refusal: a JSON body
/// whose `error.message` is missing or says only what the status does, or a
/// plain text body that says no more. Some providers refuse a request past
/// their context window this way.
pub fn namesNoCause(alloc: Allocator, detail: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch return saysOnlyTheStatus(detail);
    defer mem_utils.deinitParsed(parsed);
    const root = objectValue(parsed.value) orelse return false;
    const error_object = objectValue(root.get("error") orelse return false) orelse return false;
    return saysOnlyTheStatus(stringField(error_object, "message") orelse "");
}

/// Whether `message` says nothing more than HTTP 400 itself, once the AI
/// SDK's name for its error is off.
fn saysOnlyTheStatus(message: []const u8) bool {
    var text = std.mem.trim(u8, message, " \t\r\n");
    if (std.mem.startsWith(u8, text, sdk_error_prefix)) text = std.mem.trim(u8, text[sdk_error_prefix.len..], " \t\r\n");
    for (no_cause_messages) |bare| {
        if (std.ascii.eqlIgnoreCase(text, bare)) return true;
    }
    return false;
}

test "namesNoCause reads only a refusal that gives no reason" {
    const alloc = std.testing.allocator;
    try std.testing.expect(namesNoCause(alloc,
        \\{"error":{"message":"Bad Request","type":"AI_APICallError","param":{"statusCode":400}},"providerMetadata":{"gateway":{}}}
    ));
    try std.testing.expect(namesNoCause(alloc,
        \\{"error":{"message":"AI_APICallError: Bad Request"}}
    ));
    try std.testing.expect(namesNoCause(alloc,
        \\{"error":{"type":"invalid_request_error"}}
    ));
    try std.testing.expect(namesNoCause(alloc,
        \\{"error":{"message":"  "}}
    ));
    try std.testing.expect(!namesNoCause(alloc,
        \\{"error":{"message":"refused for the test"}}
    ));
    try std.testing.expect(!namesNoCause(alloc,
        \\{"error":{"message":"Bad Request: invalid tool schema"}}
    ));
    // A provider that answers in plain text, or with no body at all.
    try std.testing.expect(namesNoCause(alloc, "Bad Request"));
    try std.testing.expect(namesNoCause(alloc, " bad request\n"));
    try std.testing.expect(namesNoCause(alloc, "AI_APICallError: Bad Request"));
    try std.testing.expect(namesNoCause(alloc, ""));
    try std.testing.expect(!namesNoCause(alloc, "Bad Request: prompt has an unsupported part"));
    try std.testing.expect(!namesNoCause(alloc, "<html><body>400 Bad Request</body></html>"));
    // Valid JSON that is no error body names nothing either way.
    try std.testing.expect(!namesNoCause(alloc, "\"Bad Request\""));
    try std.testing.expect(!namesNoCause(alloc,
        \\{"error":"Bad Request"}
    ));
}

/// What the AI Gateway says when it sent a GPT-6 request on to a fallback
/// provider that takes no effort update messages: the model's own provider
/// failed, and the fallback refused the updates.
const effort_update_refusal_type = "AI_UnsupportedFunctionalityError";
const effort_update_refusal_message = "Configuration updates are only supported by GPT-6 and later models";
const effort_update_refusal_functionality = "Message-level reasoningEffortUpdate";

/// Whether an HTTP 400 body is that refusal: its `error.type` names the
/// unsupported functionality, and its message or `param.functionality` names
/// the effort update.
pub fn refusesEffortUpdates(alloc: Allocator, detail: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch return false;
    defer mem_utils.deinitParsed(parsed);
    const root = objectValue(parsed.value) orelse return false;
    const error_object = objectValue(root.get("error") orelse return false) orelse return false;
    const kind = stringField(error_object, "type") orelse return false;
    if (!std.mem.eql(u8, kind, effort_update_refusal_type)) return false;
    if (stringField(error_object, "message")) |message| {
        if (std.mem.eql(u8, message, effort_update_refusal_message)) return true;
    }
    const param = objectValue(error_object.get("param") orelse return false) orelse return false;
    const functionality = stringField(param, "functionality") orelse return false;
    return std.mem.eql(u8, functionality, effort_update_refusal_functionality);
}

test "refusesEffortUpdates reads only the fallback's refusal of effort updates" {
    const alloc = std.testing.allocator;
    try std.testing.expect(refusesEffortUpdates(alloc,
        \\{"error":{"message":"Configuration updates are only supported by GPT-6 and later models","type":"AI_UnsupportedFunctionalityError","param":{"functionality":"Message-level reasoningEffortUpdate"}},"providerMetadata":{"gateway":{"routing":{"fallbacksAvailable":["bedrock"]}}}}
    ));
    try std.testing.expect(refusesEffortUpdates(alloc,
        \\{"error":{"message":"Updates are not supported here.","type":"AI_UnsupportedFunctionalityError","param":{"functionality":"Message-level reasoningEffortUpdate"}}}
    ));
    // Another unsupported feature, another type, or no JSON is no refusal.
    try std.testing.expect(!refusesEffortUpdates(alloc,
        \\{"error":{"message":"Image input is not supported","type":"AI_UnsupportedFunctionalityError","param":{"functionality":"image input"}}}
    ));
    try std.testing.expect(!refusesEffortUpdates(alloc,
        \\{"error":{"message":"Configuration updates are only supported by GPT-6 and later models","type":"invalid_request_error"}}
    ));
    try std.testing.expect(!refusesEffortUpdates(alloc, "Configuration updates are only supported by GPT-6 and later models"));
    try std.testing.expect(!refusesEffortUpdates(alloc, ""));
}

/// The most bytes of an input that `fuzzRefusesEffortUpdates` reads, one less than its buffer.
/// A saved input past it reads as empty.
const effort_update_refusal_buffer_bytes = 4095;

fn fuzzRefusesEffortUpdates(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [effort_update_refusal_buffer_bytes + 1]u8 = undefined;
    const detail = buffer[0..@intCast(smith.slice(buffer[0..effort_update_refusal_buffer_bytes]))];
    if (!refusesEffortUpdates(alloc, detail)) return;
    // Only a whole JSON body is a refusal: the same body with bytes after
    // it, or without its last one, is none.
    try std.testing.expect(std.json.validate(alloc, detail) catch false);
    buffer[detail.len] = 'x';
    try std.testing.expect(!refusesEffortUpdates(alloc, buffer[0 .. detail.len + 1]));
    const body = std.mem.trimEnd(u8, detail, " \t\r\n");
    try std.testing.expect(!refusesEffortUpdates(alloc, body[0 .. body.len - 1]));
}

test "an effort update refusal is read or refused on fuzzed Gateway error bodies" {
    try std.testing.fuzz({}, fuzzRefusesEffortUpdates, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            \\{"error":{"message":"Configuration updates are only supported by GPT-6 and later models","type":"AI_UnsupportedFunctionalityError","param":{"functionality":"Message-level reasoningEffortUpdate"}}}
            ,
            \\{"error":{"message":"Updates are not supported here.","type":"AI_UnsupportedFunctionalityError","param":{"functionality":"Message-level reasoningEffortUpdate"}}}
            ,
            \\{"error":{"message":"Image input is not supported","type":"AI_UnsupportedFunctionalityError","param":{"functionality":"image input"}}}
            ,
            \\{"error":{"type":"AI_UnsupportedFunctionalityError","param":"Message-level reasoningEffortUpdate"}}
            ,
            \\{"error":"AI_UnsupportedFunctionalityError"}
            ,
            \\[{"error":{"type":"AI_UnsupportedFunctionalityError"}}]
            ,
            "",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").effort_update_refusal.*),
    });
}

test "every saved input of the effort_update_refusal fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").effort_update_refusal, effort_update_refusal_buffer_bytes);
}

/// The bytes `appendSafeToken` writes, and the `name=` and space around them.
fn isSchemaDiagnosticByte(byte: u8) bool {
    return switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '[', ']', '=', ' ' => true,
        else => false,
    };
}

/// The most bytes of an input that `fuzzFormatSchemaDiagnostic` reads. A saved input past it
/// reads as empty.
const schema_diagnostic_buffer_bytes = 4096;

fn fuzzFormatSchemaDiagnostic(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [schema_diagnostic_buffer_bytes]u8 = undefined;
    const detail = buffer[0..@intCast(smith.slice(&buffer))];
    const diagnostic = (try formatSchemaDiagnostic(alloc, detail)) orelse return;
    defer alloc.free(diagnostic);
    // Only a whole JSON body names a schema problem, and every name in it
    // went through the safe token writer.
    try std.testing.expect(std.json.validate(alloc, detail) catch false);
    try std.testing.expect(diagnostic.len > 0);
    for (diagnostic) |byte| try std.testing.expect(isSchemaDiagnosticByte(byte));
}

test "a schema diagnostic is safe tokens or nothing on fuzzed Gateway error bodies" {
    try std.testing.fuzz({}, fuzzFormatSchemaDiagnostic, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            \\{"error":{"message":"Invalid input: expected string, received number","param":["messages",0,"content"]}}
            ,
            \\{"error":{"message":"bad","param":[{"path":["tools",3,{"param":"name"}]}],"expected":"array","received":"object"}}
            ,
            \\{"error":{"param":{"path":{"path":{"path":{"path":{"path":{"path":{"path":{"path":{"path":{"path":{"path":{"path":{"path":{"path":{"path":{"path":{"path":"deep"}}}}}}}}}}}}}}}}}}}
            ,
            \\{"error":{"param":["\u001b[31m",1e400,-0,null,true]}}
            ,
            \\{"error":{"message":"expected `` received '"}}
            ,
            \\{"error":"expected string"}
            ,
            "",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").schema_diagnostic.*),
    });
}

test "every saved input of the schema_diagnostic fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").schema_diagnostic, schema_diagnostic_buffer_bytes);
}

/// The statuses the HTTP error seeds run at, besides the 403 every input runs as: 401, the other status
/// titled "API access denied", and other client and server errors.
const http_error_seed_statuses = [_]u10{ 400, 401, 402, 429, 500, 503 };

/// Each of `bodies` as the HTTP error fuzz targets read it, a slice and then the status, once at each of
/// `statuses`.
fn httpErrorSeeds(comptime bodies: anytype, comptime statuses: []const u10) [bodies.len * statuses.len][]const u8 {
    return comptime seeds: {
        var out: [bodies.len * statuses.len][]const u8 = undefined;
        for (0..bodies.len) |b| {
            for (statuses, 0..) |status, i| {
                out[b * statuses.len + i] = @import("fuzz_seed").encode(&.{ .{ .bytes = bodies[b] }, .{ .int = status } });
            }
        }
        break :seeds out;
    };
}

/// The most bytes of an input that `fuzzFormatHttpErrorNotice` reads. A saved input past it
/// reads as empty.
const http_error_notice_buffer_bytes = 4096;

fn fuzzFormatHttpErrorNotice(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [http_error_notice_buffer_bytes]u8 = undefined;
    const detail = buffer[0..@intCast(smith.slice(&buffer))];
    const status: std.http.Status = @fromBackingInt(smith.valueRangeAtMost(u10, 100, 599));
    // Every input also runs as a 403, the only status that adds Token Pass rows.
    for ([_]std.http.Status{ status, .forbidden }) |each| {
        const notice = try formatHttpErrorNotice(alloc, each, detail);
        defer notice.deinit(alloc);
        // The provider's text is bounded and draws as it is; only the Token
        // Pass rows fx writes after it start a new line.
        const first_line = notice.body[0 .. std.mem.findScalar(u8, notice.body, '\n') orelse notice.body.len];
        try std.testing.expect(first_line.len <= max_published_error_bytes);
        try std.testing.expect(text_utils.isTerminalSafe(first_line));
        if (each != .forbidden) try std.testing.expectEqual(notice.body.len, first_line.len);
        try std.testing.expect(notice.codes.len <= max_published_error_bytes);
        try std.testing.expect(text_utils.isTerminalSafe(notice.codes));
        try std.testing.expect(std.mem.startsWith(u8, notice.codes, "HTTP "));
    }
}

test "an HTTP error notice stays bounded and terminal-safe on fuzzed error bodies" {
    const seeds = httpErrorSeeds(.{
        \\{"error":{"message":"Your Vercel Token Pass credits are used up until your next billing cycle.","type":"no_providers_available"}}
        ,
        \\{"error":{"message":"","param":{"message":"Restricted.","name":"AccessError"},"provider":"bedrock"}}
        ,
        \\{"error":{"code":"insufficient_quota","message":"\u001b]52;c;aGk=\u0007 sk-proj-abcdefghijklmnopqrstuvwxyz0123456789"}}
        ,
        \\{"error":{"message":"No provider available. Provider: openai"}}
        ,
        \\{"error":[1,2,3]}
        ,
        "plain text \x1b[2J from a proxy",
        "",
        "\xff\x00{",
    }, &http_error_seed_statuses);
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzFormatHttpErrorNotice, &seeds);
    try std.testing.fuzz({}, fuzzFormatHttpErrorNotice, .{ .corpus = &(seeds ++ @import("fuzz_corpus").http_error_notice.*) });
}

test "every saved input of the http_error_notice fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").http_error_notice, http_error_notice_buffer_bytes);
}

/// The most bytes of an input that `fuzzNamesOutOfCredits` reads, one less than its buffer.
/// A saved input past it reads as empty.
const out_of_credits_buffer_bytes = 4095;

fn fuzzNamesOutOfCredits(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [out_of_credits_buffer_bytes + 1]u8 = undefined;
    const detail = buffer[0..@intCast(smith.slice(buffer[0..out_of_credits_buffer_bytes]))];
    if (!namesOutOfCredits(alloc, detail)) return;
    // Only a whole JSON body names the code: the same body with bytes after
    // it, or without its last one, is none.
    try std.testing.expect(std.json.validate(alloc, detail) catch false);
    buffer[detail.len] = 'x';
    try std.testing.expect(!namesOutOfCredits(alloc, buffer[0 .. detail.len + 1]));
    const body = std.mem.trimEnd(u8, detail, " \t\r\n");
    try std.testing.expect(!namesOutOfCredits(alloc, body[0 .. body.len - 1]));
}

test "an out-of-credits code is read or refused on fuzzed Gateway error bodies" {
    try std.testing.fuzz({}, fuzzNamesOutOfCredits, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            \\{"error":{"code":"credit_card_required","message":"Buy credits to use AI Gateway."}}
            ,
            \\{"error":{"type":"insufficient_quota","message":"You exceeded your current quota."}}
            ,
            \\{"error":{"code":7,"type":"insufficient_quota"}}
            ,
            \\{"error":{"code":"invalid_api_key"}}
            ,
            \\{"error":"credit_card_required"}
            ,
            \\[{"error":{"code":"credit_card_required"}}]
            ,
            "",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").out_of_credits.*),
    });
}

test "every saved input of the out_of_credits fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").out_of_credits, out_of_credits_buffer_bytes);
}

/// The most bytes of an input that `fuzzNamesNoCause` reads, one less than its buffer.
/// A saved input past it reads as empty.
const no_cause_buffer_bytes = 4095;

fn fuzzNamesNoCause(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [no_cause_buffer_bytes + 1]u8 = undefined;
    const detail = buffer[0..@intCast(smith.slice(buffer[0..no_cause_buffer_bytes]))];
    if (!namesNoCause(alloc, detail)) return;
    // A body that gives no reason is a whole JSON error body or text with no
    // more than the status's words, so one more byte after it, or one fewer
    // at its end, gives a reason or is no body fx reads.
    buffer[detail.len] = 'x';
    try std.testing.expect(!namesNoCause(alloc, buffer[0 .. detail.len + 1]));
    const body = std.mem.trimEnd(u8, detail, " \t\r\n");
    if (body.len > 0) try std.testing.expect(!namesNoCause(alloc, body[0 .. body.len - 1]));
}

test "a refusal that gives no reason is read or refused on fuzzed Gateway error bodies" {
    try std.testing.fuzz({}, fuzzNamesNoCause, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            \\{"error":{"message":"Bad Request","type":"AI_APICallError"}}
            ,
            \\{"error":{"message":"AI_APICallError: Bad Request"}}
            ,
            \\{"error":{"message":"refused for the test"}}
            ,
            \\{"error":{"message":7}}
            ,
            \\{"error":"Bad Request"}
            ,
            \\[{"error":{"message":"Bad Request"}}]
            ,
            "",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").no_cause.*),
    });
}

test "every saved input of the no_cause fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").no_cause, no_cause_buffer_bytes);
}

/// The most bytes of an input that `fuzzFormatHttpDiagnostic` reads. A saved input past it
/// reads as empty.
const http_diagnostic_buffer_bytes = 4096;

fn fuzzFormatHttpDiagnostic(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [http_diagnostic_buffer_bytes]u8 = undefined;
    const detail = buffer[0..@intCast(smith.slice(&buffer))];
    const status: std.http.Status = @fromBackingInt(smith.valueRangeAtMost(u10, 100, 599));
    for ([_]std.http.Status{ status, .forbidden }) |each| {
        const title = httpErrorTitle(@backingInt(each));
        const message = try formatHttpErrorMessage(alloc, each, detail);
        defer alloc.free(message);
        try std.testing.expect(message.len <= max_published_error_bytes);
        try std.testing.expect(text_utils.isTerminalSafe(message));
        try std.testing.expect(std.mem.startsWith(u8, message, title) or std.mem.startsWith(u8, message, "HTTP "));

        const recovery = try formatHttpRecoveryDiagnostic(alloc, each, detail);
        defer alloc.free(recovery);
        try std.testing.expect(recovery.len <= max_recovery_diagnostic_bytes);
        try std.testing.expect(text_utils.isTerminalSafe(recovery));
        try std.testing.expect(std.mem.startsWith(u8, recovery, "HTTP "));
    }
}

test "an HTTP diagnostic stays bounded and terminal-safe on fuzzed error bodies" {
    const seeds = httpErrorSeeds(.{
        \\{"error":{"message":"Your Vercel Token Pass credits are used up until your next billing cycle.","type":"no_providers_available"}}
        ,
        \\{"error":{"code":"invalid_request_error","message":"invalid_request_error","provider":"anthropic"}}
        ,
        \\{"error":{"param":{"name":"AI_APICallError","message":"\u009b31m upstream failed"}}}
        ,
        \\{"error":{"message":"api key sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789 rejected"}}
        ,
        \\{"error":null}
        ,
        "<html>\x1b[2J 502 Bad Gateway</html>",
        "",
        "\xff\x00{",
    }, &http_error_seed_statuses);
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzFormatHttpDiagnostic, &seeds);
    try std.testing.fuzz({}, fuzzFormatHttpDiagnostic, .{ .corpus = &(seeds ++ @import("fuzz_corpus").http_diagnostic.*) });
}

test "every saved input of the http_diagnostic fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").http_diagnostic, http_diagnostic_buffer_bytes);
}

fn formatHttpDiagnostic(
    alloc: Allocator,
    status: std.http.Status,
    detail: []const u8,
    title: ?[]const u8,
    max_bytes: usize,
) ![]u8 {
    if (detail.len == 0) return alloc.print("HTTP {d}", .{@backingInt(status)});

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    defer mem_utils.deinitParsed(parsed);

    const root = objectValue(parsed.value) orelse
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    const error_value = root.get("error") orelse
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    const error_object = objectValue(error_value) orelse
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    const fields = errorCodeAndMessage(error_object);
    const code = fields.code;
    const message = fields.message;
    const provider = stringField(error_object, "provider") orelse providerFromGatewayMessage(message);

    const status_code = @backingInt(status);
    const raw = try formatParsedHttpMessage(alloc, title, status_code, provider, code, message);
    defer alloc.free(raw);
    if (message) |m| if (refusalCause(status_code, m)) |c| {
        const hint = token_pass.deniedHint(c);
        if (4 + hint.len < max_bytes) {
            const base = try sanitizeExternalText(alloc, raw, max_bytes - 4 - hint.len);
            defer alloc.free(base);
            return std.mem.concat(alloc, u8, &.{ base, " · ", hint });
        }
    };
    return sanitizeExternalText(alloc, raw, max_bytes);
}

fn formatParsedHttpMessage(
    alloc: Allocator,
    title: ?[]const u8,
    status_code: u16,
    provider: ?[]const u8,
    code: ?[]const u8,
    message: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);

    if (title) |title_text| {
        try out.writer.print("{s} · ", .{title_text});
    }
    try out.writer.print("HTTP {d}", .{status_code});

    if (provider) |provider_text| {
        try out.writer.print(" · Provider: {s}", .{provider_text});
    }
    if (code) |code_text| {
        try out.writer.print(" · {s}", .{code_text});
        if (message) |message_text| {
            if (!std.mem.eql(u8, code_text, message_text)) {
                try out.writer.print(": {s}", .{message_text});
            }
        }
    } else if (message) |message_text| {
        try out.writer.print(" · {s}", .{message_text});
    }
    return out.toOwnedSlice();
}

/// The Token Pass cause of a refusal, for the team of the process's AI
/// Gateway credential (`token_pass.refusalCause`). Only AI Gateway sends the
/// words the causes match.
fn refusalCause(status_code: u16, message: []const u8) ?token_pass.DeniedCause {
    if (status_code != 402 and status_code != 403) return null;
    return token_pass.refusalCause(status_code, message, status_code == 402 and token_pass_team.hasPass());
}

test "a Token Pass 403 names what to do next" {
    const alloc = std.testing.allocator;
    // AI Gateway's words for a used-up pass on a request that cannot fall back.
    const used_up = try formatHttpErrorMessage(alloc, .forbidden,
        \\{"error":{"message":"Your Vercel Token Pass credits are used up until your next billing cycle. Token Pass requests fail rather than falling back to AI Gateway credits.","type":"no_providers_available"}}
    );
    defer alloc.free(used_up);
    try std.testing.expectEqualStrings("API access denied · HTTP 403 · no_providers_available: Your Vercel Token Pass credits are used up until your next billing cycle. " ++
        "Token Pass requests fail rather than falling back to AI Gateway credits. · See when Token Pass credit resets in the Token Pass tab at " ++ token_pass.dashboard_url ++ ".", used_up);

    const no_pass = try formatHttpErrorMessage(alloc, .forbidden,
        \\{"error":{"message":"This model requires an active Vercel Token Pass.","type":"no_providers_available"}}
    );
    defer alloc.free(no_pass);
    try std.testing.expect(std.mem.find(u8, no_pass, "with fx teams or /login") != null);
    try std.testing.expect(std.mem.find(u8, no_pass, token_pass.dashboard_url) != null);

    // The same text with another status is not a Token Pass denial.
    const other_status = try formatHttpErrorMessage(alloc, .bad_request,
        \\{"error":{"message":"Your Vercel Token Pass credits are used up until your next billing cycle.","type":"no_providers_available"}}
    );
    defer alloc.free(other_status);
    try std.testing.expect(std.mem.find(u8, other_status, "See when Token Pass credit resets") == null);
}

test "AI Gateway's balance 402 tells a team with Token Pass that its pass credit is used up" {
    const alloc = std.testing.allocator;
    defer token_pass_team.clear();
    const balance =
        \\{"error":{"message":"AI Gateway requires a positive credit balance for all requests (including BYOK requests). Buy AI Gateway Credit at https://vercel.com/acme/~/ai-gateway?modal=top-up.","type":"insufficient_funds"}}
    ;
    const hint = " · See when Token Pass credit resets in the Token Pass tab at " ++ token_pass.dashboard_url ++ ".";

    // A team without Token Pass gets AI Gateway's words alone.
    token_pass_team.clear();
    const plain = try formatHttpErrorMessage(alloc, .payment_required, balance);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "Token Pass") == null);

    token_pass_team.publishAnswer(.has_pass, true);
    const used_up = try formatHttpErrorMessage(alloc, .payment_required, balance);
    defer alloc.free(used_up);
    try std.testing.expect(std.mem.endsWith(u8, used_up, hint));
    const notice = try formatHttpErrorNotice(alloc, .payment_required, balance);
    defer notice.deinit(alloc);
    try std.testing.expectEqual(token_pass.DeniedCause.credit_used_up, notice.denied.?);
    try std.testing.expect(std.mem.find(u8, notice.body, "See when Token Pass credit resets") != null);
}

test "formatHttpErrorNotice falls back to the param when the message is empty" {
    const alloc = std.testing.allocator;
    const notice = try formatHttpErrorNotice(alloc, .forbidden,
        \\{"error":{"message":"","param":{"message":"Restricted."}}}
    );
    defer notice.deinit(alloc);
    try std.testing.expectEqualStrings("Restricted.", notice.body);
}

test "an HTTP error text leaves out a link that its cut would split" {
    const alloc = std.testing.allocator;
    const link = "https://example.com/" ++ text_utils.repeat("a", 60);
    // Every word is the link, so a cut that splits a word splits a link.
    const body = "{\"error\":{\"message\":\"" ++ text_utils.repeat(link ++ " ", 20) ++ "\"}}";
    const recovery = try formatHttpRecoveryDiagnostic(alloc, .bad_request, body);
    defer alloc.free(recovery);
    const message = try formatHttpErrorMessage(alloc, .bad_request, body);
    defer alloc.free(message);
    const notice = try formatHttpErrorNotice(alloc, .bad_request, body);
    defer notice.deinit(alloc);
    const Case = struct { text: []const u8, limit: usize };
    for ([_]Case{
        .{ .text = recovery, .limit = max_recovery_diagnostic_bytes },
        .{ .text = message, .limit = max_published_error_bytes },
        .{ .text = notice.body, .limit = max_published_error_bytes },
    }) |case| {
        errdefer std.debug.print("text: {s}\n", .{case.text});
        try std.testing.expect(case.text.len <= case.limit);
        try std.testing.expect(std.mem.endsWith(u8, case.text, link ++ "..."));
    }
}

fn formatFallbackBounded(
    alloc: Allocator,
    status: std.http.Status,
    detail: []const u8,
    max_bytes: usize,
) ![]u8 {
    if (detail.len == 0) return alloc.print("HTTP {d}", .{@backingInt(status)});
    const raw = try alloc.print("HTTP {d}: {s}", .{ @backingInt(status), detail });
    defer alloc.free(raw);
    return sanitizeExternalText(alloc, raw, max_bytes);
}

fn sanitizeExternalText(alloc: Allocator, raw: []const u8, max_bytes: usize) ![]u8 {
    // A provider can quote a key it cut short itself, such as `ghp_ab12...`,
    // which `maskSecrets` finds only whole. A later cut that drops the `...`
    // would leave a start that no mask finds, so both forms go here (RULES S3).
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const masked = try url_reader.maskForDisplay(arena, raw);
    // Each cut keeps a link whole or leaves it out. The first one bounds the
    // text to encode, and the second one bounds the escapes the encoding adds.
    const kept = text_utils.cutOutsideLinks(try arena.alloc(u8, max_bytes), masked);
    const encoded = try text_utils.encodeTerminalSafe(arena, kept, std.math.maxInt(usize));
    return alloc.dupe(u8, text_utils.cutOutsideLinks(try arena.alloc(u8, max_bytes), encoded.bytes));
}

fn objectValue(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

/// A provider's error body can nest `path` and `param` without end. Past this
/// many levels fx shows no path, so the walk cannot run out of stack.
const max_param_path_depth = 16;

fn formatParamPath(alloc: Allocator, value: std.json.Value) !?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);
    if (!try writeParamPath(&out.writer, value, 0)) {
        mem_utils.deinit_writer_allocating(&out);
        return null;
    }
    return try out.toOwnedSlice();
}

fn writeParamPath(writer: *std.Io.Writer, value: std.json.Value, depth: usize) !bool {
    if (depth == max_param_path_depth) return false;
    switch (value) {
        .string => |text| {
            if (text.len == 0) return false;
            try appendSafeToken(writer, text);
            return true;
        },
        .array => |array| {
            if (array.items.len == 0) return false;
            for (array.items, 0..) |item, i| {
                if (i > 0) try writer.writeByte('.');
                switch (item) {
                    .string => |text| try appendSafeToken(writer, text),
                    .integer => |number| try writer.print("{d}", .{number}),
                    .number_string => |raw| try appendSafeToken(writer, raw),
                    .object => |object| {
                        if (object.get("path")) |path| {
                            if (!try writeParamPath(writer, path, depth + 1)) try writer.writeAll("object");
                        } else if (object.get("param")) |param| {
                            if (!try writeParamPath(writer, param, depth + 1)) try writer.writeAll("object");
                        } else {
                            try writer.writeAll("object");
                        }
                    },
                    else => try writer.writeAll(jsonKindName(item)),
                }
            }
            return true;
        },
        .object => |object| {
            if (object.get("path")) |path| return writeParamPath(writer, path, depth + 1);
            if (object.get("param")) |param| return writeParamPath(writer, param, depth + 1);
            return false;
        },
        else => return false,
    }
}

fn schemaKindAfter(message: ?[]const u8, marker: []const u8) ?[]const u8 {
    const text = message orelse return null;
    const marker_index = std.mem.find(u8, text, marker) orelse return null;
    var start = marker_index + marker.len;
    while (start < text.len and (text[start] == ' ' or text[start] == '\'' or text[start] == '"' or text[start] == '`')) : (start += 1) {}
    var end = start;
    while (end < text.len) : (end += 1) {
        switch (text[end]) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => {},
            else => break,
        }
    }
    if (end == start) return null;
    return text[start..end];
}

fn appendSafeToken(writer: *std.Io.Writer, raw: []const u8) !void {
    var wrote = false;
    var last_was_underscore = false;
    for (raw) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '[', ']' => {
                try writer.writeByte(c);
                wrote = true;
                last_was_underscore = c == '_';
            },
            else => {
                if (!last_was_underscore) {
                    try writer.writeByte('_');
                    wrote = true;
                    last_was_underscore = true;
                }
            },
        }
    }
    if (!wrote) try writer.writeAll("unknown");
}

pub fn jsonKindName(value: std.json.Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "bool",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

fn providerFromGatewayMessage(message: ?[]const u8) ?[]const u8 {
    const text = message orelse return null;
    const marker = "Providers considered: ";
    const start = std.mem.find(u8, text, marker) orelse return null;
    const provider_text = trimBreakWhitespace(text[start + marker.len ..]);
    var end: usize = 0;
    while (end < provider_text.len) : (end += 1) {
        switch (provider_text[end]) {
            '.', '\n', '\r', '\t' => break,
            else => {},
        }
    }
    if (end == 0) return null;
    return provider_text[0..end];
}

fn trimBreakWhitespace(text: []const u8) []const u8 {
    var index: usize = 0;
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
    return text[index..];
}

test "formatHttpErrorMessage renders restricted provider details without raw JSON" {
    const detail =
        \\{"error":{"code":"RestrictedProvidersError","message":"demo account is restricted from provider wafer","provider":"wafer"}}
    ;
    const line = try formatHttpErrorMessage(std.testing.allocator, .forbidden, detail);
    defer std.testing.allocator.free(line);

    try std.testing.expectEqualStrings(
        "API access denied · HTTP 403 · Provider: wafer · RestrictedProvidersError: demo account is restricted from provider wafer",
        line,
    );
}

test "formatHttpErrorMessage renders live restricted provider body shape" {
    const detail =
        \\{"error":{"message":"Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer","type":"no_providers_available","param":{"name":"RestrictedProvidersError","message":"Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer"}},"providerMetadata":{"gateway":{"routing":{}}}}
    ;
    const line = try formatHttpErrorMessage(std.testing.allocator, .forbidden, detail);
    defer std.testing.allocator.free(line);

    try std.testing.expectEqualStrings(
        "API access denied · HTTP 403 · Provider: wafer · no_providers_available: Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer",
        line,
    );
}

test "formatHttpErrorMessage renders API key and credits setup bodies" {
    const api_key_detail =
        \\{"error":{"code":"api_key_required","message":"Set AI_GATEWAY_API_KEY to use this endpoint."}}
    ;
    const api_key_line = try formatHttpErrorMessage(std.testing.allocator, .unauthorized, api_key_detail);
    defer std.testing.allocator.free(api_key_line);
    try std.testing.expectEqualStrings(
        "API access denied · HTTP 401 · api_key_required: Set AI_GATEWAY_API_KEY to use this endpoint.",
        api_key_line,
    );

    const credits_detail =
        \\{"error":{"code":"credit_card_required","message":"Buy credits to use AI Gateway."}}
    ;
    const credits_line = try formatHttpErrorMessage(std.testing.allocator, .forbidden, credits_detail);
    defer std.testing.allocator.free(credits_line);
    try std.testing.expectEqualStrings(
        "API access denied · HTTP 403 · credit_card_required: Buy credits to use AI Gateway.",
        credits_line,
    );
}

test "formatHttpErrorMessage masks structured and fallback secrets" {
    const alloc = std.testing.allocator;
    const secret = "abcdefghijklmnop";
    const structured_detail =
        \\{"error":{"code":"provider_error","message":"AI_GATEWAY_API_KEY=abcdefghijklmnop"}}
    ;
    const structured = try formatHttpErrorMessage(alloc, .service_unavailable, structured_detail);
    defer alloc.free(structured);
    try std.testing.expectEqualStrings(
        "API request failed · HTTP 503 · provider_error: AI_GATEWAY_API_KEY=[redacted]",
        structured,
    );
    try std.testing.expect(std.mem.find(u8, structured, secret) == null);

    const fallback = try formatHttpErrorMessage(
        alloc,
        .service_unavailable,
        "API_KEY=abcdefghijklmnop",
    );
    defer alloc.free(fallback);
    try std.testing.expectEqualStrings("HTTP 503: API_KEY=[redacted]", fallback);
    try std.testing.expect(std.mem.find(u8, fallback, secret) == null);
}

test "formatHttpErrorMessage masks a standalone AI Gateway key and Google token that an error quotes" {
    const alloc = std.testing.allocator;
    const structured = try formatHttpErrorMessage(
        alloc,
        .unauthorized,
        "{\"error\":{\"code\":\"invalid_api_key\",\"message\":\"key vck_Fk0Fk0Fk0Fk0Fk0Fk0Fk0Fk0Fk0Fk0 is not valid\"}}",
    );
    defer alloc.free(structured);
    try std.testing.expectEqualStrings("API access denied · HTTP 401 · invalid_api_key: key [redacted] is not valid", structured);

    const fallback = try formatHttpErrorMessage(alloc, .unauthorized, "token ya29.a0AfB_fakeAccessToken0123456789abcdef expired");
    defer alloc.free(fallback);
    try std.testing.expectEqualStrings("HTTP 401: token [redacted] expired", fallback);
}

test "formatHttpErrorNotice keeps the provider message and puts Token Pass rows after it" {
    const alloc = std.testing.allocator;
    const detail =
        \\{"error":{"message":"This model requires an active Vercel Token Pass.","type":"no_providers_available"}}
    ;
    const notice = try formatHttpErrorNotice(alloc, .forbidden, detail);
    defer notice.deinit(alloc);

    try std.testing.expect(std.mem.startsWith(u8, notice.body, "This model requires an active Vercel Token Pass."));
    try std.testing.expect(std.mem.find(u8, notice.body, "\n├ \x1b]8;;") != null);
    try std.testing.expect(std.mem.find(u8, notice.body, "Subscribe to Token Pass") != null);
    try std.testing.expectEqualStrings("HTTP 403 · no_providers_available", notice.codes);
    try std.testing.expectEqual(token_pass.DeniedCause.no_active_pass, notice.denied.?);
}

test "formatHttpErrorNotice names a Token Pass cause only for a 403's JSON message" {
    const alloc = std.testing.allocator;
    const message =
        \\{"error":{"message":"This model requires an active Vercel Token Pass.","type":"no_providers_available"}}
    ;
    for ([_]struct { status: std.http.Status, detail: []const u8 }{
        // Another status with the same message.
        .{ .status = .bad_request, .detail = message },
        // Plain text that is not the provider's JSON error.
        .{ .status = .forbidden, .detail = "This model requires an active Vercel Token Pass." },
        // A 403 whose message names no Token Pass cause.
        .{ .status = .forbidden, .detail = "{\"error\":{\"message\":\"Forbidden.\"}}" },
    }) |case| {
        const notice = try formatHttpErrorNotice(alloc, case.status, case.detail);
        defer notice.deinit(alloc);
        try std.testing.expectEqual(@as(?token_pass.DeniedCause, null), notice.denied);
    }
}

test "formatHttpErrorNotice reads a message and name that only the param holds" {
    const alloc = std.testing.allocator;
    const detail =
        \\{"error":{"param":{"name":"RestrictedProvidersError","message":"Your team has restricted access to this provider."}}}
    ;
    const notice = try formatHttpErrorNotice(alloc, .forbidden, detail);
    defer notice.deinit(alloc);

    try std.testing.expectEqualStrings("Your team has restricted access to this provider.", notice.body);
    try std.testing.expectEqualStrings("HTTP 403 · RestrictedProvidersError", notice.codes);
}

test "formatHttpErrorNotice keeps Token Pass rows for a param-only denial" {
    const alloc = std.testing.allocator;
    const detail =
        \\{"error":{"param":{"message":"This model requires an active Vercel Token Pass."}}}
    ;
    const notice = try formatHttpErrorNotice(alloc, .forbidden, detail);
    defer notice.deinit(alloc);

    try std.testing.expect(std.mem.startsWith(u8, notice.body, "This model requires an active Vercel Token Pass."));
    try std.testing.expect(std.mem.find(u8, notice.body, "Subscribe to Token Pass") != null);
}

test "formatHttpErrorNotice masks a secret the provider cut short" {
    const alloc = std.testing.allocator;
    const detail =
        \\{"error":{"message":"Key ghp_SplitSecret123456... was rejected."}}
    ;
    const notice = try formatHttpErrorNotice(alloc, .unauthorized, detail);
    defer notice.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, notice.body, "ghp_Split") == null);
    try std.testing.expect(std.mem.find(u8, notice.body, "[redacted]") != null);
    try std.testing.expect(std.mem.endsWith(u8, notice.body, "was rejected."));
}

test "formatHttpErrorNotice names a quota code and no provider" {
    const alloc = std.testing.allocator;
    const detail =
        \\{"error":{"code":"quota_for_entity_exceeded","message":"User budget exceeded."}}
    ;
    const notice = try formatHttpErrorNotice(alloc, .payment_required, detail);
    defer notice.deinit(alloc);

    try std.testing.expectEqualStrings("User budget exceeded.", notice.body);
    try std.testing.expectEqualStrings("HTTP 402 · quota_for_entity_exceeded", notice.codes);
}

test "formatHttpErrorNotice shows plain provider text as the body" {
    const alloc = std.testing.allocator;
    const notice = try formatHttpErrorNotice(alloc, .bad_request, "Gemini request failed.");
    defer notice.deinit(alloc);

    try std.testing.expectEqualStrings("Gemini request failed.", notice.body);
    try std.testing.expectEqualStrings("HTTP 400", notice.codes);
}

test "formatHttpErrorNotice falls back to the status title without a body" {
    const alloc = std.testing.allocator;
    const notice = try formatHttpErrorNotice(alloc, .forbidden, "");
    defer notice.deinit(alloc);

    try std.testing.expectEqualStrings("API access denied", notice.body);
    try std.testing.expectEqualStrings("HTTP 403", notice.codes);
}

test "formatHttpErrorNotice shows the title for a JSON error without a message" {
    const alloc = std.testing.allocator;
    const detail =
        \\{"error":{"code":"rate_limited"}}
    ;
    const notice = try formatHttpErrorNotice(alloc, .too_many_requests, detail);
    defer notice.deinit(alloc);

    try std.testing.expectEqualStrings("API request failed", notice.body);
    try std.testing.expectEqualStrings("HTTP 429 · rate_limited", notice.codes);
}

test "formatHttpErrorNotice keeps outside escape sequences off the screen" {
    const alloc = std.testing.allocator;
    const detail =
        \\{"error":{"message":"Bad \u001b[2J input"}}
    ;
    const notice = try formatHttpErrorNotice(alloc, .bad_request, detail);
    defer notice.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, notice.body, "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, notice.body, "Bad") != null);
}

test "formatHttpRecoveryDiagnostic keeps status code and provider error identity" {
    const detail =
        \\{"error":{"code":"no_available_providers","message":"No providers are currently available","provider":"wafer"}}
    ;
    const diagnostic = try formatHttpRecoveryDiagnostic(
        std.testing.allocator,
        .service_unavailable,
        detail,
    );
    defer std.testing.allocator.free(diagnostic);

    try std.testing.expectEqualStrings(
        "HTTP 503 · Provider: wafer · no_available_providers: No providers are currently available",
        diagnostic,
    );
}

test "formatSchemaDiagnostic renders array param path and expected kinds" {
    const detail =
        \\{"error":{"message":"Invalid input: expected string, received array","param":["prompt",0,"content"]}}
    ;
    const diagnostic = try formatSchemaDiagnostic(std.testing.allocator, detail);
    defer if (diagnostic) |owned| std.testing.allocator.free(owned);

    try std.testing.expect(diagnostic != null);
    try std.testing.expectEqualStrings(
        "path=prompt.0.content expected=string received=array",
        diagnostic.?,
    );
}

test "formatSchemaDiagnostic renders live issue-object param path" {
    const detail =
        \\{"error":{"message":"Invalid input: expected string, received array","param":[{"expected":"string","code":"invalid_type","path":["prompt",0,"content"],"message":"Invalid input: expected string, received array"}],"type":"invalid_request_error"}}
    ;
    const diagnostic = try formatSchemaDiagnostic(std.testing.allocator, detail);
    defer if (diagnostic) |owned| std.testing.allocator.free(owned);

    try std.testing.expect(diagnostic != null);
    try std.testing.expectEqualStrings(
        "path=prompt.0.content expected=string received=array",
        diagnostic.?,
    );
}

test "formatSchemaDiagnostic drops a param path nested past its depth limit" {
    const alloc = std.testing.allocator;
    const nested = text_utils.repeat("{\"path\":", 20) ++ "[\"prompt\"]" ++ text_utils.repeat("}", 20);
    const detail = "{\"error\":{\"message\":\"Invalid input: expected string, received array\",\"param\":" ++ nested ++ "}}";
    const diagnostic = try formatSchemaDiagnostic(alloc, detail);
    defer if (diagnostic) |owned| alloc.free(owned);
    try std.testing.expectEqualStrings("expected=string received=array", diagnostic.?);

    // Ten thousand levels end the same way instead of exhausting the stack.
    const very_deep = try alloc.alloc(u8, 10_000 * ("{\"path\":".len + 1) + 16);
    defer alloc.free(very_deep);
    var writer: std.Io.Writer = .fixed(very_deep);
    for (0..10_000) |_| try writer.writeAll("{\"path\":");
    try writer.writeAll("\"prompt\"");
    for (0..10_000) |_| try writer.writeByte('}');
    const body = try std.mem.concat(alloc, u8, &.{ "{\"error\":{\"message\":\"Invalid input: expected string, received array\",\"param\":", writer.buffered(), "}}" });
    defer alloc.free(body);
    const bounded = try formatSchemaDiagnostic(alloc, body);
    defer if (bounded) |owned| alloc.free(owned);
    try std.testing.expectEqualStrings("expected=string received=array", bounded.?);
}

test "formatSchemaDiagnostic ignores restricted provider body without schema path" {
    const detail =
        \\{"error":{"message":"Your team has restricted access to this provider. Providers considered: wafer","type":"no_providers_available","param":{"name":"RestrictedProvidersError","message":"Your team has restricted access to this provider. Providers considered: wafer"}}}
    ;
    const diagnostic = try formatSchemaDiagnostic(std.testing.allocator, detail);
    try std.testing.expect(diagnostic == null);
}

test "single_url_rule: 403 hint stays intact and fits max_bytes" {
    const alloc = std.testing.allocator;
    const detail = "{\"error\":{\"message\":\"Your Vercel Token Pass credits are used up until your next billing cycle. " ++
        text_utils.repeat("x", 1100) ++ "\",\"type\":\"no_providers_available\"}}";
    const msg = try formatHttpErrorMessage(alloc, .forbidden, detail);
    defer alloc.free(msg);
    try std.testing.expect(msg.len <= max_published_error_bytes);
    try std.testing.expect(std.mem.find(u8, msg, token_pass.dashboard_url) != null);

    const rec = try formatHttpRecoveryDiagnostic(alloc, .forbidden, detail);
    defer alloc.free(rec);
    try std.testing.expect(rec.len <= max_recovery_diagnostic_bytes);
    try std.testing.expect(std.mem.find(u8, rec, token_pass.dashboard_url) != null);

    const err_msg = try formatHttpErrorMessage(alloc, .bad_request, "{\"error\":{\"message\":\"see https://tok_test_GE1@example.com/y\"}}");
    defer alloc.free(err_msg);
    try std.testing.expect(std.mem.find(u8, err_msg, "tok_test_GE1") == null);
}
