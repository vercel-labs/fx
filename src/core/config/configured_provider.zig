const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const request_fragment = @import("request_fragment.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const text_utils = @import("../shared/text_utils.zig");
const mod_program = @import("../shared/mod_program.zig");
const durable_model = @import("../shared/durable_model.zig");
const Allocator = std.mem.Allocator;

pub const max_providers = 32;
const max_models = 256;
pub const max_id_bytes = 64;
pub const max_model_bytes = durable_model.max_bytes;
const max_url_bytes = 2048;
const max_env_bytes = 128;
const max_json_bytes = 1024 * 1024;
/// As many levels as fx offers for any model (`types.ReasoningEffort.max_options`).
pub const max_effort_levels = 16;
const max_effort_name_bytes = 64;
const max_headers = 16;
pub const max_header_name_bytes = 64;
const max_command_args = 16;
const max_command_arg_bytes = 1024;
/// One day: longer than any wait a person sits through, and it keeps every
/// bound far from overflow.
pub const max_timeout_ms = 24 * 60 * 60 * 1000;

pub const ParseError = Allocator.Error || error{
    InvalidJson,
    DuplicateField,
    LimitExceeded,
    InvalidObject,
    UnknownField,
    MissingField,
    InvalidProviderId,
    ReservedProviderId,
    InvalidProtocol,
    InvalidBaseUrl,
    InsecureBaseUrl,
    InvalidAuth,
    InvalidEnvironmentName,
    InvalidToolChoiceMode,
    InvalidModelId,
    InvalidModelMetadata,
    InvalidRequestFields,
    ReservedRequestField,
    InvalidEffortLevel,
    UnknownEffortLevel,
    InvalidHeader,
    InvalidHeaderName,
    ReservedHeader,
    InvalidTimeout,
    InvalidConnectionOption,
};

pub const Protocol = enum {
    @"openai-chat-completions",
    @"openai-responses",
    @"anthropic-messages",

    /// Where a model request goes, after the connection's base URL.
    pub fn request_path(self: Protocol) []const u8 {
        return switch (self) {
            .@"openai-chat-completions" => "/chat/completions",
            .@"openai-responses" => "/responses",
            .@"anthropic-messages" => "/messages",
        };
    }

    /// The top-level request fields fx writes itself, plus `instructions`:
    /// fx sends the system text as the first `input` item instead, so a
    /// fragment cannot add a second copy. A model's `request` fields and its
    /// effort levels cannot name one
    /// (`tests/tla/configured_provider/ConfiguredRequest.tla`
    /// OwnedKeysKeepFxValue). The reasoning controls are left out on purpose:
    /// an effort level is how a connection sets them.
    pub fn owned_request_fields(self: Protocol) []const []const u8 {
        return switch (self) {
            .@"openai-chat-completions" => &.{ "model", "messages", "stream", "stream_options", "tools", "tool_choice", "parallel_tool_calls", "max_tokens", "max_completion_tokens", "response_format" },
            .@"openai-responses" => &.{ "model", "input", "instructions", "stream", "store", "tools", "tool_choice", "parallel_tool_calls", "max_output_tokens", "include", "text" },
            .@"anthropic-messages" => &.{ "model", "messages", "system", "stream", "tools", "tool_choice", "max_tokens" },
        };
    }
};

pub const ToolChoiceMode = enum { omit, send };

/// The Chat Completions field that carries the output limit. Servers differ:
/// some read only one of the two and ignore the other without an error.
pub const OutputLimitField = enum { max_tokens, max_completion_tokens };

/// Describes a credential slot, never a credential value. Resolution belongs at
/// the effectful edge; `none` must omit Authorization rather than supply a token.
pub const Auth = union(enum) {
    none,
    bearer: []const u8,
    /// The helper program and its arguments, run without a shell, that prints the connection's token; it holds the argv, never a token.
    command: []const []const u8,
};

/// A request header whose value is read from the environment variable `env`
/// when a request is sent. Like `Auth`, it never holds the value.
pub const Header = struct {
    name: []const u8,
    env: []const u8,
};

/// How long one request may wait. Null keeps fx's own bound for that wait
/// (`tests/tla/configured_provider/ConfiguredDeadlines.tla`).
pub const Timeouts = struct {
    connect_ms: ?u32 = null,
    first_response_ms: ?u32 = null,
    stall_ms: ?u32 = null,
};

/// One effort level a model offers, and the request fields that choose it.
pub const EffortLevel = struct {
    name: []const u8,
    fields: request_fragment.Fragment,
};

pub const ModelMetadata = struct {
    id: []const u8,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
    supports_tool_use: ?bool = null,
    supports_vision: ?bool = null,
    /// Chat Completions only. Null sends `max_tokens`.
    output_limit_field: ?OutputLimitField = null,
    /// Fields sent with every request for the model.
    request: ?request_fragment.Fragment = null,
    /// The levels fx offers for the model, in the settings' order. Null means
    /// the settings do not say; an empty list says the model has none.
    reasoning_efforts: ?[]const EffortLevel = null,
    /// The level the model runs at when nothing asks for one: the session
    /// leaves its effort at `default`. It must be one of `reasoning_efforts`,
    /// so the fields that carry it are the model's own. A model set to a level
    /// of its own sends it on every call, which is how a server's own default
    /// is overridden for one model, such as a reviewer at `none`. A level the
    /// person picks always wins over it.
    reasoning_effort: ?[]const u8 = null,

    pub fn effort(self: *const ModelMetadata, name: []const u8) ?*const EffortLevel {
        const levels = self.reasoning_efforts orelse return null;
        for (levels) |*level| {
            if (std.mem.eql(u8, level.name, name)) return level;
        }
        return null;
    }
};

/// The first declared model's id, or null when the connection declares none.
/// Borrows from the definition.
pub fn firstDeclaredModel(def: *const Definition) ?[]const u8 {
    for (def.model_metadata) |metadata| {
        if (metadata.id.len > 0) return metadata.id;
    }
    return null;
}

/// Registry owns all slices. Treat definitions as immutable while borrowed by
/// requests; destroying the registry invalidates every definition and lookup.
pub const Definition = struct {
    id: []const u8,
    protocol: Protocol,
    base_url: []const u8,
    auth: Auth,
    tool_choice_mode: ToolChoiceMode = .omit,
    reviewer_model: ?[]const u8 = null,
    /// The effort level a review runs at, so a cheap reviewer answers without
    /// a reasoning trace while the session's own model keeps the level the
    /// person chose. Null: reviews run at that model's own level. With a
    /// `reviewer_model` set it must name a level that model can carry, its own
    /// or `model_defaults`', because fx sends a level through the fields the
    /// model declares for it. Without one the review model is the session's, so
    /// the level is kept and used only on the models that declare it.
    reviewer_effort: ?[]const u8 = null,
    /// The model that names a session from its first prompt. Null: sessions
    /// on this connection keep the title derived from the prompt.
    title_model: ?[]const u8 = null,
    /// The model that reads images for a selected model that cannot. Null:
    /// the connection has no image fallback.
    vision_model: ?[]const u8 = null,
    headers: []const Header = &.{},
    timeouts: Timeouts = .{},
    /// Ask the server for its model list (`GET {base_url}/models`). Off unless
    /// the settings turn it on, so fx never probes a server on its own
    /// (`tests/tla/configured_provider/ConfiguredCatalog.tla` NoRequestWhenOff).
    fetch_models: bool = false,
    /// Metadata for every model on the connection that does not set a field
    /// itself, including one the settings do not declare. Its `id` is empty.
    model_defaults: ?ModelMetadata = null,
    model_metadata: []const ModelMetadata = &.{},
    /// Helper working folder when this connection came from a mod (`<mods>/<name>`).
    working_dir: ?[]const u8 = null,
    /// Installed mod name when this connection came from a mod; null for settings.json.
    mod_name: ?[]const u8 = null,

    /// Caller owns the returned URL. base_url is already a validated API prefix.
    pub fn chat_url(self: Definition, alloc: Allocator) Allocator.Error![]u8 {
        return std.mem.concat(alloc, u8, &.{ self.base_url, "/chat/completions" });
    }

    /// The URL model requests go to for the connection's protocol. Caller owns it.
    pub fn request_url(self: Definition, alloc: Allocator) Allocator.Error![]u8 {
        return std.mem.concat(alloc, u8, &.{ self.base_url, self.protocol.request_path() });
    }

    /// The URL of the server's model list. Caller owns it.
    pub fn models_url(self: Definition, alloc: Allocator) Allocator.Error![]u8 {
        return std.mem.concat(alloc, u8, &.{ self.base_url, "/models" });
    }

    /// Borrowed metadata; absence and unspecified fields remain unknown.
    pub fn model(self: Definition, id: []const u8) ?*const ModelMetadata {
        if (id.len > max_model_bytes) return null;
        for (self.model_metadata) |*metadata| {
            if (std.mem.eql(u8, metadata.id, id)) return metadata;
        }
        return null;
    }

    /// What the connection knows about `id`: the model's own metadata, with
    /// `model_defaults` for each field it leaves out. Null when the settings
    /// say nothing about the model. The result borrows `id` and the registry.
    ///
    /// A default effort is always one of the levels the merged metadata
    /// declares, which the settings parser checks (`parse_model`).
    pub fn metadata_for(self: Definition, id: []const u8) ?ModelMetadata {
        if (id.len > max_model_bytes) return null;
        const declared = self.model(id);
        const defaults = self.model_defaults orelse return if (declared) |metadata| metadata.* else null;
        var merged: ModelMetadata = if (declared) |metadata| metadata.* else .{ .id = id };
        inline for (@typeInfo(ModelMetadata).@"struct".field_names) |name| {
            if (comptime !std.mem.eql(u8, name, "id")) {
                if (@field(merged, name) == null) @field(merged, name) = @field(defaults, name);
            }
        }
        return merged;
    }

    /// Non-secret route provenance, stable across credential rotation in the
    /// same environment slot. Length framing prevents ambiguous concatenations.
    /// This does not snapshot model/compatibility policy or authorize a send.
    pub fn binding_identity(self: Definition) [32]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("fx-configured-provider-v1");
        hash_part(&hash, self.id);
        hash_part(&hash, @tagName(self.protocol));
        hash_part(&hash, self.base_url);
        hash_part(&hash, @tagName(self.auth));
        switch (self.auth) {
            .none => {},
            .bearer => |env| hash_part(&hash, env),
            .command => |argv| {
                var count: [4]u8 = undefined;
                std.mem.writeInt(u32, &count, @intCast(argv.len), .little);
                hash.update(&count);
                for (argv) |arg| hash_part(&hash, arg);
            },
        }
        if (self.working_dir) |dir| hash_part(&hash, dir);
        return hash.finalResult();
    }
};

pub const ModSource = struct {
    name: []const u8,
    dir: []const u8,
};

/// Where in the providers object a refused setting is: its keys joined with
/// dots, such as `local.model_metadata.m.request.messages`, for the message
/// that tells the person (`config_runtime.configuredProviderMessage`). A key
/// that is not a plain word is quoted, and a long one is cut on a character
/// boundary, so the path stays one short line.
pub const FailurePath = struct {
    bytes: [max_bytes]u8 = undefined,
    len: usize = 0,
    starts: [max_depth]usize = undefined,
    depth: usize = 0,

    /// Deeper than any settings path: a connection, a model, a level, a field.
    const max_depth = 8;
    const max_key_bytes = 48;
    const cut_mark = "…";
    /// Every segment at its longest, so a path never runs out of room.
    const max_bytes = max_depth * (max_key_bytes + cut_mark.len + 3);

    pub fn text(self: *const FailurePath) []const u8 {
        return self.bytes[0..self.len];
    }

    fn push(self: *FailurePath, key: []const u8) void {
        if (self.depth < max_depth) self.starts[self.depth] = self.len;
        self.depth += 1;
        if (self.depth > max_depth) return;
        if (self.depth > 1) self.append(".");
        const plain = key.len > 0 and for (key) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') break false;
        } else true;
        if (!plain) self.append("\"");
        var end = @min(key.len, max_key_bytes);
        while (end < key.len and end > 0 and key[end] & 0xC0 == 0x80) end -= 1;
        for (key[0..end]) |byte| self.append(&.{if (byte < 0x20 or byte == 0x7f) '?' else byte});
        if (end < key.len) self.append(cut_mark);
        if (!plain) self.append("\"");
    }

    fn pop(self: *FailurePath) void {
        self.depth -= 1;
        if (self.depth < max_depth) self.len = self.starts[self.depth];
    }

    fn append(self: *FailurePath, part: []const u8) void {
        const room = @min(part.len, self.bytes.len - self.len);
        @memcpy(self.bytes[self.len..][0..room], part[0..room]);
        self.len += room;
    }
};

fn enter(at: ?*FailurePath, key: []const u8) void {
    if (at) |path| path.push(key);
}

fn leave(at: ?*FailurePath) void {
    if (at) |path| path.pop();
}

// `model_provider.zig` imports this file, so the advice spells the providers
// out; a test keeps them in the catalog's order.
const reserved_provider_advice = "gateway, google, codex, and grok are fx's own providers; give the connection another name";

/// What the person does about a setting fx refused with `err`, or null when
/// `err` is not one the settings parser returns.
pub fn failure_advice(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ReservedRequestField => "fx writes this field itself; remove it",
        error.ReservedHeader => "fx sets this header itself; remove it",
        error.InvalidHeader => "a header's value is {\"env\": \"VARIABLE\"}, the environment variable that holds it",
        error.InvalidHeaderName => "a header's name uses letters, digits, and !#$%&'*+-.^_`|~",
        error.DuplicateField => "another key here names the same thing, perhaps in other letter case; keep one",
        error.InvalidTimeout => "a timeout is a whole number of milliseconds from 1 to 86400000",
        error.InvalidEffortLevel => "an effort level's name uses letters, digits, -, _, and ., and is not auto, adaptive, or default",
        error.UnknownEffortLevel => "reasoning_effort and reviewer_effort name one of the levels that model's reasoning_efforts lists",
        error.UnknownField => "fx doesn't know this field; check its spelling or remove it",
        error.MissingField => "this field is required; add it",
        error.InvalidObject => "this must be a JSON object",
        error.InvalidProtocol => "the protocol is openai-chat-completions, openai-responses, or anthropic-messages",
        error.InvalidBaseUrl => "base_url is an http or https URL with no user, query, or fragment",
        error.InsecureBaseUrl => "base_url uses https, or http only for localhost, 127.0.0.1, or [::1]",
        error.InvalidAuth => "auth is {\"type\": \"none\"}, {\"type\": \"bearer\", \"env\": \"VARIABLE\"}, or {\"type\": \"command\", \"command\": [\"program\", \"argument\"]} where program is a bare name or an absolute path",
        error.InvalidEnvironmentName => "a variable's name uses letters, digits, and _, and does not start with a digit",
        error.InvalidProviderId => "a connection's name starts with a letter and uses letters, digits, _, and -",
        error.ReservedProviderId => reserved_provider_advice,
        error.InvalidToolChoiceMode => "tool_choice_mode is omit or send",
        error.InvalidConnectionOption => "this is true or false",
        error.InvalidModelId => "a model id is text with no control characters and no spaces at either end",
        error.InvalidModelMetadata => "fx can't use this value; fx.sh/docs/configure-fx/custom-model-connections lists each field",
        error.InvalidRequestFields => "request fields are a JSON object with non-empty keys, nested at most 16 deep",
        error.LimitExceeded => "this is over fx's limit; make it shorter, or use fewer entries",
        else => null,
    };
}

pub fn mod_failure_advice(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidAuth => "auth is {\"type\": \"none\"}, {\"type\": \"bearer\", \"env\": \"VARIABLE\"}, or {\"type\": \"command\", \"command\": [\"program\", \"argument\"]}; a mod's program must stay inside the mod",
        else => failure_advice(err),
    };
}

/// The longest header value fx sends from an environment variable.
pub const max_header_value_bytes = 16 * 1024;

/// Whether an environment variable's value can travel as a header value.
pub const HeaderValue = enum { usable, unset, empty, too_long, unsendable };

pub fn header_value(value: ?[]const u8) HeaderValue {
    const present = value orelse return .unset;
    if (present.len == 0) return .empty;
    if (present.len > max_header_value_bytes) return .too_long;
    for (present) |byte| {
        if (byte < 0x20 or byte == 0x7f) return .unsendable;
    }
    return .usable;
}

pub const Registry = struct {
    definitions: []const Definition = &.{},
    warnings: []const []const u8 = &.{},
    /// Holds every slice the definitions and warnings point at. Null for an
    /// empty registry and for a view built from another registry's `definitions`.
    arena: ?*std.heap.ArenaAllocator = null,

    /// Parse the providers object itself, not the surrounding settings object.
    /// All returned storage is owned, independent of `providers`, and must be
    /// freed with deinit using the same allocator. Errors leave no owned state.
    /// PRECONDITION: the caller's JSON parser must reject duplicate keys at all
    /// depths (including providers in the enclosing settings). Value's ObjectMap
    /// cannot retain evidence of duplicates already discarded by another parser.
    pub fn parse(alloc: Allocator, providers: std.json.Value) ParseError!Registry {
        return parse_located(alloc, providers, null);
    }

    /// `parse`, leaving in `at` where a refused setting is.
    pub fn parse_located(alloc: Allocator, providers: std.json.Value, at: ?*FailurePath) ParseError!Registry {
        return parse_located_impl(alloc, providers, at, null);
    }

    pub fn parse_located_for_mod(
        alloc: Allocator,
        providers: std.json.Value,
        at: ?*FailurePath,
        mod_source: ModSource,
    ) ParseError!Registry {
        return parse_located_impl(alloc, providers, at, mod_source);
    }

    /// Parses a mod's `providers` directly into the caller-owned `owned` arena.
    pub fn parse_definitions_for_mod(
        owned: Allocator,
        providers: std.json.Value,
        at: ?*FailurePath,
        mod_source: ModSource,
    ) ParseError![]const Definition {
        if (providers != .object) return error.InvalidObject;
        if (providers.object.count() > max_providers) return error.LimitExceeded;
        const definitions = try owned.alloc(Definition, providers.object.count());
        var iterator = providers.object.iterator();
        var index: usize = 0;
        while (iterator.next()) |entry| : (index += 1) {
            enter(at, entry.key_ptr.*);
            definitions[index] = try parse_definition(owned, entry.key_ptr.*, entry.value_ptr.*, at, mod_source);
            leave(at);
        }
        return definitions;
    }

    fn parse_located_impl(
        alloc: Allocator,
        providers: std.json.Value,
        at: ?*FailurePath,
        mod_source: ?ModSource,
    ) ParseError!Registry {
        if (providers != .object) return error.InvalidObject;
        if (providers.object.count() > max_providers) return error.LimitExceeded;
        const arena = try alloc.create(std.heap.ArenaAllocator);
        arena.* = .init(alloc);
        errdefer {
            arena.deinit();
            alloc.destroy(arena);
        }
        const owned = arena.allocator();
        const definitions_buf = try owned.alloc(Definition, providers.object.count());
        var warnings_list: std.ArrayList([]const u8) = .empty;
        var iterator = providers.object.iterator();
        var index: usize = 0;
        while (iterator.next()) |entry| {
            // Settings keep loading with a warning. A mod's connection is
            // refused in `parse_definition` instead.
            if (mod_source == null) {
                if (late_reserved_name(entry.key_ptr.*)) |reserved| {
                    const warning = try fmt_rt.allocPrint(
                        owned,
                        "providers.{s}: {s} is now fx's own provider; rename this connection to keep using it",
                        .{ entry.key_ptr.*, reserved },
                    );
                    try warnings_list.append(owned, warning);
                    continue;
                }
            }
            enter(at, entry.key_ptr.*);
            definitions_buf[index] = try parse_definition(owned, entry.key_ptr.*, entry.value_ptr.*, at, mod_source);
            leave(at);
            index += 1;
        }
        return .{
            .definitions = definitions_buf[0..index],
            .warnings = warnings_list.items,
            .arena = arena,
        };
    }

    /// Bounded, duplicate-rejecting convenience parser for a raw providers object.
    /// std.json.Value parses iteratively; input size also bounds nesting/work.
    /// The temporary JSON tree is released before returning the owned registry.
    /// A string longer than a URL may be, a request field's value included, is
    /// refused here.
    pub fn parse_json(alloc: Allocator, json: []const u8) ParseError!Registry {
        if (json.len > max_json_bytes) return error.LimitExceeded;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{
            .duplicate_field_behavior = .@"error",
            .max_value_len = max_url_bytes,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateField => return error.DuplicateField,
            error.ValueTooLong => return error.LimitExceeded,
            else => return error.InvalidJson,
        };
        defer parsed.deinit();
        return parse(alloc, parsed.value);
    }

    pub fn deinit(self: *Registry, alloc: Allocator) void {
        if (self.arena) |arena| {
            arena.deinit();
            alloc.destroy(arena);
        }
        self.* = .{};
    }

    /// Returns a borrow valid until registry teardown. IDs are case-sensitive.
    pub fn get(self: Registry, id: []const u8) ?*const Definition {
        if (id.len > max_id_bytes) return null;
        for (self.definitions) |*definition| {
            if (std.mem.eql(u8, definition.id, id)) return definition;
        }
        return null;
    }
};

/// `owned` is the registry's arena: a failure frees nothing here.
fn parse_definition(owned: Allocator, id: []const u8, value: std.json.Value, at: ?*FailurePath, mod_source: ?ModSource) ParseError!Definition {
    try validate_id(id);
    // A mod is new, so it has no old connection to keep: fx's later own
    // providers are refused like the first ones, not skipped with a warning.
    if (mod_source != null and is_late_reserved_id(id)) return error.ReservedProviderId;
    try check_fields(value, &.{ "protocol", "base_url", "auth", "tool_choice_mode", "reviewer_model", "reviewer_effort", "title_model", "vision_model", "headers", "timeouts", "fetch_models", "model_defaults", "model_metadata" }, at);
    enter(at, "protocol");
    const protocol_name = try required(value, "protocol");
    if (protocol_name != .string) return error.InvalidProtocol;
    const protocol = std.meta.stringToEnum(Protocol, protocol_name.string) orelse return error.InvalidProtocol;
    leave(at);
    enter(at, "base_url");
    const url = try required(value, "base_url");
    if (url != .string) return error.InvalidBaseUrl;
    const normalized = try validate_url(url.string);
    leave(at);
    enter(at, "auth");
    const auth = try parse_auth(owned, try required(value, "auth"), at, if (mod_source) |src| src.dir else null);
    leave(at);
    var mode: ToolChoiceMode = .omit;
    if (value.object.get("tool_choice_mode")) |choice| {
        enter(at, "tool_choice_mode");
        if (choice != .string) return error.InvalidToolChoiceMode;
        mode = if (std.mem.eql(u8, choice.string, "omit")) .omit else if (std.mem.eql(u8, choice.string, "send")) .send else return error.InvalidToolChoiceMode;
        leave(at);
    }
    var fetch_models = false;
    if (value.object.get("fetch_models")) |fetch| {
        enter(at, "fetch_models");
        if (fetch != .bool) return error.InvalidConnectionOption;
        fetch_models = fetch.bool;
        leave(at);
    }
    const reviewer_model = try optional_model(owned, value, "reviewer_model", at);
    const title_model = try optional_model(owned, value, "title_model", at);
    const vision_model = try optional_model(owned, value, "vision_model", at);
    const headers = if (value.object.get("headers")) |headers| try parse_headers(owned, headers, at) else &.{};
    const timeouts = if (value.object.get("timeouts")) |timeouts| try parse_timeouts(timeouts, at) else Timeouts{};
    var model_defaults: ?ModelMetadata = null;
    if (value.object.get("model_defaults")) |defaults| {
        enter(at, "model_defaults");
        model_defaults = try parse_model(owned, protocol, "", defaults, null, at);
        leave(at);
    }
    const model_metadata = if (value.object.get("model_metadata")) |metadata| try parse_metadata(owned, protocol, metadata, model_defaults, at) else &.{};
    // Checked against the reviewer model's own levels, which is where fx finds
    // the fields that carry it: the declared `reviewer_model` when the settings
    // name one, and nothing when they do not, since the session's model is not
    // this connection's to know.
    var reviewer_effort: ?[]const u8 = null;
    if (value.object.get("reviewer_effort")) |level| {
        enter(at, "reviewer_effort");
        if (level != .string) return error.InvalidModelMetadata;
        try validate_effort_name(level.string);
        if (reviewer_model) |reviewer| {
            const levels = carried_efforts(model_metadata, model_defaults, reviewer) orelse return error.UnknownEffortLevel;
            var declares = false;
            for (levels) |declared| {
                if (std.mem.eql(u8, declared.name, level.string)) declares = true;
            }
            if (!declares) return error.UnknownEffortLevel;
        }
        reviewer_effort = try owned.dupe(u8, level.string);
        leave(at);
    }
    return .{
        .id = try owned.dupe(u8, id),
        .protocol = protocol,
        .base_url = try owned.dupe(u8, normalized),
        .auth = auth,
        .tool_choice_mode = mode,
        .reviewer_model = reviewer_model,
        .reviewer_effort = reviewer_effort,
        .title_model = title_model,
        .vision_model = vision_model,
        .headers = headers,
        .timeouts = timeouts,
        .fetch_models = fetch_models,
        .model_defaults = model_defaults,
        .model_metadata = model_metadata,
        .working_dir = if (mod_source) |src| try owned.dupe(u8, src.dir) else null,
        .mod_name = if (mod_source) |src| try owned.dupe(u8, src.name) else null,
    };
}

/// The effort levels that can carry a level for `id`: the ones its own entry
/// declares, and `model_defaults`' when it declares none. Borrows from the
/// definition. Null when neither does, which means nothing can carry a level.
fn carried_efforts(model_metadata: []const ModelMetadata, model_defaults: ?ModelMetadata, id: []const u8) ?[]const EffortLevel {
    for (model_metadata) |metadata| {
        if (std.mem.eql(u8, metadata.id, id) and metadata.reasoning_efforts != null) return metadata.reasoning_efforts;
    }
    return if (model_defaults) |defaults| defaults.reasoning_efforts else null;
}

fn optional_model(owned: Allocator, parent: std.json.Value, key: []const u8, at: ?*FailurePath) ParseError!?[]const u8 {
    const present = parent.object.get(key) orelse return null;
    enter(at, key);
    if (present != .string) return error.InvalidModelId;
    try validate_model_id(present.string);
    leave(at);
    return try owned.dupe(u8, present.string);
}

/// `owned` is the registry's arena; the returned slices live there.
fn parse_auth(owned: Allocator, value: std.json.Value, at: ?*FailurePath, mod_dir: ?[]const u8) ParseError!Auth {
    try check_fields(value, &.{ "type", "env", "command" }, at);
    const kind = try required(value, "type");
    if (kind != .string) return error.InvalidAuth;
    if (std.mem.eql(u8, kind.string, "none")) {
        if (value.object.contains("env") or value.object.contains("command")) return error.InvalidAuth;
        return .none;
    }
    if (std.mem.eql(u8, kind.string, "bearer")) {
        if (value.object.contains("command")) return error.InvalidAuth;
        enter(at, "env");
        const env = try environment_name(try required(value, "env"));
        leave(at);
        return .{ .bearer = try owned.dupe(u8, env) };
    }
    if (std.mem.eql(u8, kind.string, "command")) {
        if (value.object.contains("env")) return error.InvalidAuth;
        enter(at, "command");
        const argv = try command_argv(owned, try required(value, "command"), mod_dir);
        leave(at);
        return .{ .command = argv };
    }
    return error.InvalidAuth;
}

/// The helper's argv, copied into `owned`. In settings.json, the program must be
/// a bare name or an absolute path; inside a mod, relative paths resolve under
/// `mod_dir` and any `..` segment is refused.
fn command_argv(owned: Allocator, value: std.json.Value, mod_dir: ?[]const u8) ParseError![]const []const u8 {
    if (value != .array) return error.InvalidAuth;
    const items = value.array.items;
    if (items.len == 0) return error.InvalidAuth;
    if (items.len > max_command_args) return error.LimitExceeded;
    const argv = try owned.alloc([]const u8, items.len);
    for (items, 0..) |item, index| argv[index] = try command_arg(owned, item, index == 0, mod_dir);
    return argv;
}

fn command_arg(owned: Allocator, value: std.json.Value, is_program: bool, mod_dir: ?[]const u8) ParseError![]const u8 {
    if (value != .string) return error.InvalidAuth;
    const arg = value.string;
    if (arg.len == 0) return error.InvalidAuth;
    if (arg.len > max_command_arg_bytes) return error.LimitExceeded;
    if (is_program) {
        return mod_program.resolve(owned, arg, mod_dir) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidProgram => error.InvalidAuth,
            error.PathTooLong => error.LimitExceeded,
        };
    }
    if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidAuth;
    return owned.dupe(u8, arg);
}

/// The name of an environment variable, borrowed from `value`.
fn environment_name(value: std.json.Value) ParseError![]const u8 {
    if (value != .string) return error.InvalidEnvironmentName;
    const env = value.string;
    if (env.len > max_env_bytes) return error.LimitExceeded;
    if (env.len == 0 or (!std.ascii.isAlphabetic(env[0]) and env[0] != '_')) return error.InvalidEnvironmentName;
    for (env) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.InvalidEnvironmentName;
    }
    return env;
}

/// Headers fx sets on every request, or that the transport owns. `auth` is
/// how a connection sets Authorization.
const reserved_headers = [_][]const u8{ "authorization", "content-type", "content-length", "host", "accept", "accept-encoding", "user-agent", "connection", "transfer-encoding" };

/// Whether `name` is one of `reserved_headers`, in any letter case.
pub fn is_reserved_header(name: []const u8) bool {
    for (reserved_headers) |reserved| {
        if (std.ascii.eqlIgnoreCase(name, reserved)) return true;
    }
    return false;
}

fn parse_headers(owned: Allocator, value: std.json.Value, at: ?*FailurePath) ParseError![]const Header {
    enter(at, "headers");
    if (value != .object) return error.InvalidObject;
    if (value.object.count() > max_headers) return error.LimitExceeded;
    const headers = try owned.alloc(Header, value.object.count());
    var iterator = value.object.iterator();
    var index: usize = 0;
    while (iterator.next()) |entry| : (index += 1) {
        const name = entry.key_ptr.*;
        enter(at, name);
        if (name.len > max_header_name_bytes) return error.LimitExceeded;
        if (name.len == 0) return error.InvalidHeaderName;
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return error.InvalidHeaderName;
        }
        if (is_reserved_header(name)) return error.ReservedHeader;
        // Header names are case-insensitive, so two spellings are one header.
        for (headers[0..index]) |earlier| {
            if (std.ascii.eqlIgnoreCase(earlier.name, name)) return error.DuplicateField;
        }
        const slot = entry.value_ptr.*;
        if (slot != .object) return error.InvalidHeader;
        try check_fields(slot, &.{"env"}, at);
        enter(at, "env");
        const env = try environment_name(try required(slot, "env"));
        leave(at);
        headers[index] = .{
            .name = try owned.dupe(u8, name),
            .env = try owned.dupe(u8, env),
        };
        leave(at);
    }
    leave(at);
    return headers;
}

fn parse_timeouts(value: std.json.Value, at: ?*FailurePath) ParseError!Timeouts {
    enter(at, "timeouts");
    if (value != .object) return error.InvalidObject;
    try check_fields(value, &.{ "connect_ms", "first_response_ms", "stall_ms" }, at);
    const timeouts: Timeouts = .{
        .connect_ms = try timeout(value, "connect_ms", at),
        .first_response_ms = try timeout(value, "first_response_ms", at),
        .stall_ms = try timeout(value, "stall_ms", at),
    };
    leave(at);
    return timeouts;
}

fn timeout(parent: std.json.Value, key: []const u8, at: ?*FailurePath) ParseError!?u32 {
    const present = parent.object.get(key) orelse return null;
    enter(at, key);
    if (present != .integer or present.integer <= 0 or present.integer > max_timeout_ms) return error.InvalidTimeout;
    leave(at);
    return @intCast(present.integer);
}

fn parse_metadata(owned: Allocator, protocol: Protocol, value: std.json.Value, defaults: ?ModelMetadata, at: ?*FailurePath) ParseError![]const ModelMetadata {
    enter(at, "model_metadata");
    if (value != .object) return error.InvalidObject;
    if (value.object.count() > max_models) return error.LimitExceeded;
    const models = try owned.alloc(ModelMetadata, value.object.count());
    var iterator = value.object.iterator();
    var index: usize = 0;
    while (iterator.next()) |entry| : (index += 1) {
        enter(at, entry.key_ptr.*);
        try validate_model_id(entry.key_ptr.*);
        models[index] = try parse_model(owned, protocol, entry.key_ptr.*, entry.value_ptr.*, defaults, at);
        leave(at);
    }
    leave(at);
    return models;
}

fn parse_model(owned: Allocator, protocol: Protocol, id: []const u8, metadata: std.json.Value, inherited: ?ModelMetadata, at: ?*FailurePath) ParseError!ModelMetadata {
    try check_fields(metadata, &.{ "context_window", "max_output_tokens", "supports_tool_use", "supports_vision", "output_limit_field", "request", "reasoning_efforts", "reasoning_effort" }, at);
    const context = try positive_limit(metadata, "context_window", at);
    const output = try positive_limit(metadata, "max_output_tokens", at);
    if (context != null and output != null and output.? >= context.?) {
        enter(at, "max_output_tokens");
        return error.InvalidModelMetadata;
    }
    var limit_field: ?OutputLimitField = null;
    if (metadata.object.get("output_limit_field")) |field| {
        enter(at, "output_limit_field");
        // The other protocols each have one field for the limit.
        if (protocol != .@"openai-chat-completions" or field != .string) return error.InvalidModelMetadata;
        limit_field = std.meta.stringToEnum(OutputLimitField, field.string) orelse return error.InvalidModelMetadata;
        leave(at);
    }
    const fx_fields = protocol.owned_request_fields();
    var request: ?request_fragment.Fragment = null;
    if (metadata.object.get("request")) |fields| {
        enter(at, "request");
        request = try parse_fragment(owned, fields, fx_fields, at);
        leave(at);
    }
    var efforts: ?[]const EffortLevel = null;
    if (metadata.object.get("reasoning_efforts")) |levels| {
        enter(at, "reasoning_efforts");
        efforts = try parse_efforts(owned, levels, fx_fields, at);
        leave(at);
    }
    var effort_default: ?[]const u8 = null;
    if (metadata.object.get("reasoning_effort")) |level| {
        enter(at, "reasoning_effort");
        if (level != .string) return error.InvalidModelMetadata;
        try validate_effort_name(level.string);
        // fx sends a level through the fields the model declares for it, so a
        // level set here has to be one of them: the model's own, or
        // `model_defaults`' when the model leaves its levels out. A model that
        // declares no level at all cannot carry one.
        const listed = efforts orelse (if (inherited) |known| known.reasoning_efforts orelse null else null);
        var declares = false;
        if (listed) |levels| {
            for (levels) |declared| {
                if (std.mem.eql(u8, declared.name, level.string)) declares = true;
            }
        }
        if (!declares) return error.UnknownEffortLevel;
        effort_default = try owned.dupe(u8, level.string);
        leave(at);
    } else if (inherited) |known| {
        effort_default = known.reasoning_effort;
    }
    return .{
        .id = try owned.dupe(u8, id),
        .context_window = context,
        .max_output_tokens = output,
        .supports_tool_use = try optional_bool(metadata, "supports_tool_use", at),
        .supports_vision = try optional_bool(metadata, "supports_vision", at),
        .output_limit_field = limit_field,
        .request = request,
        .reasoning_efforts = efforts,
        .reasoning_effort = effort_default,
    };
}

fn parse_efforts(owned: Allocator, value: std.json.Value, fx_fields: []const []const u8, at: ?*FailurePath) ParseError![]const EffortLevel {
    if (value != .object) return error.InvalidObject;
    if (value.object.count() > max_effort_levels) return error.LimitExceeded;
    const levels = try owned.alloc(EffortLevel, value.object.count());
    var iterator = value.object.iterator();
    var index: usize = 0;
    while (iterator.next()) |entry| : (index += 1) {
        enter(at, entry.key_ptr.*);
        try validate_effort_name(entry.key_ptr.*);
        levels[index] = .{
            .name = try owned.dupe(u8, entry.key_ptr.*),
            .fields = try parse_fragment(owned, entry.value_ptr.*, fx_fields, at),
        };
        leave(at);
    }
    return levels;
}

/// A request fragment; when a key is refused, `at` ends at that key.
fn parse_fragment(owned: Allocator, value: std.json.Value, fx_fields: []const []const u8, at: ?*FailurePath) ParseError!request_fragment.Fragment {
    var refused: ?[]const u8 = null;
    return request_fragment.parseReporting(owned, value, fx_fields, &refused) catch |err| {
        if (refused) |key| enter(at, key);
        return err;
    };
}

/// A level's name follows the rule for an effort anywhere in fx
/// (`types.ReasoningEffort`), and is never one of the words for "no level".
fn validate_effort_name(name: []const u8) error{ LimitExceeded, InvalidEffortLevel }!void {
    if (name.len > max_effort_name_bytes) return error.LimitExceeded;
    if (name.len == 0) return error.InvalidEffortLevel;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return error.InvalidEffortLevel;
    }
    for ([_][]const u8{ "auto", "adaptive", "default" }) |unset| {
        if (std.ascii.eqlIgnoreCase(name, unset)) return error.InvalidEffortLevel;
    }
}

fn positive_limit(parent: std.json.Value, key: []const u8, at: ?*FailurePath) ParseError!?u32 {
    const present = parent.object.get(key) orelse return null;
    enter(at, key);
    if (present != .integer or present.integer <= 0 or present.integer > std.math.maxInt(u32)) return error.InvalidModelMetadata;
    leave(at);
    return @intCast(present.integer);
}

fn optional_bool(parent: std.json.Value, key: []const u8, at: ?*FailurePath) ParseError!?bool {
    const present = parent.object.get(key) orelse return null;
    enter(at, key);
    if (present != .bool) return error.InvalidModelMetadata;
    leave(at);
    return present.bool;
}

/// Refuses a key `allowed` does not list; `at` then ends at that key.
fn check_fields(value: std.json.Value, allowed: []const []const u8, at: ?*FailurePath) ParseError!void {
    if (value != .object) return error.InvalidObject;
    for (value.object.keys()) |key| {
        for (allowed) |name| {
            if (std.mem.eql(u8, key, name)) break;
        } else {
            enter(at, key);
            return error.UnknownField;
        }
    }
}

fn required(value: std.json.Value, name: []const u8) ParseError!std.json.Value {
    return value.object.get(name) orelse error.MissingField;
}

/// Built-in provider names added after custom connections shipped; skipped
/// with a non-fatal warning in saved `providers` so existing files stay usable.
pub const late_reserved_ids = [_][]const u8{"google"};

pub fn late_reserved_name(id: []const u8) ?[]const u8 {
    for (late_reserved_ids) |reserved| {
        if (std.ascii.eqlIgnoreCase(id, reserved)) return reserved;
    }
    return null;
}

pub fn is_late_reserved_id(id: []const u8) bool {
    return late_reserved_name(id) != null;
}

// Named connection IDs are ASCII [A-Za-z][A-Za-z0-9_-]*. Built-in names are
// reserved case-insensitively, matching the existing provider selector.
pub fn validate_id(id: []const u8) error{ LimitExceeded, InvalidProviderId, ReservedProviderId }!void {
    if (id.len > max_id_bytes) return error.LimitExceeded;
    if (id.len == 0 or !std.ascii.isAlphabetic(id[0])) return error.InvalidProviderId;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return error.InvalidProviderId;
    }
    for ([_][]const u8{ "gateway", "codex", "grok" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(id, reserved)) return error.ReservedProviderId;
    }
}

pub fn validate_model_id(id: []const u8) error{ LimitExceeded, InvalidModelId }!void {
    if (id.len > max_model_bytes) return error.LimitExceeded;
    if (id.len == 0 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidModelId;
    if (std.mem.trim(u8, id, " \t\r\n").len != id.len) return error.InvalidModelId;
    for (id) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidModelId;
    }
}

/// Returns a borrow, removing only one optional trailing slash. No decoding,
/// case folding, default-port removal, or path-prefix rewriting is performed.
fn validate_url(url: []const u8) ParseError![]const u8 {
    if (url.len > max_url_bytes) return error.LimitExceeded;
    for (url) |byte| {
        if (byte <= 0x20 or byte >= 0x7f or byte == '\\') return error.InvalidBaseUrl;
    }
    const uri = std.Uri.parse(url) catch return error.InvalidBaseUrl;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidBaseUrl;
    const host = (uri.host orelse return error.InvalidBaseUrl).percent_encoded;
    if (host.len == 0) return error.InvalidBaseUrl;
    // Check the complete authority: Uri.parse alone accepts some malformed
    // bracket suffixes and parseInt accepts signs/underscores in ports.
    const rest = url[uri.scheme.len + 1 ..];
    if (!std.mem.startsWith(u8, rest, "//")) return error.InvalidBaseUrl;
    const authority = rest[2 .. 2 + (std.mem.findScalar(u8, rest[2..], '/') orelse rest.len - 2)];
    if (!std.mem.startsWith(u8, authority, host)) return error.InvalidBaseUrl;
    const port = authority[host.len..];
    if (port.len != 0) {
        if (port[0] != ':' or port.len < 2 or port.len > 6) return error.InvalidBaseUrl;
        for (port[1..]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidBaseUrl;
        const number = std.fmt.parseInt(u16, port[1..], 10) catch return error.InvalidBaseUrl;
        if (number == 0) return error.InvalidBaseUrl;
    }
    if (host[0] == '[') {
        if (host.len < 3 or host[host.len - 1] != ']') return error.InvalidBaseUrl;
        _ = std.Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return error.InvalidBaseUrl;
    } else {
        if (host.len > 253) return error.InvalidBaseUrl;
        var labels = std.mem.splitScalar(u8, host, '.');
        while (labels.next()) |label| {
            if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return error.InvalidBaseUrl;
            for (label) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return error.InvalidBaseUrl;
        }
    }
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.InsecureBaseUrl;
        if (!std.mem.eql(u8, host, "127.0.0.1") and !std.mem.eql(u8, host, "[::1]") and !std.ascii.eqlIgnoreCase(host, "localhost")) return error.InsecureBaseUrl;
    }
    // Preserve encoded path bytes but reject malformed escapes and encoded
    // controls so later HTTP construction cannot reinterpret unsafe bytes.
    const path = uri.path.percent_encoded;
    var index: usize = 0;
    while (index < path.len) : (index += 1) {
        const byte = path[index];
        if (byte == '%') {
            if (path.len - index < 3) return error.InvalidBaseUrl;
            const decoded = std.fmt.parseInt(u8, path[index + 1 ..][0..2], 16) catch return error.InvalidBaseUrl;
            if (!std.ascii.isHex(path[index + 1]) or !std.ascii.isHex(path[index + 2]) or decoded < 0x20 or decoded == 0x7f) return error.InvalidBaseUrl;
            index += 2;
        } else if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "/-._~!$&'()*+,;=:@", byte) == null) return error.InvalidBaseUrl;
    }
    return if (std.mem.endsWith(u8, url, "/")) url[0 .. url.len - 1] else url;
}

fn hash_part(hash: *std.crypto.hash.sha2.Sha256, part: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(part.len), .big);
    hash.update(&length);
    hash.update(part);
}

const test_json =
    \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1/","auth":{"type":"none"}},
    \\"router":{"protocol":"openai-chat-completions","base_url":"https://openrouter.ai/api/v1","auth":{"type":"bearer","env":"OPENROUTER_API_KEY"},"tool_choice_mode":"send","reviewer_model":"openai/review","model_metadata":{"openai/gpt-4.1":{"context_window":8192,"max_output_tokens":1024,"supports_tool_use":true,"supports_vision":false},"unknown":{}}}}
;

test "first declared model is the first entry's id, and null when none is declared" {
    const with_models = [_]ModelMetadata{ .{ .id = "openai/gpt-4.1-mini" }, .{ .id = "second" } };
    const models_def: Definition = .{ .id = "gw-demo", .protocol = .@"openai-chat-completions", .base_url = "http://127.0.0.1:1/v1", .auth = .none, .model_metadata = &with_models };
    try std.testing.expectEqualStrings("openai/gpt-4.1-mini", firstDeclaredModel(&models_def).?);

    const none_def: Definition = .{ .id = "bare", .protocol = .@"openai-chat-completions", .base_url = "http://127.0.0.1:1/v1", .auth = .none };
    try std.testing.expect(firstDeclaredModel(&none_def) == null);

    const empty_id = [_]ModelMetadata{ .{ .id = "" }, .{ .id = "after-empty" } };
    const empty_def: Definition = .{ .id = "blank", .protocol = .@"openai-chat-completions", .base_url = "http://127.0.0.1:1/v1", .auth = .none, .model_metadata = &empty_id };
    try std.testing.expectEqualStrings("after-empty", firstDeclaredModel(&empty_def).?);

    const only_empty = [_]ModelMetadata{.{ .id = "" }};
    const only_empty_def: Definition = .{ .id = "blank2", .protocol = .@"openai-chat-completions", .base_url = "http://127.0.0.1:1/v1", .auth = .none, .model_metadata = &only_empty };
    try std.testing.expect(firstDeclaredModel(&only_empty_def) == null);
}

test "configured provider owns definitions and preserves unknown metadata" {
    const alloc = std.testing.allocator;
    const input = try alloc.dupe(u8, test_json);
    var registry = try Registry.parse_json(alloc, input);
    alloc.free(input);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), registry.definitions.len);
    const local = registry.get("local").?;
    try std.testing.expectEqual(Auth.none, local.auth);
    try std.testing.expectEqual(ToolChoiceMode.omit, local.tool_choice_mode);
    try std.testing.expect(local.reviewer_model == null);
    const chat = try local.chat_url(alloc);
    defer alloc.free(chat);
    try std.testing.expectEqualStrings("http://localhost:11434/v1/chat/completions", chat);
    const router = registry.get("router").?;
    try std.testing.expectEqualStrings("OPENROUTER_API_KEY", router.auth.bearer);
    try std.testing.expectEqualStrings("openai/review", router.reviewer_model.?);
    try std.testing.expectEqual(ToolChoiceMode.send, router.tool_choice_mode);
    const metadata = router.model("openai/gpt-4.1").?;
    try std.testing.expectEqual(@as(?u32, 8192), metadata.context_window);
    try std.testing.expectEqual(@as(?u32, 1024), metadata.max_output_tokens);
    try std.testing.expectEqual(@as(?bool, true), metadata.supports_tool_use);
    try std.testing.expectEqual(@as(?bool, false), metadata.supports_vision);
    const unknown = router.model("unknown").?;
    try std.testing.expect(unknown.context_window == null and unknown.max_output_tokens == null);
    try std.testing.expect(unknown.supports_tool_use == null and unknown.supports_vision == null);
    try std.testing.expect(router.model("missing") == null);
    try std.testing.expect(registry.get("Router") == null);
}

test "configured provider URL policy and prefix normalization" {
    const valid = [_][2][]const u8{
        .{ "https://example.com", "https://example.com" },
        .{ "https://example.com/", "https://example.com" },
        .{ "https://example.com/api/v1/", "https://example.com/api/v1" },
        .{ "https://example.com/a//b/%2f/", "https://example.com/a//b/%2f" },
        .{ "http://localhost", "http://localhost" },
        .{ "http://127.0.0.1:80/v1", "http://127.0.0.1:80/v1" },
        .{ "http://[::1]:65535/v1", "http://[::1]:65535/v1" },
        .{ "HTTPS://Example.com/API/V1", "HTTPS://Example.com/API/V1" },
        .{ "https://[2001:db8::1]/v1", "https://[2001:db8::1]/v1" },
    };
    for (valid) |pair| try std.testing.expectEqualStrings(pair[1], try validate_url(pair[0]));
    const invalid = [_][]const u8{
        "",                          "https:/example.com",      "https://",                  "https://user:secret@example.com", "https://@example.com",      "https://example.com?",  "https://example.com#",
        "https://example.com/\r\nx", "https://example.com/a b", "https://example.com\\evil", "https://example.com/%0a",         "https://example.com/%7f",   "https://example.com/%", "https://example.com/%zz",
        "https://example.com:",      "https://example.com:+80", "https://example.com:-1",    "https://example.com:8_0",         "https://example.com:65536", "https://example.com:0", "https://example.com:abc",
        "https://[::1]extra",        "https://[::1]extra:80",   "https://[not-ip]:80",       "https://::1",                     "https://%6cocalhost",       "https://bad..host",     "https://-bad.host",
        "https://bad_host",
    };
    for (invalid) |url| try std.testing.expectError(error.InvalidBaseUrl, validate_url(url));
    const insecure = [_][]const u8{ "http://example.com", "ftp://example.com", "http://127.0.0.2", "http://127.1", "http://2130706433", "http://localhost.evil", "http://[::ffff:127.0.0.1]", "http://[0:0:0:0:0:0:0:1]" };
    for (insecure) |url| try std.testing.expectError(error.InsecureBaseUrl, validate_url(url));
}

test "configured provider binding identity separates name endpoint and auth slot" {
    var registry = try Registry.parse_json(std.testing.allocator, test_json);
    defer registry.deinit(std.testing.allocator);
    const original = registry.get("router").?.*;
    const identity = original.binding_identity();
    try std.testing.expectEqual(identity, original.binding_identity());
    var changed = original;
    changed.id = "other";
    try std.testing.expect(!std.mem.eql(u8, &identity, &changed.binding_identity()));
    changed = original;
    changed.base_url = "https://example.com/api/v1";
    try std.testing.expect(!std.mem.eql(u8, &identity, &changed.binding_identity()));
    changed = original;
    changed.auth = .{ .bearer = "OTHER_KEY" };
    try std.testing.expect(!std.mem.eql(u8, &identity, &changed.binding_identity()));
    changed.auth = .none;
    try std.testing.expect(!std.mem.eql(u8, &identity, &changed.binding_identity()));
    changed = original;
    changed.base_url = try validate_url("https://openrouter.ai/api/v1/");
    try std.testing.expectEqual(identity, changed.binding_identity());
}

test "configured provider duplicate keys are rejected before Value loses evidence" {
    for ([_][]const u8{
        "{\"local\":{},\"local\":{}}",
        "{\"local\":{\"protocol\":1,\"protocol\":2}}",
        "{\"local\":{\"auth\":{\"type\":\"none\",\"type\":\"bearer\"}}}",
        "{\"local\":{\"model_metadata\":{\"model\":{},\"model\":{}}}}",
        "{\"local\":{\"model_metadata\":{\"model\":{\"supports_vision\":true,\"supports_vision\":false}}}}",
        "{\"local\":{},\"lo\\u0063al\":{}}",
    }) |json| try std.testing.expectError(error.DuplicateField, Registry.parse_json(std.testing.allocator, json));
}

fn test_allocations(alloc: Allocator) !void {
    var registry = try Registry.parse_json(alloc, test_json);
    defer registry.deinit(alloc);
    const definition = registry.get("router").?;
    const chat = try definition.chat_url(alloc);
    defer alloc.free(chat);
    _ = definition.binding_identity();
}

test "configured provider allocation failures release partial registry and URLs" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, test_allocations, .{});
}

const test_required_fields = "\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"none\"}";

test "configured provider invalid schemas fail explicitly" {
    const cases = [_]struct { json: []const u8, err: ParseError }{
        .{ .json = "{", .err = error.InvalidJson },
        .{ .json = "null", .err = error.InvalidObject },
        .{ .json = "[]", .err = error.InvalidObject },
        .{ .json = "{\"\":{}}", .err = error.InvalidProviderId },
        .{ .json = "{\"1local\":{}}", .err = error.InvalidProviderId },
        .{ .json = "{\"local.host\":{}}", .err = error.InvalidProviderId },
        .{ .json = "{\"local/host\":{}}", .err = error.InvalidProviderId },
        .{ .json = "{\" local\":{}}", .err = error.InvalidProviderId },
        .{ .json = "{\"GATEWAY\":{}}", .err = error.ReservedProviderId },
        .{ .json = "{\"codex\":{}}", .err = error.ReservedProviderId },
        .{ .json = "{\"Grok\":{}}", .err = error.ReservedProviderId },
        .{ .json = "{\"local\":null}", .err = error.InvalidObject },
        .{ .json = "{\"local\":{}}", .err = error.MissingField },
        .{ .json = "{\"local\":{\"protocol\":\"responses\"}}", .err = error.InvalidProtocol },
        .{ .json = "{\"local\":{\"protocol\":false}}", .err = error.InvalidProtocol },
        .{ .json = "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":null}}", .err = error.InvalidBaseUrl },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"secret\":\"not-allowed\"}}", .err = error.UnknownField },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"tool_choice_mode\":\"auto\"}}", .err = error.InvalidToolChoiceMode },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"tool_choice_mode\":null}}", .err = error.InvalidToolChoiceMode },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"reviewer_model\":null}}", .err = error.InvalidModelId },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"reviewer_model\":\"\"}}", .err = error.InvalidModelId },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"reviewer_model\":\"bad\\nmodel\"}}", .err = error.InvalidModelId },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":null}}", .err = error.InvalidObject },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"\":{}}}}", .err = error.InvalidModelId },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":[]}}}", .err = error.InvalidObject },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":0}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":-1}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":1.5}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":4294967296}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"max_output_tokens\":null}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"max_output_tokens\":\"10\"}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":1,\"max_output_tokens\":1}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":2,\"max_output_tokens\":3}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_tool_use\":1}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_vision\":null}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_search\":true}}}}", .err = error.UnknownField },
    };
    for (cases) |case| try std.testing.expectError(case.err, Registry.parse_json(std.testing.allocator, case.json));
    try std.testing.expectError(error.ReservedProviderId, validate_id("Grok"));
}

test "late reserved provider name is skipped with warning while sibling connections load" {
    const alloc = std.testing.allocator;
    const json =
        \\{"google":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"none"}},
        \\"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1","auth":{"type":"none"}}}
    ;
    var registry = try Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), registry.definitions.len);
    try std.testing.expect(registry.get("local") != null);
    try std.testing.expect(registry.get("google") == null);
    try std.testing.expectEqual(@as(usize, 1), registry.warnings.len);
    try std.testing.expectEqualStrings(
        "providers.google: google is now fx's own provider; rename this connection to keep using it",
        registry.warnings[0],
    );
}

test "a mod connection named after one of fx's own providers is refused, also a later one" {
    const alloc = std.testing.allocator;
    const mod_dir = "/tmp/fx-home/mods/glm";
    for ([_][]const u8{ "google", "Google", "gateway" }) |name| {
        const json = try alloc.print(
            "{{\"{s}\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{{\"type\":\"none\"}}}},\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{{\"type\":\"none\"}}}}}}",
            .{name},
        );
        defer alloc.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{ .duplicate_field_behavior = .@"error" });
        defer parsed.deinit();

        var at: FailurePath = .{};
        try std.testing.expectError(error.ReservedProviderId, Registry.parse_located_for_mod(alloc, parsed.value, &at, .{ .name = "glm", .dir = mod_dir }));
        try std.testing.expectEqualStrings(name, at.text());

        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        try std.testing.expectError(error.ReservedProviderId, Registry.parse_definitions_for_mod(arena_state.allocator(), parsed.value, null, .{ .name = "glm", .dir = mod_dir }));
    }
    try std.testing.expect(std.mem.find(u8, mod_failure_advice(error.ReservedProviderId).?, "google") != null);
}

test "configured provider auth admits only explicit none, a portable environment variable, or a bounded command" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, err: ParseError }{
        .{ .json = "null", .err = error.InvalidObject },
        .{ .json = "{}", .err = error.MissingField },
        .{ .json = "{\"type\":false}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"basic\"}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"none\",\"env\":\"KEY\"}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"none\",\"env\":null}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"bearer\"}", .err = error.MissingField },
        .{ .json = "{\"type\":\"bearer\",\"env\":null}", .err = error.InvalidEnvironmentName },
        .{ .json = "{\"type\":\"bearer\",\"env\":\"\"}", .err = error.InvalidEnvironmentName },
        .{ .json = "{\"type\":\"bearer\",\"env\":\"1KEY\"}", .err = error.InvalidEnvironmentName },
        .{ .json = "{\"type\":\"bearer\",\"env\":\"${KEY}\"}", .err = error.InvalidEnvironmentName },
        .{ .json = "{\"type\":\"bearer\",\"env\":\"KEY=secret\"}", .err = error.InvalidEnvironmentName },
        .{ .json = "{\"type\":\"bearer\",\"env\":\"KEY\\n\"}", .err = error.InvalidEnvironmentName },
        .{ .json = "{\"type\":\"bearer\",\"env\":\"KEY\",\"token\":\"literal\"}", .err = error.UnknownField },
        .{ .json = "{\"type\":\"bearer\",\"command\":\"get-key\"}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\",\"command\":[\"/bin/x\"],\"env\":\"KEY\"}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"none\",\"command\":[\"/bin/x\"]}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"bearer\",\"env\":\"KEY\",\"command\":[\"/bin/x\"]}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\"}", .err = error.MissingField },
        .{ .json = "{\"type\":\"command\",\"command\":\"/bin/x\"}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\",\"command\":{}}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\",\"command\":[]}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\",\"command\":[1]}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\",\"command\":[\"/bin/x\",null]}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\",\"command\":[\"\"]}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\",\"command\":[\"/bin/x\\u0000\"]}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\",\"command\":[\"./x\"]}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\",\"command\":[\"bin/x\"]}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"command\",\"command\":[" ++ text_utils.repeat("\"a\",", max_command_args) ++ "\"a\"]}", .err = error.LimitExceeded },
        .{ .json = "{\"type\":\"command\",\"command\":[\"" ++ text_utils.repeat("a", max_command_arg_bytes + 1) ++ "\"]}", .err = error.LimitExceeded },
    };
    for (cases) |case| {
        const json = try alloc.print("{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com\",\"auth\":{s}}}}}", .{case.json});
        defer alloc.free(json);
        try std.testing.expectError(case.err, Registry.parse_json(alloc, json));
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    for ([_][]const u8{ "{\"type\":\"command\",\"command\":[\"/usr/bin/x\"]}", "{\"type\":\"command\",\"command\":[\"x\"]}" }) |good| {
        var parsed_cmd = try std.json.parseFromSlice(std.json.Value, alloc, good, .{});
        defer parsed_cmd.deinit();
        try std.testing.expectEqual(@as(usize, 1), (try parse_auth(arena.allocator(), parsed_cmd.value, null, null)).command.len);
    }
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"bearer\",\"env\":\"_key_2\"}", .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("_key_2", (try parse_auth(arena.allocator(), parsed.value, null, null)).bearer);
}

test "configured provider command auth keeps its argv in order" {
    const alloc = std.testing.allocator;
    const json = "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com\",\"auth\":{\"type\":\"command\",\"command\":[\"/usr/bin/printf\",\"{\\\"token\\\":\\\"t\\\"}\",\"--flag\"]}}}";
    var registry = try Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    const argv = registry.get("local").?.auth.command;
    try std.testing.expectEqual(@as(usize, 3), argv.len);
    try std.testing.expectEqualStrings("/usr/bin/printf", argv[0]);
    try std.testing.expectEqualStrings("{\"token\":\"t\"}", argv[1]);
    try std.testing.expectEqualStrings("--flag", argv[2]);
}

test "configured provider command auth takes sixteen arguments of the largest size" {
    const alloc = std.testing.allocator;
    const json = "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com\",\"auth\":{\"type\":\"command\",\"command\":[" ++ text_utils.repeat("\"a\",", max_command_args - 1) ++ "\"" ++ text_utils.repeat("b", max_command_arg_bytes) ++ "\"]}}}";
    var registry = try Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    const argv = registry.get("local").?.auth.command;
    try std.testing.expectEqual(@as(usize, max_command_args), argv.len);
    try std.testing.expectEqual(@as(usize, max_command_arg_bytes), argv[max_command_args - 1].len);
}

test "configured provider refuses a bad command argument at the command path" {
    const alloc = std.testing.allocator;
    const json = "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com\",\"auth\":{\"type\":\"command\",\"command\":[\"/bin/x\",\"\"]}}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    var at: FailurePath = .{};
    try std.testing.expectError(error.InvalidAuth, Registry.parse_located(alloc, parsed.value, &at));
    try std.testing.expectEqualStrings("local.auth.command", at.text());
}

fn command_identity(alloc: Allocator, argv_json: []const u8) ![32]u8 {
    const json = try std.mem.concat(alloc, u8, &.{ "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com\",\"auth\":{\"type\":\"command\",\"command\":", argv_json, "}}}" });
    defer alloc.free(json);
    var registry = try Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    return registry.get("local").?.binding_identity();
}

test "configured provider command identity follows the argv exactly" {
    const alloc = std.testing.allocator;
    const first = try command_identity(alloc, "[\"/bin/a\",\"b\"]");
    const again = try command_identity(alloc, "[\"/bin/a\",\"b\"]");
    const other_argument = try command_identity(alloc, "[\"/bin/a\",\"c\"]");
    const other_order = try command_identity(alloc, "[\"b\",\"/bin/a\"]");
    const joined = try command_identity(alloc, "[\"a b\"]");
    const split = try command_identity(alloc, "[\"a\",\"b\"]");
    try std.testing.expectEqual(first, again);
    try std.testing.expect(!std.mem.eql(u8, &first, &other_argument));
    try std.testing.expect(!std.mem.eql(u8, &first, &other_order));
    try std.testing.expect(!std.mem.eql(u8, &joined, &split));
}

test "configured provider scalar bounds and minimum input budget" {
    try validate_id(text_utils.repeat("a", max_id_bytes));
    try validate_id("Local_2-test");
    try std.testing.expectError(error.LimitExceeded, validate_id(text_utils.repeat("a", max_id_bytes + 1)));
    try validate_model_id(text_utils.repeat("m", max_model_bytes));
    try validate_model_id("vendor/model:tag");
    try validate_model_id("model with internal spaces");
    try std.testing.expectError(error.InvalidModelId, validate_model_id(" leading"));
    try std.testing.expectError(error.InvalidModelId, validate_model_id("trailing "));
    try std.testing.expectError(error.LimitExceeded, validate_model_id(text_utils.repeat("m", max_model_bytes + 1)));
    try std.testing.expectError(error.InvalidModelId, validate_model_id("bad\xff"));
    const prefix = "https://example.com/";
    _ = try validate_url(prefix ++ text_utils.repeat("a", max_url_bytes - prefix.len));
    try std.testing.expectError(error.LimitExceeded, validate_url(prefix ++ text_utils.repeat("a", max_url_bytes - prefix.len + 1)));

    const alloc = std.testing.allocator;
    for ([_]usize{ max_env_bytes, max_env_bytes + 1 }) |length| {
        const env = text_utils.repeat("E", max_env_bytes + 1);
        const json = try alloc.print("{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com\",\"auth\":{{\"type\":\"bearer\",\"env\":\"{s}\"}}}}}}", .{env[0..length]});
        defer alloc.free(json);
        if (length == max_env_bytes) {
            var registry = try Registry.parse_json(alloc, json);
            defer registry.deinit(alloc);
            try std.testing.expectEqual(max_env_bytes, registry.get("local").?.auth.bearer.len);
        } else try std.testing.expectError(error.LimitExceeded, Registry.parse_json(alloc, json));
    }
    const json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"small\":{\"context_window\":2,\"max_output_tokens\":1},\"large\":{\"context_window\":4294967295},\"output-only\":{\"max_output_tokens\":1}}}}";
    var registry = try Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), registry.get("local").?.model("large").?.context_window);
    try std.testing.expect(registry.get("local").?.model("output-only").?.context_window == null);
}

test "configured provider registry model count and raw input bounds" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    const parsed = try std.json.parseFromSlice(std.json.Value, scratch, "{" ++ test_required_fields ++ "}", .{});
    var providers: std.json.Value = .{ .object = .empty };
    for (0..max_providers) |index| {
        try providers.object.put(scratch, try scratch.print("local{d}", .{index}), parsed.value);
    }
    var registry = try Registry.parse(alloc, providers);
    registry.deinit(alloc);
    try providers.object.put(scratch, "overflow", parsed.value);
    try std.testing.expectError(error.LimitExceeded, Registry.parse(alloc, providers));

    var metadata: std.json.Value = .{ .object = .empty };
    for (0..max_models) |index| {
        try metadata.object.put(scratch, try scratch.print("model/{d}", .{index}), .{ .object = .empty });
    }
    var definition = parsed.value;
    try definition.object.put(scratch, "model_metadata", metadata);
    var one: std.json.Value = .{ .object = .empty };
    try one.object.put(scratch, "local", definition);
    registry = try Registry.parse(alloc, one);
    registry.deinit(alloc);
    try metadata.object.put(scratch, "overflow", .{ .object = .empty });
    try definition.object.put(scratch, "model_metadata", metadata);
    try one.object.put(scratch, "local", definition);
    try std.testing.expectError(error.LimitExceeded, Registry.parse(alloc, one));

    const raw = try alloc.alloc(u8, max_json_bytes + 1);
    defer alloc.free(raw);
    @memset(raw, ' ');
    raw[0] = '{';
    raw[1] = '}';
    registry = try Registry.parse_json(alloc, raw[0..max_json_bytes]);
    registry.deinit(alloc);
    try std.testing.expectError(error.LimitExceeded, Registry.parse_json(alloc, raw));
    registry = try Registry.parse_json(alloc, "{}");
    registry.deinit(alloc);
    registry.deinit(alloc);
}

fn test_invalid_allocations(alloc: Allocator) !void {
    const json = "{\"first\":{" ++ test_required_fields ++ "},\"second\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"valid\":{},\"invalid\":{\"max_output_tokens\":0}}}}";
    var registry = Registry.parse_json(alloc, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidModelMetadata => return,
        else => return err,
    };
    defer registry.deinit(alloc);
    return error.TestUnexpectedResult;
}

test "configured provider validation failures release earlier definitions and models" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, test_invalid_allocations, .{});
}

const test_options_json =
    \\{"router":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"bearer","env":"ROUTER_KEY"},
    \\"title_model":"small/title","vision_model":"small/vision","fetch_models":true,
    \\"headers":{"X-Org":{"env":"ROUTER_ORG"},"x-trace":{"env":"_TRACE"}},
    \\"timeouts":{"connect_ms":1,"first_response_ms":600000,"stall_ms":86400000},
    \\"model_defaults":{"context_window":65536,"supports_tool_use":true,"request":{"top_p":0.9},"reasoning_efforts":{"low":{"reasoning_effort":"low"}},"reasoning_effort":"low"},
    \\"model_metadata":{
    \\"thinker":{"max_output_tokens":4096,"output_limit_field":"max_completion_tokens","request":{"temperature":0.2},
    \\"reasoning_efforts":{"high":{"reasoning":{"effort":"high"}},"low":{"reasoning":{"effort":"low"}},"x-high.2":{}},"reasoning_effort":"high"},
    \\"plain":{"reasoning_efforts":{}}}}}
;

test "configured provider reads connection options, request fields, and effort levels in order" {
    var registry = try Registry.parse_json(std.testing.allocator, test_options_json);
    defer registry.deinit(std.testing.allocator);
    const router = registry.get("router").?;
    try std.testing.expectEqualStrings("small/title", router.title_model.?);
    try std.testing.expectEqualStrings("small/vision", router.vision_model.?);
    try std.testing.expect(router.fetch_models);
    try std.testing.expectEqual(@as(usize, 2), router.headers.len);
    try std.testing.expectEqualStrings("X-Org", router.headers[0].name);
    try std.testing.expectEqualStrings("ROUTER_ORG", router.headers[0].env);
    try std.testing.expectEqualStrings("_TRACE", router.headers[1].env);
    try std.testing.expectEqual(Timeouts{ .connect_ms = 1, .first_response_ms = 600_000, .stall_ms = max_timeout_ms }, router.timeouts);

    const thinker = router.model("thinker").?;
    try std.testing.expectEqual(@as(?OutputLimitField, .max_completion_tokens), thinker.output_limit_field);
    try std.testing.expectEqualStrings("temperature", thinker.request.?.fields[0].key);
    const levels = thinker.reasoning_efforts.?;
    try std.testing.expectEqual(@as(usize, 3), levels.len);
    for ([_][]const u8{ "high", "low", "x-high.2" }, levels) |name, level| try std.testing.expectEqualStrings(name, level.name);
    try std.testing.expectEqualStrings("{\"effort\":\"high\"}", thinker.effort("high").?.fields.fields[0].value_json);
    try std.testing.expectEqual(@as(usize, 0), thinker.effort("x-high.2").?.fields.fields.len);
    try std.testing.expect(thinker.effort("medium") == null);
    try std.testing.expect(thinker.effort("HIGH") == null);

    // A declared model keeps its own fields and takes the rest from the defaults.
    const merged = router.metadata_for("thinker").?;
    try std.testing.expectEqual(@as(?u32, 65536), merged.context_window);
    try std.testing.expectEqual(@as(?u32, 4096), merged.max_output_tokens);
    try std.testing.expectEqual(@as(?bool, true), merged.supports_tool_use);
    try std.testing.expect(merged.supports_vision == null);
    try std.testing.expectEqualStrings("temperature", merged.request.?.fields[0].key);
    try std.testing.expectEqual(@as(usize, 3), merged.reasoning_efforts.?.len);
    // A model that names a level of its own keeps it over `model_defaults`'.
    try std.testing.expectEqualStrings("high", merged.reasoning_effort.?);
    // "This model has no levels" is not the same as leaving the levels out.
    try std.testing.expectEqual(@as(usize, 0), router.metadata_for("plain").?.reasoning_efforts.?.len);
    // A model the settings do not declare gets the defaults.
    const served = router.metadata_for("served-by-the-server").?;
    try std.testing.expectEqualStrings("served-by-the-server", served.id);
    try std.testing.expectEqual(@as(?u32, 65536), served.context_window);
    try std.testing.expectEqualStrings("top_p", served.request.?.fields[0].key);
    try std.testing.expectEqualStrings("low", served.reasoning_efforts.?[0].name);
    try std.testing.expectEqualStrings("low", served.reasoning_effort.?);
    try std.testing.expect(served.output_limit_field == null);

    for ([_]struct { protocol: []const u8, path: []const u8 }{
        .{ .protocol = "openai-chat-completions", .path = "/chat/completions" },
        .{ .protocol = "openai-responses", .path = "/responses" },
        .{ .protocol = "anthropic-messages", .path = "/messages" },
    }) |case| {
        const json = try std.testing.allocator.print("{{\"c\":{{\"protocol\":\"{s}\",\"base_url\":\"https://example.com/v1/\",\"auth\":{{\"type\":\"none\"}}}}}}", .{case.protocol});
        defer std.testing.allocator.free(json);
        var one = try Registry.parse_json(std.testing.allocator, json);
        defer one.deinit(std.testing.allocator);
        const definition = one.get("c").?;
        try std.testing.expectEqualStrings(case.protocol, @tagName(definition.protocol));
        const url = try definition.request_url(std.testing.allocator);
        defer std.testing.allocator.free(url);
        try std.testing.expectEqualStrings(case.path, url["https://example.com/v1".len..]);
        const models = try definition.models_url(std.testing.allocator);
        defer std.testing.allocator.free(models);
        try std.testing.expectEqualStrings("https://example.com/v1/models", models);
        try std.testing.expect(!definition.fetch_models);
        try std.testing.expect(definition.metadata_for("anything") == null);
        try std.testing.expect(definition.title_model == null and definition.vision_model == null);
        try std.testing.expectEqual(Timeouts{}, definition.timeouts);
    }
}

test "reviewer_effort names a level the reviewer model can carry" {
    const alloc = std.testing.allocator;
    // With a `reviewer_model`, the level has to be one that model declares,
    // directly or through `model_defaults`, since those are the fields fx sends.
    var pinned = try Registry.parse_json(alloc, "{\"local\":{\"protocol\":\"openai-responses\",\"base_url\":\"http://localhost:8080/v1\",\"auth\":{\"type\":\"none\"},\"reviewer_model\":\"cheap\",\"reviewer_effort\":\"none\",\"model_metadata\":{\"cheap\":{\"reasoning_efforts\":{\"none\":{\"reasoning\":{\"effort\":\"none\"}},\"high\":{\"reasoning\":{\"effort\":\"high\"}}}},\"session\":{\"reasoning_efforts\":{\"high\":{\"reasoning\":{\"effort\":\"high\"}}}}}}}");
    defer pinned.deinit(alloc);
    const local = pinned.get("local").?;
    try std.testing.expectEqualStrings("none", local.reviewer_effort.?);
    // The reviewer's level stays off the session model, which keeps its own.
    try std.testing.expect(local.model("session").?.reasoning_effort == null);

    // A level inherited from `model_defaults` is carried too.
    var inherited = try Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-responses","base_url":"http://localhost:8080/v1","auth":{"type":"none"},
        \\"reviewer_model":"cheap","reviewer_effort":"low",
        \\"model_defaults":{"reasoning_efforts":{"low":{"reasoning_effort":"low"}}}}}
    );
    defer inherited.deinit(alloc);
    try std.testing.expectEqualStrings("low", inherited.get("local").?.reviewer_effort.?);

    // Without a `reviewer_model` the review model is the session's, which this
    // connection cannot know, so the level is kept and used only on models that
    // declare it.
    var shared = try Registry.parse_json(alloc, "{\"local\":{" ++ test_required_fields ++ ",\"reviewer_effort\":\"none\"}}");
    defer shared.deinit(alloc);
    try std.testing.expectEqualStrings("none", shared.get("local").?.reviewer_effort.?);
}

test "configured provider connection options do not change a connection's identity, and its protocol does" {
    const alloc = std.testing.allocator;
    var plain = try Registry.parse_json(alloc, "{\"router\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"bearer\",\"env\":\"ROUTER_KEY\"}}}");
    defer plain.deinit(alloc);
    var options = try Registry.parse_json(alloc, test_options_json);
    defer options.deinit(alloc);
    const identity = plain.get("router").?.binding_identity();
    // A session saved before the options existed still resumes.
    try std.testing.expectEqual(identity, options.get("router").?.binding_identity());
    var other = plain.get("router").?.*;
    other.protocol = .@"openai-responses";
    try std.testing.expect(!std.mem.eql(u8, &identity, &other.binding_identity()));
}

test "configured provider refuses fx's own fields and headers, and malformed options, at their path" {
    const cases = [_]struct { json: []const u8, err: ParseError, path: []const u8 }{
        .{ .json = "\"model_metadata\":{\"m\":{\"request\":{\"messages\":[]}}}", .err = error.ReservedRequestField, .path = "local.model_metadata.m.request.messages" },
        .{ .json = "\"model_metadata\":{\"m\":{\"request\":{\"max_tokens\":1}}}", .err = error.ReservedRequestField, .path = "local.model_metadata.m.request.max_tokens" },
        .{ .json = "\"model_metadata\":{\"m\":{\"request\":{\"max_completion_tokens\":1}}}", .err = error.ReservedRequestField, .path = "local.model_metadata.m.request.max_completion_tokens" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"high\":{\"model\":\"other\"}}}}", .err = error.ReservedRequestField, .path = "local.model_metadata.m.reasoning_efforts.high.model" },
        .{ .json = "\"model_defaults\":{\"request\":{\"stream\":false}}", .err = error.ReservedRequestField, .path = "local.model_defaults.request.stream" },
        .{ .json = "\"model_metadata\":{\"m\":{\"request\":[]}}", .err = error.InvalidRequestFields, .path = "local.model_metadata.m.request" },
        .{ .json = "\"model_metadata\":{\"m\":{\"request\":null}}", .err = error.InvalidRequestFields, .path = "local.model_metadata.m.request" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"high\":\"high\"}}}", .err = error.InvalidRequestFields, .path = "local.model_metadata.m.reasoning_efforts.high" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":[\"low\",\"high\"]}}", .err = error.InvalidObject, .path = "local.model_metadata.m.reasoning_efforts" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"\":{}}}}", .err = error.InvalidEffortLevel, .path = "local.model_metadata.m.reasoning_efforts.\"\"" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"very high\":{}}}}", .err = error.InvalidEffortLevel, .path = "local.model_metadata.m.reasoning_efforts.\"very high\"" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"auto\":{}}}}", .err = error.InvalidEffortLevel, .path = "local.model_metadata.m.reasoning_efforts.auto" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"Default\":{}}}}", .err = error.InvalidEffortLevel, .path = "local.model_metadata.m.reasoning_efforts.Default" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"" ++ text_utils.repeat("e", max_effort_name_bytes + 1) ++ "\":{}}}}", .err = error.LimitExceeded, .path = "local.model_metadata.m.reasoning_efforts." ++ text_utils.repeat("e", FailurePath.max_key_bytes) ++ FailurePath.cut_mark },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_effort\":null}}", .err = error.InvalidModelMetadata, .path = "local.model_metadata.m.reasoning_effort" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_effort\":0}}", .err = error.InvalidModelMetadata, .path = "local.model_metadata.m.reasoning_effort" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"low\":{}},\"reasoning_effort\":\"auto\"}}", .err = error.InvalidEffortLevel, .path = "local.model_metadata.m.reasoning_effort" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_effort\":\"none\"}}", .err = error.UnknownEffortLevel, .path = "local.model_metadata.m.reasoning_effort" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"low\":{}},\"reasoning_effort\":\"max\"}}", .err = error.UnknownEffortLevel, .path = "local.model_metadata.m.reasoning_effort" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"low\":{}},\"reasoning_effort\":\"Low\"}}", .err = error.UnknownEffortLevel, .path = "local.model_metadata.m.reasoning_effort" },
        .{ .json = "\"model_metadata\":{\"m\":{\"reasoning_efforts\":{},\"reasoning_effort\":\"low\"}}", .err = error.UnknownEffortLevel, .path = "local.model_metadata.m.reasoning_effort" },
        .{ .json = "\"model_defaults\":{\"reasoning_effort\":\"ultra\"}", .err = error.UnknownEffortLevel, .path = "local.model_defaults.reasoning_effort" },
        .{ .json = "\"model_metadata\":{\"m\":{\"output_limit_field\":\"max_output_tokens\"}}", .err = error.InvalidModelMetadata, .path = "local.model_metadata.m.output_limit_field" },
        .{ .json = "\"model_metadata\":{\"m\":{\"output_limit_field\":true}}", .err = error.InvalidModelMetadata, .path = "local.model_metadata.m.output_limit_field" },
        .{ .json = "\"model_metadata\":{\"gpt-4.1\":{\"context_window\":\"big\"}}", .err = error.InvalidModelMetadata, .path = "local.model_metadata.\"gpt-4.1\".context_window" },
        .{ .json = "\"model_defaults\":[]", .err = error.InvalidObject, .path = "local.model_defaults" },
        .{ .json = "\"model_defaults\":{\"context_window\":2,\"max_output_tokens\":2}", .err = error.InvalidModelMetadata, .path = "local.model_defaults.max_output_tokens" },
        .{ .json = "\"model_defaults\":{\"id\":\"m\"}", .err = error.UnknownField, .path = "local.model_defaults.id" },
        .{ .json = "\"headers\":{\"Authorization\":{\"env\":\"KEY\"}}", .err = error.ReservedHeader, .path = "local.headers.Authorization" },
        .{ .json = "\"headers\":{\"content-TYPE\":{\"env\":\"KEY\"}}", .err = error.ReservedHeader, .path = "local.headers.content-TYPE" },
        .{ .json = "\"headers\":{\"Host\":{\"env\":\"KEY\"}}", .err = error.ReservedHeader, .path = "local.headers.Host" },
        .{ .json = "\"headers\":{\"X-Org\":{\"env\":\"A\"},\"x-org\":{\"env\":\"B\"}}", .err = error.DuplicateField, .path = "local.headers.x-org" },
        .{ .json = "\"headers\":{\"X Org\":{\"env\":\"KEY\"}}", .err = error.InvalidHeaderName, .path = "local.headers.\"X Org\"" },
        .{ .json = "\"headers\":{\"X-Org:\":{\"env\":\"KEY\"}}", .err = error.InvalidHeaderName, .path = "local.headers.\"X-Org:\"" },
        .{ .json = "\"headers\":{\"\":{\"env\":\"KEY\"}}", .err = error.InvalidHeaderName, .path = "local.headers.\"\"" },
        .{ .json = "\"headers\":{\"X-Org\":\"literal-value\"}", .err = error.InvalidHeader, .path = "local.headers.X-Org" },
        .{ .json = "\"headers\":[]", .err = error.InvalidObject, .path = "local.headers" },
        .{ .json = "\"headers\":{\"X-Org\":{}}", .err = error.MissingField, .path = "local.headers.X-Org.env" },
        .{ .json = "\"headers\":{\"X-Org\":{\"env\":\"KEY\",\"value\":\"literal\"}}", .err = error.UnknownField, .path = "local.headers.X-Org.value" },
        .{ .json = "\"headers\":{\"X-Org\":{\"env\":\"1KEY\"}}", .err = error.InvalidEnvironmentName, .path = "local.headers.X-Org.env" },
        .{ .json = "\"headers\":{\"" ++ text_utils.repeat("h", max_header_name_bytes + 1) ++ "\":{\"env\":\"KEY\"}}", .err = error.LimitExceeded, .path = "local.headers." ++ text_utils.repeat("h", FailurePath.max_key_bytes) ++ FailurePath.cut_mark },
        .{ .json = "\"timeouts\":{\"connect_ms\":0}", .err = error.InvalidTimeout, .path = "local.timeouts.connect_ms" },
        .{ .json = "\"timeouts\":{\"first_response_ms\":-1}", .err = error.InvalidTimeout, .path = "local.timeouts.first_response_ms" },
        .{ .json = "\"timeouts\":{\"stall_ms\":86400001}", .err = error.InvalidTimeout, .path = "local.timeouts.stall_ms" },
        .{ .json = "\"timeouts\":{\"stall_ms\":1.5}", .err = error.InvalidTimeout, .path = "local.timeouts.stall_ms" },
        .{ .json = "\"timeouts\":{\"stall_ms\":\"30s\"}", .err = error.InvalidTimeout, .path = "local.timeouts.stall_ms" },
        .{ .json = "\"timeouts\":{\"stall_ms\":null}", .err = error.InvalidTimeout, .path = "local.timeouts.stall_ms" },
        .{ .json = "\"timeouts\":300", .err = error.InvalidObject, .path = "local.timeouts" },
        .{ .json = "\"timeouts\":{\"total_ms\":1}", .err = error.UnknownField, .path = "local.timeouts.total_ms" },
        .{ .json = "\"fetch_models\":\"yes\"", .err = error.InvalidConnectionOption, .path = "local.fetch_models" },
        .{ .json = "\"fetch_models\":null", .err = error.InvalidConnectionOption, .path = "local.fetch_models" },
        .{ .json = "\"title_model\":\"\"", .err = error.InvalidModelId, .path = "local.title_model" },
        .{ .json = "\"vision_model\":7", .err = error.InvalidModelId, .path = "local.vision_model" },
        .{ .json = "\"tool_choice_mode\":\"always\"", .err = error.InvalidToolChoiceMode, .path = "local.tool_choice_mode" },
        .{ .json = "\"reviewer_effort\":0", .err = error.InvalidModelMetadata, .path = "local.reviewer_effort" },
        .{ .json = "\"reviewer_effort\":null", .err = error.InvalidModelMetadata, .path = "local.reviewer_effort" },
        .{ .json = "\"reviewer_effort\":\"auto\"", .err = error.InvalidEffortLevel, .path = "local.reviewer_effort" },
        .{ .json = "\"reviewer_effort\":\"very high\"", .err = error.InvalidEffortLevel, .path = "local.reviewer_effort" },
        .{ .json = "\"reviewer_model\":\"cheap\",\"reviewer_effort\":\"max\",\"model_metadata\":{\"cheap\":{\"reasoning_efforts\":{\"low\":{}}}}", .err = error.UnknownEffortLevel, .path = "local.reviewer_effort" },
        .{ .json = "\"reviewer_model\":\"cheap\",\"reviewer_effort\":\"Low\",\"model_metadata\":{\"cheap\":{\"reasoning_efforts\":{\"low\":{}}}}", .err = error.UnknownEffortLevel, .path = "local.reviewer_effort" },
        .{ .json = "\"reviewer_model\":\"cheap\",\"reviewer_effort\":\"low\",\"model_metadata\":{\"cheap\":{\"reasoning_efforts\":{}}}", .err = error.UnknownEffortLevel, .path = "local.reviewer_effort" },
        .{ .json = "\"reviewer_model\":\"cheap\",\"reviewer_effort\":\"low\"", .err = error.UnknownEffortLevel, .path = "local.reviewer_effort" },
        .{ .json = "\"bogus\":1", .err = error.UnknownField, .path = "local.bogus" },
    };
    for (cases) |case| {
        const json = "{\"local\":{" ++ test_required_fields ++ ",";
        const whole = try std.mem.concat(std.testing.allocator, u8, &.{ json, case.json, "}}" });
        defer std.testing.allocator.free(whole);
        std.testing.expectError(case.err, Registry.parse_json(std.testing.allocator, whole)) catch |err| {
            std.debug.print("case: {s}\n", .{case.json});
            return err;
        };
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, whole, .{});
        defer parsed.deinit();
        var at: FailurePath = .{};
        try std.testing.expectError(case.err, Registry.parse_located(std.testing.allocator, parsed.value, &at));
        std.testing.expectEqualStrings(case.path, at.text()) catch |err| {
            std.debug.print("case: {s}\n", .{case.json});
            return err;
        };
    }

    // Each protocol keeps its own fields, and only Chat Completions has two
    // names for the output limit.
    const per_protocol = [_]struct { protocol: []const u8, fragment: []const u8, err: ?ParseError }{
        .{ .protocol = "openai-chat-completions", .fragment = "\"request\":{\"input\":1,\"system\":2,\"max_output_tokens\":3,\"reasoning\":{},\"thinking\":{}}", .err = null },
        .{ .protocol = "openai-responses", .fragment = "\"request\":{\"input\":1}", .err = error.ReservedRequestField },
        .{ .protocol = "openai-responses", .fragment = "\"request\":{\"max_output_tokens\":1}", .err = error.ReservedRequestField },
        .{ .protocol = "openai-responses", .fragment = "\"request\":{\"messages\":1,\"max_tokens\":2,\"reasoning\":{\"effort\":\"low\"}}", .err = null },
        .{ .protocol = "openai-responses", .fragment = "\"output_limit_field\":\"max_tokens\"", .err = error.InvalidModelMetadata },
        .{ .protocol = "anthropic-messages", .fragment = "\"request\":{\"system\":\"x\"}", .err = error.ReservedRequestField },
        .{ .protocol = "anthropic-messages", .fragment = "\"request\":{\"max_tokens\":1}", .err = error.ReservedRequestField },
        .{ .protocol = "anthropic-messages", .fragment = "\"request\":{\"input\":1,\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":1024}}", .err = null },
        .{ .protocol = "anthropic-messages", .fragment = "\"output_limit_field\":\"max_tokens\"", .err = error.InvalidModelMetadata },
    };
    for (per_protocol) |case| {
        const json = try std.testing.allocator.print("{{\"c\":{{\"protocol\":\"{s}\",\"base_url\":\"https://example.com\",\"auth\":{{\"type\":\"none\"}},\"model_metadata\":{{\"m\":{{{s}}}}}}}}}", .{ case.protocol, case.fragment });
        defer std.testing.allocator.free(json);
        if (case.err) |err| {
            try std.testing.expectError(err, Registry.parse_json(std.testing.allocator, json));
        } else {
            var registry = try Registry.parse_json(std.testing.allocator, json);
            registry.deinit(std.testing.allocator);
        }
    }
}

test "configured provider refuses a Responses fragment that names instructions" {
    const json = "{\"c\":{\"protocol\":\"openai-responses\",\"base_url\":\"https://example.com\",\"auth\":{\"type\":\"none\"},\"model_metadata\":{\"m\":{\"request\":{\"instructions\":\"second copy\"}}}}}";
    try std.testing.expectError(error.ReservedRequestField, Registry.parse_json(std.testing.allocator, json));
}

test "configured provider takes sixteen effort levels and sixteen headers, and one more of neither" {
    const alloc = std.testing.allocator;
    for ([_]usize{ max_effort_levels, max_effort_levels + 1 }) |count| {
        var levels: std.ArrayList(u8) = .empty;
        defer levels.deinit(alloc);
        var headers: std.ArrayList(u8) = .empty;
        defer headers.deinit(alloc);
        for (0..count) |index| {
            try levels.print(alloc, "{s}\"level{d}\":{{\"reasoning_effort\":\"level{d}\"}}", .{ if (index == 0) "" else ",", index, index });
            try headers.print(alloc, "{s}\"X-H{d}\":{{\"env\":\"H{d}\"}}", .{ if (index == 0) "" else ",", index, index });
        }
        for ([_][]const u8{
            try alloc.print("\"model_metadata\":{{\"m\":{{\"reasoning_efforts\":{{{s}}}}}}}", .{levels.items}),
            try alloc.print("\"headers\":{{{s}}}", .{headers.items}),
        }) |option| {
            defer alloc.free(option);
            const json = try std.mem.concat(alloc, u8, &.{ "{\"local\":{" ++ test_required_fields ++ ",", option, "}}" });
            defer alloc.free(json);
            if (count == max_effort_levels) {
                var registry = try Registry.parse_json(alloc, json);
                defer registry.deinit(alloc);
                const local = registry.get("local").?;
                const listed = if (local.model("m")) |m| m.reasoning_efforts.?.len else local.headers.len;
                try std.testing.expectEqual(count, listed);
            } else try std.testing.expectError(error.LimitExceeded, Registry.parse_json(alloc, json));
        }
    }
}

fn test_option_allocations(alloc: Allocator) !void {
    var registry = try Registry.parse_json(alloc, test_options_json);
    defer registry.deinit(alloc);
    const url = try registry.get("router").?.request_url(alloc);
    defer alloc.free(url);
    const invalid = "{\"first\":{" ++ test_required_fields ++ ",\"headers\":{\"X-A\":{\"env\":\"A\"}},\"model_metadata\":{\"m\":{\"request\":{\"a\":[1,{\"b\":2}]},\"reasoning_efforts\":{\"low\":{\"c\":1},\"high\":{\"model\":2}}}}}}";
    if (Registry.parse_json(alloc, invalid)) |parsed| {
        var unexpected = parsed;
        unexpected.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.ReservedRequestField => {},
        else => return err,
    }
}

test "configured provider options release everything on any allocation failure" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, test_option_allocations, .{});
}

test "configured provider settings parse or are refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzDefinition, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:11434/v1\",\"auth\":{\"type\":\"none\"}}}",
            test_options_json,
            "{\"a\":{\"protocol\":\"anthropic-messages\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"none\"},\"headers\":{\"x-api-key\":{\"env\":\"KEY\"}},\"model_metadata\":{\"m\":{\"reasoning_efforts\":{\"high\":{\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":2048}}}}}}}",
            "{\"r\":{\"protocol\":\"openai-responses\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"none\"},\"model_metadata\":{\"m\":{\"request\":{\"input\":1}}}}}",
            "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"},\"timeouts\":{\"stall_ms\":0}}}",
            "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:11434/v1\",\"auth\":{\"type\":\"command\",\"command\":[\"/usr/bin/printf\",\"{\\\"token\\\":\\\"t\\\"}\"]}}}",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").configured_provider_definition.*),
    });
}

test "every saved input of the configured_provider_definition fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").configured_provider_definition, configured_provider_definition_buffer_bytes);
}

/// The most bytes of an input that `fuzzDefinition` reads. A saved input past it
/// reads as empty.
const configured_provider_definition_buffer_bytes = 4096;

/// Whatever bytes the settings hold, the parser refuses them or returns a
/// registry that keeps its own limits: no fragment names a field fx writes
/// for the connection's protocol, and no model offers more levels than fx can.
fn fuzzDefinition(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [configured_provider_definition_buffer_bytes]u8 = undefined;
    const json = buffer[0..@intCast(smith.slice(&buffer))];
    try expectPathMatchesVerdict(alloc, json);
    var registry = Registry.parse_json(alloc, json) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer registry.deinit(alloc);
    for (registry.definitions) |definition| {
        const owned = definition.protocol.owned_request_fields();
        if (definition.model_defaults) |defaults| try expectWithinLimits(defaults, owned);
        for (definition.model_metadata) |metadata| {
            try expectWithinLimits(metadata, owned);
            try std.testing.expect(definition.metadata_for(metadata.id) != null);
        }
        try std.testing.expect(definition.headers.len <= max_headers);
        _ = definition.binding_identity();
    }
}

/// The path recorder agrees with `parse_json`: a parse that succeeds leaves
/// the path empty, and a refusal of settings that name a connection leaves a
/// path that is one printable line (`config_runtime.configuredProviderMessage`).
fn expectPathMatchesVerdict(alloc: Allocator, json: []const u8) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{
        .duplicate_field_behavior = .@"error",
        .max_value_len = max_url_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer parsed.deinit();
    var at: FailurePath = .{};
    const verdict = Registry.parse_json(alloc, json);
    if (verdict) |registry| {
        var plain = registry;
        plain.deinit(alloc);
    } else |err| if (err == error.OutOfMemory) return err;
    if (Registry.parse_located(alloc, parsed.value, &at)) |registry| {
        var located = registry;
        located.deinit(alloc);
        if (verdict) |_| {} else |_| return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 0), at.text().len);
    } else |err| {
        if (err == error.OutOfMemory) return err;
        try std.testing.expectError(err, verdict);
        const path = at.text();
        try std.testing.expect(std.unicode.utf8ValidateSlice(path));
        for (path) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
        const count = if (parsed.value == .object) parsed.value.object.count() else 0;
        if (count > 0 and count <= max_providers) try std.testing.expect(path.len > 0);
    }
}

test "failure path quotes, cuts on a character boundary, and forgets a key it left" {
    var at: FailurePath = .{};
    at.push("local");
    at.push("model_metadata");
    at.push("vendor/model\x01");
    try std.testing.expectEqualStrings("local.model_metadata.\"vendor/model?\"", at.text());
    at.pop();
    at.push("m");
    try std.testing.expectEqualStrings("local.model_metadata.m", at.text());
    at.pop();
    at.pop();
    // A key of 47 ASCII bytes and a three-byte character is not a plain word,
    // and is cut before the character rather than inside it.
    at.push(text_utils.repeat("a", FailurePath.max_key_bytes - 1) ++ "\u{2026}");
    try std.testing.expectEqualStrings("local.\"" ++ text_utils.repeat("a", FailurePath.max_key_bytes - 1) ++ FailurePath.cut_mark ++ "\"", at.text());
    at.pop();
    at.pop();
    try std.testing.expectEqual(@as(usize, 0), at.text().len);
    // Deeper than any settings path: the extra keys are kept out, not overrun.
    for (0..FailurePath.max_depth + 3) |_| at.push(text_utils.repeat("k", 200));
    try std.testing.expect(at.text().len <= FailurePath.max_bytes);
    for (0..FailurePath.max_depth + 3) |_| at.pop();
    try std.testing.expectEqual(@as(usize, 0), at.text().len);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"local\":{" ++ test_required_fields ++ "}}", .{});
    defer parsed.deinit();
    var registry = try Registry.parse_located(std.testing.allocator, parsed.value, &at);
    defer registry.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), at.text().len);
}

test "failure advice covers every refusal the settings parser makes" {
    inline for (@typeInfo(ParseError).error_set.error_names.?) |name| {
        const err = @field(ParseError, name);
        if (err != error.OutOfMemory and err != error.InvalidJson) try std.testing.expect(failure_advice(err) != null);
    }
}

fn expectWithinLimits(metadata: ModelMetadata, owned: []const []const u8) !void {
    for (owned) |name| {
        if (metadata.request) |fields| try std.testing.expect(!fields.has(name));
        for (metadata.reasoning_efforts orelse &.{}) |level| try std.testing.expect(!level.fields.has(name));
    }
    if (metadata.reasoning_efforts) |levels| try std.testing.expect(levels.len <= max_effort_levels);
}

test "a model's request fields and effort levels reach the body as valid JSON on fuzzed settings" {
    try std.testing.fuzz({}, fuzzFragments, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"temperature\":0.2,\"top_p\":0.9}\x00{\"reasoning_effort\":\"high\",\"temperature\":0.7}",
            "{\"temperature\":0.2}\x00{\"reasoning\":{\"effort\":\"high\"},\"temperature\":0.7}",
            "{\"metadata\":{\"user_id\":\"u\"}}\x00{\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":2048}}",
            "{\"options\":{\"num_ctx\":[1,2,{\"a\":null}]},\"stop\":[\"\\n\"]}",
            "{\"model\":\"x\"}\x00{}",
            "[]\x00{\"a\":1}",
        }) ++ @import("fuzz_corpus").configured_request_fragments.*),
    });
}

test "every saved input of the configured_request_fragments fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").configured_request_fragments, configured_request_fragments_buffer_bytes);
}

/// The most bytes of an input that `fuzzFragments` reads. A saved input past it
/// reads as empty.
const configured_request_fragments_buffer_bytes = 2048;

/// Two fragments from arbitrary bytes, the model's and a level's, split at
/// the first NUL, written after fx's own fields: the body stays one valid
/// JSON object, every field fx writes keeps fx's value, and a field both set
/// carries the level's value
/// (`tests/tla/configured_provider/ConfiguredRequest.tla` OwnedKeysKeepFxValue,
/// LevelBeatsRequest). The input's length picks the protocol whose fields fx owns.
fn fuzzFragments(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [configured_request_fragments_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    const protocols = std.enums.values(Protocol);
    const owned = protocols[bytes.len % protocols.len].owned_request_fields();
    const split = std.mem.findScalar(u8, bytes, 0);
    const request = fuzzFragment(arena, if (split) |at| bytes[0..at] else bytes, owned) orelse return;
    const level = fuzzFragment(arena, if (split) |at| bytes[at + 1 ..] else "{}", owned) orelse return;

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("{\"model\":\"fx-model\",\"stream\":true");
    try request_fragment.write(&out.writer, request, level);
    try out.writer.writeByte('}');
    var parsed = try std.json.parseFromSlice(std.json.Value, arena, out.written(), .{ .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();
    const body = parsed.value.object;
    try std.testing.expectEqualStrings("fx-model", body.get("model").?.string);
    try std.testing.expect(body.get("stream").?.bool);
    for (level.fields) |field| {
        var expected = try std.json.parseFromSlice(std.json.Value, arena, field.value_json, .{});
        defer expected.deinit();
        var sent: std.Io.Writer.Allocating = .init(arena);
        try text_utils.writeJsonCompact(body.get(field.key).?, &sent.writer);
        var wanted: std.Io.Writer.Allocating = .init(arena);
        try text_utils.writeJsonCompact(expected.value, &wanted.writer);
        try std.testing.expectEqualStrings(wanted.written(), sent.written());
    }
}

/// A fragment parsed from `bytes`, or null when the settings would refuse it.
fn fuzzFragment(arena: Allocator, bytes: []const u8, owned: []const []const u8) ?request_fragment.Fragment {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .duplicate_field_behavior = .@"error", .max_value_len = max_url_bytes }) catch return null;
    return request_fragment.parse(arena, value, owned) catch null;
}

test "configured provider mod parsing resolves relative commands, rejects .., and keeps identity stable across unchanged updates" {
    const alloc = std.testing.allocator;
    const mod_dir = "/tmp/fx-home/mods/glm";

    const json =
        \\{
        \\  "rel":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"command","command":["bin/glm-auth","token"]}},
        \\  "dot":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"command","command":["./bin/glm-auth"]}},
        \\  "bare":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"command","command":["glm-auth","token"]}},
        \\  "abs":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"command","command":["/usr/local/bin/glm-auth"]}}
        \\}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{ .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();

    // Settings reject relative program paths with '/'.
    try std.testing.expectError(error.InvalidAuth, Registry.parse(alloc, parsed.value));

    var at: FailurePath = .{};
    var reg = try Registry.parse_located_for_mod(alloc, parsed.value, &at, .{ .name = "glm", .dir = mod_dir });
    defer reg.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), at.text().len);

    const rel = reg.get("rel").?;
    try std.testing.expectEqualStrings("/tmp/fx-home/mods/glm/bin/glm-auth", rel.auth.command[0]);
    try std.testing.expectEqualStrings("token", rel.auth.command[1]);
    try std.testing.expectEqualStrings(mod_dir, rel.working_dir.?);
    try std.testing.expectEqualStrings("glm", rel.mod_name.?);

    const dot = reg.get("dot").?;
    try std.testing.expectEqualStrings("/tmp/fx-home/mods/glm/bin/glm-auth", dot.auth.command[0]);

    const bare = reg.get("bare").?;
    try std.testing.expectEqualStrings("glm-auth", bare.auth.command[0]);
    try std.testing.expectEqualStrings(mod_dir, bare.working_dir.?);

    const abs = reg.get("abs").?;
    try std.testing.expectEqualStrings("/usr/local/bin/glm-auth", abs.auth.command[0]);
    try std.testing.expectEqualStrings(mod_dir, abs.working_dir.?);

    // Relative paths with `..` are refused with mod_failure_advice naming the mod containment rule.
    for ([_][]const u8{ "../outside", "bin/../../outside", "bin/..", "./../outside", "..", "." }) |bad_prog| {
        const bad_json = try alloc.print(
            "{{\"rel\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{{\"type\":\"command\",\"command\":[\"{s}\"]}}}}}}",
            .{bad_prog},
        );
        defer alloc.free(bad_json);
        var bad_parsed = try std.json.parseFromSlice(std.json.Value, alloc, bad_json, .{ .duplicate_field_behavior = .@"error" });
        defer bad_parsed.deinit();
        var bad_at: FailurePath = .{};
        try std.testing.expectError(error.InvalidAuth, Registry.parse_located_for_mod(alloc, bad_parsed.value, &bad_at, .{ .name = "glm", .dir = mod_dir }));
        try std.testing.expect(std.mem.find(u8, mod_failure_advice(error.InvalidAuth).?, "must stay inside the mod") != null);
    }

    // Re-parsing for the same mod link yields the same binding_identity; changing provider or working_dir changes it.
    var reg2 = try Registry.parse_located_for_mod(alloc, parsed.value, null, .{ .name = "glm", .dir = mod_dir });
    defer reg2.deinit(alloc);
    try std.testing.expectEqual(rel.binding_identity(), reg2.get("rel").?.binding_identity());

    var moved = rel.*;
    moved.working_dir = "/tmp/fx-home/mods/other";
    try std.testing.expect(!std.mem.eql(u8, &rel.binding_identity(), &moved.binding_identity()));

    var changed = rel.*;
    changed.base_url = "https://other.example.com/v1";
    try std.testing.expect(!std.mem.eql(u8, &rel.binding_identity(), &changed.binding_identity()));
}

test "the reserved-name advice names fx's providers in catalog order, for settings and for mods" {
    const provider_catalog = @import("../auth/provider_catalog.zig");
    const settings_advice = failure_advice(error.ReservedProviderId).?;
    const mod_advice = mod_failure_advice(error.ReservedProviderId).?;
    for ([_][]const u8{ settings_advice, mod_advice }) |advice| {
        var at: usize = 0;
        for (provider_catalog.provider_names) |name| {
            at = (std.mem.findPos(u8, advice, at, name) orelse return error.TestUnexpectedResult) + name.len;
        }
    }
}
