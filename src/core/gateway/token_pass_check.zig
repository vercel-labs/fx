//! Finds out whether the team of the AI Gateway credential has Token Pass.
//! When a session starts, fx takes the answer it saved for the team, then
//! asks the credits endpoint in the background, as `/credits` does, and
//! saves the new answer. A team with Token Pass starts a new session on the
//! Token Pass default model when nothing else chose the model. Without a
//! saved answer, what depends on the answer waits up to
//! `first_prompt_wait_ms` after the check starts: in the app and `fx ask`,
//! the first prompt only when nothing already chose a model; in ACP, a new
//! session when nothing chose a model and any prompt (so side calls, such as
//! the title, know the team).
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const credentials = @import("../auth/credentials.zig");
const jwt_claims = @import("../auth/jwt_claims.zig");
const secret = @import("../auth/secret.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const gateway_provider = @import("gateway_provider.zig");
const output_contracts = @import("../output/output_contracts.zig");
const token_pass = @import("token_pass.zig");
const token_pass_memory = @import("token_pass_memory.zig");
const token_pass_team = @import("token_pass_team.zig");
const model_catalog = @import("model_catalog.zig");
const config_runtime = @import("../config/config_runtime.zig");
const credits_lookup = @import("credits_lookup.zig");

const Allocator = std.mem.Allocator;

/// How long after a check starts a new session or its first prompt waits
/// for an answer fx has not saved before.
pub const first_prompt_wait_ms: i64 = 2_000;

const Identity = [token_pass.identity_len]u8;

/// How the check names a credential's team: `asked` for this run, and
/// `saved_as` for the saved answer, when fx keeps one for the credential.
pub const Named = struct {
    asked: Identity,
    saved_as: ?Identity,
};

/// The name of the credential's team, or null when fx does not check it:
/// a credential that is not for AI Gateway, or one a host manages.
pub fn name(alloc: Allocator, source: credentials.Source, api_key: ?[]const u8, account: ?[]const u8, team: ?[]const u8) ?Named {
    var named: Named = .{ .asked = undefined, .saved_as = null };
    switch (source) {
        .fx_login => if (account) |id| {
            _ = token_pass.identity(&named.asked, .login, id, team);
            named.saved_as = named.asked;
        } else {
            _ = token_pass.identity(&named.asked, .session_token, "", team);
        },
        .ai_gateway_api_key, .stored_key => {
            const key = api_key orelse return null;
            _ = token_pass.identity(&named.asked, .api_key, key, team);
            named.saved_as = named.asked;
        },
        .vercel_oidc_token => {
            const subject = if (api_key) |token| oidcSubject(alloc, token) else null;
            defer if (subject) |value| alloc.free(value);
            if (subject) |value| {
                _ = token_pass.identity(&named.asked, .oidc, value, team);
                named.saved_as = named.asked;
            } else {
                _ = token_pass.identity(&named.asked, .session_token, "", team);
            }
        },
        .chatgpt_subscription, .grok_subscription, .gemini_api_key, .google_subscription, .host_managed, .configured => return null,
    }
    return named;
}

/// The longest OIDC token whose claims fx reads to name its team.
const max_oidc_token_bytes: usize = 16 * 1024;

/// The team and project a Vercel OIDC token names in its `owner_id` and
/// `project_id` claims, joined by a zero byte, or null when the token is not
/// a JWT with both. The claims stay the same as the token renews. fx uses
/// them only to name the saved answer, so it does not check the signature.
/// Caller owns the result.
fn oidcSubject(alloc: Allocator, token: []const u8) ?[]u8 {
    if (token.len > max_oidc_token_bytes) return null;
    var wiping: secret.Wiping = .init(alloc);
    var parsed = jwt_claims.parse(&wiping, token) catch return null;
    defer parsed.deinit();
    const owner = claimString(parsed.value.object, "owner_id") orelse return null;
    const project = claimString(parsed.value.object, "project_id") orelse return null;
    return fmt_rt.allocPrint(alloc, "{s}\x00{s}", .{ owner, project }) catch null;
}

fn claimString(claims: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = claims.get(key) orelse return null;
    if (value != .string or value.string.len == 0) return null;
    return value.string;
}

/// What a credits reply says about the team's Token Pass, or null when it
/// says nothing or the request failed.
pub fn answerOf(snapshot: output_contracts.CreditsSnapshot) ?token_pass.Answer {
    if (snapshot.err_message != null) return null;
    if (snapshot.token_pass != null) return .has_pass;
    if (snapshot.no_token_pass) return .no_pass;
    return null;
}

/// The Token Pass credit a credits reply names, borrowed from `snapshot`;
/// empty when there is no reply or it names none.
pub fn creditOf(snapshot: ?output_contracts.CreditsSnapshot) token_pass.Credit {
    const reply = snapshot orelse return .{};
    if (reply.err_message != null) return .{};
    const credit = reply.token_pass orelse return .{};
    return .{ .remaining = credit.remaining, .resets_at = credit.resets_at };
}

/// Whether a check may save the answer it gets, or only read the saved one.
const SavedAnswerUse = enum { read_and_save, read_only };

/// For `fx ask` and ACP: the answer saved for the team, refreshed by a
/// credits check that runs while the session works. Without a saved answer,
/// what depends on it waits for the check with `awaitAnswer`, as the first
/// prompt in the app does.
pub const Check = struct {
    lookup: credits_lookup.Lookup = .{},
    named: Named,
    home: ?[]const u8,
    /// Whether a fresh answer is saved in `home`. A run that must leave no
    /// durable state, such as `fx ask --no-save`, reads the saved answer only.
    use: SavedAnswerUse = .read_and_save,
    has_pass: bool = false,
    /// Whether the credits check answered in this run.
    answered: bool = false,
    had_saved: bool = false,
    /// On the awake clock.
    started_ms: ?i64 = null,
    /// Guards the lookup and the answer after `begin`: ACP's prompt thread
    /// waits for the answer while its reader takes it for other requests.
    mutex: std.Io.Mutex = .init,
    /// The threads that wait on the lookup without the lock
    /// (`awaitFinishUnlocked`).
    waiters: u32 = 0,

    /// Starts from the saved answer and never waits. Runs before any other
    /// thread uses the check.
    pub fn begin(
        self: *Check,
        alloc: Allocator,
        provider: gateway_provider.CreditsProvider,
        input: gateway_provider.CreditsLookupInput,
    ) void {
        const saved: ?token_pass.Answer = if (self.home) |dir| if (self.named.saved_as) |id| token_pass_memory.load(alloc, dir, &id) else null else null;
        self.had_saved = saved != null;
        self.has_pass = saved == .has_pass;
        token_pass_team.publishAnswer(saved, false);
        if (comptime builtin.single_threaded) return;
        // A login that is due for renewal has no token yet; the saved answer
        // stands, and the next run asks.
        if (input.credential == null) {
            debug_trace.logf("token_pass", "check skipped reason=no_token saved={s}", .{answerLabel(saved)});
            return;
        }
        _ = self.lookup.start(provider, input, null, 0) catch |err| {
            debug_trace.logf("token_pass", "check start failed err={s}", .{@errorName(err)});
            return;
        };
        self.started_ms = io_mod.awakeMilliTimestamp();
        debug_trace.logf("token_pass", "check started saved={s}", .{answerLabel(saved)});
    }

    const PendingEffects = struct {
        poll_logged: bool = false,
        poll_answer: ?token_pass.Answer = null,
        catalog_answered: bool = false,
        save_answer: ?token_pass.Answer = null,

        fn merge(self: *PendingEffects, other: PendingEffects) void {
            if (other.save_answer) |answer| self.save_answer = answer;
            if (other.poll_logged) {
                self.poll_logged = true;
                self.poll_answer = other.poll_answer;
            }
            if (other.catalog_answered) self.catalog_answered = true;
        }

        fn flush(self: PendingEffects, check: *const Check, alloc: Allocator) void {
            if (self.save_answer) |answer| check.keepAnswer(alloc, answer);
            // Logged once the answer is saved, so a reader of the trace finds
            // the file current.
            if (self.poll_logged) {
                debug_trace.logf("token_pass", "check answered answer={s}", .{answerLabel(self.poll_answer)});
            }
            if (self.catalog_answered) {
                debug_trace.logf("token_pass", "check answered answer=has_pass source={s}", .{token_pass_team.catalog_source});
            }
        }
    };

    const TakeOutcome = struct {
        wait_ms: i64,
        effects: PendingEffects,
    };

    /// Waits while fx knows nothing of the team (`requestWaitMs`), or until
    /// `cancel` is set. The lookup wakes the wait when it finishes, and
    /// `wakeWaiter` once `cancel` is set.
    pub fn awaitAnswer(self: *Check, alloc: Allocator, cancel: ?*const std.atomic.Value(bool)) void {
        var effects: PendingEffects = .{};
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            // Read before each look at the answer and the cancel flag, so a
            // wake after the look ends the wait that follows it.
            var seen = self.lookup.wakeCount();
            var taken = self.takeAnswerLocked();
            effects.merge(taken.effects);
            if (taken.wait_ms > 0) {
                debug_trace.logf("token_pass", "check wait started", .{});
                var cancelled = false;
                while (taken.wait_ms > 0) {
                    if (cancel) |flag| if (flag.load(.seq_cst)) {
                        debug_trace.logf("token_pass", "check wait stopped reason=cancelled", .{});
                        cancelled = true;
                        break;
                    };
                    self.awaitFinishUnlocked(seen, taken.wait_ms) catch |err| switch (err) {
                        error.Canceled => {
                            debug_trace.logf("token_pass", "check wait stopped reason=cancelled", .{});
                            cancelled = true;
                            break;
                        },
                    };
                    seen = self.lookup.wakeCount();
                    taken = self.takeAnswerLocked();
                    effects.merge(taken.effects);
                }
                if (!cancelled and self.lookup.task != null) {
                    debug_trace.logf("token_pass", "check wait ended without an answer wait_ms={d}", .{first_prompt_wait_ms});
                }
            }
        }
        effects.flush(self, alloc);
    }

    /// Ends a wait in `awaitAnswer` at once, so it looks at its cancel flag
    /// again. Call it after setting that flag.
    pub fn wakeWaiter(self: *Check) void {
        // The lock keeps the lookup's task, which the wait sleeps on, from
        // being taken and freed meanwhile.
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.lookup.wake();
    }

    /// Waits up to `wait_ms` for the lookup without the lock, so another
    /// thread takes the answer meanwhile. The lookup's task, whose wake
    /// count this waits on, stays until the wait ends (`waiters`).
    fn awaitFinishUnlocked(self: *Check, seen: u32, wait_ms: i64) std.Io.Cancelable!void {
        self.waiters += 1;
        self.mutex.unlock(io_mod.getIo());
        defer {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.waiters -= 1;
        }
        try self.lookup.awaitFinish(seen, wait_ms);
    }

    fn takeAnswerLocked(self: *Check) TakeOutcome {
        var effects = self.pollLocked();
        effects.merge(self.observeCatalogLocked());
        return .{
            .wait_ms = self.requestWaitMs(self.lookup.task != null, io_mod.awakeMilliTimestamp()),
            .effects = effects,
        };
    }

    pub fn takeAnswer(self: *Check, alloc: Allocator) void {
        const effects = blk: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            break :blk self.takeAnswerLocked().effects;
        };
        effects.flush(self, alloc);
    }

    pub fn hasPass(self: *Check) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.has_pass;
    }

    fn requestWaitMs(self: *const Check, running: bool, now_ms: i64) i64 {
        if (!running or self.had_saved or self.answered or self.has_pass) return 0;
        return firstWaitLeftMs(self.started_ms, now_ms);
    }

    fn pollLocked(self: *Check) PendingEffects {
        // A waiter takes the answer once it wakes; taking it frees the task
        // it waits on.
        if (self.waiters > 0) return .{};
        var result = self.lookup.take() orelse return .{};
        defer result.deinit();
        const answer = answerOf(result.snapshot);
        if (answer) |fresh| {
            self.has_pass = fresh == .has_pass;
            self.answered = true;
            token_pass_team.publishAnswer(fresh, true);
        }
        return .{
            .poll_logged = true,
            .poll_answer = answer,
            .save_answer = answer,
        };
    }

    /// Takes the catalog's Token Pass marks as the team's answer while AI
    /// Gateway has given none in this run (`token_pass_team.catalogAnswers`),
    /// and saves it when the check saves answers (`use`). Returns true when
    /// it changed what fx knows.
    pub fn observeCatalog(self: *Check, alloc: Allocator) bool {
        const effects = blk: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            break :blk self.observeCatalogLocked();
        };
        effects.flush(self, alloc);
        return effects.catalog_answered;
    }

    fn observeCatalogLocked(self: *Check) PendingEffects {
        if (self.has_pass or !token_pass_team.catalogAnswers()) return .{};
        self.has_pass = true;
        token_pass_team.publishAnswer(.has_pass, false);
        return .{
            .catalog_answered = true,
            .save_answer = .has_pass,
        };
    }

    /// Saves `answer` for the team, unless the run saves nothing.
    fn keepAnswer(self: *const Check, alloc: Allocator, answer: token_pass.Answer) void {
        if (self.use == .read_only) return;
        const dir = self.home orelse return;
        const id = self.named.saved_as orelse return;
        saveAnswer(alloc, dir, &id, answer);
    }

    /// Takes an answer that has arrived, then stops the check. `reason`
    /// names why, for the trace, when the check had not answered.
    pub fn finish(self: *Check, alloc: Allocator, reason: []const u8) void {
        const effects = blk: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            // The caller ends every thread that waits on the check first.
            std.debug.assert(self.waiters == 0);
            var pending = self.pollLocked();
            pending.merge(self.observeCatalogLocked());
            if (self.lookup.task != null) debug_trace.logf("token_pass", "check dropped reason={s}", .{reason});
            self.lookup.deinit();
            break :blk pending;
        };
        effects.flush(self, alloc);
    }
};

/// The wait counts from the check's start, not from the request, so later
/// requests never wait longer than the first.
fn firstWaitLeftMs(started_ms: ?i64, now_ms: i64) i64 {
    const started = started_ms orelse return 0;
    return @max(0, started + first_prompt_wait_ms - now_ms);
}

/// Forgets the Token Pass answer saved for a credential that was signed out
/// or deleted, by the name `name` gives it, and no other credential's. An fx
/// login that names no account, such as one moved from the old record, has
/// no saved answer, so its sign-out forgets nothing.
pub fn forgetSignedOut(
    alloc: Allocator,
    home: []const u8,
    source: credentials.Source,
    api_key: ?[]const u8,
    account: ?[]const u8,
    team: ?[]const u8,
) void {
    const named = name(alloc, source, api_key, account, team) orelse return;
    const id = named.saved_as orelse return;
    token_pass_memory.forget(alloc, home, &id) catch |err| {
        debug_trace.logf("token_pass", "saved answer not forgotten err={s}", .{@errorName(err)});
    };
}

pub fn saveAnswer(alloc: Allocator, home: []const u8, id: []const u8, answer: token_pass.Answer) void {
    token_pass_memory.save(alloc, home, id, answer) catch |err| {
        debug_trace.logf("token_pass", "saved answer not written err={s}", .{@errorName(err)});
    };
}

pub fn answerLabel(answer: ?token_pass.Answer) []const u8 {
    return if (answer) |value| @tagName(value) else "none";
}

/// Owned `std.Io` background saver for the TUI so the main input/render thread
/// never waits on `token-pass.lock` (R2.1, R3.9). Queued saves run in order on
/// one task; repeated updates for the same `(home, id)` merge in place while
/// distinct teams stay separate so neither answer is lost.
pub const BackgroundSaver = struct {
    const PendingSave = struct {
        home: []u8,
        id: Identity,
        answer: token_pass.Answer,
        log_check_answered: bool,
    };

    const Worker = struct {
        mutex: std.Io.Mutex = .init,
        queue: std.ArrayList(PendingSave) = .empty,
        running: bool = false,
        group: std.Io.Group = .init,

        fn run(self: *Worker) void {
            const alloc = std.heap.c_allocator;
            while (true) {
                const item: PendingSave = blk: {
                    self.mutex.lockUncancelable(io_mod.getIo());
                    defer self.mutex.unlock(io_mod.getIo());
                    if (self.queue.items.len == 0) {
                        self.running = false;
                        return;
                    }
                    break :blk self.queue.orderedRemove(0);
                };
                defer alloc.free(item.home);
                saveAnswer(alloc, item.home, &item.id, item.answer);
                if (item.log_check_answered) {
                    debug_trace.logf("token_pass", "check answered answer={s}", .{answerLabel(item.answer)});
                }
            }
        }

        fn clearQueueLocked(self: *Worker) void {
            const alloc = std.heap.c_allocator;
            for (self.queue.items) |item| alloc.free(item.home);
            self.queue.clearRetainingCapacity();
        }
    };

    worker: ?*Worker = null,

    /// Enqueues a Token Pass answer save without blocking on file I/O. Returns
    /// true when the background worker will emit `check answered answer=...`
    /// once the save completes (only when `log_check_answered` is true and the
    /// task was scheduled).
    pub fn enqueue(
        self: *BackgroundSaver,
        home: []const u8,
        id: Identity,
        answer: token_pass.Answer,
        log_check_answered: bool,
    ) bool {
        if (comptime builtin.single_threaded) {
            saveAnswer(std.heap.c_allocator, home, &id, answer);
            return false;
        }
        const alloc = std.heap.c_allocator;
        const worker = self.worker orelse blk: {
            const created = alloc.create(Worker) catch |err| {
                debug_trace.logf("token_pass", "saved answer not queued err={s}", .{@errorName(err)});
                return false;
            };
            created.* = .{};
            self.worker = created;
            break :blk created;
        };

        var start_worker = false;
        {
            worker.mutex.lockUncancelable(io_mod.getIo());
            defer worker.mutex.unlock(io_mod.getIo());
            var merged = false;
            for (worker.queue.items) |*entry| {
                if (std.mem.eql(u8, &entry.id, &id) and std.mem.eql(u8, entry.home, home)) {
                    entry.answer = answer;
                    entry.log_check_answered = entry.log_check_answered or log_check_answered;
                    merged = true;
                    break;
                }
            }
            if (!merged) {
                const owned_home = alloc.dupe(u8, home) catch |err| {
                    debug_trace.logf("token_pass", "saved answer not queued err={s}", .{@errorName(err)});
                    return false;
                };
                worker.queue.append(alloc, .{
                    .home = owned_home,
                    .id = id,
                    .answer = answer,
                    .log_check_answered = log_check_answered,
                }) catch |err| {
                    alloc.free(owned_home);
                    debug_trace.logf("token_pass", "saved answer not queued err={s}", .{@errorName(err)});
                    return false;
                };
            }
            if (!worker.running) {
                worker.running = true;
                start_worker = true;
            }
        }
        if (start_worker) {
            worker.group.concurrent(io_mod.getIo(), Worker.run, .{worker}) catch |err| {
                debug_trace.logf("token_pass", "saved answer worker start failed err={s}", .{@errorName(err)});
                worker.mutex.lockUncancelable(io_mod.getIo());
                worker.running = false;
                worker.clearQueueLocked();
                worker.mutex.unlock(io_mod.getIo());
                return false;
            };
        }
        return log_check_answered;
    }

    /// Waits for any running background saves to complete. Test only.
    pub fn flushForTest(self: *BackgroundSaver) void {
        if (!builtin.is_test) @compileError("flushForTest is for tests");
        if (self.worker) |worker| {
            worker.group.await(io_mod.getIo()) catch {};
        }
    }

    /// Awaits any in-flight save and frees the worker cleanly (R3.9).
    pub fn deinit(self: *BackgroundSaver) void {
        if (self.worker) |worker| {
            worker.group.await(io_mod.getIo()) catch {};
            worker.mutex.lockUncancelable(io_mod.getIo());
            worker.clearQueueLocked();
            worker.queue.deinit(std.heap.c_allocator);
            worker.mutex.unlock(io_mod.getIo());
            std.heap.c_allocator.destroy(worker);
            self.worker = null;
        }
    }
};

/// The interactive app's check: one at a time, once per credential and team.
pub const State = struct {
    lookup: credits_lookup.Lookup = .{},
    saver: BackgroundSaver = .{},
    /// The credential and team the last check asked about.
    asked: ?Identity = null,
    /// Where the running check's answer is saved, when fx keeps one.
    saved_as: ?Identity = null,
    /// The latest answer for that team: the saved one, then the check's.
    answer: ?token_pass.Answer = null,
    /// When the running check started, on the awake clock.
    started_ms: ?i64 = null,
    /// Whether fx had a saved answer when the running check started.
    had_saved: bool = false,
    /// Whether this run's start model is decided. Once the first check
    /// answers or the first prompt goes out, fx no longer changes the model.
    start_settled: bool = false,
    /// Whether AI Gateway or the catalog's marks answered for the team in
    /// this run. A saved answer alone does not count.
    heard: bool = false,
    /// Whether fx itself put the session on the Token Pass default.
    fx_moved_to_default: bool = false,
    /// Whether this run's transcript says Token Pass is active.
    default_noted: bool = false,
    /// What AI Gateway said in this run of the team's Token Pass credit; the
    /// start notice says when it is used up.
    credit: token_pass.CreditStatus = .{},
    /// Where `main_agent`'s own start model came from (`startup.model_source`).
    start_model_source: config_runtime.ModelSource = .compiled_default,

    pub fn deinit(self: *State) void {
        self.lookup.deinit();
        self.saver.deinit();
    }

    /// Ends this run's start-model decision: once the user chooses a model,
    /// fx no longer changes it, whatever the check answers later.
    pub fn settle(self: *State, reason: []const u8) void {
        // A model the user chose never gets the Token Pass line.
        self.fx_moved_to_default = false;
        if (self.start_settled) return;
        self.start_settled = true;
        debug_trace.logf("token_pass", "start model settled reason={s}", .{reason});
    }

    /// Whether the transcript can now say Token Pass is active: fx moved the
    /// session to the Token Pass default, the session still runs it, and an
    /// answer from this run, not only a saved one, says the team has a pass
    /// after the check has finished. Written once per run.
    pub fn shouldNoteDefault(self: *const State, check_running: bool, status_active: bool, model_is_default: bool) bool {
        return !self.default_noted and !check_running and self.heard and status_active and
            self.fx_moved_to_default and model_is_default;
    }

    /// Whether the session's first prompt waits for the running check: only
    /// while fx knows nothing of the team, from a saved answer or from AI
    /// Gateway, such as a catalog that marks Token Pass models.
    pub fn holdsFirstPrompt(self: *const State, now_ms: i64) bool {
        if (self.start_settled or self.had_saved or self.answer != null) return false;
        return firstWaitLeftMs(self.started_ms, now_ms) > 0;
    }
};

pub const Readiness = enum { pending, current };

test "token pass check: a credential is named without its secret, and saved only when it lasts" {
    const alloc = std.testing.allocator;
    const login = name(alloc, .fx_login, "token-that-renews", "account_example", "example-team").?;
    try std.testing.expect(login.saved_as != null);
    const renewed = name(alloc, .fx_login, "renewed-token", "account_example", "example-team").?;
    try std.testing.expectEqualSlices(u8, &login.asked, &renewed.asked);

    const key = name(alloc, .ai_gateway_api_key, "vck_example", null, null).?;
    try std.testing.expect(key.saved_as != null);
    try std.testing.expectEqualSlices(u8, &key.asked, &name(alloc, .stored_key, "vck_example", null, null).?.asked);
    try std.testing.expect(!std.mem.eql(u8, &key.asked, &name(alloc, .ai_gateway_api_key, "vck_other", null, null).?.asked));

    // An OIDC token without the team and project claims is asked about for
    // this run only.
    const opaque_token = name(alloc, .vercel_oidc_token, "oidc-token", null, "example-team").?;
    try std.testing.expect(opaque_token.saved_as == null);
    try std.testing.expect(name(alloc, .ai_gateway_api_key, null, null, null) == null);
    try std.testing.expect(name(alloc, .host_managed, "host-token", null, null) == null);
    try std.testing.expect(name(alloc, .chatgpt_subscription, "subscription", null, null) == null);
}

fn testOidcToken(buf: []u8, claims: []const u8) []const u8 {
    const header = "eyJhbGciOiJSUzI1NiJ9";
    const encoder = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null);
    const payload_len = encoder.calcSize(claims.len);
    @memcpy(buf[0..header.len], header);
    buf[header.len] = '.';
    _ = encoder.encode(buf[header.len + 1 ..][0..payload_len], claims);
    const signature = ".c2lnbmF0dXJl";
    @memcpy(buf[header.len + 1 + payload_len ..][0..signature.len], signature);
    return buf[0 .. header.len + 1 + payload_len + signature.len];
}

test "token pass check: an OIDC token is saved under the team and project it names" {
    const alloc = std.testing.allocator;
    var first_buf: [512]u8 = undefined;
    var renewed_buf: [512]u8 = undefined;
    var other_buf: [512]u8 = undefined;
    var partial_buf: [512]u8 = undefined;
    const first = testOidcToken(&first_buf, "{\"owner_id\":\"team_example\",\"project_id\":\"prj_example\",\"exp\":1}");
    const renewed = testOidcToken(&renewed_buf, "{\"owner_id\":\"team_example\",\"project_id\":\"prj_example\",\"exp\":2}");
    const other = testOidcToken(&other_buf, "{\"owner_id\":\"team_other\",\"project_id\":\"prj_example\",\"exp\":1}");
    const partial = testOidcToken(&partial_buf, "{\"owner_id\":\"team_example\",\"exp\":1}");

    const named = name(alloc, .vercel_oidc_token, first, null, null).?;
    try std.testing.expect(named.saved_as != null);
    // A renewed token keeps its team's saved answer; another team has its own.
    try std.testing.expectEqualSlices(u8, &named.saved_as.?, &name(alloc, .vercel_oidc_token, renewed, null, null).?.saved_as.?);
    try std.testing.expect(!std.mem.eql(u8, &named.saved_as.?, &name(alloc, .vercel_oidc_token, other, null, null).?.saved_as.?));
    try std.testing.expect(name(alloc, .vercel_oidc_token, partial, null, null).?.saved_as == null);
    try std.testing.expect(name(alloc, .vercel_oidc_token, "header.%%%.sig", null, null).?.saved_as == null);
}

test "token pass check: naming an OIDC token gives back no block that still holds its claims" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var named_buf: [512]u8 = undefined;
    var partial_buf: [512]u8 = undefined;
    const named = testOidcToken(&named_buf, "{\"sub\":\"SECRET_MARK\",\"owner_id\":\"team_example\",\"project_id\":\"prj_example\",\"exp\":1}");
    const partial = testOidcToken(&partial_buf, "{\"sub\":\"SECRET_MARK\",\"owner_id\":\"team_example\",\"exp\":1}");
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        try std.testing.expect(name(scan.allocator(), .vercel_oidc_token, named, null, null).?.saved_as != null);
        try scan.expectWiped();
    }
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        try std.testing.expect(name(scan.allocator(), .vercel_oidc_token, partial, null, null).?.saved_as == null);
        try scan.expectWiped();
    }
}

test "token pass check: a credits reply answers only when it names Token Pass" {
    try std.testing.expectEqual(token_pass.Answer.has_pass, answerOf(.{ .token_pass = .{ .remaining = "12.00" } }).?);
    // A balance the Gateway could not read still means an active Token Pass.
    try std.testing.expectEqual(token_pass.Answer.has_pass, answerOf(.{ .token_pass = .{} }).?);
    try std.testing.expectEqual(token_pass.Answer.no_pass, answerOf(.{ .no_token_pass = true }).?);
    try std.testing.expect(answerOf(.{ .balance = "4.00" }) == null);
    try std.testing.expect(answerOf(.{ .err_message = "failed", .token_pass = .{ .remaining = "1" } }) == null);
}

test "token pass check: the first prompt waits only for an answer fx has not saved" {
    var state: State = .{ .started_ms = 1_000 };
    try std.testing.expect(state.holdsFirstPrompt(1_000));
    try std.testing.expect(state.holdsFirstPrompt(1_000 + first_prompt_wait_ms - 1));
    try std.testing.expect(!state.holdsFirstPrompt(1_000 + first_prompt_wait_ms));
    state.had_saved = true;
    try std.testing.expect(!state.holdsFirstPrompt(1_000));
    // An answer from AI Gateway, such as a catalog's Token Pass marks, ends
    // the wait too.
    state = .{ .started_ms = 1_000, .answer = .has_pass };
    try std.testing.expect(!state.holdsFirstPrompt(1_000));
    state = .{ .started_ms = 1_000, .start_settled = true };
    try std.testing.expect(!state.holdsFirstPrompt(1_000));
    state = .{};
    try std.testing.expect(!state.holdsFirstPrompt(1_000));
}

test "token pass check: a request waits only while nothing is known of the team, until the wait from the check's start runs out" {
    const named: Named = .{ .asked = @splat(0), .saved_as = null };
    var check: Check = .{ .named = named, .home = null, .started_ms = 1_000 };
    try std.testing.expectEqual(first_prompt_wait_ms, check.requestWaitMs(true, 1_000));
    // The wait counts from the check's start, not from the request.
    try std.testing.expectEqual(@as(i64, 1), check.requestWaitMs(true, 1_000 + first_prompt_wait_ms - 1));
    try std.testing.expectEqual(@as(i64, 0), check.requestWaitMs(true, 1_000 + first_prompt_wait_ms));
    try std.testing.expectEqual(@as(i64, 0), check.requestWaitMs(true, 1_000 + 2 * first_prompt_wait_ms));
    // A check that ended, with or without an answer, holds nothing.
    try std.testing.expectEqual(@as(i64, 0), check.requestWaitMs(false, 1_000));

    // A saved answer, this run's answer, or the catalog's marks end the wait.
    check = .{ .named = named, .home = null, .started_ms = 1_000, .had_saved = true };
    try std.testing.expectEqual(@as(i64, 0), check.requestWaitMs(true, 1_000));
    check = .{ .named = named, .home = null, .started_ms = 1_000, .answered = true };
    try std.testing.expectEqual(@as(i64, 0), check.requestWaitMs(true, 1_000));
    check = .{ .named = named, .home = null, .started_ms = 1_000, .has_pass = true };
    try std.testing.expectEqual(@as(i64, 0), check.requestWaitMs(true, 1_000));
    // A check that never started holds nothing.
    check = .{ .named = named, .home = null };
    try std.testing.expectEqual(@as(i64, 0), check.requestWaitMs(true, 1_000));
}

test "token pass check: a run that saves nothing takes the catalog's marks as the answer but never saves it" {
    const alloc = std.testing.allocator;
    defer token_pass_team.clear();
    token_pass_team.clear();
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    const named = name(alloc, .ai_gateway_api_key, "vck_example", null, null).?;
    for ([_]SavedAnswerUse{ .read_only, .read_and_save }) |use| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        token_pass_team.publishCatalog(&entries);

        var check: Check = .{ .named = named, .home = home, .use = use };
        defer check.finish(alloc, "test_finished");
        try std.testing.expect(check.observeCatalog(alloc));
        try std.testing.expect(check.hasPass());
        const saved = token_pass_memory.load(alloc, home, &named.saved_as.?);
        switch (use) {
            .read_only => {
                try std.testing.expect(saved == null);
                // Not even the profile folder.
                try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), ".fx", .{}));
            },
            .read_and_save => try std.testing.expectEqual(token_pass.Answer.has_pass, saved.?),
        }
    }
}

const HeldCredits = @import("credits_lookup_testing.zig").HeldCredits;
/// How long a test waits for a released credits lookup to end.
const test_lookup_limit_ms: i64 = 10_000;

fn expectLookupDone(done: *std.Io.Event) !void {
    const zio = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    const limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(test_lookup_limit_ms), .clock = .awake } };
    const deadline = limit.toDeadline(zio);
    while (!done.isSet()) {
        done.waitTimeout(zio, deadline) catch |err| switch (err) {
            // A spurious wakeup also ends the wait, before the deadline.
            error.Timeout => if (started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds() >= test_lookup_limit_ms) {
                return error.CreditsLookupDidNotFinish;
            },
            error.Canceled => return err,
        };
    }
}

fn readSavedAnswers(alloc: Allocator, dir: std.Io.Dir) ![]u8 {
    var file = try dir.openFile(io_mod.getIo(), ".fx/token-pass.json", .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 16 * 1024);
}

test "token pass check: a run that saves nothing starts from the saved answer and leaves it as it was when the check answers otherwise" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    defer token_pass_team.clear();
    const named = name(alloc, .ai_gateway_api_key, "vck_example", null, null).?;
    for ([_]SavedAnswerUse{ .read_only, .read_and_save }) |use| {
        token_pass_team.clear();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        try token_pass_memory.save(alloc, home, &named.saved_as.?, .no_pass);
        const before = try readSavedAnswers(alloc, tmp.dir);
        defer alloc.free(before);

        var credits: HeldCredits = .{ .has_pass = true };
        var check: Check = .{ .named = named, .home = home, .use = use };
        check.begin(alloc, credits.provider(), .{ .credential = "credential", .tenant = "tenant" });
        // A failed check below must not leave the lookup reading `credits`
        // after this scope; a second `finish` does nothing.
        errdefer {
            credits.release();
            check.finish(alloc, "test_failed");
        }
        try std.testing.expect(check.had_saved);
        try std.testing.expect(!check.hasPass());

        credits.release();
        const lookup = check.lookup.task orelse return error.CreditsLookupNotStarted;
        try expectLookupDone(&lookup.done);
        check.finish(alloc, "test_finished");
        // The check's answer counts for this run either way.
        try std.testing.expect(check.answered and check.has_pass);
        const after = try readSavedAnswers(alloc, tmp.dir);
        defer alloc.free(after);
        switch (use) {
            .read_only => try std.testing.expectEqualStrings(before, after),
            .read_and_save => try std.testing.expectEqual(token_pass.Answer.has_pass, token_pass_memory.load(alloc, home, &named.saved_as.?).?),
        }
    }
}

test "token pass check: the transcript says Token Pass is active only once it is known in this run" {
    // fx moved the session to the Token Pass default, and this run's answer
    // says the team has a pass.
    var state: State = .{ .heard = true, .fx_moved_to_default = true };
    try std.testing.expect(state.shouldNoteDefault(false, true, true));

    // A saved answer alone, or a check still running, is not enough yet.
    state.heard = false;
    try std.testing.expect(!state.shouldNoteDefault(false, true, true));
    state.heard = true;
    try std.testing.expect(!state.shouldNoteDefault(true, true, true));

    // No pass, or a session no longer on the Token Pass default.
    try std.testing.expect(!state.shouldNoteDefault(false, false, true));
    try std.testing.expect(!state.shouldNoteDefault(false, true, false));

    // Once per run.
    state.default_noted = true;
    try std.testing.expect(!state.shouldNoteDefault(false, true, true));

    // A model the user chose never gets the line.
    state = .{ .heard = true, .fx_moved_to_default = true };
    state.settle("model_choice");
    try std.testing.expect(!state.shouldNoteDefault(false, true, true));
    // Even when the start model was already settled by the first prompt.
    state = .{ .heard = true, .fx_moved_to_default = true, .start_settled = true };
    state.settle("model_choice");
    try std.testing.expect(!state.shouldNoteDefault(false, true, true));
}

test "a sign-out forgets only the signed-out credential's saved Token Pass answer, and an fx login with no account has none" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const stored = name(alloc, .stored_key, "vck_example_stored_key", null, null).?.saved_as.?;
    const env_key = name(alloc, .ai_gateway_api_key, "vck_example_env_key", null, "team_example").?.saved_as.?;
    token_pass_memory.save(alloc, home, &stored, .has_pass) catch return error.TestUnexpectedResult;
    token_pass_memory.save(alloc, home, &env_key, .no_pass) catch return error.TestUnexpectedResult;

    // An fx login that names no account has nothing saved under its name.
    try std.testing.expect(name(alloc, .fx_login, null, null, "team_example").?.saved_as == null);
    forgetSignedOut(alloc, home, .fx_login, null, null, "team_example");
    try std.testing.expectEqual(token_pass.Answer.has_pass, token_pass_memory.load(alloc, home, &stored).?);
    try std.testing.expectEqual(token_pass.Answer.no_pass, token_pass_memory.load(alloc, home, &env_key).?);

    // The stored key's delete forgets its answer only.
    forgetSignedOut(alloc, home, .stored_key, "vck_example_stored_key", null, null);
    try std.testing.expect(token_pass_memory.load(alloc, home, &stored) == null);
    try std.testing.expectEqual(token_pass.Answer.no_pass, token_pass_memory.load(alloc, home, &env_key).?);
}

test "token pass check: wakeWaiter does not block while a contended save waits for the lock" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    defer token_pass_team.clear();
    token_pass_team.clear();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const named = name(alloc, .ai_gateway_api_key, "vck_example_acp_cancel", null, null).?;
    // Seed `.fx` so we can hold `token-pass.lock` before `takeAnswer` saves.
    try token_pass_memory.save(alloc, home, &named.saved_as.?, .no_pass);
    var parent = io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), home, .{ .iterate = true }) };
    defer parent.close();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&parent, ".fx");
    defer fx_dir.close();

    var credits: HeldCredits = .{ .has_pass = true };
    var check: Check = .{ .named = named, .home = home, .use = .read_and_save };
    defer check.finish(alloc, "test_finished");
    check.begin(alloc, credits.provider(), .{ .credential = "vck_example_acp_cancel", .credential_source = .ai_gateway_api_key, .tenant = null });
    credits.release();
    try expectLookupDone(&check.lookup.task.?.done);

    var held = try io_mod.acquireTimedAdvisoryLock(&fx_dir, "token-pass.lock", 0);
    var released = false;
    defer if (!released) held.release();

    const Taker = struct {
        check: *Check,
        fn run(self: *@This()) void {
            self.check.takeAnswer(std.heap.smp_allocator);
        }
    };
    var taker: Taker = .{ .check = &check };
    const sleeps = io_mod.lockSleeps();
    const thread = try std.Thread.spawn(.{}, Taker.run, .{&taker});

    // Wait until `takeAnswer`'s `saveAnswer` is actively waiting on `token-pass.lock`.
    try std.testing.expect(io_mod.lockSleptSince(sleeps, 5_000));

    // ACP `session/cancel` calls `wakeWaiter()`, which locks `Check.mutex`:
    // it must return immediately rather than blocking on the 2 s file lock.
    const started_ms = io_mod.awakeMilliTimestamp();
    check.wakeWaiter();
    const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;
    try std.testing.expect(elapsed_ms < 100);

    held.release();
    released = true;
    thread.join();

    try std.testing.expect(check.hasPass());
    try std.testing.expectEqual(token_pass.Answer.has_pass, token_pass_memory.load(alloc, home, &named.saved_as.?).?);
}
