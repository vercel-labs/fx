//! Asks the terminal for the clipboard image when fx cannot read the
//! clipboard itself, such as over SSH, and attaches the image once the reply
//! is complete. `src/ui/terminal/clipboard_protocol.zig` owns the protocol;
//! the App's terminal input runtime owns the reader.

const std = @import("std");
const agents = @import("../agents/agents.zig");
const app_auth_runtime = @import("app_auth_runtime.zig");
const app_input_runtime = @import("app_input_runtime.zig");
const clipboard_protocol = @import("../../ui/terminal/clipboard_protocol.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const image_attachments = @import("../images/image_attachments.zig");
const image_commands = @import("../images/image_commands.zig");
const input_limit_feedback = @import("input_limit_feedback.zig");
const input_paste_runtime = @import("input_paste_runtime.zig");
const io_mod = @import("../shared/io.zig");
const paste_framing = @import("../input/paste_framing.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const text_scalar = @import("../input/text_scalar.zig");

const paste_event_denied_notice =
    "The terminal blocked fx from reading the clipboard, so fx turned off paste events. Paste again.";
const paste_event_denied_disable_failed_notice =
    "The terminal blocked fx from reading the clipboard, and fx couldn't turn off paste events; restart fx if pastes stop working.";

const inputLimitsForApp = app_input_runtime.inputLimitsForApp;

pub fn Runtime(comptime App: type) type {
    return struct {
        /// Writes the request, unless one is still outstanding.
        pub fn request(app: *App) !void {
            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            reader.begin(io_mod.milliTimestamp(), image_attachments.max_source_image_bytes) catch {
                debug_trace.logf("clipboard", "clipboard request skipped reason=request_pending", .{});
                try status_note.showOn(app, .{
                    .topic = "images",
                    .tone = .neutral,
                    .body = "Still waiting for the clipboard image from the terminal",
                });
                return;
            };
            app.terminal_input_runtime.pending_clipboard_read = .ctrl_v_image;
            notePendingKeyEntries(app);
            app.terminal.requestClipboardImage() catch |err| {
                reader.cancel();
                app.terminal_input_runtime.pending_clipboard_read = .none;
                debug_trace.logf("clipboard", "clipboard request write failed err={s}", .{@errorName(err)});
                const line = try app.alloc.print("Failed to paste clipboard image: {s}", .{@errorName(err)});
                defer app.alloc.free(line);
                try status_note.showOn(app, .{ .topic = "images", .tone = .@"error", .body = line });
                return;
            };
            debug_trace.logf("clipboard", "clipboard image requested from terminal", .{});
        }

        /// The read fx just asked for keeps how many key fields had opened.
        fn notePendingKeyEntries(app: *App) void {
            app.terminal_input_runtime.pending_clipboard_key_entries = provider_picker_runtime.Runtime(App).keyEntriesOpened(app);
        }

        /// What a reply that would write the composer does now, by the rule
        /// for late composer writes.
        fn lateReply(app: *App) provider_picker_runtime.LateComposerWrite {
            const key_rules = provider_picker_runtime.Runtime(App);
            return key_rules.lateComposerWrite(app, key_rules.keyFieldOpenedSince(app, app.terminal_input_runtime.pending_clipboard_key_entries));
        }

        /// Applies the reader's deadlines and handles finished requests and
        /// paste-event listings. Runs after the theme monitor's `poll` and
        /// before more input.
        pub fn collectFacts(app: *App) !void {
            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            const now_ms = io_mod.milliTimestamp();
            if (app.terminal_input_runtime.terminal_theme_monitor.takeDroppedClipboardStart()) |start| {
                reader.dropReplyStart(app.alloc, now_ms, start);
            }
            // A reply whose rest waits unread was only read late, so a due
            // deadline waits while terminal bytes wait.
            if (!(reader.due(now_ms) and terminalInputWaiting(app))) reader.poll(app.alloc, now_ms);
            try handleImageOutcome(app);
            try handleTextOutcome(app);
            try handlePasteEventOutcome(app, now_ms);
        }

        fn terminalInputWaiting(app: *App) bool {
            if (comptime !@hasDecl(App, "terminalInputWaiting")) return false;
            return app.terminalInputWaiting();
        }

        fn handleImageOutcome(app: *App) !void {
            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            var outcome = reader.takeOutcome() orelse return;
            defer outcome.deinit(app.alloc);
            const origin = app.terminal_input_runtime.pending_clipboard_read;
            app.terminal_input_runtime.pending_clipboard_read = .none;
            debug_trace.logf("clipboard", "clipboard reply outcome={s}", .{@tagName(outcome)});

            if (outcome == .denied and origin == .paste_event_image) {
                try disablePasteEventsAfterDenial(app);
                return;
            }
            // A key field may have opened while the terminal answered.
            const late = if (outcome == .image) lateReply(app) else .lands;
            if (late != .lands) {
                debug_trace.logf(
                    "clipboard",
                    "clipboard image dropped bytes={d} reason={t}",
                    .{ outcome.image.items.len, late },
                );
                try status_note.showOn(app, .{
                    .topic = "images",
                    .tone = .neutral,
                    .body = input_paste_runtime.keyFieldImageNotice(late),
                });
                return;
            }
            // A bracketed paste may have begun while the terminal answered;
            // the placeholder would land among its bytes, as `pasteArriving`
            // says of a reply's text.
            const paste_rt = input_paste_runtime.PasteEditRuntime(App);
            if (outcome == .image and paste_rt.pasteArriving(app)) {
                debug_trace.logf(
                    "clipboard",
                    "clipboard image dropped bytes={d} open_paste_owner={s} reason=paste_arriving",
                    .{ outcome.image.items.len, @tagName(app.input_runtime.paste.owner) },
                );
                try paste_rt.noticePasteArriving(app);
                return;
            }
            // A menu or the model picker may have taken the composer while the
            // terminal answered; an image placeholder would land in its query.
            if (outcome == .image and paste_rt.composerBorrowedAsQuery(app)) {
                debug_trace.logf(
                    "clipboard",
                    "clipboard image dropped bytes={d} reason=menu_borrows_composer",
                    .{outcome.image.items.len},
                );
                try status_note.showOn(app, .{
                    .topic = "images",
                    .tone = .neutral,
                    .body = "Image not attached while the model picker is open; paste again",
                });
                return;
            }
            try image_commands.Commands(App).attachTerminalClipboardOutcome(app, outcome);
        }

        fn handleTextOutcome(app: *App) !void {
            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            var outcome = reader.takeTextOutcome() orelse return;
            defer outcome.deinit(app.alloc);
            const origin = app.terminal_input_runtime.pending_clipboard_read;
            app.terminal_input_runtime.pending_clipboard_read = .none;
            debug_trace.logf("clipboard", "clipboard text reply outcome={s}", .{@tagName(outcome)});

            const kept = switch (origin) {
                .paste_event_text => |target| target,
                else => {
                    const dropped_bytes: usize = switch (outcome) {
                        .text => |bytes| bytes.items.len,
                        else => 0,
                    };
                    debug_trace.logf(
                        "clipboard",
                        "clipboard text dropped bytes={d} origin={s} reason=unexpected_origin",
                        .{ dropped_bytes, @tagName(origin) },
                    );
                    return;
                },
            };
            const capture: input_paste_runtime.PasteCaptureTarget = .{
                .owner = kept.owner,
                .buffer_limit = kept.buffer_limit,
                .key_entries_opened = app.terminal_input_runtime.pending_clipboard_key_entries,
                // A paste event that began while a key entry held the
                // composer read nothing (`refusePasteEventOverKeyEntry`).
                .key_entry_held = false,
            };

            switch (outcome) {
                .text => |bytes| {
                    const agent = agents.screenAgentOf(app);
                    const revision = app.input_runtime.edit_state.text_revision;
                    try input_paste_runtime.PasteEditRuntime(App).pasteDecodedText(
                        app,
                        agent,
                        capture,
                        bytes.items,
                        kept.max_input_len,
                    );
                    // Only text that changed the composer gives a menu new
                    // text to filter with, as a bracketed paste's end does
                    // (`app_input_runtime.settleTerminalPasteDeliveryEpochWithLimits`).
                    app_input_runtime.Runtime(App).syncCatalogMenusIfTextChanged(app, agent, revision);
                    app_input_runtime.Runtime(App).settleModelPickerDraft(app);
                },
                .no_text => try status_note.showOn(app, .{
                    .topic = "input",
                    .tone = .neutral,
                    .body = "Clipboard is empty",
                }),
                .denied => try disablePasteEventsAfterDenial(app),
                .too_large => try reportTextTooLarge(app, kept),
                .busy => try writeClipboardBusyNotice(app),
                .timed_out => try status_note.showOn(app, .{
                    .topic = "input",
                    .tone = .@"error",
                    .body = "Terminal didn't send the clipboard text; paste again",
                }),
                .malformed => try status_note.showOn(app, .{
                    .topic = "input",
                    .tone = .@"error",
                    .body = "Terminal sent unreadable clipboard text; paste again",
                }),
                .unsupported => try status_note.showOn(app, .{
                    .topic = "input",
                    .tone = .@"error",
                    .body = "This terminal can't send clipboard text",
                }),
            }
        }

        fn reportTextTooLarge(app: *App, kept: @FieldType(@TypeOf(app.terminal_input_runtime.pending_clipboard_read), "paste_event_text")) !void {
            if (kept.owner == .auth_code or kept.owner == .auth_picker) {
                app.shell.render_requests.request(.footer);
                try status_note.showOn(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = input_paste_runtime.secretTooLongNotice(kept.owner),
                });
                return;
            }
            const scalar_owner: text_scalar.Owner = switch (kept.owner) {
                .composer => .composer,
                .question_freeform => .question_freeform,
                .approval_amendment => .approval_amendment,
                .none, .decision_prompt, .auth_code, .auth_picker, .compact_menu => {
                    debug_trace.logf(
                        "clipboard",
                        "clipboard text dropped bytes={d} owner={s} reason=unsupported_too_large_owner",
                        .{ kept.buffer_limit +| 1, @tagName(kept.owner) },
                    );
                    return;
                },
            };
            try input_limit_feedback.report(App, app, scalar_owner, kept.buffer_limit +| 1);
        }

        fn handlePasteEventOutcome(app: *App, now_ms: i64) !void {
            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            while (reader.takePasteEventOutcome()) |taken| {
                var outcome = taken;
                defer outcome.deinit(app.alloc);
                debug_trace.logf("clipboard", "paste event outcome={s}", .{@tagName(outcome)});

                switch (outcome) {
                    .busy => try writeClipboardBusyNotice(app),
                    .timed_out => try status_note.showOn(app, .{
                        .topic = "input",
                        .tone = .@"error",
                        .body = "Terminal didn't send the clipboard paste; paste again",
                    }),
                    .malformed => try status_note.showOn(app, .{
                        .topic = "input",
                        .tone = .@"error",
                        .body = "Terminal sent an unreadable clipboard paste; paste again",
                    }),
                    .paste_event => |*event| {
                        app.terminal_input_runtime.paste_events_seen = true;
                        try startPasteEventRead(app, event, now_ms);
                    },
                }
            }
        }

        fn startPasteEventRead(
            app: *App,
            event: *clipboard_protocol.PasteEvent,
            now_ms: i64,
        ) !void {
            const paste_rt = input_paste_runtime.PasteEditRuntime(App);
            // While a bracketed paste arrives, the terminal's input belongs to
            // it: a read request's reply would land inside the paste's text.
            // The paste event changes nothing on screen and asks for nothing.
            if (paste_rt.pasteArriving(app)) {
                debug_trace.logf(
                    "clipboard",
                    "paste event dropped mimes_bytes={d} open_paste_owner={s} reason=paste_arriving",
                    .{ event.mimes.items.len, @tagName(app.input_runtime.paste.owner) },
                );
                try paste_rt.noticePasteArriving(app);
                return;
            }
            const input_rt = app_input_runtime.Runtime(App);
            input_rt.closeAgentsMenuForPaste(app);
            const agent = agents.screenAgentOf(app);
            // As with a bracketed paste, a sign-in that takes a code opens its
            // code entry for the paste, unless a prompt or a turn hides it.
            if (comptime @hasField(App, "auth") and @hasDecl(@TypeOf(app.auth), "signInEntryActive")) {
                if (input_rt.authPickerShows(app, agent)) app_auth_runtime.Runtime(App).openCodeEntryForPaste(app);
            }
            const limits = inputLimitsForApp(App);
            const capture = paste_rt.pasteCaptureTarget(app, agent, limits.composer_bytes);
            if (!paste_rt.captureTakesText(app, capture.owner)) {
                try dropPasteEvent(app, capture.owner);
                return;
            }
            if (capture.key_entry_held) {
                try refusePasteEventOverKeyEntry(app);
                return;
            }
            // Only a paste into the composer closes the menus over it. A
            // sign-in's paste keeps its entry open, and a prompt takes a
            // paste as its own input, as with a bracketed paste.
            if (capture.owner == .composer) input_rt.dismissActiveMenusThenRedraw(app, agent);

            const image_allowed = capture.owner == .composer and !paste_rt.composerBorrowedAsQuery(app);
            const mime = clipboard_protocol.pickPasteMime(event.mimes.items, image_allowed) orelse {
                const empty = std.mem.trim(u8, event.mimes.items, " \t\n\r\x0b\x0c").len == 0;
                debug_trace.logf(
                    "clipboard",
                    "paste event skipped mimes_bytes={d} reason={s}",
                    .{ event.mimes.items.len, if (empty) "empty_mime_list" else "unsupported_mime" },
                );
                try status_note.showOn(app, .{
                    .topic = "input",
                    .tone = .neutral,
                    .body = if (empty) "Clipboard is empty" else "The clipboard holds nothing fx can paste",
                });
                return;
            };

            var req_buf: [512]u8 = undefined;
            defer std.crypto.secureZero(u8, &req_buf);
            var req_writer: std.Io.Writer = .fixed(&req_buf);
            try clipboard_protocol.writePasteReadRequest(
                &req_writer,
                event.password.items,
                event.location,
                mime,
            );
            const request_bytes = req_writer.buffered();

            const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
            if (mime == .png) {
                reader.beginPasteImage(now_ms, image_attachments.max_source_image_bytes) catch {
                    debug_trace.logf("clipboard", "paste event read skipped reason=request_pending", .{});
                    try writeClipboardBusyNotice(app);
                    return;
                };
                app.terminal_input_runtime.pending_clipboard_read = .paste_event_image;
                notePendingKeyEntries(app);
            } else {
                reader.beginText(now_ms, capture.buffer_limit +| 1, mime) catch {
                    debug_trace.logf("clipboard", "paste event read skipped reason=request_pending", .{});
                    try writeClipboardBusyNotice(app);
                    return;
                };
                app.terminal_input_runtime.pending_clipboard_read = .{ .paste_event_text = .{
                    .owner = capture.owner,
                    .buffer_limit = capture.buffer_limit,
                    .max_input_len = limits.forOwner(capture.owner),
                } };
                notePendingKeyEntries(app);
            }

            app.terminal.requestClipboardPasteRead(request_bytes) catch |err| {
                reader.cancel();
                app.terminal_input_runtime.pending_clipboard_read = .none;
                debug_trace.logf("clipboard", "paste event read write failed err={s}", .{@errorName(err)});
                const line = try app.alloc.print("Failed to read clipboard paste: {s}; paste again", .{@errorName(err)});
                defer app.alloc.free(line);
                try status_note.showOn(app, .{ .topic = "input", .tone = .@"error", .body = line });
                return;
            };
        }

        /// A paste event for the composer while a key entry holds it, such as
        /// the inline `/provider` key field while its key saves, reads
        /// nothing: the clipboard may hold that key, and a reply that came
        /// after the entry let the composer go would land there
        /// (`RULES.md` S3). It is refused before any read, as Ctrl+V is
        /// (`app_input_runtime` `refuseCtrlVOverKeyEntry`).
        fn refusePasteEventOverKeyEntry(app: *App) !void {
            const late: provider_picker_runtime.LateComposerWrite = .entry_holds_composer;
            debug_trace.logf("clipboard", "paste event read refused reason={t}", .{late});
            try input_paste_runtime.PasteEditRuntime(App).noticeKeyFieldHoldsComposer(app, input_paste_runtime.keyFieldPasteNotice(late));
        }

        fn dropPasteEvent(app: *App, owner: paste_framing.Owner) !void {
            debug_trace.logf("clipboard", "paste event dropped reason={t}", .{owner});
            try status_note.showOn(app, .{
                .topic = "input",
                .tone = .neutral,
                .body = input_paste_runtime.droppedPasteNotice(owner),
            });
        }

        fn writeClipboardBusyNotice(app: *App) !void {
            try status_note.showOn(app, .{
                .topic = "input",
                .tone = .@"error",
                .body = image_commands.terminal_clipboard_busy_notice,
            });
        }

        fn disablePasteEventsAfterDenial(app: *App) !void {
            app.terminal_input_runtime.paste_events_enabled = false;
            app.terminal_input_runtime.paste_events_suppressed_for_decision = false;
            app.terminal_input_runtime.decision_paste_events_desired_suppressed = false;
            var disable_failed = false;
            app.terminal.disablePasteEvents() catch |err| {
                disable_failed = true;
                debug_trace.logf("clipboard", "paste_events_disable_failed err={s}", .{@errorName(err)});
            };
            // One note, since a second would take the first one's place.
            try status_note.showOn(app, .{
                .topic = "input",
                .tone = .@"error",
                .body = if (disable_failed) paste_event_denied_disable_failed_notice else paste_event_denied_notice,
            });
        }
    };
}

const TestStd = @import("std");
const TestApprovalPrompt = @import("../permissions/approval_prompt.zig");
const TestSessionAdapter = @import("../session/session_adapter.zig");
const TestSessionRuntime = @import("app_session_runtime.zig");
const TestAuthRuntime = @import("../auth/auth_runtime.zig");
const TestCoreInputRuntime = @import("../input/runtime.zig");
const TestQuestionPrompt = @import("../agent/question_prompt.zig");
const TestShellRuntime = @import("../../ui/shell_runtime.zig");
const TestTranscriptRuntime = @import("../../ui/transcript/runtime.zig");
const TestTypes = @import("../shared/types.zig");
const TestUiInput = @import("../../ui/input/runtime.zig");
const status_note = @import("../output/status_note.zig");

const ClipboardTestFakeApp = struct {
    pub const input_byte_limit: usize = 4096;

    alloc: TestStd.mem.Allocator,
    workspace_root: []const u8 = "/",
    terminal_input_runtime: TestUiInput.Runtime = .{},
    input_runtime: TestCoreInputRuntime.Runtime = .{},
    shell: TestTranscriptRuntime.TranscriptRuntime = .{},
    terminal: TestShellRuntime.TerminalState = .{},
    auth: TestAuthRuntime.Runtime = .{},
    main_agent: struct {
        pending_images: TestStd.ArrayList(TestTypes.ImageAttachment) = .empty,
        question_prompt: TestQuestionPrompt.QuestionPrompt = .{},
        approval_prompt: TestApprovalPrompt.ApprovalPrompt = .{},
        session_persistence: TestSessionRuntime.Persistence = .{},
        stream: TestTypes.StreamState = .{},
    } = .{},
    next_image_id_counter: usize = 1,
    notice_count: usize = 0,
    notice_body: TestStd.ArrayList(u8) = .empty,
    notice_tone: ?TestTypes.NoticeTone = null,
    write_buf: [1024]u8 = undefined,
    write_sink: TestStd.Io.Writer = undefined,
    terminal_input_waiting: bool = false,

    pub fn terminalInputWaiting(self: *ClipboardTestFakeApp) bool {
        return self.terminal_input_waiting;
    }

    fn attachWriteSink(self: *ClipboardTestFakeApp) void {
        self.write_sink = .fixed(&self.write_buf);
        self.terminal.test_write_sink = &self.write_sink;
    }

    fn clearWrittenBytes(self: *ClipboardTestFakeApp) void {
        self.attachWriteSink();
    }

    fn deinit(self: *ClipboardTestFakeApp) void {
        self.terminal_input_runtime.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.auth.deinit(self.alloc);
        self.main_agent.question_prompt.deinit(self.alloc);
        self.main_agent.approval_prompt.deinit(self.alloc);
        self.main_agent.session_persistence.deinit(self.alloc);
        for (self.main_agent.pending_images.items) |image| TestTypes.freeImageAttachment(self.alloc, image);
        self.main_agent.pending_images.deinit(self.alloc);
        self.notice_body.deinit(self.alloc);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn writeDomainNotice(self: *ClipboardTestFakeApp, notice: TestTypes.SemanticNotice, _: bool) !void {
        self.notice_count += 1;
        self.notice_tone = notice.tone;
        self.notice_body.clearRetainingCapacity();
        try self.notice_body.appendSlice(self.alloc, notice.body);
    }

    pub fn nextImageId(self: *ClipboardTestFakeApp, _: anytype) usize {
        return image_attachments.allocateImageId(&self.next_image_id_counter);
    }

    pub fn peekNextImageId(self: *const ClipboardTestFakeApp, _: anytype) usize {
        return self.next_image_id_counter;
    }

    pub fn captureImageAttachment(_: *ClipboardTestFakeApp, _: anytype, _: *TestTypes.ImageAttachment) !void {}

    fn writtenBytes(self: *ClipboardTestFakeApp) []const u8 {
        return self.write_sink.buffered();
    }
};

fn deliverTestClipboardPacket(app: *ClipboardTestFakeApp, body: []const u8) void {
    const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
    reader.beginPacket(app.alloc, 10);
    for (body) |byte| _ = reader.feedOwnedByte(app.alloc, byte, 10);
    for ("\x1b\\") |byte| _ = reader.feedOwnedByte(app.alloc, byte, 10);
}

fn deliverTestListing(app: *ClipboardTestFakeApp, ok_meta: []const u8, mimes: []const u8) !void {
    const ok_body = try TestStd.fmt.allocPrint(app.alloc, "type=read:status=OK{s}", .{ok_meta});
    defer app.alloc.free(ok_body);
    deliverTestClipboardPacket(app, ok_body);

    const b64_mimes = try app.alloc.alloc(u8, TestStd.base64.standard.Encoder.calcSize(mimes.len));
    defer app.alloc.free(b64_mimes);
    _ = TestStd.base64.standard.Encoder.encode(b64_mimes, mimes);
    const data_body = try TestStd.fmt.allocPrint(app.alloc, "type=read:status=DATA:mime=Lg==;{s}", .{b64_mimes});
    defer app.alloc.free(data_body);
    deliverTestClipboardPacket(app, data_body);

    deliverTestClipboardPacket(app, "type=read:status=DONE");
}

fn deliverTestDataChunk(app: *ClipboardTestFakeApp, mime_b64: []const u8, bytes: []const u8) !void {
    const b64 = try app.alloc.alloc(u8, TestStd.base64.standard.Encoder.calcSize(bytes.len));
    defer app.alloc.free(b64);
    _ = TestStd.base64.standard.Encoder.encode(b64, bytes);
    const data_body = try TestStd.fmt.allocPrint(app.alloc, "type=read:status=DATA:mime={s};{s}", .{ mime_b64, b64 });
    defer app.alloc.free(data_body);
    deliverTestClipboardPacket(app, data_body);
}

test "terminal clipboard keeps an open packet whose rest waits unread" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
    reader.beginPacket(app.alloc, 10);
    for ("type=read:status=") |byte| _ = reader.feedOwnedByte(app.alloc, byte, 10);

    app.terminal_input_waiting = true;
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    try TestStd.testing.expect(reader.owner == .packet);

    app.terminal_input_waiting = false;
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    try TestStd.testing.expect(reader.owner != .packet);
}

test "terminal clipboard listing with text writes exact request and pastes reply into composer" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
        app.writtenBytes(),
    );
    try TestStd.testing.expect(app.terminal_input_runtime.terminal_clipboard_reader.pending());

    deliverTestClipboardPacket(&app, "type=read:status=OK");
    try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", "pasted via 5522");
    deliverTestClipboardPacket(&app, "type=read:status=DONE");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings("pasted via 5522", app.input_runtime.edit_state.input.items);
    try TestStd.testing.expect(!app.terminal_input_runtime.terminal_clipboard_reader.pending());
}

fn openTestForkMenu(app: *ClipboardTestFakeApp) !void {
    const points = try app.alloc.alloc(TestSessionAdapter.Session.ForkPoint, 1);
    points[0] = .{ .turn = 1, .prompt = try app.alloc.dupe(u8, "first") };
    app.main_agent.session_persistence.fork_menu = .{ .points = points, .selected = 0 };
}

test "terminal clipboard text paste event closes an open auth picker and /fork list before it pastes" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();
    app.auth.openPicker(alloc);
    try openTestForkMenu(&app);
    try TestStd.testing.expect(app.auth.pickerView().active);
    try TestStd.testing.expect(app.main_agent.session_persistence.fork_menu.active());

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    try TestStd.testing.expect(!app.auth.pickerView().active);
    try TestStd.testing.expect(!app.main_agent.session_persistence.fork_menu.active());
    try TestStd.testing.expect(app.terminal_input_runtime.terminal_clipboard_reader.pending());

    deliverTestClipboardPacket(&app, "type=read:status=OK");
    try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", "pasted over menus");
    deliverTestClipboardPacket(&app, "type=read:status=DONE");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    try TestStd.testing.expectEqualStrings("pasted over menus", app.input_runtime.edit_state.input.items);
}

test "terminal clipboard image paste event closes an open auth picker and /fork list before it requests the image" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();
    app.auth.openPicker(alloc);
    try openTestForkMenu(&app);

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "image/png");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    try TestStd.testing.expect(!app.auth.pickerView().active);
    try TestStd.testing.expect(!app.main_agent.session_persistence.fork_menu.active());
    try TestStd.testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;aW1hZ2UvcG5n\x1b\\",
        app.writtenBytes(),
    );
}

test "terminal clipboard paste event dropped at a question prompt leaves an open /fork list open" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    const opts = [_]TestTypes.QuestionOption{
        .{ .label = "Yes", .description = null },
    };
    const entries = [_]TestTypes.QuestionBatchEntry{
        .{ .question = "Choose", .options = &opts },
    };
    try app.main_agent.question_prompt.syncFrom(alloc, &entries);
    try openTestForkMenu(&app);

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings("", app.writtenBytes());
    try TestStd.testing.expect(app.main_agent.session_persistence.fork_menu.active());
    try TestStd.testing.expectEqualStrings("This prompt doesn't take pasted text", app.notice_body.items);
}

test "terminal clipboard paste event over a compact command menu reads nothing, keeps the draft and the /fork list, and says so once" {
    const alloc = TestStd.testing.allocator;
    const Menu = enum { statusline, info_panel, workspace };
    for (TestStd.enums.values(Menu)) |menu| {
        errdefer TestStd.log.err("menu={t}", .{menu});
        var app = ClipboardTestFakeApp{ .alloc = alloc };
        defer app.deinit();
        app.attachWriteSink();
        try app.input_runtime.textReplacementState().replace(alloc, "alpha beta");
        try openTestForkMenu(&app);
        switch (menu) {
            .statusline => app.input_runtime.statusline_menu.open(),
            .info_panel => app.input_runtime.info_panel.active = true,
            .workspace => app.input_runtime.workspace_menu.open(),
        }

        try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
        try Runtime(ClipboardTestFakeApp).collectFacts(&app);

        try TestStd.testing.expectEqualStrings("", app.writtenBytes());
        try TestStd.testing.expect(!app.terminal_input_runtime.terminal_clipboard_reader.pending());
        try TestStd.testing.expectEqualStrings("alpha beta", app.input_runtime.edit_state.input.items);
        try TestStd.testing.expect(app.main_agent.session_persistence.fork_menu.active());
        switch (menu) {
            .statusline => try TestStd.testing.expect(app.input_runtime.statusline_menu.active),
            .info_panel => try TestStd.testing.expect(app.input_runtime.info_panel.active),
            .workspace => try TestStd.testing.expect(app.input_runtime.workspace_menu.active),
        }
        try TestStd.testing.expectEqual(@as(usize, 1), app.notice_count);
        try TestStd.testing.expectEqualStrings("Paste not added while a menu is open; paste again", app.notice_body.items);
    }
}

/// A device sign-in waiting on its browser step. With `accepts_manual_code`,
/// the person may also paste the code, as a Codex or Google sign-in takes it.
fn enterTestSignIn(app: *ClipboardTestFakeApp, accepts_manual_code: bool) !void {
    const login_flow = @import("../auth/login_flow.zig");
    const oauth_transport = @import("../auth/oauth_transport.zig");
    const oauth = @import("../auth/oauth.zig");
    const hooks = struct {
        fn poll(
            _: ?*anyopaque,
            _: TestStd.mem.Allocator,
            _: oauth_transport.Provider,
            _: oauth.Metadata,
            _: []const u8,
            _: []const u8,
            _: *TestStd.atomic.Value(bool),
            _: TestStd.Io.Clock.Timestamp,
        ) !oauth.PollResult {
            return .pending;
        }
        fn accept(_: ?*anyopaque, _: TestStd.mem.Allocator, _: []const u8) !void {}
    };
    const alloc = app.alloc;
    const prepared: login_flow.PreparedLogin = .{
        .metadata = .{
            .issuer = try alloc.dupe(u8, "https://issuer.test"),
            .device_authorization_endpoint = try alloc.dupe(u8, "https://issuer.test/authorize"),
            .token_endpoint = try alloc.dupe(u8, "https://issuer.test/token"),
        },
        .device = .{
            .device_code = try alloc.dupe(u8, "device-code"),
            .user_code = try alloc.dupe(u8, ""),
            .verification_uri = try alloc.dupe(u8, "https://issuer.test/authorize"),
            .expires_in = 300,
            .interval = 1,
        },
        .client_id = try alloc.dupe(u8, "client-id"),
    };
    try TestStd.testing.expect(try app.auth.sign_in_flow.startPrepared(alloc, prepared, .{
        .poll = .{ .poll_device_token = hooks.poll },
        .submit_manual_code = if (accepts_manual_code) hooks.accept else null,
    }));
    app.auth.picker_active = true;
    app.auth.picker_stage = .sign_in;
    app.auth.sign_in_source = .grok_subscription;
}

test "terminal clipboard paste event over a wait card never opens the sign-in code entry it hides" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();
    try enterTestSignIn(&app, true);
    app.main_agent.question_prompt.active = true;
    app.main_agent.question_prompt.wait = .{ .asked = 1, .kind = .rejected, .model_missing = false };

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    // The card drops the paste, as it drops a bracketed one, so no read
    // goes out and the code entry behind it stays closed.
    try TestStd.testing.expect(!app.auth.signInCodeEntryActive());
    try TestStd.testing.expectEqualStrings("", app.writtenBytes());
    try TestStd.testing.expect(app.main_agent.question_prompt.isWait());
}

test "terminal clipboard paste event under a turn that hides the sign-in pastes into the composer and opens no code entry" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();
    try enterTestSignIn(&app, true);
    // A turn that does not wait for the sign-in hides it
    // (`composer_menu.SignInPicker.place`).
    app.main_agent.stream.active = true;

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    try TestStd.testing.expect(!app.auth.signInCodeEntryActive());
    try TestStd.testing.expect(app.terminal_input_runtime.terminal_clipboard_reader.pending());

    deliverTestClipboardPacket(&app, "type=read:status=OK");
    try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", "pasted under the turn");
    deliverTestClipboardPacket(&app, "type=read:status=DONE");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings("pasted under the turn", app.input_runtime.edit_state.input.items);
    // The sign-in waits for the turn's end, its code entry still closed.
    try TestStd.testing.expect(app.auth.signInEntryActive());
    try TestStd.testing.expect(!app.auth.signInCodeEntryActive());
}

const TestPromptOverPicker = enum { freeform_question, amending_approval };

fn showTestPromptThatTakesText(app: *ClipboardTestFakeApp, prompt: TestPromptOverPicker) !void {
    switch (prompt) {
        .freeform_question => {
            const opts = [_]TestTypes.QuestionOption{
                .{ .label = "Yes", .description = null },
            };
            const entries = [_]TestTypes.QuestionBatchEntry{
                .{ .question = "Choose", .options = &opts },
            };
            try app.main_agent.question_prompt.syncFrom(app.alloc, &entries);
            app.main_agent.question_prompt.moveChoice(-1);
            try TestStd.testing.expect(app.main_agent.question_prompt.isFreeformSelected());
        },
        .amending_approval => {
            try TestStd.testing.expect(try app.main_agent.approval_prompt.syncRequest(app.alloc, .{ .label = "shell.run npm test" }));
            _ = try app.main_agent.approval_prompt.decision.apply(app.alloc, .tab, true, null);
            try TestStd.testing.expect(app.main_agent.approval_prompt.isAmending());
        },
    }
}

test "terminal clipboard paste event reaches a prompt that takes text over a hidden sign-in or key field" {
    const alloc = TestStd.testing.allocator;
    const Hidden = enum { device_sign_in, code_sign_in, api_key_entry };
    for ([_]TestPromptOverPicker{ .freeform_question, .amending_approval }) |prompt| {
        for ([_]Hidden{ .device_sign_in, .code_sign_in, .api_key_entry }) |hidden| {
            var app = ClipboardTestFakeApp{ .alloc = alloc };
            defer app.deinit();
            app.attachWriteSink();
            switch (hidden) {
                .device_sign_in => try enterTestSignIn(&app, false),
                .code_sign_in => try enterTestSignIn(&app, true),
                .api_key_entry => {
                    app.auth.picker_active = true;
                    app.auth.picker_stage = .api_key;
                },
            }
            try showTestPromptThatTakesText(&app, prompt);

            try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
            try Runtime(ClipboardTestFakeApp).collectFacts(&app);

            // The read goes out for the visible prompt, as a bracketed paste
            // reaches it, and the hidden picker is left as it was.
            try TestStd.testing.expectEqualStrings(
                "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
                app.writtenBytes(),
            );
            try TestStd.testing.expectEqual(@as(usize, 0), app.notice_count);
            try TestStd.testing.expect(app.auth.signInEntryActive() or app.auth.apiKeyEntryActive());
            try TestStd.testing.expect(!app.auth.signInCodeEntryActive());
        }
    }
}

test "terminal clipboard paste event into a prompt that takes text leaves an open /fork list open" {
    const alloc = TestStd.testing.allocator;
    for ([_]TestPromptOverPicker{ .freeform_question, .amending_approval }) |prompt| {
        var app = ClipboardTestFakeApp{ .alloc = alloc };
        defer app.deinit();
        app.attachWriteSink();
        try openTestForkMenu(&app);
        try showTestPromptThatTakesText(&app, prompt);

        try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
        try Runtime(ClipboardTestFakeApp).collectFacts(&app);

        try TestStd.testing.expect(app.writtenBytes().len > 0);
        try TestStd.testing.expect(app.main_agent.session_persistence.fork_menu.active());
    }
}

test "terminal clipboard listing with image/png in composer requests image/png without DECRQM" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "image/png");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;aW1hZ2UvcG5n\x1b\\",
        app.writtenBytes(),
    );
    try TestStd.testing.expect(app.terminal_input_runtime.terminal_clipboard_reader.pending());
}

test "terminal clipboard listing with image/png and text/plain in composer requests text" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "image/png text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
        app.writtenBytes(),
    );
    try TestStd.testing.expect(app.terminal_input_runtime.terminal_clipboard_reader.pending());
}

test "terminal clipboard paste event while Ctrl+V read is open writes busy notice and sends no request" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try Runtime(ClipboardTestFakeApp).request(&app);
    app.clearWrittenBytes();

    var pw: TestStd.ArrayList(u8) = .empty;
    errdefer pw.deinit(alloc);
    try pw.appendSlice(alloc, "secret123");
    var mimes: TestStd.ArrayList(u8) = .empty;
    errdefer mimes.deinit(alloc);
    try mimes.appendSlice(alloc, "text/plain");
    app.terminal_input_runtime.terminal_clipboard_reader.paste_event_outcome = .{ .paste_event = .{
        .password = pw,
        .location = .clipboard,
        .mimes = mimes,
    } };

    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings("", app.writtenBytes());
    try TestStd.testing.expectEqual(@as(usize, 1), app.notice_count);
    try TestStd.testing.expectEqual(TestTypes.NoticeTone.@"error", app.notice_tone.?);
    try TestStd.testing.expectEqualStrings(image_commands.terminal_clipboard_busy_notice, app.notice_body.items);
    try TestStd.testing.expectEqual(TestUiInput.PendingClipboardRead.ctrl_v_image, app.terminal_input_runtime.pending_clipboard_read);
}

test "terminal clipboard listing with image/png while question is open requests text" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    const opts = [_]TestTypes.QuestionOption{
        .{ .label = "Yes", .description = null },
    };
    const entries = [_]TestTypes.QuestionBatchEntry{
        .{ .question = "Answer?", .options = &opts },
    };
    try app.main_agent.question_prompt.syncFrom(alloc, &entries);
    app.main_agent.question_prompt.moveChoice(-1);

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "image/png text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
        app.writtenBytes(),
    );

    deliverTestClipboardPacket(&app, "type=read:status=OK");
    try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", "custom answer");
    deliverTestClipboardPacket(&app, "type=read:status=DONE");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings(
        "custom answer",
        app.main_agent.question_prompt.entries.items[0].freeform_buffer.items,
    );
}

test "terminal clipboard listing while decision prompt is open sends no request and writes notice" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    const opts = [_]TestTypes.QuestionOption{
        .{ .label = "Yes", .description = null },
    };
    const entries = [_]TestTypes.QuestionBatchEntry{
        .{ .question = "Choose", .options = &opts },
    };
    try app.main_agent.question_prompt.syncFrom(alloc, &entries);

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings("", app.writtenBytes());
    try TestStd.testing.expect(!app.terminal_input_runtime.terminal_clipboard_reader.pending());
    try TestStd.testing.expectEqual(@as(usize, 1), app.notice_count);
    try TestStd.testing.expectEqual(TestTypes.NoticeTone.neutral, app.notice_tone.?);
    try TestStd.testing.expectEqualStrings("This prompt doesn't take pasted text", app.notice_body.items);
}

test "terminal clipboard paste event into the key field answers no card that shows while the terminal reads it" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();
    app.auth.picker_active = true;
    app.auth.picker_stage = .api_key;

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    try TestStd.testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
        app.writtenBytes(),
    );

    // A card shows after fx asked for the text and before the text came.
    app.main_agent.question_prompt.active = true;
    app.main_agent.question_prompt.wait = .{ .asked = 1, .kind = .rejected, .model_missing = false };
    deliverTestClipboardPacket(&app, "type=read:status=OK");
    try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", "sk-1\r");
    deliverTestClipboardPacket(&app, "type=read:status=DONE");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    // The paste was the key field's from its start, so its text goes there
    // and its Enter submits nothing; the card is still waiting.
    try TestStd.testing.expect(app.main_agent.question_prompt.isWait());
    try TestStd.testing.expect(app.auth.apiKeyEntryActive());
    try TestStd.testing.expectEqualStrings("sk-1", app.auth.api_key_input.items);
    try TestStd.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "terminal clipboard paste event into the key field is refused whole when keys typed during the read leave too little room" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();
    app.auth.picker_active = true;
    app.auth.picker_stage = .api_key;

    // The field is empty when fx asks for the text.
    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    // The person types a key while the terminal reads the clipboard, so
    // the field has room for 2 more bytes when the 8-byte text comes.
    for (0..TestAuthRuntime.max_api_key_entry_bytes - 2) |_| {
        try TestStd.testing.expect(try app.auth.appendApiKeyByte(alloc, 't'));
    }
    deliverTestClipboardPacket(&app, "type=read:status=OK");
    try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", "sk-12345");
    deliverTestClipboardPacket(&app, "type=read:status=DONE");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expect(app.auth.apiKeyEntryActive());
    try TestStd.testing.expectEqual(TestAuthRuntime.max_api_key_entry_bytes - 2, app.auth.api_key_input.items.len);
    try TestStd.testing.expect(TestStd.mem.allEqual(u8, app.auth.api_key_input.items, 't'));
    try TestStd.testing.expectEqual(@as(usize, 1), app.notice_count);
    try TestStd.testing.expectEqualStrings("The pasted key is too long.", app.notice_body.items);
}

test "terminal clipboard paste event fills an open API key field, and a non-code sign-in drops it with notice" {
    const alloc = TestStd.testing.allocator;

    // API key entry active: the key goes into the field, as a bracketed
    // paste's does, and the field stays open.
    {
        var app = ClipboardTestFakeApp{ .alloc = alloc };
        defer app.deinit();
        app.attachWriteSink();
        app.auth.picker_active = true;
        app.auth.picker_stage = .api_key;

        try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
        try Runtime(ClipboardTestFakeApp).collectFacts(&app);
        try TestStd.testing.expectEqualStrings(
            "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
            app.writtenBytes(),
        );

        deliverTestClipboardPacket(&app, "type=read:status=OK");
        try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", "sk-test-key");
        deliverTestClipboardPacket(&app, "type=read:status=DONE");
        try Runtime(ClipboardTestFakeApp).collectFacts(&app);

        try TestStd.testing.expect(app.auth.apiKeyEntryActive());
        try TestStd.testing.expectEqualStrings("sk-test-key", app.auth.api_key_input.items);
        try TestStd.testing.expectEqual(@as(usize, 0), app.notice_count);
        try TestStd.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    }

    // Sign-in screen without manual code entry support.
    {
        var app = ClipboardTestFakeApp{ .alloc = alloc };
        defer app.deinit();
        app.attachWriteSink();
        app.auth.picker_active = true;
        app.auth.picker_stage = .sign_in;

        try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
        try Runtime(ClipboardTestFakeApp).collectFacts(&app);

        try TestStd.testing.expectEqualStrings("", app.writtenBytes());
        try TestStd.testing.expectEqual(@as(usize, 1), app.notice_count);
        try TestStd.testing.expectEqual(TestTypes.NoticeTone.neutral, app.notice_tone.?);
        try TestStd.testing.expectEqualStrings("This prompt doesn't take pasted text", app.notice_body.items);
    }
}

test "terminal clipboard listing on sign-in toggles code entry and syncs catalog menus after paste" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();
    try enterTestSignIn(&app, true);

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expect(app.auth.signInCodeEntryActive());
    try TestStd.testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
        app.writtenBytes(),
    );

    deliverTestClipboardPacket(&app, "type=read:status=OK");
    try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", "auth-code-123");
    deliverTestClipboardPacket(&app, "type=read:status=DONE");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    // Also verify syncCatalogMenus runs after composer paste.
    var sync_app = ClipboardTestFakeApp{ .alloc = alloc };
    defer sync_app.deinit();
    sync_app.attachWriteSink();
    sync_app.input_runtime.settings_menu.open();
    sync_app.input_runtime.settings_menu.selected_index = 3;

    try deliverTestListing(&sync_app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&sync_app);
    deliverTestClipboardPacket(&sync_app, "type=read:status=OK");
    try deliverTestDataChunk(&sync_app, "dGV4dC9wbGFpbg==", "theme");
    deliverTestClipboardPacket(&sync_app, "type=read:status=DONE");
    try Runtime(ClipboardTestFakeApp).collectFacts(&sync_app);

    try TestStd.testing.expectEqualStrings("theme", sync_app.input_runtime.edit_state.input.items);
    try TestStd.testing.expectEqual(@as(usize, 0), sync_app.input_runtime.settings_menu.selected_index);
}

test "terminal clipboard empty listing shows notice and sends no request" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings("", app.writtenBytes());
    try TestStd.testing.expectEqual(@as(usize, 1), app.notice_count);
    try TestStd.testing.expectEqualStrings("Clipboard is empty", app.notice_body.items);
}

test "terminal clipboard paste-event denial disables mode 5522, shows notice, and stops re-arming 5522h" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    app.clearWrittenBytes();

    deliverTestClipboardPacket(&app, "type=read:status=EPERM");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expect(!app.terminal_input_runtime.paste_events_enabled);
    try TestStd.testing.expectEqualStrings("\x1b[?5522l", app.writtenBytes());
    try TestStd.testing.expectEqualStrings(
        "The terminal blocked fx from reading the clipboard, so fx turned off paste events. Paste again.",
        app.notice_body.items,
    );

    app.clearWrittenBytes();
    try app.terminal.enableBracketedPaste(app.terminal_input_runtime.paste_events_enabled);
    if (@import("../shared/io.zig").getenv("TMUX") == null) {
        try TestStd.testing.expectEqualStrings("\x1b[?2004h", app.writtenBytes());
    }
    try TestStd.testing.expect(TestStd.mem.find(u8, app.writtenBytes(), "\x1b[?5522h") == null);
}

test "terminal clipboard paste-event listing proves paste events for a later Ctrl+V" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try TestStd.testing.expect(!app.terminal_input_runtime.pasteEventsProven());
    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    try TestStd.testing.expect(app.terminal_input_runtime.pasteEventsProven());
}

test "terminal clipboard paste-event denial stops proving paste events for a later Ctrl+V" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);
    deliverTestClipboardPacket(&app, "type=read:status=EPERM");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expect(!app.terminal_input_runtime.pasteEventsProven());
}

test "terminal clipboard paste-event image denial disables mode 5522 while Ctrl+V denial leaves it on" {
    const alloc = TestStd.testing.allocator;
    // Paste-event image denial disables mode 5522.
    {
        var app = ClipboardTestFakeApp{ .alloc = alloc };
        defer app.deinit();
        app.attachWriteSink();

        try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "image/png");
        try Runtime(ClipboardTestFakeApp).collectFacts(&app);
        app.clearWrittenBytes();

        deliverTestClipboardPacket(&app, "type=read:status=EPERM");
        try Runtime(ClipboardTestFakeApp).collectFacts(&app);

        try TestStd.testing.expect(!app.terminal_input_runtime.paste_events_enabled);
        try TestStd.testing.expectEqualStrings("\x1b[?5522l", app.writtenBytes());
        try TestStd.testing.expectEqualStrings(
            "The terminal blocked fx from reading the clipboard, so fx turned off paste events. Paste again.",
            app.notice_body.items,
        );
    }

    // Ctrl+V denial keeps mode 5522 on and uses image_commands notice.
    {
        var app = ClipboardTestFakeApp{ .alloc = alloc };
        defer app.deinit();
        app.attachWriteSink();

        try Runtime(ClipboardTestFakeApp).request(&app);
        app.clearWrittenBytes();
        deliverTestClipboardPacket(&app, "type=read:status=EPERM");
        try Runtime(ClipboardTestFakeApp).collectFacts(&app);

        try TestStd.testing.expect(app.terminal_input_runtime.paste_events_enabled);
        try TestStd.testing.expectEqualStrings("", app.writtenBytes());
        try TestStd.testing.expectEqualStrings(
            image_commands.terminal_clipboard_denied_notice,
            app.notice_body.items,
        );
    }
}

test "terminal clipboard text over target limit triggers input limit feedback" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    const oversized = try alloc.alloc(u8, ClipboardTestFakeApp.input_byte_limit + 1);
    defer alloc.free(oversized);
    @memset(oversized, 'x');

    deliverTestClipboardPacket(&app, "type=read:status=OK");
    try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", oversized[0..2048]);
    try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", oversized[2048..]);
    deliverTestClipboardPacket(&app, "type=read:status=DONE");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    try TestStd.testing.expectEqualStrings(
        "That edit exceeds the local prompt safety limit and was not applied.",
        app.notice_body.items,
    );
}

test "terminal clipboard read write failure notice includes retry instruction" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    var empty_buf: [0]u8 = .{};
    app.write_sink = .fixed(&empty_buf);
    app.terminal.test_write_sink = &app.write_sink;

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expect(!app.terminal_input_runtime.terminal_clipboard_reader.pending());
    try TestStd.testing.expectEqual(@as(usize, 1), app.notice_count);
    try TestStd.testing.expect(TestStd.mem.endsWith(u8, app.notice_body.items, "; paste again"));
}

test "terminal clipboard disable failure after denial writes warning notice" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    var empty_buf: [0]u8 = .{};
    app.write_sink = .fixed(&empty_buf);
    app.terminal.test_write_sink = &app.write_sink;

    deliverTestClipboardPacket(&app, "type=read:status=EPERM");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expect(!app.terminal_input_runtime.paste_events_enabled);
    // One note says both, since a second would take the first one's place in the status line.
    try TestStd.testing.expectEqual(@as(usize, 1), app.notice_count);
    try TestStd.testing.expectEqualStrings(paste_event_denied_disable_failed_notice, app.notice_body.items);
}

test "terminal clipboard back-to-back listings start first read and write busy notice for second" {
    const alloc = TestStd.testing.allocator;
    var app = ClipboardTestFakeApp{ .alloc = alloc };
    defer app.deinit();
    app.attachWriteSink();

    try deliverTestListing(&app, ":pw=c2VjcmV0MTIz", "text/plain");
    try deliverTestListing(&app, ":pw=c2VjcmV0NDU2", "text/plain");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
        app.writtenBytes(),
    );
    try TestStd.testing.expectEqual(@as(usize, 1), app.notice_count);
    try TestStd.testing.expectEqualStrings(image_commands.terminal_clipboard_busy_notice, app.notice_body.items);

    deliverTestClipboardPacket(&app, "type=read:status=OK");
    try deliverTestDataChunk(&app, "dGV4dC9wbGFpbg==", "first paste");
    deliverTestClipboardPacket(&app, "type=read:status=DONE");
    try Runtime(ClipboardTestFakeApp).collectFacts(&app);

    try TestStd.testing.expectEqualStrings("first paste", app.input_runtime.edit_state.input.items);
    try TestStd.testing.expect(!app.terminal_input_runtime.terminal_clipboard_reader.pending());
}
