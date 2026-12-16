//! Runs the real Gemini reply reader (`consume_stream` in
//! src/gateway/gemini_interactions_protocol.zig), the session's usage record
//! (src/core/session_usage/session_usage.zig, saved and read back as a resume
//! does), the 429 reading of both Gemini transports (`classifyHttpFailure`
//! and `recordKeyTier` in src/gateway/google_gemini.zig, with
//! src/gateway/gemini_errors.zig and src/core/auth/gemini_key_tier.zig), and
//! the `/usage` mapping (`SignIns.connections` in src/core/app/usage_host.zig)
//! for walk.ts, one operation per stdin line, along
//! tests/tla/gemini_usage/GeminiUsage.tla:
//!
//!   switch <k1|k2|plan>              use another credential
//!   reply <tokens> <none|amount> <n> a reply with Google's token count; on
//!                                    the plan, `amount` hands the record a
//!                                    price, as a defect upstream would
//!   refuse <free_tier|not_free|none> a 429 whose quota ids name the free
//!                                    tier, a paid quota, or none
//!   tier                             Google moves a key between tiers; fx
//!                                    sees nothing
//!   restart                          a new process resumes the session
//!   reset                            a new session in a new process
//!
//! `experimental.provider_usage` comes from `$HOME/.fx/settings.json`, as in
//! fx. After each operation the lab prints one JSON line: whether `/usage`
//! shows the free-tier label for the credential in use, and the Gemini key
//! and plan rows of the record, each `[requests, tokens, cost status,
//! thousandths of a dollar]`.
//!
//! walk.ts copies this file into a staged copy of `src/` as
//! `gemini_usage_lab_root.zig` and builds it with build.zig's
//! `gemini-usage-lab` step, so its imports are relative to `src/`.

const std = @import("std");
const io_mod = @import("core/shared/io.zig");
const types = @import("core/shared/types.zig");
const stream_provider = @import("core/agent/stream_provider.zig");
const gemini_key_tier = @import("core/auth/gemini_key_tier.zig");
const google_gemini = @import("gateway/google_gemini.zig");
const gemini_interactions_protocol = @import("gateway/gemini_interactions_protocol.zig");
const usage_host = @import("core/app/usage_host.zig");
const usage = @import("usage/usage.zig");
const su = @import("core/session_usage/session_usage.zig");

const Credential = enum { k1, k2, plan };
const Evidence = enum { free_tier, not_free, none };

const keys = std.EnumArray(Credential, []const u8).init(.{
    .k1 = "AIza-lab-key-one",
    .k2 = "AIza-lab-key-two",
    .plan = "ya29.lab-plan-token",
});

/// The model's `Amount`: $0.007.
const handed_in_price: su.Price = .{ .reported = .{ .unit = .usd, .value = .{ .pico = 7_000_000_000 } } };

const Lab = struct {
    arena: std.heap.ArenaAllocator,
    cred: Credential = .k1,
    totals: su.Usage = .{},
    saved: su.Saved = .{ .ledger = .{} },

    fn a(self: *Lab) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn source(self: *const Lab) types.CredentialSource {
        return if (self.cred == .plan) .google_subscription else .gemini_api_key;
    }

    /// Google's stream for one reply, with its token count and no price.
    fn reply(self: *Lab, tokens: u64, input: []const u8, n: u64) !void {
        const wire = try self.a().print(
            \\data: {{"event_type":"interaction.created","interaction":{{"id":"int_{d}","status":"in_progress"}}}}
            \\
            \\data: {{"event_type":"step.start","index":0,"step":{{"type":"model_output"}}}}
            \\
            \\data: {{"event_type":"step.delta","index":0,"delta":{{"type":"text","text":"hi"}}}}
            \\
            \\data: {{"event_type":"step.stop","index":0}}
            \\
            \\data: {{"event_type":"interaction.completed","interaction":{{"id":"int_{d}","status":"completed","usage":{{"total_input_tokens":{d}}}}}}}
            \\
            \\data: [DONE]
            \\
            \\
        , .{ n, n, tokens });
        var reader = std.Io.Reader.fixed(wire);
        const cancelled = std.atomic.Value(bool).init(false);
        const request: stream_provider.RequestData = .{
            .model = "gemini-4-hydrogen",
            .instructions = &.{},
            .messages = &.{.{ .role = .user, .content = "hi" }},
            .tool_choice = .auto,
            .provider_options = .{},
        };
        const result = try gemini_interactions_protocol.consume_stream(self.a(), &reader, request, .{}, null, &cancelled, null);
        const completion = switch (result) {
            .completed => |done| done.completion,
            else => return error.ReplyFailed,
        };
        var receipt: su.Receipt = .init(completion.usage, completion.price, completion.generation_id);
        if (std.mem.eql(u8, input, "amount")) receipt.price = handed_in_price;
        // `recordReply` in src/core/agent/runtime/orchestrator.zig.
        _ = su.recordReply(&self.totals, &self.saved, receipt.reply("google", types.billingOf(self.source())));
    }

    /// A 429 as Google sends it, a list that holds the error, read as both
    /// Gemini transports read it.
    fn refuse(self: *Lab, evidence: Evidence) !void {
        const violations: []const u8 = switch (evidence) {
            .free_tier => ",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.QuotaFailure\",\"violations\":[{\"quotaId\":\"GenerateRequestsPerDayPerProjectPerModel-FreeTier\",\"quotaValue\":\"20\"}]}]",
            .not_free => ",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.QuotaFailure\",\"violations\":[{\"quotaId\":\"GenerateRequestsPerMinutePerProjectPerModel\",\"quotaValue\":\"2000\"}]}]",
            .none => "",
        };
        const body = try self.a().print("[{{\"error\":{{\"code\":429,\"message\":\"Resource has been exhausted (e.g. check quota).\",\"status\":\"RESOURCE_EXHAUSTED\"{s}}}}}]\n", .{violations});
        const route: google_gemini.Route = if (self.cred == .plan) .plan else .api_key;
        const secret = keys.get(self.cred);
        const plan = try google_gemini.classifyHttpFailure(self.a(), route, .too_many_requests, body, null, secret);
        google_gemini.recordKeyTier(plan, secret);
    }

    /// A new process: no mark, and the session read back from its saved value.
    fn restart(self: *Lab) !void {
        gemini_key_tier.clear();
        const saved = try su.encode(self.a(), self.totals, &self.saved);
        self.saved = try su.decode(self.a(), saved);
    }

    fn label(self: *Lab) !bool {
        const token = try self.a().dupe(u8, keys.get(self.cred));
        return usage_host.unavailableWith(.{ .token = token, .source = self.source() }) == .google_api_key_free_tier;
    }

    fn write(self: *Lab, out: *std.Io.Writer) !void {
        try out.print("{{\"label\":{},\"key\":", .{try self.label()});
        try writeRow(out, self.row(.metered));
        try out.writeAll(",\"plan\":");
        try writeRow(out, self.row(.subscription));
        try out.writeAll("}\n");
    }

    fn row(self: *Lab, billing: su.Billing) ?su.Tally {
        const ledger = switch (self.saved) {
            .ledger => |*ledger| ledger,
            else => return null,
        };
        for (ledger.rows(), 0..) |*r, at| {
            if (r.billing == billing and std.mem.eql(u8, r.provider(), "google")) return ledger.total(at);
        }
        return null;
    }
};

fn writeRow(out: *std.Io.Writer, tally: ?su.Tally) !void {
    const sum = tally orelse return out.writeAll("[0,0,\"none\",0]");
    const thousandths: u128 = if (sum.usd) |usd| usd.pico / 1_000_000_000 else 0;
    try out.print("[{d},{d},\"{t}\",{d}]", .{ sum.requests, sum.usage.input_tokens orelse 0, sum.costStatus(), thousandths });
}

fn word(words: *std.mem.TokenIterator(u8, .scalar)) ![]const u8 {
    return words.next() orelse error.MissingArgument;
}

pub fn main(init: std.process.Init) !void {
    io_mod.setIo(init.io);
    io_mod.setEnvironMap(init.environ_map);
    var lab: Lab = .{ .arena = .init(std.heap.page_allocator) };

    var in_buffer: [4096]u8 = undefined;
    var in = std.Io.File.stdin().reader(init.io, &in_buffer);
    var out_buffer: [64 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buffer);
    while (try in.interface.takeDelimiter('\n')) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const op = words.next() orelse continue;
        if (std.mem.eql(u8, op, "reset")) {
            lab.arena.deinit();
            lab = .{ .arena = .init(std.heap.page_allocator) };
            gemini_key_tier.clear();
        } else if (std.mem.eql(u8, op, "switch")) {
            lab.cred = std.meta.stringToEnum(Credential, try word(&words)) orelse return error.UnknownCredential;
        } else if (std.mem.eql(u8, op, "reply")) {
            const tokens = try std.fmt.parseInt(u64, try word(&words), 10);
            const input = try word(&words);
            const n = try std.fmt.parseInt(u64, try word(&words), 10);
            try lab.reply(tokens, input, n);
        } else if (std.mem.eql(u8, op, "refuse")) {
            try lab.refuse(std.meta.stringToEnum(Evidence, try word(&words)) orelse return error.UnknownEvidence);
        } else if (std.mem.eql(u8, op, "restart")) {
            try lab.restart();
        } else if (!std.mem.eql(u8, op, "tier")) {
            return error.UnknownOperation;
        }
        try lab.write(&out.interface);
    }
    try out.interface.flush();
}
