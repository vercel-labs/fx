//! What each provider billed one session. Every billed model request the
//! session makes is counted once, under its provider and billing mode, with
//! its token counts and the price evidence fx has for it. The record lives
//! in the session's `set usage` value, beside its D92 totals, so a stop or a
//! kill at any point keeps every request saved before it (D121).
//!
//! A request the provider names (its generation or response id) stays open
//! for a while: the same id again is the same request, and its newest
//! evidence replaces the older one, so a duplicate confirmation adds
//! nothing and a confirmed price replaces a pending one. A request with no
//! id, and the oldest open one once `max_open` are open, is settled into
//! its row's totals for good. A replay of the saved log never records a
//! request, so it adds nothing either.
//!
//! Pure: no I/O, no clock, and a `Ledger` allocates nothing; the caller
//! owns it and decides when to save it.

const std = @import("std");
const types = @import("../shared/types.zig");
const json_decode = @import("../shared/json_decode.zig");
const configured_provider = @import("../config/configured_provider.zig");
const model_provider = @import("../config/model_provider.zig");
const decimal = @import("decimal.zig");

pub const Decimal = decimal.Decimal;
pub const parseDecimal = decimal.parse;

/// The most provider and billing pairs a session keeps apart: each
/// built-in provider in every billing mode, unknown included, and each
/// custom connection, whose billing fx cannot tell. Usage of a pair past
/// the limit stays in the D92 totals only, unattributed.
pub const max_rows = built_in_providers * (billing_modes + 1) + configured_provider.max_providers;
const built_in_providers = @typeInfo(model_provider.ProviderId).@"union".field_names.len - 1;
const billing_modes = @typeInfo(Billing).@"enum".field_names.len;
/// The most requests kept open for their evidence to be replaced.
pub const max_open = 16;
pub const max_provider_bytes = configured_provider.max_id_bytes;
pub const max_request_id_bytes = types.model_call_text_max_bytes;
/// The version of the saved record. A record of another version is a newer
/// fx's: this fx keeps its bytes as they are and records nothing into it.
pub const saved_version = 1;

/// How the account behind a request pays for it.
pub const Billing = enum {
    /// Each request is charged, as through AI Gateway or an API key.
    metered,
    /// A plan's allowance covers it, so no API price applies.
    subscription,
};

/// The billing mode a request's credential implies, or null when fx cannot
/// tell, as for a custom connection or a host's own credential.
pub fn billingOf(source: ?types.CredentialSource) ?Billing {
    const known = source orelse return null;
    return switch (known) {
        .chatgpt_subscription, .grok_subscription, .google_subscription => .subscription,
        .vercel_oidc_token, .ai_gateway_api_key, .fx_login, .stored_key, .gemini_api_key => .metered,
        .host_managed, .configured => null,
    };
}

/// The unit of an amount. Amounts of different units never add.
pub const Unit = enum { usd, credits };

pub const Amount = struct {
    unit: Unit,
    value: Decimal,
};

/// What fx knows about one request's price.
pub const Price = union(enum) {
    /// The provider reported the charge.
    reported: Amount,
    /// fx estimated it from known rates and counts.
    estimated: Amount,
    /// Only part of the charge is known.
    partial: Amount,
    /// A confirmation is expected and has not come yet.
    pending,
    /// No price is known or expected.
    unavailable,
};

/// Who billed one reply, as far as fx knows.
pub const Source = struct {
    /// The provider's label, such as `gateway` or a custom connection's name.
    provider: []const u8,
    billing: ?Billing = null,
    /// The provider's id for the request; null when it named none.
    request_id: ?[]const u8 = null,
    price: Price = .unavailable,
};

/// One reply's usage as the runtime reports it.
pub const Reply = struct {
    usage: types.Usage,
    /// Null for usage fx does not tie to a request yet; it counts only in
    /// the D92 totals.
    source: ?Source = null,
};

/// The sum of some requests. Counts no request reported stay null.
pub const Tally = struct {
    requests: u32 = 0,
    usage: types.Usage = .{},
    usd: ?Decimal = null,
    credits: ?Decimal = null,
    reported: u32 = 0,
    estimated: u32 = 0,
    partial: u32 = 0,
    pending: u32 = 0,
    unavailable: u32 = 0,

    fn ofRequest(usage: types.Usage, price: Price) Tally {
        var tally: Tally = .{ .requests = 1, .usage = usage };
        switch (price) {
            .reported => |amount| {
                tally.reported = 1;
                tally.addAmount(amount);
            },
            .estimated => |amount| {
                tally.estimated = 1;
                tally.addAmount(amount);
            },
            .partial => |amount| {
                tally.partial = 1;
                tally.addAmount(amount);
            },
            .pending => tally.pending = 1,
            .unavailable => tally.unavailable = 1,
        }
        return tally;
    }

    fn addAmount(self: *Tally, amount: Amount) void {
        const total = switch (amount.unit) {
            .usd => &self.usd,
            .credits => &self.credits,
        };
        total.* = (total.* orelse Decimal{}).plus(amount.value);
    }

    /// Adds `other`, saturating each count.
    pub fn add(self: *Tally, other: Tally) void {
        self.usage.add(other.usage);
        if (other.usd) |value| self.addAmount(.{ .unit = .usd, .value = value });
        if (other.credits) |value| self.addAmount(.{ .unit = .credits, .value = value });
        inline for (.{ "requests", "reported", "estimated", "partial", "pending", "unavailable" }) |name| {
            @field(self, name) +|= @field(other, name);
        }
    }

    /// How much of the requests' price is known.
    pub fn costStatus(self: Tally) CostStatus {
        if (self.usd == null and self.credits == null) return if (self.pending > 0) .pending else .unavailable;
        if (self.pending > 0 or self.unavailable > 0 or self.partial > 0) return .partial;
        if (self.estimated > 0) return .estimated;
        return .reported;
    }
};

pub const CostStatus = enum {
    /// Every price was reported.
    reported,
    /// Every price is known, and some were estimated.
    estimated,
    /// Some prices are known; the amount is a subtotal.
    partial,
    /// No price is known yet, and a confirmation is expected.
    pending,
    /// No price is known.
    unavailable,
};

const ProviderName = struct {
    bytes: [max_provider_bytes]u8 = undefined,
    len: u8 = 0,

    fn of(text: []const u8) ProviderName {
        var name: ProviderName = .{ .len = @intCast(text.len) };
        @memcpy(name.bytes[0..text.len], text);
        return name;
    }

    fn slice(self: *const ProviderName) []const u8 {
        return self.bytes[0..self.len];
    }
};

const RequestId = struct {
    bytes: [max_request_id_bytes]u8 = undefined,
    len: u16 = 0,

    fn of(text: []const u8) RequestId {
        var id: RequestId = .{ .len = @intCast(text.len) };
        @memcpy(id.bytes[0..text.len], text);
        return id;
    }

    fn slice(self: *const RequestId) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// One provider and billing mode's requests.
pub const Row = struct {
    provider_name: ProviderName,
    billing: ?Billing,
    /// Requests that can no longer be replaced.
    settled: Tally = .{},

    pub fn provider(self: *const Row) []const u8 {
        return self.provider_name.slice();
    }
};

const Open = struct {
    row: u8,
    id: RequestId,
    usage: types.Usage,
    price: Price,
};

pub const Ledger = struct {
    row_buffer: [max_rows]Row = undefined,
    row_count: u8 = 0,
    /// Oldest first.
    open_buffer: [max_open]Open = undefined,
    open_count: u8 = 0,

    pub const Outcome = enum {
        /// A new request: the caller counts it in the D92 totals too.
        added,
        /// The same request again: its newest evidence replaced the older,
        /// and the D92 totals already count it.
        replaced,
        /// No row could take it; it counts in the D92 totals only.
        unattributed,
    };

    /// Counts one billed request. Pure and allocation-free.
    pub fn record(self: *Ledger, usage: types.Usage, source: Source) Outcome {
        if (!validProvider(source.provider)) return .unattributed;
        const request_id: ?[]const u8 = if (source.request_id) |id| (if (types.validModelCallText(id)) id else null) else null;
        // The request keeps the billing mode it was first recorded under.
        if (request_id) |id| if (self.findOpen(source.provider, id)) |open| {
            open.usage = usage;
            open.price = source.price;
            return .replaced;
        };
        const row = self.rowFor(source.provider, source.billing) orelse return .unattributed;
        const id = request_id orelse {
            self.row_buffer[row].settled.add(.ofRequest(usage, source.price));
            return .added;
        };
        if (self.open_count == max_open) self.settleOldest();
        self.open_buffer[self.open_count] = .{ .row = row, .id = .of(id), .usage = usage, .price = source.price };
        self.open_count += 1;
        return .added;
    }

    pub fn rows(self: *const Ledger) []const Row {
        return self.row_buffer[0..self.row_count];
    }

    /// Everything the row at `index` of `rows` counts: its settled
    /// requests and its open ones.
    pub fn total(self: *const Ledger, index: usize) Tally {
        var sum = self.row_buffer[index].settled;
        for (self.open_buffer[0..self.open_count]) |open| {
            if (open.row == index) sum.add(.ofRequest(open.usage, open.price));
        }
        return sum;
    }

    fn findOpen(self: *Ledger, provider: []const u8, id: []const u8) ?*Open {
        for (self.open_buffer[0..self.open_count]) |*open| {
            if (std.mem.eql(u8, open.id.slice(), id) and std.mem.eql(u8, self.row_buffer[open.row].provider(), provider)) return open;
        }
        return null;
    }

    fn findRow(self: *const Ledger, provider: []const u8, billing: ?Billing) ?u8 {
        for (self.rows(), 0..) |*row, index| {
            if (row.billing == billing and std.mem.eql(u8, row.provider(), provider)) return @intCast(index);
        }
        return null;
    }

    fn rowFor(self: *Ledger, provider: []const u8, billing: ?Billing) ?u8 {
        if (self.findRow(provider, billing)) |index| return index;
        if (self.row_count == max_rows) return null;
        self.row_buffer[self.row_count] = .{ .provider_name = .of(provider), .billing = billing };
        self.row_count += 1;
        return self.row_count - 1;
    }

    fn settleOldest(self: *Ledger) void {
        const oldest = self.open_buffer[0];
        self.row_buffer[oldest.row].settled.add(.ofRequest(oldest.usage, oldest.price));
        @memmove(self.open_buffer[0 .. self.open_count - 1], self.open_buffer[1..self.open_count]);
        self.open_count -= 1;
    }
};

fn validProvider(name: []const u8) bool {
    return name.len <= max_provider_bytes and types.validModelCallText(name);
}

// -- the saved record --------------------------------------------------------

/// The providers' record a `set usage` value holds.
pub const Saved = union(enum) {
    /// The value has none, as one an fx from before this record saved: its
    /// D92 totals stay unattributed.
    absent,
    ledger: Ledger,
    /// A record this fx cannot read, such as a newer fx's, kept as JSON of
    /// the same meaning so a later write saves it back unchanged (R3.5).
    foreign: []const u8,
};

/// Reads the providers' record of a `set usage` value. Never fails on bad
/// bytes: a value that is not a JSON object has no record, and a record this
/// fx cannot read is `foreign`. Slices point into `arena`.
pub fn decode(arena: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error!Saved {
    const Fields = struct { providers: ?std.json.Value = null };
    const value = json_decode.parseFromSliceLeaky(Fields, arena, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .absent,
    };
    const providers = value.providers orelse return .absent;
    const providers_raw = try std.json.Stringify.valueAlloc(arena, providers, .{});
    const wire = json_decode.text_only.parseFromSliceLeaky(Wire, arena, providers_raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .foreign = providers_raw },
    };
    return if (ledgerOf(wire)) |ledger| .{ .ledger = ledger } else .{ .foreign = providers_raw };
}

/// The `set usage` value: the D92 totals, then the providers' record unless
/// it is absent. Caller owns the result.
pub fn encode(alloc: std.mem.Allocator, totals: types.Usage, saved: *const Saved) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(alloc, Value{ .totals = totals, .saved = saved }, .{});
}

const Value = struct {
    totals: types.Usage,
    saved: *const Saved,

    pub fn jsonStringify(self: Value, writer: anytype) !void {
        try writer.beginObject();
        inline for (@typeInfo(types.Usage).@"struct".field_names) |name| {
            try writer.objectField(name);
            try writer.write(@field(self.totals, name));
        }
        switch (self.saved.*) {
            .absent => {},
            .ledger => |*ledger| {
                try writer.objectField("providers");
                try writer.write(WireOf{ .ledger = ledger });
            },
            .foreign => |raw| {
                try writer.objectField("providers");
                try writer.beginWriteRaw();
                try writer.writer.writeAll(raw);
                writer.endWriteRaw();
            },
        }
        try writer.endObject();
    }
};

const Wire = struct {
    v: u32,
    rows: []const WireRow,
    open: []const WireOpen = &.{},
};

const WireRow = struct {
    provider: []const u8,
    billing: ?Billing = null,
    settled: Tally,
};

const WireOpen = struct {
    provider: []const u8,
    billing: ?Billing = null,
    id: []const u8,
    usage: types.Usage,
    price: Price,
};

/// Writes a ledger in `Wire`'s shape without copying it.
const WireOf = struct {
    ledger: *const Ledger,

    pub fn jsonStringify(self: WireOf, writer: anytype) !void {
        const ledger = self.ledger;
        try writer.beginObject();
        try writer.objectField("v");
        try writer.write(saved_version);
        try writer.objectField("rows");
        try writer.beginArray();
        for (ledger.rows()) |*row| try writer.write(WireRow{ .provider = row.provider(), .billing = row.billing, .settled = row.settled });
        try writer.endArray();
        try writer.objectField("open");
        try writer.beginArray();
        for (ledger.open_buffer[0..ledger.open_count]) |*open| {
            const row = &ledger.row_buffer[open.row];
            try writer.write(WireOpen{ .provider = row.provider(), .billing = row.billing, .id = open.id.slice(), .usage = open.usage, .price = open.price });
        }
        try writer.endArray();
        try writer.endObject();
    }
};

/// The ledger a saved record describes, or null when it breaks a rule this
/// fx keeps: another version, too many rows or open requests, a provider or
/// id fx would not save, a pair listed twice, or an open request of no row.
fn ledgerOf(wire: Wire) ?Ledger {
    if (wire.v != saved_version) return null;
    if (wire.rows.len > max_rows or wire.open.len > max_open) return null;
    var ledger: Ledger = .{};
    for (wire.rows) |row| {
        if (!validProvider(row.provider) or ledger.findRow(row.provider, row.billing) != null) return null;
        ledger.row_buffer[ledger.row_count] = .{ .provider_name = .of(row.provider), .billing = row.billing, .settled = row.settled };
        ledger.row_count += 1;
    }
    for (wire.open) |open| {
        if (!types.validModelCallText(open.id)) return null;
        const row = ledger.findRow(open.provider, open.billing) orelse return null;
        if (ledger.findOpen(open.provider, open.id) != null) return null;
        ledger.open_buffer[ledger.open_count] = .{ .row = row, .id = .of(open.id), .usage = open.usage, .price = open.price };
        ledger.open_count += 1;
    }
    return ledger;
}

// -- tests --------------------------------------------------------------------

fn usd(text: []const u8) Amount {
    return .{ .unit = .usd, .value = decimal.parse(text) catch unreachable };
}

fn expectAmount(expected: []const u8, actual: ?Decimal) !void {
    var buffer: [decimal.max_text_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(expected, decimal.format(&buffer, actual orelse return error.TestExpectedAmount));
}

const gateway: Source = .{ .provider = "gateway", .billing = .metered };

fn withId(source: Source, id: []const u8, price: Price) Source {
    var copy = source;
    copy.request_id = id;
    copy.price = price;
    return copy;
}

test "a later confirmation replaces a pending charge, and the same confirmation twice counts once" {
    var ledger: Ledger = .{};
    const counts: types.Usage = .{ .input_tokens = 64_000, .output_tokens = 2_600 };
    try std.testing.expectEqual(Ledger.Outcome.added, ledger.record(counts, withId(gateway, "gen_1", .pending)));
    try std.testing.expectEqual(CostStatus.pending, ledger.total(0).costStatus());
    try std.testing.expect(ledger.total(0).usd == null);

    try std.testing.expectEqual(Ledger.Outcome.replaced, ledger.record(counts, withId(gateway, "gen_1", .{ .reported = usd("0.95") })));
    try std.testing.expectEqual(Ledger.Outcome.replaced, ledger.record(counts, withId(gateway, "gen_1", .{ .reported = usd("0.95") })));
    const sum = ledger.total(0);
    try std.testing.expectEqual(@as(u32, 1), sum.requests);
    try std.testing.expectEqual(@as(?u64, 64_000), sum.usage.input_tokens);
    try std.testing.expectEqual(CostStatus.reported, sum.costStatus());
    try expectAmount("0.95", sum.usd);
}

test "distinct requests count separately, with or without an id" {
    var ledger: Ledger = .{};
    _ = ledger.record(.{ .input_tokens = 10 }, withId(gateway, "gen_1", .unavailable));
    // A retry the provider charged again is a new request with a new id.
    _ = ledger.record(.{ .input_tokens = 10 }, withId(gateway, "gen_2", .unavailable));
    // Requests with no id can never be told apart, so each counts.
    try std.testing.expectEqual(Ledger.Outcome.added, ledger.record(.{ .input_tokens = 5 }, gateway));
    try std.testing.expectEqual(Ledger.Outcome.added, ledger.record(.{ .input_tokens = 5 }, gateway));
    // The same id from another provider is another request.
    _ = ledger.record(.{ .input_tokens = 1 }, withId(.{ .provider = "codex", .billing = .subscription }, "gen_1", .unavailable));
    try std.testing.expectEqual(@as(usize, 2), ledger.rows().len);
    try std.testing.expectEqual(@as(u32, 4), ledger.total(0).requests);
    try std.testing.expectEqual(@as(?u64, 30), ledger.total(0).usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 1), ledger.total(1).requests);
}

test "two charges of $0.004 sum to $0.008 before rounding" {
    var ledger: Ledger = .{};
    _ = ledger.record(.{}, withId(gateway, "gen_1", .{ .reported = usd("0.004") }));
    _ = ledger.record(.{}, withId(gateway, "gen_2", .{ .reported = usd("0.004") }));
    try expectAmount("0.008", ledger.total(0).usd);
    // Settled and open requests add the same way.
    _ = ledger.record(.{}, .{ .provider = "gateway", .billing = .metered, .price = .{ .reported = usd("0.004") } });
    try expectAmount("0.012", ledger.total(0).usd);
}

test "unknown counts stay null, and a count one request reports is kept" {
    var ledger: Ledger = .{};
    _ = ledger.record(.{}, withId(gateway, "gen_1", .unavailable));
    const empty = ledger.total(0);
    try std.testing.expectEqual(@as(u32, 1), empty.requests);
    inline for (@typeInfo(types.Usage).@"struct".field_names) |name| try std.testing.expect(@field(empty.usage, name) == null);
    _ = ledger.record(.{ .output_tokens = 7, .reasoning_tokens = 2 }, withId(gateway, "gen_2", .unavailable));
    const sum = ledger.total(0);
    try std.testing.expectEqual(@as(?u64, 7), sum.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 2), sum.usage.reasoning_tokens);
    try std.testing.expect(sum.usage.input_tokens == null);
    try std.testing.expectEqual(CostStatus.unavailable, sum.costStatus());
}

test "dollars and credits never add" {
    var ledger: Ledger = .{};
    const router: Source = .{ .provider = "router", .billing = .metered };
    _ = ledger.record(.{}, withId(router, "a", .{ .reported = usd("1.5") }));
    _ = ledger.record(.{}, withId(router, "b", .{ .reported = .{ .unit = .credits, .value = try decimal.parse("0.42") } }));
    try expectAmount("1.5", ledger.total(0).usd);
    try expectAmount("0.42", ledger.total(0).credits);
}

test "a row's cost is reported, estimated, partial, pending, or unavailable" {
    const cases = [_]struct { prices: []const Price, status: CostStatus }{
        .{ .prices = &.{ .{ .reported = usd("1") }, .{ .reported = usd("2") } }, .status = .reported },
        .{ .prices = &.{ .{ .reported = usd("1") }, .{ .estimated = usd("2") } }, .status = .estimated },
        .{ .prices = &.{ .{ .reported = usd("1") }, .pending }, .status = .partial },
        .{ .prices = &.{ .{ .estimated = usd("1") }, .unavailable }, .status = .partial },
        .{ .prices = &.{.{ .partial = usd("1") }}, .status = .partial },
        .{ .prices = &.{ .pending, .unavailable }, .status = .pending },
        .{ .prices = &.{.unavailable}, .status = .unavailable },
    };
    for (cases) |case| {
        var ledger: Ledger = .{};
        for (case.prices) |price| _ = ledger.record(.{}, .{ .provider = "gateway", .price = price });
        try std.testing.expectEqual(case.status, ledger.total(0).costStatus());
    }
}

test "each provider and billing mode keeps its own row across switches" {
    var ledger: Ledger = .{};
    _ = ledger.record(.{ .input_tokens = 64_000 }, withId(gateway, "gen_1", .{ .reported = usd("0.95") }));
    _ = ledger.record(.{ .input_tokens = 12_000 }, withId(.{ .provider = "codex", .billing = .subscription }, "resp_1", .unavailable));
    _ = ledger.record(.{ .input_tokens = 20_000 }, withId(gateway, "gen_2", .{ .reported = usd("0.29") }));
    // Google's plan and a Gemini key bill differently, so they stay apart.
    _ = ledger.record(.{ .input_tokens = 3 }, .{ .provider = "google", .billing = .subscription });
    _ = ledger.record(.{ .input_tokens = 4 }, .{ .provider = "google", .billing = .metered });
    // A later confirmation keeps the billing mode the request began with.
    _ = ledger.record(.{ .input_tokens = 20_000 }, withId(.{ .provider = "gateway" }, "gen_2", .{ .reported = usd("0.29") }));

    const rows = ledger.rows();
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqualStrings("gateway", rows[0].provider());
    try std.testing.expectEqual(@as(?u64, 84_000), ledger.total(0).usage.input_tokens);
    try expectAmount("1.24", ledger.total(0).usd);
    try std.testing.expectEqualStrings("codex", rows[1].provider());
    try std.testing.expectEqual(@as(?Billing, .subscription), rows[1].billing);
    try std.testing.expect(ledger.total(1).usd == null);
    try std.testing.expectEqual(@as(?Billing, .subscription), rows[2].billing);
    try std.testing.expectEqual(@as(?Billing, .metered), rows[3].billing);
}

test "the oldest open request settles once the ledger holds its most, and the totals stay whole" {
    var ledger: Ledger = .{};
    var id_buffer: [16]u8 = undefined;
    for (0..max_open + 3) |index| {
        const id = std.mem.print(&id_buffer, "gen_{d}", .{index}) catch unreachable;
        _ = ledger.record(.{ .input_tokens = 1 }, withId(gateway, id, .{ .reported = usd("0.004") }));
    }
    try std.testing.expectEqual(@as(u8, max_open), ledger.open_count);
    try std.testing.expectEqual(@as(u32, 3), ledger.rows()[0].settled.requests);
    const sum = ledger.total(0);
    try std.testing.expectEqual(@as(u32, max_open + 3), sum.requests);
    try std.testing.expectEqual(@as(?u64, max_open + 3), sum.usage.input_tokens);
    try expectAmount("0.076", sum.usd);
    // A request still open is replaced; the newest one is.
    try std.testing.expectEqual(Ledger.Outcome.replaced, ledger.record(.{ .input_tokens = 1 }, withId(gateway, "gen_18", .{ .reported = usd("0.004") })));
}

test "a pair past the row limit, a provider name fx would not save, and an unsafe id" {
    var ledger: Ledger = .{};
    var name_buffer: [16]u8 = undefined;
    for (0..max_rows) |index| {
        const name = std.mem.print(&name_buffer, "host{d}", .{index}) catch unreachable;
        try std.testing.expectEqual(Ledger.Outcome.added, ledger.record(.{ .input_tokens = 1 }, .{ .provider = name }));
    }
    try std.testing.expectEqual(Ledger.Outcome.unattributed, ledger.record(.{ .input_tokens = 1 }, .{ .provider = "one-too-many" }));
    try std.testing.expectEqual(Ledger.Outcome.added, ledger.record(.{ .input_tokens = 1 }, .{ .provider = "host0" }));

    var other: Ledger = .{};
    const long_name: [max_provider_bytes + 1]u8 = @splat('p');
    try std.testing.expectEqual(Ledger.Outcome.unattributed, other.record(.{}, .{ .provider = &long_name }));
    try std.testing.expectEqual(Ledger.Outcome.unattributed, other.record(.{}, .{ .provider = "" }));
    try std.testing.expectEqual(Ledger.Outcome.unattributed, other.record(.{}, .{ .provider = "gate\x1b[2Jway" }));
    // An id fx would not save is no id: the request settles at once.
    _ = other.record(.{ .input_tokens = 1 }, withId(gateway, "gen\nforged", .unavailable));
    _ = other.record(.{ .input_tokens = 1 }, withId(gateway, "gen\nforged", .unavailable));
    try std.testing.expectEqual(@as(u8, 0), other.open_count);
    try std.testing.expectEqual(@as(u32, 2), other.total(0).requests);
}

test "the row limit holds each built-in provider in every billing mode and each custom connection" {
    try std.testing.expectEqual(@as(usize, 44), max_rows);
    try std.testing.expect(max_rows <= std.math.maxInt(u8));
    // A session holds one ledger of a fixed size, whatever its history.
    try std.testing.expect(@sizeOf(Ledger) <= 20 * 1024);
}

test "a full record at every limit saves in a bounded value and reads back" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const biggest: Tally = .{
        .requests = std.math.maxInt(u32),
        .usage = .{ .input_tokens = std.math.maxInt(u64), .output_tokens = std.math.maxInt(u64), .cache_read_tokens = std.math.maxInt(u64), .cache_write_tokens = std.math.maxInt(u64), .reasoning_tokens = std.math.maxInt(u64) },
        .usd = .{ .pico = std.math.maxInt(u128) },
        .credits = .{ .pico = std.math.maxInt(u128) },
        .reported = std.math.maxInt(u32),
        .estimated = std.math.maxInt(u32),
        .partial = std.math.maxInt(u32),
        .pending = std.math.maxInt(u32),
        .unavailable = std.math.maxInt(u32),
    };
    var ledger: Ledger = .{};
    var name: [max_provider_bytes]u8 = @splat('p');
    for (0..max_rows) |index| {
        name[0] = @intCast('A' + index);
        ledger.row_buffer[index] = .{ .provider_name = .of(&name), .billing = .subscription, .settled = biggest };
    }
    ledger.row_count = max_rows;
    var id: [max_request_id_bytes]u8 = @splat('g');
    for (0..max_open) |index| {
        id[0] = @intCast('A' + index);
        ledger.open_buffer[index] = .{ .row = @intCast(index), .id = .of(&id), .usage = biggest.usage, .price = .{ .partial = .{ .unit = .credits, .value = .{ .pico = std.math.maxInt(u128) } } } };
    }
    ledger.open_count = max_open;
    const saved: Saved = .{ .ledger = ledger };
    const value = try encode(a, biggest.usage, &saved);
    // 35,472 bytes today, against the session log's 4 MiB line limit.
    try std.testing.expect(value.len <= 40 * 1024);
    const read = try decode(a, value);
    try std.testing.expect(read == .ledger);
    try std.testing.expectEqualStrings(value, try encode(a, biggest.usage, &read));
}

test "a credential names its billing mode only when fx can tell" {
    try std.testing.expectEqual(@as(?Billing, .subscription), billingOf(.chatgpt_subscription));
    try std.testing.expectEqual(@as(?Billing, .subscription), billingOf(.google_subscription));
    try std.testing.expectEqual(@as(?Billing, .metered), billingOf(.gemini_api_key));
    try std.testing.expectEqual(@as(?Billing, .metered), billingOf(.fx_login));
    try std.testing.expectEqual(@as(?Billing, null), billingOf(.configured));
    try std.testing.expectEqual(@as(?Billing, null), billingOf(.host_managed));
    try std.testing.expectEqual(@as(?Billing, null), billingOf(null));
}

fn sampleLedger() Ledger {
    var ledger: Ledger = .{};
    _ = ledger.record(.{ .input_tokens = 64_000, .output_tokens = 2_600, .cache_read_tokens = 50_000, .reasoning_tokens = 900 }, withId(gateway, "gen_1", .{ .reported = usd("0.95") }));
    _ = ledger.record(.{ .input_tokens = 12_000, .output_tokens = 800 }, withId(.{ .provider = "codex", .billing = .subscription }, "resp_1", .unavailable));
    _ = ledger.record(.{ .input_tokens = 1 }, .{ .provider = "local" });
    _ = ledger.record(.{}, withId(gateway, "gen_2", .pending));
    return ledger;
}

test "a saved record reads back as the ledger that wrote it" {
    const alloc = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const saved: Saved = .{ .ledger = sampleLedger() };
    const totals: types.Usage = .{ .input_tokens = 76_001, .output_tokens = 3_400 };
    const value = try encode(a, totals, &saved);
    // The D92 totals come first, as an fx from before this record wrote them.
    try std.testing.expect(std.mem.startsWith(u8, value, "{\"input_tokens\":76001,\"output_tokens\":3400,\"cache_read_tokens\":null,\"cache_write_tokens\":null,\"reasoning_tokens\":null,\"providers\":{\"v\":1,"));
    const read = try decode(a, value);
    try std.testing.expect(read == .ledger);
    const again = try encode(a, totals, &read);
    try std.testing.expectEqualStrings(value, again);
    const ledger = &read.ledger;
    try std.testing.expectEqual(@as(usize, 3), ledger.rows().len);
    try std.testing.expectEqual(CostStatus.partial, ledger.total(0).costStatus());
    try std.testing.expectEqual(Ledger.Outcome.replaced, @constCast(ledger).record(.{}, withId(gateway, "gen_2", .{ .reported = usd("0.29") })));
    try expectAmount("1.24", ledger.total(0).usd);
}

test "a value with no record, or one that is not an object, has no record, and an fx from before reads its totals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{\"input_tokens\":3}", "null", "{\"n\":1}", "[1]", "{broken", "" }) |raw| {
        try std.testing.expect(try decode(a, raw) == .absent);
    }
    const absent: Saved = .absent;
    try std.testing.expectEqualStrings(
        "{\"input_tokens\":3,\"output_tokens\":null,\"cache_read_tokens\":null,\"cache_write_tokens\":null,\"reasoning_tokens\":null}",
        try encode(a, .{ .input_tokens = 3 }, &absent),
    );
    // An fx from before this record reads only the D92 totals.
    const saved: Saved = .{ .ledger = sampleLedger() };
    const old = try json_decode.parseFromSliceLeaky(types.Usage, a, try encode(a, .{ .input_tokens = 9 }, &saved), .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(?u64, 9), old.input_tokens);
}

test "a record this fx cannot read is kept as it is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const newer = "{\"input_tokens\":3,\"providers\":{\"v\":2,\"shape\":[\"new\"]}}";
    const read = try decode(a, newer);
    try std.testing.expect(read == .foreign);
    try std.testing.expectEqualStrings(
        "{\"input_tokens\":4,\"output_tokens\":null,\"cache_read_tokens\":null,\"cache_write_tokens\":null,\"reasoning_tokens\":null,\"providers\":{\"v\":2,\"shape\":[\"new\"]}}",
        try encode(a, .{ .input_tokens = 4 }, &read),
    );
    const broken = [_][]const u8{
        "{\"providers\":{\"v\":1,\"rows\":[{\"provider\":\"gateway\",\"settled\":{}},{\"provider\":\"gateway\",\"settled\":{}}]}}",
        "{\"providers\":{\"v\":1,\"rows\":[],\"open\":[{\"provider\":\"gateway\",\"id\":\"g\",\"usage\":{},\"price\":{\"pending\":{}}}]}}",
        "{\"providers\":{\"v\":1,\"rows\":[{\"provider\":\"gate\\u001bway\",\"settled\":{}}]}}",
        "{\"providers\":{\"v\":1,\"rows\":[{\"provider\":\"gateway\",\"settled\":{\"usd\":\"-1\"}}]}}",
        "{\"providers\":{\"v\":1,\"rows\":[{\"provider\":\"gateway\",\"settled\":{\"usd\":0.5}}]}}",
        "{\"providers\":{\"v\":1,\"rows\":[{\"provider\":[103],\"settled\":{}}]}}",
        "{\"providers\":[]}",
    };
    for (broken) |raw| try std.testing.expect(try decode(a, raw) == .foreign);
}

/// The most bytes the fuzz test reads as one saved value.
const fuzz_value_bytes = 4096;

test "a saved usage value's providers record reads or is kept on fuzzed bytes, and a ledger it reads writes back the same" {
    try std.testing.fuzz({}, fuzzSavedValue, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"input_tokens\":3}",
            "{\"providers\":{\"v\":1,\"rows\":[{\"provider\":\"gateway\",\"billing\":\"metered\",\"settled\":{\"requests\":1,\"usd\":\"0.004\"}}],\"open\":[{\"provider\":\"gateway\",\"billing\":\"metered\",\"id\":\"gen_1\",\"usage\":{\"input_tokens\":5},\"price\":{\"reported\":{\"unit\":\"usd\",\"value\":\"0.004\"}}}]}}",
            "{\"providers\":{\"v\":2}}",
            "{\"providers\":{\"v\":1,\"rows\":[{\"provider\":\"g\",\"settled\":{\"requests\":4294967295,\"usd\":\"340282366920938463463374607.431768211455\"}}]}}",
        }) ++ @import("fuzz_corpus").session_usage_value.*),
    });
}

fn fuzzSavedValue(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [fuzz_value_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = try decode(a, raw);
    const written = try encode(a, .{ .input_tokens = 1 }, &saved);
    const again = try decode(a, written);
    try std.testing.expectEqual(std.meta.activeTag(saved), std.meta.activeTag(again));
    if (saved == .ledger) try std.testing.expectEqualStrings(written, try encode(a, .{ .input_tokens = 1 }, &again));
}

test "the session usage fuzz corpus fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").session_usage_value, fuzz_value_bytes);
}

test {
    _ = decimal;
}
