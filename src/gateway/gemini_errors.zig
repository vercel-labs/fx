const std = @import("std");
const json_decode = @import("../core/shared/json_decode.zig");
const ImageRefusal = @import("../core/agent/stream_provider.zig").ImageRefusal;

pub const Classification = union(enum) {
    rate_limited: struct { retry_after_s: u32 },
    /// The plan's monthly allowance, or an API key's daily quota. The reset is
    /// set only for a wait of `min_allowance_reset_s` or more: Google sends a
    /// short default wait when it does not know when the allowance resets.
    allowance_limit: struct { model: ?[]const u8, reset_after_s: ?u32 },
    model_unavailable: struct { model: ?[]const u8 },
    not_entitled,
    api_key_invalid,
    scope_missing,
    client_not_authorized,
    plan_setup_pending,
    service_disabled,
    project_not_allowlisted,
    /// The account cannot use the request's model.
    model_not_found,
    unsupported_location,
    stateless_required,
    unauthenticated,
    server_error,
    request_too_large,
    /// The conversation is longer than the model's context window.
    context_overflow,
    /// `blocked`: a policy or safety block.
    other: struct { status: u16, image: ImageRefusal, blocked: bool },
};

const body_max_bytes: usize = 8 * 1024;
const parse_buffer_bytes: usize = 32 * 1024;
const json_max_nesting_levels: usize = 32;
const default_retry_after_s: u32 = 15;
const min_allowance_reset_s: u32 = 300;
const max_wait_s: u32 = std.math.maxInt(u32);

const status_bad_request: u16 = 400;
const status_unauthorized: u16 = 401;
const status_payment_required: u16 = 402;
const status_forbidden: u16 = 403;
const status_not_found: u16 = 404;
const status_too_many_requests: u16 = 429;
const status_server_error_min: u16 = 500;
const status_server_error_max: u16 = 599;

const google_rpc_type_prefix = "type.googleapis.com/google.rpc.";
const retry_info_type = google_rpc_type_prefix ++ "RetryInfo";
const quota_failure_type = google_rpc_type_prefix ++ "QuotaFailure";
const error_info_type = google_rpc_type_prefix ++ "ErrorInfo";
const allowance_quota_markers = [_][]const u8{ "Month", "Per30Days", "Week", "PerDay" };
const scope_insufficient_reason = "ACCESS_TOKEN_SCOPE_INSUFFICIENT";
const service_disabled_reason = "SERVICE_DISABLED";
const api_key_invalid_reason = "API_KEY_INVALID";

const allowance_message_starts = [_][]const u8{ "reached your monthly ", "reached today's " };
const allowance_message_ends = [_][]const u8{ "allowance", "limit" };
const allowance_model_prefix = " for ";
const sanitized_start = "rate limit exceeded";
const sanitized_model_prefix = " for model ";
const sanitized_quota_open = " (";
const sanitized_limit_prefix = "limit: ";
const sanitized_quota_units = [_][]const u8{ "tokens", "requests", "usage", "allowance" };
const sanitized_period_prefix = " per ";
const sanitized_quota_periods = [_][]const u8{ "month", "day" };
const sanitized_quota_close = ")";
const zero_quota_value = "0";
// A zero quota names the upgrade and gives no time to wait. These two match
// case-sensitively.
const upgrade_tier_phrase = "Please upgrade your tier";
const retry_in_phrase = "Please retry in";
const location_phrases = [_][]const u8{ "location is not supported", "not available in your current location" };
const stateless_phrases = [_][]const u8{ "stored interactions", "previous_interaction_id" };
const unsupported_feature_phrases = [_][]const u8{
    "not supported for per-user quota",
    "isn't supported for this request",
    "aren't supported for this request",
};
const scope_message_phrase = "insufficient authentication scopes";
const oauth_client_phrase = "oauth client is not authorized";
// Right after a plan purchase, Google refuses the plan's own project until its
// permission reaches the caller, and its message names this permission.
const plan_setup_phrase = "serviceusage.services.use";
const api_key_invalid_phrase = "API key not valid";
const too_large_phrases = [_][]const u8{"payload size exceeds"};
/// "The input token count (1200000) exceeds the maximum number of tokens
/// allowed (1048576)."
const context_overflow_phrases = [_][]const u8{"exceeds the maximum number of tokens"};

/// The codes of a policy or safety block
/// (aistudio.google.com/docs/api-errors, "Generation blocked codes", and
/// aistudio.google.com/docs/safety-settings). The `image_` ones are about an
/// image Google makes, not one the person sent.
const blocked_codes = [_][]const u8{
    "safety",                   "recitation",  "language",        "prohibited_content", "spii",
    "blocklist",                "jailbreak",   "content_blocked", "image_safety",       "image_recitation",
    "image_prohibited_content", "image_other",
};
const input_blocked_phrases = [_][]const u8{"Input blocked"};
/// Codes that name a cause other than an image.
const other_cause_codes = [_][]const u8{ "parameter_unknown", "failed_precondition", "model_not_found", "missing_thought_signature" };
const image_phrases = [_][]const u8{ "image", "mime type", "mime_type", "inline_data", "inline data" };
const other_cause_phrases = [_][]const u8{
    "thinking",          "function call",     "function_call", "tool",
    "thought signature", "thought_signature", "schema",        "temperature",
    "unknown parameter", "not found",         "billing",       "token count",
    "response modalit",  "image generation",  "image output",  "generate image",
};

/// Only the fields the classifier reads. String fields borrow from the body
/// when they contain no escapes.
const ErrorBody = struct {
    @"error": ?ErrorObject = null,
};

const ErrorObject = struct {
    /// Text on the Interactions API, a number on older ones.
    code: ?std.json.Value = null,
    message: ?[]const u8 = null,
    details: []const ErrorDetail = &.{},
};

const ErrorDetail = struct {
    @"@type": ?[]const u8 = null,
    reason: ?[]const u8 = null,
    retryDelay: ?[]const u8 = null,
    violations: []const QuotaViolation = &.{},
};

const QuotaViolation = struct {
    quotaId: ?[]const u8 = null,
    quotaValue: ?std.json.Value = null,
    quotaDimensions: ?QuotaDimensions = null,
};

const QuotaDimensions = struct {
    model: ?[]const u8 = null,
};

/// Classifies one Gemini API error reply. Never fails and never allocates.
/// A `model` slice borrows `body`, so it lives as long as `body`.
pub fn classify(status: u16, body: []const u8, retry_after_header: ?[]const u8) Classification {
    // The parse decodes escaped text of the body here, which can quote the
    // credential; no result points into it (`borrowedFromBody`).
    var parse_buffer: [parse_buffer_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &parse_buffer);
    const root = parseErrorBody(body, &parse_buffer) orelse ErrorBody{};
    const err = root.@"error" orelse ErrorObject{};
    const message = err.message orelse "";
    if (status == status_too_many_requests) return classifyTooManyRequests(body, err.details, message, retry_after_header);
    if (status == status_bad_request) return classifyBadRequest(err, message);
    if (status == status_forbidden) return classifyForbidden(err.details, message);
    if (status == status_payment_required) return .not_entitled;
    if (status == status_unauthorized) return .unauthenticated;
    if (status == status_not_found) return if (namesModel(err, message)) .model_not_found else .project_not_allowlisted;
    if (status >= status_server_error_min and status <= status_server_error_max) return .server_error;
    return .{ .other = .{ .status = status, .image = imageRefusal(codeText(err), message), .blocked = isBlock(codeText(err), message) } };
}

fn classifyTooManyRequests(
    body: []const u8,
    details: []const ErrorDetail,
    message: []const u8,
    retry_after_header: ?[]const u8,
) Classification {
    const violations = quotaViolations(details);
    const allowance_violation = allowanceViolation(violations);
    const violation = allowance_violation orelse firstViolation(violations);
    const allowance_message = matchAllowanceMessage(message);
    const sanitized = matchSanitizedMessage(message);
    const wait_s = retryInfoSeconds(details) orelse retryAfterSeconds(retry_after_header);
    const model = borrowedFromBody(body, firstModel(violation, allowance_message, sanitized));
    const sanitized_zero = if (sanitized) |found| found.limit_is_zero else false;
    const quota_zero = if (violation) |found| quotaValueIsZero(found) else false;
    const upgrade_only = isUpgradeOnly(message, wait_s);
    if (sanitized_zero or (allowance_message == null and (quota_zero or upgrade_only))) {
        return .{ .model_unavailable = .{ .model = model } };
    }
    const reset_after_s: ?u32 = if (wait_s) |seconds| (if (seconds >= min_allowance_reset_s) seconds else null) else null;
    if (allowance_message != null or sanitized != null or allowance_violation != null or reset_after_s != null) {
        return .{ .allowance_limit = .{ .model = model, .reset_after_s = reset_after_s } };
    }
    return .{ .rate_limited = .{ .retry_after_s = wait_s orelse default_retry_after_s } };
}

fn isUpgradeOnly(message: []const u8, wait_s: ?u32) bool {
    return wait_s == null and
        std.mem.find(u8, message, upgrade_tier_phrase) != null and
        std.mem.find(u8, message, retry_in_phrase) == null;
}

fn classifyBadRequest(err: ErrorObject, message: []const u8) Classification {
    if (isApiKeyInvalid(err.details, message)) return .api_key_invalid;
    if (containsAny(message, &location_phrases)) return .unsupported_location;
    if (containsAny(message, &stateless_phrases)) return .stateless_required;
    if (containsAny(message, &unsupported_feature_phrases)) return .{ .model_unavailable = .{ .model = null } };
    if (namesContextOverflow(message)) return .context_overflow;
    if (containsAny(message, &too_large_phrases)) return .request_too_large;
    return .{ .other = .{ .status = status_bad_request, .image = imageRefusal(codeText(err), message), .blocked = isBlock(codeText(err), message) } };
}

/// Whether Google's own wording says the conversation is too long.
pub fn namesContextOverflow(message: []const u8) bool {
    return containsAny(message, &context_overflow_phrases);
}

fn codeText(err: ErrorObject) ?[]const u8 {
    const code = err.code orelse return null;
    return if (code == .string) code.string else null;
}

fn isBlock(code: ?[]const u8, message: []const u8) bool {
    if (code) |name| if (isAny(name, &blocked_codes)) return true;
    return containsAny(message, &input_blocked_phrases);
}

/// What a refusal with `code` and `message` says about the request's images.
/// Google documents no code for a refused image, so its words decide.
pub fn imageRefusal(code: ?[]const u8, message: []const u8) ImageRefusal {
    if (isBlock(code, message)) return .other_cause;
    if (code) |name| if (isAny(name, &other_cause_codes)) return .other_cause;
    const names_image = containsAny(message, &image_phrases);
    const names_other = containsAny(message, &other_cause_phrases);
    if (names_image and !names_other) return .named;
    if (names_other and !names_image) return .other_cause;
    return .unclear;
}

fn isApiKeyInvalid(details: []const ErrorDetail, message: []const u8) bool {
    return reasonIs(errorInfoReason(details), api_key_invalid_reason) or containsIgnoreCase(message, api_key_invalid_phrase);
}

/// Google words a missing model as "The specified model was not found" with
/// this code, or on older APIs as "models/<id> is not found for API version
/// v1beta" and "models/<id> is no longer available to new users".
fn namesModel(err: ErrorObject, message: []const u8) bool {
    if (err.code) |code| if (code == .string and std.mem.eql(u8, code.string, "model_not_found")) return true;
    return containsIgnoreCase(message, "models/");
}

fn classifyForbidden(details: []const ErrorDetail, message: []const u8) Classification {
    const reason = errorInfoReason(details);
    if (reasonIs(reason, scope_insufficient_reason) or containsIgnoreCase(message, scope_message_phrase)) {
        return .scope_missing;
    }
    if (reasonIs(reason, service_disabled_reason)) return .service_disabled;
    if (containsIgnoreCase(message, oauth_client_phrase)) return .client_not_authorized;
    if (containsIgnoreCase(message, plan_setup_phrase)) return .plan_setup_pending;
    return .not_entitled;
}

/// Returns null when the body is too large, nested too deeply, or does not
/// match the schema. Those bodies are classified from the status alone.
fn parseErrorBody(body: []const u8, buffer: []u8) ?ErrorBody {
    if (body.len > body_max_bytes or !nestingWithinLimit(body)) return null;
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    const options: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .use_last,
    };
    return json_decode.parseFromSliceLeaky(ErrorBody, fixed.allocator(), body, options) catch null;
}

fn nestingWithinLimit(body: []const u8) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (body) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                in_string = false;
            }
        } else switch (byte) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > json_max_nesting_levels) return false;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return true;
}

/// Escaped strings are decoded into the parse buffer, which does not outlive
/// classify, so only slices of `body` may be returned.
fn isWithin(outer: []const u8, inner: []const u8) bool {
    const outer_start = @intFromPtr(outer.ptr);
    const inner_start = @intFromPtr(inner.ptr);
    return inner.len > 0 and inner_start >= outer_start and inner_start + inner.len <= outer_start + outer.len;
}

fn borrowedFromBody(body: []const u8, text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (isWithin(body, value)) value else null;
}

fn detailOfType(details: []const ErrorDetail, type_name: []const u8) ?ErrorDetail {
    for (details) |detail| {
        const detail_type = detail.@"@type" orelse continue;
        if (std.mem.eql(u8, detail_type, type_name)) return detail;
    }
    return null;
}

fn errorInfoReason(details: []const ErrorDetail) ?[]const u8 {
    const info = detailOfType(details, error_info_type) orelse return null;
    return info.reason;
}

fn reasonIs(reason: ?[]const u8, expected: []const u8) bool {
    const actual = reason orelse return false;
    return std.mem.eql(u8, actual, expected);
}

fn retryInfoSeconds(details: []const ErrorDetail) ?u32 {
    const info = detailOfType(details, retry_info_type) orelse return null;
    const delay = info.retryDelay orelse return null;
    return protoDurationSeconds(delay);
}

fn quotaViolations(details: []const ErrorDetail) []const QuotaViolation {
    const failure = detailOfType(details, quota_failure_type) orelse return &.{};
    return failure.violations;
}

/// A quota counted over a day or longer, not a per-minute burst limit.
fn isAllowanceQuota(violation: QuotaViolation) bool {
    const quota_id = violation.quotaId orelse return false;
    for (allowance_quota_markers) |marker| {
        if (std.mem.find(u8, quota_id, marker) != null) return true;
    }
    return false;
}

fn allowanceViolation(violations: []const QuotaViolation) ?QuotaViolation {
    for (violations) |violation| {
        if (isAllowanceQuota(violation)) return violation;
    }
    return null;
}

fn firstViolation(violations: []const QuotaViolation) ?QuotaViolation {
    if (violations.len == 0) return null;
    return violations[0];
}

/// Only an explicit zero counts. A quota that names no value is not zero.
fn quotaValueIsZero(violation: QuotaViolation) bool {
    const value = violation.quotaValue orelse return false;
    return switch (value) {
        .integer => |number| number == 0,
        .string, .number_string => |text| std.mem.eql(u8, text, zero_quota_value),
        else => false,
    };
}

fn quotaDimensionModel(violation: ?QuotaViolation) ?[]const u8 {
    const dimensions = (violation orelse return null).quotaDimensions orelse return null;
    return nonEmpty(dimensions.model);
}

fn firstModel(
    violation: ?QuotaViolation,
    allowance_message: ?AllowanceMessage,
    sanitized: ?SanitizedMessage,
) ?[]const u8 {
    if (quotaDimensionModel(violation)) |model| return model;
    if (allowance_message) |found| {
        if (found.model) |model| return model;
    }
    if (sanitized) |found| {
        if (found.model) |model| return model;
    }
    return null;
}

const Run = struct { text: []const u8, end: usize };

const AllowanceMessage = struct { model: ?[]const u8 };

/// Matches `reached (?:your monthly|today's) .*?(?:allowance|limit)(?: for (\S+))?`,
/// ignoring case.
fn matchAllowanceMessage(message: []const u8) ?AllowanceMessage {
    for (allowance_message_starts) |start_phrase| {
        const start = findIgnoreCase(message, 0, start_phrase) orelse continue;
        const end = firstEndAfter(message, start + start_phrase.len) orelse continue;
        if (!startsWithIgnoreCaseAt(message, end, allowance_model_prefix)) return .{ .model = null };
        const run = nonSpaceRunAt(message, end + allowance_model_prefix.len) orelse return .{ .model = null };
        return .{ .model = run.text };
    }
    return null;
}

/// The index just past the first `allowance` or `limit` from `start`.
fn firstEndAfter(message: []const u8, start: usize) ?usize {
    var index = start;
    while (index < message.len) : (index += 1) {
        if (prefixEnd(message, index, &allowance_message_ends)) |end| return end;
    }
    return null;
}

/// The index just past whichever of `options` starts at `at`, ignoring case.
fn prefixEnd(message: []const u8, at: usize, options: []const []const u8) ?usize {
    for (options) |option| {
        if (startsWithIgnoreCaseAt(message, at, option)) return at + option.len;
    }
    return null;
}

const SanitizedMessage = struct { model: ?[]const u8, limit_is_zero: bool };

/// Matches `rate limit exceeded(?: for model (\S+))? \((?:limit: (\d+) )?(?:tokens|requests|usage|allowance) per (?:month|day)\)`,
/// ignoring case.
fn matchSanitizedMessage(message: []const u8) ?SanitizedMessage {
    var start: usize = 0;
    while (findIgnoreCase(message, start, sanitized_start)) |found| {
        if (sanitizedTail(message, found + sanitized_start.len)) |matched| return matched;
        start = found + 1;
    }
    return null;
}

fn sanitizedTail(message: []const u8, at: usize) ?SanitizedMessage {
    if (startsWithIgnoreCaseAt(message, at, sanitized_model_prefix)) {
        if (nonSpaceRunAt(message, at + sanitized_model_prefix.len)) |run| {
            if (sanitizedQuotaAt(message, run.end)) |limit_is_zero| {
                return .{ .model = run.text, .limit_is_zero = limit_is_zero };
            }
        }
    }
    const limit_is_zero = sanitizedQuotaAt(message, at) orelse return null;
    return .{ .model = null, .limit_is_zero = limit_is_zero };
}

/// Matches ` \((?:limit: (\d+) )?(?:tokens|requests|usage|allowance) per (?:month|day)\)`
/// and reports whether the limit is zero. A quota that names no limit is not zero.
fn sanitizedQuotaAt(message: []const u8, at: usize) ?bool {
    if (!startsWithIgnoreCaseAt(message, at, sanitized_quota_open)) return null;
    var position = at + sanitized_quota_open.len;
    var limit: ?[]const u8 = null;
    if (startsWithIgnoreCaseAt(message, position, sanitized_limit_prefix)) {
        const digits_start = position + sanitized_limit_prefix.len;
        var digits_end = digits_start;
        while (digits_end < message.len and std.ascii.isDigit(message[digits_end])) : (digits_end += 1) {}
        if (digits_end == digits_start or digits_end >= message.len or message[digits_end] != ' ') return null;
        limit = message[digits_start..digits_end];
        position = digits_end + 1;
    }
    position = prefixEnd(message, position, &sanitized_quota_units) orelse return null;
    if (!startsWithIgnoreCaseAt(message, position, sanitized_period_prefix)) return null;
    position = prefixEnd(message, position + sanitized_period_prefix.len, &sanitized_quota_periods) orelse return null;
    if (!startsWithIgnoreCaseAt(message, position, sanitized_quota_close)) return null;
    const digits = limit orelse return false;
    return std.mem.eql(u8, digits, zero_quota_value);
}

/// Matches `(\d+(?:\.\d+)?)s` as whole seconds. A fraction rounds up so the
/// wait is never shorter than Google asked.
fn protoDurationSeconds(text: []const u8) ?u32 {
    if (text.len == 0 or text[text.len - 1] != 's') return null;
    const number = text[0 .. text.len - 1];
    const dot = std.mem.findScalar(u8, number, '.') orelse number.len;
    const whole = number[0..dot];
    if (!isDigits(whole)) return null;
    var seconds = saturatingSeconds(whole);
    if (dot == number.len) return seconds;
    const fraction = number[dot + 1 ..];
    if (!isDigits(fraction)) return null;
    if (!allZeroDigits(fraction)) seconds = std.math.add(u32, seconds, 1) catch max_wait_s;
    return seconds;
}

fn retryAfterSeconds(header: ?[]const u8) ?u32 {
    const text = header orelse return null;
    if (!isDigits(text)) return null;
    return saturatingSeconds(text);
}

fn saturatingSeconds(digits: []const u8) u32 {
    var total: u32 = 0;
    for (digits) |digit| {
        total = std.math.mul(u32, total, 10) catch return max_wait_s;
        total = std.math.add(u32, total, digit - '0') catch return max_wait_s;
    }
    return total;
}

fn isDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |char| {
        if (!std.ascii.isDigit(char)) return false;
    }
    return true;
}

fn allZeroDigits(text: []const u8) bool {
    for (text) |char| {
        if (char != '0') return false;
    }
    return true;
}

fn nonEmpty(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len > 0) value else null;
}

fn isAny(name: []const u8, names: []const []const u8) bool {
    for (names) |known| if (std.mem.eql(u8, known, name)) return true;
    return false;
}

noinline fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (containsIgnoreCase(haystack, needle)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return findIgnoreCase(haystack, 0, needle) != null;
}

fn findIgnoreCase(haystack: []const u8, start: usize, needle: []const u8) ?usize {
    var index = start;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.startsWithIgnoreCase(haystack[index..], needle)) return index;
    }
    return null;
}

fn startsWithIgnoreCaseAt(haystack: []const u8, at: usize, needle: []const u8) bool {
    return at <= haystack.len and std.ascii.startsWithIgnoreCase(haystack[at..], needle);
}

fn nonSpaceRunAt(text: []const u8, at: usize) ?Run {
    var end = at;
    while (end < text.len and !std.ascii.isWhitespace(text[end])) : (end += 1) {}
    if (end == at) return null;
    return .{ .text = text[at..end], .end = end };
}

fn expectModel(expected: ?[]const u8, actual: ?[]const u8) !void {
    const want = expected orelse return std.testing.expect(actual == null);
    const got = actual orelse return error.TestExpectedModel;
    try std.testing.expectEqualStrings(want, got);
}

const daily_limit_body =
    \\{"error":{"code":"too_many_requests","message":"You've reached today's AI Ultra limit for gemini-4-hydrogen in third-party apps. Your daily limit refreshes in 5 hours, 18 minutes. Until then, you can switch to other models."}}
;
const daily_limit_no_model_body =
    \\{"error":{"code":"too_many_requests","message":"You've reached today's AI Ultra limit in third-party apps."}}
;
const per_minute_body =
    \\{"error":{"code":"too_many_requests","message":"Requests per minute limit exceeded. Retry shortly."}}
;
const rpm_retry_info_prefix = "{\"error\":{\"code\":\"too_many_requests\",\"message\":\"Requests per minute limit exceeded.\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"";
const rpm_retry_info_suffix = "\"}]}}";
const zero_quota_body =
    \\{"error":{"code":"too_many_requests","message":"Quota exceeded for gemini-4-hydrogen.","details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"GenerateContentRequestsPerDayPerUserPerProjectPerModel","quotaDimensions":{"model":"gemini-4-hydrogen"},"quotaValue":"0"}]}]}}
;
const sanitized_zero_body =
    \\{"error":{"code":"too_many_requests","message":"Rate limit exceeded for model gemini-4-hydrogen (limit: 0 requests per day)."}}
;
const sanitized_daily_body =
    \\{"error":{"code":"too_many_requests","message":"Rate limit exceeded for model gemini-4-hydrogen (limit: 250 requests per day)."}}
;
const location_body =
    \\{"error":{"code":"invalid_request","message":"User location is not supported for the Gemini API."}}
;
const stateless_body =
    \\{"error":{"code":"invalid_request","message":"Stored interactions aren't supported for this request. Set store to false."}}
;
const per_user_quota_body =
    \\{"error":{"code":"invalid_request","message":"gemini-3.5-flash is not supported for per-user quota requests."}}
;
const invalid_argument_body =
    \\{"error":{"code":400,"message":"Invalid value for thinking_level.","status":"INVALID_ARGUMENT"}}
;
const scope_body =
    \\{"error":{"code":403,"message":"Request had insufficient authentication scopes.","status":"PERMISSION_DENIED","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT","domain":"googleapis.com"}]}}
;
const service_disabled_body =
    \\{"error":{"code":403,"message":"Generative Language API has not been used in project 123 before or it is disabled.","status":"PERMISSION_DENIED","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"SERVICE_DISABLED","domain":"googleapis.com"}]}}
;
const client_not_authorized_body =
    \\{"error":{"code":403,"message":"The OAuth client is not authorized to use this API.","status":"PERMISSION_DENIED"}}
;
const payment_required_body =
    \\{"error":{"code":402,"message":"Google AI Ultra is required to use this model.","status":"PAYMENT_REQUIRED"}}
;
const plan_not_eligible_body =
    \\{"error":{"code":403,"message":"Your account is not eligible for this request.","status":"PERMISSION_DENIED"}}
;
const plan_subscription_body =
    \\{"error":{"message":"Using your Google AI plan in third-party apps requires an active Google AI Pro or Google AI Ultra subscription: https://one.google.com/ai","code":"permission_denied"}}
;
const plan_setup_body =
    \\{"error":{"message":"Caller does not have required permission to use project example-project-123. Grant the caller the roles/serviceusage.serviceUsageConsumer role, or a custom role with the serviceusage.services.use permission, by visiting https://console.developers.google.com/iam-admin/iam?project=example-project-123 and then retry. Propagation of the new permission may take a few minutes.","code":"permission_denied"}}
;
const foreign_upgrade_body =
    \\{"error":{"code":403,"message":"Upgrade at https://evil.example.com/ai to continue.","status":"PERMISSION_DENIED"}}
;
const trailing_punctuation_body =
    \\{"error":{"code":402,"message":"Upgrade to Google AI Ultra at https://one.google.com/ai)."}}
;
const not_found_body =
    \\{"error":{"code":404,"message":"Requested entity was not found.","status":"NOT_FOUND"}}
;
const unauthenticated_body =
    \\{"error":{"code":401,"message":"Request had invalid authentication credentials.","status":"UNAUTHENTICATED"}}
;
const unavailable_body =
    \\{"error":{"code":503,"message":"The service is currently unavailable.","status":"UNAVAILABLE"}}
;
const api_key_invalid_body =
    \\{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID","domain":"googleapis.com","metadata":{"service":"generativelanguage.googleapis.com"}}]}}
;
const api_key_invalid_message_only_body =
    \\{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT"}}
;
const api_key_invalid_reason_only_body =
    \\{"error":{"code":400,"status":"INVALID_ARGUMENT","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID","domain":"googleapis.com"}]}}
;

test "gemini errors: per-minute 429 is rate_limited from Retry-After" {
    switch (classify(status_too_many_requests, per_minute_body, "7")) {
        .rate_limited => |limited| try std.testing.expectEqual(@as(u32, 7), limited.retry_after_s),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: RetryInfo retryDelay wins over Retry-After" {
    const body = rpm_retry_info_prefix ++ "12s" ++ rpm_retry_info_suffix;
    switch (classify(status_too_many_requests, body, "7")) {
        .rate_limited => |limited| try std.testing.expectEqual(@as(u32, 12), limited.retry_after_s),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: fractional RetryInfo delay rounds up" {
    const body = rpm_retry_info_prefix ++ "0.5s" ++ rpm_retry_info_suffix;
    switch (classify(status_too_many_requests, body, null)) {
        .rate_limited => |limited| try std.testing.expectEqual(@as(u32, 1), limited.retry_after_s),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: oversized RetryInfo delay saturates at the u32 limit" {
    const body = rpm_retry_info_prefix ++ "99999999999999999999s" ++ rpm_retry_info_suffix;
    try expectAllowanceLimit(classify(status_too_many_requests, body, null), max_wait_s);
}

test "gemini errors: 429 with no wait hint defaults to 15 seconds" {
    switch (classify(status_too_many_requests, per_minute_body, null)) {
        .rate_limited => |limited| try std.testing.expectEqual(default_retry_after_s, limited.retry_after_s),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: a non-numeric Retry-After falls back to 15 seconds" {
    switch (classify(status_too_many_requests, per_minute_body, "Wed, 21 Oct 2026 07:28:00 GMT")) {
        .rate_limited => |limited| try std.testing.expectEqual(default_retry_after_s, limited.retry_after_s),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: daily-limit message names the model and reset" {
    switch (classify(status_too_many_requests, daily_limit_body, "19104")) {
        .allowance_limit => |limit| {
            try expectModel("gemini-4-hydrogen", limit.model);
            try std.testing.expectEqual(@as(?u32, 19104), limit.reset_after_s);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: daily-limit message without a model has no model" {
    switch (classify(status_too_many_requests, daily_limit_no_model_body, "19104")) {
        .allowance_limit => |limit| {
            try expectModel(null, limit.model);
            try std.testing.expectEqual(@as(?u32, 19104), limit.reset_after_s);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: sanitized per-day message with a nonzero limit is the allowance limit" {
    switch (classify(status_too_many_requests, sanitized_daily_body, "3600")) {
        .allowance_limit => |limit| {
            try expectModel("gemini-4-hydrogen", limit.model);
            try std.testing.expectEqual(@as(?u32, 3600), limit.reset_after_s);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: daily model slice borrows from the body" {
    switch (classify(status_too_many_requests, daily_limit_body, null)) {
        .allowance_limit => |limit| {
            const model = limit.model orelse return error.TestExpectedModel;
            try std.testing.expect(isWithin(daily_limit_body, model));
        },
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: PerDay quota of zero is model_unavailable with its model" {
    switch (classify(status_too_many_requests, zero_quota_body, null)) {
        .model_unavailable => |unavailable| try expectModel("gemini-4-hydrogen", unavailable.model),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: sanitized per-day message with a zero limit is model_unavailable" {
    switch (classify(status_too_many_requests, sanitized_zero_body, null)) {
        .model_unavailable => |unavailable| try expectModel("gemini-4-hydrogen", unavailable.model),
        else => return error.TestUnexpectedResult,
    }
}

const monthly_allowance_body =
    \\{"error":{"code":"too_many_requests","message":"You have reached your monthly allowance."}}
;
const upgrade_tier_body =
    \\{"error":{"code":429,"message":"Quota exceeded for this model. Please upgrade your tier to continue."}}
;
const upgrade_tier_retry_body =
    \\{"error":{"code":429,"message":"Quota exceeded for this model. Please upgrade your tier to continue. Please retry in 20s."}}
;

fn expectAllowanceLimit(result: Classification, reset_after_s: ?u32) !void {
    switch (result) {
        .allowance_limit => |limit| try std.testing.expectEqual(reset_after_s, limit.reset_after_s),
        else => return error.TestUnexpectedResult,
    }
}

fn quotaFailureBody(comptime quota_id: []const u8, comptime quota_value: []const u8) []const u8 {
    return "{\"error\":{\"code\":429,\"message\":\"Quota exceeded.\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.QuotaFailure\",\"violations\":[{\"quotaId\":\"" ++
        quota_id ++ "\"" ++ quota_value ++ "}]}]}}";
}

test "gemini errors: a monthly allowance message is the allowance limit, with a reset only from 300 seconds" {
    try expectAllowanceLimit(classify(status_too_many_requests, monthly_allowance_body, null), null);
    try expectAllowanceLimit(classify(status_too_many_requests, monthly_allowance_body, "30"), null);
    try expectAllowanceLimit(classify(status_too_many_requests, monthly_allowance_body, "299"), null);
    try expectAllowanceLimit(classify(status_too_many_requests, monthly_allowance_body, "300"), 300);
    try expectAllowanceLimit(classify(status_too_many_requests, monthly_allowance_body, "86400"), 86400);
}

test "gemini errors: a daily limit message with a short wait has no reset" {
    try expectAllowanceLimit(classify(status_too_many_requests, daily_limit_no_model_body, "30"), null);
}

test "gemini errors: a QuotaFailure over a month, 30 days, a week, or a day is the allowance limit" {
    try expectAllowanceLimit(classify(status_too_many_requests, quotaFailureBody("TokensPerMonthPerUser", ""), null), null);
    try expectAllowanceLimit(classify(status_too_many_requests, quotaFailureBody("TokensPer30DaysPerUser", ""), null), null);
    try expectAllowanceLimit(classify(status_too_many_requests, quotaFailureBody("TokensPerWeekPerUser", ""), null), null);
    try expectAllowanceLimit(classify(status_too_many_requests, quotaFailureBody("TokensPerDayPerUser", ",\"quotaValue\":\"250\""), null), null);
}

test "gemini errors: a per-minute QuotaFailure stays a rate limit" {
    switch (classify(status_too_many_requests, quotaFailureBody("RequestsPerMinutePerUser", ",\"quotaValue\":\"60\""), "5")) {
        .rate_limited => |limited| try std.testing.expectEqual(@as(u32, 5), limited.retry_after_s),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: a QuotaFailure with no quota value is not a zero quota" {
    try expectAllowanceLimit(classify(status_too_many_requests, quotaFailureBody("TokensPerDayPerUser", ""), "3600"), 3600);
}

test "gemini errors: a 429 with no other signal and a wait from 300 seconds is the allowance limit" {
    try expectAllowanceLimit(classify(status_too_many_requests, per_minute_body, "600"), 600);
    switch (classify(status_too_many_requests, per_minute_body, "299")) {
        .rate_limited => |limited| try std.testing.expectEqual(@as(u32, 299), limited.retry_after_s),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: a sanitized monthly message is the allowance limit, and a zero limit is model_unavailable" {
    const monthly = "{\"error\":{\"message\":\"Rate limit exceeded for model gemini-4-neon (usage per month).\"}}";
    try expectAllowanceLimit(classify(status_too_many_requests, monthly, null), null);
    const monthly_zero = "{\"error\":{\"message\":\"Rate limit exceeded for model gemini-4-neon (limit: 0 tokens per month).\"}}";
    switch (classify(status_too_many_requests, monthly_zero, null)) {
        .model_unavailable => |unavailable| try expectModel("gemini-4-neon", unavailable.model),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: an upgrade-your-tier 429 with no retry time is model_unavailable" {
    switch (classify(status_too_many_requests, upgrade_tier_body, null)) {
        .model_unavailable => |unavailable| try expectModel(null, unavailable.model),
        else => return error.TestUnexpectedResult,
    }
    switch (classify(status_too_many_requests, upgrade_tier_retry_body, null)) {
        .model_unavailable => return error.TestUnexpectedResult,
        else => {},
    }
    switch (classify(status_too_many_requests, upgrade_tier_body, "20")) {
        .model_unavailable => return error.TestUnexpectedResult,
        else => {},
    }
}

test "gemini errors: a zero quota beside the allowance message is still the allowance limit" {
    const body = "{\"error\":{\"code\":429,\"message\":\"You have reached your monthly allowance.\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.QuotaFailure\",\"violations\":[{\"quotaId\":\"TokensPerMonthPerUser\",\"quotaValue\":\"0\"}]}]}}";
    try expectAllowanceLimit(classify(status_too_many_requests, body, null), null);
}

test "gemini errors: a feature that is not supported for this request is model_unavailable" {
    for ([_][]const u8{
        "{\"error\":{\"code\":\"invalid_request\",\"message\":\"Image generation isn't supported for this request.\"}}",
        "{\"error\":{\"code\":\"invalid_request\",\"message\":\"Agents aren't supported for this request.\"}}",
    }) |body| {
        switch (classify(status_bad_request, body, null)) {
            .model_unavailable => |unavailable| try expectModel(null, unavailable.model),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "gemini errors: a plan refusal is not_entitled whatever link it names" {
    for ([_][]const u8{ plan_not_eligible_body, plan_subscription_body, foreign_upgrade_body, trailing_punctuation_body }) |body| {
        switch (classify(status_forbidden, body, null)) {
            .not_entitled => {},
            else => return error.TestUnexpectedResult,
        }
    }
}

test "gemini errors: location text is unsupported_location" {
    switch (classify(status_bad_request, location_body, null)) {
        .unsupported_location => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: stored-interactions text is stateless_required" {
    switch (classify(status_bad_request, stateless_body, null)) {
        .stateless_required => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: per-user quota text is model_unavailable without a model" {
    switch (classify(status_bad_request, per_user_quota_body, null)) {
        .model_unavailable => |unavailable| try expectModel(null, unavailable.model),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: the Google invalid-key reply with its reason and message is api_key_invalid" {
    switch (classify(status_bad_request, api_key_invalid_body, null)) {
        .api_key_invalid => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: the invalid-key message alone is api_key_invalid" {
    switch (classify(status_bad_request, api_key_invalid_message_only_body, null)) {
        .api_key_invalid => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: the API_KEY_INVALID reason alone is api_key_invalid" {
    switch (classify(status_bad_request, api_key_invalid_reason_only_body, null)) {
        .api_key_invalid => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: the invalid-key message matches in any letter case" {
    switch (classify(status_bad_request, "{\"error\":{\"message\":\"API KEY NOT VALID.\"}}", null)) {
        .api_key_invalid => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: other 400 is other with its status" {
    switch (classify(status_bad_request, invalid_argument_body, null)) {
        .other => |other| try std.testing.expectEqual(status_bad_request, other.status),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: missing-scope 403 is scope_missing" {
    switch (classify(status_forbidden, scope_body, null)) {
        .scope_missing => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: SERVICE_DISABLED 403 is service_disabled" {
    switch (classify(status_forbidden, service_disabled_body, null)) {
        .service_disabled => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: unauthorized OAuth client 403 is client_not_authorized" {
    switch (classify(status_forbidden, client_not_authorized_body, null)) {
        .client_not_authorized => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: 402 is not_entitled" {
    switch (classify(status_payment_required, payment_required_body, null)) {
        .not_entitled => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: plan-ineligible 403 is not_entitled" {
    switch (classify(status_forbidden, plan_not_eligible_body, null)) {
        .not_entitled => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: a project permission 403 while Google sets up the plan is plan_setup_pending" {
    switch (classify(status_forbidden, plan_setup_body, null)) {
        .plan_setup_pending => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: 401 is unauthenticated" {
    switch (classify(status_unauthorized, unauthenticated_body, null)) {
        .unauthenticated => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: a 404 that names the model is model_not_found" {
    for ([_][]const u8{
        "{\"error\":{\"code\":\"model_not_found\",\"message\":\"The specified model was not found.\"}}",
        "{\"error\":{\"code\":404,\"message\":\"models/gemini-x is not found for API version v1beta.\",\"status\":\"NOT_FOUND\"}}",
        "{\"error\":{\"code\":404,\"message\":\"This model models/gemini-x is no longer available to new users.\"}}",
    }) |body| try std.testing.expect(classify(status_not_found, body, null) == .model_not_found);
}

test "gemini errors: 404 is project_not_allowlisted" {
    switch (classify(status_not_found, not_found_body, null)) {
        .project_not_allowlisted => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: 5xx is server_error" {
    switch (classify(503, unavailable_body, null)) {
        .server_error => {},
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: a body that is not JSON is classified from the status alone" {
    switch (classify(status_too_many_requests, "<html>Too Many Requests</html>", "3")) {
        .rate_limited => |limited| try std.testing.expectEqual(@as(u32, 3), limited.retry_after_s),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: a body over the size bound is classified from the status alone" {
    var padded: [body_max_bytes + 1]u8 = @splat(' ');
    @memcpy(padded[0..daily_limit_no_model_body.len], daily_limit_no_model_body);
    switch (classify(status_too_many_requests, &padded, null)) {
        .rate_limited => |limited| try std.testing.expectEqual(default_retry_after_s, limited.retry_after_s),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: a body nested too deeply is classified from the status alone" {
    const deep: [json_max_nesting_levels + 1]u8 = @splat('[');
    switch (classify(status_too_many_requests, &deep, "9")) {
        .rate_limited => |limited| try std.testing.expectEqual(@as(u32, 9), limited.retry_after_s),
        else => return error.TestUnexpectedResult,
    }
}

test "gemini errors: an empty body is classified from the status alone" {
    switch (classify(status_unauthorized, "", null)) {
        .unauthenticated => {},
        else => return error.TestUnexpectedResult,
    }
}

fn fuzzClassify(_: void, smith: *std.testing.Smith) !void {
    var body_buf: [body_max_bytes + 64]u8 = undefined;
    var header_buf: [32]u8 = undefined;
    const status = smith.value(u16);
    const body = body_buf[0..smith.slice(&body_buf)];
    const header: ?[]const u8 = if (smith.value(bool)) header_buf[0..smith.slice(&header_buf)] else null;
    switch (classify(status, body, header)) {
        .allowance_limit => |limit| if (limit.reset_after_s) |seconds| try std.testing.expect(seconds >= min_allowance_reset_s),
        else => {},
    }
}

test "gemini errors classify returns for fuzzed status, body, and header bytes" {
    try std.testing.fuzz({}, fuzzClassify, .{
        .corpus = &(@import("fuzz_corpus").gemini_errors_classify.*),
    });
}

test "a refusal names an image, another cause, or neither" {
    const Case = struct { body: []const u8, status: u16 = status_bad_request, image: ImageRefusal };
    const cases = [_]Case{
        .{ .body = "{\"error\":{\"code\":\"invalid_request\",\"message\":\"Image input modality is not enabled for this model.\"}}", .image = .named },
        .{ .body = "{\"error\":{\"code\":400,\"message\":\"Unsupported MIME type: image/gif\",\"status\":\"INVALID_ARGUMENT\"}}", .image = .named },
        .{ .body = "{\"error\":{\"code\":\"invalid_request\",\"message\":\"Invalid value for thinking_level: high\"}}", .image = .other_cause },
        .{ .body = "{\"error\":{\"code\":\"parameter_unknown\",\"message\":\"Unknown name image_size\"}}", .image = .other_cause },
        .{ .body = "{\"error\":{\"code\":\"safety\",\"message\":\"The image was blocked.\"}}", .image = .other_cause },
        .{ .body = "{\"error\":{\"code\":\"image_safety\",\"message\":\"\"}}", .image = .other_cause },
        .{ .body = "{\"error\":{\"message\":\"Input blocked: jailbreak in the image\"}}", .image = .other_cause },
        // Words for both, and words for neither.
        .{ .body = "{\"error\":{\"message\":\"An image cannot be sent together with a tool.\"}}", .image = .unclear },
        .{ .body = "{\"error\":{\"code\":\"invalid_request\",\"message\":\"Request contains an invalid argument.\"}}", .image = .unclear },
        .{ .body = "not json", .image = .unclear },
        .{ .body = "", .status = 409, .image = .unclear },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.body});
        try std.testing.expectEqual(case.image, classify(case.status, case.body, null).other.image);
    }
    // A conversation that is too long has its own handling, image or not.
    for ([_][]const u8{
        "{\"error\":{\"code\":\"invalid_request\",\"message\":\"The input token count (1200000) exceeds the maximum number of tokens allowed (1048576).\"}}",
        "{\"error\":{\"code\":400,\"message\":\"The input token count exceeds the maximum number of tokens allowed 1048576, images included.\"}}",
    }) |body| try std.testing.expect(classify(status_bad_request, body, null) == .context_overflow);
    // So does a request over the size limit.
    const too_large = classify(status_bad_request, "{\"error\":{\"code\":400,\"message\":\"Request payload size exceeds the limit: 20971520 bytes.\"}}", null);
    try std.testing.expect(too_large == .request_too_large);
}
