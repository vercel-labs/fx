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
//! owns it and decides when to save it. It imports only the standard
//! library, so `tests/tla/drivers/session_usage/walk.ts` builds it alone and
//! walks it along `tests/tla/session_usage/SessionUsage.tla`.

const std = @import("std");
const decimal = @import("decimal.zig");

pub const Decimal = decimal.Decimal;
pub const parseDecimal = decimal.parse;
pub const formatDecimal = decimal.format;
pub const max_decimal_text_bytes = decimal.max_text_bytes;

/// The most provider and billing pairs a session keeps apart: each of the 4
/// built-in providers in every billing mode, unknown included, and each of
/// the 32 custom connections, whose billing fx cannot tell. Usage of a pair
/// past the limit stays in the D92 totals only, unattributed. A test in
/// `src/core/shared/types.zig` ties it, and the two limits below, to the
/// provider and call record limits.
pub const max_rows = 4 * 3 + 32;
/// The most requests kept open for their evidence to be replaced.
const max_open = 16;
/// A custom connection's longest name.
pub const max_provider_bytes = 64;
/// A call record's longest provider text.
pub const max_request_id_bytes = 256;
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

/// One reply's provider token counts, or a sum of them. Cached input and
/// reasoning output are parts of input and output.
pub const Usage = struct {
    input_tokens: ?u64 = null,
    /// Every token the reply produced, reasoning included, so
    /// `reasoning_tokens` is a part of it.
    output_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    cache_write_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,

    /// Adds each count `other` reports, saturating at the maximum. A count
    /// neither side reports stays null.
    pub fn add(self: *Usage, other: Usage) void {
        inline for (@typeInfo(Usage).@"struct".field_names) |name| {
            if (@field(other, name)) |amount| {
                @field(self, name) = std.math.add(u64, @field(self, name) orelse 0, amount) catch std.math.maxInt(u64);
            }
        }
    }

    /// One request's counts after newer evidence: each count `newer`
    /// reports replaces the known one, and a count it does not report keeps
    /// the known one, since a confirmation that leaves a count out has not
    /// unlearned it.
    fn updatedBy(self: Usage, newer: Usage) Usage {
        var updated = self;
        inline for (@typeInfo(Usage).@"struct".field_names) |name| {
            if (@field(newer, name)) |amount| @field(updated, name) = amount;
        }
        return updated;
    }

    /// Moves a sum from one request's `before` counts to its `after` counts,
    /// saturating, so the sum counts the request once at its newest counts.
    /// Each count `after` holds, `updatedBy` kept or set, so a count `after`
    /// lacks is one neither side has.
    fn move(self: *Usage, before: Usage, after: Usage) void {
        inline for (@typeInfo(Usage).@"struct".field_names) |name| {
            if (@field(after, name)) |amount| {
                const others = (@field(self, name) orelse 0) -| (@field(before, name) orelse 0);
                @field(self, name) = others +| amount;
            }
        }
    }
};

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
    usage: Usage,
    /// Null for usage fx does not tie to a request yet; it counts only in
    /// the D92 totals.
    source: ?Source = null,
};

/// One request's usage and price, with its id copied in, so it outlives the
/// reply it came from: a transport that a stop ends after the reply's finish
/// frees the reply and keeps this, and fx still records the request
/// (`tests/tla/gateway_charge/GatewayCharge.tla` StopKeepsConfirmed).
pub const Receipt = struct {
    usage: Usage = .{},
    price: Price = .unavailable,
    id: RequestId = .{},

    /// An id longer than a record keeps is left out, as `Ledger.record`
    /// leaves it out.
    pub fn init(usage: Usage, price: Price, request_id: ?[]const u8) Receipt {
        var receipt: Receipt = .{ .usage = usage, .price = price };
        if (request_id) |id| if (id.len <= max_request_id_bytes) {
            receipt.id = .of(id);
        };
        return receipt;
    }

    /// The reply that records the request; it borrows the receipt's id.
    pub fn reply(self: *const Receipt, provider: []const u8, billing: ?Billing) Reply {
        return .{ .usage = self.usage, .source = .{
            .provider = provider,
            .billing = billing,
            .request_id = if (self.id.len > 0) self.id.slice() else null,
            .price = self.price,
        } };
    }
};

/// The sum of some requests. Counts no request reported stay null.
pub const Tally = struct {
    requests: u32 = 0,
    usage: Usage = .{},
    usd: ?Decimal = null,
    credits: ?Decimal = null,
    reported: u32 = 0,
    estimated: u32 = 0,
    partial: u32 = 0,
    pending: u32 = 0,
    unavailable: u32 = 0,

    fn ofRequest(usage: Usage, price: Price) Tally {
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

/// A request still open for its evidence to be replaced.
pub const Open = struct {
    row: u8,
    id: RequestId,
    usage: Usage,
    price: Price,

    pub fn requestId(self: *const Open) []const u8 {
        return self.id.slice();
    }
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
        /// and the D92 totals count it once at its newest counts.
        replaced,
        /// No row could take it; it counts in the D92 totals only.
        unattributed,
    };

    /// What `recordCounts` did, and the request's counts before and after it.
    const Recorded = struct {
        outcome: Outcome,
        before: Usage = .{},
        after: Usage,
    };

    fn recordCounts(self: *Ledger, usage: Usage, source: Source) Recorded {
        if (!validProvider(source.provider)) return .{ .outcome = .unattributed, .after = usage };
        const request_id: ?[]const u8 = if (source.request_id) |id| (if (validText(id, max_request_id_bytes)) id else null) else null;
        // The request keeps the billing mode it was first recorded under.
        if (request_id) |id| if (self.findOpen(source.provider, id)) |open| {
            const before = open.usage;
            open.usage = before.updatedBy(usage);
            open.price = source.price;
            return .{ .outcome = .replaced, .before = before, .after = open.usage };
        };
        const row = self.rowFor(source.provider, source.billing) orelse return .{ .outcome = .unattributed, .after = usage };
        const id = request_id orelse {
            self.row_buffer[row].settled.add(.ofRequest(usage, source.price));
            return .{ .outcome = .added, .after = usage };
        };
        if (self.open_count == max_open) self.settleOldest();
        self.open_buffer[self.open_count] = .{ .row = row, .id = .of(id), .usage = usage, .price = source.price };
        self.open_count += 1;
        return .{ .outcome = .added, .after = usage };
    }

    pub fn rows(self: *const Ledger) []const Row {
        return self.row_buffer[0..self.row_count];
    }

    /// The open requests, oldest first; each names its row in `rows`.
    pub fn openRequests(self: *const Ledger) []const Open {
        return self.open_buffer[0..self.open_count];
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
    return validText(name, max_provider_bytes);
}

/// Text a record may hold: valid UTF-8 within `max_bytes`, with no control
/// characters, so it cannot move the cursor or forge a line where it shows.
/// The call record's rule (`types.validModelCallText`).
fn validText(text: []const u8, max_bytes: usize) bool {
    if (text.len == 0 or text.len > max_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

// -- the saved record --------------------------------------------------------

/// Records one reply into the session's D92 totals and its providers
/// record, as the session writer does before it saves both in one line:
/// the request goes into the ledger, and the totals move by the same change
/// to its counts, so a request the ledger already counts is counted once at
/// its newest counts (`tests/tla/session_usage/SessionUsage.tla`
/// TotalsMatch). A record this fx cannot read, or none, takes nothing.
pub fn recordReply(totals: *Usage, saved: *Saved, reply: Reply) Ledger.Outcome {
    const unattributed: Ledger.Recorded = .{ .outcome = .unattributed, .after = reply.usage };
    const recorded = switch (saved.*) {
        .ledger => |*ledger| if (reply.source) |source| ledger.recordCounts(reply.usage, source) else unattributed,
        .absent, .foreign => unattributed,
    };
    totals.move(recorded.before, recorded.after);
    return recorded.outcome;
}

/// The session's whole cost in USD, when the providers reported all of it:
/// every request the D92 `totals` count is in the ledger, billed per
/// request, with its charge reported in USD. Null otherwise, never a
/// subtotal: a request whose price is pending, estimated, partial,
/// unavailable, or in credits, a request of a subscription or of an unknown
/// billing mode, and usage the ledger does not hold (a cache-warming ping,
/// a pair past the row limit, or usage saved before the record) each leave
/// the cost unknown. A ledger with no request has no cost either.
pub fn confirmedUsd(totals: Usage, saved: *const Saved) ?Decimal {
    const ledger = switch (saved.*) {
        .ledger => |*ledger| ledger,
        .absent, .foreign => return null,
    };
    var sum: Tally = .{};
    for (ledger.rows(), 0..) |*row, index| {
        if (row.billing != .metered) return null;
        sum.add(ledger.total(index));
    }
    if (sum.requests == 0 or sum.credits != null or sum.costStatus() != .reported) return null;
    // Usage the ledger does not hold counts in the totals alone.
    if (!std.meta.eql(sum.usage, totals)) return null;
    return sum.usd;
}

/// The providers' record a `set usage` value holds.
pub const Saved = union(enum) {
    /// The value has none, as one an fx from before this record saved: its
    /// D92 totals stay unattributed.
    absent,
    ledger: Ledger,
    /// A record this fx cannot read, such as a newer fx's, kept byte for
    /// byte so a later write saves it back unchanged (RULES H2).
    foreign: []const u8,
};

/// Reads the providers' record of a `set usage` value. Never fails on bad
/// bytes: a value that is not a JSON object has no record, and a record this
/// fx cannot read is `foreign`. Slices point into `raw` or `arena`.
pub fn decode(arena: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error!Saved {
    const providers_raw = try providersText(arena, raw) orelse return .absent;
    const wire = std.json.parseFromSliceLeaky(Wire, arena, providers_raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .foreign = providers_raw },
    };
    return if (ledgerOf(wire)) |ledger| .{ .ledger = ledger } else .{ .foreign = providers_raw };
}

/// The exact text of a value's `providers` field, or null when the value is
/// not one JSON object, names the field twice, or holds null in it. Only the
/// scanner reads it, at any depth: `std.json.Stringify` stops past 256
/// levels in safe builds, so a record this fx keeps as `foreign` is never
/// written back through it. Points into `raw`.
fn providersText(arena: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error!?[]const u8 {
    return scanProviders(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn scanProviders(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    var scanner = std.json.Scanner.initCompleteInput(arena, raw);
    if (try scanner.next() != .object_begin) return null;
    var providers: ?[]const u8 = null;
    while (true) {
        const name = switch (try scanner.nextAlloc(arena, .alloc_if_needed)) {
            .object_end => break,
            .string, .allocated_string => |text| text,
            else => return error.UnexpectedToken,
        };
        const start = scanner.cursor;
        try scanner.skipValue();
        if (!std.mem.eql(u8, name, "providers")) continue;
        if (providers != null) return null;
        providers = std.mem.trimStart(u8, raw[start..scanner.cursor], ": \t\r\n");
    }
    if (try scanner.next() != .end_of_document) return null;
    const text = providers orelse return null;
    return if (std.mem.eql(u8, text, "null")) null else text;
}

/// The `set usage` value: the D92 totals, then the providers' record unless
/// it is absent. Caller owns the result.
pub fn encode(alloc: std.mem.Allocator, totals: Usage, saved: *const Saved) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(alloc, Value{ .totals = totals, .saved = saved }, .{});
}

const Value = struct {
    totals: Usage,
    saved: *const Saved,

    pub fn jsonStringify(self: Value, writer: anytype) !void {
        try writer.beginObject();
        inline for (@typeInfo(Usage).@"struct".field_names) |name| {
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
    provider: Text,
    billing: ?Billing = null,
    settled: Tally,
};

const WireOpen = struct {
    provider: Text,
    billing: ?Billing = null,
    id: Text,
    usage: Usage,
    price: Price,
};

/// Text read only from a JSON string. `std.json` also reads an array of
/// numbers as bytes, which this record never holds.
const Text = struct {
    text: []const u8,

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Text {
        return switch (try source.nextAllocMax(alloc, options.allocate.?, options.max_value_len.?)) {
            inline .string, .allocated_string => |text| .{ .text = text },
            else => error.UnexpectedToken,
        };
    }

    pub fn jsonStringify(self: Text, writer: anytype) !void {
        try writer.write(self.text);
    }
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
        for (ledger.rows()) |*row| try writer.write(WireRow{ .provider = .{ .text = row.provider() }, .billing = row.billing, .settled = row.settled });
        try writer.endArray();
        try writer.objectField("open");
        try writer.beginArray();
        for (ledger.open_buffer[0..ledger.open_count]) |*open| {
            const row = &ledger.row_buffer[open.row];
            try writer.write(WireOpen{ .provider = .{ .text = row.provider() }, .billing = row.billing, .id = .{ .text = open.id.slice() }, .usage = open.usage, .price = open.price });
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
        const provider = row.provider.text;
        if (!validProvider(provider) or ledger.findRow(provider, row.billing) != null) return null;
        ledger.row_buffer[ledger.row_count] = .{ .provider_name = .of(provider), .billing = row.billing, .settled = row.settled };
        ledger.row_count += 1;
    }
    for (wire.open) |open| {
        if (!validText(open.id.text, max_request_id_bytes)) return null;
        const row = ledger.findRow(open.provider.text, open.billing) orelse return null;
        if (ledger.findOpen(open.provider.text, open.id.text) != null) return null;
        ledger.open_buffer[ledger.open_count] = .{ .row = row, .id = .of(open.id.text), .usage = open.usage, .price = open.price };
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
    const counts: Usage = .{ .input_tokens = 64_000, .output_tokens = 2_600 };
    try std.testing.expectEqual(Ledger.Outcome.added, ledger.recordCounts(counts, withId(gateway, "gen_1", .pending)).outcome);
    try std.testing.expectEqual(CostStatus.pending, ledger.total(0).costStatus());
    try std.testing.expect(ledger.total(0).usd == null);

    try std.testing.expectEqual(Ledger.Outcome.replaced, ledger.recordCounts(counts, withId(gateway, "gen_1", .{ .reported = usd("0.95") })).outcome);
    try std.testing.expectEqual(Ledger.Outcome.replaced, ledger.recordCounts(counts, withId(gateway, "gen_1", .{ .reported = usd("0.95") })).outcome);
    const sum = ledger.total(0);
    try std.testing.expectEqual(@as(u32, 1), sum.requests);
    try std.testing.expectEqual(@as(?u64, 64_000), sum.usage.input_tokens);
    try std.testing.expectEqual(CostStatus.reported, sum.costStatus());
    try expectAmount("0.95", sum.usd);
}

test "a receipt outlives its reply's id and records the request once" {
    var id_buffer = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV".*;
    const receipt = Receipt.init(.{ .input_tokens = 7 }, .{ .reported = usd("0.012") }, &id_buffer);
    @memset(&id_buffer, 'x');
    const reply = receipt.reply("gateway", .metered);
    try std.testing.expectEqualStrings("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", reply.source.?.request_id.?);

    var totals: Usage = .{};
    var saved: Saved = .{ .ledger = .{} };
    try std.testing.expectEqual(Ledger.Outcome.added, recordReply(&totals, &saved, reply));
    try std.testing.expectEqual(Ledger.Outcome.replaced, recordReply(&totals, &saved, reply));
    try std.testing.expectEqual(@as(u32, 1), saved.ledger.total(0).requests);
    try expectAmount("0.012", saved.ledger.total(0).usd);
    try std.testing.expectEqual(@as(?u64, 7), totals.input_tokens);

    const too_long: [max_request_id_bytes + 1]u8 = @splat('a');
    try std.testing.expect(Receipt.init(.{}, .pending, &too_long).reply("gateway", null).source.?.request_id == null);
    try std.testing.expect(Receipt.init(.{}, .pending, null).reply("gateway", null).source.?.request_id == null);
}

test "distinct requests count separately, with or without an id" {
    var ledger: Ledger = .{};
    _ = ledger.recordCounts(.{ .input_tokens = 10 }, withId(gateway, "gen_1", .unavailable));
    // A retry the provider charged again is a new request with a new id.
    _ = ledger.recordCounts(.{ .input_tokens = 10 }, withId(gateway, "gen_2", .unavailable));
    // Requests with no id can never be told apart, so each counts.
    try std.testing.expectEqual(Ledger.Outcome.added, ledger.recordCounts(.{ .input_tokens = 5 }, gateway).outcome);
    try std.testing.expectEqual(Ledger.Outcome.added, ledger.recordCounts(.{ .input_tokens = 5 }, gateway).outcome);
    // The same id from another provider is another request.
    _ = ledger.recordCounts(.{ .input_tokens = 1 }, withId(.{ .provider = "codex", .billing = .subscription }, "gen_1", .unavailable));
    try std.testing.expectEqual(@as(usize, 2), ledger.rows().len);
    try std.testing.expectEqual(@as(u32, 4), ledger.total(0).requests);
    try std.testing.expectEqual(@as(?u64, 30), ledger.total(0).usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 1), ledger.total(1).requests);
}

test "two charges of $0.004 sum to $0.008 before rounding" {
    var ledger: Ledger = .{};
    _ = ledger.recordCounts(.{}, withId(gateway, "gen_1", .{ .reported = usd("0.004") }));
    _ = ledger.recordCounts(.{}, withId(gateway, "gen_2", .{ .reported = usd("0.004") }));
    try expectAmount("0.008", ledger.total(0).usd);
    // Settled and open requests add the same way.
    _ = ledger.recordCounts(.{}, .{ .provider = "gateway", .billing = .metered, .price = .{ .reported = usd("0.004") } });
    try expectAmount("0.012", ledger.total(0).usd);
}

test "unknown counts stay null, and a count one request reports is kept" {
    var ledger: Ledger = .{};
    _ = ledger.recordCounts(.{}, withId(gateway, "gen_1", .unavailable));
    const empty = ledger.total(0);
    try std.testing.expectEqual(@as(u32, 1), empty.requests);
    inline for (@typeInfo(Usage).@"struct".field_names) |name| try std.testing.expect(@field(empty.usage, name) == null);
    _ = ledger.recordCounts(.{ .output_tokens = 7, .reasoning_tokens = 2 }, withId(gateway, "gen_2", .unavailable));
    const sum = ledger.total(0);
    try std.testing.expectEqual(@as(?u64, 7), sum.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 2), sum.usage.reasoning_tokens);
    try std.testing.expect(sum.usage.input_tokens == null);
    try std.testing.expectEqual(CostStatus.unavailable, sum.costStatus());
}

test "dollars and credits never add" {
    var ledger: Ledger = .{};
    const router: Source = .{ .provider = "router", .billing = .metered };
    _ = ledger.recordCounts(.{}, withId(router, "a", .{ .reported = usd("1.5") }));
    _ = ledger.recordCounts(.{}, withId(router, "b", .{ .reported = .{ .unit = .credits, .value = try decimal.parse("0.42") } }));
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
        for (case.prices) |price| _ = ledger.recordCounts(.{}, .{ .provider = "gateway", .price = price });
        try std.testing.expectEqual(case.status, ledger.total(0).costStatus());
    }
}

test "each provider and billing mode keeps its own row across switches" {
    var ledger: Ledger = .{};
    _ = ledger.recordCounts(.{ .input_tokens = 64_000 }, withId(gateway, "gen_1", .{ .reported = usd("0.95") }));
    _ = ledger.recordCounts(.{ .input_tokens = 12_000 }, withId(.{ .provider = "codex", .billing = .subscription }, "resp_1", .unavailable));
    _ = ledger.recordCounts(.{ .input_tokens = 20_000 }, withId(gateway, "gen_2", .{ .reported = usd("0.29") }));
    // Google's plan and a Gemini key bill differently, so they stay apart.
    _ = ledger.recordCounts(.{ .input_tokens = 3 }, .{ .provider = "google", .billing = .subscription });
    _ = ledger.recordCounts(.{ .input_tokens = 4 }, .{ .provider = "google", .billing = .metered });
    // A later confirmation keeps the billing mode the request began with.
    _ = ledger.recordCounts(.{ .input_tokens = 20_000 }, withId(.{ .provider = "gateway" }, "gen_2", .{ .reported = usd("0.29") }));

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
        _ = ledger.recordCounts(.{ .input_tokens = 1 }, withId(gateway, id, .{ .reported = usd("0.004") }));
    }
    try std.testing.expectEqual(@as(u8, max_open), ledger.open_count);
    try std.testing.expectEqual(@as(u32, 3), ledger.rows()[0].settled.requests);
    const sum = ledger.total(0);
    try std.testing.expectEqual(@as(u32, max_open + 3), sum.requests);
    try std.testing.expectEqual(@as(?u64, max_open + 3), sum.usage.input_tokens);
    try expectAmount("0.076", sum.usd);
    // A request still open is replaced; the newest one is.
    try std.testing.expectEqual(Ledger.Outcome.replaced, ledger.recordCounts(.{ .input_tokens = 1 }, withId(gateway, "gen_18", .{ .reported = usd("0.004") })).outcome);
}

test "a pair past the row limit, a provider name fx would not save, and an unsafe id" {
    var ledger: Ledger = .{};
    var name_buffer: [16]u8 = undefined;
    for (0..max_rows) |index| {
        const name = std.mem.print(&name_buffer, "host{d}", .{index}) catch unreachable;
        try std.testing.expectEqual(Ledger.Outcome.added, ledger.recordCounts(.{ .input_tokens = 1 }, .{ .provider = name }).outcome);
    }
    try std.testing.expectEqual(Ledger.Outcome.unattributed, ledger.recordCounts(.{ .input_tokens = 1 }, .{ .provider = "one-too-many" }).outcome);
    try std.testing.expectEqual(Ledger.Outcome.added, ledger.recordCounts(.{ .input_tokens = 1 }, .{ .provider = "host0" }).outcome);

    var other: Ledger = .{};
    const long_name: [max_provider_bytes + 1]u8 = @splat('p');
    try std.testing.expectEqual(Ledger.Outcome.unattributed, other.recordCounts(.{}, .{ .provider = &long_name }).outcome);
    try std.testing.expectEqual(Ledger.Outcome.unattributed, other.recordCounts(.{}, .{ .provider = "" }).outcome);
    try std.testing.expectEqual(Ledger.Outcome.unattributed, other.recordCounts(.{}, .{ .provider = "gate\x1b[2Jway" }).outcome);
    // An id fx would not save is no id: the request settles at once.
    _ = other.recordCounts(.{ .input_tokens = 1 }, withId(gateway, "gen\nforged", .unavailable));
    _ = other.recordCounts(.{ .input_tokens = 1 }, withId(gateway, "gen\nforged", .unavailable));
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

fn sampleLedger() Ledger {
    var ledger: Ledger = .{};
    _ = ledger.recordCounts(.{ .input_tokens = 64_000, .output_tokens = 2_600, .cache_read_tokens = 50_000, .reasoning_tokens = 900 }, withId(gateway, "gen_1", .{ .reported = usd("0.95") }));
    _ = ledger.recordCounts(.{ .input_tokens = 12_000, .output_tokens = 800 }, withId(.{ .provider = "codex", .billing = .subscription }, "resp_1", .unavailable));
    _ = ledger.recordCounts(.{ .input_tokens = 1 }, .{ .provider = "local" });
    _ = ledger.recordCounts(.{}, withId(gateway, "gen_2", .pending));
    return ledger;
}

test "a saved record reads back as the ledger that wrote it" {
    const alloc = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const saved: Saved = .{ .ledger = sampleLedger() };
    const totals: Usage = .{ .input_tokens = 76_001, .output_tokens = 3_400 };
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
    try std.testing.expectEqual(Ledger.Outcome.replaced, @constCast(ledger).recordCounts(.{}, withId(gateway, "gen_2", .{ .reported = usd("0.29") })).outcome);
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
    const old = try std.json.parseFromSliceLeaky(Usage, a, try encode(a, .{ .input_tokens = 9 }, &saved), .{ .ignore_unknown_fields = true });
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

/// One level past the depth `std.json.Stringify` writes in safe builds.
const past_stringify_depth = 257;
const deep_providers_value = "{\"input_tokens\":3,\"providers\":" ++ @as([past_stringify_depth]u8, @splat('[')) ++ @as([past_stringify_depth]u8, @splat(']')) ++ "}";

test "a providers record nested past the depth Stringify writes is kept byte for byte" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const read = try decode(a, deep_providers_value);
    try std.testing.expect(read == .foreign);
    const written = try encode(a, .{ .input_tokens = 4 }, &read);
    try std.testing.expect(std.mem.endsWith(u8, written, deep_providers_value["{\"input_tokens\":3".len..]));
    try std.testing.expect(try decode(a, written) == .foreign);
}

test "a foreign record keeps its own spacing and escapes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const read = try decode(a, "{ \"provid\\u0065rs\" : {\"v\": 2,\t\"x\":\"\\u00e9\"} , \"input_tokens\":3}");
    try std.testing.expectEqualStrings("{\"v\": 2,\t\"x\":\"\\u00e9\"}", read.foreign);
    try std.testing.expectEqualStrings("-1.5e3", (try decode(a, "{\"providers\":-1.5e3 }")).foreign);
    for ([_][]const u8{ "{\"providers\":null}", "{\"providers\":{\"v\":2},\"providers\":{\"v\":2}}", "{\"providers\":{\"v\":2}} x", "{\"providers\":{\"v\":2}" }) |raw| {
        try std.testing.expect(try decode(a, raw) == .absent);
    }
}

test "a repeated request's newer counts replace its older ones in the ledger and the totals alike" {
    var totals: Usage = .{ .input_tokens = 7 };
    var saved: Saved = .{ .ledger = .{} };
    const first = withId(gateway, "gen_1", .pending);
    try std.testing.expectEqual(Ledger.Outcome.added, recordReply(&totals, &saved, .{ .usage = .{ .input_tokens = 100 }, .source = first }));
    const refined = withId(gateway, "gen_1", .{ .reported = usd("0.01") });
    try std.testing.expectEqual(Ledger.Outcome.replaced, recordReply(&totals, &saved, .{ .usage = .{ .input_tokens = 120, .output_tokens = 25 }, .source = refined }));
    try std.testing.expectEqual(Usage{ .input_tokens = 127, .output_tokens = 25 }, totals);
    try std.testing.expectEqual(Usage{ .input_tokens = 120, .output_tokens = 25 }, saved.ledger.total(0).usage);

    // A confirmation that reports no counts keeps the ones already known.
    try std.testing.expectEqual(Ledger.Outcome.replaced, recordReply(&totals, &saved, .{ .usage = .{}, .source = refined }));
    try std.testing.expectEqual(Usage{ .input_tokens = 127, .output_tokens = 25 }, totals);
    try std.testing.expectEqual(Usage{ .input_tokens = 120, .output_tokens = 25 }, saved.ledger.total(0).usage);

    // A lower count replaces a higher one in both.
    _ = recordReply(&totals, &saved, .{ .usage = .{ .input_tokens = 90 }, .source = refined });
    try std.testing.expectEqual(Usage{ .input_tokens = 97, .output_tokens = 25 }, totals);
    try std.testing.expectEqual(Usage{ .input_tokens = 90, .output_tokens = 25 }, saved.ledger.total(0).usage);
}

fn expectConfirmed(expected: ?[]const u8, totals: Usage, saved: *const Saved) !void {
    const amount = confirmedUsd(totals, saved);
    if (expected) |text| return expectAmount(text, amount);
    try std.testing.expect(amount == null);
}

test "a session's cost is the sum of its reported charges, and the same confirmation twice adds nothing" {
    var totals: Usage = .{};
    var saved: Saved = .{ .ledger = .{} };
    try expectConfirmed(null, totals, &saved);
    _ = recordReply(&totals, &saved, .{ .usage = .{ .input_tokens = 100, .output_tokens = 7 }, .source = withId(gateway, "gen_1", .{ .reported = usd("0.012") }) });
    try expectConfirmed("0.012", totals, &saved);
    _ = recordReply(&totals, &saved, .{ .usage = .{ .input_tokens = 100, .output_tokens = 7 }, .source = withId(gateway, "gen_1", .{ .reported = usd("0.012") }) });
    try expectConfirmed("0.012", totals, &saved);
    // A request with no id counts once each time, and so does its charge.
    _ = recordReply(&totals, &saved, .{ .usage = .{ .input_tokens = 50 }, .source = .{ .provider = "gateway", .billing = .metered, .price = .{ .reported = usd("0.004") } } });
    try expectConfirmed("0.016", totals, &saved);
    // A confirmed zero is a price.
    _ = recordReply(&totals, &saved, .{ .usage = .{ .input_tokens = 1 }, .source = withId(gateway, "gen_2", .{ .reported = usd("0") }) });
    try expectConfirmed("0.016", totals, &saved);
}

test "a session's cost is unknown while any request's charge is, and known again once it is confirmed" {
    var totals: Usage = .{};
    var saved: Saved = .{ .ledger = .{} };
    _ = recordReply(&totals, &saved, .{ .usage = .{ .input_tokens = 100 }, .source = withId(gateway, "gen_1", .{ .reported = usd("0.012") }) });
    const unknown = [_]Price{ .pending, .unavailable, .{ .estimated = usd("0.01") }, .{ .partial = usd("0.01") }, .{ .reported = .{ .unit = .credits, .value = decimal.parse("1") catch unreachable } } };
    for (unknown) |price| {
        var next_totals = totals;
        var next = saved;
        _ = recordReply(&next_totals, &next, .{ .usage = .{ .input_tokens = 10 }, .source = withId(gateway, "gen_2", price) });
        try expectConfirmed(null, next_totals, &next);
        // The gateway's later confirmation of the same request replaces it.
        _ = recordReply(&next_totals, &next, .{ .usage = .{ .input_tokens = 10 }, .source = withId(gateway, "gen_2", .{ .reported = usd("0.002") }) });
        try expectConfirmed("0.014", next_totals, &next);
    }
}

test "a subscription's, an unknown billing mode's, or unattributed usage leaves the cost unknown" {
    const others = [_]Reply{
        .{ .usage = .{ .input_tokens = 10 }, .source = withId(.{ .provider = "codex", .billing = .subscription }, "resp_1", .unavailable) },
        .{ .usage = .{ .input_tokens = 10 }, .source = .{ .provider = "local", .price = .{ .reported = usd("0.001") } } },
        // A cache-warming ping is tied to no request.
        .{ .usage = .{ .cache_read_tokens = 90_000 } },
        .{ .usage = .{ .input_tokens = 10 }, .source = .{ .provider = "", .billing = .metered, .price = .{ .reported = usd("0.001") } } },
    };
    for (others) |other| {
        var totals: Usage = .{};
        var saved: Saved = .{ .ledger = .{} };
        _ = recordReply(&totals, &saved, .{ .usage = .{ .input_tokens = 100 }, .source = withId(gateway, "gen_1", .{ .reported = usd("0.012") }) });
        _ = recordReply(&totals, &saved, other);
        try expectConfirmed(null, totals, &saved);
    }
    // Totals saved before the record, or a record this fx cannot read.
    const absent: Saved = .absent;
    try expectConfirmed(null, .{ .input_tokens = 3 }, &absent);
    const foreign: Saved = .{ .foreign = "{\"v\":2}" };
    try expectConfirmed(null, .{ .input_tokens = 3 }, &foreign);
    var saved: Saved = .{ .ledger = .{} };
    var totals: Usage = .{ .input_tokens = 3 };
    _ = recordReply(&totals, &saved, .{ .usage = .{ .input_tokens = 100 }, .source = withId(gateway, "gen_1", .{ .reported = usd("0.012") }) });
    try expectConfirmed(null, totals, &saved);
}

test "over random replies, the cost is known exactly when every request's newest charge is a reported metered USD one, and is their sum" {
    const Model = struct {
        const ids = [_][]const u8{ "gen_0", "gen_1", "gen_2", "gen_3", "gen_4", "gen_5" };
        const providers = [_][]const u8{ "gateway", "codex" };
        /// Per provider and id: the billing it was first recorded under,
        /// and its newest price.
        const Slot = struct { seen: bool = false, billing: ?Billing = null, price: Price = .unavailable };
        slots: [providers.len][ids.len]Slot = @splat(@splat(.{})),
        /// Requests with no id, which each count once.
        unnamed_unknown: bool = false,
        unnamed_usd: Decimal = .{},
        unnamed: u32 = 0,
        /// Counts that no ledger row holds.
        unattributed: bool = false,

        fn cost(self: *const @This()) ?Decimal {
            if (self.unattributed or self.unnamed_unknown) return null;
            var sum = self.unnamed_usd;
            var requests = self.unnamed;
            for (self.slots) |row| for (row) |slot| {
                if (!slot.seen) continue;
                requests += 1;
                if (slot.billing != .metered) return null;
                switch (slot.price) {
                    .reported => |amount| if (amount.unit == .usd) {
                        sum = sum.plus(amount.value);
                    } else return null,
                    else => return null,
                }
            };
            return if (requests == 0) null else sum;
        }
    };

    var prng = std.Random.DefaultPrng.init(0x5e55_1017);
    const random = prng.random();
    for (0..400) |_| {
        var totals: Usage = .{};
        var saved: Saved = .{ .ledger = .{} };
        var model: Model = .{};
        for (0..random.intRangeAtMost(usize, 1, 24)) |_| {
            const counts: Usage = .{
                .input_tokens = if (random.boolean()) random.intRangeAtMost(u64, 0, 5000) else null,
                .output_tokens = if (random.boolean()) random.intRangeAtMost(u64, 0, 500) else null,
            };
            const amount: Amount = .{ .unit = if (random.uintLessThan(u8, 8) == 0) .credits else .usd, .value = .{ .pico = random.intRangeAtMost(u128, 0, 50_000_000_000) } };
            const price: Price = switch (random.uintLessThan(u8, 8)) {
                0 => .pending,
                1 => .unavailable,
                2 => .{ .estimated = amount },
                else => .{ .reported = amount },
            };
            const billing: ?Billing = switch (random.uintLessThan(u8, 10)) {
                0 => .subscription,
                1 => null,
                else => .metered,
            };
            const provider_index = if (random.uintLessThan(u8, 6) == 0) @as(usize, 1) else 0;
            const kind = random.uintLessThan(u8, 12);
            const reply: Reply = if (kind == 0)
                // A cache-warming ping.
                .{ .usage = counts }
            else if (kind == 1)
                .{ .usage = counts, .source = .{ .provider = Model.providers[provider_index], .billing = billing, .price = price } }
            else blk: {
                const id_index = random.uintLessThan(usize, Model.ids.len);
                break :blk .{ .usage = counts, .source = .{ .provider = Model.providers[provider_index], .billing = billing, .request_id = Model.ids[id_index], .price = price } };
            };
            _ = recordReply(&totals, &saved, reply);

            if (reply.source) |source| {
                if (source.request_id) |id| {
                    const index = for (Model.ids, 0..) |known, at| {
                        if (std.mem.eql(u8, known, id)) break at;
                    } else unreachable;
                    const slot = &model.slots[provider_index][index];
                    if (!slot.seen) slot.* = .{ .seen = true, .billing = source.billing };
                    slot.price = source.price;
                } else {
                    model.unnamed += 1;
                    switch (source.price) {
                        .reported => |reported| if (reported.unit == .usd and source.billing == .metered) {
                            model.unnamed_usd = model.unnamed_usd.plus(reported.value);
                        } else {
                            model.unnamed_unknown = true;
                        },
                        else => model.unnamed_unknown = true,
                    }
                }
            } else if (!std.meta.eql(counts, Usage{})) {
                model.unattributed = true;
            }

            const expected = model.cost();
            const actual = confirmedUsd(totals, &saved);
            try std.testing.expectEqual(expected == null, actual == null);
            if (expected) |value| try std.testing.expectEqual(value.pico, actual.?.pico);
        }
    }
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
            deep_providers_value,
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
