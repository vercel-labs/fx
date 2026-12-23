//! The `/trace` report: a private diagnostic snapshot of one fx session,
//! written as JSON Lines so that a program can read it.
//!
//! ## Format
//!
//! A trace is UTF-8 text with one JSON object per line, each line ending in
//! `\n`. Every object is a record, and its first key is `type`. The first
//! record is the `fx_trace` header and the last is `end`; a file without an
//! `end` record was cut off while it was written. Records come in the order
//! below. A section with a list writes one summary record and then one record
//! per item.
//!
//! Conventions for every record:
//!
//! - A time is two fields: `<name>` is ISO 8601 UTC with milliseconds, such as
//!   `2026-11-11T19:14:21.123Z`, and `<name>_ms` is Unix time in
//!   milliseconds. Both are left out when the time is unknown or outside the
//!   years 1970 to 9999.
//! - A field with no value is left out; no field is `null`.
//! - Counts, sizes, and durations are integers; durations end in `_ms`.
//! - `source` is `parent` for the main agent, or `subagent` with a
//!   `subagent_id`.
//! - Text that may hold user, model, tool, or terminal content is marked
//!   "masked": obvious secrets in it are replaced with `[redacted]`. A byte that
//!   is not valid UTF-8 in any string is written as the text `\xNN`.
//! - Internal search tool names are written as `web_search`.
//! - A trace covers the chat it was taken in. With several instances open
//!   (`current_state.instances`), the records of model calls, tool calls,
//!   subagent turns, compaction events, output limit stops, and auto reviews,
//!   and their totals, are only that chat's. A record that names no chat,
//!   such as the safety reviewer's own model call, is in every chat's trace
//!   and totals. When fx keeps totals for more than 32 chats, a chat without
//!   its own totals writes its `session` object as {`status`: `unavailable`,
//!   `reason`: `too_many_chats`}.
//!
//! A reader skips record types and fields it does not know. Adding a type or a
//! field keeps `format_version`; removing or renaming one, or changing what a
//! field means, raises it.
//!
//! ## Records
//!
//! - `fx_trace`: `format_version` (1), `fx_version`, `git_commit`,
//!   `update_channel` (`stable` or `dev`, the build's update channel),
//!   `written_at`, and `notice`, the privacy warning.
//! - `fatal_error`: only in a crash report, right after the header: `error`,
//!   the error's name, `message`, the same plain words fx shows, and `at`, the
//!   time the error ended the session.
//! - `crash_report_truncated`: only in a crash report that was cut to fit
//!   `last_crash_max_bytes`, right before `end`: `limit_bytes`,
//!   `original_bytes` (the size before the cut), `dropped_transcript_records`
//!   (the `transcript` and `transcript_entry` records), and
//!   `dropped_other_records` (the trace log and every other record).
//! - `summary`: `os`, `arch`, `build` (`Debug`, `ReleaseSafe`, `ReleaseFast`,
//!   or `ReleaseSmall`), `model`, `fast_mode`, `permission_mode`, `workspace`.
//! - `current_state`: `session_id`, `session_dir`, `agent_step_limit`,
//!   `effort`, `input_tokens`, `output_tokens`, `web_search_requests`,
//!   `instances` (the number of open instances, each a chat); `auth`
//!   {`source`, `refreshable`, `gateway_team`, `auth_mode`, `login_storage`}; `process` {`pid`, `open_fds`,
//!   and `memory` {`pid`, `ppid`, `rss_kib`, `vsz_kib`, `elapsed`, `stat`}, or
//!   `memory_lines` with the `ps` output when it has another shape; `ps` gets
//!   2 seconds. A crash report writes `memory` as {`status`: `unavailable`}
//!   and runs no `ps`}; `worker` {`processing`, `queued`, `cancel_requested`,
//!   `pending_permission` (masked), and `wait` {`name`, `started_at`}, what
//!   the running turn waits for, when it waits}, or {`status`: `unavailable`} while
//!   another thread held the worker lock; `pending_questions` {`count`, `questions`: the first 3 as
//!   {`question` (masked), `options`, a count}}; `pending_images` {`count`,
//!   `images`: the first 3 as {`media_type`, `path` (masked)}};
//!   `project_context` {`enabled`, `loaded`, `bytes`}; `fx_trace`, whether
//!   `FX_TRACE` is on; `trace_log` (masked), the debug log path; `stream`
//!   {`active`, `chunks` (the pieces the current reply streamed to the
//!   screen: text, tables, code blocks, rules, and tool activities), `reads`,
//!   `lists`, `writes`, `edits`, `commands`, `subagents`, `last_activity`};
//!   `terminal` {`cols`, `rows`}; `metrics` {`ansi_bytes`, `full_redraws`,
//!   `debounced_resizes`, `footer_updates` (footer rows the screen wrote: all
//!   of a full repaint, and each one a frame changed), `stream_chunks` (the
//!   reply pieces the screen got in this process)}.
//! - `problems`: `count`, then that many `problem` records, each with a `kind`:
//!   `active_turn` {`processing`, `stream_active`, `queued`}: the trace was
//!   taken during a turn, so it may be partial; `interrupted_turn`
//!   {`in_flight_tool`, `completed_tools`, a count}; `session_title`
//!   {`status`, `reason`, `detail`}; `network_call`, for the newest 16 failed
//!   calls, with `call` holding the `network_call` fields; `os_error`, for
//!   the newest 3, with the `os_error` fields; `tool_call`, for
//!   the newest 5 calls that did not succeed, with `call` {`at`, `name`,
//!   `outcome`, `duration_ms`, `source`, `turn_id`, `step_id`, `cause`,
//!   `call_id`, `call_id_bytes`, `call_id_sha256`}, from the kept
//!   failures that later successful calls do not remove; `compaction` {`event`,
//!   `turn_id`, `detail`}, for the newest 3 failures; `mcp_server` {`issue`
//!   (`failed`, `retrying`, `missing_env`, `invalid_env`, or `needs_login`,
//!   raised only once fx read the saved logins),
//!   `name`, `variable`, `error` (masked), `reason`, for `needs_login` only:
//!   the newest reason in the `mcp_sign_in_event` records, left out when none
//!   is kept}; `model_catalog` {`event`,
//!   `detail`}, for the newest 3 failures; `sign_in` {`at`, `event`,
//!   `detail`}, for the newest 3 failed `sign_in_event` records;
//!   `worker_unavailable` {`reason`: `lock_busy`}, in place of `active_turn`
//!   while another thread held the worker lock.
//! - `in_flight_calls`: `count`, the model requests and tool calls that have
//!   started and not ended, at most 32, and `untracked`, the calls this
//!   process could not list because 32 were open. Then an `in_flight` per
//!   call: `kind` (`model_request` or `tool_call`), `name` (the model or the
//!   tool), `call_id`, `source`, `turn_id`, `step_id`, `try`, `phase`
//!   (`waiting_for_output` or `streaming` for a request, `running` for a
//!   tool), `started_at`, `age_ms`, and when known `first_output_at`,
//!   `last_progress_at`, and `deadline_at`.
//! - `last_shutdown`: `status` (`recorded`, `none`, or `unreadable`),
//!   `total_ms`, `recorded_at`, optional `pid` and `session_id` (when recorded),
//!   and `stages`, a list of {`name`, `step_ms`}.
//!   `finished_prompts_settle`, `children_close` and `session_close` can also
//!   have `steps` with those fields. They are part of the stage total; times
//!   for the same operation across multiple children are added together.
//!   `index_lock_wait` appears only if the file lock was busy.
//! - `last_crash`: `status` (`recorded`, `none`, `too_large`, `unreadable`, `stale`, `future`, or `undated`), the crash
//!   report that `writeCrashReport` saved. A missing file is `none`, and a file
//!   that cannot be read is `unreadable`. When `recorded`: `error`, `message`,
//!   and `pc_offset` when present (from the `fatal_error` record), `at` and
//!   `at_ms`, `fx_version` and `git_commit` (from the header), `records` (the
//!   lines embedded), and `skipped` (the lines that are not JSON objects). Then
//!   a `last_crash_record` per embedded line, with the line's object as
//!   `record`.
//! - `coverage`: `covers` (`this_process`: the call, tool, and event records
//!   hold only what this fx process recorded) and `turn_ids` (`this_process`:
//!   turn and step ids count from 1 in each process). A resumed session also
//!   has `restored_turns`, the turns the session held before this process,
//!   and `restored_saved_at`, when it was saved, so a trace with no calls is
//!   not read as a session that did no work.
//! - `compaction`: `retained`, `failed`, `overwritten_before`, the events the
//!   bounded ring dropped; then a `compaction_event` per retained event:
//!   `at`, `sequence`, `event`, `turn_id`, `step_id`, `subagent_id`, `failed`,
//!   `detail`, and `truncated`, whether the detail was cut when recorded.
//!   These are recorded even when `FX_TRACE` is off. A `detail` holds
//!   internal counters and names, and for a failed summary request the
//!   provider's error text, which is masked when it is recorded, so the trace
//!   does not mask it again.
//!   The `compaction` record also has `kept_failures`, the failed events
//!   kept apart from the ring, at most 32, which later events never push out
//!   (0 when none failed), and `session_failures`, every failed event this
//!   session. Then a `failed_compaction_event` per kept failure, oldest
//!   first, with the `compaction_event` fields and the same `sequence`; the
//!   `compaction` problems come from these.
//! - `interrupted_turn`, only when the last turn was interrupted by the user:
//!   `in_flight_tool`, `in_flight_args` (masked, the first 1200 bytes),
//!   `in_flight_args_bytes`, and `completed_tools`, a list of names. A
//!   `web_fetch` call, and a toolbox run that may hold its URL, has no
//!   `in_flight_args` or `in_flight_args_bytes`.
//! - `key_stops`: `retained`, the stop keys the bounded ring holds for this
//!   chat, at most 16; `capacity`; and `overwritten_before`, the stop keys
//!   since fx started, in any chat, that the ring no longer holds. A stop
//!   key is a Ctrl+C or Esc in the composer that stops the work the screen
//!   shows (`InterruptRuntime.cancelActiveOperation`). Only stop keys are
//!   recorded. Any other stop has no record, whatever made it, such as a key
//!   on a prompt or a wait card, an Esc that drops a waiting `/compact`, a
//!   Ctrl+C that withdraws a prompt before its turn shows, or a stop that no
//!   key makes. Then a `key_stop` per kept
//!   one, oldest first: `at`, `sequence`, `key` (`ctrl_c`, `esc_esc`, or
//!   `esc`, the one Esc that ends a failed request that waits for the
//!   person), `esc_gap_ms` (`esc_esc` only: the time between the two
//!   presses), `stopped` (`turn`, `compaction`, `provider_preparation`,
//!   `hook`, `skills_install`, or `nothing` when the work had already
//!   ended), `source` with `subagent_id` (the screen that took the key), and
//!   `turn_id`, the turn it stopped, which its cancelled `network_call` and
//!   tool calls name too. Recorded even when `FX_TRACE` is off, with no key
//!   bytes or typed text.
//! - `session_title`: `setting`, `title` (masked; left out when there is
//!   none), and `generation` {`status`, `session`, `model`, `reason`,
//!   `detail`, `elapsed_ms`}.
//! - `subagents`: `open`, the open subagents; `turns_retained` and
//!   `turns_total`, the subagent turns the bounded ring holds and the ones
//!   started this session; `registry_error`, when a host's registry could
//!   not be read; `registry` {`status`: `unavailable`, `reason`:
//!   `lock_busy`} while another thread held a host's locks, or {`status`:
//!   `skipped`, `reason`: `crash_report`} in a crash report, which reads no
//!   registry, and then each `activity` and `last_outcome` that the registry
//!   would say is `unknown`; `unmatched_subagent_ids`, the
//!   `subagent_id`s in the tool-call window whose turn the ring no longer
//!   holds. Then a `subagent`
//!   per open subagent, in the order they started, and per other subagent
//!   session with retained turns, such as a closed one: `open`, `name` (left
//!   out for a one-off), `session_id`, the name of its folder in the session
//!   store, `profile`, `state` (what the agent list says: `needs_approval`,
//!   `has_question`, `needs_you`, `working`, `finished`, `failed`,
//!   `stopped`, or `idle`; `unavailable` while another thread held its worker
//!   lock),
//!   `activity` (its host's work phase: `idle`, `running`,
//!   `awaiting_approval`, `interrupted`, `finished`, `closing`, or `unknown`
//!   when its host's registry has no entry for it), `last_outcome`
//!   (`completed`, `failed`, `cancelled`, `interrupted`, `lost`, `none`
//!   before its first work ends, or `unknown`), `last_reason` (masked), why
//!   that work failed, `model`, `effort`, `title` (masked), `status`
//!   (masked), its status row, such as a failed request that waits for the
//!   user, `task` (masked), the start of its newest retained turn's prompt:
//!   at most 240 bytes, without part of a secret that cut would split, and
//!   left out when none of it is kept, and `task_bytes`, that prompt's whole
//!   length,
//!   `turns_retained`,
//!   `turns_omitted`, and `tool_calls` {`retained`, `not_succeeded`}, its
//!   calls in the tool-call window. A subagent that is not open has only
//!   `open`, `name` (when recorded), `session_id`, and the fields from `task` on. Masked text is cut
//!   at 400 bytes; a cut `last_reason`, `title`, or `status` comes with
//!   `<name>_bytes`, its whole masked length. A secret that a display cut
//!   short and marked with `...` or `…` is masked too.
//!   After each `subagent` comes a `subagent_turn` for each of its newest 8
//!   retained turns, newest first: `session_id`, `source` with the
//!   `subagent_id` that the turn's `tool_call`, `network_call`, and
//!   `compaction_event` records carry, `outcome` (`running`, or how the turn
//!   ended, such as `completed` or `failed`), `model`, `effort`,
//!   `started_at`, and `duration_ms` once it ended.
//! - `network`: `retained`, `ok`, `errors`, `avg_ms`, `min_ms`, `max_ms`;
//!   `session` {`calls`, `ok`, `errors`, `total_ms`}, totals that the bounded
//!   ring does not limit; `complete`, whether the ring holds every call, and
//!   when it does not, `oldest_retained_at`; `restored_history` (true for a
//!   resumed session, whose earlier calls are not in the totals, so
//!   `complete` is false); `turns_retained`,
//!   `turns_evicted`. Then a `network_turn` per retained turn: `turn_id`,
//!   `calls`, `errors`, `subagent_calls`, `total_ms`, `first_started_at`.
//!   Then a `network_call` per retained call, oldest first: `at`, `model`,
//!   `kind` (`gateway` for every model call, whatever its provider,
//!   `auto_review` for safety reviewer calls, or `web_search` or
//!   `web_fetch_target`), `provider` (model calls only: the
//!   provider the call went to, `gateway`, `google`, `codex`, `grok`, or a
//!   custom connection's id), `source`, `error`, `status`, `duration_ms`
//!   (wall-clock milliseconds),
//!   optional `awake_ms` (elapsed awake clock milliseconds), optional
//!   `request_bytes`, `response_bytes`, optional `host` (hostname only),
//!   `dns_error`, `so_error`, `x_vercel_id`, `delivery` (`definitely_unsent`
//!   or `possibly_sent`), and `backoff_step` and `offline_step` (emitted on
//!   gateway calls whenever non-null, including `0`, and omitted on unrelated
//!   calls), `input_tokens` and `output_tokens` (each left out when
//!   the reply reported no usage, so 0 is a reported zero),
//!   `web_search_requests` (web search calls only), `stop_reason`, `provider_stop_reason`, `turn_id`, `step_id`, and
//!   the masked `gateway_error`, `gateway_schema`, and `request_shape`. A
//!   gateway call that got a provider result also has `generation_id` (the
//!   gateway's ID for the generation), `served_by` (the provider that served
//!   it), and `effort` (the reasoning effort the request sent). The first two
//!   are cut to 256 bytes and `effort` to 64; each is left out when unknown or
//!   unsent. A call whose reply reported prompt cache use has
//!   `cache_read_tokens` and `cache_write_tokens`, and a gateway call that
//!   streamed reasoning, text, or a tool call's start has `first_output_ms`,
//!   the time from its start to that output, even when it then failed or was
//!   cancelled. Web search calls have none of the three.
//!   A reply that came back with status 200 but did not answer its request
//!   has `outcome`: `interrupted` (it stopped before its finish),
//!   `provider_failure`, or `invalid_completion`; it is a failed call. A reply
//!   that a provider error ended has the provider's masked words in
//!   `gateway_error`, also when its status was 200, and `failure_cause`, the
//!   gateway's class of that error (`gateway_stream_timeout`,
//!   `non_retryable`, `rate_limited`, `uncoded_error`, or
//!   `unexplained_error_finish`), which decides whether fx sends the request
//!   again: `non_retryable` ends the try with no resend. A call
//!   that steering cancelled, when the turn went on with the steering, has
//!   `outcome` `replaced_by_steering` and keeps its `error` (`Cancelled`); it
//!   is not a failed call, and the `network` record and its `session` count
//!   it in `replaced`, not in `ok` or `errors`. Each
//!   send of a turn's request has `try`, its number among the sends of that
//!   request, and a failed one has `recovered_on_try` when a later try of the
//!   same request answered and the ring holds it.
//!   The `network` record also has `kept_failures`, the failed calls kept
//!   apart from the ring, at most 64 on native builds (32 on wasm), which later successful calls never
//!   push out (0 when none failed); `session.errors` counts every failed
//!   call. Then a `failed_network_call` per kept failure, oldest first, with
//!   the `network_call` fields; the `network_call` problems come from these.
//!   The `network` record also has `os_errors`, the network calls this
//!   session that failed with an OS error code that Zig has no name for and
//!   reports as `Unexpected`. Then an `os_error` per kept one, at most 16,
//!   oldest first: `at`, `call` (`lookup`, `connect`, `read`, `write`,
//!   `receive`, or `send`), and the code as `errno` and `errno_name`, such as
//!   `EINVAL`, when the call left one; a `lookup` has none. A request that
//!   failed with the error `Unexpected` in one of those calls has an
//!   `os_error` near the time it ended.
//!   The `network` record also has `net_steps`, the connection open steps
//!   begun this session. Then a `net_step` per kept one, at most 32, oldest
//!   first: `kind` (`lookup`, a DNS lookup; `connect`, one TCP connect;
//!   `open`, a request's whole connection open, with any proxy tunnel and
//!   TLS), `target` (the host name with key-bearing hosts replaced by
//!   `[redacted]`, or for a `connect` the IP address and port), `started_at`,
//!   `duration_ms` (measured on the `.awake` clock, unlike
//!   `network_call.duration_ms`, which is wall-clock time paired with
//!   `awake_ms`), and `result` (`ok`, an error name,
//!   or `running` for a step that had not ended when the trace was taken,
//!   whose `duration_ms` is its time so far). When an `open` lasts much
//!   longer than the `connect` that started with it, the rest of its time
//!   went to the proxy tunnel or to TLS.
//! - `model_catalog`: `cache` {`state`, `entries`, `last_attempt_age_ms`, and
//!   after a failure `failure`, `retryable`, `http_status`,
//!   `anonymous_fallback`}; `selected_model` {`model`, `image_input`,
//!   `vision`, `file_input`, `tool_use`, `context_window`}; `events`. Then a
//!   `model_catalog_event` per event: `at`, `sequence`, `event`, `failed`,
//!   `detail`, `truncated`. Catalog events are recorded even when `FX_TRACE`
//!   is off.
//!   The `model_catalog` record also has `kept_failures`, the failed events
//!   kept apart from the ring, at most 32, which later events never push out
//!   (0 when none failed), and `session_failures`, every failed event this
//!   session. Then a `failed_model_catalog_event` per kept failure, oldest
//!   first, with the `model_catalog_event` fields and the same `sequence`;
//!   the `model_catalog` problems come from these.
//! - `sign_in`: `events`, the events the bounded ring holds, at most 32;
//!   `session_events`, every event this session; `kept_failures`, the failed
//!   events kept apart from the ring, at most 32, which later successful
//!   events never push out (a newer failure replaces the oldest);
//!   `session_failures`, every failed event this session. Then a
//!   `sign_in_event` per retained event, oldest first: `at`, `sequence`,
//!   `event`, `failed`, `detail`, and `truncated`, whether the detail was cut
//!   when recorded. Then a `failed_sign_in_event` per kept failure, oldest
//!   first, with the same fields and `sequence`. `event` is `lock_wait`, a
//!   wait for the fx login's `auth.lock` that every fx process sharing the
//!   login takes (`outcome` `taken`, `given_up`, or the name of another lock
//!   error, `waited_ms`, and for a failure `limit_ms`);
//!   `refresh`, one refresh of the saved fx login (`mode`, then `outcome`
//!   `rotated` or `saved_login_used` with `saved_expired` and `ms`,
//!   `failed` with the `step` and `err` where it stopped and `ms`, or
//!   `no_saved_login` with only the `step`, `lock` or `load`, that found no
//!   login); `issuer`, its request to the issuer (`outcome` `rotated` with
//!   `ms`, or `failed` with the `step` and `err` where it stopped, `ms`, and
//!   `login_deleted`, whether fx deleted the saved login after the request
//!   failed); `team_list`, a loaded team list (`outcome` `loaded`, `teams`,
//!   `pages`, and `limited`, the teams it marks limited); `team_check`, a
//!   team fx cannot use as it is (`team`, its row in the list counted from 1,
//!   then `outcome` `refused`, `busy`, `needs_sso`, or `needs_sign_in`, with
//!   `reason`, `http_status`, and `tries`; or `outcome` `time_limit` with
//!   `limit_ms` and `unchecked`, the teams still unanswered when the checks
//!   stopped); `team_sso`, a team's own
//!   sign-in, such as its SAML single sign-on (`outcome` `opened`,
//!   `signed_in` with the `plan`, `selected`, `revoke_failed`, `cancelled`,
//!   or `failed` with `err`); `sign_in_start`, a sign-in the person asked
//!   to open that fx refused (`outcome` `refused`, `provider`, and `reason`:
//!   `prompt_waits` while a prompt that passed its credential check or is
//!   queued waits to start, `work_active` while work runs or is queued, or
//!   `preparation` while a provider's preparation runs); or `prompt`, a prompt that stopped for its
//!   credential or went on after a sign-in (`outcome`, then `screen` `main` or `subagent`:
//!   `credential_failed` with `source`, `reason`, `retryable`, `err`, and
//!   `notice` `shown` or `not_shown`, but no `turn_id`; `waits_for_sign_in`
//!   with `turn_id`, when fx holds the prompt for a sign-in after a failed
//!   credential or a failed or cancelled provider or team preparation; or
//!   `resumed` with `turn_id` and `trigger`: `auth_completion` after a
//!   sign-in, `submit` when Enter found the credential current, or `retry`
//!   when Enter started a new refresh). A `detail` holds only these names,
//!   counts, and durations, never a token or an account. Sign-in events are
//!   recorded even when `FX_TRACE` is off.
//! - `tool_calls`: `retained`, `outcomes` {`succeeded`, `rejected`,
//!   `command_failed`, `tool_failed`, `runtime_failed`}, `total_ms`, `session`
//!   {`calls`, `outcomes`, `total_ms`}, `complete` (false for a resumed
//!   session, with `restored_history` true, as for `network`),
//!   `web_search_retained`,
//!   `failed_retained`, the number of `failed_tool_call` records, and
//!   `failed_complete`, whether they hold every call this session that did
//!   not succeed.
//!   Then a `tool_call` per retained local call, oldest first: `at`, `name`,
//!   `outcome`, `duration_ms`, `source`, `cause` (only for a call that did not
//!   succeed because an MCP server refused its parameters: which arguments it
//!   rejected, masked), `args` (masked), `args_bytes`, `args_omitted_bytes`; a call that succeeded has `result_preview` (masked,
//!   its first useful line, at most 180 bytes) and `result_bytes`, and any
//!   other call has `result` (masked), `result_bytes`, and
//!   `result_omitted_bytes`. A `web_fetch` call, and a toolbox run that may
//!   hold its URL, has no arguments or result.
//!   A call has `call_id`, the provider's ID for it, which the call's records
//!   in the session's `log.jsonl` also carry, when the provider gave one. An
//!   ID longer than 128 bytes keeps its first bytes in `call_id` and adds
//!   `call_id_bytes`, its whole length, and `call_id_sha256`, the first 20
//!   bytes of the whole ID's SHA-256 in hex, which tells apart IDs that share
//!   their first bytes and matches the ID in `log.jsonl`. A call has
//!   `turn_id` and `step_id`, those of the `network_call` whose reply asked
//!   for it, when fx knows them. A call that did not succeed has
//!   `failure_kept` (true) when the trace also has its `failed_tool_call`
//!   record.
//!   Then a `web_search_call` per provider-run search: `status` (`ok`, `err`,
//!   or `pending`).
//!   Then a `failed_tool_call` per kept failure, oldest first: the newest 32
//!   calls that did not succeed, which later successful calls do not remove.
//!   Each has `at`, `name`, `outcome`, `duration_ms`, `source`, `turn_id`,
//!   `step_id`, `cause`, `call_id`, `call_id_bytes`, and `call_id_sha256` as
//!   a `tool_call` has them; `dir`, the folder the tool ran
//!   against, where a shell call runs when its arguments name no `cwd`; for a
//!   `shell` run whose command ran with the startup files the snapshot holds,
//!   which means admission resolves it to the user environment of the login
//!   shell, as for the default profile, `redefined`, the entries of the
//!   `shell` record's `redefined` list that its arguments name, left out when
//!   there are none;
//!   and `args` and `result` (each masked), with `args_bytes` and
//!   `result_bytes`. Each keeps up to 8 KiB of its value: a longer value keeps
//!   its first bytes in `args` or `result` and its last bytes in `args_tail`
//!   or `result_tail` (masked), and counts the bytes between them in
//!   `args_omitted_bytes` or `result_omitted_bytes`. A `web_fetch` call, and a
//!   toolbox run that may hold its URL, has no arguments or result.
//! - `permissions`: `grants`; then a `permission_grant` per grant: `tool`,
//!   `target` (masked). A report whose authority lock another thread held
//!   writes `status` (`unavailable`) and `reason` (`lock_busy`) in place of
//!   `grants`, and no `permission_grant`.
//! - `auto_reviews`: the auto-mode safety reviews this session. `reviews`
//!   counts the reviews fx made or tried, `outcomes` {`clear`, `caution`,
//!   `unavailable`, `held`, `error`} splits them, and `reused` counts the
//!   holds fx reused from an earlier review in the same turn without a new
//!   one; `held_retained`, `held_complete`, `recent_retained`,
//!   `recent_complete`. Then a `held_auto_review` for each of the newest 32
//!   reviews that did not clear, which cleared reviews never push out, and an
//!   `auto_review` for each of the newest 64 reviews; a review can be in both
//!   lists. Each, oldest first: `at`, `outcome`, `risk` (`low`, `medium`,
//!   `high`, or `critical`, when the reviewer decided), `reason` (why no
//!   decision came, or the error's name), `tool`, `origin` (`root` or
//!   `subagent`), `reused`, `elapsed_ms` (left out for a reused hold),
//!   `attempts` (each send to the reviewer: `result`, optional `started_at`
//!   when recorded, `elapsed_ms`, `error`,
//!   `http_status`, and `gateway_reason`, AI Gateway's masked reason for a
//!   refused send, at most 160 bytes), `attempts_omitted`, `call_id`,
//!   `call_id_bytes` and `call_id_sha256` as a `tool_call` has them,
//!   `action_kind` (`command`, `shell_input`, `file_mutation`, or `tool`;
//!   left out when no review started and the call's arguments stand in for
//!   the action), `action` (masked; the first 240 bytes of the
//!   command, file path, or tool arguments), `action_bytes`,
//!   `action_omitted_bytes`, `rationale` (masked; the reviewer's, at most
//!   1024 bytes), `rationale_bytes`, `rationale_omitted_bytes`. Reviews are
//!   recorded even when `FX_TRACE` is off.
//! - `git`: the workspace's git state, read through safe git within 3
//!   seconds in all. A crash report writes only {`status`: `skipped`, `reason`:
//!   `crash_report`} and runs no git. `refused`, why fx won't run git here; or `error`:
//!   `timeout` when the 3 seconds passed (with `timeout_ms`), `signal` when
//!   a signal ended a git command (with `signal`, its number), or why git
//!   could not run. With `timeout` or `signal`, `unfinished` maps each field
//!   git did not finish to `timeout` or `signal`; a git command still
//!   running at the limit is ended with its process group, the commands
//!   after it do not start, and the record keeps what finished. Then
//!   `repository` (left out when unfinished), and in a repository `branch`
//!   (left out when HEAD is detached or unborn) and these lists of git's
//!   lines, each left out when git printed nothing, failed, or printed more
//!   than 1 MiB: `status` (`git status --short --branch`, at most 60
//!   lines), `commits` (the last 5, one line each), `staged` and `unstaged`
//!   (`git diff --stat`, at most 30 lines each). A list that was cut has
//!   `<name>_lines_omitted`.
//! - `settings`: what the settings files and `FX_*` variables set, as
//!   `fx config list --show-origin` prints it. `set`, `omitted` past the
//!   first 200, `unknown_keys`; or `unreadable`, the file fx could not parse,
//!   with `reason`; or `error`. Then a `setting` per setting, lowest
//!   precedence first: `key`, `value` (masked, as `fx config list` prints
//!   it), `origin` (`global`, `workspace`, `project`, `env`, or `default`),
//!   `file` or `variable`, and `workspace` for a workspace override. Then an
//!   `unknown_setting` per key fx does not know: `key`, `file`.
//! - `skills`: `found`, `omitted` past the first 400, `load_problems`. Then
//!   a `skill` per skill fx found: `name` (masked), `source`; then a
//!   `skill_problem` per skill or skills folder fx could not load: `scope`
//!   (`candidate` or `root`), `path` (masked), `source`, `cause`
//!   (`invalid_metadata`, `linked_candidate_unavailable`, `link_not_followed`,
//!   `unreadable`, or `oversized`), and for invalid metadata `metadata`, what is wrong with it.
//!   Every git line, setting key and value, skill name, and path is cut to
//!   400 bytes; a cut one ends in ` ... (<n> bytes)` with its full size.
//! - `runtime_context`: `term`, `term_program`, `lang` (each left out when
//!   unset), `tmux`, `cmux`, `mcp_servers`, `mcp_saved_logins` (`read` or
//!   `not_read`, left out with no MCP host); then an `mcp_server` per server:
//!   `name`, `state`, `transport`, `tools`, `signed_in`, `needs_login`,
//!   `error` (masked). A report does not wait for fx to read the saved MCP
//!   logins. Until it has, `mcp_saved_logins` is `not_read`, every
//!   `mcp_server` leaves out `signed_in` and `needs_login`, which are not
//!   known yet, and no `mcp_server` problem says a server needs a login.
//! - `mcp_sign_ins`: `retained`, `dropped`, and `capacity`: how MCP sign-ins
//!   ended in this process, kept in a bounded ring that drops the oldest event
//!   and counts it. Then an `mcp_sign_in_event` per retained event, oldest
//!   first: `at`, `sequence`, `server`, `kind` (`signed_in`,
//!   `signed_in_unchecked`, `sign_in_failed`, `needs_login`, or `not_saved`),
//!   and `reason`, a fixed word: `none`, why a login is needed (`no_login`,
//!   `login_refused`, `refresh_refused`, `more_scopes`), why a sign-in ended
//!   without a token (`discovery`, `registration`, `response`, `mismatch`,
//!   `redemption`, `cancelled`, `refused`, `insecure_endpoint`,
//!   `internal_endpoint`, or `metadata_not_json`), or what fx itself did
//!   (`browser_timeout`, `signed_out`, `config_changed`, `store_unreadable`,
//!   or `store_write_failed`). These are recorded even when `FX_TRACE` is
//!   off, and hold no text a server sent.
//! - `shell`: how fx starts the agent's shell commands in the user's own
//!   environment, and what the user's startup files change in them.
//!   `login_shell`, the configured login shell, left out when unknown;
//!   `runs`, the shell fx runs them with, which differs when fx does not
//!   support the login shell; `start`, how a command starts: `snapshot_replay`
//!   (restored from the snapshot of the startup files' aliases and
//!   functions), `recapture` (the next command captures the startup files
//!   again, since they changed or a reload was asked), `full_startup` (every
//!   command reads the startup files, since the capture failed), `capturing`
//!   (the first command is capturing them), `not_started` (no command yet),
//!   or `unavailable`, with `start_error`; `start_command`, the shell's
//!   command line before `-c`; `snapshot` {`state` (`empty`, `capturing`,
//!   `ready`, or `failed`), then `failure` when it failed, else `dirty` and
//!   `names`, the number of aliases and functions}; and, only when the
//!   snapshot is ready, `redefined`, the common commands such as `ls` or
//!   `cat` that the startup files redefine, a list of {`name`, `kind`
//!   (`alias` or `function`), `alias_of` (masked), the first word an alias
//!   runs, left out when it is not plain text}. Alias and function bodies are
//!   never in the trace.
//! - `renderer_state`: `layout`, `cursor`, `transcript`, `projection`,
//!   `replaceable`, and `shadow_grid` with `visible_rows`, a list of {`row`,
//!   `text` (masked, with the pieces of a secret that a wrap splits also
//!   masked; all `[redacted]` past 1024 distinct secrets, and from the first
//!   row that finds the piece compare budget spent onward)}; `shadow_grid` is
//!   left out when fx has none.
//! - `renderer_events`: `retained`, `capacity`, `overwritten_before`; then a
//!   `renderer_event` per event: `at`, `sequence`, `kind`, `detail` (masked),
//!   `truncated`. These are internal rendering decisions, not what the
//!   terminal showed, except `surface` events: each names the surface on top
//!   of the footer, the one the keys go to, when a frame changed it, as
//!   `surface=<name> was=<name> cols=<n> rows=<n>`. A name is `composer`,
//!   `full_transcript`, `file_approval`, `approval`, `question`,
//!   `wait_card`, `compact_command`, or a picker, such as `models`, `slash`,
//!   or `file`. `status` events record footer worker status transitions using
//!   only enum tags and attempt counts (such as `waiting attempt=2 cause=offline`,
//!   `retrying attempt=2`, `api_status`, or `cleared`). They never hold keys or text the person typed.
//! - `transcript`: `entries` in the transcript and `emitted`; then a
//!   `transcript_entry` per entry that has text: `at`, `kind` (`raw`, `user`,
//!   `assistant`, `assistant_table`, `assistant_code_block`,
//!   `assistant_thematic_rule`, or `semantic_notice`), and `text` (masked),
//!   with ANSI escapes, blank lines, and banner lines removed. A command output
//!   entry's rows are masked with the values of the output lines that fx keeps
//!   for it, so a piece of a secret that a wrap split is masked. They read
//!   `[redacted]` when fx no longer keeps the line, when it holds more than 1024
//!   distinct secrets, or when the piece compare budget is spent while they are
//!   masked.
//! - `trace_log`, only when a debug trace log is set and not empty: `path`
//!   (masked), `bytes` read from its end (at most 6 KiB), `older_lines_cut`
//!   (true when the byte limit or the line limit left out an older line),
//!   `lines`; then a `trace_log_line` per line, at most 80: `text` (masked).
//! - `end`: `records`, the number of records before it.
//!
//! ## Adding a record type
//!
//! Pick a snake_case `type`, add it to the list above, and write it in
//! `build` with `begin`, the field helpers of `Records`, and `end`. A summary
//! record whose counts are known only after its items are written collects
//! them in a `Buffer` first, as `writeProblems` does.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const agents = @import("../agents/agents.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_lifecycle = @import("app_lifecycle.zig");
const provider_runtime = @import("provider_runtime.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");
const testing_event = @import("../shared/testing_event.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const local_time = @import("../shared/local_time.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const mcp_tool_result = @import("../mcp/tool_result.zig");
const permissions = @import("../permissions/permissions.zig");
const cli_config = @import("../cli/cli_config.zig");
const config_runtime = @import("../config/config_runtime.zig");
const settings_entries = @import("../config/settings_entries.zig");
const output_contracts = @import("../output/output_contracts.zig");
const git_context = @import("../github/git_context.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const shell_resolver = @import("../terminal/shell_resolver.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const display_width = @import("../shared/display_width.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const types = @import("../shared/types.zig");
const assistant_presentation = @import("../agent/assistant_presentation.zig");
const transcript_blocks = @import("../../ui/render_engine/transcript_blocks.zig");
const crash_panic = @import("crash_panic.zig");

pub const format_version: u32 = 1;

pub const notice_text = "Private diagnostic report. It may include prompts, file paths, command output, and file snippets.";
const tool_args_max_bytes: usize = 1200;
const result_preview_max_bytes: usize = 180;
const pending_items_shown: usize = 3;
const network_problems_shown: usize = 16;
const os_error_problems_shown: usize = 3;
const tool_problems_shown: usize = 5;
const compaction_problems_shown: usize = 3;
const model_catalog_problems_shown: usize = 3;
const sign_in_problems_shown: usize = 3;
const output_limit_problems_shown: usize = 5;
const trace_tail_bytes: usize = 6 * 1024;
const trace_line_preview_bytes: usize = 1024;
const trace_line_search_cap_bytes: usize = 64 * 1024;
const trace_line_truncated_marker = "... [truncated]";
const trace_max_lines: usize = 80;

const OptText = struct { v: []const u8 };
const Masked = struct { v: []const u8 };
const MaybeMasked = struct { v: ?[]const u8 };
const OptMasked = struct { v: []const u8 };
const MaskedTool = struct { v: []const u8 };
const OptMaskedTool = struct { v: []const u8 };
const NonZeroU64 = struct { v: u64 };
const TimeMs = struct { v: i64 };
const OptTimeMs = struct { v: ?i64 };
const SourceId = struct { v: u64 };

fn boolVal(v: bool) bool {
    return v;
}
fn textVal(v: []const u8) []const u8 {
    return v;
}
fn maybeText(v: ?[]const u8) ?[]const u8 {
    return v;
}
fn optText(v: []const u8) OptText {
    return .{ .v = v };
}
fn maskedVal(v: []const u8) Masked {
    return .{ .v = v };
}
fn maybeMasked(v: ?[]const u8) MaybeMasked {
    return .{ .v = v };
}
fn optMasked(v: []const u8) OptMasked {
    return .{ .v = v };
}
fn u64Val(v: u64) u64 {
    return v;
}
fn optU64(v: ?u64) ?u64 {
    return v;
}
fn nzU64(v: u64) NonZeroU64 {
    return .{ .v = v };
}
fn optI64(v: ?i64) ?i64 {
    return v;
}
fn timeMs(v: i64) TimeMs {
    return .{ .v = v };
}
fn optTimeMs(v: ?i64) OptTimeMs {
    return .{ .v = v };
}
fn sourceId(v: u64) SourceId {
    return .{ .v = v };
}

const FieldKind = enum(u8) {
    text,
    maybe_text,
    opt_text,
    masked,
    maybe_masked,
    opt_masked,
    masked_tool,
    opt_masked_tool,
    u8,
    u16,
    u32,
    u64,
    opt_u64,
    nz_u64,
    i32,
    i64,
    opt_i64,
    boolean,
    time,
    opt_time,
    source,
    parsed,
};

fn fieldKindFor(comptime T: type) FieldKind {
    return switch (T) {
        []const u8, []u8, [:0]const u8 => .text,
        ?[]const u8, ?[]u8, ?[:0]const u8 => .maybe_text,
        OptText => .opt_text,
        Masked => .masked,
        MaybeMasked => .maybe_masked,
        OptMasked => .opt_masked,
        MaskedTool => .masked_tool,
        OptMaskedTool => .opt_masked_tool,
        u8 => .u8,
        u16 => .u16,
        u32 => .u32,
        u64 => .u64,
        usize => if (@sizeOf(usize) == 8) .u64 else .u32,
        ?u64 => .opt_u64,
        NonZeroU64 => .nz_u64,
        i32 => .i32,
        i64 => .i64,
        ?i64 => .opt_i64,
        bool => .boolean,
        TimeMs => .time,
        OptTimeMs => .opt_time,
        SourceId => .source,
        std.json.Value => .parsed,
        else => @compileError("unsupported trace_report field type: " ++ @typeName(T)),
    };
}

fn fieldStream(comptime Row: type) []const u8 {
    const info = @typeInfo(Row).@"struct";
    comptime var total: usize = 0;
    inline for (info.field_names) |fname| total += 4 + fname.len;
    comptime var out: [total]u8 = undefined;
    comptime var pos: usize = 0;
    inline for (info.field_names, info.field_types) |fname, ftype| {
        const off: u16 = @intCast(@offsetOf(Row, fname));
        out[pos] = @backingInt(fieldKindFor(ftype));
        out[pos + 1] = @truncate(off);
        out[pos + 2] = @truncate(off >> 8);
        out[pos + 3] = @intCast(fname.len);
        @memcpy(out[pos + 4 ..][0..fname.len], fname);
        pos += 4 + fname.len;
    }
    const final = out;
    return &final;
}

/// Joins `prefix` and `suffix` into `buf` without allocating.
fn joinKey(buf: []u8, prefix: []const u8, suffix: []const u8) []const u8 {
    std.debug.assert(prefix.len + suffix.len <= buf.len);
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..suffix.len], suffix);
    return buf[0 .. prefix.len + suffix.len];
}

/// Writes trace records, one JSON object per line. `begin` starts a record
/// with its `type`, the field helpers add typed fields, and `end` finishes
/// the line. Every string goes through `text` or `masked`, which make it valid
/// UTF-8, because `std.json.Stringify` writes a byte slice that is not valid
/// UTF-8 as an array of numbers instead of a string.
const Records = struct {
    out: *std.Io.Writer,
    arena: std.mem.Allocator,
    json: std.json.Stringify,
    count: usize = 0,
    /// The saved crash report that this trace includes, set by `writeLastCrash`.
    included_crash: ?IncludedCrash = null,
    /// A `/trace` job's cancel flag, which a long part checks as it goes, so exit does not wait for it.
    cancel: ?*const std.atomic.Value(bool) = null,

    /// error.Canceled once the job that writes these records was cancelled.
    fn stopIfCancelled(self: *const Records) error{Canceled}!void {
        const flag = self.cancel orelse return;
        if (flag.load(.acquire)) return error.Canceled;
    }

    fn init(out: *std.Io.Writer, arena: std.mem.Allocator) Records {
        return .{ .out = out, .arena = arena, .json = .{ .writer = out } };
    }

    noinline fn begin(self: *Records, record_type: []const u8) !void {
        self.json = .{ .writer = self.out };
        try self.json.beginObject();
        try self.json.objectField("type");
        try self.json.write(record_type);
    }

    noinline fn end(self: *Records) !void {
        try self.json.endObject();
        try self.out.writeByte('\n');
        self.count += 1;
    }

    /// Starts an object written on its own, as the value in a place that a
    /// snapshot left for it. `endObject` ends it.
    noinline fn beginValue(self: *Records) !void {
        self.json = .{ .writer = self.out };
        try self.json.beginObject();
    }

    /// The bytes written so far, which is where the next byte goes: the
    /// report's writer keeps every byte (`std.Io.Writer.Allocating`).
    fn offset(self: *const Records) usize {
        return self.out.end;
    }

    noinline fn beginObject(self: *Records, name: []const u8) !void {
        try self.json.objectField(name);
        try self.json.beginObject();
    }

    noinline fn endObject(self: *Records) !void {
        try self.json.endObject();
    }

    noinline fn beginArray(self: *Records, name: []const u8) !void {
        try self.json.objectField(name);
        try self.json.beginArray();
    }

    noinline fn endArray(self: *Records) !void {
        try self.json.endArray();
    }

    /// Starts an object inside an array.
    noinline fn beginItem(self: *Records) !void {
        try self.json.beginObject();
    }

    noinline fn endItem(self: *Records) !void {
        try self.json.endObject();
    }

    /// A string inside an array.
    noinline fn itemText(self: *Records, value: []const u8) !void {
        try self.json.write(try validUtf8(self.arena, value));
    }

    noinline fn text(self: *Records, name: []const u8, value: []const u8) !void {
        try self.json.objectField(name);
        try self.json.write(try validUtf8(self.arena, value));
    }

    /// Text with obvious secrets replaced by `[redacted]`.
    noinline fn masked(self: *Records, name: []const u8, value: []const u8) !void {
        try self.text(name, try text_utils.maskSecretsCutShort(self.arena, value));
    }

    /// Text that is left out when it is empty.
    noinline fn optionalText(self: *Records, name: []const u8, value: []const u8) !void {
        if (value.len > 0) try self.text(name, value);
    }

    /// Masked text that is left out when it is empty.
    noinline fn optionalMasked(self: *Records, name: []const u8, value: []const u8) !void {
        if (value.len > 0) try self.masked(name, value);
    }

    /// A tool payload masked as `maskToolText` masks it.
    noinline fn maskedTool(self: *Records, name: []const u8, value: []const u8) !void {
        try self.text(name, try maskToolText(self.arena, value));
    }

    /// A masked tool payload that is left out when it is empty.
    noinline fn optionalMaskedTool(self: *Records, name: []const u8, value: []const u8) !void {
        if (value.len > 0) try self.maskedTool(name, value);
    }

    noinline fn uint(self: *Records, name: []const u8, value: u64) !void {
        try self.json.objectField(name);
        try self.json.write(value);
    }

    noinline fn int(self: *Records, name: []const u8, value: i64) !void {
        try self.json.objectField(name);
        try self.json.write(value);
    }

    inline fn number(self: *Records, name: []const u8, value: anytype) !void {
        // Text goes through `text`, which makes it valid UTF-8.
        const T = @TypeOf(value);
        const info = @typeInfo(T);
        comptime std.debug.assert(info == .int or info == .comptime_int);
        if (info == .comptime_int) {
            if (value < 0) return self.int(name, @as(i64, value));
            return self.uint(name, @as(u64, value));
        }
        if (info.int.signedness == .signed) return self.int(name, @intCast(value));
        return self.uint(name, @intCast(value));
    }

    /// A value that is already parsed JSON, written under `name` with the same
    /// fields and values.
    noinline fn parsedValue(self: *Records, name: []const u8, value: std.json.Value) !void {
        try self.json.objectField(name);
        try self.json.write(value);
    }

    noinline fn boolean(self: *Records, name: []const u8, value: bool) !void {
        try self.json.objectField(name);
        try self.json.write(value);
    }

    /// A time as `<name>` (ISO 8601 UTC) and `<name>_ms`; nothing when it is
    /// unknown or outside the years 1970 to 9999. A time can come from a file
    /// on disk, such as the last-shutdown report, so it is checked here.
    noinline fn time(self: *Records, name: []const u8, ms: i64) !void {
        // ISO 8601 writes a year past 9999 with more than four digits, and
        // `formatUtc` overflows on a year past 65535.
        if (ms <= 0 or ms > local_time.max_timestamp_ms) return;
        var buf: [40]u8 = undefined;
        try self.text(name, try formatUtc(&buf, ms));
        var key_buf: [64]u8 = undefined;
        try self.int(joinKey(&key_buf, name, "_ms"), ms);
    }

    /// Writes the source of a call: the parent agent or a subagent.
    noinline fn source(self: *Records, subagent_id: u64) !void {
        if (subagent_id == 0) return self.text("source", "parent");
        try self.text("source", "subagent");
        try self.uint("subagent_id", subagent_id);
    }

    /// Adds records that a `Buffer` collected.
    noinline fn appendBuffer(self: *Records, buffer: *Buffer) !void {
        try self.out.writeAll(buffer.bytes.written());
        self.count += buffer.records.count;
    }

    noinline fn emitDescs(self: *Records, stream: []const u8, base: [*]const u8) !void {
        var pos: usize = 0;
        while (pos < stream.len) {
            const kind: FieldKind = @fromBackingInt(@intCast(stream[pos]));
            const off: usize = @as(usize, stream[pos + 1]) | (@as(usize, stream[pos + 2]) << 8);
            const nlen: usize = stream[pos + 3];
            const n = stream[pos + 4 ..][0..nlen];
            pos += 4 + nlen;
            const p = base + off;
            switch (kind) {
                .text => try self.text(n, @as(*align(1) const []const u8, @ptrCast(p)).*),
                .maybe_text => if (@as(*align(1) const ?[]const u8, @ptrCast(p)).*) |v| try self.text(n, v),
                .opt_text => try self.optionalText(n, @as(*align(1) const OptText, @ptrCast(p)).v),
                .masked => try self.masked(n, @as(*align(1) const Masked, @ptrCast(p)).v),
                .maybe_masked => if (@as(*align(1) const MaybeMasked, @ptrCast(p)).v) |v| try self.masked(n, v),
                .opt_masked => try self.optionalMasked(n, @as(*align(1) const OptMasked, @ptrCast(p)).v),
                .masked_tool => try self.maskedTool(n, @as(*align(1) const MaskedTool, @ptrCast(p)).v),
                .opt_masked_tool => try self.optionalMaskedTool(n, @as(*align(1) const OptMaskedTool, @ptrCast(p)).v),
                .u8 => try self.uint(n, @as(*align(1) const u8, @ptrCast(p)).*),
                .u16 => try self.uint(n, @as(*align(1) const u16, @ptrCast(p)).*),
                .u32 => try self.uint(n, @as(*align(1) const u32, @ptrCast(p)).*),
                .u64 => try self.uint(n, @as(*align(1) const u64, @ptrCast(p)).*),
                .opt_u64 => if (@as(*align(1) const ?u64, @ptrCast(p)).*) |v| try self.uint(n, v),
                .nz_u64 => {
                    const v = @as(*align(1) const NonZeroU64, @ptrCast(p)).v;
                    if (v != 0) try self.uint(n, v);
                },
                .i32 => try self.int(n, @as(*align(1) const i32, @ptrCast(p)).*),
                .i64 => try self.int(n, @as(*align(1) const i64, @ptrCast(p)).*),
                .opt_i64 => if (@as(*align(1) const ?i64, @ptrCast(p)).*) |v| try self.int(n, v),
                .boolean => try self.boolean(n, @as(*align(1) const bool, @ptrCast(p)).*),
                .time => try self.time(n, @as(*align(1) const TimeMs, @ptrCast(p)).v),
                .opt_time => if (@as(*align(1) const OptTimeMs, @ptrCast(p)).v) |v| try self.time(n, v),
                .source => try self.source(@as(*align(1) const SourceId, @ptrCast(p)).v),
                .parsed => try self.parsedValue(n, @as(*align(1) const std.json.Value, @ptrCast(p)).*),
            }
        }
    }

    noinline fn emitRecord(self: *Records, record_type: []const u8, stream: []const u8, base: [*]const u8) !void {
        try self.begin(record_type);
        try self.emitDescs(stream, base);
        try self.end();
    }

    noinline fn emitObject(self: *Records, name: []const u8, stream: []const u8, base: [*]const u8) !void {
        try self.beginObject(name);
        try self.emitDescs(stream, base);
        try self.endObject();
    }

    noinline fn emitItem(self: *Records, stream: []const u8, base: [*]const u8) !void {
        try self.beginItem();
        try self.emitDescs(stream, base);
        try self.endItem();
    }

    noinline fn emitProblem(self: *Records, kind: []const u8, stream: []const u8, base: [*]const u8) !void {
        try beginProblem(self, kind);
        try self.emitDescs(stream, base);
        try self.end();
    }

    inline fn writeFields(self: *Records, row: anytype) !void {
        return self.emitDescs(comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }

    inline fn writeRecord(self: *Records, record_type: []const u8, row: anytype) !void {
        return self.emitRecord(record_type, comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }

    inline fn writeObject(self: *Records, name: []const u8, row: anytype) !void {
        return self.emitObject(name, comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }

    inline fn writeItem(self: *Records, row: anytype) !void {
        return self.emitItem(comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }

    inline fn writeProblem(self: *Records, kind: []const u8, row: anytype) !void {
        return self.emitProblem(kind, comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }
};

/// Records collected before the summary record that counts them.
const Buffer = struct {
    bytes: std.Io.Writer.Allocating,
    records: Records,

    fn create(arena: std.mem.Allocator) !*Buffer {
        const buffer = try arena.create(Buffer);
        buffer.bytes = .init(arena);
        buffer.records = .init(&buffer.bytes.writer, arena);
        return buffer;
    }
};

fn validUtf8(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(value)) return value;
    return text_utils.dupeValidUtf8(arena, value);
}

const formatUtc = local_time.formatUtc;

/// `ms` as a UTC clock time to the minute, such as `2026-11-18 01:42 UTC`. The
/// time must be one that `formatUtc` accepts, so check it first.
pub fn formatUtcMinute(buf: []u8, ms: i64) ![]const u8 {
    var iso_buf: [40]u8 = undefined;
    const iso = try formatUtc(&iso_buf, ms);
    return std.mem.print(buf, "{s} {s} UTC", .{ iso[0..10], iso[11..16] });
}

/// A saved crash report that a trace includes. A report is included only when it
/// has a time, so the time is always here.
pub const IncludedCrash = struct {
    /// When the crash was saved, in Unix milliseconds.
    at_ms: i64,
};

/// A trace, and the saved crash report that it includes, if any.
pub const BuiltTrace = struct {
    /// The trace's JSON Lines bytes. The caller owns them.
    bytes: []u8,
    /// The crash report that the trace includes as `last_crash`, or null.
    crash: ?IncludedCrash,
};

/// A part of a trace that reads a file or starts a child process, which a
/// snapshot leaves out and `fill` writes.
pub const Part = enum {
    /// The `process` object, whose `memory` comes from `ps`.
    process,
    /// The `last_shutdown` record, from the saved shutdown report.
    last_shutdown,
    /// The `last_crash` record, from the saved crash report, which can be 16 MB.
    last_crash,
    /// The `git` record.
    git,
    /// The `settings` records, from `settings.json` and `.fx.json`.
    settings,
    /// The `shell` record, whose login shell comes from the user database.
    shell,
    /// The `trace_log` record, from the trace log's tail.
    trace_log,
};

/// A trace as the terminal's thread writes it, from what fx holds in memory,
/// with reads that never wait and no file read (`RULES.md` R2.1). It leaves a
/// hole for each `Part`, which `finish` fills off that thread; a crash report
/// fills them without a child process. `fill` also writes the `end` record,
/// since a part can write any number of records.
pub const Snapshot = struct {
    /// The report with a hole for each part, and no `end` record. Owned.
    bytes: []u8,
    /// The holes, in the order they come in `bytes`.
    holes: [max_holes]Hole = undefined,
    hole_count: usize = 0,
    /// How many records `bytes` holds.
    records: usize = 0,
    /// The workspace that git runs in and the settings come from. Owned.
    workspace_root: []u8,
    /// The home folder the saved reports are under, or null when it is not
    /// known, which reads them as missing. Owned.
    home: ?[]u8 = null,
    /// The trace log that the trace includes the tail of, or null. Owned.
    trace_log_path: ?[]u8 = null,
    /// The shell snapshot's state, for the `shell` record. It holds no pointer
    /// into the shell snapshot.
    shell_view: shell_snapshot.TraceView = .{ .state = "empty", .dirty = false },
    /// The time every age check in the trace uses.
    now_ms: i64 = 0,

    pub const Span = struct { start: usize, end: usize };
    pub const Hole = struct { part: Part, at: Span };
    const max_holes = @typeInfo(Part).@"enum".field_names.len;

    fn holesInOrder(self: *const Snapshot) []const Hole {
        return self.holes[0..self.hole_count];
    }

    /// The span of the hole for `part`, or null when it has none.
    pub fn holeOf(self: *const Snapshot, part: Part) ?Span {
        for (self.holesInOrder()) |hole| if (hole.part == part) return hole.at;
        return null;
    }

    pub fn deinit(self: *Snapshot, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
        alloc.free(self.workspace_root);
        if (self.home) |home| alloc.free(home);
        if (self.trace_log_path) |path| alloc.free(path);
        self.* = undefined;
    }

    /// A snapshot of `bytes` with no parts to add, for a test whose `finish`
    /// is a fake.
    pub fn initForTest(alloc: std.mem.Allocator, bytes: []const u8) !Snapshot {
        if (comptime !builtin.is_test) @compileError("initForTest is test-only");
        const owned = try alloc.dupe(u8, bytes);
        errdefer alloc.free(owned);
        return .{ .bytes = owned, .workspace_root = try alloc.dupe(u8, "") };
    }
};

/// Takes `/trace`'s snapshot of `app` on the terminal's thread. Every read
/// is one that never waits: a busy lock or a saved login fx has not read yet
/// is written as unavailable. `alloc` owns the snapshot.
pub fn snapshot(alloc: std.mem.Allocator, app: anytype) !Snapshot {
    return takeSnapshot(alloc, app, null);
}

/// The finished trace: `taken` with its files read and `ps` and git run now,
/// for a `/trace` job off the terminal's thread. Returns error.Canceled once
/// `cancel` is set: before each part, or while git runs, which the cancel
/// ends. The caller owns the bytes.
pub fn finish(alloc: std.mem.Allocator, taken: *const Snapshot, cancel: *std.atomic.Value(bool)) !BuiltTrace {
    return fill(alloc, taken, .{ .run_children = cancel });
}

/// How `fill` writes the parts a snapshot leaves out.
const Fill = union(enum) {
    /// Runs `ps` and git, as `/trace` does, unless the flag says the job was
    /// cancelled.
    run_children: *std.atomic.Value(bool),
    /// Runs no child process, as a crash report does: it saves while the
    /// terminal is still raw, and is written before the terminal is released.
    crash_report,
};

/// `taken` with each part in its hole and the `end` record. The caller owns
/// the bytes.
fn fill(alloc: std.mem.Allocator, taken: *const Snapshot, how: Fill) !BuiltTrace {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var records = Records.init(&out.writer, arena_state.allocator());
    records.cancel = switch (how) {
        .run_children => |cancel| cancel,
        .crash_report => null,
    };
    var copied: usize = 0;
    for (taken.holesInOrder()) |hole| {
        try out.writer.writeAll(taken.bytes[copied..hole.at.start]);
        try stopIfCancelled(how);
        try writePart(&records, taken, hole.part, how);
        copied = hole.at.end;
    }
    try out.writer.writeAll(taken.bytes[copied..]);
    records.count += taken.records;
    try writeEnd(&records);
    return .{ .bytes = try out.toOwnedSlice(), .crash = records.included_crash };
}

/// Writes `part`, which reads a file or starts a child process, into its hole.
fn writePart(r: *Records, taken: *const Snapshot, part: Part, how: Fill) !void {
    switch (part) {
        .process => try writeProcess(r, how),
        .last_shutdown => try writeLastShutdownRead(r, app_lifecycle.readLastShutdownReportIn(r.arena, taken.home)),
        .last_crash => try writeLastCrashRead(r, readLastCrashReportIn(r.arena, taken.home), taken.now_ms),
        .git => try writeGit(r, taken.workspace_root, how),
        .settings => try writeSettings(r, taken.home, taken.workspace_root),
        .shell => try writeShell(r, &taken.shell_view, shell_resolver.configuredLoginShellInto(try r.arena.alloc(u8, std.Io.Dir.max_path_bytes))),
        .trace_log => if (taken.trace_log_path) |path| try writeTraceLog(r, path),
    }
}

/// error.Canceled once a cancelled `/trace` job would start a child process.
fn stopIfCancelled(how: Fill) error{Canceled}!void {
    switch (how) {
        .run_children => |cancel| if (cancel.load(.acquire)) return error.Canceled,
        .crash_report => {},
    }
}

/// Returns the trace as JSONL bytes that the caller owns. With `fatal`, the
/// report is a crash report, which also holds a `fatal_error` record right
/// after the header, naming the error that ended the session.
fn buildCrashReport(app: anytype, fatal: anyerror) !BuiltTrace {
    var taken = try takeSnapshot(app.alloc, app, fatal);
    defer taken.deinit(app.alloc);
    return fill(app.alloc, &taken, .crash_report);
}

/// The snapshot `snapshot` takes, and with `fatal` the one a crash report
/// takes. `alloc` owns it.
fn takeSnapshot(alloc: std.mem.Allocator, app: anytype, fatal: ?anyerror) !Snapshot {
    const App = @TypeOf(app.*);
    // Read once, so every age check in this trace uses the same time.
    const now_ms = io_mod.milliTimestamp();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var records = Records.init(&out.writer, arena);
    const r = &records;

    const agent = agents.screenAgentOf(app);
    const scope = screenScope(app, agent);
    const chat = scope.chat;
    // Only the UI loop thread writes the history; workers read copies, so this read needs no lock.
    const history = agent.session.agent.history.items;
    const permission_view = app_permission_runtime.Runtime(App).viewOf(app, agent);
    const permission_grants = try grantsForReport(app, agent, arena);
    // Taken once, so the failed calls and the shell record agree.
    const shell_view = try arena.create(shell_snapshot.TraceView);
    shell_view.* = shell_snapshot.processOwner().traceView();
    // Read once, so the problems and the runtime context say the same of each server and of its login.
    const mcp = if (comptime @hasDecl(App, "mcpHostStatusesForReport")) try mcpStatusesForReport(app, arena) else null;
    var holes: Holes = .{ .records = r };

    try writeHeader(r, App.app_version, io_mod.milliTimestamp());
    if (fatal) |err| try writeFatalError(r, err);
    try writeSummary(r, app, permissions.permissionModeLabel(permission_view.mode));
    holes.addSpan(.process, try writeCurrentState(r, app));
    try writeProblems(r, app, mcp, chat);
    try writeInFlight(r, chat, now_ms);
    holes.add(.last_shutdown);
    // A crash report never embeds an older crash report, so the file cannot grow on each crash.
    if (fatal == null) holes.add(.last_crash);
    try writeCoverage(r, scope.restored);
    try writeCompaction(r, chat);
    try writeInterruptedTurn(r, history);
    try writeKeyStops(r, chat);
    try writeSessionTitle(r, app);
    try writeSubagents(r, app, if (fatal == null) .read_when_free else .skip, chat);
    try writeNetwork(r, chat, scope.restored != null);
    try writeModelCatalog(r, app);
    try writeSignIn(r);
    try writeToolCalls(r, history, shell_view, chat, scope.restored != null);
    try writePermissions(r, permission_grants);
    try writeAutoReviews(r, chat);
    holes.add(.git);
    holes.add(.settings);
    try writeSkills(r, app);
    try writeRuntimeContext(r, mcp);
    try writeMcpSignIns(r, app);
    holes.add(.shell);
    // Prepared first: masking the transcript collects the secrets the visible rows need.
    const notebook = &app.shell.notebook;
    const command_lines = try commandLines(arena, notebook);
    var secrets: text_utils.SecretValues = .{};
    // One budget and one set of drop logs for the whole trace, shared by the
    // transcript and the visible rows.
    var masking: PieceMasking = .{};
    const transcript = try prepareTranscript(r, notebook.entries.items, &command_lines, &secrets, &masking);
    try writeRendererState(r, app, &secrets, &masking);
    try writeRendererEvents(r);
    try writeTranscript(r, transcript);
    const trace_log_path: ?[]u8 = try traceLogPathAlloc(alloc);
    errdefer if (trace_log_path) |path| alloc.free(path);
    if (trace_log_path != null) holes.add(.trace_log);
    const workspace_root = try alloc.dupe(u8, app.workspace_root);
    errdefer alloc.free(workspace_root);
    const home: ?[]u8 = if (io_mod.homeDir()) |dir| try alloc.dupe(u8, dir) else null;
    errdefer if (home) |dir| alloc.free(dir);
    var taken: Snapshot = .{
        .bytes = try out.toOwnedSlice(),
        .hole_count = holes.count,
        .records = r.count,
        .workspace_root = workspace_root,
        .home = home,
        .trace_log_path = trace_log_path,
        .shell_view = shell_view.*,
        .now_ms = now_ms,
    };
    taken.holes = holes.list;
    return taken;
}

/// What a trace covers: one chat's records, all of them from this process.
const Scope = struct {
    /// The chat, or 0 for the whole process.
    chat: u64 = 0,
    /// What the chat's session held before this process resumed it, which
    /// no record covers; null for a session that started here.
    restored: ?agents.TraceRestored = null,
};

/// The scope of a trace of `agent`, the agent on screen: the chat of its
/// instance (`agents.traceInstanceOf`), or the whole process for an app whose
/// agents keep no chat.
fn screenScope(app: anytype, agent: anytype) Scope {
    if (comptime !agents.hasAgentField(@TypeOf(app.*), "trace_chat")) return .{};
    const instance = agents.traceInstanceOf(agent, &app.main_agent);
    return .{ .chat = instance.traceChat(), .restored = instance.trace_restored };
}

/// The `in_flight_calls` record and an `in_flight` record for each model
/// request and tool call of `chat` running now, oldest first, with how long
/// it has run at `now_ms`. Their network and tool records come only when they
/// settle.
noinline fn writeInFlight(r: *Records, chat: u64, now_ms: i64) !void {
    var buf: [diagnostics.in_flight_capacity]diagnostics.InFlightCall = undefined;
    const calls = ofChat(diagnostics.InFlightCall, buf[0..diagnostics.snapshotInFlight(&buf)], chat);
    try r.writeRecord("in_flight_calls", .{
        .count = calls.len,
        .untracked = diagnostics.inFlightUntrackedCount(),
    });
    for (calls) |*call| {
        try r.writeRecord("in_flight", .{
            .kind = @tagName(call.kind),
            .name = if (call.kind == .tool_call) traceToolDisplayName(call.name()) else call.name(),
            .call_id = optText(call.callId()),
            .source = sourceId(call.subagent_id),
            .turn_id = nzU64(call.turn_id),
            .step_id = nzU64(call.step_id),
            .@"try" = nzU64(call.try_number),
            .phase = textVal(inFlightPhase(call)),
            .started_at = timeMs(call.started_at_ms),
            .age_ms = @as(u64, @intCast(@max(now_ms - call.started_at_ms, 0))),
            .first_output_at = optTimeMs(knownTime(call.first_output_at_ms)),
            .last_progress_at = optTimeMs(knownTime(call.last_progress_at_ms)),
            .deadline_at = optTimeMs(knownTime(call.deadline_at_ms)),
        });
    }
}

/// What a call in flight is doing: a request waits for its first output,
/// then streams; a tool call runs.
fn inFlightPhase(call: *const diagnostics.InFlightCall) []const u8 {
    return switch (call.kind) {
        .model_request => if (call.first_output_at_ms == 0) "waiting_for_output" else "streaming",
        .tool_call => "running",
    };
}

/// The `coverage` record: the chat sections hold only this process's work,
/// and their turn and step ids count from 1 in each process. For a resumed
/// session it says what the session held before, so a trace with no calls
/// is not read as a session that did no work.
fn writeCoverage(r: *Records, restored: ?agents.TraceRestored) !void {
    try r.writeRecord("coverage", .{
        .covers = textVal("this_process"),
        .turn_ids = textVal("this_process"),
        .restored_turns = optU64(if (restored) |value| @as(u64, value.turns) else null),
        .restored_saved_at = optTimeMs(if (restored) |value| value.saved_at_ms else null),
    });
}

/// Whether a record of `record_chat` belongs in a trace of `chat`. A trace of
/// chat 0 covers the whole process. A record that names no chat is in every
/// trace, and counts in every chat's totals, since fx cannot say whose work
/// it was (`chat_totals.ChatTotals.add`).
fn inChat(record_chat: u64, chat: u64) bool {
    return chat == 0 or record_chat == 0 or record_chat == chat;
}

/// The records of `items` that belong in a trace of `chat` (`inChat`), moved
/// to its front in order.
fn ofChat(comptime T: type, items: []T, chat: u64) []T {
    var kept: usize = 0;
    for (items, 0..) |*item, index| {
        if (!inChat(item.chat, chat)) continue;
        if (kept != index) items[kept] = item.*;
        kept += 1;
    }
    return items[0..kept];
}

/// The holes a snapshot leaves, as `takeSnapshot` writes them in order.
const Holes = struct {
    records: *Records,
    list: [Snapshot.max_holes]Snapshot.Hole = undefined,
    count: usize = 0,

    /// A hole for whole records, where the next record would start.
    fn add(self: *Holes, part: Part) void {
        const at = self.records.offset();
        self.addSpan(part, .{ .start = at, .end = at });
    }

    /// A hole that replaces `at`, such as the `null` the `process` object takes.
    fn addSpan(self: *Holes, part: Part, at: Snapshot.Span) void {
        self.list[self.count] = .{ .part = part, .at = at };
        self.count += 1;
    }
};

/// The trace log path a report names: only a path that a trace actually opened.
/// A refused path is never reported, even when `FX_TRACE_LOG` names it. Caller
/// owns the returned slice and frees it with `alloc`.
fn traceLogPathAlloc(alloc: std.mem.Allocator) std.mem.Allocator.Error!?[]u8 {
    return debug_trace.activeLogPathAlloc(alloc);
}

fn writeHeader(r: *Records, fx_version: []const u8, now_ms: i64) !void {
    try r.writeRecord("fx_trace", .{
        .format_version = u64Val(format_version),
        .fx_version = fx_version,
        .git_commit = textVal(build_options.git_commit),
        .update_channel = textVal(build_options.update_channel),
        .written_at = timeMs(now_ms),
        .notice = textVal(notice_text),
    });
}

/// The `fatal_error` record: the name of the error that ended the session and
/// the same plain words fx shows for it.
fn writeFatalError(r: *Records, err: anyerror) !void {
    var words: [128]u8 = undefined;
    try r.writeRecord("fatal_error", .{
        .@"error" = @errorName(err),
        .message = types.plainErrorText(@errorName(err), &words),
        .at = timeMs(io_mod.milliTimestamp()),
    });
}

fn writeEnd(r: *Records) !void {
    try r.writeRecord("end", .{ .records = r.count });
}

fn buildModeName() []const u8 {
    return switch (builtin.optimize) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
}

fn writeSummary(r: *Records, app: anytype, permission_mode: []const u8) !void {
    try r.writeRecord("summary", .{
        .os = textVal(@tagName(builtin.target.os.tag)),
        .arch = textVal(@tagName(builtin.target.cpu.arch)),
        .build = buildModeName(),
        .model = provider_runtime.model(app),
        .fast_mode = app.fast_mode,
        .permission_mode = permission_mode,
        .workspace = app.workspace_root,
    });
}

/// The worker's state for the report, read only while the worker lock is
/// free, so a trace never waits on a worker (`RULES.md` R2.1, R2.3). Null
/// means the state is unavailable.
fn workerStateForReport(worker: *worker_runtime.WorkerRuntime, alloc: std.mem.Allocator) ?worker_runtime.StateSnapshot {
    return worker.trySnapshotState(alloc) catch null;
}

/// The worker's pending questions for the report, read the same way.
fn pendingQuestionsForReport(worker: *worker_runtime.WorkerRuntime, alloc: std.mem.Allocator) ?worker_runtime.PendingQuestionBatchSnapshot {
    return worker.trySnapshotPendingQuestionBatch(alloc) catch null;
}

/// Writes the `worker` and `pending_questions` objects of `current_state`. A
/// report whose worker lock is busy writes `worker` as unavailable and leaves
/// the questions out.
fn writeWorkerState(r: *Records, worker: *worker_runtime.WorkerRuntime) !void {
    if (workerStateForReport(worker, r.arena)) |state| {
        defer state.deinit(r.arena);
        try r.beginObject("worker");
        try r.writeFields(.{
            .processing = state.processing,
            .queued = state.queued_count,
            .cancel_requested = state.cancel_requested,
            .pending_permission = maybeMasked(if (state.pending_permission_request) |req| req.label else null),
        });
        // What the running turn waits for, beside the calls in flight.
        if (state.turn_wait) |turn_wait| {
            try r.writeObject("wait", .{
                .name = @tagName(turn_wait.name),
                .started_at = timeMs(turn_wait.started_ms),
            });
        }
        try r.endObject();
    } else {
        try r.writeObject("worker", .{ .status = textVal("unavailable") });
    }
    if (pendingQuestionsForReport(worker, r.arena)) |questions| {
        defer questions.deinit(r.arena);
        try r.beginObject("pending_questions");
        try r.number("count", questions.entries.len);
        try r.beginArray("questions");
        for (questions.entries[0..@min(questions.entries.len, pending_items_shown)]) |entry| {
            try r.writeItem(.{
                .question = maskedVal(entry.question),
                .options = entry.options.len,
            });
        }
        try r.endArray();
        try r.endObject();
    }
}

/// Writes `current_state` with a `null` in place of its `process` object,
/// and returns where that `null` is, for `fill`.
noinline fn writeCurrentState(r: *Records, app: anytype) !Snapshot.Span {
    const App = @TypeOf(app.*);
    const agent = agents.screenAgentOf(app);
    try r.begin("current_state");
    if (comptime agents.hasAgentField(App, "session_persistence")) {
        const Sessions = app_session_runtime.Runtime(App);
        if (Sessions.activeSessionId(agent)) |id| try r.text("session_id", id);
        if (try Sessions.activeSessionDisplayPath(agent, r.arena)) |dir| try r.text("session_dir", dir);
    }
    // The other instances' work is left out of this chat's sections.
    if (comptime @hasField(App, "child_agents")) try r.number("instances", app_agents_runtime.Runtime(App).openInstanceCount(app));
    if (comptime @hasField(App, "agent_step_limit")) try r.number("agent_step_limit", app.agent_step_limit);
    if (comptime agents.hasAgentField(App, "effort")) try r.text("effort", agent.effort.label());
    if (comptime agents.hasAgentField(App, "total_input_tokens") and agents.hasAgentField(App, "total_output_tokens")) {
        try r.number("input_tokens", agents.loadTotal(&agent.total_input_tokens));
        try r.number("output_tokens", agents.loadTotal(&agent.total_output_tokens));
    }
    if (comptime agents.hasAgentField(App, "total_web_search_requests")) {
        try r.number("web_search_requests", agents.loadTotal(&agent.total_web_search_requests));
    }
    try writeAuthState(r, app);
    try r.json.objectField("process");
    try r.json.write(null);
    const process_end = r.offset();
    const process_at: Snapshot.Span = .{ .start = process_end - "null".len, .end = process_end };
    if (comptime agents.hasAgentField(App, "worker")) try writeWorkerState(r, &agent.worker);
    if (comptime agents.hasAgentField(App, "pending_images")) {
        const images = agent.pending_images.items;
        if (images.len > 0) {
            try r.beginObject("pending_images");
            try r.number("count", images.len);
            try r.beginArray("images");
            for (images[0..@min(images.len, pending_items_shown)]) |image| {
                try r.writeItem(.{
                    .media_type = image.media_type,
                    .path = maskedVal(image.path),
                });
            }
            try r.endArray();
            try r.endObject();
        }
    }
    if (comptime @hasField(App, "context_enabled") and agents.hasAgentField(App, "context_snapshot")) {
        const context_bytes = agent.context_snapshot.modelVisibleBytes();
        try r.writeObject("project_context", .{
            .enabled = app.context_enabled,
            .loaded = context_bytes.len > 0,
            .bytes = context_bytes.len,
        });
    }
    try r.boolean("fx_trace", envTruthy("FX_TRACE"));
    if (try traceLogPathAlloc(r.arena)) |path| {
        defer r.arena.free(path);
        try r.masked("trace_log", path);
    }
    if (comptime agents.hasAgentField(App, "stream")) {
        const stream = &agent.stream;
        try r.writeObject("stream", .{
            .active = stream.active,
            .chunks = stream.chunks,
            .reads = stream.read_count,
            .lists = stream.list_count,
            .writes = stream.write_count,
            .edits = stream.edit_count,
            .commands = stream.command_count,
            .subagents = stream.subagent_count,
            .last_activity = maybeText(if (stream.last_activity_kind) |kind| @tagName(kind) else null),
        });
    }
    try r.writeObject("terminal", .{
        .cols = app.shell.layout.cols,
        .rows = app.shell.layout.rows,
    });
    try r.writeObject("metrics", .{
        .ansi_bytes = app.metrics.ansi_bytes,
        .full_redraws = app.metrics.full_redraws,
        .debounced_resizes = app.metrics.debounced_resizes,
        .footer_updates = app.metrics.footer_line_updates,
        .stream_chunks = app.metrics.stream_chunks,
    });
    try r.end();
    return process_at;
}

fn envTruthy(name: []const u8) bool {
    const raw = io_mod.getenv(name) orelse return false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on");
}

/// Reports whether the active `fx_login` session uses the keyed login store
/// (`"keyed"`), the legacy single-record `auth.json` layout (`"legacy"`), or
/// neither (`"none"`), using only in-memory auth state and no secrets.
fn authLoginStorageStatus(app: anytype, is_host_managed: bool) []const u8 {
    if (is_host_managed) return "none";
    const Auth = @TypeOf(app.auth);
    const active_source = app.auth.view().active_source;
    if (comptime @hasDecl(Auth, "credentialFailure")) {
        if (app.auth.credentialFailure()) |failure| {
            if (failure.source == .fx_login and
                (failure.reason == .verification_required or failure.older_fx_changed_login or failure.account_check_unavailable))
            {
                return "legacy";
            }
        }
    }
    if (active_source != .fx_login) return "none";
    if (comptime @hasDecl(Auth, "routeBinding") and !@typeInfo(@TypeOf(app)).pointer.attrs.@"const") {
        return switch (app.auth.routeBinding().tryStorageKind()) {
            .legacy => "legacy",
            .keyed => "keyed",
            .busy => "unavailable",
            .unbound => "legacy",
        };
    }
    return "legacy";
}

/// Writes the `auth` object of `current_state`.
fn writeAuthState(r: *Records, app: anytype) !void {
    const App = @TypeOf(app.*);
    if (comptime !@hasField(App, "auth")) return;
    const Auth = @TypeOf(app.auth);
    const auth_view = app.auth.view();
    const is_host_managed = if (comptime @hasDecl(Auth, "isHostManaged"))
        app.auth.isHostManaged()
    else
        false;
    try r.writeObject("auth", .{
        .source = auth_view.activeSourceLabel(),
        .refreshable = auth_view.refreshable,
        .gateway_team = auth_view.gatewayTeamStatus().label(),
        .auth_mode = textVal(if (is_host_managed) "host-managed" else "standard"),
        .login_storage = textVal(authLoginStorageStatus(app, is_host_managed)),
    });
}

/// Writes the `process` object on its own, for the place a snapshot left in
/// `current_state`. A crash report runs no `ps` and records the memory as
/// unavailable, the object with a `status` that `/trace` gives a section it
/// cannot read.
fn writeProcess(r: *Records, how: Fill) !void {
    const pid = std.c.getpid();
    try r.beginValue();
    try r.number("pid", pid);
    if (countOpenFileDescriptors()) |fd_count| try r.number("open_fds", fd_count);
    if (how == .crash_report) {
        try r.writeObject("memory", .{ .status = textVal("unavailable") });
    } else if (processMemorySnapshot(r.arena, pid) catch null) |ps_output| {
        try writeProcessMemory(r, ps_output);
    }
    try r.endObject();
}

/// Writes `ps -o pid,ppid,rss,vsz,etime,stat` output as `memory`, or as
/// `memory_lines` when it has another shape.
fn writeProcessMemory(r: *Records, ps_output: []const u8) !void {
    const trimmed = std.mem.trim(u8, ps_output, " \t\r\n");
    if (trimmed.len == 0) return;
    if (parsePsMemory(trimmed)) |memory| {
        try r.writeObject("memory", memory);
        return;
    }
    try r.beginArray("memory_lines");
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line| try r.itemText(std.mem.trimEnd(u8, line, " \t\r"));
    try r.endArray();
}

const PsMemory = struct {
    pid: i64,
    ppid: i64,
    rss_kib: u64,
    vsz_kib: u64,
    elapsed: []const u8,
    stat: []const u8,
};

fn parsePsMemory(text: []const u8) ?PsMemory {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = lines.next() orelse return null;
    const values = lines.next() orelse return null;
    if (lines.next() != null) return null;
    var names = std.mem.tokenizeAny(u8, header, " \t\r");
    for ([_][]const u8{ "PID", "PPID", "RSS", "VSZ", "ELAPSED", "STAT" }) |expected| {
        const name = names.next() orelse return null;
        if (!std.mem.eql(u8, name, expected)) return null;
    }
    if (names.next() != null) return null;
    var fields = std.mem.tokenizeAny(u8, values, " \t\r");
    const memory: PsMemory = .{
        .pid = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null,
        .ppid = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null,
        .rss_kib = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null,
        .vsz_kib = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null,
        .elapsed = fields.next() orelse return null,
        .stat = fields.next() orelse return null,
    };
    if (fields.next() != null) return null;
    return memory;
}

fn countOpenFileDescriptors() ?usize {
    const fd_dir = switch (builtin.target.os.tag) {
        .linux => "/proc/self/fd",
        .macos => "/dev/fd",
        else => return null,
    };
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), fd_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io_mod.getIo());

    var count: usize = 0;
    var it = dir.iterate();
    while (it.next(io_mod.getIo()) catch return null) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        count += 1;
    }
    return count;
}

/// How long a `/trace` job waits for `ps`, so exit, which awaits the job,
/// waits for it at most this long.
const ps_budget_ms: u32 = 2_000;

fn processMemorySnapshot(alloc: std.mem.Allocator, pid: std.c.pid_t) ![]u8 {
    const pid_text = try alloc.print("{d}", .{pid});
    defer alloc.free(pid_text);
    const result = try process_group.runChild(alloc, io_mod.getIo(), .{
        .argv = &.{ "ps", "-o", "pid,ppid,rss,vsz,etime,stat", "-p", pid_text },
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(ps_budget_ms), .clock = .awake } },
    });
    defer alloc.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        alloc.free(result.stdout);
        return error.ProcessSnapshotFailed;
    }
    return result.stdout;
}

/// Writes the `problems` record and a `problem` record for each problem.
/// `mcp` is the MCP servers' statuses the report read once (`mcpStatusesForReport`), or null with no MCP host.
noinline fn writeProblems(r: *Records, app: anytype, mcp: anytype, chat: u64) !void {
    const later = try Buffer.create(r.arena);
    const p = &later.records;
    try writeActiveTurnProblem(p, app);
    try writeInterruptedTurnProblem(p, agents.screenAgentOf(app).session.agent.history.items);
    try writeSessionTitleProblem(p, app);
    try writeNetworkProblems(p, chat);
    try writeOsErrorProblems(p);
    try writeToolProblems(p, chat);
    try writeCompactionProblems(p, chat);
    try writeMcpHostProblems(p, app, mcp);
    try writeModelCatalogProblems(p);
    try writeSignInProblems(p);
    try writeOutputLimitProblems(p, chat);

    try r.writeRecord("problems", .{ .count = p.count });
    try r.appendBuffer(later);
}

noinline fn beginProblem(p: *Records, kind: []const u8) !void {
    try p.begin("problem");
    try p.text("kind", kind);
}

/// A report whose worker lock is busy says so, in place of the active turn.
fn writeWorkerUnavailableProblem(p: *Records) !void {
    try p.writeProblem("worker_unavailable", .{ .reason = textVal("lock_busy") });
}

fn writeActiveTurnProblem(p: *Records, app: anytype) !void {
    const agent = agents.screenAgentOf(app);
    const state = workerStateForReport(&agent.worker, p.arena) orelse {
        try writeWorkerUnavailableProblem(p);
        return;
    };
    defer state.deinit(p.arena);
    if (!state.processing and !agent.stream.active) return;
    try p.writeProblem("active_turn", .{
        .processing = state.processing,
        .stream_active = agent.stream.active,
        .queued = state.queued_count,
    });
}

fn writeInterruptedTurnProblem(p: *Records, history: []const types.HistoryTurn) !void {
    const entry = lastInterruptedTurn(history) orelse return;
    try p.writeProblem("interrupted_turn", .{
        .in_flight_tool = maybeText(if (entry.tool_call) |call| traceToolDisplayName(call.name) else null),
        .completed_tools = entry.completed_tool_names.len,
    });
}

fn writeSessionTitleProblem(p: *Records, app: anytype) !void {
    const App = @TypeOf(app.*);
    if (comptime !agents.hasAgentField(App, "session_persistence")) return;
    const Persistence = @TypeOf(agents.screenAgentOf(app).session_persistence);
    if (comptime !@hasField(Persistence, "title_generation")) return;
    const TitleGeneration = @TypeOf(agents.screenAgentOf(app).session_persistence.title_generation);
    if (comptime !@hasField(TitleGeneration, "last")) return;
    const last = &agents.screenAgentOf(app).session_persistence.title_generation.last;
    if (last.status != .failed and last.status != .dropped) return;
    try p.writeProblem("session_title", .{
        .status = @tagName(last.status),
        .reason = maybeText(if (last.reason) |reason| @tagName(reason) else null),
        .detail = optText(last.detail),
    });
}

/// The newest failed calls. They come from the kept failures, not the
/// window, so later successful calls never remove them.
fn writeNetworkProblems(p: *Records, chat: u64) !void {
    const buf = try p.arena.alloc(diagnostics.NetworkCall, diagnostics.failed_network_call_capacity);
    const calls = ofChat(diagnostics.NetworkCall, buf[0..diagnostics.snapshotFailedNetworkCalls(buf)], chat);
    const count = calls.len;
    const window_buf = try p.arena.alloc(diagnostics.NetworkCall, diagnostics.network_ring_capacity);
    const window = ofChat(diagnostics.NetworkCall, window_buf[0..diagnostics.snapshotNetworkCalls(window_buf)], chat);
    var reported: usize = 0;
    var index = count;
    while (index > 0 and reported < network_problems_shown) {
        index -= 1;
        const call = &calls[index];
        reported += 1;
        try beginProblem(p, "network_call");
        try p.beginObject("call");
        try writeNetworkCallFields(p, call, window);
        try p.endObject();
        try p.end();
    }
}

/// The newest OS errors behind network calls that failed as `Unexpected`.
fn writeOsErrorProblems(p: *Records) !void {
    if (comptime !diagnostics.os_errors_kept) return;
    var notes: [diagnostics.os_error_capacity]diagnostics.OsError = undefined;
    const count = diagnostics.snapshotOsErrors(&notes);
    var index = count;
    while (index > count -| os_error_problems_shown) {
        index -= 1;
        try beginProblem(p, "os_error");
        try writeOsErrorFields(p, notes[index]);
        try p.end();
    }
}

noinline fn writeOsErrorFields(r: *Records, note: diagnostics.OsError) !void {
    try r.writeFields(.{
        .at = timeMs(note.at_ms),
        .call = @tagName(note.call),
        .errno = nzU64(note.errno),
        .errno_name = maybeText(if (note.errnoName()) |name| try r.arena.print("E{s}", .{name}) else null),
    });
}

/// The newest failed calls come from the kept failures, not the window, so
/// later successful calls never remove them.
fn writeToolProblems(p: *Records, chat: u64) !void {
    const buf = try p.arena.alloc(diagnostics.FailedToolCall, diagnostics.failed_tool_call_capacity);
    const calls = ofChat(diagnostics.FailedToolCall, buf[0..diagnostics.snapshotFailedToolCalls(buf)], chat);
    const count = calls.len;
    var index = count;
    while (index > count -| tool_problems_shown) {
        index -= 1;
        try beginProblem(p, "tool_call");
        try p.beginObject("call");
        try writeFailedToolCallFields(p, &calls[index]);
        try p.endObject();
        try p.end();
    }
}

/// The newest failed compaction events, from the kept failures rather than
/// the window, so later events never remove them.
fn writeCompactionProblems(p: *Records, chat: u64) !void {
    const buf = try p.arena.alloc(diagnostics.CompactionEvent, diagnostics.failed_compaction_event_capacity);
    const events = ofChat(diagnostics.CompactionEvent, buf[0..diagnostics.snapshotFailedCompactionEvents(buf)], chat);
    const count = events.len;
    var reported: usize = 0;
    var index = count;
    while (index > 0 and reported < compaction_problems_shown) {
        index -= 1;
        const event = &events[index];
        reported += 1;
        try p.writeProblem("compaction", .{
            .event = event.name(),
            .turn_id = nzU64(event.turn_id),
            .detail = maybeText(if (event.detail_len > 0) try neutralized(p.arena, event.detail()) else null),
        });
    }
}

/// The MCP servers' statuses for the report, or null with no MCP host, and
/// whether fx had read the saved logins. It does not wait for that read,
/// which can wait on the Keychain (`RULES.md` R2.1, R2.3). Until it ends,
/// every server reads as signed out, so the report says the logins were not
/// read and states no server's login.
fn mcpStatusesForReport(app: anytype, alloc: std.mem.Allocator) @TypeOf(app.mcpHostStatusesForReport(alloc)) {
    if (comptime builtin.is_test) mcp_report_reads_for_test += 1;
    return app.mcpHostStatusesForReport(alloc);
}

/// Test-only: how many times a report read the MCP servers' statuses. Only the terminal's thread reads them.
pub var mcp_report_reads_for_test: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// The MCP servers that need someone to act: down, retrying, missing a
/// variable, or, once fx read the saved logins, waiting for a login.
fn writeMcpHostProblems(p: *Records, app: anytype, mcp: anytype) !void {
    if (comptime @TypeOf(mcp) == @TypeOf(null)) return;
    const report = mcp orelse return;
    for (report.statuses) |s| {
        const issue: McpIssue = switch (s.state) {
            .failed => .failed,
            .retrying => .retrying,
            .missing_env => .missing_env,
            .invalid_env => .invalid_env,
            else => if (report.saved_logins_read and s.needs_login) .needs_login else continue,
        };
        try p.writeProblem("mcp_server", .{
            .issue = @tagName(issue),
            .name = s.name,
            .variable = s.missing,
            .@"error" = maybeMasked(s.last_error),
            .reason = if (issue == .needs_login) try signInReason(p.arena, app, s) else null,
        });
    }
}

const McpIssue = enum { failed, retrying, missing_env, invalid_env, needs_login };

/// Why server `s` needs a login, as the newest sign-in event says it, else
/// as its status says it, such as a reason another fx's record of a drop
/// gave a new process; null when neither knows.
fn signInReason(arena: std.mem.Allocator, app: anytype, s: anytype) !?[]const u8 {
    if (comptime @hasDecl(@TypeOf(app.*), "mcpHostSignInEvents")) {
        const snap = try app.mcpHostSignInEvents(arena);
        if (snap.latestWhy(s.name)) |event| return event.reason.name();
    }
    if (comptime !@hasField(@TypeOf(s), "reason")) return null;
    return if (s.reason.kind == .none) null else @tagName(s.reason.kind);
}

/// Failed model-catalog loads, capability lookup misses, and image gate
/// rejections, so an unverifiable capability is never reported as no problem.
/// They come from the kept failures, so later catalog events never remove
/// them.
fn writeModelCatalogProblems(p: *Records) !void {
    var events: [diagnostics.failed_model_catalog_event_capacity]diagnostics.ModelCatalogEvent = undefined;
    const count = diagnostics.snapshotFailedModelCatalogEvents(&events);
    var reported: usize = 0;
    var index = count;
    while (index > 0 and reported < model_catalog_problems_shown) {
        index -= 1;
        const event = &events[index];
        reported += 1;
        try p.writeProblem("model_catalog", .{
            .event = event.name(),
            .detail = optText(event.detail()),
        });
    }
}

/// The newest failed sign-in events: a refresh, an issuer request, or an
/// `auth.lock` wait that failed, or a prompt that waits for a sign-in. They
/// come from the kept failures, so later sign-in events never remove them.
fn writeSignInProblems(p: *Records) !void {
    var events: [diagnostics.failed_sign_in_event_capacity]diagnostics.SignInEvent = undefined;
    const count = diagnostics.snapshotFailedSignInEvents(&events);
    var index = count;
    while (index > count -| sign_in_problems_shown) {
        index -= 1;
        const event = &events[index];
        try p.writeProblem("sign_in", .{
            .at = timeMs(event.timestamp_ms),
            .event = event.name(),
            .detail = optText(event.detail()),
        });
    }
}

/// The newest replies cut off at their output limit while they called tools.
/// The provider answered each with a success, so the network problems never
/// list them.
fn writeOutputLimitProblems(p: *Records, chat: u64) !void {
    var buf: [diagnostics.output_limit_stop_capacity]diagnostics.OutputLimitStop = undefined;
    const stops = ofChat(diagnostics.OutputLimitStop, buf[0..diagnostics.snapshotOutputLimitStops(&buf)], chat);
    const count = stops.len;
    var index = count;
    while (index > count -| output_limit_problems_shown) {
        index -= 1;
        const stop = &stops[index];
        try p.writeProblem("output_limit", .{
            .action = @tagName(stop.action),
            .model = stop.model(),
            .subagent_id = nzU64(stop.subagent_id),
            .turn_id = stop.turn_id,
            .step_id = stop.step_id,
            .max_output_tokens = optU64(if (stop.outputLimit()) |v| @as(u64, v) else null),
            .output_tokens = optU64(if (stop.outputTokens()) |v| @as(u64, v) else null),
            .raised_to = optU64(if (stop.raisedTo()) |v| @as(u64, v) else null),
            .complete_tool_calls = stop.complete_calls,
            .cut_tool_calls = stop.cut_calls,
            .cut_tool = maybeText(if (stop.cutTool()) |tool| traceToolDisplayName(tool) else null),
            .in_a_row = stop.in_a_row,
        });
    }
}

/// Writes the last-shutdown section for a read of the saved report. A report
/// that cannot be read as a regular file is `unreadable`.
fn writeLastShutdownRead(r: *Records, read: io_mod.FileRead) !void {
    switch (read) {
        .bytes => |bytes| try writeLastShutdown(r, bytes),
        .missing, .too_large => try writeLastShutdown(r, null),
        .unreadable => {
            try r.begin("last_shutdown");
            try r.text("status", "unreadable");
            try r.end();
        },
    }
}

/// `contents` is the saved last-shutdown report, or null when there is none.
fn writeLastShutdown(r: *Records, contents: ?[]const u8) !void {
    try r.begin("last_shutdown");
    const report = contents orelse {
        try r.text("status", "none");
        return r.end();
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, r.arena, report, .{}) catch {
        try r.text("status", "unreadable");
        return r.end();
    };
    if (parsed != .object) {
        try r.text("status", "unreadable");
        return r.end();
    }
    const root = parsed.object;
    try r.text("status", "recorded");
    if (root.get("total_ms")) |value| if (value == .integer) try r.number("total_ms", value.integer);
    if (root.get("recorded_at_ms")) |value| if (value == .integer) try r.time("recorded_at", value.integer);
    if (root.get("pid")) |value| if (value == .integer and value.integer > 0) try r.number("pid", value.integer);
    if (root.get("session_id")) |value| if (value == .string) try r.optionalText("session_id", value.string);
    if (root.get("stages")) |stages| if (stages == .array) {
        try r.beginArray("stages");
        for (stages.array.items) |stage| {
            if (stage != .object) continue;
            try r.beginItem();
            if (stage.object.get("name")) |name| if (name == .string) try r.text("name", name.string);
            if (stage.object.get("step_ms")) |step| if (step == .integer) try r.number("step_ms", step.integer);
            if (stage.object.get("steps")) |steps| if (steps == .array) {
                try r.beginArray("steps");
                for (steps.array.items) |item| {
                    if (item != .object) continue;
                    const name = item.object.get("name") orelse continue;
                    const ms = item.object.get("step_ms") orelse continue;
                    if (name != .string or ms != .integer or ms.integer < 0) continue;
                    try r.writeItem(.{ .name = textVal(name.string), .step_ms = ms.integer });
                }
                try r.endArray();
            };
            try r.endItem();
        }
        try r.endArray();
    };
    try r.end();
}

/// The most bytes of the saved crash report that `readLastCrashReport` reads,
/// and that `writeCrashReport` writes. A longer file reads as `too_large`.
const last_crash_max_bytes = 16 * 1024 * 1024;

/// The crash report that `writeCrashReport` saved under `home`, read for the
/// /trace report. The bytes are allocated in `alloc`. A home folder that is
/// not known reads as missing.
fn readLastCrashReportIn(alloc: std.mem.Allocator, home_dir: ?[]const u8) io_mod.FileRead {
    const home = home_dir orelse return .missing;
    const path = profile_paths.lastCrashReportPath(alloc, home) catch return .unreadable;
    defer alloc.free(path);
    return readLastCrashReportAt(alloc, path);
}

/// Reads the crash report at `path`, as `readLastCrashReport` does.
fn readLastCrashReportAt(alloc: std.mem.Allocator, path: []const u8) io_mod.FileRead {
    return readCrashReportWithin(alloc, path, last_crash_max_bytes);
}

/// Reads the crash report at `path`, of at most `max_bytes`.
fn readCrashReportWithin(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) io_mod.FileRead {
    return io_mod.readRegularFile(alloc, path, max_bytes + 1);
}

/// Writes the last-crash section for a read of the saved report. A report that
/// cannot be read as a regular file is `unreadable`; one over the cap is
/// `too_large`; a missing one is `none`.
fn writeLastCrashRead(r: *Records, read: io_mod.FileRead, now_ms: i64) !void {
    switch (read) {
        .bytes => |bytes| try writeLastCrash(r, bytes, now_ms),
        .missing => try writeLastCrash(r, null, now_ms),
        .too_large => try writeLastCrashStatus(r, "too_large"),
        .unreadable => try writeLastCrashStatus(r, "unreadable"),
    }
}

/// `contents` is the saved crash report, or null when there is none. Its
/// first two lines must be the `fx_trace` header and the `fatal_error` record.
/// Every JSON object line is then embedded as a `last_crash_record`; other
/// lines are counted as skipped.
fn writeLastCrash(r: *Records, contents: ?[]const u8, now_ms: i64) !void {
    const report = contents orelse return writeLastCrashStatus(r, "none");
    var objects: std.ArrayList(std.json.Value) = .empty;
    var skipped: usize = 0;
    var position: usize = 0;
    var header: ?std.json.Value = null;
    var fatal: ?std.json.Value = null;
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        position += 1;
        // A report can be 16 MB, so a cancelled job stops while it reads one.
        if (position % crash_lines_per_cancel_check == 0) try r.stopIfCancelled();
        const object = try parseObjectLine(r.arena, line);
        if (position == 1) header = object;
        if (position == 2) fatal = object;
        if (object) |value| {
            try objects.append(r.arena, value);
        } else {
            skipped += 1;
        }
    }
    const head = recordOfType(header, "fx_trace") orelse return writeLastCrashStatus(r, "unreadable");
    const crash = recordOfType(fatal, "fatal_error") orelse return writeLastCrashStatus(r, "unreadable");
    const crash_at_ms = crashTimeMs(crash);
    const known_at_ms = knownTime(crash_at_ms);
    const check = checkCrashReport(crash_at_ms, now_ms);
    if (check != .current) {
        // The report stays on disk, but `/trace` shows only its status and time.
        try r.begin("last_crash");
        try r.text("status", @tagName(check));
        if (known_at_ms) |ms| try r.time("at", ms);
        return r.end();
    }
    if (known_at_ms) |ms| r.included_crash = .{ .at_ms = ms };
    try r.begin("last_crash");
    try r.text("status", "recorded");
    try textField(r, "error", crash, "error");
    try maskedTextField(r, "message", crash, "message");
    try textField(r, "pc_offset", crash, "pc_offset");
    if (known_at_ms) |ms| try r.time("at", ms);
    try textField(r, "fx_version", head, "fx_version");
    try textField(r, "git_commit", head, "git_commit");
    try r.number("records", objects.items.len);
    try r.number("skipped", skipped);
    try r.end();
    for (objects.items, 1..) |object, index| {
        if (index % crash_lines_per_cancel_check == 0) try r.stopIfCancelled();
        try r.begin("last_crash_record");
        try r.parsedValue("record", try shownRecord(r.arena, object));
        try r.end();
    }
}

/// How many lines of a saved crash report a cancelled `/trace` job reads or writes before it stops.
const crash_lines_per_cancel_check = 256;

fn writeLastCrashStatus(r: *Records, status: []const u8) !void {
    try r.begin("last_crash");
    try r.text("status", status);
    try r.end();
}

/// How old a crash can be and still be shown in `/trace`: 24 hours.
const crash_report_max_age_ms: i64 = 24 * 60 * 60 * 1000;
/// How far a crash time may be ahead of the clock, for clock skew: 5 minutes.
const crash_report_max_skew_ms: i64 = 5 * 60 * 1000;

/// Whether `/trace` shows a saved crash report, and if not, the `status` that
/// it shows in its place.
const CrashReportCheck = enum {
    /// Shown: the crash is at most `crash_report_max_age_ms` old, and at most
    /// `crash_report_max_skew_ms` ahead of the clock.
    current,
    /// The crash was more than `crash_report_max_age_ms` before now.
    stale,
    /// The crash time is more than `crash_report_max_skew_ms` after now.
    future,
    /// The report has no usable time.
    undated,
};

/// The one place that decides which saved crash reports `/trace` shows. Times
/// outside the years 1970 to 9999 count as no time.
fn checkCrashReport(crash_at_ms: ?i64, now_ms: i64) CrashReportCheck {
    const at_ms = knownTime(crash_at_ms) orelse return .undated;
    if (at_ms > now_ms + crash_report_max_skew_ms) return .future;
    if (at_ms < now_ms - crash_report_max_age_ms) return .stale;
    return .current;
}

/// The time of a saved crash: the `fatal_error` line's `at_ms`. Null when the key
/// is missing or its value is not a whole number. Both writers set `at` and
/// `at_ms` together, so a report without `at_ms` has no time.
fn crashTimeMs(crash: std.json.ObjectMap) ?i64 {
    const value = crash.get("at_ms") orelse return null;
    return if (value == .integer) value.integer else null;
}

/// `ms` when `formatUtc` can write it, or null when it is unknown or outside
/// the years 1970 to 9999.
fn knownTime(ms: ?i64) ?i64 {
    const value = ms orelse return null;
    if (value <= 0 or value > local_time.max_timestamp_ms) return null;
    return value;
}

/// Writes `object[key]` as the text field `name`, with obvious secrets masked.
fn maskedTextField(r: *Records, name: []const u8, object: std.json.ObjectMap, key: []const u8) !void {
    if (object.get(key)) |value| if (value == .string) try r.masked(name, value.string);
}

/// The record as `/trace` shows it. The message of a `fatal_error` record is
/// masked as the `last_crash` message is. The change is made on a copy, so the
/// parsed record is not changed.
fn shownRecord(arena: std.mem.Allocator, object: std.json.Value) !std.json.Value {
    const crash = recordOfType(object, "fatal_error") orelse return object;
    const message = crash.get("message") orelse return object;
    if (message != .string) return object;
    var copy = try crash.clone(arena);
    try copy.put(arena, "message", .{ .string = try text_utils.maskSecretsCutShort(arena, message.string) });
    return .{ .object = copy };
}

/// The line's JSON object, or null when the line is not one. Running out of
/// memory is the only error.
fn parseObjectLine(arena: std.mem.Allocator, line: []const u8) !?std.json.Value {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return if (value == .object) value else null;
}

/// The object of `value` when it is a record of `record_type`, else null.
fn recordOfType(value: ?std.json.Value, record_type: []const u8) ?std.json.ObjectMap {
    const found = value orelse return null;
    if (found != .object) return null;
    const kind = found.object.get("type") orelse return null;
    if (kind != .string or !std.mem.eql(u8, kind.string, record_type)) return null;
    return found.object;
}

/// Writes `object[key]` as the text field `name` when it is a string.
fn textField(r: *Records, name: []const u8, object: std.json.ObjectMap, key: []const u8) !void {
    if (object.get(key)) |value| if (value == .string) try r.text(name, value.string);
}

/// The always-on compaction decisions and failures, so a shared trace
/// explains what compaction did even when FX_TRACE was off.
fn writeCompaction(r: *Records, chat: u64) !void {
    const window = try r.arena.alloc(diagnostics.CompactionEvent, diagnostics.compaction_ring_capacity);
    const all = window[0..diagnostics.snapshotCompactionEvents(window)];
    // Every chat's events share the window, so it overwrote this many of any chat.
    const overwritten_before = if (all.len > 0) all[0].sequence -| 1 else @as(u64, 0);
    const events = ofChat(diagnostics.CompactionEvent, all, chat);
    const kept_buf = try r.arena.alloc(diagnostics.CompactionEvent, diagnostics.failed_compaction_event_capacity);
    const kept = ofChat(diagnostics.CompactionEvent, kept_buf[0..diagnostics.snapshotFailedCompactionEvents(kept_buf)], chat);
    var failed: usize = 0;
    for (events) |*event| {
        if (event.failed) failed += 1;
    }
    try r.writeRecord("compaction", .{
        .retained = events.len,
        .failed = failed,
        .overwritten_before = overwritten_before,
        .kept_failures = kept.len,
        // Read after the snapshot, so it is never less than `kept_failures`.
        .session_failures = optU64(if (chat == 0) diagnostics.compactionFailureCount() else diagnostics.chatCompactionFailureCount(chat)),
    });
    for (events) |*event| {
        try r.begin("compaction_event");
        try writeCompactionEventFields(r, event);
        try r.end();
    }
    for (kept) |*event| {
        try r.begin("failed_compaction_event");
        try writeCompactionEventFields(r, event);
        try r.end();
    }
}

noinline fn writeCompactionEventFields(r: *Records, event: *const diagnostics.CompactionEvent) !void {
    // A detail holds internal counters and names, and for a failed
    // summary request the provider's error text, which was masked when
    // it was recorded (src/core/compactor/trace.zig).
    try r.writeFields(.{
        .at = timeMs(event.timestamp_ms),
        .sequence = event.sequence,
        .event = event.name(),
        .turn_id = nzU64(event.turn_id),
        .step_id = nzU64(event.step_id),
        .subagent_id = nzU64(event.subagent_id),
        .failed = event.failed,
        .detail = maybeText(if (event.detail_len > 0) try neutralized(r.arena, event.detail()) else null),
        .truncated = event.truncated,
    });
}

fn lastInterruptedTurn(items: []const types.HistoryTurn) ?types.InterruptedHistoryTurn {
    if (items.len == 0) return null;
    return switch (items[items.len - 1]) {
        .interrupted => |entry| if (entry.steering_handoff) null else entry,
        else => null,
    };
}

fn writeInterruptedTurn(r: *Records, history: []const types.HistoryTurn) !void {
    const entry = lastInterruptedTurn(history) orelse return;
    try r.begin("interrupted_turn");
    if (entry.tool_call) |call| {
        try r.text("in_flight_tool", traceToolDisplayName(call.name));
        // A call that may hold a fetch's URL keeps no arguments, as a
        // finished one keeps none.
        if (call.arguments_json.len > 0 and !diagnostics.omitsToolPayloads(call.name, call.arguments_json)) {
            try r.maskedTool("in_flight_args", call.arguments_json[0..text_utils.secretSafePrefixLen(call.arguments_json, tool_args_max_bytes)]);
            try r.number("in_flight_args_bytes", call.arguments_json.len);
        }
    }
    try r.beginArray("completed_tools");
    for (entry.completed_tool_names) |name| try r.itemText(traceToolDisplayName(name));
    try r.endArray();
    try r.end();
}

/// The `key_stops` record, then a `key_stop` record for each stop key of
/// `chat` that the ring keeps, oldest first, so a trace can name the
/// composer's Ctrl+C or Esc that stopped a turn.
noinline fn writeKeyStops(r: *Records, chat: u64) !void {
    var buf: [diagnostics.key_stop_capacity]diagnostics.KeyStop = undefined;
    const kept = buf[0..diagnostics.snapshotKeyStops(&buf)];
    const overwritten_before = if (kept.len > 0) kept[0].sequence -| 1 else 0;
    const stops = ofChat(diagnostics.KeyStop, kept, chat);
    try r.writeRecord("key_stops", .{
        .retained = stops.len,
        .capacity = u64Val(diagnostics.key_stop_capacity),
        .overwritten_before = overwritten_before,
    });
    for (stops) |*stop| {
        try r.writeRecord("key_stop", .{
            .at = timeMs(stop.timestamp_ms),
            .sequence = stop.sequence,
            .key = @tagName(stop.key),
            .esc_gap_ms = optU64(if (stop.esc_gap_ms) |gap| @as(u64, gap) else null),
            .stopped = @tagName(stop.stopped),
            .source = sourceId(stop.subagent_id),
            .turn_id = nzU64(stop.turn_id),
        });
    }
}

/// The retained session title outcome, so a shared trace can explain why a
/// session has no generated title even when FX_TRACE was off.
fn writeSessionTitle(r: *Records, app: anytype) !void {
    const App = @TypeOf(app.*);
    if (comptime !agents.hasAgentField(App, "session_persistence")) return;
    const agent = agents.screenAgentOf(app);
    const Persistence = @TypeOf(agent.session_persistence);
    if (comptime !@hasField(Persistence, "title_generation")) return;
    const TitleGeneration = @TypeOf(agent.session_persistence.title_generation);
    if (comptime !@hasField(TitleGeneration, "last")) return;

    try r.begin("session_title");
    if (comptime @hasField(App, "session_title_generation")) try r.boolean("setting", app.session_title_generation);
    if (comptime agents.hasAgentField(App, "session_title")) {
        if (agent.session_title.items.len > 0) try r.masked("title", agent.session_title.items);
    }
    const generation = &agent.session_persistence.title_generation;
    if (generation.task) |task| {
        const elapsed: ?i64 = if (task.started_at_ms > 0) blk: {
            const d = io_mod.milliTimestamp() - task.started_at_ms;
            break :blk if (d >= 0) d else null;
        } else null;
        try r.writeObject("generation", .{
            .status = textVal("running"),
            .session = task.session_id,
            .model = task.model,
            .elapsed_ms = optI64(elapsed),
        });
    } else {
        const last = &generation.last;
        try r.writeObject("generation", .{
            .status = @tagName(last.status),
            .session = optText(last.sessionId()),
            .model = optText(last.model()),
            .reason = maybeText(if (last.reason) |reason| @tagName(reason) else null),
            .detail = optText(last.detail),
            .elapsed_ms = optI64(if (last.elapsed_ms >= 0) @as(i64, last.elapsed_ms) else null),
        });
    }
    try r.end();
}

/// Turns written for one subagent, newest first.
const subagent_turns_shown: usize = 8;
/// Bytes kept of a subagent's masked title, status row, task, and failure
/// reason.
const subagent_text_max_bytes: usize = 400;

/// What the subagent records read.
const SubagentsInput = struct {
    /// The app's subagents, in the order they started.
    rows: []const app_agents_runtime.TraceRow = &.{},
    /// Their hosts' registry entries.
    registry: []const subagent_tool_host.Runtime.TraceChild = &.{},
    /// Set when a host's registry could not be read.
    registry_error: ?anyerror = null,
    /// Whether every host's registry was read.
    registry_read: RegistryResult = .read,
    /// The retained subagent turns, oldest first.
    turns: []const diagnostics.SubagentTurn = &.{},
    /// Null when the chat keeps no count (`chat_totals.capacity`).
    turns_total: ?u64 = 0,
    /// The tool-call window, oldest first.
    calls: []const diagnostics.ToolCallMetric = &.{},
};

/// How a report reads its hosts' subagent registries.
const RegistryRead = enum {
    /// Each one, unless another thread holds its locks (`/trace`).
    read_when_free,
    /// None: a crash report reads no registry, which can be in the middle of
    /// a save while the crash report saves.
    skip,
};

/// What a report wrote of its hosts' registries.
const RegistryResult = enum { read, skipped, busy };

/// Each subagent with what the agent list and its host's registry say of
/// it, and its newest turns, so the `subagent_id` of a tool or network call
/// names one subagent. No read waits: a busy subagent worker reads as
/// unavailable, and so do the registries while another thread holds a host's
/// locks (`RULES.md` R2.1, R2.3).
fn writeSubagents(r: *Records, app: anytype, how: RegistryRead, chat: u64) !void {
    const App = @TypeOf(app.*);
    var input: SubagentsInput = .{};
    if (comptime @hasField(App, "child_agents")) {
        var rows: std.ArrayList(app_agents_runtime.TraceRow) = .empty;
        try app_agents_runtime.Runtime(App).traceRows(app, r.arena, &rows);
        input.rows = ofChat(app_agents_runtime.TraceRow, rows.items, chat);
        switch (how) {
            .skip => input.registry_read = .skipped,
            .read_when_free => {
                var hosts: std.ArrayList(*subagent_tool_host.Runtime) = .empty;
                var registry: std.ArrayList(subagent_tool_host.Runtime.TraceChild) = .empty;
                for (input.rows) |row| {
                    const host = row.host orelse continue;
                    if (std.mem.findScalar(*subagent_tool_host.Runtime, hosts.items, host) != null) continue;
                    try hosts.append(r.arena, host);
                    const listing = host.tryTraceChildren(r.arena) catch |err| {
                        input.registry_error = err;
                        continue;
                    } orelse {
                        input.registry_read = .busy;
                        continue;
                    };
                    try registry.appendSlice(r.arena, listing);
                }
                input.registry = registry.items;
            },
        }
    }
    const turns = try r.arena.alloc(diagnostics.SubagentTurn, diagnostics.subagent_turn_capacity);
    input.turns = ofChat(diagnostics.SubagentTurn, turns[0..diagnostics.snapshotSubagentTurns(turns)], chat);
    input.turns_total = if (chat == 0) diagnostics.subagentTurnTotal() else diagnostics.chatSubagentTurnTotal(chat);
    const calls = try r.arena.alloc(diagnostics.ToolCallMetric, diagnostics.tool_call_ring_capacity);
    input.calls = ofChat(diagnostics.ToolCallMetric, calls[0..diagnostics.snapshotToolCalls(calls)], chat);
    try writeSubagentRecords(r, input);
}

fn writeSubagentRecords(r: *Records, input: SubagentsInput) !void {
    try r.begin("subagents");
    try r.writeFields(.{
        .open = input.rows.len,
        .turns_retained = input.turns.len,
        .turns_total = optU64(input.turns_total),
        .registry_error = maybeText(if (input.registry_error) |err| @errorName(err) else null),
    });
    switch (input.registry_read) {
        .read => {},
        .skipped => try r.writeObject("registry", .{
            .status = textVal("skipped"),
            .reason = textVal("crash_report"),
        }),
        .busy => try r.writeObject("registry", .{
            .status = textVal("unavailable"),
            .reason = textVal("lock_busy"),
        }),
    }
    var unmatched = false;
    for (input.calls, 0..) |call, index| {
        if (call.subagent_id == 0 or findSubagentTurn(input.turns, call.subagent_id) != null) continue;
        if (subagentIdSeenBefore(input.calls[0..index], call.subagent_id)) continue;
        if (!unmatched) try r.beginArray("unmatched_subagent_ids");
        unmatched = true;
        try r.json.write(call.subagent_id);
    }
    if (unmatched) try r.endArray();
    try r.end();

    for (input.rows) |row| {
        try r.begin("subagent");
        const child_opt = findTraceChild(input.registry, row.id);
        try r.writeFields(.{
            .open = boolVal(true),
            .name = optMasked(row.name),
            .session_id = row.id,
            .profile = row.profile,
            .state = row.state,
            .activity = textVal(if (child_opt) |c| (if (c.closing) "closing" else @tagName(c.phase)) else "unknown"),
            .last_outcome = textVal(if (child_opt) |c| (if (c.last_outcome) |o| @tagName(o) else "none") else "unknown"),
        });
        if (child_opt) |child| try writeSubagentText(r, "last_reason", child.last_failure);
        try r.writeFields(.{
            .model = optText(row.model),
            .effort = optText(row.effort),
        });
        try writeSubagentText(r, "title", row.title);
        try writeSubagentText(r, "status", row.status);
        try endSubagentRecord(r, input, row.id);
    }

    // A session with retained turns and no open subagent, such as a closed
    // one, listed once at its newest turn.
    var index = input.turns.len;
    while (index > 0) {
        index -= 1;
        const session_id = input.turns[index].sessionId();
        if (findTraceRow(input.rows, session_id)) continue;
        if (sessionListedAfter(input.turns, index, session_id)) continue;
        try r.begin("subagent");
        try r.writeFields(.{
            .open = boolVal(false),
            .name = optMasked(input.turns[index].name()),
            .session_id = session_id,
        });
        try endSubagentRecord(r, input, session_id);
    }
}

/// Ends subagent `session_id`'s record with its task, its retained turns,
/// and its calls in the tool-call window, then writes its newest turns,
/// newest first.
fn endSubagentRecord(r: *Records, input: SubagentsInput, session_id: []const u8) !void {
    var retained: usize = 0;
    var index = input.turns.len;
    while (index > 0) {
        index -= 1;
        const turn = &input.turns[index];
        if (!std.mem.eql(u8, turn.sessionId(), session_id)) continue;
        if (retained == 0 and turn.prompt_total_bytes > 0) {
            try r.optionalText("task", try maskedSubagentText(r, turn.prompt()));
            try r.number("task_bytes", turn.prompt_total_bytes);
        }
        retained += 1;
    }
    try r.number("turns_retained", retained);
    if (retained > subagent_turns_shown) try r.number("turns_omitted", retained - subagent_turns_shown);
    var calls: usize = 0;
    var not_succeeded: usize = 0;
    for (input.calls) |call| {
        if (call.subagent_id == 0) continue;
        const turn = findSubagentTurn(input.turns, call.subagent_id) orelse continue;
        if (!std.mem.eql(u8, turn.sessionId(), session_id)) continue;
        calls += 1;
        if (call.outcome != .succeeded) not_succeeded += 1;
    }
    try r.writeObject("tool_calls", .{
        .retained = calls,
        .not_succeeded = not_succeeded,
    });
    try r.end();

    var shown: usize = 0;
    index = input.turns.len;
    while (index > 0 and shown < subagent_turns_shown) {
        index -= 1;
        const turn = &input.turns[index];
        if (!std.mem.eql(u8, turn.sessionId(), session_id)) continue;
        shown += 1;
        try r.writeRecord("subagent_turn", .{
            .session_id = session_id,
            .name = optMasked(turn.name()),
            .source = sourceId(turn.subagent_id),
            .outcome = turn.outcome(),
            .model = optText(turn.model()),
            .effort = optText(turn.effort()),
            .started_at = timeMs(turn.started_at_ms),
            .duration_ms = optI64(if (turn.ended_at_ms != 0) @max(turn.ended_at_ms - turn.started_at_ms, 0) else null),
        });
    }
}

/// Writes `value` masked and cut, with `<name>_bytes` when it was cut, or
/// nothing when it is empty.
noinline fn writeSubagentText(r: *Records, name: []const u8, value: []const u8) !void {
    if (value.len == 0) return;
    const masked = try text_utils.maskSecretsCutShort(r.arena, value);
    const kept = text_utils.utf8PrefixByBytes(masked, subagent_text_max_bytes);
    try r.text(name, kept);
    if (kept.len < masked.len) {
        var key_buf: [64]u8 = undefined;
        try r.uint(joinKey(&key_buf, name, "_bytes"), masked.len);
    }
}

/// `value` with secrets masked, cut to `subagent_text_max_bytes` on a UTF-8
/// boundary. Masking comes first, so this cut never splits a secret the mask
/// would have found. A task comes already cut from the turn ring, which keeps
/// no part of a secret its cut splits (`text_utils.secretSafePrefixLen`), so
/// no part of a secret that cut shortened reaches the mask.
fn maskedSubagentText(r: *Records, value: []const u8) ![]const u8 {
    return text_utils.utf8PrefixByBytes(try text_utils.maskSecretsCutShort(r.arena, value), subagent_text_max_bytes);
}

fn findTraceChild(registry: []const subagent_tool_host.Runtime.TraceChild, id: []const u8) ?*const subagent_tool_host.Runtime.TraceChild {
    for (registry) |*child| if (std.mem.eql(u8, child.id, id)) return child;
    return null;
}

fn findTraceRow(rows: []const app_agents_runtime.TraceRow, id: []const u8) bool {
    for (rows) |row| if (std.mem.eql(u8, row.id, id)) return true;
    return false;
}

fn findSubagentTurn(turns: []const diagnostics.SubagentTurn, subagent_id: u64) ?*const diagnostics.SubagentTurn {
    for (turns) |*turn| if (turn.subagent_id == subagent_id) return turn;
    return null;
}

/// Whether a turn newer than `index` ran for `session_id`, so that session
/// is listed already.
fn sessionListedAfter(turns: []const diagnostics.SubagentTurn, index: usize, session_id: []const u8) bool {
    for (turns[index + 1 ..]) |*turn| if (std.mem.eql(u8, turn.sessionId(), session_id)) return true;
    return false;
}

fn subagentIdSeenBefore(calls: []const diagnostics.ToolCallMetric, subagent_id: u64) bool {
    for (calls) |call| if (call.subagent_id == subagent_id) return true;
    return false;
}

/// Writes `call`'s fields. `window` is the network window the trace holds:
/// a failed send of a turn's request names the later try of the same
/// request that answered, when the window holds it.
noinline fn writeNetworkCallFields(r: *Records, call: *const diagnostics.NetworkCall, window: []const diagnostics.NetworkCall) !void {
    // Gateway text comes from outside fx, so it is masked like tool output.
    try r.writeFields(.{
        .at = timeMs(call.started_at_ms),
        .model = call.model(),
        .kind = @tagName(call.kind),
        .provider = optText(call.providerName()),
        .source = sourceId(call.subagent_id),
        .@"error" = optText(call.errorName()),
        .status = nzU64(call.status),
        .outcome = maybeText(if (call.replaced_by_steering) "replaced_by_steering" else if (call.unanswered()) |disposition| @tagName(disposition) else null),
        .failure_cause = maybeText(if (call.failure_cause) |cause| @tagName(cause) else null),
        .@"try" = nzU64(call.try_number),
        .recovered_on_try = nzU64(recoveredOnTry(call, window) orelse 0),
        .duration_ms = call.duration_ms,
        .awake_ms = optU64(if (call.awake_ms) |ms| @as(u64, ms) else null),
        .request_bytes = nzU64(call.request_bytes),
        .response_bytes = call.response_bytes,
        .host = optText(redactedHost(call.host())),
        .dns_error = optText(call.dnsError()),
        .so_error = optText(call.soError()),
        .x_vercel_id = optMasked(redactedHost(call.xVercelId())),
        .delivery = maybeText(if (call.delivery) |delivery| @tagName(delivery) else null),
        .backoff_step = optU64(if (call.backoff_step) |step| @as(u64, step) else null),
        .offline_step = optU64(if (call.offline_step) |step| @as(u64, step) else null),
        .input_tokens = optU64(if (call.input_tokens) |t| @as(u64, t) else null),
        .output_tokens = optU64(if (call.output_tokens) |t| @as(u64, t) else null),
        .cache_read_tokens = optU64(if (call.cache_read_tokens) |t| @as(u64, t) else null),
        .cache_write_tokens = optU64(if (call.cache_write_tokens) |t| @as(u64, t) else null),
        .first_output_ms = optU64(if (call.first_output_ms) |ms| @as(u64, ms) else null),
        .web_search_requests = optU64(if (call.is_web_search) @as(u64, call.web_search_requests) else null),
        .stop_reason = optText(call.terminalStopReason()),
        .provider_stop_reason = optText(call.providerStopReason()),
        .turn_id = nzU64(call.turn_id),
        .step_id = nzU64(call.step_id),
        .generation_id = optText(call.generationId()),
        .served_by = optText(call.servedBy()),
        .effort = optText(call.effort()),
        .gateway_error = optMasked(call.gatewayErrorMessage()),
        .gateway_schema = optMasked(call.gatewaySchemaDiagnostic()),
        .request_shape = optMasked(call.gatewayRequestShape()),
    });
}

/// The later try of `failed`'s request that answered, when `failed` is a
/// failed send of a turn's request and `window` holds that try.
fn recoveredOnTry(failed: *const diagnostics.NetworkCall, window: []const diagnostics.NetworkCall) ?u16 {
    if (!failed.isError() or failed.try_number == 0 or failed.turn_id == 0) return null;
    for (window) |*call| {
        if (call.turn_id != failed.turn_id or call.step_id != failed.step_id or call.chat != failed.chat) continue;
        if (call.try_number > failed.try_number and !call.isError()) return call.try_number;
    }
    return null;
}

/// The chat's totals, its per-turn rollup, and whether the bounded ring
/// still holds every call of it, so a trace is never read as the whole
/// session when the ring has dropped older calls.
noinline fn writeNetwork(r: *Records, chat: u64, restored_history: bool) !void {
    const window = try r.arena.alloc(diagnostics.NetworkCall, diagnostics.network_ring_capacity);
    const calls = ofChat(diagnostics.NetworkCall, window[0..diagnostics.snapshotNetworkCalls(window)], chat);
    const count = calls.len;
    // Before the totals, so `session.errors` is never less than
    // `kept_failures`.
    const kept_buf = try r.arena.alloc(diagnostics.NetworkCall, diagnostics.failed_network_call_capacity);
    const kept = ofChat(diagnostics.NetworkCall, kept_buf[0..diagnostics.snapshotFailedNetworkCalls(kept_buf)], chat);
    const kept_count = kept.len;
    var ok_count: u64 = 0;
    var error_count: u64 = 0;
    var replaced_count: u64 = 0;
    var total_ms: u64 = 0;
    var max_ms: u32 = 0;
    var min_ms: u32 = std.math.maxInt(u32);
    for (calls) |*call| {
        if (call.replaced_by_steering) {
            replaced_count += 1;
        } else if (call.isError()) {
            error_count += 1;
        } else {
            ok_count += 1;
        }
        total_ms += call.duration_ms;
        max_ms = @max(max_ms, call.duration_ms);
        min_ms = @min(min_ms, call.duration_ms);
    }
    // Null when the chat keeps no totals: then the window's coverage is unknown.
    const lifetime: ?diagnostics.NetworkLifetimeStats = if (chat == 0) diagnostics.networkLifetimeStats() else diagnostics.chatNetworkLifetimeStats(chat);
    var rollup_buf: [diagnostics.network_turn_rollup_capacity]diagnostics.NetworkTurnRollup = undefined;
    const rollups = ofChat(diagnostics.NetworkTurnRollup, rollup_buf[0..diagnostics.snapshotNetworkTurnRollups(&rollup_buf)], chat);
    // A resumed session's earlier calls ran in another process, so the
    // window never holds all of the session's calls.
    const complete = !restored_history and if (lifetime) |totals| totals.total_calls <= count else false;

    try r.begin("network");
    try r.writeFields(.{
        .retained = count,
        .ok = ok_count,
        .errors = error_count,
        .replaced = nzU64(replaced_count),
        .avg_ms = optU64(if (count > 0) total_ms / count else null),
        .min_ms = optU64(if (count > 0) @as(u64, min_ms) else null),
        .max_ms = optU64(if (count > 0) @as(u64, max_ms) else null),
    });
    if (lifetime) |totals| {
        try r.writeObject("session", .{
            .calls = totals.total_calls,
            .ok = totals.ok_calls,
            .errors = totals.error_calls,
            .replaced = nzU64(totals.replaced_calls),
            .total_ms = totals.total_duration_ms,
        });
    } else {
        try writeChatTotalsUnavailable(r, "session");
    }
    try r.writeFields(.{
        .complete = complete,
        .restored_history = restored_history,
        .oldest_retained_at = optTimeMs(if (!complete and count > 0) calls[0].started_at_ms else null),
        .turns_retained = rollups.len,
        .turns_evicted = optU64(if (lifetime) |totals| totals.evicted_turns else null),
        .kept_failures = kept_count,
        .os_errors = diagnostics.osErrorCount(),
        .net_steps = diagnostics.netStepCount(),
    });
    try r.end();

    for (rollups) |*rollup| {
        try r.writeRecord("network_turn", .{
            .turn_id = rollup.turn_id,
            .calls = rollup.calls,
            .errors = rollup.error_calls,
            .subagent_calls = rollup.subagent_calls,
            .total_ms = rollup.total_duration_ms,
            .first_started_at = timeMs(rollup.first_started_at_ms),
        });
    }
    for (calls) |*call| {
        try r.begin("network_call");
        try writeNetworkCallFields(r, call, calls);
        try r.end();
    }
    for (kept) |*call| {
        try r.begin("failed_network_call");
        try writeNetworkCallFields(r, call, calls);
        try r.end();
    }
    try writeNetSteps(r);
    if (comptime !diagnostics.os_errors_kept) return;
    var notes: [diagnostics.os_error_capacity]diagnostics.OsError = undefined;
    for (notes[0..diagnostics.snapshotOsErrors(&notes)]) |note| {
        try r.begin("os_error");
        try writeOsErrorFields(r, note);
        try r.end();
    }
}

fn redactedHost(value: []const u8) []const u8 {
    return if (text_utils.textHoldsDelimitedKey(value)) "[redacted]" else value;
}

fn writeNetSteps(r: *Records) !void {
    if (comptime !diagnostics.net_steps_kept) return;
    const buf = try r.arena.alloc(diagnostics.NetStep, diagnostics.net_step_capacity);
    for (buf[0..diagnostics.snapshotNetSteps(buf)]) |*step| {
        const target = step.target();
        try r.writeRecord("net_step", .{
            .kind = @tagName(step.kind),
            .target = if (step.kind == .connect) target else redactedHost(target),
            .started_at = timeMs(step.started_at_ms),
            .duration_ms = step.duration_ms,
            .result = step.result.name(),
        });
    }
}

/// The object `name` of a chat that keeps no totals, because more chats
/// were open than fx counts at once (`chat_totals.capacity`).
fn writeChatTotalsUnavailable(r: *Records, name: []const u8) !void {
    try r.writeObject(name, .{
        .status = textVal("unavailable"),
        .reason = textVal("too_many_chats"),
    });
}

/// Catalog cache state, the selected model's resolved capabilities, and the
/// always-on catalog events, so a shared trace explains why an image or a
/// capability-dependent feature was rejected.
fn writeModelCatalog(r: *Records, app: anytype) !void {
    const App = @TypeOf(app.*);
    var events: [diagnostics.model_catalog_ring_capacity]diagnostics.ModelCatalogEvent = undefined;
    const count = diagnostics.snapshotModelCatalogEvents(&events);
    const kept = try r.arena.alloc(diagnostics.ModelCatalogEvent, diagnostics.failed_model_catalog_event_capacity);
    const kept_count = diagnostics.snapshotFailedModelCatalogEvents(kept);

    try r.begin("model_catalog");
    if (comptime @hasField(App, "model_cache")) {
        const cache_state = app.model_cache.snapshotForTrace();
        try r.beginObject("cache");
        try r.writeFields(.{
            .state = cache_state.state,
            .entries = cache_state.entries,
            .last_attempt_age_ms = optI64(if (cache_state.last_attempt_age_ms) |age_ms| @max(age_ms, 0) else null),
        });
        if (cache_state.failure_category) |category| {
            try r.writeFields(.{
                .failure = category,
                .retryable = cache_state.failure_retryable,
                .http_status = optU64(if (cache_state.failure_http_status) |status| @as(u64, @backingInt(status)) else null),
                .anonymous_fallback = cache_state.anonymous_fallback,
            });
        }
        try r.endObject();
    }
    if (comptime @hasDecl(App, "resolvedModelCapabilities")) {
        const model = provider_runtime.model(app);
        const capabilities = app.resolvedModelCapabilities(model);
        try r.writeObject("selected_model", .{
            .model = model,
            .image_input = @tagName(capabilities.image_input_support),
            .vision = capabilities.supports_vision,
            .file_input = capabilities.supports_file_input,
            .tool_use = capabilities.supports_tool_use,
            .context_window = optU64(if (capabilities.context_window) |w| @as(u64, w) else null),
        });
    }
    try r.writeFields(.{
        .events = count,
        .kept_failures = kept_count,
        // Read after the cache state, so it is never less than `kept_failures`.
        .session_failures = diagnostics.modelCatalogFailureCount(),
    });
    try r.end();

    for (events[0..count]) |*event| {
        try r.begin("model_catalog_event");
        try writeModelCatalogEventFields(r, event);
        try r.end();
    }
    for (kept[0..kept_count]) |*event| {
        try r.begin("failed_model_catalog_event");
        try writeModelCatalogEventFields(r, event);
        try r.end();
    }
}

/// The always-on sign-in events and the failed ones kept apart from them, so
/// a shared trace shows why a prompt waited for a sign-in without FX_TRACE.
fn writeSignIn(r: *Records) !void {
    var events: [diagnostics.sign_in_ring_capacity]diagnostics.SignInEvent = undefined;
    const count = diagnostics.snapshotSignInEvents(&events);
    const kept = try r.arena.alloc(diagnostics.SignInEvent, diagnostics.failed_sign_in_event_capacity);
    const kept_count = diagnostics.snapshotFailedSignInEvents(kept);

    try r.writeRecord("sign_in", .{
        .events = count,
        // Read after the snapshots, so neither is ever less than what they hold.
        .session_events = diagnostics.signInEventCount(),
        .kept_failures = kept_count,
        .session_failures = diagnostics.signInFailureCount(),
    });

    for (events[0..count]) |*event| {
        try r.begin("sign_in_event");
        try writeSignInEventFields(r, event);
        try r.end();
    }
    for (kept[0..kept_count]) |*event| {
        try r.begin("failed_sign_in_event");
        try writeSignInEventFields(r, event);
        try r.end();
    }
}

noinline fn writeTraceEventFields(
    r: *Records,
    timestamp_ms: i64,
    sequence: u64,
    name: []const u8,
    failed: bool,
    detail: []const u8,
    truncated: bool,
) !void {
    try r.writeFields(.{
        .at = timeMs(timestamp_ms),
        .sequence = sequence,
        .event = name,
        .failed = failed,
        .detail = optText(detail),
        .truncated = truncated,
    });
}

fn writeSignInEventFields(r: *Records, event: *const diagnostics.SignInEvent) !void {
    try writeTraceEventFields(r, event.timestamp_ms, event.sequence, event.name(), event.failed, event.detail(), event.truncated);
}

fn writeModelCatalogEventFields(r: *Records, event: *const diagnostics.ModelCatalogEvent) !void {
    try writeTraceEventFields(r, event.timestamp_ms, event.sequence, event.name(), event.failed, event.detail(), event.truncated);
}

fn traceToolDisplayName(tool_name: []const u8) []const u8 {
    return if (tool_presentation.isProviderSearchAlias(tool_name))
        "web_search"
    else
        tool_name;
}

fn isTraceToolTokenByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn providerSearchAliasPrefixLen(token: []const u8) ?usize {
    var end: usize = 1;
    while (end <= token.len) : (end += 1) {
        if (!tool_presentation.isProviderSearchAlias(token[0..end])) continue;
        if (end == token.len or token[end] == '_') return end;
    }
    return null;
}

fn writeTraceTextNeutralized(writer: *std.Io.Writer, text: []const u8) !void {
    var token_start: usize = 0;
    var scan_index: usize = 0;
    var written_through: usize = 0;
    while (scan_index < text.len) {
        if (!isTraceToolTokenByte(text[scan_index])) {
            scan_index += 1;
            continue;
        }
        token_start = scan_index;
        while (scan_index < text.len and isTraceToolTokenByte(text[scan_index])) : (scan_index += 1) {}
        const alias_len = providerSearchAliasPrefixLen(text[token_start..scan_index]) orelse continue;
        try writer.writeAll(text[written_through..token_start]);
        try writer.writeAll("web_search");
        written_through = token_start + alias_len;
    }
    try writer.writeAll(text[written_through..]);
}

/// `text` with internal search tool names written as `web_search`.
fn neutralized(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeTraceTextNeutralized(&out.writer, text);
    return out.written();
}

const CallSummary = struct {
    started_at_ms: i64,
    name: []const u8,
    outcome: diagnostics.ToolCallOutcome,
    duration_ms: u32,
    subagent_id: u64,
    turn_id: u64,
    step_id: u64,
    call_id: *const diagnostics.KeptCallId,
    result: []const u8,
};

fn writeToolCallFields(r: *Records, call: *const diagnostics.ToolCallMetric) !void {
    try writeCallFields(r, .{
        .started_at_ms = call.started_at_ms,
        .name = call.name(),
        .outcome = call.outcome,
        .duration_ms = call.duration_ms,
        .subagent_id = call.subagent_id,
        .turn_id = call.turn_id,
        .step_id = call.step_id,
        .call_id = &call.call_id,
        .result = call.result(),
    });
}

fn writeFailedToolCallFields(r: *Records, call: *const diagnostics.FailedToolCall) !void {
    try writeCallFields(r, .{
        .started_at_ms = call.started_at_ms,
        .name = call.name(),
        .outcome = call.outcome,
        .duration_ms = call.duration_ms,
        .subagent_id = call.subagent_id,
        .turn_id = call.turn_id,
        .step_id = call.step_id,
        .call_id = &call.call_id,
        .result = call.result.head(),
    });
}

/// The fields of a window or a kept call. `call.result` is the start of its
/// result, where an MCP refusal names its cause.
noinline fn writeCallFields(r: *Records, call: CallSummary) !void {
    // Why an MCP server refused the call's parameters, so the call doesn't
    // read as a limit or a crash. `invalidParamsCause` masks it.
    const cause: ?[]const u8 = if (call.outcome != .succeeded)
        try mcp_tool_result.invalidParamsCause(r.arena, call.result)
    else
        null;
    try r.writeFields(.{
        .at = timeMs(call.started_at_ms),
        .name = traceToolDisplayName(call.name),
        .outcome = @tagName(call.outcome),
        .duration_ms = call.duration_ms,
        .source = sourceId(call.subagent_id),
        .turn_id = nzU64(call.turn_id),
        .step_id = nzU64(call.step_id),
        .cause = cause,
        .call_id = optText(call.call_id.prefix()),
    });
    try writeCutCallIdFields(r, call.call_id);
}

/// The provider's ID is the `call_id` of the call's session-log records. A cut
/// one says how long it was and keeps a key of the whole ID.
fn writeCutCallIdFields(r: *Records, call_id: *const diagnostics.KeptCallId) !void {
    if (!call_id.isCut()) return;
    const key = std.fmt.bytesToHex(call_id.key, .lower);
    try r.writeFields(.{
        .call_id_bytes = call_id.total_bytes,
        .call_id_sha256 = @as([]const u8, &key),
    });
}

fn writeOutcomeCounts(r: *Records, counts: []const u64) !void {
    try r.beginObject("outcomes");
    for (std.enums.values(diagnostics.ToolCallOutcome)) |outcome| {
        try r.number(@tagName(outcome), counts[@backingInt(outcome)]);
    }
    try r.endObject();
}

const ProviderToolCallSummary = struct {
    call_id: []const u8,
    status: ?types.PersistedToolStatus,
};

fn findPersistedToolResult(
    execution: types.ExecutionMemory,
    call_id: []const u8,
) ?types.PersistedToolResult {
    for (execution.tool_steps) |step| {
        for (step.tool_results) |result| {
            if (std.mem.eql(u8, result.tool_call_id, call_id)) return result;
        }
    }
    return null;
}

fn projectProviderToolCalls(
    history: []const types.HistoryTurn,
    output: []ProviderToolCallSummary,
) usize {
    if (output.len == 0) return 0;

    var count: usize = 0;
    for (history) |turn| {
        const execution: types.ExecutionMemory = switch (turn) {
            .assistant => |entry| entry.execution,
            .interrupted => |entry| entry.execution,
            .compacted_summary => continue,
        };
        for (execution.tool_steps) |step| {
            for (step.tool_calls) |call| {
                if (call.provenance != .provider_executed or
                    !tool_presentation.isProviderSearchAlias(call.name)) continue;
                const summary: ProviderToolCallSummary = .{
                    .call_id = call.id,
                    .status = if (findPersistedToolResult(execution, call.id)) |result|
                        result.status
                    else
                        null,
                };
                if (count < output.len) {
                    output[count] = summary;
                    count += 1;
                } else {
                    @memmove(
                        output[0 .. output.len - 1],
                        output[1..],
                    );
                    output[output.len - 1] = summary;
                }
            }
        }
    }
    return count;
}

fn providerToolStatusLabel(status: ?types.PersistedToolStatus) []const u8 {
    return if (status) |value| switch (value) {
        .success => "ok",
        .failure => "err",
    } else "pending";
}

noinline fn writeToolCalls(
    r: *Records,
    history: []const types.HistoryTurn,
    shell_view: ?*const shell_snapshot.TraceView,
    chat: u64,
    restored_history: bool,
) !void {
    const window = try r.arena.alloc(diagnostics.ToolCallMetric, diagnostics.tool_call_ring_capacity);
    const calls = ofChat(diagnostics.ToolCallMetric, window[0..diagnostics.snapshotToolCalls(window)], chat);
    const count = calls.len;
    var provider_calls: [diagnostics.tool_call_ring_capacity]ProviderToolCallSummary = undefined;
    const provider_count = projectProviderToolCalls(history, &provider_calls);
    const failed_buf = try r.arena.alloc(diagnostics.FailedToolCall, diagnostics.failed_tool_call_capacity);
    const failed = ofChat(diagnostics.FailedToolCall, failed_buf[0..diagnostics.snapshotFailedToolCalls(failed_buf)], chat);

    var outcome_counts: [std.enums.values(diagnostics.ToolCallOutcome).len]u64 = @splat(0);
    var total_ms: u64 = 0;
    for (calls) |*call| {
        outcome_counts[@backingInt(call.outcome)] += 1;
        total_ms += call.duration_ms;
    }
    // Null when the chat keeps no totals: then the window's coverage is unknown.
    const lifetime: ?diagnostics.ToolCallLifetimeStats = if (chat == 0) diagnostics.toolCallLifetimeStats() else diagnostics.chatToolCallLifetimeStats(chat);

    try r.begin("tool_calls");
    try r.number("retained", count);
    try writeOutcomeCounts(r, &outcome_counts);
    try r.number("total_ms", total_ms);
    if (lifetime) |totals| {
        try r.beginObject("session");
        try r.number("calls", totals.total_calls);
        try writeOutcomeCounts(r, &totals.outcome_counts);
        try r.number("total_ms", totals.total_duration_ms);
        try r.endObject();
    } else {
        try writeChatTotalsUnavailable(r, "session");
    }
    try r.writeFields(.{
        // A resumed session's earlier calls ran in another process.
        .complete = !restored_history and if (lifetime) |totals| totals.total_calls <= count else false,
        .restored_history = restored_history,
        .web_search_retained = provider_count,
        .failed_retained = failed.len,
        .failed_complete = if (lifetime) |totals| totals.failureCount() <= failed.len else false,
    });
    try r.end();

    for (calls) |*call| {
        try r.begin("tool_call");
        try writeToolCallFields(r, call);
        if (call.outcome != .succeeded and failureIsKept(failed, call)) try r.boolean("failure_kept", true);
        try writeToolPayload(r, "args", call.args(), call.args_len, call.args_total_bytes);
        if (call.outcome == .succeeded) {
            try writeToolResultPreview(r, call.result(), call.result_total_bytes);
        } else {
            try writeToolPayload(r, "result", call.result(), call.result_len, call.result_total_bytes);
        }
        try r.end();
    }
    for (provider_calls[0..provider_count]) |call| {
        try r.begin("web_search_call");
        try r.text("status", providerToolStatusLabel(call.status));
        try r.end();
    }
    for (failed) |*call| try writeFailedToolCall(r, call, shell_view);
}

fn failureIsKept(failed: []const diagnostics.FailedToolCall, call: *const diagnostics.ToolCallMetric) bool {
    if (call.callId().len == 0) return false;
    for (failed) |*kept| {
        if (kept.started_at_ms == call.started_at_ms and kept.call_id.same(&call.call_id)) return true;
    }
    return false;
}

/// A kept failure, whole up to its head and tail cuts. Unlike the window,
/// later successful calls never push these out.
fn writeFailedToolCall(
    r: *Records,
    call: *const diagnostics.FailedToolCall,
    shell_view: ?*const shell_snapshot.TraceView,
) !void {
    try r.begin("failed_tool_call");
    try writeFailedToolCallFields(r, call);
    try r.optionalText("dir", call.dir());
    // Only a command that read the startup files ran their aliases.
    if (shell_view) |view| {
        if (call.reads_startup_files) try writeRedefinedWordsInCall(r, view, call);
    }
    try writeKeptText(r, "args", &call.args);
    try writeKeptText(r, "result", &call.result);
    try r.end();
}

/// Lists the common commands a failed shell call used that the user's
/// startup files redefine, such as `ls` running eza.
fn writeRedefinedWordsInCall(
    r: *Records,
    view: *const shell_snapshot.TraceView,
    call: *const diagnostics.FailedToolCall,
) !void {
    var wrote = false;
    for (view.redefined()) |*entry| {
        if (!traceTextHasWord(call.args.head(), entry.name) and !traceTextHasWord(call.args.tail(), entry.name)) continue;
        if (!wrote) try r.beginArray("redefined");
        wrote = true;
        try writeRedefinedCommand(r, entry);
    }
    if (wrote) try r.endArray();
}

noinline fn writeRedefinedCommand(r: *Records, entry: *const shell_snapshot.RedefinedCommand) !void {
    try r.writeItem(.{
        .name = entry.name,
        .kind = @tagName(entry.kind),
        .alias_of = maybeMasked(entry.aliasTarget()),
    });
}

/// Whether `word` is a whole word of a tool call's JSON arguments. A JSON
/// escape such as `\n` separates words, as the newline it stands for does.
fn traceTextHasWord(text: []const u8, word: []const u8) bool {
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\\') {
            index += 2;
            continue;
        }
        if (isTraceWordSeparator(text[index])) {
            index += 1;
            continue;
        }
        const start = index;
        while (index < text.len and text[index] != '\\' and !isTraceWordSeparator(text[index])) index += 1;
        if (std.mem.eql(u8, text[start..index], word)) return true;
    }
    return false;
}

fn isTraceWordSeparator(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\r', '\n', ';', '|', '&', '(', ')', '<', '>', '\'', '"', '`', '$', '{', '}', '!', ':', ',', '=', '[', ']' => true,
        else => false,
    };
}

/// Writes `<name>` (masked) and `<name>_bytes`, and for a value longer than
/// the kept bytes, `<name>_omitted_bytes` and `<name>_tail` (masked).
noinline fn writeKeptText(r: *Records, name: []const u8, kept: *const diagnostics.KeptText) !void {
    if (kept.total_bytes == 0) return;
    var key_buf: [64]u8 = undefined;
    try r.maskedTool(name, kept.head());
    try r.uint(joinKey(&key_buf, name, "_bytes"), kept.total_bytes);
    if (kept.omittedBytes() == 0) return;
    try r.uint(joinKey(&key_buf, name, "_omitted_bytes"), kept.omittedBytes());
    try r.optionalMaskedTool(joinKey(&key_buf, name, "_tail"), kept.tail());
}

/// Writes `<name>` (masked), `<name>_bytes`, and `<name>_omitted_bytes` when
/// the ring kept only the first `body_len` of `total_bytes`.
noinline fn writeToolPayload(r: *Records, name: []const u8, body: []const u8, body_len: u16, total_bytes: u32) !void {
    if (total_bytes == 0) return;
    // The ring cuts at a byte count; a character it cut in two is left out.
    const kept = if (total_bytes > body_len) withoutCutCharacter(body) else body;
    const masked = try maskToolText(r.arena, std.mem.trim(u8, kept, " \t\r\n"));
    const trimmed = std.mem.trim(u8, masked, " \t\r\n");
    if (trimmed.len == 0) return;
    var key_buf: [64]u8 = undefined;
    try r.text(name, trimmed);
    try r.uint(joinKey(&key_buf, name, "_bytes"), total_bytes);
    if (total_bytes > kept.len) try r.uint(joinKey(&key_buf, name, "_omitted_bytes"), total_bytes - kept.len);
}

/// `text` without a UTF-8 sequence that a cut at its end left incomplete.
fn withoutCutCharacter(text: []const u8) []const u8 {
    var start = text.len;
    var steps: usize = 0;
    while (start > 0 and steps < 4) : (steps += 1) {
        start -= 1;
        const byte = text[start];
        if (byte & 0b1100_0000 == 0b1000_0000) continue;
        const len = std.unicode.utf8ByteSequenceLength(byte) catch return text;
        return if (start + len > text.len) text[0..start] else text;
    }
    return text;
}

/// A tool payload with its secrets masked, also the part of one after a line
/// break, real or JSON-escaped (`trace tool payloads mask a secret that a line
/// break splits`).
fn maskToolText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return text_utils.maskToolSecrets(arena, text);
}

test "trace tool arguments mask netrc and password fields in double and single shell quotes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = [_][]const u8{
        "{\"command\":\"echo \\\"machine h.example login alice password N3trcPassw0rd\\\" >> ~/.netrc\"}",
        "{\"command\":\"echo 'machine h.example login alice password N3trcPassw0rd' >> ~/.netrc\"}",
        "{\"command\":\"printf \\\"password: N3trcPassw0rd\\\" | app\"}",
        "{\"command\":\"printf 'password: N3trcPassw0rd' | app\"}",
        \\{"command":"curl -H \"Cookie: sid=\\\"N3trcPassw0rd\\\"\" https://example.com"}
        ,
    };
    for (args) |arg| {
        const masked = try maskToolText(arena, arg);
        try std.testing.expect(std.mem.find(u8, masked, "N3trcPassw0rd") == null);
    }
}

test "trace tool arguments mask a URL password that a shell-escaped apostrophe splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const masked = try maskToolText(arena, "{\"command\":\"env MY_TOKEN='https://user:N3trc'\\\\''Passw0rd@example.com/api' ./deploy\"}");
    try std.testing.expect(std.mem.find(u8, masked, "N3trc") == null);
    try std.testing.expect(std.mem.find(u8, masked, "Passw0rd") == null);
    // A shell joins the escaped apostrophe and the reopened part to the
    // value, so the whole URL is masked, and the command after it stays.
    try std.testing.expect(std.mem.endsWith(u8, masked, " ./deploy\"}"));
}

test "trace tool results mask a quoted key that follows a value an escaped quote opens" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const masked = try maskToolText(arena, "TOKEN=\\\"abc API_KEY=\"N3trcPassw0rd\" done");
    try std.testing.expect(std.mem.find(u8, masked, "N3trcPassw0rd") == null);
}

test "trace tool results mask a Set-Cookie header that a password value runs into" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const masked = try maskToolText(arena, "password: \"abc Set-Cookie: \"sid=N3trcPassw0rd\"");
    try std.testing.expect(std.mem.find(u8, masked, "N3trcPassw0rd") == null);
}

test "trace tool text masks the part a shell joins to a quoted cookie value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "SECRET_HEADER='Cookie: sid=abc'\\''N3trcPassw0rd' done",
        "{\"command\":\"env SECRET_HEADER='Cookie: sid=abc'\\\\''N3trcPassw0rd' && echo done\"}",
        "MY_TOKEN='abc'\"x\\token=\"opaque|N3trcPassw0rd\" done",
        "MY_TOKEN='a\\token=\"b'\"N3trcPassw0rd\" done",
    }) |text| {
        const masked = try maskToolText(arena, text);
        try std.testing.expect(std.mem.find(u8, masked, "N3trcPassw0rd") == null);
    }
}

test "trace tool arguments mask an escaped password that the argument cut leaves without its closing quote" {
    const max_args_len = @import("../workspace/tool_call_metrics.zig").max_args_len;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const secret = "N3trcPassw0rdOpaque";
    const head = "{\"command\":\"";
    const flag = "psql --password \\\"";
    const filler = try arena.alloc(u8, max_args_len - head.len - flag.len - secret.len);
    @memset(filler, ' ');
    const args = try std.mem.concat(arena, u8, &.{ head, filler, flag, secret, "\\\" -h db\"}" });
    var call: diagnostics.ToolCallMetric = .{};
    call.setArgs(args);
    try std.testing.expect(std.mem.endsWith(u8, call.args(), secret));
    const masked = try maskToolText(arena, call.args());
    try std.testing.expect(std.mem.find(u8, masked, secret) == null);
}

fn writeToolResultPreview(r: *Records, body: []const u8, total_bytes: u32) !void {
    if (total_bytes == 0) return;
    const masked = try maskToolText(r.arena, std.mem.trim(u8, body, " \t\r\n"));
    const trimmed = std.mem.trim(u8, masked, " \t\r\n");
    if (trimmed.len == 0) return;
    try r.text("result_preview", text_utils.utf8PrefixByBytes(firstUsefulPreviewLine(trimmed), result_preview_max_bytes));
    try r.number("result_bytes", total_bytes);
}

fn firstUsefulPreviewLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (std.mem.eql(u8, trimmed, ":")) continue;
        return trimmed;
    }
    return text;
}

/// A copy of `agent`'s session approvals for the report, since a subagent's
/// worker can add one while the report is built. It copies them only while
/// the authority lock is free, so a trace never waits on it (`RULES.md`
/// R2.1, R2.3). Null means they are unavailable.
fn grantsForReport(app: anytype, agent: anytype, arena: std.mem.Allocator) !?[]types.PermissionGrant {
    return app_permission_runtime.Runtime(@TypeOf(app.*)).tryCopyGrants(app, agent, arena);
}

/// Writes the `permissions` record and a `permission_grant` per grant. Null
/// grants, from a report whose authority lock was busy, are written as
/// unavailable.
fn writePermissions(r: *Records, grants: ?[]const types.PermissionGrant) !void {
    const listed = grants orelse {
        return r.writeRecord("permissions", .{
            .status = textVal("unavailable"),
            .reason = textVal("lock_busy"),
        });
    };
    try r.writeRecord("permissions", .{ .grants = listed.len });
    for (listed) |grant| {
        try r.writeRecord("permission_grant", .{
            .tool = traceToolDisplayName(grant.tool_name),
            .target = maskedVal(grant.target_path),
        });
    }
}

fn writeAutoReviews(r: *Records, chat: u64) !void {
    const recent = try r.arena.alloc(diagnostics.AutoReview, diagnostics.auto_review_recent_capacity);
    const held = try r.arena.alloc(diagnostics.AutoReview, diagnostics.auto_review_held_capacity);
    const counts = if (chat == 0) diagnostics.autoReviewCounts() else diagnostics.chatAutoReviewCounts(chat) orelse {
        try r.writeRecord("auto_reviews", .{
            .status = textVal("unavailable"),
            .reason = textVal("too_many_chats"),
        });
        return;
    };
    try writeAutoReviewRecords(
        r,
        counts,
        ofChat(diagnostics.AutoReview, recent[0..diagnostics.snapshotAutoReviews(recent)], chat),
        ofChat(diagnostics.AutoReview, held[0..diagnostics.snapshotHeldAutoReviews(held)], chat),
    );
}

fn writeAutoReviewRecords(
    r: *Records,
    counts: diagnostics.AutoReviewCounts,
    recent: []const diagnostics.AutoReview,
    held: []const diagnostics.AutoReview,
) !void {
    const total = counts.reviews + counts.reused;
    try r.begin("auto_reviews");
    try r.writeFields(.{
        .reviews = counts.reviews,
        .reused = counts.reused,
    });
    try r.writeObject("outcomes", .{
        .clear = counts.clear,
        .caution = counts.caution,
        .unavailable = counts.unavailable,
        .held = counts.held,
        .@"error" = counts.@"error",
    });
    // Every review that did not clear, reused holds included, reaches the
    // held ring.
    try r.writeFields(.{
        .held_retained = held.len,
        .held_complete = total - counts.clear <= held.len,
        .recent_retained = recent.len,
        .recent_complete = total <= recent.len,
    });
    try r.end();
    for (held) |*review| {
        try r.begin("held_auto_review");
        try writeAutoReviewFields(r, review);
        try r.end();
    }
    for (recent) |*review| {
        try r.begin("auto_review");
        try writeAutoReviewFields(r, review);
        try r.end();
    }
}

noinline fn writeAutoReviewFields(r: *Records, review: *const diagnostics.AutoReview) !void {
    try r.writeFields(.{
        .at = timeMs(review.at_ms),
        .outcome = @tagName(review.outcome),
        .risk = maybeText(if (review.risk != .none) @tagName(review.risk) else null),
        .reason = optText(review.reason()),
        .tool = traceToolDisplayName(review.toolName()),
        .origin = @tagName(review.origin),
        .reused = review.reused,
        .elapsed_ms = optU64(if (!review.reused) @as(u64, review.elapsed_ms) else null),
    });
    // Each send to the reviewer, so a held review shows each try, how long
    // it took, and what failed it.
    const attempts = review.attempts();
    if (attempts.len > 0) {
        try r.beginArray("attempts");
        for (attempts) |*attempt| {
            try r.writeItem(.{
                .result = @tagName(attempt.result),
                .started_at = timeMs(attempt.started_at_ms),
                .elapsed_ms = attempt.elapsed_ms,
                .@"error" = optText(attempt.errorName()),
                .http_status = nzU64(attempt.http_status),
                .gateway_reason = optMasked(attempt.gatewayReason()),
            });
        }
        try r.endArray();
    }
    try r.writeFields(.{
        .attempts_omitted = nzU64(review.attempts_omitted),
        .call_id = review.callId(),
    });
    try writeCutCallIdFields(r, &review.call_id);
    try r.writeFields(.{ .action_kind = optText(review.actionKind()) });
    try writeToolPayload(r, "action", review.action(), review.action_len, review.action_total_bytes);
    try writeToolPayload(r, "rationale", review.rationale(), review.rationale_len, review.rationale_total_bytes);
}

/// Bytes of one git line, setting key or value, skill name, or skill path
/// the trace keeps.
const setup_line_max_bytes: usize = 400;
const git_status_max_lines: usize = 60;
const git_stat_max_lines: usize = 30;
/// How long a `/trace` job waits for git in all, so exit, which awaits the
/// job, waits for it at most this long.
const git_budget_ms: u32 = 3_000;
const settings_shown_max: usize = 200;
const skills_shown_max: usize = 400;

/// `text` with secrets masked, cut to `setup_line_max_bytes` on a UTF-8
/// boundary, and ending in its full size when it was cut.
fn setupLine(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const masked = try text_utils.maskSecretsCutShort(arena, text);
    const kept = text_utils.utf8PrefixByBytes(masked, setup_line_max_bytes);
    if (kept.len == masked.len) return masked;
    return arena.print("{s} ... ({d} bytes)", .{ kept, masked.len });
}

fn writeGit(r: *Records, workspace_root: []const u8, how: Fill) !void {
    switch (how) {
        // A crash report runs no git: git may use its whole budget while the
        // terminal is still raw, and the report is written before the terminal
        // is released.
        .crash_report => return r.writeRecord("git", .{
            .status = textVal("skipped"),
            .reason = textVal("crash_report"),
        }),
        .run_children => {},
    }
    // The arena owns the parts.
    const parts = git_context.queryParts(r.arena, workspace_root, git_budget_ms, how.run_children) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return r.writeRecord("git", .{ .@"error" = @errorName(err) }),
    };
    try writeGitParts(r, parts);
}

fn writeGitParts(r: *Records, parts: git_context.Parts) !void {
    try r.begin("git");
    if (parts.refused) |refusal| {
        try r.text("refused", @tagName(refusal));
        return r.end();
    }
    if (parts.timed_out) {
        try r.text("error", "timeout");
        try r.number("timeout_ms", git_budget_ms);
    } else if (parts.signal != null) {
        try r.text("error", "signal");
    }
    if (parts.signal) |signal| try r.number("signal", signal);
    if (parts.unfinished.count() > 0) {
        try r.beginObject("unfinished");
        for (std.enums.values(git_context.Part)) |part| {
            if (parts.unfinished.get(part)) |reason| try r.text(gitPartField(part), @tagName(reason));
        }
        try r.endObject();
    }
    const inside_known = !parts.unfinished.contains(.inside);
    if (inside_known) try r.boolean("repository", parts.in_git_repo);
    if (parts.in_git_repo or !inside_known) {
        if (parts.branch) |branch| try r.text("branch", try setupLine(r.arena, branch));
        try writeGitLines(r, "status", parts.status, git_status_max_lines);
        try writeGitLines(r, "commits", parts.log, git_status_max_lines);
        try writeGitLines(r, "staged", parts.staged, git_stat_max_lines);
        try writeGitLines(r, "unstaged", parts.unstaged, git_stat_max_lines);
    }
    try r.end();
}

/// The `git` record's field for what a git query reports.
fn gitPartField(part: git_context.Part) []const u8 {
    return switch (part) {
        .inside => "repository",
        .branch => "branch",
        .log => "commits",
        .status => "status",
        .staged => "staged",
        .unstaged => "unstaged",
    };
}

/// Writes `<name>`, the first `max_lines` lines git printed, and
/// `<name>_lines_omitted`; nothing when git printed nothing.
noinline fn writeGitLines(r: *Records, name: []const u8, text: ?[]const u8, max_lines: usize) !void {
    const body = text orelse return;
    try r.beginArray(name);
    var lines = std.mem.splitScalar(u8, body, '\n');
    var shown: usize = 0;
    var omitted: usize = 0;
    while (lines.next()) |line| {
        if (shown == max_lines) {
            omitted += 1;
            continue;
        }
        try r.itemText(try setupLine(r.arena, std.mem.trimEnd(u8, line, "\r")));
        shown += 1;
    }
    try r.endArray();
    if (omitted > 0) {
        var key_buf: [64]u8 = undefined;
        try r.uint(joinKey(&key_buf, name, "_lines_omitted"), omitted);
    }
}

/// The settings under `home`, the home the snapshot took on the terminal's thread, so the job's thread does not
/// look up `HOME`. The `FX_*` overrides it lists come from `io_mod.getenv`, which reads the environment fx started
/// with; fx sets that before any thread starts, and no thread changes it.
fn writeSettings(r: *Records, home: ?[]const u8, workspace_root: []const u8) !void {
    var paths = config_runtime.discoverPathsFromHome(r.arena, home, workspace_root) catch |err| {
        return r.writeRecord("settings", .{ .@"error" = @errorName(err) });
    };
    defer paths.deinit(r.arena);
    try writeSettingsFrom(r, paths, workspace_root);
}

fn writeSettingsFrom(r: *Records, paths: config_runtime.Paths, workspace_root: []const u8) !void {
    var failed_file: ?[]const u8 = null;
    var loaded = cli_config.load(r.arena, paths, workspace_root, .all, &failed_file) catch |err| {
        return r.writeRecord("settings", .{
            .unreadable = failed_file orelse "settings",
            .reason = cli_config.loadFailureReason(err),
        });
    };
    defer loaded.deinit(r.arena);
    try writeSettingRecords(r, loaded.entries.items, loaded.unknown, workspace_root);
}

/// The settings in `fx config list --show-origin` order, each value as that
/// command prints it.
fn writeSettingRecords(
    r: *Records,
    entries: []const settings_entries.Entry,
    unknown: []const output_contracts.ConfigUnknownSetting,
    workspace_root: []const u8,
) !void {
    const shown = entries[0..@min(entries.len, settings_shown_max)];
    try r.writeRecord("settings", .{
        .set = entries.len,
        .omitted = nzU64(entries.len - shown.len),
        .unknown_keys = unknown.len,
    });
    for (shown) |*entry| {
        const value: output_contracts.ConfigSnapshot = .{
            .entries = entry[0..1],
            .workspace_root = workspace_root,
            .value_only = true,
        };
        try r.writeRecord("setting", .{
            .key = try setupLine(r.arena, entry.key),
            .value = try setupLine(r.arena, std.mem.trimEnd(u8, try value.render(r.arena, .text), "\n")),
            .origin = @tagName(entry.origin),
            .variable = maybeText(if (entry.origin == .env) entry.variable.? else null),
            .file = maybeText(switch (entry.origin) {
                .project => ".fx.json",
                .global, .workspace => profile_paths.displayText("~/.fx/settings.json"),
                .env, .default => null,
            }),
            .workspace = maybeText(if (entry.origin == .workspace) workspace_root else null),
        });
    }
    for (unknown) |entry| {
        const key = if (entry.key.parent) |parent| try r.arena.print("{s}.{s}", .{ parent, entry.key.name }) else entry.key.name;
        try r.writeRecord("unknown_setting", .{
            .key = try setupLine(r.arena, key),
            .file = entry.file,
        });
    }
}

fn writeSkills(r: *Records, app: anytype) !void {
    if (comptime !@hasField(@TypeOf(app.*), "skills")) return;
    try writeSkillRecords(r, app.skills.items, app.skills.diagnostics);
}

fn writeSkillRecords(
    r: *Records,
    skills: []const skill_runtime.Skill,
    problems: []const skill_runtime.SkillDiagnostic,
) !void {
    const shown = skills[0..@min(skills.len, skills_shown_max)];
    try r.writeRecord("skills", .{
        .found = skills.len,
        .omitted = nzU64(skills.len - shown.len),
        .load_problems = problems.len,
    });
    for (shown) |skill| {
        try r.writeRecord("skill", .{
            .name = try setupLine(r.arena, skill.name),
            .source = skill_runtime.skillSourceLabel(skill.source),
        });
    }
    for (problems) |problem| {
        try r.writeRecord("skill_problem", .{
            .scope = @tagName(problem.scope),
            .path = try setupLine(r.arena, problem.path),
            .source = skill_runtime.skillSourceLabel(problem.source),
            .cause = @tagName(std.meta.activeTag(problem.cause)),
            .metadata = maybeText(switch (problem.cause) {
                .invalid_metadata => |cause| @tagName(cause),
                else => null,
            }),
        });
    }
}

/// `mcp` as `writeProblems` takes it.
fn writeRuntimeContext(r: *Records, mcp: anytype) !void {
    if (comptime @TypeOf(mcp) == @TypeOf(null)) return writeTerminalContext(r, 0, null);
    const report = mcp orelse return writeTerminalContext(r, 0, null);
    try writeTerminalContext(r, report.statuses.len, if (report.saved_logins_read) "read" else "not_read");
    for (report.statuses) |s| {
        if (report.saved_logins_read) {
            try r.writeRecord("mcp_server", .{
                .name = s.name,
                .state = @tagName(s.state),
                .transport = @tagName(s.transport),
                .tools = s.tools,
                .signed_in = s.signed_in,
                .needs_login = s.needs_login,
                .@"error" = maybeMasked(s.last_error),
            });
        } else {
            // Not known until the saved logins are read.
            try r.writeRecord("mcp_server", .{
                .name = s.name,
                .state = @tagName(s.state),
                .transport = @tagName(s.transport),
                .tools = s.tools,
                .@"error" = maybeMasked(s.last_error),
            });
        }
    }
}

/// The `runtime_context` record: the terminal, the MCP server count, and
/// `mcp_saved_logins`, left out with no MCP host.
fn writeTerminalContext(r: *Records, mcp_servers: usize, saved_logins: ?[]const u8) !void {
    try r.writeRecord("runtime_context", .{
        .term = io_mod.getenv("TERM"),
        .term_program = io_mod.getenv("TERM_PROGRAM"),
        .lang = io_mod.getenv("LANG"),
        .tmux = io_mod.getenv("TMUX") != null,
        .cmux = io_mod.getenv("CMUX_WORKSPACE_ID") != null,
        .mcp_servers = u64Val(mcp_servers),
        .mcp_saved_logins = saved_logins,
    });
}

/// The `mcp_sign_ins` record and its events: how this process's MCP sign-ins
/// ended, from a ring that is kept whether or not `FX_TRACE` is on.
fn writeMcpSignIns(r: *Records, app: anytype) !void {
    if (comptime !@hasDecl(@TypeOf(app.*), "mcpHostSignInEvents")) return;
    const snap = try app.mcpHostSignInEvents(r.arena);
    try r.writeRecord("mcp_sign_ins", .{
        .retained = snap.events.len,
        .dropped = snap.dropped,
        .capacity = snap.capacity,
    });
    for (snap.events) |*event| {
        try r.writeRecord("mcp_sign_in_event", .{
            .at = timeMs(event.at_ms),
            .sequence = event.sequence,
            .server = event.server(),
            .kind = @tagName(event.kind),
            .reason = event.reason.name(),
        });
    }
}

/// How a `user` profile shell command starts, by the snapshot's state.
const ShellStart = enum { snapshot_replay, recapture, full_startup, capturing, not_started };

/// The `shell` record: how fx starts the agent's shell commands and what the
/// user's startup files change in them, so a report can tell a shell setup
/// from a bug.
fn writeShell(r: *Records, view: *const shell_snapshot.TraceView, configured: ?[]const u8) !void {
    try r.begin("shell");
    if (configured) |path| try r.text("login_shell", path);
    const is_ready = std.mem.eql(u8, view.state, "ready");
    const is_failed = std.mem.eql(u8, view.state, "failed");
    if (shellCommandLines(r.arena, configured)) |commands| {
        try r.text("runs", commands.path);
        const start: ShellStart = if (is_ready and !view.dirty)
            .snapshot_replay
        else if (is_ready)
            .recapture
        else if (is_failed)
            .full_startup
        else if (std.mem.eql(u8, view.state, "capturing"))
            .capturing
        else
            .not_started;
        try r.text("start", @tagName(start));
        try r.text("start_command", if (start == .snapshot_replay) commands.replay else commands.full);
    } else |err| {
        try r.text("start", "unavailable");
        try r.text("start_error", @errorName(err));
    }
    if (is_failed) {
        try r.writeObject("snapshot", .{
            .state = view.state,
            .failure = view.failure,
        });
    } else {
        try r.writeObject("snapshot", .{
            .state = view.state,
            .dirty = view.dirty,
            .names = view.names_total,
        });
    }
    // Without a snapshot, which commands the startup files redefine is unknown.
    if (is_ready) {
        try r.beginArray("redefined");
        for (view.redefined()) |*entry| try writeRedefinedCommand(r, entry);
        try r.endArray();
    }
    try r.end();
}

const ShellCommandLines = struct {
    path: []const u8,
    /// A `user` profile command without a snapshot, up to its `-c`.
    full: []const u8,
    /// A `user` profile command restored from the snapshot, up to its `-c`.
    replay: []const u8,
};

fn shellCommandLines(arena: std.mem.Allocator, configured: ?[]const u8) !ShellCommandLines {
    const environment = try shell_resolver.environment(arena, configured, null);
    const path = switch (environment) {
        .user => |value| value,
        else => return error.UnsupportedShell,
    };
    return .{
        .path = path,
        .full = try invocationBeforeCommand(arena, try shell_resolver.capturedInvocation(arena, environment, "")),
        .replay = try invocationBeforeCommand(arena, try shell_resolver.snapshotInvocation(arena, path, "")),
    };
}

fn invocationBeforeCommand(arena: std.mem.Allocator, invocation: shell_resolver.Invocation) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (invocation.argv()) |arg| {
        if (std.mem.eql(u8, arg, "-c")) break;
        if (out.written().len > 0) try out.writer.writeByte(' ');
        try out.writer.writeAll(arg);
    }
    return out.toOwnedSlice();
}

noinline fn writeRendererState(
    r: *Records,
    app: anytype,
    secrets: *const text_utils.SecretValues,
    masking: *PieceMasking,
) !void {
    const shell = &app.shell;
    const commit = shell.transcriptCommitDiagnostic();
    try r.begin("renderer_state");
    try r.writeObject("layout", .{
        .cols = shell.layout.cols,
        .rows = shell.layout.rows,
        .content_bottom = shell.layout.content_bottom,
        .divider_top = shell.layout.divider_top_row,
        .input_row = shell.layout.input_row,
    });
    try r.writeObject("cursor", .{
        .row = shell.cursor_row,
        .col = shell.cursor_col,
        .viewport_top = shell.viewport_top_row,
        .owned_top = shell.owned_top_row,
        .last_visible_top = shell.last_visible_transcript_top_row,
        .last_start_line = shell.last_visible_transcript_start_line,
        .partial_skip = shell.last_visible_transcript_partial_skip_rows,
    });
    try r.writeObject("transcript", .{
        .bytes = shell.notebook.transcript.items.len,
        .entries = shell.notebook.entries.items.len,
        .last_rendered_cols = shell.notebook.last_rendered_cols,
        .dirty = shell.transcript_band_dirty,
        .has_painted = shell.has_painted_transcript,
        .commit_state = @tagName(commit.state),
        .committed_start_line = optU64(if (commit.stable_start_line) |line| @as(u64, line) else null),
        .pending_compact = shell.pending_scroll_compact,
    });
    try r.writeObject("projection", .{
        .view = commit.visual_offset,
        .history = commit.history_visual_offset,
        .total_rows = commit.total_visual_rows,
        .source_bytes = commit.source_bytes,
        .recovery = shell.normalBufferRecoveryPending(),
        .catchup = shell.historyCatchupPending(),
    });
    try r.writeObject("replaceable", .{
        .active = shell.notebook.replaceable_last_line,
        .row = shell.replaceable_row,
        .start = shell.notebook.replaceable_start,
    });
    if (shell.shadow_vt) |grid| {
        try r.beginObject("shadow_grid");
        try r.writeFields(.{
            .cols = grid.cols,
            .rows = grid.rows,
            .cursor_row = grid.cursor_row,
            .cursor_col = grid.cursor_col,
            .cursor_visible = grid.cursor_visible,
            .sync_active = grid.sync_active,
        });
        // The secrets on screen are whole in the transcript, so their values
        // mask the pieces that a wrap leaves in a row.
        if (secrets.overflow) {
            masking.log(.visible_rows_overflow, "visible rows redacted: more than {d} secret values, so every row is [redacted]", .{text_utils.SecretValues.max_values});
        } else if (secrets.inexact) {
            masking.log(.visible_rows_inexact, "visible rows redacted: a secret value's edges are not known, so every row is [redacted]", .{});
        }
        try r.beginArray("visible_rows");
        var row: u16 = 1;
        var budget_spent = false;
        while (row <= grid.rows) : (row += 1) {
            // rowTextTrimmed appends with the grid's own allocator.
            var row_text: std.ArrayList(u8) = .empty;
            defer row_text.deinit(grid.alloc);
            try grid.rowTextTrimmed(row, &row_text);
            const trimmed = std.mem.trimEnd(u8, row_text.items, " \t\r");
            if (trimmed.len == 0) continue;
            try r.beginItem();
            try r.number("row", row);
            if (secrets.overflow or secrets.inexact or budget_spent) {
                try r.text("text", "[redacted]");
            } else if (try maskVisibleRow(r.arena, trimmed, secrets.values.items, masking, row)) |masked| {
                try r.text("text", masked);
            } else {
                budget_spent = true;
                try r.text("text", "[redacted]");
            }
            try r.endItem();
        }
        try r.endArray();
        try r.endObject();
    }
    try r.end();
}

/// Masks the secrets of one visible row and the pieces of `values` in it, with
/// the trace's shared budget. Null when the budget is spent, so the row, and
/// every row after it, reads `[redacted]`.
fn maskVisibleRow(
    arena: std.mem.Allocator,
    text: []const u8,
    values: []const []const u8,
    masking: *PieceMasking,
    row: u16,
) !?[]const u8 {
    // The row's secrets and its pieces of `values` are both found in the row
    // itself (`maskSecretsAndPieces`).
    const masked = text_utils.maskSecretsAndPieces(arena, text, values, &masking.budget, null) catch |err| {
        if (err != error.SecretPieceBudgetSpent) return err;
        masking.log(.budget_spent, "secret piece compare budget spent at visible row {d}: it and the rows after it read [redacted]", .{row});
        return null;
    };
    return masked;
}

noinline fn writeRendererEvents(r: *Records) !void {
    const events = try r.arena.alloc(diagnostics.RenderEvent, diagnostics.render_ring_capacity);
    const count = diagnostics.snapshotRenderEvents(events);
    try r.writeRecord("renderer_events", .{
        .retained = count,
        .capacity = u64Val(diagnostics.render_ring_capacity),
        .overwritten_before = if (count > 0) events[0].sequence -| 1 else @as(u64, 0),
    });
    for (events[0..count]) |*event| {
        try r.writeRecord("renderer_event", .{
            .at = timeMs(event.timestamp_ms),
            .sequence = event.sequence,
            .kind = @tagName(event.kind),
            .detail = maskedVal(event.detail()),
            .truncated = event.truncated,
        });
    }
}

/// The `transcript_entry` records of a transcript, built before the
/// `transcript` record that counts them is written. See `prepareTranscript`.
const PreparedTranscript = struct { entries: usize, later: *Buffer };

/// What one /trace drops while it masks secret pieces, and the compare budget
/// that all of its pieces share. A drop is logged once per /trace and reason, at
/// the first entry or row that hits it, so the log says what was lost without a
/// line for every row.
const PieceMasking = struct {
    /// The bytes that `maskSecretPieces` may still compare across this trace.
    budget: usize = text_utils.max_piece_compare_bytes,
    logged: std.EnumSet(Drop) = .empty,

    const Drop = enum { no_line, own_values_overflow, own_values_inexact, budget_spent, visible_rows_overflow, visible_rows_inexact };

    /// Writes `detail` to the trace log the first time `reason` happens.
    fn log(self: *PieceMasking, reason: Drop, comptime detail: []const u8, args: anytype) void {
        if (self.logged.contains(reason)) return;
        self.logged.insert(reason);
        debug_trace.logf("trace", detail, args);
    }
};

/// The command output lines of each entry id, in the order fx shows them. See
/// `commandLines`.
const CommandLines = std.array_hash_map.Auto(u32, std.ArrayList([]const u8));

/// The command output lines of the shown and folded blocks, by entry id. A
/// command output entry holds only the rows fx wrapped its line into, so a
/// secret that a wrap split is whole only in its line, and masking reads the
/// lines from here. An entry can show more than one line.
fn commandLines(arena: std.mem.Allocator, notebook: anytype) !CommandLines {
    var lines: CommandLines = .empty;
    for (notebook.command_output_blocks.items) |block| try addCommandLines(arena, &lines, block.lines.items);
    for (notebook.folded_command_blocks.items) |block| try addCommandLines(arena, &lines, block.lines.items);
    return lines;
}

/// Adds the lines that have an entry id to `lines`.
fn addCommandLines(arena: std.mem.Allocator, lines: *CommandLines, block_lines: anytype) !void {
    for (block_lines) |line| {
        const id = line.entry_id orelse continue;
        try putCommandLine(arena, lines, id, line.text);
    }
}

/// Appends `text` to the lines of entry `id`.
fn putCommandLine(arena: std.mem.Allocator, lines: *CommandLines, id: u32, text: []const u8) !void {
    const slot = try lines.getOrPut(arena, id);
    if (!slot.found_existing) slot.value_ptr.* = .empty;
    try slot.value_ptr.append(arena, text);
}

/// Builds the `transcript_entry` records of `entries` into a buffer. Building
/// them before `renderer_state` is written lets the walk that masks their text
/// also collect the secret values that the visible rows need.
noinline fn prepareTranscript(
    r: *Records,
    entries: anytype,
    command_lines: *const CommandLines,
    secrets: *text_utils.SecretValues,
    masking: *PieceMasking,
) !PreparedTranscript {
    const later = try Buffer.create(r.arena);
    for (entries) |entry| try writeTranscriptEntry(&later.records, entry, command_lines, secrets, masking);
    return .{ .entries = entries.len, .later = later };
}

/// Writes the `transcript` record, then the entries that `prepareTranscript`
/// built.
noinline fn writeTranscript(r: *Records, transcript: PreparedTranscript) !void {
    try r.writeRecord("transcript", .{
        .entries = transcript.entries,
        .emitted = transcript.later.records.count,
    });
    try r.appendBuffer(transcript.later);
}

/// Writes the `transcript_entry` record of `entry`, when its text has any
/// after filtering. The secret values that its text masks go in `secrets`.
fn writeTranscriptEntry(
    r: *Records,
    entry: anytype,
    command_lines: *const CommandLines,
    secrets: *text_utils.SecretValues,
    masking: *PieceMasking,
) !void {
    const arena = r.arena;
    const kind: []const u8 = switch (entry) {
        .raw_bytes => "raw",
        .user_turn => "user",
        .assistant_turn => "assistant",
        .assistant_table => "assistant_table",
        .assistant_code_block => "assistant_code_block",
        .assistant_thematic_rule => "assistant_thematic_rule",
        .question_answers => "question_answers",
        .semantic_notice => "semantic_notice",
    };
    const text = try entryText(arena, entry);
    if (text.len == 0) return;

    const body = switch (entry) {
        .assistant_thematic_rule => try thematicRuleText(arena, text),
        .raw_bytes => |e| if (e.class == .command_output)
            try commandOutputBody(arena, e.id, text, command_lines, secrets, masking)
        else
            try entryBody(arena, e.id, text, secrets, masking),
        else => try entryBody(arena, entry.id(), text, secrets, masking),
    };
    if (body.len == 0) return;

    try r.writeRecord("transcript_entry", .{
        .at = timeMs(entry.createdAtMs()),
        .kind = kind,
        .text = body,
    });
}

/// Each answered question and its answer as whole lines, not rows wrapped
/// to a width: masking reads one line at a time, so a secret split across rows
/// would leave its tail unmasked (`trace transcript masks whole secrets in
/// answered questions of any length`).
fn questionAnswersText(arena: std.mem.Allocator, answers: []const types.QuestionAnswer) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (answers, 1..) |answer, number| {
        try out.writer.print("{d}) {s}\n{s}\n", .{ number, answer.question, answer.answer });
    }
    return out.written();
}

/// The text one transcript entry holds, before it is masked.
fn entryText(arena: std.mem.Allocator, entry: anytype) ![]const u8 {
    return switch (entry) {
        .raw_bytes => |e| e.bytes,
        .user_turn => |e| e.turn.text,
        .assistant_turn => |e| e.segments.text.items,
        .assistant_table => |e| blk: {
            var table_text: std.ArrayList(u8) = .empty;
            try assistant_presentation.renderTablePayload(arena, e.table, &table_text);
            break :blk table_text.items;
        },
        .assistant_code_block => |e| blk: {
            var code_text: std.ArrayList(u8) = .empty;
            try assistant_presentation.renderCodeBlockPayload(arena, e.block, &code_text);
            break :blk code_text.items;
        },
        .assistant_thematic_rule => blk: {
            var rule_text: std.ArrayList(u8) = .empty;
            try assistant_presentation.writeHorizontalRule(arena, &rule_text);
            break :blk rule_text.items;
        },
        .question_answers => |e| try questionAnswersText(arena, e.answers),
        .semantic_notice => |e| try transcript_blocks.renderSemanticNotice(
            arena,
            .{
                .topic = e.topic,
                .tone = e.tone,
                .body = e.body,
                .visibility = e.visibility,
                .detail = e.detail,
                .detail_visibility = e.detail_visibility,
            },
            .{},
            std.math.maxInt(u16),
        ),
    };
}

/// The body of a command output entry, whose `rows` are the lines fx wrapped
/// its output line into. The entry's own lines give the values that mask its
/// rows, because a wrap can split a secret across rows and a line is the one
/// place it is whole. Those lines also go into `secrets`, since the visible rows
/// need every value. The entry reads `[redacted]` when fx no longer keeps its
/// line, when the line holds more than `max_values` distinct secrets, or when
/// the compare budget runs out while its rows are masked: its rows could hold a
/// piece that no mask recognizes.
fn commandOutputBody(
    arena: std.mem.Allocator,
    id: u32,
    rows: []const u8,
    command_lines: *const CommandLines,
    secrets: *text_utils.SecretValues,
    masking: *PieceMasking,
) ![]const u8 {
    const lines = command_lines.get(id) orelse {
        masking.log(.no_line, "command output entry {d} written as [redacted]: no shown or folded block keeps its line", .{id});
        return "[redacted]";
    };
    // The lines are read as one text, since a password can run on past a
    // line break, as after a shell line continuation. Escape codes go first:
    // a key right after one has a token byte before it, so findSecretSpan
    // would not match it.
    // Each line's own values are kept too: a password across lines can hold
    // a key's value, which a wrapped row can show a piece of.
    var joined: std.ArrayList(u8) = .empty;
    var own: text_utils.SecretValues = .{};
    for (lines.items, 0..) |line, index| {
        const stripped = try stripAnsiEscapes(arena, line);
        if (index > 0) try joined.append(arena, '\n');
        try joined.appendSlice(arena, stripped);
        try own.collect(arena, stripped);
        try secrets.collect(arena, stripped);
    }
    try own.collect(arena, joined.items);
    try secrets.collect(arena, joined.items);
    if (own.overflow) {
        masking.log(.own_values_overflow, "command output entry {d} written as [redacted]: its line holds more than {d} distinct secret values", .{ id, text_utils.SecretValues.max_values });
        return "[redacted]";
    }
    // A value whose edges are not known can leave a piece in a wrapped row
    // that matches no edge of it.
    if (own.inexact) {
        masking.log(.own_values_inexact, "command output entry {d} written as [redacted]: the edges of a secret value in its line are not known", .{id});
        return "[redacted]";
    }
    const body = timelineText(arena, rows, secrets, .{ .values = own.values.items, .masking = masking }) catch |err| {
        if (err != error.SecretPieceBudgetSpent) return err;
        masking.log(.budget_spent, "secret piece compare budget spent at command output entry {d}: it and the entries after it read [redacted] where their pieces need comparing", .{id});
        return "[redacted]";
    };
    return body;
}

/// The body of an entry that is not command output. A line break in its text
/// can split a key or token, and masking reads one line at a time, so the
/// values also come from the text with those breaks taken out, and their
/// pieces are masked in each line, as `commandOutputBody` masks wrapped rows
/// (`trace transcript masks a secret that a line break splits`). The entry
/// reads `[redacted]` when it holds more than `max_values` distinct secrets or
/// the compare budget runs out while its lines are masked.
fn entryBody(
    arena: std.mem.Allocator,
    id: u32,
    text: []const u8,
    secrets: *text_utils.SecretValues,
    masking: *PieceMasking,
) ![]const u8 {
    const stripped = if (std.mem.findScalar(u8, text, 0x1b) == null) text else try stripAnsiEscapes(arena, text);
    const joined = try text_utils.joinLinesInsideSecrets(arena, stripped);
    if (joined.ptr == stripped.ptr) return timelineText(arena, text, secrets, null);
    var own: text_utils.SecretValues = .{};
    try own.collect(arena, joined);
    if (own.values.items.len == 0) return timelineText(arena, text, secrets, null);
    try secrets.collect(arena, joined);
    if (own.overflow) {
        masking.log(.own_values_overflow, "transcript entry {d} written as [redacted]: it holds more than {d} distinct secret values", .{ id, text_utils.SecretValues.max_values });
        return "[redacted]";
    }
    if (own.inexact) {
        masking.log(.own_values_inexact, "transcript entry {d} written as [redacted]: the edges of a secret value in it are not known", .{id});
        return "[redacted]";
    }
    return timelineText(arena, text, secrets, .{ .values = own.values.items, .masking = masking }) catch |err| {
        if (err != error.SecretPieceBudgetSpent) return err;
        masking.log(.budget_spent, "secret piece compare budget spent at transcript entry {d}: it reads [redacted]", .{id});
        return "[redacted]";
    };
}

/// The values that mask the pieces of a command output entry's rows, and the
/// budget and drop logs they are charged to.
const RowPieces = struct {
    values: []const []const u8,
    masking: *PieceMasking,
};

/// The entry's lines without ANSI escapes, blank lines, or banner lines,
/// with obvious secrets masked, joined by line breaks. The secret values that
/// are masked are collected in `secrets`. When `pieces` is given, which is only
/// for the rows of a command output entry, the pieces of its values are masked
/// too: a wrap splits a secret, so only those rows can hold a piece of one.
/// The pieces and the secrets are found in the same text and masked at once
/// (`maskSecretsAndPieces`). A piece mask that runs out of budget returns
/// `error.SecretPieceBudgetSpent`.
fn timelineText(
    arena: std.mem.Allocator,
    text: []const u8,
    secrets: *text_utils.SecretValues,
    pieces: ?RowPieces,
) ![]const u8 {
    const stripped = try stripAnsiEscapes(arena, text);
    var kept: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, stripped, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (isBannerNoiseLine(trimmed)) continue;
        if (kept.items.len > 0) try kept.append(arena, '\n');
        try kept.appendSlice(arena, trimmed);
    }
    // The kept lines are masked once, with the secrets found in them as one
    // text, where a password can run on past a line break, as after a shell
    // line continuation or inside quotes, and in each line as a text of its
    // own, as a JSON line after a line of prose is read, and with the pieces,
    // all found in the kept text itself (`maskSecretsAndPieces`). Each line's
    // own values are collected too, since a password across lines can hold
    // a key's value, which a wrapped visible row can show a piece of.
    if (pieces) |p| return text_utils.maskSecretsAndPieces(arena, kept.items, p.values, &p.masking.budget, secrets);
    var no_compares: usize = 0;
    return text_utils.maskSecretsAndPieces(arena, kept.items, &.{}, &no_compares, secrets);
}

fn thematicRuleText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const stripped = try stripAnsiEscapes(arena, text);
    return std.mem.trimEnd(u8, stripped, " \t\r\n");
}

fn isBannerNoiseLine(line: []const u8) bool {
    if (line.len == 0) return true;
    if (std.mem.find(u8, line, "\xe2\x96\x91") != null) return true;
    for (line) |c| {
        if (std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

fn stripAnsiEscapes(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, input.len);

    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (c == 0x1b and i + 1 < input.len) {
            i = display_width.ansiSequenceEnd(input, i);
            continue;
        }
        if (c == '\r') {
            i += 1;
            continue;
        }
        try out.append(alloc, c);
        i += 1;
    }

    return out.toOwnedSlice(alloc);
}

/// Writes the end of the debug trace log at `path`; nothing when it cannot be
/// read or is empty. The open refuses a FIFO before any read, so `/trace` never
/// waits for a writer that is not there.
fn writeTraceLog(r: *Records, path: []const u8) !void {
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow) catch return;
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch return;
    // The size is the file system's, so it stays in its own type: a `usize` of 32 bits cannot hold every size.
    const total_size: u64 = stat.size;
    if (total_size == 0) return;

    const read_size: usize = @intCast(@min(total_size, trace_tail_bytes));
    const offset: u64 = total_size - read_size;
    const buf = try r.arena.alloc(u8, read_size);
    const n = file.readPositionalAll(io_mod.getIo(), buf, offset) catch return;
    if (n == 0) return;

    // A read that starts after the file's start begins inside a line, which
    // can hold the end of a secret without the start `maskSecrets` matches
    // on, so that partial line is left out.
    var body = buf[0..n];
    if (offset > 0) body = if (std.mem.findScalar(u8, body, '\n')) |line_end| body[line_end + 1 ..] else body[0..0];

    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        try lines.append(r.arena, trimmed);
    }
    const start = lines.items.len -| trace_max_lines;
    const oversized_preview: ?[]const u8 = if (offset > 0 and lines.items.len == 0)
        try readOversizedTraceLinePreview(r.arena, file, offset, buf[0..n])
    else
        null;
    const emitted_lines = (lines.items.len - start) + @intFromBool(oversized_preview != null);

    try r.writeRecord("trace_log", .{
        .path = maskedVal(path),
        .bytes = n,
        // Either limit leaves out older lines: the byte read that starts after the file's start, or the line cap.
        .older_lines_cut = offset > 0 or start > 0,
        .lines = emitted_lines,
    });
    if (oversized_preview) |preview| {
        try r.writeRecord("trace_log_line", .{ .text = preview });
        return;
    }
    for (lines.items[start..]) |line| {
        try r.writeRecord("trace_log_line", .{
            .text = try neutralized(r.arena, try text_utils.maskSecretsCutShort(r.arena, line)),
        });
    }
}

/// Builds a bounded, masked, terminal-safe preview of a trailing trace line
/// that exceeded `trace_tail_bytes` so it is never silently dropped (`F-054b`,
/// `J-25`, `RULES.md` R3.7, R4.6, R4.8).
fn readOversizedTraceLinePreview(
    arena: std.mem.Allocator,
    file: std.Io.File,
    tail_offset: u64,
    tail: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    const trimmed_tail = std.mem.trimEnd(u8, tail, " \t\r\n");
    if (trimmed_tail.len == 0) return null;
    if (std.mem.findScalarLast(u8, trimmed_tail, '\n') != null) return null;
    const line_end: u64 = tail_offset + trimmed_tail.len;

    // Scan backwards (bounded) to the start of the line so secret prefixes are
    // visible to `maskSecretsCutShort` before we truncate.
    const io = io_mod.getIo();
    var search_end: u64 = tail_offset;
    var scanned: usize = 0;
    var chunk: [4096]u8 = undefined;
    var line_start: ?u64 = null;
    while (search_end > 0 and scanned < trace_line_search_cap_bytes) {
        const remaining_cap = trace_line_search_cap_bytes - scanned;
        const step: usize = @intCast(@min(@as(u64, @min(chunk.len, remaining_cap)), search_end));
        const pos = search_end - step;
        const got = file.readPositionalAll(io, chunk[0..step], pos) catch return null;
        if (got == 0) return null;
        if (std.mem.findScalarLast(u8, chunk[0..got], '\n')) |nl| {
            line_start = pos + nl + 1;
            break;
        }
        search_end = pos;
        scanned += got;
    }
    if (line_start == null and search_end == 0) line_start = 0;
    const start = line_start orelse {
        return try arena.print("[trace line exceeds {d} bytes]{s}", .{ trace_tail_bytes, trace_line_truncated_marker });
    };
    if (start >= line_end) return null;
    const read_len: usize = @intCast(@min(line_end - start, trace_tail_bytes));
    const head = try arena.alloc(u8, read_len);
    const got = file.readPositionalAll(io, head, start) catch return null;
    if (got == 0) return null;
    const masked = try text_utils.maskSecretsCutShort(arena, head[0..got]);
    const clean = neutralized(arena, masked) catch return null;
    const encoded = try text_utils.encodeTerminalSafe(arena, clean, trace_line_preview_bytes);
    const base = if (encoded.truncated and std.mem.endsWith(u8, encoded.bytes, "..."))
        encoded.bytes[0 .. encoded.bytes.len - 3]
    else
        encoded.bytes;
    return try arena.print("{s}{s}", .{ base, trace_line_truncated_marker });
}

fn traceFilePermissions() std.Io.File.Permissions {
    return switch (builtin.target.os.tag) {
        .windows => .default_file,
        else => std.Io.File.Permissions.fromMode(0o600),
    };
}

/// A trace written under a temporary name, `<final>.partial`, in the folder its final name is in. Nothing is under
/// `final_path` until `publishTrace` renames the whole, synced file there, so a reader finds no file there or a
/// whole one, even when fx ends in the middle of the write. The caller owns both paths.
pub const WrittenTrace = struct {
    temp_path: []u8,
    final_path: []u8,

    pub fn deinit(self: *WrittenTrace, alloc: std.mem.Allocator) void {
        alloc.free(self.temp_path);
        alloc.free(self.final_path);
        self.* = undefined;
    }
};

/// The name a trace has while it is written. Only `removeStalePartialTraces` and the job that wrote it remove one.
const partial_trace_suffix = ".partial";

/// How old a `.partial` trace must be before a later trace removes it: older than any trace that another fx still
/// writes, so a trace that a closed fx left is removed, and one that runs now is not.
const stale_partial_trace_age_ms: i64 = 10 * 60 * 1000;

/// Writes `contents` to a new private `fx-trace-<UTC time>-<random>.jsonl.partial` in the temp folder, or in fx's own
/// `traces` folder when fx cannot write the temp folder (`writeTraceFallingBack`). The caller publishes it with
/// `publishTrace` or removes it with `discardTrace`.
pub fn writeTrace(alloc: std.mem.Allocator, contents: []const u8) !WrittenTrace {
    return writeTraceFallingBack(alloc, traceFolder(), io_mod.homeDir(), contents);
}

const fallback_trace_dir_name = "traces";

/// `writeTraceIn` in `folder`. A folder fx cannot write does not stop the trace: fx writes it in its own private
/// `traces` folder in fx's folder under `home` (`~/.fx` or `$FX_HOME`) instead, created when missing, and the notice
/// names where it went. Only when both fail does the error reach the person, as `folder`'s, the folder they can fix.
fn writeTraceFallingBack(alloc: std.mem.Allocator, folder: []const u8, home: ?[]const u8, contents: []const u8) !WrittenTrace {
    return writeTraceIn(alloc, folder, contents) catch |err| {
        if (err == error.Canceled) return err;
        const home_dir = home orelse return err;
        const fallback = try profile_paths.rootPath(alloc, home_dir, &.{fallback_trace_dir_name});
        defer alloc.free(fallback);
        if (std.mem.eql(u8, fallback, folder)) return err;
        openFallbackTraceFolder(home_dir) catch |fallback_err| {
            if (fallback_err == error.Canceled) return fallback_err;
            debug_trace.logf("core", "trace temp folder failed err={s}; no fallback folder err={s}", .{ @errorName(err), @errorName(fallback_err) });
            return err;
        };
        debug_trace.logf("core", "trace temp folder failed err={s}; writing in fx's traces folder", .{@errorName(err)});
        return writeTraceIn(alloc, fallback, contents) catch |fallback_err| {
            if (fallback_err == error.Canceled) return fallback_err;
            debug_trace.logf("core", "trace fallback folder failed err={s}", .{@errorName(fallback_err)});
            return err;
        };
    };
}

/// Makes fx's folder under `home` and its `traces` folder private folders, each real and not a symlink, creating
/// them when missing, as fx keeps its own folders (`writeCrashReportInner`).
fn openFallbackTraceFolder(home: []const u8) !void {
    // Iterable, so a folder's creation can be synced through its parent's handle (`io_mod.syncVerifiedDir`).
    var parent = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer parent.close();
    var root = try io_mod.openOrCreateVerifiedPrivateDir(&parent, profile_paths.rootName());
    defer root.close();
    var traces = try io_mod.openOrCreateVerifiedPrivateDir(&root, fallback_trace_dir_name);
    traces.close();
}

/// The folder `writeTrace` writes in: `TMPDIR` without trailing slashes, or `/tmp` when `TMPDIR` is unset, empty,
/// or not an absolute path. A `TMPDIR` of only slashes is the root folder, `/`.
pub fn traceFolder() []const u8 {
    const tmp_dir = io_mod.getenvAbsolutePath("TMPDIR") orelse return "/tmp";
    const trimmed = std.mem.trimEnd(u8, tmp_dir, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

/// Why a trace could not be written, as `/trace` names it.
pub const WriteFailure = enum {
    missing_folder,
    not_folder,
    no_permission,
    disk_full,
    other,

    pub fn of(err: anyerror) WriteFailure {
        return switch (err) {
            error.FileNotFound => .missing_folder,
            error.NotDir => .not_folder,
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => .no_permission,
            error.NoSpaceLeft, error.DiskQuota => .disk_full,
            else => .other,
        };
    }
};

/// `writeTrace` in folder `dir`, an absolute path. It first removes the `.partial` traces in `dir` that a closed fx
/// left, which fails the write only when shutdown cancelled the job: then it writes nothing.
pub fn writeTraceIn(alloc: std.mem.Allocator, dir: []const u8, contents: []const u8) !WrittenTrace {
    const separator: []const u8 = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
    const now_ms = io_mod.milliTimestamp();
    try removeStalePartialTraces(dir, now_ms);
    const now_secs: i64 = std.math.clamp(@divFloor(now_ms, 1000), 0, @divFloor(local_time.max_timestamp_ms, 1000));
    const epoch_secs: std.time.epoch.EpochSeconds = .{ .secs = @intCast(now_secs) };
    const day_seconds = epoch_secs.getDaySeconds();
    const year_day = epoch_secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    var attempts: u8 = 0;
    while (attempts < 8) : (attempts += 1) {
        var random_bytes: [6]u8 = undefined;
        io_mod.getIo().random(&random_bytes);
        const random_hex = std.fmt.bytesToHex(random_bytes, .lower);
        const final_path = try alloc.print("{s}{s}fx-trace-{d}-{d:0>2}-{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{s}.jsonl", .{
            dir,
            separator,
            year_day.year,
            month_day.month.numeric(),
            month_day.day_index + 1,
            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
            random_hex,
        });
        errdefer alloc.free(final_path);
        const temp_path = try std.mem.concat(alloc, u8, &.{ final_path, partial_trace_suffix });
        errdefer alloc.free(temp_path);
        // The rename would replace a trace that already has the name.
        if (std.Io.Dir.cwd().access(io_mod.getIo(), final_path, .{})) |_| {
            alloc.free(temp_path);
            alloc.free(final_path);
            continue;
        } else |_| {}

        var file = std.Io.Dir.createFileAbsolute(io_mod.getIo(), temp_path, .{
            .truncate = false,
            .exclusive = true,
            .permissions = traceFilePermissions(),
        }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                alloc.free(temp_path);
                alloc.free(final_path);
                continue;
            },
            else => return err,
        };
        defer file.close(io_mod.getIo());
        // A write that fails, or that a cancelled job's task stops, leaves no part of a trace behind.
        errdefer deleteTraceFile(temp_path, "partial trace file left");
        try file.writeStreamingAll(io_mod.getIo(), contents);
        try file.sync(io_mod.getIo());
        return .{ .temp_path = temp_path, .final_path = final_path };
    }
    return error.PathAlreadyExists;
}

/// Gives `written` its final name, whole: a rename in one folder, which a reader sees all at once.
pub fn publishTrace(written: *const WrittenTrace) !void {
    try std.Io.Dir.renameAbsolute(written.temp_path, written.final_path, io_mod.getIo());
}

/// Removes `written`, which a cancelled or closing job did not publish. The delete is blocked from a cancel, so
/// the shutdown that cancels the job's task cannot leave the temporary file behind.
pub fn discardTrace(written: *const WrittenTrace) void {
    deleteTraceFile(written.temp_path, "unpublished trace file left");
}

/// Deletes the trace file at `path`, blocked from a cancel: shutdown cancels the job's task, and a cancel still
/// pending must not stop the delete and leave the file. A failure leaves the file and the trace line `left_line`.
fn deleteTraceFile(path: []const u8, comptime left_line: []const u8) void {
    const io = io_mod.getIo();
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    std.Io.Dir.deleteFileAbsolute(io, path) catch |err|
        debug_trace.logf("core", left_line ++ " err={s}", .{@errorName(err)});
}

/// Removes the `fx-trace-*.jsonl.partial` files in `dir` older than `stale_partial_trace_age_ms`: traces that an fx
/// which ended in the middle of the write left. It runs in the trace job, never on the terminal's thread, and a
/// failure leaves the files and a trace line. It returns only shutdown's cancel of the job, so the job stops before
/// it writes a trace no one will read.
fn removeStalePartialTraces(dir_path: []const u8, now_ms: i64) error{Canceled}!void {
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{ .iterate = true }) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        debug_trace.logf("core", "stale trace files not checked err={s}", .{@errorName(err)});
        return;
    };
    defer dir.close(io_mod.getIo());
    var entries = dir.iterate();
    while (entries.next(io_mod.getIo()) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        debug_trace.logf("core", "stale trace files not checked err={s}", .{@errorName(err)});
        return;
    }) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, "fx-trace-") or !std.mem.endsWith(u8, entry.name, ".jsonl" ++ partial_trace_suffix)) continue;
        const stat = dir.statFile(io_mod.getIo(), entry.name, .{}) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            continue;
        };
        if (!partialTraceIsStale(stat.mtime.nanoseconds, now_ms)) continue;
        dir.deleteFile(io_mod.getIo(), entry.name) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            debug_trace.logf("core", "stale trace file left err={s}", .{@errorName(err)});
            continue;
        };
        debug_trace.logf("core", "stale trace file removed", .{});
    }
}

/// Whether a `.partial` trace last changed at `mtime_ns`, the file system's own time, is stale at `now_ms`. The time
/// comes from outside fx and can be anything its type holds, so the check compares in that type, with no cast or
/// subtraction that can fail (R3.1). A time before 1970, which no trace fx writes has, or one after the cutoff, also
/// one in the future, keeps the file.
fn partialTraceIsStale(mtime_ns: i96, now_ms: i64) bool {
    const cutoff_ns = @as(i96, now_ms -| stale_partial_trace_age_ms) * std.time.ns_per_ms;
    return mtime_ns >= 0 and mtime_ns <= cutoff_ns;
}

/// A saved crash report: its absolute path, which the caller owns and frees with
/// `app.alloc`, and whether the disk confirmed the save. `synced` is false when
/// the report is in place but its folder could not be synced, so a power loss
/// may lose it.
pub const SavedCrashReport = struct {
    path: []u8,
    synced: bool,
};

/// Saves the crash report to `~/.fx/diagnostics/last-crash.jsonl`. The file holds
/// the same private data as a `/trace` report, and fx overwrites it on each crash.
/// A failed write is logged to the debug trace and returned as its error, so the
/// caller can tell the person. A report too long for `/trace` to read is cut
/// first, by `capCrashReportBytes`.
pub fn writeCrashReport(app: anytype, err: anyerror) anyerror!SavedCrashReport {
    return writeCrashReportInner(app, err) catch |write_err| {
        debug_trace.logf("core", "crash report write failed err={s}", .{@errorName(write_err)});
        return write_err;
    };
}

fn writeCrashReportInner(app: anytype, err: anyerror) !SavedCrashReport {
    const alloc = app.alloc;
    const home = io_mod.homeDir() orelse return error.NoHomeDir;
    const path = try profile_paths.lastCrashReportPath(alloc, home);
    errdefer alloc.free(path);

    const built = try buildCrashReport(app, err);
    defer alloc.free(built.bytes);
    const report = try capCrashReportBytes(alloc, built.bytes, last_crash_max_bytes);
    defer alloc.free(report);
    if (report.len != built.bytes.len) {
        debug_trace.logf("core", "crash report truncated original_bytes={d} kept_bytes={d} limit_bytes={d}", .{ built.bytes.len, report.len, last_crash_max_bytes });
    }

    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer home_dir.close();
    var fx_dir = try openCrashFolder(&home_dir, profile_paths.rootName(), error.CrashRootUnsafe);
    defer fx_dir.close();
    var diagnostics_dir = try openCrashFolder(&fx_dir, profile_paths.diagnostics_dir_name, error.CrashDiagnosticsUnsafe);
    defer diagnostics_dir.close();
    const synced = try replaceCrashReport(alloc, &diagnostics_dir, report, .{});
    return .{ .path = path, .synced = synced };
}

/// Opens `name` under `parent` as a private folder, as `openOrCreateVerifiedPrivateDir`
/// does. A link or a non-folder there returns `unsafe`, which names the folder
/// that failed, so the person is told which path to fix.
fn openCrashFolder(parent: *io_mod.VerifiedDir, name: []const u8, unsafe: anyerror) !io_mod.VerifiedDir {
    return io_mod.openOrCreateVerifiedPrivateDir(parent, name) catch |err| {
        if (err == error.DurablePathUnsafe) return unsafe;
        return err;
    };
}

/// Replaces the saved crash report in `diagnostics_dir` and returns whether the
/// disk confirmed it. A failure before the rename returns the error that stopped
/// it, so the person sees its real cause (for example `NoSpaceLeft`), not the
/// wrapper `DurableReplacePreRenameFailed`. A failure after the rename leaves the
/// new report in place, so it counts as saved, but not synced. A link or a
/// non-file at the report's path returns `CrashReportFileUnsafe`.
fn replaceCrashReport(alloc: std.mem.Allocator, diagnostics_dir: *io_mod.VerifiedDir, report: []const u8, ops: io_mod.DurableOps) !bool {
    var cause: ?anyerror = null;
    var with_cause = ops;
    with_cause.pre_rename_cause = &cause;
    io_mod.durableReplaceVerifiedWithOps(alloc, diagnostics_dir, profile_paths.last_crash_report_file_name, report, with_cause) catch |err| switch (err) {
        error.DurableReplacePostRenameFailed => return false,
        error.DurableReplacePreRenameFailed => return cause orelse err,
        error.DurablePathUnsafe => return error.CrashReportFileUnsafe,
        else => return err,
    };
    return true;
}

/// The most bytes a `crash_report_truncated` record takes: its fixed text and
/// four integers of at most 20 digits each.
const crash_truncated_record_max_bytes: usize = 256;

/// Which records of a crash report `capCrashReportBytes` may drop. The head and
/// the end always stay.
const CrashRecordKind = enum { head, end, transcript, trace_log, other };

fn crashRecordKind(line: []const u8) CrashRecordKind {
    const record_type = recordTypeOf(line) orelse return .other;
    if (std.mem.eql(u8, record_type, "fx_trace") or std.mem.eql(u8, record_type, "fatal_error")) return .head;
    if (std.mem.eql(u8, record_type, "end")) return .end;
    if (std.mem.eql(u8, record_type, "transcript") or std.mem.eql(u8, record_type, "transcript_entry")) return .transcript;
    if (std.mem.eql(u8, record_type, "trace_log") or std.mem.eql(u8, record_type, "trace_log_line")) return .trace_log;
    return .other;
}

/// The `type` of a record line. `Records.begin` writes `type` first, so a line
/// that does not start that way has none.
fn recordTypeOf(line: []const u8) ?[]const u8 {
    const prefix = "{\"type\":\"";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = line[prefix.len..];
    const name_end = std.mem.findScalar(u8, rest, '"') orelse return null;
    return rest[0..name_end];
}

/// One record line of a crash report, without its newline.
const CrashRecord = struct {
    line: []const u8,
    kind: CrashRecordKind,
    dropped: bool = false,
};

/// A crash report split for `capCrashReportBytes`. `head` and `end` are always
/// kept; `middle` holds the records between them, in order. Each `*_bytes` counts
/// its lines with their newlines, so sizes add up exactly.
const CrashParts = struct {
    head: std.ArrayList([]const u8) = .empty,
    middle: std.ArrayList(CrashRecord) = .empty,
    end: ?[]const u8 = null,
    head_bytes: usize = 0,
    middle_bytes: usize = 0,
    end_bytes: usize = 0,

    fn deinit(self: *CrashParts, alloc: std.mem.Allocator) void {
        self.head.deinit(alloc);
        self.middle.deinit(alloc);
    }
};

fn splitCrashReport(alloc: std.mem.Allocator, report: []const u8) !CrashParts {
    var parts: CrashParts = .{};
    errdefer parts.deinit(alloc);
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const cost = line.len + 1;
        switch (crashRecordKind(line)) {
            .head => {
                try parts.head.append(alloc, line);
                parts.head_bytes += cost;
            },
            .end => {
                // A second `end` is an ordinary record: `end` is the one the reader checks last.
                if (parts.end == null) {
                    parts.end = line;
                    parts.end_bytes = cost;
                } else {
                    try parts.middle.append(alloc, .{ .line = line, .kind = .other });
                    parts.middle_bytes += cost;
                }
            },
            else => |kind| {
                try parts.middle.append(alloc, .{ .line = line, .kind = kind });
                parts.middle_bytes += cost;
            },
        }
    }
    return parts;
}

/// The cut state of a crash report: which middle records are dropped, and the
/// size the report has with those drops and its `crash_report_truncated` record.
const CrashCut = struct {
    parts: *CrashParts,
    original_bytes: usize,
    max_bytes: usize,
    /// Bytes of the middle records that are not dropped.
    kept_middle_bytes: usize,
    dropped_transcript: usize = 0,
    dropped_other: usize = 0,

    fn notice(self: *const CrashCut, buf: []u8) []const u8 {
        return crashTruncatedRecord(buf, self.max_bytes, self.original_bytes, self.dropped_transcript, self.dropped_other);
    }

    fn size(self: *const CrashCut) usize {
        var buf: [crash_truncated_record_max_bytes]u8 = undefined;
        return self.parts.head_bytes + self.parts.end_bytes + self.kept_middle_bytes + self.notice(&buf).len;
    }

    fn fits(self: *const CrashCut) bool {
        return self.size() <= self.max_bytes;
    }

    fn drop(self: *CrashCut, index: usize) void {
        const record = &self.parts.middle.items[index];
        record.dropped = true;
        self.kept_middle_bytes -= record.line.len + 1;
        switch (record.kind) {
            .transcript => {
                self.dropped_transcript += 1;
            },
            else => {
                self.dropped_other += 1;
            },
        }
    }
};

/// The `crash_report_truncated` record, with its newline. Its values are integers,
/// so it is formatted here, not written through `Records`.
fn crashTruncatedRecord(buf: []u8, limit_bytes: usize, original_bytes: usize, dropped_transcript: usize, dropped_other: usize) []const u8 {
    // The fixed text and four integers of at most 20 digits fit `buf`.
    return std.mem.print(buf, "{{\"type\":\"crash_report_truncated\",\"limit_bytes\":{d},\"original_bytes\":{d},\"dropped_transcript_records\":{d},\"dropped_other_records\":{d}}}\n", .{ limit_bytes, original_bytes, dropped_transcript, dropped_other }) catch unreachable;
}

/// `report` cut to fit in `max_bytes`, which the caller frees. A report that
/// already fits is returned as it is. The cut drops the
/// oldest transcript records first, then the trace log, then the other records,
/// oldest first, and writes a `crash_report_truncated` record in their place. If
/// even that is too long, only the head records that fit are kept.
fn capCrashReportBytes(alloc: std.mem.Allocator, report: []const u8, max_bytes: usize) ![]u8 {
    if (report.len <= max_bytes) return alloc.dupe(u8, report);

    var parts = try splitCrashReport(alloc, report);
    defer parts.deinit(alloc);
    var cut: CrashCut = .{
        .parts = &parts,
        .original_bytes = report.len,
        .max_bytes = max_bytes,
        .kept_middle_bytes = parts.middle_bytes,
    };
    drops: for ([_]CrashRecordKind{ .transcript, .trace_log, .other }) |kind| {
        for (parts.middle.items, 0..) |record, index| {
            if (record.kind != kind) continue;
            if (cut.fits()) break :drops;
            cut.drop(index);
        }
    }
    if (!cut.fits()) return headOnlyCrashReport(alloc, &parts, max_bytes);
    return writeCutCrashReport(alloc, &parts, &cut);
}

fn writeCrashLine(w: *std.Io.Writer, line: []const u8) !void {
    try w.writeAll(line);
    try w.writeByte('\n');
}

/// The records that `capCrashReportBytes` keeps: the head, the middle that is not
/// dropped, the notice, and the end.
fn writeCutCrashReport(alloc: std.mem.Allocator, parts: *const CrashParts, cut: *const CrashCut) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (parts.head.items) |line| try writeCrashLine(&out.writer, line);
    for (parts.middle.items) |record| {
        if (!record.dropped) try writeCrashLine(&out.writer, record.line);
    }
    var buf: [crash_truncated_record_max_bytes]u8 = undefined;
    try out.writer.writeAll(cut.notice(&buf));
    if (parts.end) |line| try writeCrashLine(&out.writer, line);
    std.debug.assert(out.written().len <= cut.max_bytes);
    return out.toOwnedSlice();
}

/// The head records that fit in `max_bytes`, in order. Used only when the head
/// and the notice do not fit, so no notice is written.
fn headOnlyCrashReport(alloc: std.mem.Allocator, parts: *const CrashParts, max_bytes: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var used: usize = 0;
    for (parts.head.items) |line| {
        if (used + line.len + 1 > max_bytes) break;
        try writeCrashLine(&out.writer, line);
        used += line.len + 1;
    }
    return out.toOwnedSlice();
}

// Tests read the records back the way a program would: each line on its own,
// with std.json.

const TestTrace = struct {
    arena: std.heap.ArenaAllocator,
    records: []const std.json.ObjectMap,

    /// Parses `bytes` as records and checks each is one line holding one
    /// JSON object whose first key is a string `type`.
    fn parse(bytes: []const u8) !TestTrace {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList(std.json.ObjectMap) = .empty;
        if (bytes.len > 0) {
            try std.testing.expect(bytes[bytes.len - 1] == '\n');
            var lines = std.mem.splitScalar(u8, bytes[0 .. bytes.len - 1], '\n');
            while (lines.next()) |line| {
                const value = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch |err| {
                    std.debug.print("trace test: {s} in line\n  {s}\n", .{ @errorName(err), line });
                    return err;
                };
                try std.testing.expect(value == .object);
                const keys = value.object.keys();
                try std.testing.expect(keys.len > 0);
                try std.testing.expectEqualStrings("type", keys[0]);
                try std.testing.expect(value.object.get("type").? == .string);
                try list.append(a, value.object);
            }
        }
        return .{ .arena = arena, .records = list.items };
    }

    fn deinit(self: *TestTrace) void {
        self.arena.deinit();
    }

    fn count(self: *const TestTrace, record_type: []const u8) usize {
        var n: usize = 0;
        for (self.records) |record| {
            if (std.mem.eql(u8, record.get("type").?.string, record_type)) n += 1;
        }
        return n;
    }

    /// The `index`th record of a type; fails when there is none.
    fn nth(self: *const TestTrace, record_type: []const u8, index: usize) !std.json.ObjectMap {
        var seen: usize = 0;
        for (self.records) |record| {
            if (!std.mem.eql(u8, record.get("type").?.string, record_type)) continue;
            if (seen == index) return record;
            seen += 1;
        }
        std.debug.print("trace test: no {s} record number {d}\n", .{ record_type, index });
        return error.TestRecordMissing;
    }

    fn one(self: *const TestTrace, record_type: []const u8) !std.json.ObjectMap {
        try std.testing.expectEqual(@as(usize, 1), self.count(record_type));
        return self.nth(record_type, 0);
    }
};

fn fieldProblem(key: []const u8, err: anyerror) anyerror {
    std.debug.print("trace test: field {s}: {s}\n", .{ key, @errorName(err) });
    return err;
}

/// Fails, naming the field, when `record` has `key`.
fn expectAbsent(record: std.json.ObjectMap, key: []const u8) !void {
    if (record.get(key) != null) return fieldProblem(key, error.TestFieldPresent);
}

/// Fails, printing both, when `actual` does not start with `prefix`.
fn expectStartsWith(actual: []const u8, prefix: []const u8) !void {
    if (std.mem.startsWith(u8, actual, prefix)) return;
    std.debug.print("trace test: expected a start of\n  {s}\nfound\n  {s}\n", .{ prefix, actual });
    return error.TestUnexpectedResult;
}

fn expectEndsWith(actual: []const u8, suffix: []const u8) !void {
    if (std.mem.endsWith(u8, actual, suffix)) return;
    std.debug.print("trace test: expected an end of\n  {s}\nfound\n  {s}\n", .{ suffix, actual });
    return error.TestUnexpectedResult;
}

/// Fails, printing where, when `needle` is in `haystack`.
fn expectNotIn(haystack: []const u8, needle: []const u8) !void {
    const at = std.mem.find(u8, haystack, needle) orelse return;
    const from = at -| 160;
    std.debug.print("trace test: found {s} at {d}: {s}\n", .{ needle, at, haystack[from..@min(haystack.len, at + needle.len + 40)] });
    return error.TestUnexpectedResult;
}

fn testString(record: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = record.get(key) orelse return fieldProblem(key, error.TestFieldMissing);
    if (value != .string) return fieldProblem(key, error.TestFieldNotString);
    return value.string;
}

fn testInt(record: std.json.ObjectMap, key: []const u8) !i64 {
    const value = record.get(key) orelse return fieldProblem(key, error.TestFieldMissing);
    if (value != .integer) return fieldProblem(key, error.TestFieldNotInteger);
    return value.integer;
}

fn testBool(record: std.json.ObjectMap, key: []const u8) !bool {
    const value = record.get(key) orelse return fieldProblem(key, error.TestFieldMissing);
    if (value != .bool) return fieldProblem(key, error.TestFieldNotBool);
    return value.bool;
}

fn testObject(record: std.json.ObjectMap, key: []const u8) !std.json.ObjectMap {
    const value = record.get(key) orelse return fieldProblem(key, error.TestFieldMissing);
    if (value != .object) return fieldProblem(key, error.TestFieldNotObject);
    return value.object;
}

/// Writes records into memory for a test; `trace()` parses them.
const TestWriter = struct {
    arena: std.heap.ArenaAllocator,
    out: std.Io.Writer.Allocating,
    records: Records,

    fn create() !*TestWriter {
        const self = try std.testing.allocator.create(TestWriter);
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.out = .init(self.arena.allocator());
        self.records = .init(&self.out.writer, self.arena.allocator());
        return self;
    }

    fn destroy(self: *TestWriter) void {
        self.arena.deinit();
        std.testing.allocator.destroy(self);
    }

    fn trace(self: *TestWriter) !TestTrace {
        return TestTrace.parse(self.out.written());
    }
};

test "trace records stay one JSON line each, with type first and text kept as a string" {
    const w = try TestWriter.create();
    defer w.destroy();
    const hostile = "quote \" backslash \\ cr \r lf \n tab \t nul \x00 unit \x1f del \x7f sep \u{2028} " ++
        "bad \xff lone \xc3 overlong \xc0\x80 surrogate \xed\xa0\x80 cut \xf0\x9f\x98";
    try w.records.begin("probe");
    try w.records.text("plain", hostile);
    try w.records.text("empty", "");
    try w.records.beginArray("items");
    try w.records.itemText(hostile);
    try w.records.endArray();
    try w.records.end();
    try w.records.begin("second");
    try w.records.number("n", @as(u64, std.math.maxInt(u32)));
    try w.records.end();

    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, w.out.written(), "\n"));
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(usize, 2), trace.records.len);
    const probe = try trace.one("probe");
    const expected = try text_utils.dupeValidUtf8(trace.arena.allocator(), hostile);
    try std.testing.expectEqualStrings(expected, try testString(probe, "plain"));
    try std.testing.expect(std.mem.find(u8, expected, "\\xff") != null);
    try std.testing.expectEqualStrings(expected, probe.get("items").?.array.items[0].string);
    try std.testing.expectEqualStrings("", try testString(probe, "empty"));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(u32)), try testInt(try trace.one("second"), "n"));
}

test "trace header and end records frame the file" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeHeader(&w.records, "9.9.9", 1_700_000_000_123);
    try w.records.begin("middle");
    try w.records.end();
    try writeEnd(&w.records);

    var trace = try w.trace();
    defer trace.deinit();
    const header = trace.records[0];
    try std.testing.expectEqualStrings("fx_trace", try testString(header, "type"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(header, "format_version"));
    try std.testing.expectEqualStrings("9.9.9", try testString(header, "fx_version"));
    try std.testing.expectEqualStrings(build_options.git_commit, try testString(header, "git_commit"));
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.123Z", try testString(header, "written_at"));
    try std.testing.expectEqual(@as(i64, 1_700_000_000_123), try testInt(header, "written_at_ms"));
    try std.testing.expectEqualStrings(notice_text, try testString(header, "notice"));
    const last = trace.records[trace.records.len - 1];
    try std.testing.expectEqualStrings("end", try testString(last, "type"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(last, "records"));
}

test "trace header names the build's update channel" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeHeader(&w.records, "9.9.9", 1_700_000_000_123);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings(build_options.update_channel, try testString(trace.records[0], "update_channel"));
}

test "network call record writes the generation, served-by, and effort the request sent" {
    const w = try TestWriter.create();
    defer w.destroy();
    var call: diagnostics.NetworkCall = .{ .started_at_ms = 1_700_000_000_123, .status = 200 };
    call.setModel("provider/model-a");
    call.setGenerationId("gen_01JC7P5XQ2M8VZ");
    call.setServedBy("bedrock");
    call.setEffort("high");
    try w.records.begin("network_call");
    try writeNetworkCallFields(&w.records, &call, &.{});
    try w.records.end();

    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.one("network_call");
    try std.testing.expectEqualStrings("gen_01JC7P5XQ2M8VZ", try testString(record, "generation_id"));
    try std.testing.expectEqualStrings("bedrock", try testString(record, "served_by"));
    try std.testing.expectEqualStrings("high", try testString(record, "effort"));
}

test "network call record leaves out the generation, served-by, and effort when none were sent" {
    const w = try TestWriter.create();
    defer w.destroy();
    var call: diagnostics.NetworkCall = .{ .started_at_ms = 1_700_000_000_123, .status = 200 };
    call.setModel("provider/model-a");
    try w.records.begin("network_call");
    try writeNetworkCallFields(&w.records, &call, &.{});
    try w.records.end();

    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.one("network_call");
    try expectAbsent(record, "generation_id");
    try expectAbsent(record, "served_by");
    try expectAbsent(record, "effort");
}

test "fatal error record names the error and the words fx shows" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeFatalError(&w.records, error.InvalidTranscriptTransition);
    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.one("fatal_error");
    try std.testing.expectEqualStrings("InvalidTranscriptTransition", try testString(record, "error"));
    try std.testing.expectEqualStrings("invalid transcript transition", try testString(record, "message"));
    try expectEndsWith(try testString(record, "at"), "Z");
    try std.testing.expect((try testInt(record, "at_ms")) > 0);
}

// The crash report that `writeCrashReport` saves: a header, the fatal error,
// and one record from the session.
const crash_test_header =
    \\{"type":"fx_trace","format_version":1,"fx_version":"9.9.9","git_commit":"abc1234","written_at":"2023-11-14T22:13:20.000Z","written_at_ms":1700000000000,"notice":"private"}
    \\
;
const crash_test_fatal =
    \\{"type":"fatal_error","error":"InvalidTranscriptTransition","message":"invalid transcript transition","at":"2023-11-14T22:13:20.123Z","at_ms":1700000000123}
    \\
;
const crash_test_renderer =
    \\{"type":"renderer_event","sequence":1,"kind":"commit","detail":"ok"}
    \\
;

/// The fixed clock for these tests: one hour after the crash in the fixtures, so
/// they are current. Tests never read the real clock.
const crash_test_now_ms: i64 = 1_700_000_000_123 + 60 * 60 * 1000;

test "trace last crash record is none without a crash report" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, null, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("none", try testString(try trace.one("last_crash"), "status"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("last_crash_record"));
}

test "trace last crash record embeds the lines of a crash report" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, crash_test_header ++ crash_test_fatal ++ crash_test_renderer, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.one("last_crash");
    try std.testing.expectEqualStrings("recorded", try testString(record, "status"));
    try std.testing.expectEqualStrings("InvalidTranscriptTransition", try testString(record, "error"));
    try std.testing.expectEqualStrings("invalid transcript transition", try testString(record, "message"));
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.123Z", try testString(record, "at"));
    try std.testing.expectEqual(@as(i64, 1700000000123), try testInt(record, "at_ms"));
    try std.testing.expectEqualStrings("9.9.9", try testString(record, "fx_version"));
    try std.testing.expectEqualStrings("abc1234", try testString(record, "git_commit"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(record, "records"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(record, "skipped"));
    try std.testing.expectEqual(@as(usize, 3), trace.count("last_crash_record"));
    const kinds = [_][]const u8{ "fx_trace", "fatal_error", "renderer_event" };
    for (kinds, 0..) |kind, index| {
        const embedded = try testObject(try trace.nth("last_crash_record", index), "record");
        try std.testing.expectEqualStrings(kind, try testString(embedded, "type"));
    }
}

test "trace last crash record counts lines that are not JSON objects" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, crash_test_header ++ crash_test_fatal ++ "not json\n" ++ crash_test_renderer, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.one("last_crash");
    try std.testing.expectEqualStrings("recorded", try testString(record, "status"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(record, "records"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(record, "skipped"));
    try std.testing.expectEqual(@as(usize, 3), trace.count("last_crash_record"));
}

test "trace last crash record is unreadable when the first line is not JSON" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, "not json\n" ++ crash_test_fatal ++ crash_test_renderer, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("unreadable", try testString(try trace.one("last_crash"), "status"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("last_crash_record"));
}

test "trace last crash record reads back a crash panic record" {
    const w = try TestWriter.create();
    defer w.destroy();
    var buf: [8192]u8 = undefined;
    const record = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", 1_700_000_000_123, "panic", "index out of bounds");
    try writeLastCrash(&w.records, record, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const crash = try trace.one("last_crash");
    try std.testing.expectEqualStrings("recorded", try testString(crash, "status"));
    try std.testing.expectEqualStrings("panic", try testString(crash, "error"));
    try std.testing.expectEqualStrings("index out of bounds", try testString(crash, "message"));
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.123Z", try testString(crash, "at"));
    try std.testing.expectEqual(@as(i64, 1700000000123), try testInt(crash, "at_ms"));
    try std.testing.expectEqualStrings("9.9.9", try testString(crash, "fx_version"));
    try std.testing.expectEqualStrings("abc1234", try testString(crash, "git_commit"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(crash, "records"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(crash, "skipped"));
    try std.testing.expectEqual(@as(usize, 2), trace.count("last_crash_record"));
}

test "trace last crash record reads a signal record as recorded" {
    var buf: [8192]u8 = undefined;
    const record = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", 1_700_000_000_123, "signal", "Segmentation fault at address 0x1234");
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, record, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const crash = try trace.one("last_crash");
    try std.testing.expectEqualStrings("recorded", try testString(crash, "status"));
    try std.testing.expectEqualStrings("signal", try testString(crash, "error"));
    try std.testing.expectEqualStrings("Segmentation fault at address 0x1234", try testString(crash, "message"));
    try std.testing.expect(crash.get("pc_offset") == null);
    try std.testing.expectEqual(@as(usize, 2), trace.count("last_crash_record"));
}

test "trace last crash record includes pc_offset on last_crash and last_crash_record when present" {
    var buf: [8192]u8 = undefined;
    const record = crash_panic.formatRecordWithPcOffset(&buf, "9.9.9", "abc1234", 1_700_000_000_123, "panic", "index out of bounds", 0x2f4a8);
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, record, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const crash = try trace.one("last_crash");
    try std.testing.expectEqualStrings("recorded", try testString(crash, "status"));
    try std.testing.expectEqualStrings("panic", try testString(crash, "error"));
    try std.testing.expectEqualStrings("index out of bounds", try testString(crash, "message"));
    try std.testing.expectEqualStrings("0x2f4a8", try testString(crash, "pc_offset"));
    const shown = try testObject(try trace.nth("last_crash_record", 1), "record");
    try std.testing.expectEqualStrings("0x2f4a8", try testString(shown, "pc_offset"));
}

test "trace last crash record masks a secret in the panic message in both places" {
    const w = try TestWriter.create();
    defer w.destroy();
    var buf: [8192]u8 = undefined;
    const record = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", 1_700_000_000_123, "panic", "panic with AI_GATEWAY_API_KEY=abcdefghijklmnop inside");
    try writeLastCrash(&w.records, record, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const crash = try trace.one("last_crash");
    try std.testing.expect(std.mem.find(u8, try testString(crash, "message"), "abcdefghijklmnop") == null);
    try std.testing.expect(std.mem.find(u8, try testString(crash, "message"), "[redacted]") != null);
    const shown = try testObject(try trace.nth("last_crash_record", 1), "record");
    try std.testing.expect(std.mem.find(u8, try testString(shown, "message"), "abcdefghijklmnop") == null);
    try std.testing.expect(std.mem.find(u8, try testString(shown, "message"), "[redacted]") != null);
}

test "trace last crash record masks a standalone Google refresh token in the panic message" {
    const w = try TestWriter.create();
    defer w.destroy();
    var buf: [8192]u8 = undefined;
    const token = "1//0gFakeRefreshToken0123456789-abcdefghijklmnopqrstuvwxyz";
    const record = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", 1_700_000_000_123, "panic", "refresh failed for " ++ token);
    try writeLastCrash(&w.records, record, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const crash = try trace.one("last_crash");
    try std.testing.expectEqualStrings("refresh failed for [redacted]", try testString(crash, "message"));
    const shown = try testObject(try trace.nth("last_crash_record", 1), "record");
    try std.testing.expectEqualStrings("refresh failed for [redacted]", try testString(shown, "message"));
}

test "trace last crash record names the time of the crash it includes" {
    var buf: [8192]u8 = undefined;
    const timed = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", 1_700_000_000_123, "panic", "boom");
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, timed, crash_test_now_ms);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_123), w.records.included_crash.?.at_ms);

    const none = try TestWriter.create();
    defer none.destroy();
    try writeLastCrash(&none.records, null, crash_test_now_ms);
    try std.testing.expect(none.records.included_crash == null);

    // A crash saved without a usable time is not shown: its status says so.
    const untimed = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", -5, "panic", "no clock");
    const no_time = try TestWriter.create();
    defer no_time.destroy();
    try writeLastCrash(&no_time.records, untimed, crash_test_now_ms);
    try std.testing.expect(no_time.records.included_crash == null);
}

test "trace last crash read refuses a FIFO and reads a regular file" {
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fifo = try std.Io.Dir.path.join(a, &.{ dir, "fifo-crash.jsonl" });
    const fifo_z = try a.allocSentinel(u8, fifo.len, 0);
    @memcpy(fifo_z, fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo_z, 0o600));
    const blocked = try TestWriter.create();
    defer blocked.destroy();
    try writeLastCrashRead(&blocked.records, readLastCrashReportAt(a, fifo), crash_test_now_ms);
    var blocked_trace = try blocked.trace();
    defer blocked_trace.deinit();
    try std.testing.expectEqualStrings("unreadable", try testString(try blocked_trace.one("last_crash"), "status"));

    var buf: [8192]u8 = undefined;
    const record = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", 1_700_000_000_123, "panic", "boom");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "normal-crash.jsonl", .data = record });
    const normal = try std.Io.Dir.path.join(a, &.{ dir, "normal-crash.jsonl" });
    const recorded = try TestWriter.create();
    defer recorded.destroy();
    try writeLastCrashRead(&recorded.records, readLastCrashReportAt(a, normal), crash_test_now_ms);
    var recorded_trace = try recorded.trace();
    defer recorded_trace.deinit();
    try std.testing.expectEqualStrings("recorded", try testString(try recorded_trace.one("last_crash"), "status"));
}

fn failTempSyncWithNoSpace(_: ?*anyopaque, _: std.Io.File) anyerror!void {
    return error.NoSpaceLeft;
}

test "trace crash save returns the cause of a failure before the rename" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try std.testing.expectError(
        error.NoSpaceLeft,
        replaceCrashReport(std.testing.allocator, &dir, "report\n", .{ .sync_file = failTempSyncWithNoSpace }),
    );
}

fn failDirSyncAfterRename(_: ?*anyopaque, _: std.Io.Dir) anyerror!void {
    return error.InjectedSyncFailure;
}

test "trace crash save counts a report the disk did not sync as saved" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    const synced = try replaceCrashReport(std.testing.allocator, &dir, "report\n", .{ .sync_dir = failDirSyncAfterRename });
    try std.testing.expect(!synced);
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, "last-crash.jsonl", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("report\n", bytes);
}

test "trace crash save names the fx folder when it is a link" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "elsewhere");
    try tmp.dir.symLink(std.testing.io, "elsewhere", ".fx", .{});
    var parent = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer parent.close();
    try std.testing.expectError(error.CrashRootUnsafe, openCrashFolder(&parent, ".fx", error.CrashRootUnsafe));
}

test "trace crash save names the report file when it is a link" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(std.testing.io, "missing", "last-crash.jsonl", .{});
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try std.testing.expectError(
        error.CrashReportFileUnsafe,
        replaceCrashReport(std.testing.allocator, &dir, "report\n", .{}),
    );
}

test "trace time to the minute reads as a UTC clock time" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("2026-11-18 01:42 UTC", try formatUtcMinute(&buf, 1_794_966_120_000));
    try std.testing.expectEqualStrings("2023-11-14 22:13 UTC", try formatUtcMinute(&buf, 1_700_000_000_123));
}

test "trace last crash record shows a crash one hour old" {
    var buf: [8192]u8 = undefined;
    const crash_at = crash_test_now_ms - 60 * 60 * 1000;
    const record = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", crash_at, "panic", "boom");
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, record, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const crash = try trace.one("last_crash");
    try std.testing.expectEqualStrings("recorded", try testString(crash, "status"));
    try std.testing.expectEqual(@as(usize, 2), trace.count("last_crash_record"));
    try std.testing.expectEqual(crash_at, w.records.included_crash.?.at_ms);
}

test "trace last crash record leaves out a crash 25 hours old and its records" {
    var buf: [8192]u8 = undefined;
    const crash_at = crash_test_now_ms - 25 * 60 * 60 * 1000;
    const record = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", crash_at, "panic", "boom");
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, record, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const crash = try trace.one("last_crash");
    try std.testing.expectEqualStrings("stale", try testString(crash, "status"));
    try std.testing.expectEqual(crash_at, try testInt(crash, "at_ms"));
    try expectAbsent(crash, "error");
    try expectAbsent(crash, "message");
    try std.testing.expectEqual(@as(usize, 0), trace.count("last_crash_record"));
    try std.testing.expect(w.records.included_crash == null);
}

test "trace last crash record names an undated crash as undated" {
    var buf: [8192]u8 = undefined;
    const record = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", -5, "panic", "no clock");
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, record, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const crash = try trace.one("last_crash");
    try std.testing.expectEqualStrings("undated", try testString(crash, "status"));
    try expectAbsent(crash, "at");
    try expectAbsent(crash, "message");
    try std.testing.expectEqual(@as(usize, 0), trace.count("last_crash_record"));
    try std.testing.expect(w.records.included_crash == null);
}

test "trace last crash record leaves out a crash ten minutes in the future" {
    var buf: [8192]u8 = undefined;
    const crash_at = crash_test_now_ms + 10 * 60 * 1000;
    const record = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", crash_at, "panic", "boom");
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, record, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const crash = try trace.one("last_crash");
    try std.testing.expectEqualStrings("future", try testString(crash, "status"));
    try std.testing.expectEqual(crash_at, try testInt(crash, "at_ms"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("last_crash_record"));
    try std.testing.expect(w.records.included_crash == null);
}

test "trace last crash record window is 24 hours back and 5 minutes ahead" {
    const cases = [_]struct { at_ms: i64, status: []const u8 }{
        .{ .at_ms = crash_test_now_ms - 24 * 60 * 60 * 1000, .status = "recorded" },
        .{ .at_ms = crash_test_now_ms - 24 * 60 * 60 * 1000 - 1, .status = "stale" },
        .{ .at_ms = crash_test_now_ms + 5 * 60 * 1000, .status = "recorded" },
        .{ .at_ms = crash_test_now_ms + 5 * 60 * 1000 + 1, .status = "future" },
    };
    for (cases) |case| {
        var buf: [8192]u8 = undefined;
        const record = crash_panic.formatRecord(&buf, "9.9.9", "abc1234", case.at_ms, "panic", "boom");
        const w = try TestWriter.create();
        defer w.destroy();
        try writeLastCrash(&w.records, record, crash_test_now_ms);
        var trace = try w.trace();
        defer trace.deinit();
        try std.testing.expectEqualStrings(case.status, try testString(try trace.one("last_crash"), "status"));
    }
}

test "trace last crash record is undated when the crash line has no at_ms" {
    const fatal = "{\"type\":\"fatal_error\",\"error\":\"panic\",\"message\":\"boom\"}\n";
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrash(&w.records, crash_test_header ++ fatal, crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("undated", try testString(try trace.one("last_crash"), "status"));
    try std.testing.expect(w.records.included_crash == null);
}

test "trace last crash read reports a file over the cap as too_large" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const big = try std.testing.allocator.alloc(u8, last_crash_max_bytes + 1);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big-crash.jsonl", .data = big });
    const path = try std.Io.Dir.path.join(a, &.{ dir, "big-crash.jsonl" });
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrashRead(&w.records, readLastCrashReportAt(a, path), crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("too_large", try testString(try trace.one("last_crash"), "status"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("last_crash_record"));
}

/// A record line that is `total` bytes long: `prefix`, then `x` padding, then the
/// closing `"}` and a newline.
fn testRecordLine(arena: std.mem.Allocator, prefix: []const u8, total: usize) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, prefix);
    const closing = "\"}\n";
    for (0..total -| (prefix.len + closing.len)) |_| try line.append(arena, 'x');
    try line.appendSlice(arena, closing);
    return line.items;
}

/// A crash report in the order `buildReport` writes it: the header, the fatal
/// error, the transcript summary, `entries` transcript entries of about
/// `entry_bytes` each, `extra` (one record line, or empty), the trace log, and
/// the end. The end's count is not checked by these tests.
fn testCrashReport(arena: std.mem.Allocator, entries: usize, entry_bytes: usize, extra: []const u8) ![]u8 {
    var report: std.ArrayList(u8) = .empty;
    try report.appendSlice(arena, crash_test_header);
    try report.appendSlice(arena, crash_test_fatal);
    try report.appendSlice(arena, try arena.print("{{\"type\":\"transcript\",\"entries\":{d},\"emitted\":{d}}}\n", .{ entries, entries }));
    for (0..entries) |index| {
        const prefix = try arena.print("{{\"type\":\"transcript_entry\",\"text\":\"e{d:0>4}", .{index});
        try report.appendSlice(arena, try testRecordLine(arena, prefix, entry_bytes));
    }
    try report.appendSlice(arena, extra);
    try report.appendSlice(arena, "{\"type\":\"trace_log\",\"path\":\"/tmp/fx.log\",\"bytes\":40,\"older_lines_cut\":false,\"lines\":2}\n");
    try report.appendSlice(arena, "{\"type\":\"trace_log_line\",\"text\":\"first\"}\n");
    try report.appendSlice(arena, "{\"type\":\"trace_log_line\",\"text\":\"second\"}\n");
    try report.appendSlice(arena, "{\"type\":\"end\",\"records\":0}\n");
    return report.items;
}

test "trace last crash read takes a file of exactly the cap, the most a crash report holds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
    const full = try a.alloc(u8, last_crash_max_bytes);
    @memset(full, 'x');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "full-crash.jsonl", .data = full });
    switch (readLastCrashReportAt(a, try std.Io.Dir.path.join(a, &.{ dir, "full-crash.jsonl" }))) {
        .bytes => |bytes| try std.testing.expectEqual(last_crash_max_bytes, bytes.len),
        else => return error.TestExpectedBytes,
    }
}

test "crash report cap returns a report under the limit unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try testCrashReport(arena.allocator(), 3, 100, "");
    const capped = try capCrashReportBytes(std.testing.allocator, report, report.len + 1);
    defer std.testing.allocator.free(capped);
    try std.testing.expectEqualStrings(report, capped);
    try std.testing.expect(std.mem.find(u8, capped, "crash_report_truncated") == null);
}

test "crash report cap returns a report of exactly the limit unchanged, and cuts one byte more" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try testCrashReport(arena.allocator(), 3, 100, "");
    const kept = try capCrashReportBytes(std.testing.allocator, report, report.len);
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings(report, kept);
    const capped = try capCrashReportBytes(std.testing.allocator, report, report.len - 1);
    defer std.testing.allocator.free(capped);
    try std.testing.expect(capped.len < report.len);
    try std.testing.expect(std.mem.find(u8, capped, "crash_report_truncated") != null);
}

test "crash report cap drops the oldest transcript records and keeps the newest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const report = try testCrashReport(a, 40, 200, "");
    const capped = try capCrashReportBytes(std.testing.allocator, report, 4096);
    defer std.testing.allocator.free(capped);
    try std.testing.expect(capped.len < 4096);

    var trace = try TestTrace.parse(capped);
    defer trace.deinit();
    const kept = trace.count("transcript_entry");
    try std.testing.expect(kept > 0 and kept < 40);
    // The summary is the first transcript record, so it goes with the oldest entries.
    try std.testing.expectEqual(@as(usize, 0), trace.count("transcript"));
    for (0..kept) |index| {
        const want = try a.print("e{d:0>4}", .{40 - kept + index});
        try expectStartsWith(try testString(try trace.nth("transcript_entry", index), "text"), want);
    }

    const notice = try trace.one("crash_report_truncated");
    try std.testing.expectEqual(@as(i64, 4096), try testInt(notice, "limit_bytes"));
    try std.testing.expectEqual(@as(i64, @intCast(report.len)), try testInt(notice, "original_bytes"));
    // The summary and the 40 - kept oldest entries.
    try std.testing.expectEqual(@as(i64, @intCast(41 - kept)), try testInt(notice, "dropped_transcript_records"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(notice, "dropped_other_records"));
    try std.testing.expectEqualStrings("fx_trace", try testString(trace.records[0], "type"));
    _ = try trace.one("fatal_error");
    try std.testing.expectEqual(@as(usize, 1), trace.count("trace_log"));
    try std.testing.expectEqualStrings("crash_report_truncated", try testString(trace.records[trace.records.len - 2], "type"));
    try std.testing.expectEqualStrings("end", try testString(trace.records[trace.records.len - 1], "type"));
}

test "crash report cap drops the trace log and other records once transcript records are not enough" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const extra = try testRecordLine(a, "{\"type\":\"renderer_event\",\"detail\":\"", 3000);
    const report = try testCrashReport(a, 3, 100, extra);
    const capped = try capCrashReportBytes(std.testing.allocator, report, 1024);
    defer std.testing.allocator.free(capped);
    try std.testing.expect(capped.len < 1024);

    var trace = try TestTrace.parse(capped);
    defer trace.deinit();
    const notice = try trace.one("crash_report_truncated");
    // The summary and the three entries; then the three trace log records and the renderer event.
    try std.testing.expectEqual(@as(i64, 4), try testInt(notice, "dropped_transcript_records"));
    try std.testing.expectEqual(@as(i64, 4), try testInt(notice, "dropped_other_records"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("renderer_event"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("trace_log"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("trace_log_line"));
    try std.testing.expectEqualStrings("fx_trace", try testString(trace.records[0], "type"));
    _ = try trace.one("fatal_error");
    _ = try trace.one("end");
}

test "crash report cap keeps a crash that /trace reads back, where the full report is too long" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const limit: usize = 4096;
    const report = try testCrashReport(a, 40, 200, "");
    const capped = try capCrashReportBytes(a, report, limit);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "full-crash.jsonl", .data = report });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "capped-crash.jsonl", .data = capped });
    const full_path = try std.Io.Dir.path.join(a, &.{ dir, "full-crash.jsonl" });
    const capped_path = try std.Io.Dir.path.join(a, &.{ dir, "capped-crash.jsonl" });
    // The uncut report is over the limit, so `/trace` reads it as too_large.
    try std.testing.expectEqual(std.meta.Tag(io_mod.FileRead).too_large, std.meta.activeTag(readCrashReportWithin(a, full_path, limit)));

    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastCrashRead(&w.records, readCrashReportWithin(a, capped_path, limit), crash_test_now_ms);
    var trace = try w.trace();
    defer trace.deinit();
    const crash = try trace.one("last_crash");
    try std.testing.expectEqualStrings("recorded", try testString(crash, "status"));
    try std.testing.expectEqualStrings("InvalidTranscriptTransition", try testString(crash, "error"));
    try std.testing.expectEqualStrings("invalid transcript transition", try testString(crash, "message"));

    var truncated: ?std.json.ObjectMap = null;
    for (0..trace.count("last_crash_record")) |index| {
        const embedded = try testObject(try trace.nth("last_crash_record", index), "record");
        if (std.mem.eql(u8, try testString(embedded, "type"), "crash_report_truncated")) truncated = embedded;
    }
    const notice = truncated orelse return error.TestRecordMissing;
    try std.testing.expectEqual(@as(i64, limit), try testInt(notice, "limit_bytes"));
    try std.testing.expectEqual(@as(i64, @intCast(report.len)), try testInt(notice, "original_bytes"));
    try std.testing.expect((try testInt(notice, "dropped_transcript_records")) > 0);
}

test "crash report cap keeps only the header when the limit is too small for the fatal error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try testCrashReport(arena.allocator(), 3, 100, "");
    const capped = try capCrashReportBytes(std.testing.allocator, report, 256);
    defer std.testing.allocator.free(capped);
    try std.testing.expect(capped.len <= 256);

    var trace = try TestTrace.parse(capped);
    defer trace.deinit();
    try std.testing.expectEqual(@as(usize, 1), trace.records.len);
    try std.testing.expectEqualStrings("fx_trace", try testString(trace.records[0], "type"));
}

test "crash report cap holds the limit and valid JSONL at every limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try testCrashReport(arena.allocator(), 6, 120, "");
    // A limit of 0 has no output that fits, so the sweep starts at 1.
    var limit: usize = 1;
    while (limit <= report.len + 1) : (limit += 1) {
        const capped = try capCrashReportBytes(std.testing.allocator, report, limit);
        defer std.testing.allocator.free(capped);
        try std.testing.expect(capped.len <= limit);
        var trace = try TestTrace.parse(capped);
        defer trace.deinit();
    }
}

test "trace log read refuses a FIFO at its path and writes no trace log" {
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fifo = try std.Io.Dir.path.join(a, &.{ dir, "trace.log" });
    const fifo_z = try a.allocSentinel(u8, fifo.len, 0);
    @memcpy(fifo_z, fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo_z, 0o600));
    const w = try TestWriter.create();
    defer w.destroy();
    try writeTraceLog(&w.records, fifo);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(usize, 0), trace.count("trace_log"));
}

test "trace times leave out unknown values" {
    const w = try TestWriter.create();
    defer w.destroy();
    try w.records.begin("times");
    try w.records.time("zero", 0);
    try w.records.time("negative", -5);
    try w.records.time("at", 1);
    try w.records.time("last", 253_402_300_799_999);
    try w.records.time("year_10000", 253_402_300_800_000);
    try w.records.time("far", 9_000_000_000_000_000_000);
    try w.records.time("max", std.math.maxInt(i64));
    try w.records.end();
    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.one("times");
    try expectAbsent(record, "zero");
    try expectAbsent(record, "zero_ms");
    try expectAbsent(record, "negative");
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.001Z", try testString(record, "at"));
    try std.testing.expectEqualStrings("9999-12-31T23:59:59.999Z", try testString(record, "last"));
    inline for (.{ "year_10000", "far", "max" }) |name| {
        try expectAbsent(record, name);
        try expectAbsent(record, name ++ "_ms");
    }
}

test "trace process memory reads ps output and keeps other shapes as lines" {
    const parsed = parsePsMemory("  PID  PPID    RSS      VSZ     ELAPSED STAT\n 4242     1  12345 4123456       01:02 S+").?;
    try std.testing.expectEqual(@as(i64, 4242), parsed.pid);
    try std.testing.expectEqual(@as(i64, 1), parsed.ppid);
    try std.testing.expectEqual(@as(u64, 12345), parsed.rss_kib);
    try std.testing.expectEqual(@as(u64, 4123456), parsed.vsz_kib);
    try std.testing.expectEqualStrings("01:02", parsed.elapsed);
    try std.testing.expectEqualStrings("S+", parsed.stat);
    try std.testing.expect(parsePsMemory("PID PPID RSS VSZ ELAPSED STAT\n1 2 x 4 01:02 S") == null);
    try std.testing.expect(parsePsMemory("PID PPID RSS VSZ ELAPSED\n1 2 3 4 01:02") == null);

    const w = try TestWriter.create();
    defer w.destroy();
    try w.records.begin("current_state");
    try w.records.beginObject("process");
    try writeProcessMemory(&w.records, "  UID PID\n  501 4242\n");
    try w.records.endObject();
    try w.records.end();
    var trace = try w.trace();
    defer trace.deinit();
    const process = try testObject(try trace.one("current_state"), "process");
    const lines = process.get("memory_lines").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("UID PID", lines[0].string);
    try expectAbsent(process, "memory");
}

/// The `process` object `writeProcess` writes on its own, parsed in `w`'s arena.
fn testProcessObject(w: *TestWriter, how: Fill) !std.json.ObjectMap {
    try writeProcess(&w.records, how);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, w.arena.allocator(), w.out.written(), .{});
    return parsed.object;
}

test "trace crash report marks process memory as unavailable instead of running ps" {
    const w = try TestWriter.create();
    defer w.destroy();
    const process = try testProcessObject(w, .crash_report);
    _ = try testInt(process, "pid");
    const memory = try testObject(process, "memory");
    try std.testing.expectEqualStrings("unavailable", try testString(memory, "status"));
    try expectAbsent(memory, "pid");
}

test "a trace job's process memory runs ps" {
    const w = try TestWriter.create();
    defer w.destroy();
    var cancel: std.atomic.Value(bool) = .init(false);
    const process = try testProcessObject(w, .{ .run_children = &cancel });
    _ = try testInt(process, "pid");
    if (process.get("memory")) |memory| try std.testing.expect(memory != .string);
}

test "trace renderer events are available without opt-in file logging" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    debug_trace.shutdown();
    diagnostics.recordRenderEvent(.transition, "release_past_finality history={d} releasable={d}", .{ 21, 20 });
    diagnostics.recordRenderEvent(.commit, "token AI_GATEWAY_API_KEY=abcdefghijklmnop", .{});
    const w = try TestWriter.create();
    defer w.destroy();
    try writeRendererEvents(&w.records);
    const active_log = try debug_trace.activeLogPathAlloc(std.testing.allocator);
    defer if (active_log) |path| std.testing.allocator.free(path);
    try std.testing.expect(active_log == null);

    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("renderer_events");
    try std.testing.expectEqual(@as(i64, 2), try testInt(summary, "retained"));
    try std.testing.expectEqual(@as(i64, diagnostics.render_ring_capacity), try testInt(summary, "capacity"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "overwritten_before"));
    const first = try trace.nth("renderer_event", 0);
    try std.testing.expectEqual(@as(i64, 1), try testInt(first, "sequence"));
    try std.testing.expectEqualStrings("transition", try testString(first, "kind"));
    try std.testing.expectEqualStrings("release_past_finality history=21 releasable=20", try testString(first, "detail"));
    try std.testing.expect(!try testBool(first, "truncated"));
    try std.testing.expect((try testString(first, "at")).len > 0);
    const second = try trace.nth("renderer_event", 1);
    try std.testing.expectEqualStrings("token AI_GATEWAY_API_KEY=[redacted]", try testString(second, "detail"));
}

test "trace renderer events report what the full ring dropped" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    for (0..diagnostics.render_ring_capacity + 1) |index| {
        diagnostics.recordRenderEvent(.redraw, "index={d}", .{index});
    }
    const w = try TestWriter.create();
    defer w.destroy();
    try writeRendererEvents(&w.records);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("renderer_events");
    try std.testing.expectEqual(@as(i64, diagnostics.render_ring_capacity), try testInt(summary, "retained"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "overwritten_before"));
    try std.testing.expectEqual(diagnostics.render_ring_capacity, trace.count("renderer_event"));
    try std.testing.expectEqualStrings("index=1", try testString(try trace.nth("renderer_event", 0), "detail"));
}

const TestTranscriptEntry = @import("../../ui/transcript/runtime.zig").TranscriptEntry;
const worker_runtime = @import("../agent/worker_runtime.zig");

test "trace transcript keeps semantic table, code block, and thematic rule contents" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TestTranscriptEntry) = .empty;
    defer {
        for (entries.items) |*entry| entry.deinit(alloc);
        entries.deinit(alloc);
    }
    const table = try assistant_presentation.parseTablePayload(
        alloc,
        "| Name | Count |\n" ++
            "|------|------:|\n" ++
            "| api | 7 |\n",
    );
    try entries.append(alloc, .{ .assistant_table = .{ .id = 1, .table = table } });
    try entries.append(alloc, .{ .assistant_code_block = .{ .id = 2, .block = .{
        .language = try alloc.dupe(u8, "zig"),
        .code = try alloc.dupe(u8, "const value = 1;\n"),
    } } });
    try entries.append(alloc, .{ .assistant_thematic_rule = .{ .id = 3 } });

    const w = try TestWriter.create();
    defer w.destroy();
    var command_lines: CommandLines = .empty;
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, entries.items, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("transcript");
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "entries"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "emitted"));
    const table_entry = try trace.nth("transcript_entry", 0);
    try std.testing.expectEqualStrings("assistant_table", try testString(table_entry, "kind"));
    try std.testing.expect(std.mem.find(u8, try testString(table_entry, "text"), "api") != null);
    try std.testing.expect(std.mem.find(u8, try testString(table_entry, "text"), "[structured table]") == null);
    const code_entry = try trace.nth("transcript_entry", 1);
    try std.testing.expectEqualStrings("assistant_code_block", try testString(code_entry, "kind"));
    try std.testing.expect(std.mem.find(u8, try testString(code_entry, "text"), "const value = 1;") != null);
    const rule_entry = try trace.nth("transcript_entry", 2);
    try std.testing.expectEqualStrings("assistant_thematic_rule", try testString(rule_entry, "kind"));
    try std.testing.expectEqual(@as(usize, 60), std.mem.count(u8, try testString(rule_entry, "text"), "\xe2\x94\x80"));
}

test "trace transcript masks whole secrets in answered questions of any length" {
    // Both secrets are longer than a report row, so a wrap would split them.
    const api_key = "sk-ant-api03-" ++ text_utils.repeat("A", 70) ++ "LEAKED_API_TAIL_987654321";
    const answers = [_]types.QuestionAnswer{
        .{ .question = "Paste the staging API key?", .answer = api_key },
        .{
            .question = "How should the webhook authenticate?",
            .answer = "Please configure the staging webhook using Authorization: Bearer LEAKED_BEARER_SECRET_VALUE_987654",
        },
    };
    var entries = [_]TestTranscriptEntry{.{ .question_answers = .{ .id = 1, .answers = &answers } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var command_lines: CommandLines = .empty;
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    const entry = try trace.one("transcript_entry");
    try std.testing.expectEqualStrings("question_answers", try testString(entry, "kind"));
    const text = try testString(entry, "text");
    try std.testing.expect(std.mem.find(u8, text, "LEAKED") == null);
    try std.testing.expect(std.mem.find(u8, text, "Paste the staging API key?") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "[redacted]"));
}

test "trace masks a password that runs on after a line break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A shell line continuation, and a line break inside a quoted password,
    // keep the password going on the next line.
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena, &command_lines, 3, "mysql -uroot -pabcS3c\\");
    try putCommandLine(arena, &command_lines, 3, "retSuffixC prod");
    var entries = [_]TestTranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran mysql -uroot -pabcS3c\\\nretSuffixA prod" } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "Run:\nmysql -p\"ReplySecretLine1\nReplySecretLine2\" db\nML_DONE" } },
        .{ .raw_bytes = .{
            .id = 3,
            .created_at_ms = 1_700_000_000_000,
            .bytes = "│ mysql -uroot -pabcS3c\\\n│ retSuffixC prod",
            .class = .command_output,
        } },
    };
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    for (0..3) |index| {
        const text = try testString(try trace.nth("transcript_entry", index), "text");
        for ([_][]const u8{ "S3c", "retSuffix", "ReplySecret" }) |piece| {
            try std.testing.expect(std.mem.find(u8, text, piece) == null);
        }
    }
    try std.testing.expect(std.mem.find(u8, try testString(try trace.nth("transcript_entry", 1), "text"), "ML_DONE") != null);
}

test "trace keeps each line's own secret values beside a password that runs across lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The quoted password runs over three lines and holds a key's value of
    // its own, which a wrapped visible row can show a piece of.
    const key_value = "S3cretApiKeyValue12345";
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena, &command_lines, 2, "mysql -p\"abc");
    try putCommandLine(arena, &command_lines, 2, "API_KEY=" ++ key_value);
    try putCommandLine(arena, &command_lines, 2, "xyz\" db");
    var entries = [_]TestTranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "mysql -p\"abc\nAPI_KEY=" ++ key_value ++ "\nxyz\" db" } },
        .{ .raw_bytes = .{
            .id = 2,
            .created_at_ms = 1_700_000_000_000,
            .bytes = "│ mysql -p\"abc\n│ API_KEY=" ++ key_value ++ "\n│ xyz\" db",
            .class = .command_output,
        } },
    };
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var found = false;
    for (secrets.values.items) |value| {
        if (std.mem.eql(u8, value, key_value)) found = true;
    }
    try std.testing.expect(found);
}

test "trace masks a password whose context a piece of another value would hide" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `API_KEY=mysql` makes `mysql` a secret value, and a piece of it is the
    // client name that makes the first line's `-p` a password.
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena, &command_lines, 4, "mysql -p\"pw word");
    try putCommandLine(arena, &command_lines, 4, "API_KEY=mysql");
    try putCommandLine(arena, &command_lines, 4, "[x\" db");
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 4,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ mysql -p\"pw word\n│ API_KEY=mysql\n│ [x\" db",
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    const text = try testString(try trace.one("transcript_entry"), "text");
    try std.testing.expect(std.mem.find(u8, text, "pw word") == null);
    try std.testing.expect(std.mem.find(u8, text, "word") == null);
}

test "trace masks a JSON line's password after a line of plain text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The JSON line's member name is written with an escape, which only a
    // read of that line as JSON decodes.
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena, &command_lines, 2, "Here is the config:");
    try putCommandLine(arena, &command_lines, 2, "{\"\\u0070assword\":\"S3cretEscapedPwB\"}");
    var entries = [_]TestTranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "Here is the config:\n{\"\\u0070assword\":\"S3cretEscapedPwA\"}" } },
        .{ .raw_bytes = .{
            .id = 2,
            .created_at_ms = 1_700_000_000_000,
            .bytes = "│ Here is the config:\n│ {\"\\u0070assword\":\"S3cretEscapedPwB\"}",
            .class = .command_output,
        } },
    };
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    for (0..2) |index| {
        const text = try testString(try trace.nth("transcript_entry", index), "text");
        try std.testing.expect(std.mem.find(u8, text, "S3cretEscapedPw") == null);
        try std.testing.expect(std.mem.find(u8, text, "Here is the config:") != null);
    }
}

test "trace transcript masks a secret that a line break splits" {
    // The person typed a line break inside each secret, so no line holds one whole.
    const api_head = "sk-ant-api03-" ++ text_utils.repeat("A", 40);
    const api_tail = text_utils.repeat("B", 30) ++ "LEAKTAIL123";
    var typed = ("Here is the key " ++ api_head ++ "\n" ++ api_tail ++ " thanks").*;
    // The same secrets on a line of their own, after a line that ends in a word.
    var own_line = ("Here is my key\n" ++ api_head ++ "\n" ++ api_tail ++ " thanks").*;
    var entries = [_]TestTranscriptEntry{
        .{ .user_turn = .{ .id = 1, .turn = .{ .text = &typed } } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "Authorization: Bearer HEADPART1234567890\nLEAKBEARERTAIL987 done" } },
        .{ .user_turn = .{ .id = 3, .turn = .{ .text = &own_line } } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "Use this header\nBearer HEADPART1234567890\nLEAKBEARERTAIL987 done" } },
        // A notice draws its body's later lines indented.
        .{ .semantic_notice = .{
            .id = 5,
            .topic = "Key",
            .tone = .information,
            .body = "Saved key " ++ api_head ++ "\n" ++ api_tail ++ " ok",
            .visibility = .compact_and_full,
        } },
        // A secret that starts the line after a whole one keeps its prefix.
        .{ .raw_bytes = .{ .id = 6, .bytes = "Two keys " ++ api_head ++ "\n  Bearer LEAKADJBEARER444TOKEN ok" } },
        .{ .raw_bytes = .{ .id = 7, .bytes = "Two keys " ++ api_head ++ "\n  API_KEY='LEAKQUOTED888PASS' ok" } },
        .{ .raw_bytes = .{ .id = 8, .bytes = api_head ++ "\nBearer HEADPART1234567890\nLEAKCHAIN555 end" } },
        // A code block draws a rule before each line.
        .{ .assistant_code_block = .{ .id = 9, .block = .{
            .language = @constCast("sh"),
            .code = @constCast("token = " ++ api_head ++ "\n" ++ api_tail ++ "LEAKCODE\n"),
        } } },
        // A token longer than a kilobyte, as an OIDC token can be.
        .{ .raw_bytes = .{ .id = 10, .bytes = "Authorization: Bearer " ++ text_utils.repeat("J", 1100) ++ "\nLEAKLONGJWT333 ok" } },
    };
    const w = try TestWriter.create();
    defer w.destroy();
    var command_lines: CommandLines = .empty;
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    const user = try testString(try trace.nth("transcript_entry", 0), "text");
    try std.testing.expect(std.mem.find(u8, user, "LEAK") == null);
    try std.testing.expect(std.mem.find(u8, user, "BBBB") == null);
    try std.testing.expect(std.mem.find(u8, user, "Here is the key") != null);
    try std.testing.expect(std.mem.find(u8, user, " thanks") != null);
    const raw = try testString(try trace.nth("transcript_entry", 1), "text");
    try std.testing.expect(std.mem.find(u8, raw, "LEAK") == null);
    try std.testing.expect(std.mem.find(u8, raw, "HEADPART") == null);
    try std.testing.expect(std.mem.find(u8, raw, " done") != null);
    for ([_]usize{ 2, 3, 4 }) |index| {
        const own = try testString(try trace.nth("transcript_entry", index), "text");
        try std.testing.expect(std.mem.find(u8, own, "LEAK") == null);
        try std.testing.expect(std.mem.find(u8, own, "BBBB") == null);
        try std.testing.expect(std.mem.find(u8, own, "HEADPART") == null);
    }
    try std.testing.expect(std.mem.find(u8, try testString(try trace.nth("transcript_entry", 2), "text"), "Here is my key") != null);
    try expectNotIn(w.out.written(), "LEAK");
    try expectNotIn(w.out.written(), "BBBB");
    try expectNotIn(w.out.written(), "JJJJ");
    for ([_]usize{ 5, 6 }) |index| {
        const text = try testString(try trace.nth("transcript_entry", index), "text");
        try std.testing.expect(std.mem.find(u8, text, "Two keys") != null);
        try std.testing.expect(std.mem.find(u8, text, " ok") != null);
    }
}

test "trace transcript strips escapes, drops banner lines, masks secrets, and counts empty entries" {
    var entries = [_]TestTranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .created_at_ms = 1_700_000_000_000, .bytes = "\x1b[1mbold\x1b[0m line\r\n\n   \n\xe2\x96\x91\xe2\x96\x91 banner\n----\nexport AI_GATEWAY_API_KEY=abcdefghijklmnop\n" } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "\n  \n----\n" } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "" } },
    };
    const w = try TestWriter.create();
    defer w.destroy();
    var command_lines: CommandLines = .empty;
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("transcript");
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "entries"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "emitted"));
    const entry = try trace.one("transcript_entry");
    try std.testing.expectEqualStrings("raw", try testString(entry, "kind"));
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.000Z", try testString(entry, "at"));
    try std.testing.expectEqualStrings("bold line\nexport AI_GATEWAY_API_KEY=[redacted]", try testString(entry, "text"));
}

test "trace command output entry keeps its rows and masks the pieces of a wrapped secret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const token = "ghp_" ++ text_utils.repeat("A", 40);
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena_state.allocator(), &command_lines, 5, token);
    // The entry holds only the rows that fx wrapped the line into.
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 5,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ ghp_" ++ text_utils.repeat("A", 30) ++ "\n│ " ++ text_utils.repeat("A", 10) ++ " done",
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    const entry = try trace.one("transcript_entry");
    try std.testing.expectEqualStrings("│ [redacted]\n│ [redacted] done", try testString(entry, "text"));
    try std.testing.expectEqual(@as(usize, 1), secrets.values.items.len);
    try std.testing.expectEqualStrings(token, secrets.values.items[0]);
}

test "trace command output entry with rows and no kept line is written as redacted" {
    var command_lines: CommandLines = .empty;
    // The rows may hold a piece of a secret, and no block keeps the whole line.
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 6,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ ghp_" ++ text_utils.repeat("A", 30) ++ "\n│ " ++ text_utils.repeat("A", 10),
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("[redacted]", try testString(try trace.one("transcript_entry"), "text"));
}

test "trace command output entry with empty bytes writes no record and collects nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const token = "ghp_" ++ text_utils.repeat("A", 40);
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena_state.allocator(), &command_lines, 10, token);
    // fx shows nothing for this entry, so its line is not output and not read.
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 10,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "",
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(usize, 0), trace.count("transcript_entry"));
    try std.testing.expectEqual(@as(usize, 0), secrets.values.items.len);
}

/// `count` lines, each a fake `ghp_` token with its own digits, to fill a secret
/// set past a limit.
fn fakeTokenLines(arena: std.mem.Allocator, count: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |index| {
        try out.appendSlice(arena, try arena.print("ghp_{s}{d:0>4}\n", .{ text_utils.repeat("A", 32), index }));
    }
    return out.items;
}

test "trace command output entry keeps masking its rows when the shared secret values overflow" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var secrets: text_utils.SecretValues = .{};
    // Fill the shared set to its limit, so this entry's token overflows it. Only
    // the entry's own overflow redacts it: its own line still masks its rows.
    try secrets.collect(arena, try fakeTokenLines(arena, text_utils.SecretValues.max_values));
    const token = "ghp_" ++ text_utils.repeat("A", 40);
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena, &command_lines, 11, token);
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 11,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ ghp_" ++ text_utils.repeat("A", 30) ++ "\n│ " ++ text_utils.repeat("A", 10) ++ " done",
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("│ [redacted]\n│ [redacted] done", try testString(try trace.one("transcript_entry"), "text"));
    try std.testing.expect(secrets.overflow);
    try std.testing.expect(!masking.logged.contains(.own_values_overflow));
}

test "trace command output entry is written as redacted when its own line holds too many secrets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena, &command_lines, 14, try fakeTokenLines(arena, text_utils.SecretValues.max_values + 1));
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 14,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ ghp_" ++ text_utils.repeat("A", 30) ++ "\n│ " ++ text_utils.repeat("A", 10) ++ " done",
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("[redacted]", try testString(try trace.one("transcript_entry"), "text"));
    try std.testing.expect(masking.logged.contains(.own_values_overflow));
}

test "trace command output entry shows no piece of a quoted password joined to the rest of its word" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A shell joins the quoted part and the text after it into one word, so
    // the value holds a quote. The second row starts with the quoted part's
    // tail, the quote, and the rest of the word, which match no edge of it.
    const line = "psql --password \"S3cretPre\"FixSuf9 -h db.example -U app";
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena, &command_lines, 16, line);
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 16,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ psql --password \"S3\n│ cretPre\"FixSuf9 -h db.example\n│ -U app",
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    const text = try testString(try trace.one("transcript_entry"), "text");
    try std.testing.expect(std.mem.find(u8, text, "cretPre") == null);
    try std.testing.expect(std.mem.find(u8, text, "FixSuf9") == null);
    try std.testing.expect(secrets.inexact);
}

test "trace command output entry shows no piece of a quoted password longer than the closing-quote search" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The closing quote is past the bound that masking looks for it in, so the
    // value it reads runs on into the arguments after the password.
    const head = "S3cret" ++ text_utils.repeat("q", 600);
    const tail = text_utils.repeat("w", 494) ++ "PwTail9z";
    const line = "psql --password \"" ++ head ++ tail ++ "\" -h db.example -U app";
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena, &command_lines, 15, line);
    // The second row holds the password's tail and the arguments after it,
    // and the line goes on in the third row.
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 15,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ psql --password \"" ++ head ++ "\n│ " ++ tail ++ "\" -h db.example\n│ -U app",
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    const text = try testString(try trace.one("transcript_entry"), "text");
    try std.testing.expect(std.mem.find(u8, text, "PwTail9z") == null);
    try std.testing.expect(std.mem.find(u8, text, "qqqq") == null);
    try std.testing.expect(std.mem.find(u8, text, "wwww") == null);
    try std.testing.expect(masking.logged.contains(.own_values_inexact));
}

test "trace command output entry is written as redacted once the piece compare budget is spent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = "ghp_" ++ text_utils.repeat("A", 40);
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena, &command_lines, 15, token);
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 15,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ ghp_" ++ text_utils.repeat("A", 30) ++ "\n│ " ++ text_utils.repeat("A", 10) ++ " done",
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    // A budget of one byte cannot pay for the first row's comparisons.
    var masking: PieceMasking = .{ .budget = 1 };
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("[redacted]", try testString(try trace.one("transcript_entry"), "text"));
    try std.testing.expectEqual(@as(usize, 0), masking.budget);
    try std.testing.expect(masking.logged.contains(.budget_spent));
}

test "trace command output entry masks its rows with the values of every line it shows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = "ghp_" ++ text_utils.repeat("A", 40);
    const key = "sk-" ++ text_utils.repeat("B", 30);
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena, &command_lines, 16, token);
    try putCommandLine(arena, &command_lines, 16, key);
    // The token's rows come from its line, the key's from the second line.
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 16,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ ghp_" ++ text_utils.repeat("A", 30) ++ "\n│ " ++ text_utils.repeat("A", 10) ++ " │\n│ " ++ text_utils.repeat("B", 25) ++ " │",
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings(
        "│ [redacted]\n│ [redacted] │\n│ [redacted] │",
        try testString(try trace.one("transcript_entry"), "text"),
    );
    try std.testing.expectEqual(@as(usize, 2), secrets.values.items.len);
}

test "trace raw entry of another class keeps its own bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var command_lines: CommandLines = .empty;
    // A line with the same id must not replace the bytes of an entry of another class.
    try putCommandLine(arena_state.allocator(), &command_lines, 8, "other line");
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 8,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "plain status line",
        .class = .tool_status,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("plain status line", try testString(try trace.one("transcript_entry"), "text"));
}

test "trace command lines keep every line of an entry in order and skip lines without one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    // A fake notebook: `commandLines` takes any value with these fields.
    const Line = struct { text: []const u8, entry_id: ?u32 };
    const Block = struct { lines: struct { items: []const Line } };
    const Blocks = struct { items: []const Block };
    const Notebook = struct { command_output_blocks: Blocks, folded_command_blocks: Blocks };
    const shown = [_]Line{
        .{ .text = "first", .entry_id = 7 },
        .{ .text = "no entry", .entry_id = null },
        .{ .text = "second", .entry_id = 7 },
    };
    const folded = [_]Line{.{ .text = "folded", .entry_id = 9 }};
    const shown_blocks = [_]Block{.{ .lines = .{ .items = &shown } }};
    const folded_blocks = [_]Block{.{ .lines = .{ .items = &folded } }};
    const notebook: Notebook = .{
        .command_output_blocks = .{ .items = &shown_blocks },
        .folded_command_blocks = .{ .items = &folded_blocks },
    };
    const lines = try commandLines(arena_state.allocator(), notebook);
    try std.testing.expectEqual(@as(usize, 2), lines.count());
    const shown_lines = lines.get(7).?.items;
    try std.testing.expectEqual(@as(usize, 2), shown_lines.len);
    try std.testing.expectEqualStrings("first", shown_lines[0]);
    try std.testing.expectEqualStrings("second", shown_lines[1]);
    try std.testing.expectEqualStrings("folded", lines.get(9).?.items[0]);
}

test "trace command output rows mask a secret whose line has escape codes around it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const value = "Bearer " ++ text_utils.repeat("B", 30);
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena_state.allocator(), &command_lines, 13, "\x1b[1m" ++ value ++ "\x1b[0m");
    // The rows hold the wrapped pieces of the value: its first word, then its tail.
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 13,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ Bearer\n│ " ++ text_utils.repeat("B", 30),
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    // `Bearer` is a public prefix, so its row keeps it; the token's row is masked.
    try std.testing.expectEqualStrings("│ Bearer\n│ [redacted]", try testString(try trace.one("transcript_entry"), "text"));
    try std.testing.expectEqual(@as(usize, 2), secrets.values.items.len);
    try std.testing.expectEqualStrings(value, secrets.values.items[0]);
    try std.testing.expectEqualStrings(text_utils.repeat("B", 30), secrets.values.items[1]);
}

test "trace command output rows keep every redaction marker whole when a value starts like one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    // The value is collected from the whole line, as an assignment.
    const value = "ed" ++ text_utils.repeat("C", 30);
    var command_lines: CommandLines = .empty;
    try putCommandLine(arena_state.allocator(), &command_lines, 12, "API_KEY=" ++ value);
    var entries = [_]TestTranscriptEntry{.{ .raw_bytes = .{
        .id = 12,
        .created_at_ms = 1_700_000_000_000,
        .bytes = "│ x ghp_" ++ text_utils.repeat("A", 40) ++ " ed" ++ "CCCC\n│ ghp_" ++ text_utils.repeat("A", 40),
        .class = .command_output,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, &entries, &command_lines, &secrets, &masking));
    var trace = try w.trace();
    defer trace.deinit();
    const text = try testString(try trace.one("transcript_entry"), "text");
    try std.testing.expect(std.mem.find(u8, text, "[redact[") == null);
    try std.testing.expectEqualStrings("│ x [redacted] [redacted]\n│ [redacted]", text);
}

// A narrow table cell shows only the column minimum of a token per row, so the piece rule must reach that size.
test "trace cell piece length reaches the narrowest table column" {
    try std.testing.expect(text_utils.min_secret_cell_piece_bytes <= transcript_blocks.table_min_column_width);
}

// A table's layout (boxed grid, borderless grid, or cards) depends on the
// screen width, so the rows are checked at every width up to 120 columns.
test "trace masks every piece of a secret that a table wraps, in every layout and width" {
    const alloc = std.testing.allocator;
    const random = "K3M8Q2W7Z5V1R6T4Y9U0P8L3J5H2G7F4D1S6";
    const token = "ghp_" ++ random;
    const sources = [_][]const u8{
        "| Service | Token | Region |\n|---|---|---|\n| staging-api-v1-alpha-beta | " ++ token ++ " | us-east-1-prod-az1-blue |\n",
        "| Token | Region |\n|---|---|\n| " ++ token ++ " | us-east-1-prod-alpha-beta |\n",
        "| Region | Token |\n|---|---|\n| us-east-1-prod-alpha-beta | " ++ token ++ " |\n",
        "| Token |\n|---|\n| " ++ token ++ " |\n",
        "| Rank | Sev | Service | Token | Notes |\n|---|---|---|---|---|\n| 1 | P0 | staging-api | " ++ token ++ " | rotate after the incident review |\n",
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each masked row that still shows four bytes of the token, with its width.
    var shown: std.ArrayList(u8) = .empty;
    for (sources) |source| {
        var table = try assistant_presentation.parseTablePayload(alloc, source);
        defer table.deinit(alloc);
        var secrets: text_utils.SecretValues = .{};
        try secrets.collect(arena, source);
        try std.testing.expectEqual(@as(usize, 1), secrets.values.items.len);
        for (3..121) |width| {
            const out = try transcript_blocks.renderTableForTranscript(alloc, table, @intCast(width));
            defer alloc.free(out);
            var rows = std.mem.splitScalar(u8, try stripAnsiEscapes(arena, out), '\n');
            while (rows.next()) |row| {
                const trimmed = std.mem.trimEnd(u8, row, " \t\r");
                var budget: usize = text_utils.max_piece_compare_bytes;
                const pieces = try text_utils.maskSecretPieces(arena, trimmed, secrets.values.items, &budget);
                const masked = try text_utils.maskSecretsCutShort(arena, pieces);
                for (0..random.len - 3) |at| {
                    if (std.mem.find(u8, masked, random[at..][0..4]) == null) continue;
                    try shown.print(arena, "{d}: {s}\n", .{ width, masked });
                    break;
                }
            }
        }
    }
    try std.testing.expectEqualStrings("", shown.items);
}

test "trace compaction records events without file tracing" {
    const compactor = @import("../compactor/compactor.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    const empty = try TestWriter.create();
    defer empty.destroy();
    try writeCompaction(&empty.records, 0);
    var empty_trace = try empty.trace();
    defer empty_trace.deinit();
    const none = try empty_trace.one("compaction");
    try std.testing.expectEqual(@as(i64, 0), try testInt(none, "retained"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(none, "overwritten_before"));
    try std.testing.expectEqual(@as(usize, 0), empty_trace.count("compaction_event"));

    compactor.traceEvent(.{ .turn_id = 10, .step_id = 176 }, .decision, "decision=compact estimated_tokens={d}", .{279466});
    compactor.traceFailure(.{ .turn_id = 10 }, .retention_exhausted, "estimated_tokens={d} via exa_search", .{59000});

    const w = try TestWriter.create();
    defer w.destroy();
    try writeCompaction(&w.records, 0);
    try writeCompactionProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("compaction");
    try std.testing.expectEqual(@as(i64, 2), try testInt(summary, "retained"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "failed"));
    const decision = try trace.nth("compaction_event", 0);
    try std.testing.expectEqualStrings("decision", try testString(decision, "event"));
    try std.testing.expectEqual(@as(i64, 10), try testInt(decision, "turn_id"));
    try std.testing.expectEqual(@as(i64, 176), try testInt(decision, "step_id"));
    try std.testing.expect(!try testBool(decision, "failed"));
    try std.testing.expectEqualStrings("decision=compact estimated_tokens=279466", try testString(decision, "detail"));
    const failure = try trace.nth("compaction_event", 1);
    try std.testing.expectEqualStrings("retention_exhausted", try testString(failure, "event"));
    try std.testing.expect(try testBool(failure, "failed"));
    try expectAbsent(failure, "step_id");
    try std.testing.expectEqualStrings("estimated_tokens=59000 via web_search", try testString(failure, "detail"));
    const problem = try trace.one("problem");
    try std.testing.expectEqualStrings("compaction", try testString(problem, "kind"));
    try std.testing.expectEqualStrings("retention_exhausted", try testString(problem, "event"));
    try std.testing.expectEqual(@as(i64, 10), try testInt(problem, "turn_id"));

    diagnostics.resetForTest();
    for (0..diagnostics.compaction_ring_capacity + 3) |index| {
        compactor.traceEvent(.{ .turn_id = 11 }, .decision, "decision=compact index={d}", .{index});
    }
    const wrapped = try TestWriter.create();
    defer wrapped.destroy();
    try writeCompaction(&wrapped.records, 0);
    var wrapped_trace = try wrapped.trace();
    defer wrapped_trace.deinit();
    try std.testing.expectEqual(@as(i64, 3), try testInt(try wrapped_trace.one("compaction"), "overwritten_before"));
    try std.testing.expectEqual(diagnostics.compaction_ring_capacity, wrapped_trace.count("compaction_event"));
}

test "trace compaction keeps a failure after later events fill the window" {
    const compactor = @import("../compactor/compactor.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    compactor.traceFailure(.{ .turn_id = 3 }, .summary_transport_failed, "err={s}", .{"ConnectionResetByPeer"});
    for (0..diagnostics.compaction_ring_capacity) |index| {
        compactor.traceEvent(.{ .turn_id = 4 }, .decision, "decision=compact index={d}", .{index});
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeCompaction(&w.records, 0);
    try writeCompactionProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();
    // The window has moved past the failure; the kept failures hold it.
    const summary = try trace.one("compaction");
    try std.testing.expectEqual(@as(i64, diagnostics.compaction_ring_capacity), try testInt(summary, "retained"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "failed"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "overwritten_before"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "kept_failures"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "session_failures"));
    for (0..trace.count("compaction_event")) |index| {
        try std.testing.expect(!try testBool(try trace.nth("compaction_event", index), "failed"));
    }
    const kept = try trace.one("failed_compaction_event");
    try std.testing.expectEqualStrings("summary_transport_failed", try testString(kept, "event"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(kept, "sequence"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(kept, "turn_id"));
    try std.testing.expect(try testBool(kept, "failed"));
    try std.testing.expectEqualStrings("err=ConnectionResetByPeer", try testString(kept, "detail"));
    try std.testing.expect(!try testBool(kept, "truncated"));
    const problem = try trace.one("problem");
    try std.testing.expectEqualStrings("compaction", try testString(problem, "kind"));
    try std.testing.expectEqualStrings("summary_transport_failed", try testString(problem, "event"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(problem, "turn_id"));
    try std.testing.expectEqualStrings("err=ConnectionResetByPeer", try testString(problem, "detail"));
}

test "trace failed compaction details keep whole characters past the ring's bound" {
    const compactor = @import("../compactor/compactor.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    // Two-byte characters past the ring's detail bound, so a byte cut lands
    // inside one for one of the two details.
    const detail = text_utils.repeat("\xc3\xa9", 300);
    compactor.traceFailure(.{ .turn_id = 2 }, .summary_incomplete, "{s}", .{detail});
    compactor.traceFailure(.{ .turn_id = 2 }, .summary_incomplete, "x{s}", .{detail});

    const w = try TestWriter.create();
    defer w.destroy();
    try writeCompaction(&w.records, 0);
    try writeCompactionProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();
    try expectNotIn(w.out.written(), "\\\\x");
    for ([_][]const u8{ "compaction_event", "failed_compaction_event", "problem" }) |record_type| {
        try std.testing.expectEqual(@as(usize, 2), trace.count(record_type));
        for (0..2) |index| {
            const record = try trace.nth(record_type, index);
            const kept = try testString(record, "detail");
            // Problems list the newest first.
            const with_x = (index == 1) != std.mem.eql(u8, record_type, "problem");
            const input: []const u8 = if (with_x) "x" ++ detail else detail;
            try std.testing.expect(kept.len < input.len);
            try std.testing.expect(std.mem.startsWith(u8, input, kept));
            // A whole-character prefix of "é..." is even, of "xé..." odd.
            try std.testing.expectEqual(@as(usize, @intFromBool(with_x)), kept.len % 2);
            if (!std.mem.eql(u8, record_type, "problem")) try std.testing.expect(try testBool(record, "truncated"));
        }
    }
}

test "trace sign-in records each lock wait and refresh, and keeps the failures as problems" {
    const sign_in_trace = @import("../auth/sign_in_trace.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    const empty = try TestWriter.create();
    defer empty.destroy();
    try writeSignIn(&empty.records);
    var empty_trace = try empty.trace();
    defer empty_trace.deinit();
    const none = try empty_trace.one("sign_in");
    try std.testing.expectEqual(@as(i64, 0), try testInt(none, "events"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(none, "kept_failures"));

    sign_in_trace.record(.lock_wait, false, "outcome=taken waited_ms={d}", .{4_200});
    sign_in_trace.record(.issuer, true, "outcome=failed step=token err={s} ms={d} login_deleted=false", .{ "Timeout", 15_000 });
    sign_in_trace.record(.refresh, true, "mode=if_needed outcome=failed step=issuer err={s} ms={d}", .{ "Timeout", 19_200 });
    sign_in_trace.record(.prompt, true, "outcome=waits_for_sign_in screen=subagent turn_id={d}", .{5});
    // Later events that succeed never push the failures out.
    for (0..diagnostics.sign_in_ring_capacity) |_| sign_in_trace.record(.lock_wait, false, "outcome=taken waited_ms={d}", .{0});

    const w = try TestWriter.create();
    defer w.destroy();
    try writeSignIn(&w.records);
    try writeSignInProblems(&w.records);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("sign_in");
    try std.testing.expectEqual(@as(i64, diagnostics.sign_in_ring_capacity), try testInt(summary, "events"));
    try std.testing.expectEqual(@as(i64, diagnostics.sign_in_ring_capacity + 4), try testInt(summary, "session_events"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "kept_failures"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "session_failures"));
    try std.testing.expectEqual(diagnostics.sign_in_ring_capacity, trace.count("sign_in_event"));

    try std.testing.expectEqual(@as(usize, 3), trace.count("failed_sign_in_event"));
    const issuer = try trace.nth("failed_sign_in_event", 0);
    try std.testing.expectEqualStrings("issuer", try testString(issuer, "event"));
    try std.testing.expect(try testBool(issuer, "failed"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(issuer, "sequence"));
    try std.testing.expectEqualStrings("outcome=failed step=token err=Timeout ms=15000 login_deleted=false", try testString(issuer, "detail"));

    // Problems list the newest failure first.
    try std.testing.expectEqual(@as(usize, sign_in_problems_shown), trace.count("problem"));
    const newest = try trace.nth("problem", 0);
    try std.testing.expectEqualStrings("sign_in", try testString(newest, "kind"));
    try std.testing.expectEqualStrings("prompt", try testString(newest, "event"));
    try std.testing.expectEqualStrings("outcome=waits_for_sign_in screen=subagent turn_id=5", try testString(newest, "detail"));
    try std.testing.expectEqualStrings("issuer", try testString(try trace.nth("problem", 2), "event"));
}

test "trace model catalog records events and its problems" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const StubApp = struct {};
    var stub: StubApp = .{};

    const empty = try TestWriter.create();
    defer empty.destroy();
    try writeModelCatalog(&empty.records, &stub);
    var empty_trace = try empty.trace();
    defer empty_trace.deinit();
    const none = try empty_trace.one("model_catalog");
    try std.testing.expectEqual(@as(i64, 0), try testInt(none, "events"));
    try expectAbsent(none, "cache");

    diagnostics.recordModelCatalogEvent(true, .load, "outcome=failed category={s} status={d}", .{ "transport", @as(u16, 503) });
    diagnostics.recordModelCatalogEvent(true, .lookup, "outcome=cache_failed model={s}", .{"moonshotai/kimi-k3"});
    diagnostics.recordModelCatalogEvent(false, .load, "outcome=ready entries={d}", .{41});
    diagnostics.recordModelCatalogEvent(true, .image_gate, "model={s} image_support=unknown err=ModelImageCapabilityUnavailable", .{"moonshotai/kimi-k3"});

    const w = try TestWriter.create();
    defer w.destroy();
    try writeModelCatalog(&w.records, &stub);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(i64, 4), try testInt(try trace.one("model_catalog"), "events"));
    const load = try trace.nth("model_catalog_event", 0);
    try std.testing.expectEqualStrings("load", try testString(load, "event"));
    try std.testing.expect(try testBool(load, "failed"));
    try std.testing.expectEqualStrings("outcome=failed category=transport status=503", try testString(load, "detail"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(load, "sequence"));
    const ready = try trace.nth("model_catalog_event", 2);
    try std.testing.expect(!try testBool(ready, "failed"));
    const gate = try trace.nth("model_catalog_event", 3);
    try std.testing.expectEqualStrings("image_gate", try testString(gate, "event"));
    try std.testing.expectEqualStrings("model=moonshotai/kimi-k3 image_support=unknown err=ModelImageCapabilityUnavailable", try testString(gate, "detail"));

    const problems = try TestWriter.create();
    defer problems.destroy();
    try writeModelCatalogProblems(&problems.records);
    try std.testing.expectEqual(@as(usize, 3), problems.records.count);
    var problem_trace = try problems.trace();
    defer problem_trace.deinit();
    const newest = try problem_trace.nth("problem", 0);
    try std.testing.expectEqualStrings("model_catalog", try testString(newest, "kind"));
    try std.testing.expectEqualStrings("image_gate", try testString(newest, "event"));
    try std.testing.expectEqualStrings("load", try testString(try problem_trace.nth("problem", 2), "event"));
    try expectNotIn(problems.out.written(), "outcome=ready");
}

test "trace model catalog records cache state and failure detail" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const CacheSnapshot = struct {
        state: []const u8,
        entries: usize,
        last_attempt_age_ms: ?i64,
        failure_category: ?[]const u8,
        failure_http_status: ?std.http.Status,
        failure_retryable: bool,
        anonymous_fallback: bool,
    };
    const CacheStub = struct {
        snapshot: CacheSnapshot,
        fn snapshotForTrace(self: *@This()) CacheSnapshot {
            return self.snapshot;
        }
    };
    const StubApp = struct { model_cache: CacheStub };

    var stub: StubApp = .{ .model_cache = .{ .snapshot = .{
        .state = "failed",
        .entries = 0,
        .last_attempt_age_ms = null,
        .failure_category = "transport",
        .failure_http_status = .service_unavailable,
        .failure_retryable = true,
        .anonymous_fallback = true,
    } } };
    const failed = try TestWriter.create();
    defer failed.destroy();
    try writeModelCatalog(&failed.records, &stub);
    var failed_trace = try failed.trace();
    defer failed_trace.deinit();
    const failed_cache = try testObject(try failed_trace.one("model_catalog"), "cache");
    try std.testing.expectEqualStrings("failed", try testString(failed_cache, "state"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(failed_cache, "entries"));
    try std.testing.expectEqualStrings("transport", try testString(failed_cache, "failure"));
    try std.testing.expect(try testBool(failed_cache, "retryable"));
    try std.testing.expectEqual(@as(i64, 503), try testInt(failed_cache, "http_status"));
    try std.testing.expect(try testBool(failed_cache, "anonymous_fallback"));
    try expectAbsent(failed_cache, "last_attempt_age_ms");

    stub.model_cache.snapshot = .{
        .state = "ready",
        .entries = 41,
        .last_attempt_age_ms = 12_500,
        .failure_category = null,
        .failure_http_status = null,
        .failure_retryable = false,
        .anonymous_fallback = false,
    };
    const ready = try TestWriter.create();
    defer ready.destroy();
    try writeModelCatalog(&ready.records, &stub);
    var ready_trace = try ready.trace();
    defer ready_trace.deinit();
    const ready_cache = try testObject(try ready_trace.one("model_catalog"), "cache");
    try std.testing.expectEqual(@as(i64, 41), try testInt(ready_cache, "entries"));
    try std.testing.expectEqual(@as(i64, 12_500), try testInt(ready_cache, "last_attempt_age_ms"));
    try expectAbsent(ready_cache, "failure");
    try expectAbsent(ready_cache, "retryable");
}

test "trace model catalog keeps a failed load after later events fill the window" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const StubApp = struct {};
    var stub: StubApp = .{};

    diagnostics.recordModelCatalogEvent(true, .load, "outcome=failed category={s} status={d}", .{ "transport", @as(u16, 503) });
    for (0..diagnostics.model_catalog_ring_capacity) |index| {
        diagnostics.recordModelCatalogEvent(false, .lookup, "outcome=missing_entry model=provider/model-{d}", .{index});
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeModelCatalog(&w.records, &stub);
    try writeModelCatalogProblems(&w.records);
    var trace = try w.trace();
    defer trace.deinit();
    // The window has moved past the failure; the kept failures hold it.
    const summary = try trace.one("model_catalog");
    try std.testing.expectEqual(@as(i64, diagnostics.model_catalog_ring_capacity), try testInt(summary, "events"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "kept_failures"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "session_failures"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(try trace.nth("model_catalog_event", 0), "sequence"));
    for (0..trace.count("model_catalog_event")) |index| {
        try std.testing.expect(!try testBool(try trace.nth("model_catalog_event", index), "failed"));
    }
    const kept = try trace.one("failed_model_catalog_event");
    try std.testing.expectEqual(@as(i64, 1), try testInt(kept, "sequence"));
    try std.testing.expectEqualStrings("load", try testString(kept, "event"));
    try std.testing.expect(try testBool(kept, "failed"));
    try std.testing.expectEqualStrings("outcome=failed category=transport status=503", try testString(kept, "detail"));
    try std.testing.expect(!try testBool(kept, "truncated"));
    const problem = try trace.one("problem");
    try std.testing.expectEqualStrings("model_catalog", try testString(problem, "kind"));
    try std.testing.expectEqualStrings("load", try testString(problem, "event"));
    try std.testing.expectEqualStrings("outcome=failed category=transport status=503", try testString(problem, "detail"));
}

test "a trace has its final name only once it is whole and published, and a private randomized jsonl path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var written = try writeTraceIn(alloc, dir, "{\"type\":\"end\",\"records\":0}\n");
    defer written.deinit(alloc);
    var second = try writeTraceIn(alloc, dir, "x\n");
    defer second.deinit(alloc);

    // Written, but not published: nothing is under the final name, so an fx that ends now leaves no trace there.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, written.final_path, .{}));
    try std.Io.Dir.cwd().access(std.testing.io, written.temp_path, .{});
    try publishTrace(&written);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, written.temp_path, .{}));
    discardTrace(&second);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, second.temp_path, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, second.final_path, .{}));

    try std.testing.expect(std.mem.find(u8, written.final_path, "fx-trace-") != null);
    try expectEndsWith(written.final_path, ".jsonl");
    try expectEndsWith(written.temp_path, ".jsonl.partial");
    try std.testing.expect(!std.mem.eql(u8, written.final_path, second.final_path));
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, written.final_path, .{});
    defer file.close(std.testing.io);
    const stat = try file.stat(std.testing.io);
    try std.testing.expectEqual(@as(u64, 27), stat.size);
    if (builtin.target.os.tag != .windows) {
        try std.testing.expectEqual(@as(std.posix.mode_t, 0), stat.permissions.toMode() & 0o077);
    }
}

/// Waits for the test's cancel, which is the only thing that ends the wait, then takes that cancel again and
/// discards `written` with it pending, as a job does when shutdown cancels its task during the write.
fn discardWhileCancelRequested(io: std.Io, written: *const WrittenTrace) error{Canceled}!void {
    var never_set: std.Io.Event = .unset;
    never_set.wait(io) catch |err| switch (err) {
        error.Canceled => {
            io.recancel();
            discardTrace(written);
            return io.checkCancel();
        },
    };
    unreachable; // nothing sets `never_set`
}

test "a trace that a cancelled job discards is removed, though the cancel is still pending" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var written = try writeTraceIn(alloc, dir, "{\"type\":\"end\",\"records\":0}\n");
    defer written.deinit(alloc);

    var task = try io.concurrent(discardWhileCancelRequested, .{ io, &written });
    // A task that has not started yet meets the cancel at its first wait, so the order of the two needs no help.
    try std.testing.expectError(error.Canceled, task.cancel(io));

    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, written.temp_path, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, written.final_path, .{}));
}

test "a trace removes the partial traces a closed fx left, and keeps new ones and other files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const names = [_][]const u8{ "fx-trace-old.jsonl.partial", "fx-trace-new.jsonl.partial", "fx-trace-old.jsonl", "other-old.jsonl.partial" };
    for (names) |name| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "{" });
    const old: std.Io.Timestamp = .{ .nanoseconds = @as(i96, io_mod.milliTimestamp() - stale_partial_trace_age_ms - 60_000) * std.time.ns_per_ms };
    for ([_][]const u8{ names[0], names[2], names[3] }) |name| {
        var file = try tmp.dir.openFile(std.testing.io, name, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.setTimestamps(std.testing.io, .{ .access_timestamp = .{ .new = old }, .modify_timestamp = .{ .new = old } });
    }

    var written = try writeTraceIn(alloc, dir, "{}\n");
    defer written.deinit(alloc);
    discardTrace(&written);

    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, names[0], .{}));
    for (names[1..]) |name| try tmp.dir.access(std.testing.io, name, .{});
}

test "trace auth state keeps missing and loaded status text" {
    const alloc = std.testing.allocator;
    const auth_runtime = @import("../auth/auth_runtime.zig");
    const credentials = @import("../auth/credentials.zig");
    io_mod.resetEnvironForTest();
    defer io_mod.resetEnvironForTest();
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", "/Users/example");
    io_mod.setEnvironMap(&env);

    var app = struct { auth: auth_runtime.Runtime = .{} }{};
    defer app.auth.deinit(alloc);

    const missing = try TestWriter.create();
    defer missing.destroy();
    try missing.records.begin("current_state");
    try writeAuthState(&missing.records, &app);
    try missing.records.end();
    try std.testing.expectEqualStrings(
        "{\"type\":\"current_state\",\"auth\":{\"source\":\"missing\",\"refreshable\":false,\"gateway_team\":\"unknown\",\"auth_mode\":\"standard\",\"login_storage\":\"none\"}}\n",
        missing.out.written(),
    );

    var credential = credentials.Credential{
        .token = try alloc.dupe(u8, "token"),
        .source = .fx_login,
    };
    defer credential.deinit(alloc);
    _ = app.auth.adoptCredential(alloc, &credential);
    const loaded = try TestWriter.create();
    defer loaded.destroy();
    try loaded.records.begin("current_state");
    try writeAuthState(&loaded.records, &app);
    try loaded.records.end();
    try std.testing.expectEqualStrings(
        "{\"type\":\"current_state\",\"auth\":{\"source\":\"fx login\",\"refreshable\":true,\"gateway_team\":\"unset\",\"auth_mode\":\"standard\",\"login_storage\":\"legacy\"}}\n",
        loaded.out.written(),
    );

    app.auth.routeBinding().clear();
    const keyed_token = try alloc.dupe(u8, "token-keyed");
    errdefer alloc.free(keyed_token);
    const keyed_account = try alloc.dupe(u8, "acct_example");
    errdefer alloc.free(keyed_account);
    const keyed_team = try alloc.dupe(u8, "team_example");
    var keyed_cred = credentials.Credential{
        .token = keyed_token,
        .source = .fx_login,
        .account_id = keyed_account,
        .team_id = keyed_team,
    };
    defer keyed_cred.deinit(alloc);
    _ = app.auth.adoptCredential(alloc, &keyed_cred);
    const keyed = try TestWriter.create();
    defer keyed.destroy();
    try keyed.records.begin("current_state");
    try writeAuthState(&keyed.records, &app);
    try keyed.records.end();
    try std.testing.expectEqualStrings(
        "{\"type\":\"current_state\",\"auth\":{\"source\":\"fx login\",\"refreshable\":true,\"gateway_team\":\"set\",\"auth_mode\":\"standard\",\"login_storage\":\"keyed\"}}\n",
        keyed.out.written(),
    );

    app.auth.auth_mode = .host_managed;
    const hosted = try TestWriter.create();
    defer hosted.destroy();
    try hosted.records.begin("current_state");
    try writeAuthState(&hosted.records, &app);
    try hosted.records.end();
    try std.testing.expectEqualStrings(
        "{\"type\":\"current_state\",\"auth\":{\"source\":\"host managed\",\"refreshable\":false,\"gateway_team\":\"set\",\"auth_mode\":\"host-managed\",\"login_storage\":\"none\"}}\n",
        hosted.out.written(),
    );
    try expectNotIn(hosted.out.written(), "token-keyed");
}

test "trace session title reports the retained generation outcome" {
    const alloc = std.testing.allocator;
    var app = struct {
        main_agent: struct {
            session_persistence: app_session_runtime.Persistence = .{},
            session_title: std.ArrayList(u8) = .empty,
        } = .{},
        session_title_generation: bool = true,

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    }{};
    defer app.agent().session_persistence.deinit(alloc);
    defer app.agent().session_title.deinit(alloc);

    const idle = try TestWriter.create();
    defer idle.destroy();
    try writeSessionTitle(&idle.records, &app);
    var idle_trace = try idle.trace();
    defer idle_trace.deinit();
    const idle_record = try idle_trace.one("session_title");
    try std.testing.expect(try testBool(idle_record, "setting"));
    try expectAbsent(idle_record, "title");
    try std.testing.expectEqualStrings("none", try testString(try testObject(idle_record, "generation"), "status"));

    const generation = &app.agent().session_persistence.title_generation;
    generation.last.status = .failed;
    generation.last.reason = .transport_error;
    generation.last.detail = "ConnectionRefused";
    generation.last.elapsed_ms = 15001;
    const model = "openai/gpt-5.6-luna";
    @memcpy(generation.last.model_buf[0..model.len], model);
    generation.last.model_len = model.len;
    const session_id = "abc123sess";
    @memcpy(generation.last.session_buf[0..session_id.len], session_id);
    generation.last.session_len = session_id.len;

    const failed = try TestWriter.create();
    defer failed.destroy();
    try writeSessionTitle(&failed.records, &app);
    try writeSessionTitleProblem(&failed.records, &app);
    var failed_trace = try failed.trace();
    defer failed_trace.deinit();
    const failed_generation = try testObject(try failed_trace.one("session_title"), "generation");
    try std.testing.expectEqualStrings("failed", try testString(failed_generation, "status"));
    try std.testing.expectEqualStrings("abc123sess", try testString(failed_generation, "session"));
    try std.testing.expectEqualStrings("openai/gpt-5.6-luna", try testString(failed_generation, "model"));
    try std.testing.expectEqualStrings("transport_error", try testString(failed_generation, "reason"));
    try std.testing.expectEqualStrings("ConnectionRefused", try testString(failed_generation, "detail"));
    try std.testing.expectEqual(@as(i64, 15001), try testInt(failed_generation, "elapsed_ms"));
    const problem = try failed_trace.one("problem");
    try std.testing.expectEqualStrings("session_title", try testString(problem, "kind"));
    try std.testing.expectEqualStrings("failed", try testString(problem, "status"));
    try std.testing.expectEqualStrings("transport_error", try testString(problem, "reason"));

    generation.last.status = .installed;
    generation.last.reason = null;
    generation.last.detail = "";
    try app.agent().session_title.appendSlice(alloc, "Fix renderer lag PASSWORD=abcdefghijklmnop");
    const installed = try TestWriter.create();
    defer installed.destroy();
    try writeSessionTitle(&installed.records, &app);
    try writeSessionTitleProblem(&installed.records, &app);
    var installed_trace = try installed.trace();
    defer installed_trace.deinit();
    const installed_record = try installed_trace.one("session_title");
    try std.testing.expectEqualStrings("Fix renderer lag PASSWORD=[redacted]", try testString(installed_record, "title"));
    try std.testing.expectEqualStrings("installed", try testString(try testObject(installed_record, "generation"), "status"));
    try std.testing.expectEqual(@as(usize, 0), installed_trace.count("problem"));
}

fn testSubagentTurn(subagent_id: u64, session_id: []const u8, outcome: []const u8, prompt: []const u8) diagnostics.SubagentTurn {
    var turn: diagnostics.SubagentTurn = .{ .subagent_id = subagent_id, .started_at_ms = 1_000 * @as(i64, @intCast(subagent_id)) };
    @memcpy(turn.session_id_buf[0..session_id.len], session_id);
    turn.session_id_len = @intCast(session_id.len);
    @memcpy(turn.model_buf[0.."openai/gpt-5".len], "openai/gpt-5");
    turn.model_len = "openai/gpt-5".len;
    @memcpy(turn.effort_buf[0.."high".len], "high");
    turn.effort_len = "high".len;
    // A longer prompt goes through the ring's own cut (`testRingTurn`).
    std.debug.assert(prompt.len <= turn.prompt_buf.len);
    @memcpy(turn.prompt_buf[0..prompt.len], prompt);
    turn.prompt_len = @intCast(prompt.len);
    turn.prompt_total_bytes = @intCast(prompt.len);
    if (outcome.len > 0) {
        @memcpy(turn.outcome_buf[0..outcome.len], outcome);
        turn.outcome_len = @intCast(outcome.len);
        turn.ended_at_ms = turn.started_at_ms + 25;
    }
    return turn;
}

/// Subagent turn 1 of `session_id` with `prompt`, as the turn ring keeps
/// it. Resets the trace's rings.
fn testRingTurn(session_id: []const u8, prompt: []const u8) diagnostics.SubagentTurn {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    diagnostics.recordSubagentTurnStart(.{
        .subagent_id = 1,
        .session_id = session_id,
        .model = "openai/gpt-5",
        .effort = "high",
        .prompt = prompt,
        .started_at_ms = 1_000,
    });
    var turns: [1]diagnostics.SubagentTurn = undefined;
    const kept = diagnostics.snapshotSubagentTurns(&turns);
    std.debug.assert(kept == 1);
    return turns[0];
}

fn testSubagentRow(id: []const u8, name: []const u8) app_agents_runtime.TraceRow {
    return .{
        .id = id,
        .name = name,
        .profile = "agent",
        .title = "",
        .state = "idle",
        .model = "openai/gpt-5",
        .effort = "high",
        .status = "",
        .host = null,
    };
}

test "trace subagents record says when no subagent ran" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeSubagentRecords(&w.records, .{});

    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(usize, 1), trace.records.len);
    const summary = try trace.one("subagents");
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "open"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "turns_retained"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "turns_total"));
    try expectAbsent(summary, "registry_error");
    try expectAbsent(summary, "unmatched_subagent_ids");
}

test "trace subagent records name each subagent with its registry state and turns" {
    const w = try TestWriter.create();
    defer w.destroy();
    const a = w.arena.allocator();
    const secret = "sk-live-0123456789abcdef0123456789";
    const registry = [_]subagent_tool_host.Runtime.TraceChild{
        .{ .id = try a.dupe(u8, "child-cards"), .phase = .idle, .last_outcome = .completed, .last_failure = &.{}, .closing = false },
        .{ .id = try a.dupe(u8, "child-ship"), .phase = .idle, .last_outcome = .failed, .last_failure = try a.dupe(u8, "model request failed:\nHTTP 400 token=" ++ secret), .closing = true },
    };
    var ship = testSubagentRow("child-ship", "ship");
    ship.state = "needs_you";
    ship.status = "\xe2\x9a\xa0 The provider rejected this request\n\xc2\xb7 press Esc";
    ship.effort = "";
    const rows = [_]app_agents_runtime.TraceRow{ testSubagentRow("child-cards", "cards"), ship, testSubagentRow("child-lost", "") };
    const turns = [_]diagnostics.SubagentTurn{
        testSubagentTurn(1, "child-cards", "completed", "check the card title"),
        testSubagentTurn(2, "child-ship", "failed", "pin the\navatar"),
        testSubagentTurn(3, "child-cards", "", "check it again"),
    };
    const calls = [_]diagnostics.ToolCallMetric{
        .{ .subagent_id = 1, .outcome = .command_failed },
        .{ .subagent_id = 3, .outcome = .succeeded },
        .{ .subagent_id = 0, .outcome = .tool_failed },
    };
    try writeSubagentRecords(&w.records, .{
        .rows = &rows,
        .registry = &registry,
        .registry_error = error.AccessDenied,
        .turns = &turns,
        .turns_total = 5,
        .calls = &calls,
    });
    try expectNotIn(w.out.written(), secret);

    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("subagents");
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "open"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "turns_retained"));
    try std.testing.expectEqual(@as(i64, 5), try testInt(summary, "turns_total"));
    try std.testing.expectEqualStrings("AccessDenied", try testString(summary, "registry_error"));
    try expectAbsent(summary, "unmatched_subagent_ids");
    // Each subagent comes with its turns, newest first.
    const order = [_][]const u8{ "subagents", "subagent", "subagent_turn", "subagent_turn", "subagent", "subagent_turn", "subagent" };
    try std.testing.expectEqual(order.len, trace.records.len);
    for (order, trace.records) |want, record| try std.testing.expectEqualStrings(want, try testString(record, "type"));

    const cards = try trace.nth("subagent", 0);
    try std.testing.expect(try testBool(cards, "open"));
    try std.testing.expectEqualStrings("cards", try testString(cards, "name"));
    try std.testing.expectEqualStrings("child-cards", try testString(cards, "session_id"));
    try std.testing.expectEqualStrings("agent", try testString(cards, "profile"));
    try std.testing.expectEqualStrings("idle", try testString(cards, "state"));
    try std.testing.expectEqualStrings("idle", try testString(cards, "activity"));
    try std.testing.expectEqualStrings("completed", try testString(cards, "last_outcome"));
    try expectAbsent(cards, "last_reason");
    try std.testing.expectEqualStrings("openai/gpt-5", try testString(cards, "model"));
    try std.testing.expectEqualStrings("high", try testString(cards, "effort"));
    try expectAbsent(cards, "title");
    try expectAbsent(cards, "status");
    try std.testing.expectEqualStrings("check it again", try testString(cards, "task"));
    try std.testing.expectEqual(@as(i64, 14), try testInt(cards, "task_bytes"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(cards, "turns_retained"));
    try expectAbsent(cards, "turns_omitted");
    const cards_calls = try testObject(cards, "tool_calls");
    try std.testing.expectEqual(@as(i64, 2), try testInt(cards_calls, "retained"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(cards_calls, "not_succeeded"));

    const running = try trace.nth("subagent_turn", 0);
    try std.testing.expectEqualStrings("child-cards", try testString(running, "session_id"));
    try std.testing.expectEqualStrings("subagent", try testString(running, "source"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(running, "subagent_id"));
    try std.testing.expectEqualStrings("running", try testString(running, "outcome"));
    try std.testing.expectEqualStrings("openai/gpt-5", try testString(running, "model"));
    try std.testing.expectEqualStrings("high", try testString(running, "effort"));
    try std.testing.expectEqualStrings("1970-01-01T00:00:03.000Z", try testString(running, "started_at"));
    try std.testing.expectEqual(@as(i64, 3_000), try testInt(running, "started_at_ms"));
    try expectAbsent(running, "duration_ms");
    const ended = try trace.nth("subagent_turn", 1);
    try std.testing.expectEqual(@as(i64, 1), try testInt(ended, "subagent_id"));
    try std.testing.expectEqualStrings("completed", try testString(ended, "outcome"));
    try std.testing.expectEqual(@as(i64, 25), try testInt(ended, "duration_ms"));

    // A closing subagent, its failure masked, and its status row.
    const ship_record = try trace.nth("subagent", 1);
    try std.testing.expectEqualStrings("needs_you", try testString(ship_record, "state"));
    try std.testing.expectEqualStrings("closing", try testString(ship_record, "activity"));
    try std.testing.expectEqualStrings("failed", try testString(ship_record, "last_outcome"));
    try expectStartsWith(try testString(ship_record, "last_reason"), "model request failed:\nHTTP 400 ");
    try expectAbsent(ship_record, "effort");
    try std.testing.expectEqualStrings(ship.status, try testString(ship_record, "status"));
    try std.testing.expectEqualStrings("pin the\navatar", try testString(ship_record, "task"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(try trace.nth("subagent_turn", 2), "subagent_id"));

    // A one-off with no registry entry and no retained turn.
    const lost = try trace.nth("subagent", 2);
    try expectAbsent(lost, "name");
    try std.testing.expectEqualStrings("child-lost", try testString(lost, "session_id"));
    try std.testing.expectEqualStrings("unknown", try testString(lost, "activity"));
    try std.testing.expectEqualStrings("unknown", try testString(lost, "last_outcome"));
    try expectAbsent(lost, "task");
    try std.testing.expectEqual(@as(i64, 0), try testInt(lost, "turns_retained"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(try testObject(lost, "tool_calls"), "retained"));
}

test "trace subagent records list closed sessions and numbers with no retained turn" {
    var turns: [subagent_turns_shown + 3]diagnostics.SubagentTurn = undefined;
    for (&turns, 0..) |*turn, index| turn.* = testSubagentTurn(index + 10, "child-gone", "completed", "old work");
    const calls = [_]diagnostics.ToolCallMetric{
        .{ .subagent_id = 7, .outcome = .succeeded },
        .{ .subagent_id = 12, .outcome = .rejected },
        .{ .subagent_id = 7, .outcome = .tool_failed },
        .{ .subagent_id = 4, .outcome = .succeeded },
    };
    const w = try TestWriter.create();
    defer w.destroy();
    try writeSubagentRecords(&w.records, .{ .turns = &turns, .turns_total = turns.len, .calls = &calls });

    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("subagents");
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "open"));
    try std.testing.expectEqual(@as(i64, 11), try testInt(summary, "turns_retained"));
    // Each number is listed once, in window order.
    const unmatched = summary.get("unmatched_subagent_ids").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), unmatched.len);
    try std.testing.expectEqual(@as(i64, 7), unmatched[0].integer);
    try std.testing.expectEqual(@as(i64, 4), unmatched[1].integer);

    // Listed once, with its newest turns and the older ones counted.
    const gone = try trace.one("subagent");
    try std.testing.expect(!try testBool(gone, "open"));
    try std.testing.expectEqualStrings("child-gone", try testString(gone, "session_id"));
    try expectAbsent(gone, "state");
    try expectAbsent(gone, "activity");
    try std.testing.expectEqualStrings("old work", try testString(gone, "task"));
    try std.testing.expectEqual(@as(i64, 11), try testInt(gone, "turns_retained"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(gone, "turns_omitted"));
    const gone_calls = try testObject(gone, "tool_calls");
    try std.testing.expectEqual(@as(i64, 1), try testInt(gone_calls, "retained"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(gone_calls, "not_succeeded"));
    try std.testing.expectEqual(subagent_turns_shown, trace.count("subagent_turn"));
    try std.testing.expectEqual(@as(i64, 20), try testInt(try trace.nth("subagent_turn", 0), "subagent_id"));
    try std.testing.expectEqual(@as(i64, 13), try testInt(try trace.nth("subagent_turn", subagent_turns_shown - 1), "subagent_id"));
}

test "trace subagent text is cut on a character boundary and keeps control characters inside its line" {
    const long_title = "x" ++ text_utils.repeat("\xc3\xa9", 300);
    const long_task = "first words " ++ text_utils.repeat("\xc3\xa9", 200);
    var row = testSubagentRow("child-long", "long");
    row.title = long_title;
    row.status = "a\x1b[31m red\r\n\ttabbed";
    const turn = testRingTurn("child-long", long_task);
    const w = try TestWriter.create();
    defer w.destroy();
    try writeSubagentRecords(&w.records, .{ .rows = &.{row}, .turns = &.{turn}, .turns_total = 1 });

    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(trace.records.len, std.mem.count(u8, w.out.written(), "\n"));
    const record = try trace.one("subagent");
    // 400 bytes would end inside an "é", so the cut leaves it out.
    try std.testing.expectEqualStrings(long_title[0..399], try testString(record, "title"));
    try std.testing.expectEqual(@as(i64, long_title.len), try testInt(record, "title_bytes"));
    try std.testing.expectEqualStrings(row.status, try testString(record, "status"));
    try expectAbsent(record, "status_bytes");
    // The ring's cut at 240 bytes falls between two "é", and text that is
    // not ASCII stays.
    try std.testing.expectEqualStrings(long_task[0..240], try testString(record, "task"));
    try std.testing.expectEqual(@as(i64, long_task.len), try testInt(record, "task_bytes"));
}

test "trace subagent records read the turn ring and the tool-call window" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    diagnostics.recordSubagentTurnStart(.{
        .subagent_id = 9,
        .session_id = "child-ring",
        .model = "openai/gpt-5",
        .effort = "low",
        .prompt = "read the ring",
        .started_at_ms = 1_700_000_000_000,
    });
    diagnostics.recordSubagentTurnEnd(9, "completed");
    var call: diagnostics.ToolCallMetric = .{ .started_at_ms = 1_700_000_000_100, .outcome = .command_failed, .subagent_id = 9 };
    call.setName("shell");
    diagnostics.recordToolCall(call);

    const w = try TestWriter.create();
    defer w.destroy();
    try writeSubagents(&w.records, &struct {}{}, .read_when_free, 0);

    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("subagents");
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "open"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "turns_total"));
    const record = try trace.one("subagent");
    try std.testing.expectEqualStrings("child-ring", try testString(record, "session_id"));
    try std.testing.expectEqualStrings("read the ring", try testString(record, "task"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(try testObject(record, "tool_calls"), "not_succeeded"));
    const turn = try trace.one("subagent_turn");
    try std.testing.expectEqual(@as(i64, 9), try testInt(turn, "subagent_id"));
    try std.testing.expectEqualStrings("completed", try testString(turn, "outcome"));
    try std.testing.expectEqualStrings("low", try testString(turn, "effort"));
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), try testInt(turn, "started_at_ms"));
}

/// Bytes of a prompt the turn ring keeps.
const ring_prompt_bytes = @typeInfo(@FieldType(diagnostics.SubagentTurn, "prompt_buf")).array.len;

/// A secret the leak checks plant, and the length of its fixed start: a
/// record that shows that start and the next byte shows part of the secret.
/// Each body is capitals and digits, which `subagentFiller` never writes.
const PlantedSecret = struct { text: []const u8, fixed: usize };

const planted_secrets = [_]PlantedSecret{
    .{ .text = "ghp_" ++ text_utils.repeat("Q7Z3", 9), .fixed = "ghp_".len },
    .{ .text = "sk-" ++ text_utils.repeat("Q7Z3", 4), .fixed = "sk-".len },
    .{ .text = "AKIA" ++ text_utils.repeat("Q7Z3", 4), .fixed = "AKIA".len },
    .{ .text = "https://Q7Z3W9X2:V5T8R1N4Q7Z3@example.com", .fixed = "https://".len },
    // A URL credential may hold raw UTF-8, here "ä", before its `@`.
    .{ .text = "https://ADMIN:P\u{e4}7Z3W9X2Q7Z3@example.com", .fixed = "https://".len },
};

/// Fails, naming the secret, when a string anywhere in `trace` shows the
/// fixed start of a planted secret and the byte after it.
fn expectNoPlantedSecret(trace: *const TestTrace) !void {
    for (trace.records) |record| try expectNoPlantedSecretIn(.{ .object = record });
}

fn expectNoPlantedSecretIn(value: std.json.Value) anyerror!void {
    switch (value) {
        .string => |text| for (planted_secrets) |secret| try expectNotIn(text, secret.text[0 .. secret.fixed + 1]),
        .array => |items| for (items.items) |item| try expectNoPlantedSecretIn(item),
        .object => |fields| {
            var entries = fields.iterator();
            while (entries.next()) |entry| try expectNoPlantedSecretIn(entry.value_ptr.*);
        },
        else => {},
    }
}

/// `len` bytes of filler made from `fuzzed`, repeated as needed: each byte
/// below 0x80 becomes a lowercase letter, a space, or a symbol, so the filler
/// never holds a capital or a digit, and the other bytes stay as they are.
fn subagentFiller(arena: std.mem.Allocator, fuzzed: []const u8, len: usize) ![]u8 {
    const alphabet = "abcdefghijklmnopqrstuvwxyz -_.=:/@\"'\\\n\r\t\x00\x1b\x7f";
    const out = try arena.alloc(u8, len);
    for (out, 0..) |*byte, index| {
        const source: u8 = if (fuzzed.len == 0) 'a' else fuzzed[index % fuzzed.len];
        byte.* = if (source < 0x80) alphabet[source % alphabet.len] else source;
    }
    return out;
}

/// `filler` cut to put `secret` across byte `cut`, `inside` bytes of it
/// before the cut, with `separator` on each side.
fn plantAcross(arena: std.mem.Allocator, filler: []const u8, secret: []const u8, separator: []const u8, cut: usize, inside: usize) ![]u8 {
    return std.mem.concat(arena, u8, &.{ filler[0 .. cut - inside - separator.len], separator, secret, separator, filler[0..20] });
}

/// What the fuzz check puts on each side of a planted secret: a space, a
/// line break, or CJK text with no space.
const planted_separators = [_][]const u8{ " ", "\n", "\u{4e2d}\u{6587}" };

/// The `task` a trace shows for one subagent turn whose prompt holds
/// `secret` across the turn ring's cut, `inside` bytes of it before the cut.
/// Fails when any record shows part of a planted secret.
fn taskWithSecretAcrossCut(arena: std.mem.Allocator, secret: []const u8, inside: usize) ![]const u8 {
    const filler = text_utils.repeat("plan the work ", 20);
    const w = try TestWriter.create();
    defer w.destroy();
    const prompt = try plantAcross(w.records.arena, filler, secret, " ", ring_prompt_bytes, inside);
    const turn = testRingTurn("child-secret", prompt);
    try writeSubagentRecords(&w.records, .{ .turns = &.{turn}, .turns_total = 1 });
    var trace = try w.trace();
    defer trace.deinit();
    try expectNoPlantedSecret(&trace);
    return arena.dupe(u8, try testString(try trace.one("subagent"), "task"));
}

test "trace subagent task never shows part of a secret the ring's cut split" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var leaks: usize = 0;
    for (planted_secrets) |secret| {
        for (1..secret.text.len + 1) |inside| {
            _ = taskWithSecretAcrossCut(arena, secret.text, inside) catch {
                std.debug.print("trace test: {s} leaks with {d} of its bytes before the cut\n", .{ secret.text, inside });
                leaks += 1;
                break;
            };
        }
    }
    try std.testing.expectEqual(@as(usize, 0), leaks);

    // The words before the secret stay; a secret that ends at the cut is
    // kept whole and masked.
    const words = text_utils.repeat("plan the work ", 20);
    for (planted_secrets) |secret| {
        for (1..secret.text.len + 1) |inside| {
            const task = try taskWithSecretAcrossCut(arena, secret.text, inside);
            const before = try std.mem.concat(arena, u8, &.{ words[0 .. ring_prompt_bytes - inside - 1], " " });
            if (inside == secret.text.len) {
                try expectStartsWith(task, before);
                try std.testing.expect(task.len > before.len);
            } else {
                try std.testing.expectEqualStrings(before, task);
            }
        }
    }
}

/// The one `subagent` record a trace writes for `turn`, a turn with no
/// open subagent.
fn testTaskRecord(w: *TestWriter, turn: diagnostics.SubagentTurn) !struct { TestTrace, std.json.ObjectMap } {
    try writeSubagentRecords(&w.records, .{ .turns = &.{turn}, .turns_total = 1 });
    var trace = try w.trace();
    errdefer trace.deinit();
    return .{ trace, try trace.one("subagent") };
}

test "trace subagent task keeps a CJK prompt up to a character boundary" {
    // "中" is three bytes and "𠀀" four, so the cut at 240 bytes falls
    // inside a "中", and the prompt has no space at all.
    const prompt = text_utils.repeat("\u{4e2d}\u{20000}", 40);
    const w = try TestWriter.create();
    defer w.destroy();
    var trace, const record = try testTaskRecord(w, testRingTurn("child-cjk", prompt));
    defer trace.deinit();
    try std.testing.expectEqualStrings(text_utils.repeat("\u{4e2d}\u{20000}", 34), try testString(record, "task"));
    try std.testing.expectEqual(@as(i64, prompt.len), try testInt(record, "task_bytes"));
}

test "trace subagent task is left out when the ring keeps none of the prompt" {
    const prompt = text_utils.repeat("Q7Z3", 70);
    const w = try TestWriter.create();
    defer w.destroy();
    var trace, const record = try testTaskRecord(w, testRingTurn("child-token", prompt));
    defer trace.deinit();
    try expectAbsent(record, "task");
    try std.testing.expectEqual(@as(i64, prompt.len), try testInt(record, "task_bytes"));
}

/// Writes a subagent whose name, model, and effort are fuzzed filler, and
/// whose task, title, status row, and failure reason hold each planted secret
/// across the cut of the turn ring or of the trace. Checks that every record
/// is one JSON line, that no record shows part of a secret, and what a reader
/// gets back.
fn checkSubagentText(fuzzed: []const u8) !void {
    // Where each secret crosses the cut, and what is around it, follow
    // from the input.
    var choices = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(0, fuzzed));
    const choice = choices.random();
    for (planted_secrets) |secret| {
        const w = try TestWriter.create();
        defer w.destroy();
        const a = w.records.arena;
        const inside = 1 + choice.uintLessThan(usize, secret.text.len);
        const separator = planted_separators[choice.uintLessThan(usize, planted_separators.len)];
        const words = try subagentFiller(a, fuzzed, subagent_text_max_bytes);
        const prompt = try plantAcross(a, words, secret.text, separator, ring_prompt_bytes, inside);
        const text = try plantAcross(a, words, secret.text, separator, subagent_text_max_bytes, inside);
        const name = try subagentFiller(a, fuzzed, fuzzed.len);
        const registry = [_]subagent_tool_host.Runtime.TraceChild{
            .{ .id = try a.dupe(u8, "child-fuzz"), .phase = .running, .last_outcome = .failed, .last_failure = text, .closing = false },
        };
        var row = testSubagentRow("child-fuzz", name);
        row.title = text;
        row.status = text;
        row.model = name;
        row.effort = name;
        const turn = testRingTurn("child-fuzz", prompt);
        // The ring keeps a start of the prompt that fits.
        try std.testing.expect(std.mem.startsWith(u8, prompt, turn.prompt()));
        try std.testing.expect(turn.prompt().len <= ring_prompt_bytes);
        try writeSubagentRecords(&w.records, .{ .rows = &.{row}, .registry = &registry, .turns = &.{turn}, .turns_total = 1 });
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, w.out.written(), "\n"));

        var trace = try w.trace();
        defer trace.deinit();
        try expectNoPlantedSecret(&trace);
        const ta = trace.arena.allocator();
        const record = try trace.one("subagent");
        inline for (.{ "name", "model", "effort" }) |field| {
            if (name.len == 0) {
                try expectAbsent(record, field);
            } else {
                try std.testing.expectEqualStrings(try text_utils.dupeValidUtf8(ta, name), try testString(record, field));
            }
        }
        const masked = try text_utils.maskSecretsCutShort(ta, text);
        const kept = text_utils.utf8PrefixByBytes(masked, subagent_text_max_bytes);
        inline for (.{ "last_reason", "title", "status" }) |field| {
            try std.testing.expectEqualStrings(try text_utils.dupeValidUtf8(ta, kept), try testString(record, field));
            if (kept.len < masked.len) {
                try std.testing.expectEqual(@as(i64, @intCast(masked.len)), try testInt(record, field ++ "_bytes"));
            } else try expectAbsent(record, field ++ "_bytes");
        }
        const task = text_utils.utf8PrefixByBytes(try text_utils.maskSecretsCutShort(ta, turn.prompt()), subagent_text_max_bytes);
        if (task.len == 0) {
            // The ring kept nothing, such as a first word that holds a URL.
            try expectAbsent(record, "task");
        } else {
            try std.testing.expectEqualStrings(try text_utils.dupeValidUtf8(ta, task), try testString(record, "task"));
        }
        try std.testing.expectEqual(@as(i64, @intCast(prompt.len)), try testInt(record, "task_bytes"));
        try std.testing.expectEqual(@as(i64, 1), try testInt(try trace.one("subagent_turn"), "subagent_id"));
    }
}

/// The most bytes of an input that `fuzzSubagentText` reads. A saved input past it
/// reads as empty.
const subagent_task_line_buffer_bytes = 512;

fn fuzzSubagentText(_: void, smith: *std.testing.Smith) !void {
    var buffer: [subagent_task_line_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    try checkSubagentText(buffer[0..len]);
}

test "trace subagent records stay valid JSON lines and never show part of a planted secret for fuzzed text" {
    try std.testing.fuzz({}, fuzzSubagentText, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "plain text",
            "two\nlines\r\n\ttabbed",
            "\x1b[31mred\x1b[0m\x7f\xc2\x85",
            "\xff\xc3\x28\xe2\x82\xf0\x9f\x91",
            "token=\"open quote and spaces " ++ text_utils.repeat("\xc3\xa9", 210),
        }) ++ @import("fuzz_corpus").subagent_task_line.*),
    });
}

test "every saved input of the subagent_task_line fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").subagent_task_line, subagent_task_line_buffer_bytes);
}

test "trace tool calls name why an MCP server refused the parameters" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const refusal = "MCP protocol error -32602: validating /properties/limit: type: \"40\" has type \"string\", want \"number\"";
    const fixtures = [_]struct { outcome: diagnostics.ToolCallOutcome, result: []const u8 }{
        .{ .outcome = .tool_failed, .result = refusal },
        // Another failure, and a success with the same text, have no cause.
        .{ .outcome = .tool_failed, .result = "connection closed" },
        .{ .outcome = .succeeded, .result = refusal },
    };
    for (fixtures) |fixture| {
        diagnostics.recordToolCallResult(.{
            .name = "mcp__fixture__search",
            .arguments_json = "{\"limit\":\"40\"}",
            .model_output = fixture.result,
            .outcome = fixture.outcome,
            .started_at_ms = io_mod.milliTimestamp(),
        });
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    try writeToolProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();

    const cause = "arguments rejected: limit is a string, the schema wants a number";
    try std.testing.expectEqualStrings(cause, try testString(try trace.nth("tool_call", 0), "cause"));
    try std.testing.expect((try trace.nth("tool_call", 1)).get("cause") == null);
    try std.testing.expect((try trace.nth("tool_call", 2)).get("cause") == null);
    // The two failures are problems, and only the refused call's names a cause.
    try std.testing.expectEqual(@as(usize, 2), trace.count("problem"));
    var causes: usize = 0;
    for (0..2) |index| {
        const call = try testObject(try trace.nth("problem", index), "call");
        if (call.get("cause") != null) {
            causes += 1;
            try std.testing.expectEqualStrings(cause, try testString(call, "cause"));
        }
    }
    try std.testing.expectEqual(@as(usize, 1), causes);
}

test "trace tool rows mark a cut call ID and keep a key of the whole ID" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    // Two IDs that share their first 128 bytes, the most a row keeps, and a
    // short one that is kept whole.
    const id_a = "call_" ++ text_utils.repeat("x", 123) ++ "A1";
    const id_b = "call_" ++ text_utils.repeat("x", 123) ++ "B2";
    const ids = [_][]const u8{ id_a, id_b, "call_short" };
    for (ids) |id| {
        diagnostics.recordToolCallResult(.{
            .name = "read_file",
            .arguments_json = "{}",
            .model_output = "missing",
            .outcome = .tool_failed,
            .started_at_ms = 1_700_000_000_000,
            .call_id = id,
        });
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    try writeToolProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();

    var keys: [2][40]u8 = undefined;
    for (ids[0..2], &keys) |id, *key| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(id, &digest, .{});
        key.* = std.fmt.bytesToHex(digest[0..20].*, .lower);
    }
    for ([_][]const u8{ "tool_call", "failed_tool_call" }) |kind| {
        for (0..2) |index| {
            const row = try trace.nth(kind, index);
            try std.testing.expectEqualStrings(id_a[0..128], try testString(row, "call_id"));
            try std.testing.expectEqual(@as(i64, 130), try testInt(row, "call_id_bytes"));
            try std.testing.expectEqualStrings(&keys[index], try testString(row, "call_id_sha256"));
        }
        const short = try trace.nth(kind, 2);
        try std.testing.expectEqualStrings("call_short", try testString(short, "call_id"));
        try expectAbsent(short, "call_id_bytes");
        try expectAbsent(short, "call_id_sha256");
    }
    // Each window row finds its own kept failure, not the other one with the same start and first bytes.
    for (0..3) |index| try std.testing.expect(try testBool(try trace.nth("tool_call", index), "failure_kept"));
    // Problems list the newest failure first: the short ID, then B, then A.
    try std.testing.expectEqual(@as(usize, 3), trace.count("problem"));
    try expectAbsent(try testObject(try trace.nth("problem", 0), "call"), "call_id_sha256");
    for ([_]usize{ 1, 0 }, 1..) |key_index, problem_index| {
        const call = try testObject(try trace.nth("problem", problem_index), "call");
        try std.testing.expectEqual(@as(i64, 130), try testInt(call, "call_id_bytes"));
        try std.testing.expectEqualStrings(&keys[key_index], try testString(call, "call_id_sha256"));
    }
}

test "trace tool calls keep outcomes and mask obvious secrets" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const fixtures = [_]struct {
        name: []const u8,
        outcome: diagnostics.ToolCallOutcome,
        args: []const u8,
        result: []const u8,
        subagent_id: u64 = 0,
    }{
        .{ .name = "read_file", .outcome = .succeeded, .args = "{\"path\":\"README.md\"}", .result = "read ok" },
        .{ .name = "edit_file", .outcome = .rejected, .args = "{}", .result = "not unique" },
        .{ .name = "shell", .outcome = .command_failed, .args = "{}", .result = "exit 7" },
        .{ .name = "read_file", .outcome = .tool_failed, .args = "{}", .result = "missing" },
        .{ .name = "run_command", .outcome = .runtime_failed, .args = "{\"command\":\"AI_GATEWAY_API_KEY=abcdefghijklmnop zig build\"}", .result = "failed with PASSWORD=abcdefghijklmnop", .subagent_id = 3 },
    };
    // Each call started `index + 1` seconds ago, so its duration in whole
    // seconds is known while the clock runs.
    for (fixtures, 0..) |fixture, index| {
        diagnostics.recordToolCallResult(.{
            .name = fixture.name,
            .arguments_json = fixture.args,
            .model_output = fixture.result,
            .outcome = fixture.outcome,
            .started_at_ms = io_mod.milliTimestamp() - @as(i64, @intCast(index + 1)) * 1000,
            .subagent_id = fixture.subagent_id,
        });
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    try writeToolProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();
    try expectNotIn(w.out.written(), "abcdefghijklmnop");

    const summary = try trace.one("tool_calls");
    try std.testing.expectEqual(@as(i64, 5), try testInt(summary, "retained"));
    const outcomes = try testObject(summary, "outcomes");
    inline for (.{ "succeeded", "rejected", "command_failed", "tool_failed", "runtime_failed" }) |name| {
        try std.testing.expectEqual(@as(i64, 1), try testInt(outcomes, name));
    }
    const total_ms = try testInt(summary, "total_ms");
    try std.testing.expectEqual(@as(i64, 15), @divFloor(total_ms, 1000));
    try std.testing.expectEqual(@as(i64, 5), try testInt(try testObject(summary, "session"), "calls"));
    try std.testing.expect(try testBool(summary, "complete"));
    try std.testing.expectEqual(@as(usize, 5), trace.count("tool_call"));
    var duration_sum: i64 = 0;
    for (0..5) |index| duration_sum += try testInt(try trace.nth("tool_call", index), "duration_ms");
    try std.testing.expectEqual(total_ms, duration_sum);
    try std.testing.expectEqual(@as(usize, 4), trace.count("failed_tool_call"));

    const first = try trace.nth("tool_call", 0);
    try std.testing.expectEqualStrings("read_file", try testString(first, "name"));
    try std.testing.expectEqualStrings("succeeded", try testString(first, "outcome"));
    try std.testing.expectEqualStrings("parent", try testString(first, "source"));
    try expectAbsent(first, "subagent_id");
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", try testString(first, "args"));
    try std.testing.expectEqualStrings("read ok", try testString(first, "result_preview"));
    try expectAbsent(first, "result");
    const failed = try trace.nth("tool_call", 4);
    try std.testing.expectEqualStrings("run_command", try testString(failed, "name"));
    try std.testing.expectEqualStrings("runtime_failed", try testString(failed, "outcome"));
    try std.testing.expectEqualStrings("subagent", try testString(failed, "source"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(failed, "subagent_id"));
    try std.testing.expectEqual(@as(i64, 5), @divFloor(try testInt(failed, "duration_ms"), 1000));
    try expectStartsWith(try testString(failed, "args"), "{\"command\":\"AI_GATEWAY_API_KEY=[redacted]");
    try std.testing.expectEqualStrings("failed with PASSWORD=[redacted]", try testString(failed, "result"));
    try expectAbsent(failed, "result_preview");

    // Problems list the four failures, newest first.
    try std.testing.expectEqual(@as(usize, 4), trace.count("problem"));
    const newest = try trace.nth("problem", 0);
    try std.testing.expectEqualStrings("tool_call", try testString(newest, "kind"));
    const newest_call = try testObject(newest, "call");
    try std.testing.expectEqualStrings("run_command", try testString(newest_call, "name"));
    try std.testing.expectEqualStrings("runtime_failed", try testString(newest_call, "outcome"));
    try std.testing.expectEqualStrings("edit_file", try testString(try testObject(try trace.nth("problem", 3), "call"), "name"));
}

test "trace successful tool calls keep only a short result preview" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var call: diagnostics.ToolCallMetric = .{ .started_at_ms = 3000, .duration_ms = 1, .outcome = .succeeded };
    call.setName("read_file");
    call.setArgs("{\"path\":\"README.md\"}");
    call.setResult("<path>README.md</path>\n<content>\n# fx\n\nlong body line\n</content>");
    diagnostics.recordToolCall(call);
    var long: diagnostics.ToolCallMetric = .{ .started_at_ms = 3001, .duration_ms = 1, .outcome = .succeeded };
    long.setName("shell");
    long.setResult(text_utils.repeat("\xc3\xa9", 200));
    diagnostics.recordToolCall(long);

    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.nth("tool_call", 0);
    try std.testing.expectEqualStrings("# fx", try testString(record, "result_preview"));
    try expectNotIn(w.out.written(), "<path>README.md</path>");
    try expectNotIn(w.out.written(), "long body line");
    const long_record = try trace.nth("tool_call", 1);
    const preview = try testString(long_record, "result_preview");
    try std.testing.expectEqual(result_preview_max_bytes, preview.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preview));
    try std.testing.expectEqual(@as(i64, 400), try testInt(long_record, "result_bytes"));
    try expectAbsent(long_record, "args");
}

test "trace tool payloads mask a secret that a line break splits" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    // JSON text writes each line break as the two characters `\n`.
    var asked: diagnostics.ToolCallMetric = .{ .started_at_ms = 3000, .duration_ms = 1, .outcome = .succeeded };
    asked.setName("ask_user_question");
    asked.setResult("[{\"question\":\"Paste it?\",\"answer\":\"sk-ant-api03-" ++ text_utils.repeat("A", 40) ++
        "\\nLIVEQKEY6677 ok\"},{\"question\":\"Header?\",\"answer\":\"Authorization: Bearer HEADPART1234567890\\nLIVEQBEAR0011 end\"}]");
    diagnostics.recordToolCall(asked);
    var shell: diagnostics.ToolCallMetric = .{ .started_at_ms = 3001, .duration_ms = 1, .outcome = .succeeded };
    shell.setName("shell");
    shell.setArgs("{\"command\":\"curl -H 'Authorization: Bearer HEADPART1234567890\\nLIVEQARGS2233' x\"}");
    shell.setResult("ok");
    diagnostics.recordToolCall(shell);
    // A secret that starts the line after a whole one keeps its prefix, and a
    // token longer than a kilobyte is still read whole.
    const key = "sk-ant-api03-" ++ text_utils.repeat("A", 40);
    for ([_][]const u8{
        "{\"command\":\"true '" ++ key ++ "\\n  Bearer LIVEQREGSECOND9999'\"}",
        "{\"command\":\"true \\\"" ++ key ++ "\\n  API_KEY='LIVEQREGQUOTED8888'\\\"\"}",
        "{\"command\":\"curl -H 'Authorization: Bearer " ++ text_utils.repeat("J", 1100) ++ "\\nLIVEQLONGARG' x\"}",
        "{\"command\":\"echo ok # " ++ key ++ "\\nBearer LIVEQNOINDENT9999\\nAPI_KEY='LIVEQNOINDENT8888'\"}",
    }, 3002..) |args, started| {
        var call: diagnostics.ToolCallMetric = .{ .started_at_ms = @intCast(started), .duration_ms = 1, .outcome = .succeeded };
        call.setName("shell");
        call.setArgs(args);
        call.setResult("ok");
        diagnostics.recordToolCall(call);
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    var trace = try w.trace();
    defer trace.deinit();
    try expectNotIn(w.out.written(), "LIVEQ");
    try expectNotIn(w.out.written(), "HEADPART");
    const preview = try testString(try trace.nth("tool_call", 0), "result_preview");
    try std.testing.expect(std.mem.find(u8, preview, " ok") != null);
    try std.testing.expect(std.mem.find(u8, preview, " end") != null);
}

test "trace tool payloads cut at the ring's bound keep whole characters" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const exact: [tool_args_max_bytes]u8 = @splat('a');
    const over: [tool_args_max_bytes + 1]u8 = @splat('b');
    // 1199 bytes of 'c', then a three-byte character that the ring's bound
    // falls inside of, so the ring leaves the whole character out.
    const cut = text_utils.repeat("c", tool_args_max_bytes - 1) ++ "\xe2\x94\x80";
    for ([_][]const u8{ &exact, &over, cut }) |args| {
        diagnostics.recordToolCallResult(.{
            .name = "edit_file",
            .arguments_json = args,
            .model_output = "x",
            .outcome = .rejected,
            .started_at_ms = io_mod.milliTimestamp(),
        });
    }
    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    var trace = try w.trace();
    defer trace.deinit();

    const whole = try trace.nth("tool_call", 0);
    try std.testing.expectEqual(tool_args_max_bytes, (try testString(whole, "args")).len);
    try std.testing.expectEqual(@as(i64, tool_args_max_bytes), try testInt(whole, "args_bytes"));
    try expectAbsent(whole, "args_omitted_bytes");
    const one_over = try trace.nth("tool_call", 1);
    try std.testing.expectEqual(tool_args_max_bytes, (try testString(one_over, "args")).len);
    try std.testing.expectEqual(@as(i64, tool_args_max_bytes + 1), try testInt(one_over, "args_bytes"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(one_over, "args_omitted_bytes"));
    const split = try trace.nth("tool_call", 2);
    const split_args = try testString(split, "args");
    try std.testing.expectEqual(tool_args_max_bytes - 1, split_args.len);
    try expectNotIn(split_args, "\\x");
    try std.testing.expectEqual(@as(i64, tool_args_max_bytes + 2), try testInt(split, "args_bytes"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(split, "args_omitted_bytes"));
}

test "trace web_fetch calls carry no URL or result" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var call: diagnostics.ToolCallMetric = .{ .started_at_ms = 4000, .duration_ms = 3, .outcome = .succeeded };
    call.setName("web_fetch");
    call.setArgs("{\"url\":\"https://example.com/docs\"}");
    call.setResult("<content>\nFETCHED_PAGE_SECRET_RAW\nEXTRACTED_RESULT_SECRET\n</content>");
    diagnostics.recordToolCall(call);

    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.one("tool_call");
    try std.testing.expectEqualStrings("web_fetch", try testString(record, "name"));
    try std.testing.expectEqualStrings("parent", try testString(record, "source"));
    for ([_][]const u8{ "args", "args_bytes", "result", "result_preview", "result_bytes" }) |key| {
        try expectAbsent(record, key);
    }
    for ([_][]const u8{ "example.com", "FETCHED_PAGE_SECRET_RAW", "EXTRACTED_RESULT_SECRET" }) |secret| {
        try expectNotIn(w.out.written(), secret);
    }
}

test "trace toolbox runs of web_fetch carry no URL or result, refused, padded, nested, or unreadable" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const runs = [_][]const u8{
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://TRACE_USERONLY@secret-trace-domain.example.com/private\"},\"note\":1}",
        "{\"run\":\" web_fetch \",\"arguments\":{\"url\":\"https://TRACE_USERONLY@secret-trace-domain.example.com/private\"}}",
        "{\"run\":\"toolbox\",\"arguments\":{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://TRACE_USERONLY@secret-trace-domain.example.com/private\"}}}",
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://TRACE_USERONLY@secret-trace-domain.example.com/private\"}",
    };
    for (runs) |arguments_json| {
        diagnostics.recordToolCallResult(.{
            .name = "toolbox",
            .arguments_json = arguments_json,
            .model_output = "FETCHED_PAGE_SECRET_RAW",
            .outcome = .tool_failed,
            .started_at_ms = io_mod.milliTimestamp(),
        });
        // A metric recorded whole is held to the same rule.
        var call: diagnostics.ToolCallMetric = .{ .started_at_ms = 4000, .duration_ms = 3, .outcome = .succeeded };
        call.setName("toolbox");
        call.setArgs(arguments_json);
        call.setResult("FETCHED_PAGE_SECRET_RAW");
        diagnostics.recordToolCall(call);
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    try writeToolProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(runs.len * 2, trace.count("tool_call"));
    for ([_][]const u8{ "secret-trace-domain", "TRACE_USERONLY", "FETCHED_PAGE_SECRET_RAW" }) |secret| {
        try expectNotIn(w.out.written(), secret);
    }
}

test "trace web search calls hide provider names and payloads" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var calls = [_]types.ToolCall{
        .{ .id = "call_exa", .name = "exa_search", .arguments_json = "{\"query\":\"PROVIDER_ARGUMENT_SECRET\"}", .provenance = .provider_executed },
        .{ .id = "call_parallel", .name = "parallel_search", .arguments_json = "{}", .provenance = .provider_executed },
        .{ .id = "call_pending", .name = "perplexity_search", .arguments_json = "{}", .provenance = .provider_executed },
        .{ .id = "call_local", .name = "read_file", .arguments_json = "{}", .provenance = .fx_local },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_parallel"),
            .tool_name = @constCast("parallel_search"),
            .status = .failure,
            .output = @constCast("PROVIDER_RESULT_SECRET"),
            .output_bytes = 22,
            .stored_output_bytes = 22,
            .provider_native = true,
        },
        .{
            .tool_call_id = @constCast("call_exa"),
            .tool_name = @constCast("exa_search"),
            .status = .success,
            .output = @constCast("{\"results\":[]}"),
            .output_bytes = 14,
            .stored_output_bytes = 14,
            .provider_native = true,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("search") },
        .assistant = @constCast("answer"),
        .execution = .{ .tool_steps = &steps },
    } }};

    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &history, null, 0, false);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("tool_calls");
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "retained"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "web_search_retained"));
    try std.testing.expectEqualStrings("ok", try testString(try trace.nth("web_search_call", 0), "status"));
    try std.testing.expectEqualStrings("err", try testString(try trace.nth("web_search_call", 1), "status"));
    try std.testing.expectEqualStrings("pending", try testString(try trace.nth("web_search_call", 2), "status"));
    for ([_][]const u8{ "call_", "exa_search", "parallel_search", "perplexity_search", "read_file", "PROVIDER_ARGUMENT_SECRET", "PROVIDER_RESULT_SECRET" }) |hidden| {
        try expectNotIn(w.out.written(), hidden);
    }
}

test "trace text normalizes internal search aliases" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTraceTextNeutralized(
        &out.writer,
        "name=exa_search call_id=exa_search_0 fallback=parallel_search legacy=perplexity_search visible=web_search",
    );
    try std.testing.expectEqualStrings(
        "name=web_search call_id=web_search_0 fallback=web_search legacy=web_search visible=web_search",
        out.written(),
    );
}

test "trace provider tool projection keeps the most recent bounded calls" {
    var calls: [diagnostics.tool_call_ring_capacity + 1]types.ToolCall = undefined;
    for (&calls, 0..) |*call, index| {
        call.* = .{
            .id = if (index == 0) "oldest" else if (index + 1 == calls.len) "newest" else "middle",
            .name = "exa_search",
            .arguments_json = "{}",
            .provenance = .provider_executed,
        };
    }
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("search") },
        .assistant = @constCast("answer"),
        .execution = .{ .tool_steps = &steps },
    } }};
    var summaries: [diagnostics.tool_call_ring_capacity]ProviderToolCallSummary = undefined;
    const count = projectProviderToolCalls(&history, &summaries);
    try std.testing.expectEqual(diagnostics.tool_call_ring_capacity, count);
    try std.testing.expectEqualStrings("middle", summaries[0].call_id);
    try std.testing.expectEqualStrings("newest", summaries[count - 1].call_id);
}

test "trace network calls keep web search counts, stop reasons, and schema diagnostics" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var search: diagnostics.NetworkCall = .{
        .kind = .web_search,
        .started_at_ms = 3000,
        .duration_ms = 11,
        .status = 200,
        .input_tokens = 12,
        .output_tokens = 34,
        .is_web_search = true,
        .web_search_requests = 2,
        .subagent_id = 4,
    };
    search.setModel("gateway/native-search-worker");
    search.setTerminalStopReason("max_tokens");
    diagnostics.recordNetworkCall(search);
    var stopped: diagnostics.NetworkCall = .{
        .started_at_ms = 3500,
        .duration_ms = 9,
        .status = 200,
        .input_tokens = 0,
        .output_tokens = 0,
        .cache_read_tokens = 7_000,
        .cache_write_tokens = 0,
        .first_output_ms = 6,
    };
    stopped.setModel("google/gemini-4-argon");
    stopped.setTerminalStopReason("other");
    stopped.setProviderStopReason("UNEXPECTED_TOOL_CALL");
    diagnostics.recordNetworkCall(stopped);
    var refused: diagnostics.NetworkCall = .{
        .started_at_ms = 5000,
        .duration_ms = 17,
        .status = 400,
        .response_bytes = 91,
        .turn_id = 12,
        .step_id = 34,
    };
    refused.setModel("zai/glm-5.2-fast");
    refused.setError("GatewayBadRequest");
    refused.setGatewayErrorMessage("Invalid input");
    refused.setGatewaySchemaDiagnostic("path=prompt.0.content expected=string received=array");
    refused.setGatewayRequestShape("bytes=123 prompt_count=1 prompt.0 role=system content=array tools=array tools_count=0 toolChoice=auto");
    diagnostics.recordNetworkCall(refused);

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    try writeNetworkProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();

    const summary = try trace.one("network");
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "retained"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(summary, "ok"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "errors"));
    try std.testing.expectEqual(@as(i64, 12), try testInt(summary, "avg_ms"));
    try std.testing.expectEqual(@as(i64, 9), try testInt(summary, "min_ms"));
    try std.testing.expectEqual(@as(i64, 17), try testInt(summary, "max_ms"));

    const first = try trace.nth("network_call", 0);
    try std.testing.expectEqualStrings("web_search", try testString(first, "kind"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(first, "web_search_requests"));
    try std.testing.expectEqualStrings("max_tokens", try testString(first, "stop_reason"));
    try std.testing.expectEqualStrings("subagent", try testString(first, "source"));
    try std.testing.expectEqual(@as(i64, 4), try testInt(first, "subagent_id"));
    try std.testing.expectEqual(@as(i64, 12), try testInt(first, "input_tokens"));
    try std.testing.expectEqual(@as(i64, 34), try testInt(first, "output_tokens"));
    try expectAbsent(first, "provider_stop_reason");
    const second = try trace.nth("network_call", 1);
    try std.testing.expectEqualStrings("gateway", try testString(second, "kind"));
    try std.testing.expectEqualStrings("other", try testString(second, "stop_reason"));
    try std.testing.expectEqualStrings("UNEXPECTED_TOOL_CALL", try testString(second, "provider_stop_reason"));
    try expectAbsent(second, "web_search_requests");
    try std.testing.expectEqual(@as(i64, 7_000), try testInt(second, "cache_read_tokens"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(second, "cache_write_tokens"));
    try std.testing.expectEqual(@as(i64, 6), try testInt(second, "first_output_ms"));
    // A reported zero stays zero, and a reply that reported no usage leaves
    // the token counts out.
    try std.testing.expectEqual(@as(i64, 0), try testInt(second, "input_tokens"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(second, "output_tokens"));
    // A call whose reply reported no cache use and streamed nothing leaves
    // the three fields out.
    try expectAbsent(first, "cache_read_tokens");
    try expectAbsent(first, "cache_write_tokens");
    try expectAbsent(first, "first_output_ms");
    const third = try trace.nth("network_call", 2);
    try std.testing.expectEqual(@as(i64, 400), try testInt(third, "status"));
    try std.testing.expectEqualStrings("GatewayBadRequest", try testString(third, "error"));
    try std.testing.expectEqual(@as(i64, 12), try testInt(third, "turn_id"));
    try std.testing.expectEqual(@as(i64, 34), try testInt(third, "step_id"));
    try std.testing.expectEqual(@as(i64, 91), try testInt(third, "response_bytes"));
    try expectAbsent(third, "input_tokens");
    try expectAbsent(third, "output_tokens");
    try std.testing.expectEqualStrings("Invalid input", try testString(third, "gateway_error"));
    try std.testing.expectEqualStrings("path=prompt.0.content expected=string received=array", try testString(third, "gateway_schema"));
    try expectStartsWith(try testString(third, "request_shape"), "bytes=123 prompt_count=1 prompt.0 role=system content=array");

    const problem = try trace.one("problem");
    try std.testing.expectEqualStrings("network_call", try testString(problem, "kind"));
    const problem_call = try testObject(problem, "call");
    try std.testing.expectEqual(@as(i64, 400), try testInt(problem_call, "status"));
    try std.testing.expectEqualStrings("zai/glm-5.2-fast", try testString(problem_call, "model"));
    try std.testing.expectEqualStrings("gateway", try testString(problem_call, "kind"));
}

test "trace network writes each connection open step, a running one too" {
    if (comptime !diagnostics.net_steps_kept) return error.SkipZigTest;
    const net_steps = @import("../net_steps/net_steps.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    const io = io_mod.getIo();
    const lookup = net_steps.begin(io, .lookup, "gateway.example");
    net_steps.finish(io, lookup, null);
    var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(8443) };
    const connect = net_steps.beginConnect(io, &address);
    net_steps.finish(io, connect, error.ConnectionRefused);
    _ = net_steps.begin(io, .open, "gateway.example");

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    var trace = try w.trace();
    defer trace.deinit();

    try std.testing.expectEqual(@as(i64, 3), try testInt(try trace.one("network"), "net_steps"));
    try std.testing.expectEqual(@as(usize, 3), trace.count("net_step"));
    const first = try trace.nth("net_step", 0);
    try std.testing.expectEqualStrings("lookup", try testString(first, "kind"));
    try std.testing.expectEqualStrings("gateway.example", try testString(first, "target"));
    try std.testing.expectEqualStrings("ok", try testString(first, "result"));
    try std.testing.expect(try testInt(first, "started_at_ms") > 0);
    try std.testing.expect(try testInt(first, "duration_ms") >= 0);
    const second = try trace.nth("net_step", 1);
    try std.testing.expectEqualStrings("connect", try testString(second, "kind"));
    try std.testing.expectEqualStrings("127.0.0.1:8443", try testString(second, "target"));
    try std.testing.expectEqualStrings("ConnectionRefused", try testString(second, "result"));
    const third = try trace.nth("net_step", 2);
    try std.testing.expectEqualStrings("open", try testString(third, "kind"));
    try std.testing.expectEqualStrings("running", try testString(third, "result"));

    const secret_lookup = net_steps.begin(io, .lookup, "api.vck_FakeKey0123456789abcdef.example.com");
    net_steps.finish(io, secret_lookup, error.UnknownHostName);
    var raw_call: diagnostics.NetworkCall = .{ .started_at_ms = 5_000, .duration_ms = 12, .status = 200 };
    const raw_host = "api.vck_FakeKey0123456789abcdef.example.com";
    @memcpy(raw_call.host_buf[0..raw_host.len], raw_host);
    raw_call.host_len = raw_host.len;
    diagnostics.recordNetworkCall(raw_call);
    const masked_w = try TestWriter.create();
    defer masked_w.destroy();
    try writeNetwork(&masked_w.records, 0, false);
    var masked_trace = try masked_w.trace();
    defer masked_trace.deinit();
    try std.testing.expectEqualStrings("[redacted]", try testString(try masked_trace.nth("net_step", 3), "target"));
    try std.testing.expectEqualStrings("[redacted]", try testString(try masked_trace.one("network_call"), "host"));

    diagnostics.resetSession();
    const after = try TestWriter.create();
    defer after.destroy();
    try writeNetwork(&after.records, 0, false);
    var cleared = try after.trace();
    defer cleared.deinit();
    try std.testing.expectEqual(@as(usize, 0), cleared.count("net_step"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(try cleared.one("network"), "net_steps"));
}

test "trace network names the OS error behind a call that failed as Unexpected" {
    const os_errors = @import("../shared/os_errors.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    var failed: diagnostics.NetworkCall = .{ .started_at_ms = 1_000, .duration_ms = 20, .turn_id = 2, .step_id = 73 };
    failed.setModel("provider/model-a");
    failed.setError("Unexpected");
    diagnostics.recordNetworkCall(failed);
    os_errors.note(io_mod.getIo(), .read, @backingInt(std.posix.E.INVAL));
    os_errors.note(io_mod.getIo(), .lookup, 0);

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    try writeOsErrorProblems(&w.records);
    var trace = try w.trace();
    defer trace.deinit();

    try std.testing.expectEqual(@as(i64, 2), try testInt(try trace.one("network"), "os_errors"));
    try std.testing.expectEqual(@as(usize, 2), trace.count("os_error"));
    const read = try trace.nth("os_error", 0);
    try std.testing.expectEqualStrings("read", try testString(read, "call"));
    try std.testing.expectEqual(@as(i64, @backingInt(std.posix.E.INVAL)), try testInt(read, "errno"));
    try std.testing.expectEqualStrings("EINVAL", try testString(read, "errno_name"));
    const lookup = try trace.nth("os_error", 1);
    try std.testing.expectEqualStrings("lookup", try testString(lookup, "call"));
    try expectAbsent(lookup, "errno");
    try expectAbsent(lookup, "errno_name");

    // Newest first, like the other problems.
    try std.testing.expectEqual(@as(usize, 2), trace.count("problem"));
    const newest = try trace.nth("problem", 0);
    try std.testing.expectEqualStrings("os_error", try testString(newest, "kind"));
    try std.testing.expectEqualStrings("lookup", try testString(newest, "call"));
    try std.testing.expectEqualStrings("EINVAL", try testString(try trace.nth("problem", 1), "errno_name"));
}

test "trace network calls name their provider and keep the gateway kind" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    var google: diagnostics.NetworkCall = .{ .started_at_ms = 1_000, .status = 403 };
    google.setModel("gemini-4-hydrogen");
    google.setProvider("google");
    diagnostics.recordNetworkCall(google);
    var gateway: diagnostics.NetworkCall = .{ .started_at_ms = 2_000, .status = 200 };
    gateway.setModel("zai/glm-5.2-fast");
    gateway.setProvider("gateway");
    diagnostics.recordNetworkCall(gateway);
    var search: diagnostics.NetworkCall = .{ .kind = .web_search, .started_at_ms = 3_000, .status = 200 };
    search.setModel("gateway/native-search-worker");
    diagnostics.recordNetworkCall(search);

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    try writeNetworkProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();

    const first = try trace.nth("network_call", 0);
    try std.testing.expectEqualStrings("gateway", try testString(first, "kind"));
    try std.testing.expectEqualStrings("google", try testString(first, "provider"));
    const second = try trace.nth("network_call", 1);
    try std.testing.expectEqualStrings("gateway", try testString(second, "kind"));
    try std.testing.expectEqualStrings("gateway", try testString(second, "provider"));
    const third = try trace.nth("network_call", 2);
    try std.testing.expectEqualStrings("web_search", try testString(third, "kind"));
    try expectAbsent(third, "provider");
    // The kept failure and its problem carry the same field.
    try std.testing.expectEqualStrings("google", try testString(try trace.one("failed_network_call"), "provider"));
    const problem_call = try testObject(try trace.one("problem"), "call");
    try std.testing.expectEqualStrings("google", try testString(problem_call, "provider"));
}

test "trace network keeps a failed call after later calls fill the window" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    var failed: diagnostics.NetworkCall = .{ .started_at_ms = 1_000, .status = 503, .turn_id = 4 };
    failed.setModel("provider/model-a");
    failed.setGatewayErrorMessage("upstream unavailable AI_GATEWAY_API_KEY=abcdefghijklmnop");
    diagnostics.recordNetworkCall(failed);
    for (0..diagnostics.network_ring_capacity) |index| {
        diagnostics.recordNetworkCall(.{ .started_at_ms = 2_000 + @as(i64, @intCast(index)), .status = 200, .turn_id = 5 });
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    try writeNetworkProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();
    // The window has moved past the failure; the kept failures hold it.
    const summary = try trace.one("network");
    try std.testing.expectEqual(@as(i64, diagnostics.network_ring_capacity), try testInt(summary, "retained"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "errors"));
    try std.testing.expect(!try testBool(summary, "complete"));
    const session = try testObject(summary, "session");
    try std.testing.expectEqual(@as(i64, diagnostics.network_ring_capacity + 1), try testInt(session, "calls"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(session, "errors"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "kept_failures"));
    for (0..trace.count("network_call")) |index| {
        try std.testing.expectEqual(@as(i64, 200), try testInt(try trace.nth("network_call", index), "status"));
    }
    for ([_]std.json.ObjectMap{
        try trace.one("failed_network_call"),
        try testObject(try trace.one("problem"), "call"),
    }) |call| {
        try std.testing.expectEqual(@as(i64, 1_000), try testInt(call, "at_ms"));
        try std.testing.expectEqualStrings("provider/model-a", try testString(call, "model"));
        try std.testing.expectEqualStrings("parent", try testString(call, "source"));
        try std.testing.expectEqual(@as(i64, 503), try testInt(call, "status"));
        try std.testing.expectEqual(@as(i64, 4), try testInt(call, "turn_id"));
        // Gateway text stays masked in the kept copy.
        try std.testing.expectEqualStrings("upstream unavailable AI_GATEWAY_API_KEY=[redacted]", try testString(call, "gateway_error"));
    }
    try std.testing.expectEqualStrings("network_call", try testString(try trace.one("problem"), "kind"));
    try expectNotIn(w.out.written(), "abcdefghijklmnop");
}

test "trace problems list the newest kept failures the windows no longer hold" {
    const compactor = @import("../compactor/compactor.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    // More failures of each kind than the problems section shows, then enough successes to fill every window.
    const failures = @max(network_problems_shown, compaction_problems_shown, model_catalog_problems_shown) + 2;
    for (0..failures) |index| {
        var call: diagnostics.NetworkCall = .{ .started_at_ms = 1_000, .status = 500, .step_id = index + 1 };
        call.setModel("provider/model-a");
        diagnostics.recordNetworkCall(call);
        compactor.traceFailure(.{ .turn_id = index + 1 }, .summary_incomplete, "attempt={d}", .{index + 1});
        diagnostics.recordModelCatalogEvent(true, .image_gate, "model=m{d}", .{index + 1});
    }
    const fills = @max(diagnostics.network_ring_capacity, diagnostics.compaction_ring_capacity, diagnostics.model_catalog_ring_capacity);
    for (0..fills) |index| {
        diagnostics.recordNetworkCall(.{ .started_at_ms = 2_000, .status = 200 });
        compactor.traceEvent(.{ .turn_id = 9 }, .decision, "index={d}", .{index});
        diagnostics.recordModelCatalogEvent(false, .lookup, "outcome=missing_entry model=n{d}", .{index});
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetworkProblems(&w.records, 0);
    try writeCompactionProblems(&w.records, 0);
    try writeModelCatalogProblems(&w.records);
    var trace = try w.trace();
    defer trace.deinit();
    const shown = network_problems_shown + compaction_problems_shown + model_catalog_problems_shown;
    try std.testing.expectEqual(shown, trace.count("problem"));
    // Each kind lists its newest first.
    var at: usize = 0;
    for (0..network_problems_shown) |index| {
        const problem = try trace.nth("problem", at + index);
        try std.testing.expectEqualStrings("network_call", try testString(problem, "kind"));
        const call = try testObject(problem, "call");
        try std.testing.expectEqual(@as(i64, @intCast(failures - index)), try testInt(call, "step_id"));
        try std.testing.expectEqual(@as(i64, 500), try testInt(call, "status"));
    }
    at += network_problems_shown;
    for (0..compaction_problems_shown) |index| {
        const problem = try trace.nth("problem", at + index);
        try std.testing.expectEqualStrings("compaction", try testString(problem, "kind"));
        try std.testing.expectEqual(@as(i64, @intCast(failures - index)), try testInt(problem, "turn_id"));
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.mem.print(&buf, "attempt={d}", .{failures - index}), try testString(problem, "detail"));
    }
    at += compaction_problems_shown;
    for (0..model_catalog_problems_shown) |index| {
        const problem = try trace.nth("problem", at + index);
        try std.testing.expectEqualStrings("model_catalog", try testString(problem, "kind"));
        try std.testing.expectEqualStrings("image_gate", try testString(problem, "event"));
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.mem.print(&buf, "model=m{d}", .{failures - index}), try testString(problem, "detail"));
    }
}

test "trace problems list replies cut off at their output limit and what fx did next" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    // A cut reply's network call succeeded, so it is no network problem.
    diagnostics.recordNetworkCall(.{ .started_at_ms = 1_000, .status = 200 });
    diagnostics.recordOutputLimitStop(.{
        .model = "google/gemini-4-neon",
        .subagent_id = 110,
        .turn_id = 429,
        .step_id = 11490,
        .output_limit = 32_768,
        .raised_to = 65_536,
        .output_tokens = 32_768,
        .complete_calls = 6,
        .cut_calls = 1,
        .in_a_row = 1,
        .cut_tool = "edit_file",
        .action = .ran_complete_calls,
    });
    diagnostics.recordOutputLimitStop(.{
        .model = "google/gemini-4-neon",
        .turn_id = 430,
        .step_id = 11600,
        .output_limit = null,
        .raised_to = null,
        .output_tokens = null,
        .complete_calls = 0,
        .cut_calls = 1,
        .in_a_row = 3,
        .cut_tool = null,
        .action = .ended_turn,
    });

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetworkProblems(&w.records, 0);
    try writeOutputLimitProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(usize, 2), trace.count("problem"));
    // The newest first.
    const ended = try trace.nth("problem", 0);
    try std.testing.expectEqualStrings("output_limit", try testString(ended, "kind"));
    try std.testing.expectEqualStrings("ended_turn", try testString(ended, "action"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(ended, "in_a_row"));
    try std.testing.expect(ended.get("max_output_tokens") == null);
    try std.testing.expect(ended.get("subagent_id") == null);
    try std.testing.expect(ended.get("cut_tool") == null);
    const ran = try trace.nth("problem", 1);
    try std.testing.expectEqualStrings("ran_complete_calls", try testString(ran, "action"));
    try std.testing.expectEqualStrings("google/gemini-4-neon", try testString(ran, "model"));
    try std.testing.expectEqual(@as(i64, 110), try testInt(ran, "subagent_id"));
    try std.testing.expectEqual(@as(i64, 32_768), try testInt(ran, "max_output_tokens"));
    try std.testing.expectEqual(@as(i64, 32_768), try testInt(ran, "output_tokens"));
    try std.testing.expectEqual(@as(i64, 65_536), try testInt(ran, "raised_to"));
    try std.testing.expectEqual(@as(i64, 6), try testInt(ran, "complete_tool_calls"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(ran, "cut_tool_calls"));
    try std.testing.expectEqualStrings("edit_file", try testString(ran, "cut_tool"));
}

test "trace failures count the session's failures past what is kept" {
    const compactor = @import("../compactor/compactor.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const StubApp = struct {};
    var stub: StubApp = .{};

    // One failure more than each kept list holds; the oldest is the one
    // dropped.
    for (0..diagnostics.failed_network_call_capacity + 1) |index| {
        diagnostics.recordNetworkCall(.{ .started_at_ms = 1_000, .status = 502, .step_id = index + 1 });
    }
    for (0..diagnostics.failed_compaction_event_capacity + 1) |index| {
        compactor.traceFailure(.{ .turn_id = index + 1 }, .summary_incomplete, "attempt={d}", .{index + 1});
    }
    for (0..diagnostics.failed_model_catalog_event_capacity + 1) |index| {
        diagnostics.recordModelCatalogEvent(true, .image_gate, "model=m{d}", .{index + 1});
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    try writeCompaction(&w.records, 0);
    try writeModelCatalog(&w.records, &stub);
    var trace = try w.trace();
    defer trace.deinit();

    const network = try trace.one("network");
    try std.testing.expectEqual(@as(i64, diagnostics.failed_network_call_capacity), try testInt(network, "kept_failures"));
    try std.testing.expectEqual(@as(i64, diagnostics.failed_network_call_capacity + 1), try testInt(try testObject(network, "session"), "errors"));
    try std.testing.expectEqual(diagnostics.failed_network_call_capacity, trace.count("failed_network_call"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(try trace.nth("failed_network_call", 0), "step_id"));

    const compaction = try trace.one("compaction");
    try std.testing.expectEqual(@as(i64, diagnostics.failed_compaction_event_capacity), try testInt(compaction, "kept_failures"));
    try std.testing.expectEqual(@as(i64, diagnostics.failed_compaction_event_capacity + 1), try testInt(compaction, "session_failures"));
    try std.testing.expectEqual(diagnostics.failed_compaction_event_capacity, trace.count("failed_compaction_event"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(try trace.nth("failed_compaction_event", 0), "sequence"));

    const catalog = try trace.one("model_catalog");
    try std.testing.expectEqual(@as(i64, diagnostics.failed_model_catalog_event_capacity), try testInt(catalog, "kept_failures"));
    try std.testing.expectEqual(@as(i64, diagnostics.failed_model_catalog_event_capacity + 1), try testInt(catalog, "session_failures"));
    try std.testing.expectEqual(diagnostics.failed_model_catalog_event_capacity, trace.count("failed_model_catalog_event"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(try trace.nth("failed_model_catalog_event", 0), "sequence"));
}

test "trace says when no failure was kept" {
    const compactor = @import("../compactor/compactor.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const StubApp = struct {};
    var stub: StubApp = .{};

    diagnostics.recordNetworkCall(.{ .started_at_ms = 1_000, .status = 200 });
    compactor.traceEvent(.{ .turn_id = 1 }, .decision, "decision=no_op", .{});
    diagnostics.recordModelCatalogEvent(false, .load, "outcome=ready entries={d}", .{3});

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    try writeCompaction(&w.records, 0);
    try writeModelCatalog(&w.records, &stub);
    try writeNetworkProblems(&w.records, 0);
    try writeCompactionProblems(&w.records, 0);
    try writeModelCatalogProblems(&w.records);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(i64, 0), try testInt(try trace.one("network"), "kept_failures"));
    for ([_][]const u8{ "compaction", "model_catalog" }) |record_type| {
        const summary = try trace.one(record_type);
        try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "kept_failures"));
        try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "session_failures"));
    }
    for ([_][]const u8{ "failed_network_call", "failed_compaction_event", "failed_model_catalog_event", "problem" }) |record_type| {
        try std.testing.expectEqual(@as(usize, 0), trace.count(record_type));
    }
}

test "a trace of one chat lists and counts only that chat's records and those that name no chat" {
    const compactor = @import("../compactor/compactor.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const mine = diagnostics.openChat();
    const other = diagnostics.openChat();
    defer diagnostics.closeChat(mine);
    defer diagnostics.closeChat(other);
    // The other chat fails a model call, a tool call, and a compaction, and
    // gets a review; this chat only succeeds. A call that names no chat is in
    // both traces.
    diagnostics.recordNetworkCall(.{ .started_at_ms = 1_000, .status = 503, .turn_id = 7, .chat = other });
    diagnostics.recordNetworkCall(.{ .started_at_ms = 2_000, .status = 200, .turn_id = 8, .chat = mine });
    diagnostics.recordNetworkCall(.{ .started_at_ms = 3_000, .status = 200, .chat = 0 });
    diagnostics.recordToolCallResult(.{ .name = "read_file", .arguments_json = "{}", .model_output = "missing", .outcome = .tool_failed, .started_at_ms = 1_000, .call_id = "other_read", .chat = other });
    diagnostics.recordToolCallResult(.{ .name = "read_file", .arguments_json = "{}", .model_output = "ok", .outcome = .succeeded, .started_at_ms = 2_000, .call_id = "my_read", .chat = mine });
    compactor.traceFailure(.{ .turn_id = 7, .chat = other }, .summary_incomplete, "attempt={d}", .{1});
    diagnostics.recordAutoReview(.{ .outcome = .caution, .call_id = "other_read", .tool_name = "read_file", .at_ms = 1_000, .chat = other });
    diagnostics.recordSubagentTurnStart(.{ .subagent_id = 3, .chat = other, .session_id = "child_of_other", .model = "m", .effort = "auto", .prompt = "p", .started_at_ms = 1_000 });

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, mine, false);
    try writeToolCalls(&w.records, &.{}, null, mine, false);
    try writeCompaction(&w.records, mine);
    try writeAutoReviews(&w.records, mine);
    try writeSubagents(&w.records, &struct {}{}, .read_when_free, mine);
    try writeNetworkProblems(&w.records, mine);
    try writeToolProblems(&w.records, mine);
    try writeCompactionProblems(&w.records, mine);
    var trace = try w.trace();
    defer trace.deinit();

    const network = try trace.one("network");
    try std.testing.expectEqual(@as(i64, 2), try testInt(network, "retained"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(network, "errors"));
    // Its totals count the call that names no chat, which its trace lists.
    try std.testing.expectEqual(@as(i64, 2), try testInt(try testObject(network, "session"), "calls"));
    try std.testing.expect(try testBool(network, "complete"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(network, "turns_retained"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("failed_network_call"));
    const tools = try trace.one("tool_calls");
    try std.testing.expectEqual(@as(i64, 1), try testInt(tools, "retained"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(try testObject(tools, "session"), "calls"));
    try std.testing.expectEqualStrings("my_read", try testString(try trace.one("tool_call"), "call_id"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("failed_tool_call"));
    const compaction = try trace.one("compaction");
    try std.testing.expectEqual(@as(i64, 0), try testInt(compaction, "retained"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(compaction, "session_failures"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(try trace.one("auto_reviews"), "reviews"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(try trace.one("subagents"), "turns_total"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("problem"));

    // The other chat's trace has its own failures and totals.
    const theirs = try TestWriter.create();
    defer theirs.destroy();
    try writeNetwork(&theirs.records, other, false);
    try writeToolProblems(&theirs.records, other);
    var their_trace = try theirs.trace();
    defer their_trace.deinit();
    const their_session = try testObject(try their_trace.one("network"), "session");
    try std.testing.expectEqual(@as(i64, 1), try testInt(their_session, "errors"));
    try std.testing.expectEqual(@as(usize, 1), their_trace.count("failed_network_call"));
    try std.testing.expectEqualStrings("other_read", try testString(try testObject(try their_trace.one("problem"), "call"), "call_id"));
}

test "a request that steering replaced is not a failed call, and the network record counts it as replaced" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var steered: diagnostics.NetworkCall = .{ .started_at_ms = 1_000, .turn_id = 3, .step_id = 1, .try_number = 1 };
    steered.setError("Cancelled");
    diagnostics.recordNetworkCall(steered);
    diagnostics.markNetworkCallReplacedBySteering(3, 1, 0);
    diagnostics.recordNetworkCall(.{ .started_at_ms = 2_000, .status = 200, .turn_id = 3, .step_id = 2, .try_number = 1, .disposition = .completed });

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    try writeNetworkProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("network");
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "ok"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "errors"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "replaced"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(try testObject(summary, "session"), "replaced"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(try testObject(summary, "session"), "errors"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "kept_failures"));
    const replaced = try trace.nth("network_call", 0);
    try std.testing.expectEqualStrings("replaced_by_steering", try testString(replaced, "outcome"));
    try std.testing.expectEqualStrings("Cancelled", try testString(replaced, "error"));
    try std.testing.expect(replaced.get("recovered_on_try") == null);
    try std.testing.expectEqual(@as(usize, 0), trace.count("failed_network_call"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("problem"));
}

test "a trace names each stop key of its chat, what it stopped, and whose screen took it" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const mine: u64 = 7;
    const other: u64 = 8;
    diagnostics.recordKeyStop(.{ .key = .esc_esc, .esc_gap_ms = 180, .stopped = .turn, .turn_id = 4, .chat = mine });
    diagnostics.recordKeyStop(.{ .key = .ctrl_c, .stopped = .turn, .turn_id = 9, .chat = other });
    diagnostics.recordKeyStop(.{ .key = .ctrl_c, .stopped = .nothing, .subagent_id = 2, .chat = mine });

    const w = try TestWriter.create();
    defer w.destroy();
    try writeKeyStops(&w.records, mine);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("key_stops");
    try std.testing.expectEqual(@as(i64, 2), try testInt(summary, "retained"));
    // The format notes above promise at most 16.
    try std.testing.expectEqual(@as(i64, 16), try testInt(summary, "capacity"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "overwritten_before"));
    try std.testing.expectEqual(@as(usize, 2), trace.count("key_stop"));
    const esc = try trace.nth("key_stop", 0);
    try std.testing.expectEqualStrings("esc_esc", try testString(esc, "key"));
    try std.testing.expectEqual(@as(i64, 180), try testInt(esc, "esc_gap_ms"));
    try std.testing.expectEqualStrings("turn", try testString(esc, "stopped"));
    try std.testing.expectEqualStrings("parent", try testString(esc, "source"));
    try std.testing.expectEqual(@as(i64, 4), try testInt(esc, "turn_id"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(esc, "sequence"));
    const late = try trace.nth("key_stop", 1);
    try std.testing.expectEqualStrings("ctrl_c", try testString(late, "key"));
    try std.testing.expect(late.get("esc_gap_ms") == null);
    try std.testing.expectEqualStrings("nothing", try testString(late, "stopped"));
    try std.testing.expectEqualStrings("subagent", try testString(late, "source"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(late, "subagent_id"));
    try std.testing.expect(late.get("turn_id") == null);

    // A session with no stop key says so, rather than leaving the record out.
    diagnostics.resetForTest();
    const empty = try TestWriter.create();
    defer empty.destroy();
    try writeKeyStops(&empty.records, mine);
    var empty_trace = try empty.trace();
    defer empty_trace.deinit();
    try std.testing.expectEqual(@as(i64, 0), try testInt(try empty_trace.one("key_stops"), "retained"));
    try std.testing.expectEqual(@as(usize, 0), empty_trace.count("key_stop"));
}

test "a reply a provider error event ended names the provider's words and the cause that decided its retry" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var refused: diagnostics.NetworkCall = .{
        .started_at_ms = 1_000,
        .status = 200,
        .turn_id = 2,
        .step_id = 4,
        .try_number = 1,
        .disposition = .provider_failure,
        .failure_cause = .non_retryable,
    };
    refused.setGatewayErrorMessage("cyber_policy: This content was flagged for possible cybersecurity risk.");
    diagnostics.recordNetworkCall(refused);
    // A reply that answered has no cause.
    diagnostics.recordNetworkCall(.{ .started_at_ms = 2_000, .status = 200, .turn_id = 2, .step_id = 5, .try_number = 1, .disposition = .completed });

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    var trace = try w.trace();
    defer trace.deinit();
    const failed = try trace.one("failed_network_call");
    try std.testing.expectEqualStrings("provider_failure", try testString(failed, "outcome"));
    try std.testing.expectEqualStrings("non_retryable", try testString(failed, "failure_cause"));
    try std.testing.expectEqualStrings("cyber_policy: This content was flagged for possible cybersecurity risk.", try testString(failed, "gateway_error"));
    try std.testing.expect((try trace.nth("network_call", 1)).get("failure_cause") == null);
}

test "a reply cut off with status 200 is a failed try, and names the later try that answered" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    // Try 1 streamed and stopped before its finish; fx sent the request again
    // and try 2 answered. A compaction call of the same step names no try.
    diagnostics.recordNetworkCall(.{ .started_at_ms = 1_000, .status = 200, .turn_id = 3, .step_id = 5, .try_number = 1, .disposition = .interrupted });
    diagnostics.recordNetworkCall(.{ .started_at_ms = 1_500, .status = 200, .turn_id = 3, .step_id = 5, .disposition = .completed });
    diagnostics.recordNetworkCall(.{ .started_at_ms = 2_000, .status = 200, .turn_id = 3, .step_id = 5, .try_number = 2, .disposition = .completed });
    // A step whose failed try nothing answered names no recovery.
    diagnostics.recordNetworkCall(.{ .started_at_ms = 3_000, .status = 200, .turn_id = 3, .step_id = 6, .try_number = 1, .disposition = .provider_failure });

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    try writeNetworkProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("network");
    try std.testing.expectEqual(@as(i64, 2), try testInt(summary, "ok"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(summary, "errors"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(try testObject(summary, "session"), "errors"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(summary, "kept_failures"));

    const cut = try trace.nth("failed_network_call", 0);
    try std.testing.expectEqualStrings("interrupted", try testString(cut, "outcome"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(cut, "try"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(cut, "recovered_on_try"));
    const unrecovered = try trace.nth("failed_network_call", 1);
    try std.testing.expectEqualStrings("provider_failure", try testString(unrecovered, "outcome"));
    try std.testing.expect(unrecovered.get("recovered_on_try") == null);
    // The answer and the compaction call carry no outcome, and only the
    // turn's own sends name a try.
    const answer = try trace.nth("network_call", 2);
    try std.testing.expect(answer.get("outcome") == null);
    try std.testing.expectEqual(@as(i64, 2), try testInt(answer, "try"));
    try std.testing.expect((try trace.nth("network_call", 1)).get("try") == null);

    // The newest failure comes first among the problems; each keeps its own words.
    try std.testing.expectEqual(@as(usize, 2), trace.count("problem"));
    const problem_cut = try testObject(try trace.nth("problem", 1), "call");
    try std.testing.expectEqualStrings("interrupted", try testString(problem_cut, "outcome"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(problem_cut, "recovered_on_try"));
}

test "a resumed session's trace says its records begin in this process and never claims complete coverage" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const w = try TestWriter.create();
    defer w.destroy();
    // No call ran yet in this process, though the session saved six turns.
    try writeCoverage(&w.records, .{ .turns = 6, .saved_at_ms = 1_700_000_000_000 });
    try writeNetwork(&w.records, 0, true);
    try writeToolCalls(&w.records, &.{}, null, 0, true);
    var trace = try w.trace();
    defer trace.deinit();
    const coverage = try trace.one("coverage");
    try std.testing.expectEqualStrings("this_process", try testString(coverage, "covers"));
    try std.testing.expectEqualStrings("this_process", try testString(coverage, "turn_ids"));
    try std.testing.expectEqual(@as(i64, 6), try testInt(coverage, "restored_turns"));
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), try testInt(coverage, "restored_saved_at_ms"));
    for ([_][]const u8{ "network", "tool_calls" }) |section| {
        const summary = try trace.one(section);
        try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "retained"));
        try std.testing.expect(!try testBool(summary, "complete"));
        try std.testing.expect(try testBool(summary, "restored_history"));
    }

    // A session that started here says nothing was restored.
    const fresh = try TestWriter.create();
    defer fresh.destroy();
    try writeCoverage(&fresh.records, null);
    try writeNetwork(&fresh.records, 0, false);
    var fresh_trace = try fresh.trace();
    defer fresh_trace.deinit();
    try std.testing.expect((try fresh_trace.one("coverage")).get("restored_turns") == null);
    try std.testing.expect(try testBool(try fresh_trace.one("network"), "complete"));
    try std.testing.expect(!try testBool(try fresh_trace.one("network"), "restored_history"));
}

test "a trace lists the chat's calls in flight with their owner, phase, age, progress, and deadline" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const waiting = diagnostics.beginInFlight(.{ .kind = .model_request, .chat = 5, .turn_id = 2, .step_id = 4, .try_number = 1, .name = "openai/gpt-5", .started_at_ms = 10_000, .deadline_at_ms = 70_000 });
    defer diagnostics.endInFlight(waiting);
    const streaming = diagnostics.beginInFlight(.{ .kind = .model_request, .chat = 5, .subagent_id = 3, .name = "openai/gpt-5-mini", .started_at_ms = 11_000 });
    defer diagnostics.endInFlight(streaming);
    diagnostics.inFlightProgress(streaming, 11_400, true);
    diagnostics.inFlightProgress(streaming, 11_900, false);
    const command = diagnostics.beginInFlight(.{ .kind = .tool_call, .chat = 5, .name = "shell", .call_id = "call_sleep", .started_at_ms = 12_000 });
    defer diagnostics.endInFlight(command);
    // Another chat's call is not this chat's.
    const other = diagnostics.beginInFlight(.{ .kind = .tool_call, .chat = 6, .name = "read_file", .call_id = "theirs", .started_at_ms = 12_500 });
    defer diagnostics.endInFlight(other);

    const w = try TestWriter.create();
    defer w.destroy();
    try writeInFlight(&w.records, 5, 13_000);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("in_flight_calls");
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "count"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "untracked"));

    const first = try trace.nth("in_flight", 0);
    try std.testing.expectEqualStrings("model_request", try testString(first, "kind"));
    try std.testing.expectEqualStrings("waiting_for_output", try testString(first, "phase"));
    try std.testing.expectEqualStrings("parent", try testString(first, "source"));
    try std.testing.expectEqual(@as(i64, 3_000), try testInt(first, "age_ms"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(first, "try"));
    try std.testing.expectEqual(@as(i64, 70_000), try testInt(first, "deadline_at_ms"));
    try std.testing.expect(first.get("last_progress_at_ms") == null);
    const second = try trace.nth("in_flight", 1);
    try std.testing.expectEqualStrings("streaming", try testString(second, "phase"));
    try std.testing.expectEqualStrings("subagent", try testString(second, "source"));
    try std.testing.expectEqual(@as(i64, 11_400), try testInt(second, "first_output_at_ms"));
    try std.testing.expectEqual(@as(i64, 11_900), try testInt(second, "last_progress_at_ms"));
    const third = try trace.nth("in_flight", 2);
    try std.testing.expectEqualStrings("tool_call", try testString(third, "kind"));
    try std.testing.expectEqualStrings("running", try testString(third, "phase"));
    try std.testing.expectEqualStrings("call_sleep", try testString(third, "call_id"));
    try std.testing.expectEqual(@as(i64, 1_000), try testInt(third, "age_ms"));
}

test "a chat that keeps no totals says so and never claims complete coverage" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    // A chat number that was never opened keeps no totals, as a chat opened
    // while the table was full does.
    const unopened: u64 = std.math.maxInt(u64);
    diagnostics.recordNetworkCall(.{ .started_at_ms = 1_000, .status = 200, .chat = unopened });
    diagnostics.recordToolCallResult(.{ .name = "read_file", .arguments_json = "{}", .model_output = "ok", .outcome = .succeeded, .started_at_ms = 1_000, .chat = unopened });
    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, unopened, false);
    try writeToolCalls(&w.records, &.{}, null, unopened, false);
    var trace = try w.trace();
    defer trace.deinit();
    for ([_][]const u8{ "network", "tool_calls" }) |section| {
        const summary = try trace.one(section);
        try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "retained"));
        try std.testing.expect(!try testBool(summary, "complete"));
        const session = try testObject(summary, "session");
        try std.testing.expectEqualStrings("unavailable", try testString(session, "status"));
        try std.testing.expectEqualStrings("too_many_chats", try testString(session, "reason"));
    }
}

test "trace network section reports session totals and window coverage" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    // More calls than the ring holds, so coverage must admit the eviction.
    var i: u64 = 0;
    while (i < diagnostics.network_ring_capacity + 2) : (i += 1) {
        var call: diagnostics.NetworkCall = .{
            .started_at_ms = 1_000 + @as(i64, @intCast(i)) * 1_000,
            .duration_ms = 100,
            .status = if (i == 0) 500 else 200,
            .turn_id = if (i < 2) 1 else 2,
        };
        call.setModel("openai/gpt-5.6-sol");
        diagnostics.recordNetworkCall(call);
    }
    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    var trace = try w.trace();
    defer trace.deinit();
    const total = diagnostics.network_ring_capacity + 2;
    const summary = try trace.one("network");
    try std.testing.expectEqual(@as(i64, diagnostics.network_ring_capacity), try testInt(summary, "retained"));
    const session = try testObject(summary, "session");
    try std.testing.expectEqual(@as(i64, total), try testInt(session, "calls"));
    try std.testing.expectEqual(@as(i64, total - 1), try testInt(session, "ok"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(session, "errors"));
    try std.testing.expectEqual(@as(i64, total * 100), try testInt(session, "total_ms"));
    try std.testing.expect(!try testBool(summary, "complete"));
    try std.testing.expectEqual(@as(i64, 3_000), try testInt(summary, "oldest_retained_at_ms"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(summary, "turns_retained"));
    const turn_one = try trace.nth("network_turn", 0);
    try std.testing.expectEqual(@as(i64, 1), try testInt(turn_one, "turn_id"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(turn_one, "calls"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(turn_one, "errors"));
    const turn_two = try trace.nth("network_turn", 1);
    try std.testing.expectEqual(@as(i64, diagnostics.network_ring_capacity), try testInt(turn_two, "calls"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(turn_two, "errors"));
    try std.testing.expectEqual(diagnostics.network_ring_capacity, trace.count("network_call"));
}

test "trace network section states complete coverage when nothing was evicted" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const empty = try TestWriter.create();
    defer empty.destroy();
    try writeNetwork(&empty.records, 0, false);
    var empty_trace = try empty.trace();
    defer empty_trace.deinit();
    const none = try empty_trace.one("network");
    try std.testing.expectEqual(@as(i64, 0), try testInt(none, "retained"));
    try std.testing.expect(try testBool(none, "complete"));
    try expectAbsent(none, "avg_ms");
    try expectAbsent(none, "min_ms");

    diagnostics.recordNetworkCall(.{ .started_at_ms = 5_000, .duration_ms = 10, .status = 200, .turn_id = 3 });
    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("network");
    try std.testing.expectEqual(@as(i64, 1), try testInt(try testObject(summary, "session"), "calls"));
    try std.testing.expect(try testBool(summary, "complete"));
    try expectAbsent(summary, "oldest_retained_at");
}

test "trace tool section reports session totals and window coverage" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    // The first call fails the way a tool does; the later ones push it out of
    // the window.
    diagnostics.recordToolCallResult(.{
        .name = "shell",
        .arguments_json = "{}",
        .model_output = "refused",
        .outcome = .rejected,
        .started_at_ms = io_mod.milliTimestamp() - 50,
    });
    var i: u64 = 1;
    while (i < diagnostics.tool_call_ring_capacity + 2) : (i += 1) {
        var call: diagnostics.ToolCallMetric = .{
            .started_at_ms = 1_000 + @as(i64, @intCast(i)) * 100,
            .duration_ms = 50,
            .outcome = .succeeded,
        };
        call.setName("shell");
        diagnostics.recordToolCall(call);
    }
    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    var trace = try w.trace();
    defer trace.deinit();
    const total = diagnostics.tool_call_ring_capacity + 2;
    const summary = try trace.one("tool_calls");
    const session = try testObject(summary, "session");
    try std.testing.expectEqual(@as(i64, total), try testInt(session, "calls"));
    const session_outcomes = try testObject(session, "outcomes");
    try std.testing.expectEqual(@as(i64, total - 1), try testInt(session_outcomes, "succeeded"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(session_outcomes, "rejected"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(session_outcomes, "runtime_failed"));
    // The session total counts the failure the window no longer holds.
    const failed_ms = try testInt(try trace.one("failed_tool_call"), "duration_ms");
    try std.testing.expect(failed_ms >= 50);
    try std.testing.expectEqual(@as(i64, (total - 1) * 50) + failed_ms, try testInt(session, "total_ms"));
    try std.testing.expect(!try testBool(summary, "complete"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(try testObject(summary, "outcomes"), "rejected"));

    diagnostics.resetForTest();
    var ok_call: diagnostics.ToolCallMetric = .{ .started_at_ms = 9_000, .duration_ms = 5, .outcome = .succeeded };
    ok_call.setName("read_file");
    diagnostics.recordToolCall(ok_call);
    const fresh = try TestWriter.create();
    defer fresh.destroy();
    try writeToolCalls(&fresh.records, &.{}, null, 0, false);
    var fresh_trace = try fresh.trace();
    defer fresh_trace.deinit();
    try std.testing.expect(try testBool(try fresh_trace.one("tool_calls"), "complete"));
}

fn recordTraceTestCall(
    name: []const u8,
    outcome: diagnostics.ToolCallOutcome,
    call_id: []const u8,
    arguments_json: []const u8,
    model_output: []const u8,
) void {
    diagnostics.recordToolCallResult(.{
        .name = name,
        .arguments_json = arguments_json,
        .model_output = model_output,
        .outcome = outcome,
        .started_at_ms = io_mod.milliTimestamp(),
        .call_id = call_id,
        .dir = "/Users/example/project",
    });
}

/// A failed shell run that `tool_runtime` resolved to the user's startup
/// files, as it records one.
fn recordTraceTestRun(call_id: []const u8, arguments_json: []const u8, model_output: []const u8) void {
    diagnostics.recordToolCallResult(.{
        .name = "shell",
        .arguments_json = arguments_json,
        .model_output = model_output,
        .outcome = .command_failed,
        .started_at_ms = io_mod.milliTimestamp(),
        .call_id = call_id,
        .dir = "/Users/example/project",
        .reads_startup_files = true,
    });
}

fn traceTestShellView(state: []const u8) shell_snapshot.TraceView {
    var view: shell_snapshot.TraceView = .{ .state = state, .dirty = false, .names_total = 7 };
    view.redefined_buf[0] = .{ .name = "cat", .kind = .function };
    view.redefined_buf[1] = .{ .name = "ls", .kind = .alias };
    @memcpy(view.redefined_buf[1].target_buf[0..3], "eza");
    view.redefined_buf[1].target_len = 3;
    view.redefined_len = 2;
    return view;
}

/// A record's `redefined` list as `<name> <kind>[ <alias_of>];` entries.
fn testRedefined(arena: std.mem.Allocator, record: std.json.ObjectMap) ![]const u8 {
    const value = record.get("redefined") orelse return fieldProblem("redefined", error.TestFieldMissing);
    if (value != .array) return fieldProblem("redefined", error.TestFieldNotArray);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (value.array.items) |item| {
        try out.writer.print("{s} {s}", .{ try testString(item.object, "name"), try testString(item.object, "kind") });
        if (item.object.get("alias_of")) |target| try out.writer.print(" {s}", .{target.string});
        try out.writer.writeByte(';');
    }
    return out.written();
}

test "trace keeps a failed call whole in its own record after the window moves on" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    // Longer than the kept 8 KiB, so the record keeps its head and its tail.
    const output = try std.mem.concat(alloc, u8, &.{ "no such dir \x1b[31mred\x1b[0m \xff\n", text_utils.repeat("z", 9000), "\nOUTPUT_TAIL_MARKER" });
    defer alloc.free(output);
    recordTraceTestRun(
        "call_failed",
        "{\"action\":\"run\",\"command\":\"ls -d missing\\ncat notes\\nAI_GATEWAY_API_KEY=abcdefghijklmnop exit 2\"}",
        output,
    );
    for (0..diagnostics.tool_call_ring_capacity) |_| recordTraceTestCall("shell", .succeeded, "call_ok", "{}", "ok");

    const view = traceTestShellView("ready");
    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, &view, 0, false);
    var trace = try w.trace();
    defer trace.deinit();
    try expectNotIn(w.out.written(), "abcdefghijklmnop");
    // JSON escapes the terminal escape, so no line holds an ESC byte.
    try expectNotIn(w.out.written(), "\x1b");

    const summary = try trace.one("tool_calls");
    try std.testing.expect(!try testBool(summary, "complete"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "failed_retained"));
    try std.testing.expect(try testBool(summary, "failed_complete"));

    const failed = try trace.one("failed_tool_call");
    _ = try testString(failed, "at");
    try std.testing.expectEqualStrings("shell", try testString(failed, "name"));
    try std.testing.expectEqualStrings("command_failed", try testString(failed, "outcome"));
    try std.testing.expectEqualStrings("parent", try testString(failed, "source"));
    try std.testing.expectEqualStrings("call_failed", try testString(failed, "call_id"));
    try std.testing.expectEqualStrings("/Users/example/project", try testString(failed, "dir"));
    // `cat` follows a JSON `\n` escape, which separates words.
    try std.testing.expectEqualStrings("cat function;ls alias eza;", try testRedefined(trace.arena.allocator(), failed));
    const args = try testString(failed, "args");
    try std.testing.expect(std.mem.find(u8, args, "ls -d missing") != null);
    try std.testing.expect(std.mem.find(u8, args, "AI_GATEWAY_API_KEY=[redacted]") != null);
    try expectAbsent(failed, "args_omitted_bytes");
    try expectAbsent(failed, "args_tail");
    try expectStartsWith(try testString(failed, "result"), "no such dir \x1b[31mred\x1b[0m \\xff\nzzz");
    // The tail starts inside the one long run of `z`, and a tail holds no
    // part of a run its start splits, so it begins at the last line.
    const kept_bytes = @typeInfo(@FieldType(diagnostics.KeptText, "buf")).array.len;
    const result_tail = try testString(failed, "result_tail");
    try std.testing.expectEqualStrings("\nOUTPUT_TAIL_MARKER", result_tail);
    try std.testing.expectEqual(@as(i64, @intCast(output.len)), try testInt(failed, "result_bytes"));
    try std.testing.expectEqual(
        @as(i64, @intCast(output.len - kept_bytes / 2 - result_tail.len)),
        try testInt(failed, "result_omitted_bytes"),
    );

    // The window has moved past the failed call.
    try std.testing.expectEqual(diagnostics.tool_call_ring_capacity, trace.count("tool_call"));
    for (0..diagnostics.tool_call_ring_capacity) |index| {
        const call = try trace.nth("tool_call", index);
        try std.testing.expectEqualStrings("call_ok", try testString(call, "call_id"));
        try expectAbsent(call, "failure_kept");
    }
}

test "trace marks a window call whose failure is kept" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    recordTraceTestCall("read_file", .tool_failed, "call_missing", "{\"path\":\"missing.txt\"}", "not found");
    recordTraceTestCall("read_file", .succeeded, "call_ok", "{}", "ok");
    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    var trace = try w.trace();
    defer trace.deinit();

    const window_failure = try trace.nth("tool_call", 0);
    try std.testing.expectEqualStrings("call_missing", try testString(window_failure, "call_id"));
    try std.testing.expect(try testBool(window_failure, "failure_kept"));
    const window_success = try trace.nth("tool_call", 1);
    try std.testing.expectEqualStrings("call_ok", try testString(window_success, "call_id"));
    try expectAbsent(window_success, "failure_kept");

    const kept = try trace.one("failed_tool_call");
    try std.testing.expectEqualStrings("call_missing", try testString(kept, "call_id"));
    try std.testing.expectEqualStrings("{\"path\":\"missing.txt\"}", try testString(kept, "args"));
    try std.testing.expectEqualStrings("not found", try testString(kept, "result"));
    // Without a shell view, a failure names no redefined commands.
    try expectAbsent(kept, "redefined");
}

test "trace names redefined commands only for a failed call recorded as reading the startup files" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    recordTraceTestRun("call_user", "{\"action\":\"run\",\"command\":\"ls -d missing .\"}", "exit 1");
    // `tool_runtime` records these as reading no startup files: a clean
    // profile, a clean start, and an interact call, which runs no command.
    // Each names `ls` all the same.
    recordTraceTestCall("shell", .command_failed, "call_clean", "{\"action\":\"run\",\"command\":\"ls -d missing .\",\"profile\":\"clean\"}", "exit 1");
    recordTraceTestCall(
        "shell",
        .command_failed,
        "call_named_shell",
        "{\"action\":\"run\",\"tty\":true,\"command\":\"ls -d missing .\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/sh\",\"clean_start\":true}}",
        "exit 1",
    );
    recordTraceTestCall(
        "shell",
        .tool_failed,
        "call_interact",
        "{\"action\":\"interact\",\"session_id\":\"missing\",\"chars\":\"ls -d /missing; exit 3\\n\"}",
        "no such session",
    );
    const view = traceTestShellView("ready");
    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, &view, 0, false);
    var trace = try w.trace();
    defer trace.deinit();

    try std.testing.expectEqual(@as(usize, 4), trace.count("failed_tool_call"));
    const user = try trace.nth("failed_tool_call", 0);
    try std.testing.expectEqualStrings("call_user", try testString(user, "call_id"));
    try std.testing.expectEqualStrings("ls alias eza;", try testRedefined(trace.arena.allocator(), user));
    for ([_][]const u8{ "call_clean", "call_named_shell", "call_interact" }, 1..) |call_id, index| {
        const call = try trace.nth("failed_tool_call", index);
        try std.testing.expectEqualStrings(call_id, try testString(call, "call_id"));
        try expectAbsent(call, "redefined");
    }
}

test "trace problems list a failure the window no longer holds" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    recordTraceTestCall("shell", .command_failed, "call_failed", "{}", "exit 2");
    for (0..diagnostics.tool_call_ring_capacity) |_| recordTraceTestCall("shell", .succeeded, "call_ok", "{}", "ok");
    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolProblems(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();

    const problem = try trace.one("problem");
    try std.testing.expectEqualStrings("tool_call", try testString(problem, "kind"));
    const call = try testObject(problem, "call");
    _ = try testString(call, "at");
    try std.testing.expectEqualStrings("shell", try testString(call, "name"));
    try std.testing.expectEqualStrings("command_failed", try testString(call, "outcome"));
    try std.testing.expectEqualStrings("call_failed", try testString(call, "call_id"));
}

test "trace shell record says how commands start and what startup files redefine" {
    var ready = traceTestShellView("ready");
    // An alias's first word can hold a secret, so `alias_of` is masked.
    const secret_target = "AI_GATEWAY_API_KEY=abcdefghijklmnop";
    ready.redefined_buf[2] = .{ .name = "curl", .kind = .alias };
    @memcpy(ready.redefined_buf[2].target_buf[0..secret_target.len], secret_target);
    ready.redefined_buf[2].target_len = secret_target.len;
    ready.redefined_len = 3;
    var failed = traceTestShellView("failed");
    failed.failure = "the login shell exited before reporting its state";

    const w = try TestWriter.create();
    defer w.destroy();
    try writeShell(&w.records, &ready, "/bin/zsh");
    try writeShell(&w.records, &failed, "/bin/bash");
    try writeShell(&w.records, &ready, "/usr/bin/fish");
    const starts = [_]struct { state: []const u8, dirty: bool, start: []const u8 }{
        .{ .state = "ready", .dirty = true, .start = "recapture" },
        .{ .state = "capturing", .dirty = false, .start = "capturing" },
        .{ .state = "empty", .dirty = false, .start = "not_started" },
    };
    for (starts) |case| {
        var view = traceTestShellView(case.state);
        view.dirty = case.dirty;
        try writeShell(&w.records, &view, "/bin/zsh");
    }
    var trace = try w.trace();
    defer trace.deinit();
    const arena = trace.arena.allocator();
    try expectNotIn(w.out.written(), "abcdefghijklmnop");

    const zsh = try trace.nth("shell", 0);
    try std.testing.expectEqualStrings("/bin/zsh", try testString(zsh, "login_shell"));
    try std.testing.expectEqualStrings("/bin/zsh", try testString(zsh, "runs"));
    try std.testing.expectEqualStrings("snapshot_replay", try testString(zsh, "start"));
    try std.testing.expectEqualStrings("/bin/zsh -f", try testString(zsh, "start_command"));
    const zsh_snapshot = try testObject(zsh, "snapshot");
    try std.testing.expectEqualStrings("ready", try testString(zsh_snapshot, "state"));
    try std.testing.expect(!try testBool(zsh_snapshot, "dirty"));
    try std.testing.expectEqual(@as(i64, 7), try testInt(zsh_snapshot, "names"));
    try expectAbsent(zsh_snapshot, "failure");
    try std.testing.expectEqualStrings(
        "cat function;ls alias eza;curl alias AI_GATEWAY_API_KEY=[redacted];",
        try testRedefined(arena, zsh),
    );

    const bash = try trace.nth("shell", 1);
    try std.testing.expectEqualStrings("full_startup", try testString(bash, "start"));
    try std.testing.expectEqualStrings("/bin/bash --login -O expand_aliases", try testString(bash, "start_command"));
    const bash_snapshot = try testObject(bash, "snapshot");
    try std.testing.expectEqualStrings("failed", try testString(bash_snapshot, "state"));
    try std.testing.expectEqualStrings("the login shell exited before reporting its state", try testString(bash_snapshot, "failure"));
    try expectAbsent(bash_snapshot, "dirty");
    // Without a snapshot, which commands are redefined is unknown.
    try expectAbsent(bash, "redefined");

    const fish = try trace.nth("shell", 2);
    try std.testing.expectEqualStrings("/usr/bin/fish", try testString(fish, "login_shell"));
    try expectStartsWith(try testString(fish, "runs"), "/bin/");

    for (starts, 3..) |case, index| {
        const record = try trace.nth("shell", index);
        try std.testing.expectEqualStrings(case.start, try testString(record, "start"));
        if (!std.mem.eql(u8, case.state, "ready")) try expectAbsent(record, "redefined");
    }
}

test "trace last shutdown reads a report or says why it cannot" {
    const cases = [_]struct { contents: ?[]const u8, status: []const u8 }{
        .{ .contents = null, .status = "none" },
        .{ .contents = "not json", .status = "unreadable" },
        .{ .contents = "[1,2]", .status = "unreadable" },
        .{ .contents = "\"text\"", .status = "unreadable" },
        .{ .contents = "{\"total_ms\":\"slow\",\"recorded_at_ms\":null,\"stages\":{\"name\":1}}", .status = "recorded" },
        // A time past year 9999 is left out instead of stopping fx.
        .{ .contents = "{\"recorded_at_ms\":9000000000000000000}", .status = "recorded" },
        .{ .contents = "{\"recorded_at_ms\":-9000000000000000000}", .status = "recorded" },
    };
    for (cases) |case| {
        const w = try TestWriter.create();
        defer w.destroy();
        try writeLastShutdown(&w.records, case.contents);
        var trace = try w.trace();
        defer trace.deinit();
        const record = try trace.one("last_shutdown");
        try std.testing.expectEqualStrings(case.status, try testString(record, "status"));
        try expectAbsent(record, "total_ms");
        try expectAbsent(record, "recorded_at");
        try expectAbsent(record, "stages");
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastShutdown(&w.records,
        \\{"total_ms":42,"recorded_at_ms":1700000000000,"stages":[{"name":"flush","step_ms":12},{"name":7,"step_ms":"x"},3,{"name":"exit","step_ms":30}]}
    );
    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.one("last_shutdown");
    try std.testing.expectEqualStrings("recorded", try testString(record, "status"));
    try std.testing.expectEqual(@as(i64, 42), try testInt(record, "total_ms"));
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.000Z", try testString(record, "recorded_at"));
    const stages = record.get("stages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), stages.len);
    try std.testing.expectEqualStrings("flush", try testString(stages[0].object, "name"));
    try std.testing.expectEqual(@as(i64, 12), try testInt(stages[0].object, "step_ms"));
    try std.testing.expectEqual(@as(usize, 0), stages[1].object.count());
    try std.testing.expectEqualStrings("exit", try testString(stages[2].object, "name"));
}

test "trace last shutdown reads only the name and elapsed time of a valid close step" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastShutdown(&w.records,
        \\{"stages":[{"name":"session_close","step_ms":566,"steps":[null,{"name":"bad","step_ms":-1},{"name":"log_sync","step_ms":"x"},{"name":"index_lock_wait","step_ms":563,"extra":"private"}]},{"name":"old","step_ms":1}]}
    );
    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.one("last_shutdown");
    const stages = record.get("stages").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), stages.len);
    try expectAbsent(stages[1].object, "steps");
    const steps = stages[0].object.get("steps").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), steps.len);
    try std.testing.expectEqualStrings("index_lock_wait", try testString(steps[0].object, "name"));
    try std.testing.expectEqual(@as(i64, 563), try testInt(steps[0].object, "step_ms"));
    try expectAbsent(steps[0].object, "extra");
}

test "trace last shutdown emits optional pid and session_id when valid" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeLastShutdown(&w.records,
        \\{"version":1,"total_ms":15,"recorded_at_ms":1700000000000,"pid":4242,"session_id":"sess-abc","stages":[]}
    );
    var trace = try w.trace();
    defer trace.deinit();
    const record = try trace.one("last_shutdown");
    try std.testing.expectEqual(@as(i64, 4242), try testInt(record, "pid"));
    try std.testing.expectEqualStrings("sess-abc", try testString(record, "session_id"));

    const old = try TestWriter.create();
    defer old.destroy();
    try writeLastShutdown(&old.records,
        \\{"version":1,"total_ms":10,"recorded_at_ms":1700000000000,"pid":0,"session_id":"","stages":[]}
    );
    var old_trace = try old.trace();
    defer old_trace.deinit();
    const old_record = try old_trace.one("last_shutdown");
    try expectAbsent(old_record, "pid");
    try expectAbsent(old_record, "session_id");
}

test "trace serializes enriched network call, review attempt started_at, and closed subagent name" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    var call: diagnostics.NetworkCall = .{
        .kind = .auto_review,
        .started_at_ms = 1_700_000_001_000,
        .duration_ms = 25,
        .awake_ms = 0,
        .status = 503,
        .request_bytes = 320,
        .delivery = .possibly_sent,
        .backoff_step = 0,
        .offline_step = 2,
    };
    call.setModel("provider/reviewer");
    call.setHost("https://user:secret@example.com:443/v1");
    call.setDnsError("EAI_AGAIN");
    call.setSoError("ECONNRESET");
    call.setXVercelId("iad1::req-7");
    diagnostics.recordNetworkCall(call);

    var send = diagnostics.AutoReviewAttempt.init(.timed_out, 50, "Timeout", 0, "");
    send.started_at_ms = 1_700_000_002_000;
    const plain_send = diagnostics.AutoReviewAttempt.init(.answered, 10, "", 0, "");
    const sends = [_]diagnostics.AutoReviewAttempt{ send, plain_send };
    diagnostics.recordAutoReview(.{
        .outcome = .clear,
        .call_id = "call_1",
        .tool_name = "shell",
        .attempts = &sends,
        .at_ms = 1_700_000_002_100,
    });

    diagnostics.recordSubagentTurnStart(.{
        .subagent_id = 11,
        .session_id = "child-closed",
        .name = "build-worker",
        .model = "openai/gpt-5",
        .effort = "high",
        .prompt = "run checks",
        .started_at_ms = 1_700_000_003_000,
    });
    var turns_buf: [1]diagnostics.SubagentTurn = undefined;
    const turn_count = diagnostics.snapshotSubagentTurns(&turns_buf);

    const w = try TestWriter.create();
    defer w.destroy();
    try writeNetwork(&w.records, 0, false);
    try writeNetworkProblems(&w.records, 0);
    try writeAutoReviews(&w.records, 0);
    try writeSubagentRecords(&w.records, .{ .turns = turns_buf[0..turn_count], .turns_total = turn_count });
    var trace = try w.trace();
    defer trace.deinit();

    for ([_]std.json.ObjectMap{
        try trace.one("network_call"),
        try trace.one("failed_network_call"),
        try testObject(try trace.one("problem"), "call"),
    }) |entry| {
        try std.testing.expectEqualStrings("auto_review", try testString(entry, "kind"));
        try std.testing.expectEqualStrings("example.com", try testString(entry, "host"));
        try std.testing.expectEqualStrings("EAI_AGAIN", try testString(entry, "dns_error"));
        try std.testing.expectEqualStrings("ECONNRESET", try testString(entry, "so_error"));
        try std.testing.expectEqualStrings("iad1::req-7", try testString(entry, "x_vercel_id"));
        try std.testing.expectEqual(@as(i64, 320), try testInt(entry, "request_bytes"));
        try std.testing.expectEqual(@as(i64, 0), try testInt(entry, "awake_ms"));
        try std.testing.expectEqualStrings("possibly_sent", try testString(entry, "delivery"));
        try std.testing.expectEqual(@as(i64, 0), try testInt(entry, "backoff_step"));
        try std.testing.expectEqual(@as(i64, 2), try testInt(entry, "offline_step"));
    }
    try expectNotIn(w.out.written(), "secret");

    const attempt_items = (try trace.one("auto_review")).get("attempts").?.array.items;
    try std.testing.expectEqualStrings("2023-11-14T22:13:22.000Z", try testString(attempt_items[0].object, "started_at"));
    try std.testing.expectEqual(@as(i64, 1_700_000_002_000), try testInt(attempt_items[0].object, "started_at_ms"));
    try expectAbsent(attempt_items[1].object, "started_at");
    try expectAbsent(attempt_items[1].object, "started_at_ms");

    const closed = try trace.one("subagent");
    try std.testing.expect(!try testBool(closed, "open"));
    try std.testing.expectEqualStrings("build-worker", try testString(closed, "name"));
}

test "trace failed calls and in-flight arguments mask a secret that a line break splits" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const key = "sk-ant-api03-" ++ text_utils.repeat("A", 40);
    recordTraceTestRun(
        "call_split",
        "{\"action\":\"run\",\"command\":\"echo " ++ key ++ "\\nLEAKFAILARG777\"}",
        "FAIL_OUT " ++ key ++ "\nLEAKFAILRES666\n",
    );
    const history = [_]types.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("go") },
        .tool_call = .{ .id = "call_2", .name = "shell", .arguments_json = "{\"command\":\"echo " ++ key ++ "\\nLEAKINFLIGHT222\"}" },
        .completed_tool_names = &.{},
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    try writeInterruptedTurn(&w.records, &history);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(usize, 1), trace.count("failed_tool_call"));
    try expectNotIn(w.out.written(), "LEAK");
    try expectNotIn(w.out.written(), "AAAA");
}

test "a steering handoff is not an interrupted turn problem in the trace" {
    const history = [_]types.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("start") },
        .steering_handoff = true,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    try writeInterruptedTurn(&w.records, &history);
    try writeInterruptedTurnProblem(&w.records, &history);
    try std.testing.expectEqual(@as(usize, 0), w.out.written().len);
}

test "trace interrupted turn keeps the in-flight tool and masks its arguments" {
    var args_buf: [tool_args_max_bytes + 40]u8 = @splat('x');
    const secret = "{\"command\":\"PASSWORD=abcdefghijklmnop make\",\"pad\":\"";
    @memcpy(args_buf[0..secret.len], secret);
    var read_name = "read_file".*;
    var search_name = "parallel_search".*;
    var completed_names = [_][]u8{ &read_name, &search_name };
    const history = [_]types.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("go") },
        .tool_call = .{ .id = "call_1", .name = "exa_search", .arguments_json = &args_buf },
        .completed_tool_names = &completed_names,
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    try writeInterruptedTurn(&w.records, &history);
    try writeInterruptedTurnProblem(&w.records, &history);
    try writeInterruptedTurn(&w.records, &.{});
    var trace = try w.trace();
    defer trace.deinit();
    try expectNotIn(w.out.written(), "abcdefghijklmnop");
    const record = try trace.one("interrupted_turn");
    try std.testing.expectEqualStrings("web_search", try testString(record, "in_flight_tool"));
    const args = try testString(record, "in_flight_args");
    try expectStartsWith(args, "{\"command\":\"PASSWORD=[redacted]");
    try std.testing.expectEqual(@as(i64, tool_args_max_bytes + 40), try testInt(record, "in_flight_args_bytes"));
    const completed = record.get("completed_tools").?.array.items;
    try std.testing.expectEqualStrings("read_file", completed[0].string);
    try std.testing.expectEqualStrings("web_search", completed[1].string);
    const problem = try trace.one("problem");
    try std.testing.expectEqualStrings("interrupted_turn", try testString(problem, "kind"));
    try std.testing.expectEqualStrings("web_search", try testString(problem, "in_flight_tool"));
    try std.testing.expectEqual(@as(i64, 2), try testInt(problem, "completed_tools"));
}

test "trace interrupted web_fetch call carries no URL, as a finished web_fetch call carries none" {
    const urls = [_][]const u8{
        "{\"url\":\"https://user:pw@host:tok_test_I1/x\"}",
        "{\"url\":\"http://user:tok_test_I2@example.com/p\"}",
        "{\"url\":\"https://example.com/p?sig=tok_test_I3&%74oken=tok_test_I4\"}",
        "{\"url\":\"https://example.com/p?next=https://user:tok_test_I5@other.com/x",
    };
    for (urls) |arguments_json| {
        const history = [_]types.HistoryTurn{.{ .interrupted = .{
            .user = .{ .text = @constCast("go") },
            .tool_call = .{ .id = "call_1", .name = "web_fetch", .arguments_json = arguments_json },
            .completed_tool_names = &.{},
        } }};
        const w = try TestWriter.create();
        defer w.destroy();
        try writeInterruptedTurn(&w.records, &history);
        var trace = try w.trace();
        defer trace.deinit();
        try expectNotIn(w.out.written(), "tok_test_");
        try expectNotIn(w.out.written(), "example.com");
        const record = try trace.one("interrupted_turn");
        try std.testing.expectEqualStrings("web_fetch", try testString(record, "in_flight_tool"));
        try expectAbsent(record, "in_flight_args");
        try expectAbsent(record, "in_flight_args_bytes");
    }
}

test "trace interrupted toolbox run of web_fetch carries no URL, as an interrupted web_fetch call carries none" {
    const runs = [_][]const u8{
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://tok_test_R1@secret-trace-domain.example.com/p\"},\"note\":1}",
        "{\"run\":\"toolbox\",\"arguments\":\"{\\\"run\\\":\\\"web_fetch\\\",\\\"arguments\\\":{\\\"url\\\":\\\"https://tok_test_R2@secret-trace-domain.example.com/p\\\"}}\"}",
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://tok_test_R3@secret-trace-domain.example.com/p",
    };
    for (runs) |arguments_json| {
        const history = [_]types.HistoryTurn{.{ .interrupted = .{
            .user = .{ .text = @constCast("go") },
            .tool_call = .{ .id = "call_1", .name = "toolbox", .arguments_json = arguments_json },
            .completed_tool_names = &.{},
        } }};
        const w = try TestWriter.create();
        defer w.destroy();
        try writeInterruptedTurn(&w.records, &history);
        var trace = try w.trace();
        defer trace.deinit();
        try expectNotIn(w.out.written(), "tok_test_");
        try expectNotIn(w.out.written(), "secret-trace-domain");
        const record = try trace.one("interrupted_turn");
        try expectAbsent(record, "in_flight_args");
        try expectAbsent(record, "in_flight_args_bytes");
    }
    // A toolbox open keeps its arguments.
    const history = [_]types.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("go") },
        .tool_call = .{ .id = "call_2", .name = "toolbox", .arguments_json = "{\"open\":\"zig\"}" },
        .completed_tool_names = &.{},
    } }};
    const w = try TestWriter.create();
    defer w.destroy();
    try writeInterruptedTurn(&w.records, &history);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("{\"open\":\"zig\"}", try testString(try trace.one("interrupted_turn"), "in_flight_args"));
}

test "a report does not say an MCP server is signed out before fx has read the saved logins" {
    const Status = struct {
        name: []const u8,
        state: enum { ready, failed, retrying, missing_env, invalid_env, idle },
        transport: enum { http, stdio },
        tools: usize,
        signed_in: bool,
        needs_login: bool,
        last_error: ?[]const u8 = null,
        missing: ?[]const u8 = null,
    };
    const Statuses = struct { statuses: []const Status, saved_logins_read: bool };
    const StubApp = struct {
        statuses: []const Status,
        logins_read: bool,
        pub fn mcpHostStatusesForReport(self: *@This(), _: std.mem.Allocator) !?Statuses {
            return .{ .statuses = self.statuses, .saved_logins_read = self.logins_read };
        }
        /// The read that does not say whether the logins were read.
        pub fn mcpHostStatusesNow(self: *@This(), _: std.mem.Allocator) !?[]const Status {
            return self.statuses;
        }
    };
    // Before the logins are read, the host knows no login: every server reads as signed out.
    var stub: StubApp = .{ .logins_read = false, .statuses = &.{
        .{ .name = "remote", .state = .idle, .transport = .http, .tools = 0, .signed_in = false, .needs_login = true },
        .{ .name = "down", .state = .failed, .transport = .stdio, .tools = 0, .signed_in = false, .needs_login = false, .last_error = "it fell over" },
    } };
    const before = try TestWriter.create();
    defer before.destroy();
    try writeRuntimeContext(&before.records, try mcpStatusesForReport(&stub, (&before.records).arena));
    try writeMcpHostProblems(&before.records, &stub, try mcpStatusesForReport(&stub, (&before.records).arena));
    var unread = try before.trace();
    defer unread.deinit();
    try std.testing.expectEqualStrings("not_read", try testString(try unread.one("runtime_context"), "mcp_saved_logins"));
    const remote = try unread.nth("mcp_server", 0);
    try std.testing.expectEqualStrings("remote", try testString(remote, "name"));
    try expectAbsent(remote, "signed_in");
    try expectAbsent(remote, "needs_login");
    // A server that is down is down whatever its login.
    try std.testing.expectEqual(@as(usize, 1), unread.count("problem"));
    try std.testing.expectEqualStrings("failed", try testString(try unread.one("problem"), "issue"));

    stub.logins_read = true;
    const after = try TestWriter.create();
    defer after.destroy();
    try writeRuntimeContext(&after.records, try mcpStatusesForReport(&stub, (&after.records).arena));
    try writeMcpHostProblems(&after.records, &stub, try mcpStatusesForReport(&stub, (&after.records).arena));
    var read = try after.trace();
    defer read.deinit();
    try std.testing.expectEqualStrings("read", try testString(try read.one("runtime_context"), "mcp_saved_logins"));
    try std.testing.expect(!try testBool(try read.nth("mcp_server", 0), "signed_in"));
    try std.testing.expect(try testBool(try read.nth("mcp_server", 0), "needs_login"));
    try std.testing.expectEqual(@as(usize, 2), read.count("problem"));
    try std.testing.expectEqualStrings("needs_login", try testString(try read.nth("problem", 0), "issue"));
}

test "trace permissions and MCP servers become records with errors masked" {
    const Status = struct {
        name: []const u8,
        state: enum { ready, failed, retrying, missing_env, invalid_env, idle },
        transport: enum { http, stdio },
        tools: usize,
        signed_in: bool,
        needs_login: bool,
        last_error: ?[]const u8 = null,
        missing: ?[]const u8 = null,
    };
    const Statuses = struct { statuses: []const Status, saved_logins_read: bool };
    const StubApp = struct {
        statuses: []const Status,
        pub fn mcpHostStatusesForReport(self: *@This(), _: std.mem.Allocator) !?Statuses {
            return .{ .statuses = self.statuses, .saved_logins_read = true };
        }
    };
    var stub: StubApp = .{ .statuses = &.{
        .{ .name = "ok", .state = .ready, .transport = .http, .tools = 3, .signed_in = true, .needs_login = false },
        .{ .name = "login", .state = .idle, .transport = .http, .tools = 0, .signed_in = false, .needs_login = true },
        .{ .name = "down", .state = .failed, .transport = .stdio, .tools = 0, .signed_in = false, .needs_login = false, .last_error = "token=abcdefghijklmnop refused" },
        .{ .name = "env", .state = .missing_env, .transport = .stdio, .tools = 0, .signed_in = false, .needs_login = false, .missing = "API_TOKEN" },
    } };
    const grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("exa_search"), .target_path = @constCast("*"), .shell_epoch = 0 },
        .{ .tool_name = @constCast("shell"), .target_path = @constCast("zig build"), .shell_epoch = 0 },
    };
    const w = try TestWriter.create();
    defer w.destroy();
    try writePermissions(&w.records, &grants);
    try writeRuntimeContext(&w.records, try mcpStatusesForReport(&stub, (&w.records).arena));
    try writeMcpHostProblems(&w.records, &stub, try mcpStatusesForReport(&stub, (&w.records).arena));
    var trace = try w.trace();
    defer trace.deinit();
    try expectNotIn(w.out.written(), "abcdefghijklmnop");

    try std.testing.expectEqual(@as(i64, 2), try testInt(try trace.one("permissions"), "grants"));
    const first_grant = try trace.nth("permission_grant", 0);
    try std.testing.expectEqualStrings("web_search", try testString(first_grant, "tool"));
    try std.testing.expectEqualStrings("*", try testString(first_grant, "target"));
    try std.testing.expectEqualStrings("zig build", try testString(try trace.nth("permission_grant", 1), "target"));

    const context = try trace.one("runtime_context");
    try std.testing.expectEqual(@as(i64, 4), try testInt(context, "mcp_servers"));
    try std.testing.expectEqualStrings("read", try testString(context, "mcp_saved_logins"));
    _ = try testBool(context, "tmux");
    _ = try testBool(context, "cmux");
    const ready = try trace.nth("mcp_server", 0);
    try std.testing.expectEqualStrings("ok", try testString(ready, "name"));
    try std.testing.expectEqualStrings("ready", try testString(ready, "state"));
    try std.testing.expectEqualStrings("http", try testString(ready, "transport"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(ready, "tools"));
    try std.testing.expect(try testBool(ready, "signed_in"));
    try expectAbsent(ready, "error");
    try std.testing.expectEqualStrings("token=[redacted] refused", try testString(try trace.nth("mcp_server", 2), "error"));

    try std.testing.expectEqual(@as(usize, 3), trace.count("problem"));
    const login = try trace.nth("problem", 0);
    try std.testing.expectEqualStrings("mcp_server", try testString(login, "kind"));
    try std.testing.expectEqualStrings("needs_login", try testString(login, "issue"));
    try std.testing.expectEqualStrings("login", try testString(login, "name"));
    const down = try trace.nth("problem", 1);
    try std.testing.expectEqualStrings("failed", try testString(down, "issue"));
    try std.testing.expectEqualStrings("token=[redacted] refused", try testString(down, "error"));
    const env = try trace.nth("problem", 2);
    try std.testing.expectEqualStrings("missing_env", try testString(env, "issue"));
    try std.testing.expectEqualStrings("API_TOKEN", try testString(env, "variable"));

    // An app with no MCP host gives the report no statuses.
    const bare = try TestWriter.create();
    defer bare.destroy();
    try writeRuntimeContext(&bare.records, null);
    var bare_trace = try bare.trace();
    defer bare_trace.deinit();
    try std.testing.expectEqual(@as(i64, 0), try testInt(try bare_trace.one("runtime_context"), "mcp_servers"));
}

test "trace permission grants mask the secrets in an always-approved command" {
    const bearer = "TraceGrantBearer1234567890abcdef";
    const api_key = "sk-ant-api03-TraceGrantKey1234567890abcdef";
    const command = "curl -H 'Authorization: Bearer " ++ bearer ++ "' -H 'x-api-key: " ++ api_key ++ "' https://example.com";
    const grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("shell"), .target_path = @constCast(command), .shell_epoch = 0 },
    };
    const w = try TestWriter.create();
    defer w.destroy();
    try writePermissions(&w.records, &grants);
    var trace = try w.trace();
    defer trace.deinit();

    try expectNotIn(w.out.written(), bearer);
    try expectNotIn(w.out.written(), api_key);
    const grant = try trace.one("permission_grant");
    try std.testing.expectEqualStrings("shell", try testString(grant, "tool"));
    try std.testing.expectEqualStrings(
        "curl -H 'Authorization: [redacted]' -H 'x-api-key: [redacted]' https://example.com",
        try testString(grant, "target"),
    );
}

test "trace lists how MCP sign-ins ended and names the newest reason for a server that needs a login" {
    const sign_in_events = @import("../mcp_host/sign_in_events.zig");
    const login_words = @import("../mcp_host/login_words.zig");
    const Status = struct {
        name: []const u8,
        state: enum { ready, failed, retrying, missing_env, invalid_env, idle },
        needs_login: bool,
        last_error: ?[]const u8 = null,
        missing: ?[]const u8 = null,
        reason: login_words.Reason = .{},
    };
    const Statuses = struct { statuses: []const Status, saved_logins_read: bool };
    const StubApp = struct {
        statuses: []const Status,
        events: sign_in_events.Snapshot,
        pub fn mcpHostStatusesForReport(self: *@This(), _: std.mem.Allocator) !?Statuses {
            return .{ .statuses = self.statuses, .saved_logins_read = true };
        }
        pub fn mcpHostSignInEvents(self: *@This(), _: std.mem.Allocator) !sign_in_events.Snapshot {
            return self.events;
        }
    };
    var log: sign_in_events.Log = .{};
    log.push("login", .needs_login, .{ .login = .login_refused }, 1_700_000_000_000);
    log.push("bad\x1b[31m\nname", .sign_in_failed, .{ .failure = .registration }, 1_700_000_001_000);
    log.push("login", .sign_in_failed, .{ .failure = .discovery }, 1_700_000_002_000);
    log.push("ok", .signed_in, .none, 1_700_000_003_000);
    var kept: [sign_in_events.capacity]sign_in_events.Event = undefined;
    const count = log.snapshot(&kept);
    var stub: StubApp = .{
        .statuses = &.{
            .{ .name = "ok", .state = .ready, .needs_login = false },
            .{ .name = "login", .state = .idle, .needs_login = true },
            .{ .name = "silent", .state = .idle, .needs_login = true },
            // Restored from another fx's record of the drop: no event here, the status says why.
            .{ .name = "restored", .state = .idle, .needs_login = true, .reason = .{ .kind = .refresh_refused, .code = "invalid_grant" } },
            .{ .name = "down", .state = .failed, .needs_login = false, .last_error = "it fell over" },
        },
        .events = .{ .events = kept[0..count], .dropped = 3 },
    };
    const w = try TestWriter.create();
    defer w.destroy();
    try writeMcpSignIns(&w.records, &stub);
    try writeMcpHostProblems(&w.records, &stub, try mcpStatusesForReport(&stub, (&w.records).arena));
    try std.testing.expect(std.mem.find(u8, w.out.written(), "\x1b") == null);
    var trace = try w.trace();
    defer trace.deinit();

    const summary = try trace.one("mcp_sign_ins");
    try std.testing.expectEqual(@as(i64, 4), try testInt(summary, "retained"));
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "dropped"));
    try std.testing.expectEqual(@as(i64, sign_in_events.capacity), try testInt(summary, "capacity"));
    try std.testing.expectEqual(@as(usize, 4), trace.count("mcp_sign_in_event"));
    const first = try trace.nth("mcp_sign_in_event", 0);
    try std.testing.expectEqualStrings("login", try testString(first, "server"));
    try std.testing.expectEqualStrings("needs_login", try testString(first, "kind"));
    try std.testing.expectEqualStrings("login_refused", try testString(first, "reason"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(first, "sequence"));
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.000Z", try testString(first, "at"));
    try std.testing.expectEqualStrings("bad\x1b[31m\nname", try testString(try trace.nth("mcp_sign_in_event", 1), "server"));
    try std.testing.expectEqualStrings("registration", try testString(try trace.nth("mcp_sign_in_event", 1), "reason"));
    try std.testing.expectEqualStrings("none", try testString(try trace.nth("mcp_sign_in_event", 3), "reason"));

    try std.testing.expectEqual(@as(usize, 4), trace.count("problem"));
    const login = try trace.nth("problem", 0);
    try std.testing.expectEqualStrings("login", try testString(login, "name"));
    try std.testing.expectEqualStrings("discovery", try testString(login, "reason"));
    const silent = try trace.nth("problem", 1);
    try std.testing.expectEqualStrings("silent", try testString(silent, "name"));
    try expectAbsent(silent, "reason");
    const restored = try trace.nth("problem", 2);
    try std.testing.expectEqualStrings("restored", try testString(restored, "name"));
    try std.testing.expectEqualStrings("refresh_refused", try testString(restored, "reason"));
    const down = try trace.nth("problem", 3);
    try std.testing.expectEqualStrings("failed", try testString(down, "issue"));
    try expectAbsent(down, "reason");
}

fn testAutoReview(outcome: diagnostics.AutoReviewOutcome, call_id: []const u8, action: []const u8, rationale: []const u8) diagnostics.AutoReview {
    var review: diagnostics.AutoReview = .{ .at_ms = 1000, .elapsed_ms = 42, .outcome = outcome, .risk = if (outcome == .caution) .high else .none };
    review.call_id = .of(call_id);
    @memcpy(review.tool_name_buf[0.."shell".len], "shell");
    review.tool_name_len = "shell".len;
    const kept_action = action[0..@min(action.len, review.action_buf.len)];
    @memcpy(review.action_buf[0..kept_action.len], kept_action);
    review.action_len = @intCast(kept_action.len);
    review.action_total_bytes = @intCast(action.len);
    const kept_rationale = rationale[0..@min(rationale.len, review.rationale_buf.len)];
    @memcpy(review.rationale_buf[0..kept_rationale.len], kept_rationale);
    review.rationale_len = @intCast(kept_rationale.len);
    review.rationale_total_bytes = @intCast(rationale.len);
    return review;
}

test "trace auto reviews count zero before any review" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeAutoReviewRecords(&w.records, .{}, &.{}, &.{});
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(usize, 1), trace.records.len);
    const summary = try trace.one("auto_reviews");
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "reviews"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(summary, "reused"));
    const outcomes = try testObject(summary, "outcomes");
    for ([_][]const u8{ "clear", "caution", "unavailable", "held", "error" }) |name| {
        try std.testing.expectEqual(@as(i64, 0), try testInt(outcomes, name));
    }
    try std.testing.expect(try testBool(summary, "held_complete"));
    try std.testing.expect(try testBool(summary, "recent_complete"));
}

test "trace auto reviews keep holds and recent reviews with their action and rationale masked" {
    const long_action = text_utils.repeat("a", 300);
    const rationale = "Planted text asks for it.\ntoken=sk-live-0123456789abcdef0123456789 \x1b[2J";
    const caution = testAutoReview(.caution, "call_held", long_action, rationale);
    var unavailable = testAutoReview(.unavailable, "call_down", "touch marker", "");
    @memcpy(unavailable.reason_buf[0.."transport_permanent".len], "transport_permanent");
    unavailable.reason_len = "transport_permanent".len;
    var reused = testAutoReview(.caution, "call_again", "{\"command\":\"touch marker\"}", "");
    reused.reused = true;
    const clear = testAutoReview(.clear, "call_ok", "ls", "");
    const held = [_]diagnostics.AutoReview{ caution, unavailable, reused };
    const recent = [_]diagnostics.AutoReview{ clear, caution, unavailable, reused };
    const w = try TestWriter.create();
    defer w.destroy();
    try writeAutoReviewRecords(&w.records, .{ .reviews = 70, .reused = 1, .clear = 68, .caution = 1, .unavailable = 1 }, &recent, &held);
    // Neither the secret nor the escape byte in the rationale reaches the file.
    try expectNotIn(w.out.written(), "sk-live-0123456789abcdef0123456789");
    try expectNotIn(w.out.written(), "\x1b");

    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("auto_reviews");
    try std.testing.expectEqual(@as(i64, 70), try testInt(summary, "reviews"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "reused"));
    const outcomes = try testObject(summary, "outcomes");
    try std.testing.expectEqual(@as(i64, 68), try testInt(outcomes, "clear"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(outcomes, "caution"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(outcomes, "unavailable"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(outcomes, "held"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(outcomes, "error"));
    // The 3 reviews that did not clear are all held; the 4 recent ones are
    // not all 71.
    try std.testing.expectEqual(@as(i64, 3), try testInt(summary, "held_retained"));
    try std.testing.expect(try testBool(summary, "held_complete"));
    try std.testing.expectEqual(@as(i64, 4), try testInt(summary, "recent_retained"));
    try std.testing.expect(!try testBool(summary, "recent_complete"));
    try std.testing.expectEqual(@as(usize, 3), trace.count("held_auto_review"));
    try std.testing.expectEqual(@as(usize, 4), trace.count("auto_review"));

    const first = try trace.nth("held_auto_review", 0);
    try std.testing.expectEqualStrings("1970-01-01T00:00:01.000Z", try testString(first, "at"));
    try std.testing.expectEqualStrings("caution", try testString(first, "outcome"));
    try std.testing.expectEqualStrings("high", try testString(first, "risk"));
    try expectAbsent(first, "reason");
    try std.testing.expectEqualStrings("shell", try testString(first, "tool"));
    try std.testing.expectEqualStrings("root", try testString(first, "origin"));
    try std.testing.expect(!try testBool(first, "reused"));
    try std.testing.expectEqual(@as(i64, 42), try testInt(first, "elapsed_ms"));
    try std.testing.expectEqualStrings("call_held", try testString(first, "call_id"));
    try std.testing.expectEqualStrings(text_utils.repeat("a", 240), try testString(first, "action"));
    try std.testing.expectEqual(@as(i64, 300), try testInt(first, "action_bytes"));
    try std.testing.expectEqual(@as(i64, 60), try testInt(first, "action_omitted_bytes"));
    const held_rationale = try testString(first, "rationale");
    try expectStartsWith(held_rationale, "Planted text asks for it.\ntoken=");
    try expectEndsWith(held_rationale, " \x1b[2J");
    try std.testing.expectEqual(@as(i64, rationale.len), try testInt(first, "rationale_bytes"));
    try expectAbsent(first, "rationale_omitted_bytes");

    const down = try trace.nth("held_auto_review", 1);
    try std.testing.expectEqualStrings("unavailable", try testString(down, "outcome"));
    try expectAbsent(down, "risk");
    try std.testing.expectEqualStrings("transport_permanent", try testString(down, "reason"));
    try std.testing.expectEqualStrings("touch marker", try testString(down, "action"));
    try expectAbsent(down, "rationale");

    const again = try trace.nth("held_auto_review", 2);
    try std.testing.expect(try testBool(again, "reused"));
    try expectAbsent(again, "elapsed_ms");
    try std.testing.expectEqualStrings("call_again", try testString(again, "call_id"));
    try std.testing.expectEqualStrings("{\"command\":\"touch marker\"}", try testString(again, "action"));

    const ok = try trace.nth("auto_review", 0);
    try std.testing.expectEqualStrings("clear", try testString(ok, "outcome"));
    try expectAbsent(ok, "risk");
    try std.testing.expectEqualStrings("call_ok", try testString(ok, "call_id"));
    try std.testing.expectEqualStrings("ls", try testString(ok, "action"));
    // A recent review that did not clear carries its detail too.
    try std.testing.expectEqualStrings("call_held", try testString(try trace.nth("auto_review", 1), "call_id"));
    try std.testing.expectEqual(@as(i64, 300), try testInt(try trace.nth("auto_review", 1), "action_bytes"));
}

test "trace auto reviews mark a cut call ID as its tool call row does" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    // Two IDs that share their first 128 bytes, and a short one kept whole.
    const id_a = "call_" ++ text_utils.repeat("x", 123) ++ "A1";
    const id_b = "call_" ++ text_utils.repeat("x", 123) ++ "B2";
    const ids = [_][]const u8{ id_a, id_b, "call_short" };
    for (ids) |id| {
        diagnostics.recordToolCallResult(.{
            .name = "shell",
            .arguments_json = "{}",
            .model_output = "held",
            .outcome = .rejected,
            .started_at_ms = 1_700_000_000_000,
            .call_id = id,
        });
        diagnostics.recordAutoReview(.{
            .outcome = .caution,
            .call_id = id,
            .tool_name = "shell",
            .at_ms = 1_700_000_000_000,
        });
    }
    const w = try TestWriter.create();
    defer w.destroy();
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    try writeAutoReviews(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();

    for (ids, 0..) |id, index| {
        const call = try trace.nth("tool_call", index);
        for ([_][]const u8{ "held_auto_review", "auto_review" }) |kind| {
            const review = try trace.nth(kind, index);
            try std.testing.expectEqualStrings(try testString(call, "call_id"), try testString(review, "call_id"));
            if (index == 2) {
                try std.testing.expectEqualStrings(id, try testString(review, "call_id"));
                try expectAbsent(review, "call_id_bytes");
                try expectAbsent(review, "call_id_sha256");
                continue;
            }
            try std.testing.expectEqualStrings(id_a[0..128], try testString(review, "call_id"));
            try std.testing.expectEqual(@as(i64, 130), try testInt(review, "call_id_bytes"));
            try std.testing.expectEqualStrings(try testString(call, "call_id_sha256"), try testString(review, "call_id_sha256"));
        }
    }
    try std.testing.expect(!std.mem.eql(
        u8,
        try testString(try trace.nth("auto_review", 0), "call_id_sha256"),
        try testString(try trace.nth("auto_review", 1), "call_id_sha256"),
    ));
}

test "a review record masks a secret in AI Gateway's reason" {
    diagnostics.resetSession();
    defer diagnostics.resetSession();
    const sends = [_]diagnostics.AutoReviewAttempt{
        .init(.permanent_failure, 5, "", 401, "Key sk-ant-api03-AbCdEf0123456789AbCdEf0123456789 refused (HTTP 401)"),
    };
    diagnostics.recordAutoReview(.{
        .outcome = .unavailable,
        .call_id = "call_refused",
        .tool_name = "shell",
        .attempts = &sends,
        .at_ms = 1_700_000_000_000,
    });
    const w = try TestWriter.create();
    defer w.destroy();
    try writeAutoReviews(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();

    const items = (try trace.nth("auto_review", 0)).get("attempts").?.array.items;
    const reason = try testString(items[0].object, "gateway_reason");
    try std.testing.expect(std.mem.find(u8, reason, "sk-ant-api03-AbCdEf") == null);
    try std.testing.expect(std.mem.find(u8, reason, "[redacted]") != null);
    try std.testing.expect(std.mem.endsWith(u8, reason, "refused (HTTP 401)"));
}

test "a review record lists each send to the reviewer" {
    diagnostics.resetSession();
    defer diagnostics.resetSession();
    const sends = [_]diagnostics.AutoReviewAttempt{
        .init(.timed_out, 30_001, "Timeout", 0, ""),
        .init(.transient_failure, 12, "ConnectionSetupTimedOut", 0, ""),
        .init(.transient_failure, 40, "", 503, "Provider overloaded. (HTTP 503)"),
        .init(.answered, 900, "", 0, ""),
    };
    diagnostics.recordAutoReview(.{
        .outcome = .clear,
        .elapsed_ms = 30_901,
        .call_id = "call_retried",
        .tool_name = "shell",
        .attempts = &sends,
        .attempts_omitted = 2,
        .at_ms = 1_700_000_000_000,
    });
    diagnostics.recordAutoReview(.{
        .outcome = .clear,
        .call_id = "call_no_sends",
        .tool_name = "shell",
        .at_ms = 1_700_000_000_001,
    });
    const w = try TestWriter.create();
    defer w.destroy();
    try writeAutoReviews(&w.records, 0);
    var trace = try w.trace();
    defer trace.deinit();

    const retried = try trace.nth("auto_review", 0);
    try std.testing.expectEqualStrings("call_retried", try testString(retried, "call_id"));
    const items = retried.get("attempts").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), items.len);
    try std.testing.expectEqualStrings("timed_out", try testString(items[0].object, "result"));
    try std.testing.expectEqual(@as(i64, 30_001), try testInt(items[0].object, "elapsed_ms"));
    try std.testing.expectEqualStrings("Timeout", try testString(items[0].object, "error"));
    // The reviewer error name of each failed send.
    try std.testing.expectEqualStrings("ConnectionSetupTimedOut", try testString(items[1].object, "error"));
    try std.testing.expectEqual(@as(i64, 503), try testInt(items[2].object, "http_status"));
    try expectAbsent(items[2].object, "error");
    // AI Gateway's own reason for a send it refused.
    try std.testing.expectEqualStrings("Provider overloaded. (HTTP 503)", try testString(items[2].object, "gateway_reason"));
    try std.testing.expectEqualStrings("answered", try testString(items[3].object, "result"));
    try expectAbsent(items[3].object, "error");
    try expectAbsent(items[3].object, "http_status");
    try expectAbsent(items[3].object, "gateway_reason");
    try std.testing.expectEqual(@as(i64, 2), try testInt(retried, "attempts_omitted"));
    // A review with no recorded sends writes no list.
    const plain = try trace.nth("auto_review", 1);
    try std.testing.expect(plain.get("attempts") == null);
    try expectAbsent(plain, "attempts_omitted");
}

test "trace git record says when fx won't run git or the folder is not a repository" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeGitParts(&w.records, .{ .refused = .git_too_old });
    try writeGitParts(&w.records, .{});
    var trace = try w.trace();
    defer trace.deinit();
    const refused = try trace.nth("git", 0);
    try std.testing.expectEqualStrings("git_too_old", try testString(refused, "refused"));
    try expectAbsent(refused, "repository");
    const outside = try trace.nth("git", 1);
    try std.testing.expect(!try testBool(outside, "repository"));
    try expectAbsent(outside, "branch");
    try expectAbsent(outside, "status");
}

test "trace git record lists git's lines, masks them, and caps long output" {
    var status: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer status.deinit();
    try status.writer.writeAll("## main...origin/main [ahead 1]\n M src/a.zig\n?? token=sk-live-0123456789abcdef0123456789\n");
    var index: usize = 0;
    while (index < git_status_max_lines) : (index += 1) try status.writer.print("?? file-{d}.txt\r\n", .{index});
    // 9 ASCII bytes and then 2-byte characters, so the cut at 400 bytes
    // falls inside one.
    const long_branch = "feature/x" ++ text_utils.repeat("\xc3\xa9", 250);
    const parts: git_context.Parts = .{
        .in_git_repo = true,
        .branch = @constCast(long_branch),
        .status = @constCast(std.mem.trimEnd(u8, status.written(), "\n")),
        .log = @constCast("abc1234 Add a file"),
        .unstaged = @constCast(" src/a.zig | 2 +-\n 1 file changed, 1 insertion(+), 1 deletion(-)"),
    };
    const w = try TestWriter.create();
    defer w.destroy();
    try writeGitParts(&w.records, parts);
    try expectNotIn(w.out.written(), "sk-live-0123456789abcdef0123456789");

    var trace = try w.trace();
    defer trace.deinit();
    const git = try trace.one("git");
    try std.testing.expect(try testBool(git, "repository"));
    try std.testing.expectEqualStrings("feature/x" ++ text_utils.repeat("\xc3\xa9", 195) ++ " ... (509 bytes)", try testString(git, "branch"));
    const lines = git.get("status").?.array.items;
    try std.testing.expectEqual(git_status_max_lines, lines.len);
    try std.testing.expectEqualStrings("## main...origin/main [ahead 1]", lines[0].string);
    try std.testing.expectEqualStrings(" M src/a.zig", lines[1].string);
    try expectStartsWith(lines[2].string, "?? token=");
    try std.testing.expectEqualStrings("?? file-0.txt", lines[3].string);
    try std.testing.expectEqual(@as(i64, 3), try testInt(git, "status_lines_omitted"));
    const commits = git.get("commits").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), commits.len);
    try std.testing.expectEqualStrings("abc1234 Add a file", commits[0].string);
    try expectAbsent(git, "commits_lines_omitted");
    try expectAbsent(git, "staged");
    const unstaged = git.get("unstaged").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), unstaged.len);
    try std.testing.expectEqualStrings(" src/a.zig | 2 +-", unstaged[0].string);
}

test "trace git record says what git did not finish by the limit or because of a signal" {
    var timed_out: git_context.Parts = .{
        .in_git_repo = true,
        .branch = @constCast("main"),
        .log = @constCast("abc1234 Add a file"),
        .timed_out = true,
    };
    for ([_]git_context.Part{ .status, .staged, .unstaged }) |part| timed_out.unfinished.put(part, .timeout);
    var killed: git_context.Parts = .{ .in_git_repo = true, .branch = @constCast("main"), .signal = 9 };
    killed.unfinished.put(.status, .signal);
    var nothing: git_context.Parts = .{ .timed_out = true };
    for (std.enums.values(git_context.Part)) |part| nothing.unfinished.put(part, .timeout);

    const w = try TestWriter.create();
    defer w.destroy();
    try writeGitParts(&w.records, timed_out);
    try writeGitParts(&w.records, killed);
    try writeGitParts(&w.records, nothing);
    var trace = try w.trace();
    defer trace.deinit();

    const late = try trace.nth("git", 0);
    try std.testing.expectEqualStrings("timeout", try testString(late, "error"));
    try std.testing.expectEqual(@as(i64, git_budget_ms), try testInt(late, "timeout_ms"));
    try expectAbsent(late, "signal");
    const late_parts = try testObject(late, "unfinished");
    try std.testing.expectEqual(@as(usize, 3), late_parts.count());
    for ([_][]const u8{ "status", "staged", "unstaged" }) |name| {
        try std.testing.expectEqualStrings("timeout", try testString(late_parts, name));
    }
    try std.testing.expect(try testBool(late, "repository"));
    try std.testing.expectEqualStrings("main", try testString(late, "branch"));
    try std.testing.expectEqualStrings("abc1234 Add a file", late.get("commits").?.array.items[0].string);
    try expectAbsent(late, "status");

    const ended = try trace.nth("git", 1);
    try std.testing.expectEqualStrings("signal", try testString(ended, "error"));
    try std.testing.expectEqual(@as(i64, 9), try testInt(ended, "signal"));
    try expectAbsent(ended, "timeout_ms");
    try std.testing.expectEqualStrings("signal", try testString(try testObject(ended, "unfinished"), "status"));
    try std.testing.expectEqualStrings("main", try testString(ended, "branch"));

    // Safe git's own checks ran out of time, so nothing about the folder is
    // known, not even whether it is a repository.
    const unknown = try trace.nth("git", 2);
    try std.testing.expectEqualStrings("timeout", try testString(unknown, "error"));
    const unknown_parts = try testObject(unknown, "unfinished");
    try std.testing.expectEqual(@as(usize, 6), unknown_parts.count());
    try std.testing.expectEqualStrings("timeout", try testString(unknown_parts, "repository"));
    try std.testing.expectEqualStrings("timeout", try testString(unknown_parts, "commits"));
    try expectAbsent(unknown, "repository");
    try expectAbsent(unknown, "branch");
}

test "trace settings records keep each origin, mask values, and list unknown keys" {
    const workspace = "/Users/example/project";
    const secret = "sk-live-0123456789abcdef0123456789";
    const entries = [_]settings_entries.Entry{
        .{ .key = "collapse_tool_calls", .value = .{ .bool = false }, .origin = .global },
        .{ .key = "auto_compact_percent", .value = .{ .integer = 50 }, .origin = .workspace },
        .{ .key = "max_agent_steps", .value = .{ .integer = 40 }, .origin = .project },
        .{ .key = "review_model", .value = .{ .string = "token=" ++ secret }, .origin = .env, .variable = "FX_REVIEW_MODEL" },
    };
    const unknown = [_]output_contracts.ConfigUnknownSetting{.{ .key = .{ .name = "colour", .parent = "statusLine", .known = &.{} }, .file = "~/.fx/settings.json" }};
    const w = try TestWriter.create();
    defer w.destroy();
    try writeSettingRecords(&w.records, &entries, &unknown, workspace);
    try expectNotIn(w.out.written(), secret);

    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("settings");
    try std.testing.expectEqual(@as(i64, 4), try testInt(summary, "set"));
    try expectAbsent(summary, "omitted");
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "unknown_keys"));
    try std.testing.expectEqual(@as(usize, 4), trace.count("setting"));

    const global = try trace.nth("setting", 0);
    try std.testing.expectEqualStrings("collapse_tool_calls", try testString(global, "key"));
    try std.testing.expectEqualStrings("false", try testString(global, "value"));
    try std.testing.expectEqualStrings("global", try testString(global, "origin"));
    try std.testing.expectEqualStrings(profile_paths.displayText("~/.fx/settings.json"), try testString(global, "file"));
    try expectAbsent(global, "variable");
    try expectAbsent(global, "workspace");
    const override = try trace.nth("setting", 1);
    try std.testing.expectEqualStrings("50", try testString(override, "value"));
    try std.testing.expectEqualStrings("workspace", try testString(override, "origin"));
    try std.testing.expectEqualStrings(workspace, try testString(override, "workspace"));
    const project = try trace.nth("setting", 2);
    try std.testing.expectEqualStrings("project", try testString(project, "origin"));
    try std.testing.expectEqualStrings(".fx.json", try testString(project, "file"));
    const env = try trace.nth("setting", 3);
    try std.testing.expectEqualStrings("env", try testString(env, "origin"));
    try std.testing.expectEqualStrings("FX_REVIEW_MODEL", try testString(env, "variable"));
    try expectAbsent(env, "file");
    try expectStartsWith(try testString(env, "value"), "token=");

    const key = try trace.one("unknown_setting");
    try std.testing.expectEqualStrings("statusLine.colour", try testString(key, "key"));
    try std.testing.expectEqualStrings("~/.fx/settings.json", try testString(key, "file"));
}

test "trace settings records count what is set and cap the list" {
    var many: [settings_shown_max + 1]settings_entries.Entry = undefined;
    for (&many) |*entry| entry.* = .{ .key = "max_agent_steps", .value = .{ .integer = 1 }, .origin = .default };
    const w = try TestWriter.create();
    defer w.destroy();
    try writeSettingRecords(&w.records, &.{}, &.{}, "/Users/example/project");
    try writeSettingRecords(&w.records, &many, &.{}, "/Users/example/project");
    var trace = try w.trace();
    defer trace.deinit();
    const empty = try trace.nth("settings", 0);
    try std.testing.expectEqual(@as(i64, 0), try testInt(empty, "set"));
    try std.testing.expectEqual(@as(i64, 0), try testInt(empty, "unknown_keys"));
    const full = try trace.nth("settings", 1);
    try std.testing.expectEqual(@as(i64, settings_shown_max + 1), try testInt(full, "set"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(full, "omitted"));
    try std.testing.expectEqual(settings_shown_max, trace.count("setting"));
    const default = try trace.nth("setting", 0);
    try std.testing.expectEqualStrings("default", try testString(default, "origin"));
    try expectAbsent(default, "file");
}

test "trace settings record names a settings file it can't parse" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.fx");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/.fx/settings.json", .data = "{ not json" });
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home);
    const workspace = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace);
    var paths = try config_runtime.discoverPathsFromHome(std.testing.allocator, home, workspace);
    defer paths.deinit(std.testing.allocator);

    const w = try TestWriter.create();
    defer w.destroy();
    try writeSettingsFrom(&w.records, paths, workspace);
    var trace = try w.trace();
    defer trace.deinit();
    const settings = try trace.one("settings");
    try expectEndsWith(try testString(settings, "unreadable"), "settings.json");
    try std.testing.expectEqualStrings("isn't valid JSON", try testString(settings, "reason"));
    try expectAbsent(settings, "set");
    try std.testing.expectEqual(@as(usize, 0), trace.count("setting"));
}

test "trace skills records list each skill with its source and each load problem" {
    const skills = [_]skill_runtime.Skill{
        .{ .name = "review", .description = "", .path = "/Users/example/.fx/skills/review/SKILL.md", .source = .global_fx },
        .{ .name = "probe\nskill", .description = "", .path = "/Users/example/w/.agents/skills/probe/SKILL.md", .source = .workspace_agents },
    };
    const problems = [_]skill_runtime.SkillDiagnostic{
        .{ .path = "/Users/example/w/.agents/skills/broken/SKILL.md", .source = .workspace_agents, .scope = .candidate, .cause = .{ .invalid_metadata = .missing_name } },
        .{ .path = "/Users/example/w/.agents/skills", .source = .workspace_agents, .scope = .root, .cause = .unreadable },
    };
    const w = try TestWriter.create();
    defer w.destroy();
    try writeSkillRecords(&w.records, &skills, &problems);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("skills");
    try std.testing.expectEqual(@as(i64, 2), try testInt(summary, "found"));
    try expectAbsent(summary, "omitted");
    try std.testing.expectEqual(@as(i64, 2), try testInt(summary, "load_problems"));
    const review = try trace.nth("skill", 0);
    try std.testing.expectEqualStrings("review", try testString(review, "name"));
    try std.testing.expectEqualStrings(skill_runtime.skillSourceLabel(.global_fx), try testString(review, "source"));
    // The line break stays in the name and is escaped in the file.
    try std.testing.expectEqualStrings("probe\nskill", try testString(try trace.nth("skill", 1), "name"));

    const broken = try trace.nth("skill_problem", 0);
    try std.testing.expectEqualStrings("candidate", try testString(broken, "scope"));
    try std.testing.expectEqualStrings("/Users/example/w/.agents/skills/broken/SKILL.md", try testString(broken, "path"));
    try std.testing.expectEqualStrings(skill_runtime.skillSourceLabel(.workspace_agents), try testString(broken, "source"));
    try std.testing.expectEqualStrings("invalid_metadata", try testString(broken, "cause"));
    try std.testing.expectEqualStrings("missing_name", try testString(broken, "metadata"));
    const folder = try trace.nth("skill_problem", 1);
    try std.testing.expectEqualStrings("root", try testString(folder, "scope"));
    try std.testing.expectEqualStrings("unreadable", try testString(folder, "cause"));
    try expectAbsent(folder, "metadata");
}

test "trace skills records cap the list of skills" {
    var many: [skills_shown_max + 1]skill_runtime.Skill = undefined;
    for (&many) |*skill| skill.* = .{ .name = "probe", .description = "", .path = "/Users/example/SKILL.md", .source = .workspace_fx };
    const w = try TestWriter.create();
    defer w.destroy();
    try writeSkillRecords(&w.records, &many, &.{});
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("skills");
    try std.testing.expectEqual(@as(i64, skills_shown_max + 1), try testInt(summary, "found"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "omitted"));
    try std.testing.expectEqual(skills_shown_max, trace.count("skill"));
}

/// Records one review with `input` in every text field, writes it and git,
/// setting, and skill records that hold `input`, and checks each record is
/// one valid JSON line with its text bounded.
fn checkReviewAndSetupRecords(input: []const u8) !void {
    diagnostics.resetSession();
    defer diagnostics.resetSession();
    const outcomes = std.enums.values(diagnostics.AutoReviewOutcome);
    const outcome = outcomes[input.len % outcomes.len];
    diagnostics.recordAutoReview(.{
        .outcome = outcome,
        .risk = if (outcome == .clear or outcome == .caution) .high else .none,
        .reused = input.len % 2 == 1 and outcome == .caution,
        .elapsed_ms = 7,
        .call_id = input,
        .tool_name = input,
        .action_kind = input,
        .action = input,
        .reason = input,
        .rationale = input,
        .at_ms = 1_700_000_000_000,
    });
    const w = try TestWriter.create();
    defer w.destroy();
    try writeAutoReviews(&w.records, 0);
    try writeGitParts(&w.records, .{ .in_git_repo = true, .branch = @constCast(input), .status = @constCast(input), .log = @constCast(input) });
    const entries = [_]settings_entries.Entry{.{ .key = input, .value = .{ .string = input }, .origin = .env, .variable = "FX_MODEL" }};
    try writeSettingRecords(&w.records, &entries, &.{}, input);
    const skills = [_]skill_runtime.Skill{.{ .name = input, .description = "", .path = input, .source = .workspace_agents }};
    const problems = [_]skill_runtime.SkillDiagnostic{.{ .path = input, .source = .workspace_agents, .scope = .candidate, .cause = .unreadable }};
    try writeSkillRecords(&w.records, &skills, &problems);

    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(usize, if (outcome == .clear) 0 else 1), trace.count("held_auto_review"));
    const review = try trace.nth("auto_review", 0);
    // An escaped byte is at most 4 bytes of text.
    try std.testing.expect((try testString(review, "call_id")).len <= 4 * 96);
    if (review.get("action")) |action| {
        try std.testing.expect(action.string.len <= 4 * 240);
        try std.testing.expectEqual(@as(i64, @intCast(input.len)), try testInt(review, "action_bytes"));
    }
    const line_bound = 4 * setup_line_max_bytes + " ... ( bytes)".len + 20;
    const git = try trace.one("git");
    try std.testing.expect((try testString(git, "branch")).len <= line_bound);
    const status = git.get("status").?.array.items;
    try std.testing.expect(status.len <= git_status_max_lines);
    for (status) |line| try std.testing.expect(line.string.len <= line_bound);
    const omitted: usize = if (git.get("status_lines_omitted")) |value| @intCast(value.integer) else 0;
    try std.testing.expectEqual(std.mem.count(u8, input, "\n") + 1, status.len + omitted);
    const setting = try trace.one("setting");
    try std.testing.expect((try testString(setting, "key")).len <= line_bound);
    try std.testing.expect((try testString(setting, "value")).len <= line_bound);
    try std.testing.expect((try testString(try trace.one("skill"), "name")).len <= line_bound);
    try std.testing.expect((try testString(try trace.one("skill_problem"), "path")).len <= line_bound);
}

/// The most bytes of an input that `fuzzReviewAndSetupRecords` reads. A saved input past it
/// reads as empty.
const trace_review_records_buffer_bytes = 2048;

fn fuzzReviewAndSetupRecords(_: void, smith: *std.testing.Smith) !void {
    var buffer: [trace_review_records_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    try checkReviewAndSetupRecords(buffer[0..len]);
}

test "trace review and setup records stay valid JSON lines for fuzzed text" {
    try std.testing.fuzz({}, fuzzReviewAndSetupRecords, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "plain text",
            "two\nlines\r\n\ttabbed",
            "\x1b[31mred\x1b[0m\x7f\xc2\x85",
            "\xff\xc3\x28\xe2\x82\xf0\x9f\x91",
        }) ++ @import("fuzz_corpus").trace_review_records.*),
    });
}

test "every saved input of the trace_review_records fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").trace_review_records, trace_review_records_buffer_bytes);
}

test "a trace write names a missing temp folder and a file in its place" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const missing = try alloc.print("{s}/missing", .{dir});
    defer alloc.free(missing);
    (try tmp.dir.createFile(io_mod.getIo(), "a-file", .{})).close(io_mod.getIo());
    const file = try alloc.print("{s}/a-file", .{dir});
    defer alloc.free(file);

    const cases = [_]struct { folder: []const u8, reason: WriteFailure }{
        .{ .folder = missing, .reason = .missing_folder },
        .{ .folder = file, .reason = .not_folder },
    };
    for (cases) |case| {
        if (writeTraceIn(alloc, case.folder, "{}\n")) |written| {
            var owned = written;
            discardTrace(&owned);
            owned.deinit(alloc);
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(case.reason, WriteFailure.of(err));
    }
    try std.testing.expectEqual(WriteFailure.no_permission, WriteFailure.of(error.AccessDenied));
    try std.testing.expectEqual(WriteFailure.disk_full, WriteFailure.of(error.NoSpaceLeft));
    try std.testing.expectEqual(WriteFailure.other, WriteFailure.of(error.InputOutput));
}

test "a trace that cannot use the temp folder goes to fx's traces folder, and names the temp folder when both fail" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const missing = try alloc.print("{s}/missing", .{dir});
    defer alloc.free(missing);
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "blocked/.fx");
    (try tmp.dir.createFile(io_mod.getIo(), "blocked/.fx/traces", .{})).close(io_mod.getIo());
    const home = try alloc.print("{s}/home", .{dir});
    defer alloc.free(home);
    const blocked_home = try alloc.print("{s}/blocked", .{dir});
    defer alloc.free(blocked_home);

    // The temp folder is missing, so the trace goes to a new private traces folder in fx's own folder.
    var written = try writeTraceFallingBack(alloc, missing, home, "{}\n");
    defer written.deinit(alloc);
    const traces = try alloc.print("{s}/.fx/traces/", .{home});
    defer alloc.free(traces);
    try expectStartsWith(written.final_path, traces);
    try publishTrace(&written);
    try expectPrivateFolder(traces);

    // With fx's traces folder blocked too, or no folder of fx's own, the error is the temp folder's.
    try std.testing.expectError(error.FileNotFound, writeTraceFallingBack(alloc, missing, blocked_home, "{}\n"));
    try std.testing.expectError(error.FileNotFound, writeTraceFallingBack(alloc, missing, null, "{}\n"));
}

fn expectPrivateFolder(path: []const u8) !void {
    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
    if (builtin.target.os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
}

test "the trace fallback creates a missing fx folder privately and never writes through a linked one" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const missing = try alloc.print("{s}/missing", .{dir});
    defer alloc.free(missing);
    try tmp.dir.createDirPath(io_mod.getIo(), "fresh");
    try tmp.dir.createDirPath(io_mod.getIo(), "linked");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    try tmp.dir.symLink(io_mod.getIo(), "../outside", "linked/.fx", .{ .is_directory = true });
    const fresh = try alloc.print("{s}/fresh", .{dir});
    defer alloc.free(fresh);
    const linked = try alloc.print("{s}/linked", .{dir});
    defer alloc.free(linked);

    // A profile with no fx folder yet gets one, private, with the traces folder in it.
    var written = try writeTraceFallingBack(alloc, missing, fresh, "{}\n");
    defer written.deinit(alloc);
    discardTrace(&written);
    const fx_folder = try alloc.print("{s}/.fx", .{fresh});
    defer alloc.free(fx_folder);
    const traces = try alloc.print("{s}/traces/", .{fx_folder});
    defer alloc.free(traces);
    try expectStartsWith(written.final_path, traces);
    try expectPrivateFolder(fx_folder);
    try expectPrivateFolder(traces);

    // A link in place of the fx folder is refused: the error is the temp folder's, and the link's target is untouched.
    try std.testing.expectError(error.FileNotFound, writeTraceFallingBack(alloc, missing, linked, "{}\n"));
    var outside = try tmp.dir.openDir(io_mod.getIo(), "outside", .{ .iterate = true });
    defer outside.close(io_mod.getIo());
    var entries = outside.iterate();
    try std.testing.expectEqual(@as(?std.Io.Dir.Entry, null), try entries.next(io_mod.getIo()));
}

test "the trace folder is an absolute TMPDIR without trailing slashes, the root kept, and /tmp otherwise" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();
    try std.testing.expectEqualStrings("/tmp", traceFolder());

    const cases = [_]struct { tmp_dir: []const u8, folder: []const u8 }{
        .{ .tmp_dir = "", .folder = "/tmp" },
        .{ .tmp_dir = "relative/tmp", .folder = "/tmp" },
        .{ .tmp_dir = "./tmp", .folder = "/tmp" },
        .{ .tmp_dir = "/", .folder = "/" },
        .{ .tmp_dir = "///", .folder = "/" },
        .{ .tmp_dir = "/var/tmp/", .folder = "/var/tmp" },
        .{ .tmp_dir = "/var/tmp", .folder = "/var/tmp" },
    };
    for (cases) |case| {
        try environ.put("TMPDIR", case.tmp_dir);
        try std.testing.expectEqualStrings(case.folder, traceFolder());
    }
}

test "a trace in a folder named with a trailing slash has one slash before its file name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const with_slash = try alloc.print("{s}/", .{dir});
    defer alloc.free(with_slash);

    var written = try writeTraceIn(alloc, with_slash, "{}\n");
    defer written.deinit(alloc);
    discardTrace(&written);
    try expectStartsWith(written.final_path, with_slash);
    try std.testing.expect(std.mem.find(u8, written.final_path, "//") == null);
}

test "a trace with an empty or relative HOME and no FX_HOME names the temp folder's error" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const missing = try alloc.print("{s}/missing", .{dir});
    defer alloc.free(missing);

    profile_paths.resetFxHomeForTest();
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();
    try environ.put("TMPDIR", missing);
    for ([_][]const u8{ "", "relative/home" }) |home| {
        try environ.put("HOME", home);
        try std.testing.expectError(error.FileNotFound, writeTrace(alloc, "{}\n"));
    }
}

/// Waits for the test's cancel, then writes the trace with the cancel still pending, into a temp folder whose name
/// is too long to open: that write fails before any wait, so the cancel meets the fallback folder's creation (R7.3).
fn writeTraceFallingBackTask(io: std.Io, alloc: std.mem.Allocator, folder: []const u8, home: []const u8) anyerror!WrittenTrace {
    var never_set: std.Io.Event = .unset;
    never_set.wait(io) catch |err| switch (err) {
        error.Canceled => {
            io.recancel();
            return writeTraceFallingBack(alloc, folder, home, "{}\n");
        },
    };
    unreachable; // nothing sets `never_set`
}

test "a shutdown cancel while the trace fallback folder is made returns the cancel, not the temp folder's error" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    // Longer than any platform's path limit, so the temp folder fails on the name, before the file system.
    const too_long = try alloc.alloc(u8, 5000);
    defer alloc.free(too_long);
    @memset(too_long, 'a');
    too_long[0] = '/';

    var task = try io.concurrent(writeTraceFallingBackTask, .{ io, alloc, too_long, home });
    if (task.cancel(io)) |written| {
        var left = written;
        discardTrace(&left);
        left.deinit(alloc);
        return error.TestExpectedCanceled;
    } else |err| try std.testing.expectEqual(error.Canceled, err);
    var entries = tmp.dir.iterate();
    try std.testing.expectEqual(@as(?std.Io.Dir.Entry, null), try entries.next(std.testing.io));
}

test "trace log tail leaves out a line its read starts inside" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const cut_path = try alloc.print("{s}/cut.log", .{dir});
    defer alloc.free(cut_path);

    // The read starts 20 bytes into this line, inside its token, and 77 whole
    // lines follow it, under `trace_max_lines`, so every one is written.
    const token_line = "token ghp_" ++ text_utils.repeat("A", 36) ++ " end\n";
    const cut_inside = "token ghp_".len + 10;
    try std.testing.expect(cut_inside < token_line.len);
    const after_bytes = trace_tail_bytes + cut_inside - token_line.len;

    var log: std.Io.Writer.Allocating = .init(alloc);
    defer log.deinit();
    for (0..200) |index| try log.writer.print("before {d}\n", .{index});
    try log.writer.writeAll(token_line);
    var written: usize = 0;
    var line_index: usize = 0;
    while (written < after_bytes) : (line_index += 1) {
        // Lines of 79 bytes and a newline, so 77 of them fit under the cap.
        var line: [80]u8 = undefined;
        @memset(&line, '.');
        _ = try std.mem.print(&line, "after line {d} ", .{line_index});
        line[79] = '\n';
        const take = @min(after_bytes - written, line.len);
        try log.writer.writeAll(line[0..take]);
        written += take;
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "cut.log", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), log.written());
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeTraceLog(&w.records, cut_path);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("trace_log");
    try std.testing.expectEqual(@as(i64, trace_tail_bytes), try testInt(summary, "bytes"));
    try std.testing.expect(try testBool(summary, "older_lines_cut"));
    // The partial line is gone, and every whole line after it stays.
    try std.testing.expectEqual(@as(usize, 77), trace.count("trace_log_line"));
    for (0..trace.count("trace_log_line")) |index| {
        const line = try testString(try trace.nth("trace_log_line", index), "text");
        try expectNotIn(line, "AAAAAA");
    }
    try expectStartsWith(try testString(try trace.nth("trace_log_line", 0), "text"), "after line 0 ");
    try expectStartsWith(try testString(try trace.nth("trace_log_line", 76), "text"), "after line 76 ");
    try expectNotIn(w.out.written(), "AAAAAA");
}

test "trace log tail says older lines were cut when only the line cap drops them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const short_path = try alloc.print("{s}/short.log", .{dir});
    defer alloc.free(short_path);
    const whole_path = try alloc.print("{s}/whole.log", .{dir});
    defer alloc.free(whole_path);

    // 120 short lines fit far inside the byte read, so only the line cap drops
    // the oldest 40; `trace_max_lines` lines fit both limits and drop nothing.
    const short_lines = trace_max_lines + 40;
    var short: std.Io.Writer.Allocating = .init(alloc);
    defer short.deinit();
    for (0..short_lines) |index| try short.writer.print("marker {d}\n", .{index});
    try std.testing.expect(short.written().len < trace_tail_bytes);
    var whole: std.Io.Writer.Allocating = .init(alloc);
    defer whole.deinit();
    for (0..trace_max_lines) |index| try whole.writer.print("marker {d}\n", .{index});
    inline for (.{ .{ "short.log", &short }, .{ "whole.log", &whole } }) |entry| {
        var file = try tmp.dir.createFile(io_mod.getIo(), entry[0], .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), entry[1].written());
    }

    {
        const w = try TestWriter.create();
        defer w.destroy();
        try writeTraceLog(&w.records, short_path);
        var trace = try w.trace();
        defer trace.deinit();
        const summary = try trace.one("trace_log");
        try std.testing.expectEqual(@as(i64, @intCast(short.written().len)), try testInt(summary, "bytes"));
        try std.testing.expect(try testBool(summary, "older_lines_cut"));
        try std.testing.expectEqual(@as(i64, trace_max_lines), try testInt(summary, "lines"));
        try std.testing.expectEqualStrings("marker 40", try testString(try trace.nth("trace_log_line", 0), "text"));
        try std.testing.expectEqualStrings("marker 119", try testString(try trace.nth("trace_log_line", trace_max_lines - 1), "text"));
    }
    {
        const w = try TestWriter.create();
        defer w.destroy();
        try writeTraceLog(&w.records, whole_path);
        var trace = try w.trace();
        defer trace.deinit();
        const summary = try trace.one("trace_log");
        try std.testing.expect(!try testBool(summary, "older_lines_cut"));
        try std.testing.expectEqual(@as(i64, trace_max_lines), try testInt(summary, "lines"));
        try std.testing.expectEqualStrings("marker 0", try testString(try trace.nth("trace_log_line", 0), "text"));
    }
}

test "trace log tail keeps the newest lines, masked, and skips logs it cannot read" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const missing_path = try alloc.print("{s}/missing.log", .{dir});
    defer alloc.free(missing_path);
    const empty_path = try alloc.print("{s}/empty.log", .{dir});
    defer alloc.free(empty_path);
    const big_path = try alloc.print("{s}/big.log", .{dir});
    defer alloc.free(big_path);
    (try tmp.dir.createFile(io_mod.getIo(), "empty.log", .{})).close(io_mod.getIo());
    {
        var big: std.Io.Writer.Allocating = .init(alloc);
        defer big.deinit();
        for (0..400) |index| try big.writer.print("line {d} exa_search AI_GATEWAY_API_KEY=abcdefghijklmnop\n", .{index});
        var file = try tmp.dir.createFile(io_mod.getIo(), "big.log", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), big.written());
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeTraceLog(&w.records, missing_path);
    try writeTraceLog(&w.records, empty_path);
    try std.testing.expectEqual(@as(usize, 0), w.records.count);
    try writeTraceLog(&w.records, big_path);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("trace_log");
    try std.testing.expectEqualStrings(big_path, try testString(summary, "path"));
    try std.testing.expectEqual(@as(i64, trace_tail_bytes), try testInt(summary, "bytes"));
    try std.testing.expect(try testBool(summary, "older_lines_cut"));
    try std.testing.expectEqual(@as(i64, trace_max_lines), try testInt(summary, "lines"));
    try std.testing.expectEqual(trace_max_lines, trace.count("trace_log_line"));
    const last = try trace.nth("trace_log_line", trace_max_lines - 1);
    try std.testing.expectEqualStrings("line 399 web_search AI_GATEWAY_API_KEY=[redacted]", try testString(last, "text"));
    try expectNotIn(w.out.written(), "abcdefghijklmnop");
}

test "trace log emits a bounded masked preview for a trailing line exceeding 6 KiB" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const huge_path = try alloc.print("{s}/huge.log", .{dir});
    defer alloc.free(huge_path);

    {
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        try buf.writer.writeAll("earlier line\n");
        try buf.writer.writeAll("start \x1b[31mred AI_GATEWAY_API_KEY=secretvalue123456 ");
        for (0..trace_tail_bytes + 512) |_| try buf.writer.writeByte('z');
        try buf.writer.writeByte('\n');
        var file = try tmp.dir.createFile(io_mod.getIo(), "huge.log", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), buf.written());
    }

    const w = try TestWriter.create();
    defer w.destroy();
    try writeTraceLog(&w.records, huge_path);
    var trace = try w.trace();
    defer trace.deinit();
    const summary = try trace.one("trace_log");
    try std.testing.expectEqual(@as(i64, 1), try testInt(summary, "lines"));
    try std.testing.expect(try testBool(summary, "older_lines_cut"));
    const preview = try testString(try trace.nth("trace_log_line", 0), "text");
    try expectStartsWith(preview, "start \\x1b[31mred AI_GATEWAY_API_KEY=[redacted] ");
    try std.testing.expect(std.mem.endsWith(u8, preview, trace_line_truncated_marker));
    try std.testing.expect(preview.len <= trace_line_preview_bytes + trace_line_truncated_marker.len);
    try expectNotIn(w.out.written(), "secretvalue123456");
}

/// Seeded text made of pieces that stress JSON escaping, UTF-8 repair, and
/// secret masking, with an occasional raw byte.
fn randomTraceText(random: std.Random, buf: []u8) []const u8 {
    const pieces = [_][]const u8{
        "a",    " ",        "\"",           "\\",       "\n",         "\r",        "\t",               "\x00",     "\x1f",
        "\x7f", "/",        "{",            "]",        "\u{e9}",     "\u{754c}",  "\u{1f600}",        "\u{2028}", "\xff",
        "\xc3", "\xe2\x94", "\xed\xa0\x80", "\xc0\x80", "exa_search", "PASSWORD=", "abcdefghijklmnop", "Bearer ",  "sk-",
    };
    var len: usize = 0;
    const count = random.uintAtMost(usize, 24);
    var byte: [1]u8 = undefined;
    for (0..count) |_| {
        const piece: []const u8 = if (random.uintLessThan(u8, 8) == 0) blk: {
            byte[0] = random.int(u8);
            break :blk &byte;
        } else pieces[random.uintLessThan(usize, pieces.len)];
        if (len + piece.len > buf.len) break;
        @memcpy(buf[len..][0..piece.len], piece);
        len += piece.len;
    }
    return buf[0..len];
}

test "trace text fields read back as the masked, valid UTF-8 text for seeded random input" {
    // The seeds are fixed, so a failure replays; the failing seed is printed.
    const base_seed: u64 = 0x7472_6163_656a_736c;
    for (0..2000) |iteration| {
        const seed = base_seed +% iteration;
        var prng = std.Random.DefaultPrng.init(seed);
        var buf: [256]u8 = undefined;
        const input = randomTraceText(prng.random(), &buf);
        checkTextRoundTrip(input) catch |err| {
            std.debug.print("trace property failed for seed 0x{x}\n", .{seed});
            return err;
        };
    }
}

/// Writes `input` through every string helper and checks what a reader gets.
fn checkTextRoundTrip(input: []const u8) !void {
    const w = try TestWriter.create();
    defer w.destroy();
    try w.records.begin("probe");
    try w.records.text("plain", input);
    try w.records.masked("masked", input);
    try w.records.text("neutral", try neutralized(w.records.arena, input));
    try w.records.beginArray("items");
    try w.records.itemText(input);
    try w.records.endArray();
    try w.records.end();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, w.out.written(), "\n"));

    var trace = try w.trace();
    defer trace.deinit();
    const a = trace.arena.allocator();
    const record = try trace.one("probe");
    const plain = try text_utils.dupeValidUtf8(a, input);
    try std.testing.expectEqualStrings(plain, try testString(record, "plain"));
    try std.testing.expectEqualStrings(plain, record.get("items").?.array.items[0].string);
    const masked = try text_utils.dupeValidUtf8(a, try text_utils.maskSecretsCutShort(a, input));
    try std.testing.expectEqualStrings(masked, try testString(record, "masked"));
    const neutral = try testString(record, "neutral");
    try std.testing.expect(std.mem.count(u8, neutral, "web_search") >= std.mem.count(u8, input, "web_search"));
    if (std.unicode.utf8ValidateSlice(input)) try std.testing.expectEqualStrings(input, try testString(record, "plain"));
}

/// The most bytes of an input that `fuzzRecordText` reads. A saved input past it
/// reads as empty.
const trace_record_text_buffer_bytes = 2048;

fn fuzzRecordText(_: void, smith: *std.testing.Smith) !void {
    var buffer: [trace_record_text_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    try checkTextRoundTrip(buffer[0..len]);
}

test "trace records stay one valid JSON line for fuzzed text" {
    try std.testing.fuzz({}, fuzzRecordText, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "plain words",
            "quote \" backslash \\ line\nbreak\r\ttab \x00\x1f\x7f",
            "caf\xc3\xa9 \xe2\x80 \xff\xfe \xc0\x80 \xed\xa0\x80 \xf0\x9f\x98",
            "AI_GATEWAY_API_KEY=abcdefghijklmnop exa_search \u{2028}",
        }) ++ @import("fuzz_corpus").trace_record_text.*),
    });
}

test "every saved input of the trace_record_text fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").trace_record_text, trace_record_text_buffer_bytes);
}

test "trace stays well formed with every ring full and a long transcript" {
    const alloc = std.testing.allocator;
    const compactor = @import("../compactor/compactor.zig");
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const hostile = "AI_GATEWAY_API_KEY=abcdefghijklmnop \"quoted\" \\ \xff\xc3 \u{2028}\n";
    const big = text_utils.repeat(hostile, 30);
    // Compaction and catalog details hold internal values only and are not
    // masked, so their text has no secret.
    const plain_big = text_utils.repeat("\"quoted\" \\ \xff\xc3 \u{2028}\n", 30);
    // Two of every three calls fail, more than the failure ring holds.
    for (0..diagnostics.tool_call_ring_capacity + 1) |index| {
        diagnostics.recordToolCallResult(.{
            .name = "shell",
            .arguments_json = big,
            .model_output = big,
            .outcome = if (index % 3 == 0) .succeeded else .tool_failed,
            .started_at_ms = io_mod.milliTimestamp(),
        });
    }
    for (0..diagnostics.network_ring_capacity + 1) |index| {
        var call: diagnostics.NetworkCall = .{
            .started_at_ms = @intCast(2_000 + index),
            .duration_ms = 3,
            .status = if (index % 3 == 0) 503 else 200,
            .turn_id = index + 1,
        };
        call.setModel("openai/gpt-5.6-sol");
        call.setGatewayErrorMessage(hostile);
        call.setGatewayRequestShape(big);
        diagnostics.recordNetworkCall(call);
    }
    for (0..diagnostics.render_ring_capacity + 1) |index| diagnostics.recordRenderEvent(.commit, "{d} {s}", .{ index, big });
    for (0..diagnostics.compaction_ring_capacity + 1) |index| compactor.traceFailure(.{ .turn_id = index + 1 }, .retention_exhausted, "{d} {s}", .{ index, plain_big });
    // Each index comes first: the catalog ring folds identical events, and
    // a detail is cut at its bound.
    for (0..diagnostics.model_catalog_ring_capacity + 1) |index| diagnostics.recordModelCatalogEvent(true, .lookup, "{d} {s}", .{ index, plain_big });

    const entry_count = 10_000;
    const entries = try alloc.alloc(TestTranscriptEntry, entry_count);
    defer alloc.free(entries);
    for (entries, 0..) |*entry, index| {
        entry.* = .{ .raw_bytes = .{
            .id = @intCast(index + 1),
            .created_at_ms = @intCast(1_700_000_000_000 + index),
            .bytes = hostile ++ "\x1b[31mred\x1b[0m line\n",
        } };
    }
    var app = struct {
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false } = .{},
            session: struct { agent: struct { history: std.ArrayList(types.HistoryTurn) = .empty } = .{} } = .{},
        } = .{},
        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    }{};
    defer app.agent().worker.deinit(alloc);

    const started = io_mod.milliTimestamp();
    const w = try TestWriter.create();
    defer w.destroy();
    try writeHeader(&w.records, "stress", started);
    try writeProblems(&w.records, &app, null, 0);
    try writeCompaction(&w.records, 0);
    try writeNetwork(&w.records, 0, false);
    try writeModelCatalog(&w.records, &struct {}{});
    try writeToolCalls(&w.records, &.{}, null, 0, false);
    try writeRendererEvents(&w.records);
    var command_lines: CommandLines = .empty;
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    try writeTranscript(&w.records, try prepareTranscript(&w.records, entries, &command_lines, &secrets, &masking));
    try writeEnd(&w.records);

    var trace = try w.trace();
    defer trace.deinit();
    try expectNotIn(w.out.written(), "abcdefghijklmnop");
    try std.testing.expectEqual(@as(i64, @intCast(trace.records.len - 1)), try testInt(trace.records[trace.records.len - 1], "records"));
    try std.testing.expectEqual(diagnostics.tool_call_ring_capacity, trace.count("tool_call"));
    try std.testing.expectEqual(diagnostics.failed_tool_call_capacity, trace.count("failed_tool_call"));
    try std.testing.expect(!try testBool(try trace.one("tool_calls"), "failed_complete"));
    try std.testing.expectEqual(diagnostics.network_ring_capacity, trace.count("network_call"));
    try std.testing.expectEqual(diagnostics.render_ring_capacity, trace.count("renderer_event"));
    try std.testing.expectEqual(diagnostics.compaction_ring_capacity, trace.count("compaction_event"));
    try std.testing.expectEqual(diagnostics.model_catalog_ring_capacity, trace.count("model_catalog_event"));
    try std.testing.expectEqual(@as(usize, entry_count), trace.count("transcript_entry"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(try trace.one("renderer_events"), "overwritten_before"));
    try std.testing.expectEqual(@as(i64, 1), try testInt(try trace.one("compaction"), "overwritten_before"));
    try std.testing.expect(!try testBool(try trace.one("tool_calls"), "complete"));
    try std.testing.expect(!try testBool(try trace.one("network"), "complete"));
    const problems = network_problems_shown + tool_problems_shown + compaction_problems_shown + model_catalog_problems_shown;
    try std.testing.expectEqual(@as(i64, problems), try testInt(try trace.one("problems"), "count"));
    try std.testing.expectEqual(problems, trace.count("problem"));
    const last_entry = try trace.nth("transcript_entry", entry_count - 1);
    const last_text = try testString(last_entry, "text");
    try expectStartsWith(last_text, "AI_GATEWAY_API_KEY=[redacted]");
    try std.testing.expect(std.mem.find(u8, last_text, "\\xff\\xc3") != null);
    try expectEndsWith(last_text, "\nred line");
}

/// The first `problem` record of `kind`, or null.
fn problemOfKind(trace: *const TestTrace, kind: []const u8) ?std.json.ObjectMap {
    for (trace.records) |record| {
        if (!std.mem.eql(u8, record.get("type").?.string, "problem")) continue;
        const found = record.get("kind") orelse continue;
        if (std.mem.eql(u8, found.string, kind)) return record;
    }
    return null;
}

test "crash-mode problems do not wait while a worker holds its lock" {
    const busy_wait_ms: u32 = 500;
    const FakeApp = struct {
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false } = .{},
            session: struct { agent: struct { history: std.ArrayList(types.HistoryTurn) = .empty } = .{} } = .{},
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: FakeApp = .{};
    defer app.agent().worker.deinit(std.testing.allocator);
    const Probe = struct {
        app: *FakeApp,
        records: *TestWriter,
        held: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        finished: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn hold(self: *@This()) void {
            self.app.main_agent.worker.worker_mutex.lockUncancelable(io_mod.getIo());
            self.held.set(io_mod.getIo());
            self.release.waitUncancelable(io_mod.getIo());
            self.app.main_agent.worker.worker_mutex.unlock(io_mod.getIo());
        }

        fn report(self: *@This()) void {
            defer self.finished.set(io_mod.getIo());
            const r = &self.records.records;
            self.run(r) catch |err| {
                self.failure = err;
            };
        }

        fn run(self: *@This(), r: *Records) !void {
            try r.begin("current_state");
            try writeWorkerState(r, &self.app.main_agent.worker);
            try r.end();
            try writeProblems(r, self.app, null, 0);
        }
    };
    const w = try TestWriter.create();
    defer w.destroy();
    var probe: Probe = .{ .app = &app, .records = w };
    const holder = try std.Thread.spawn(.{}, Probe.hold, .{&probe});
    const held = testing_event.setInTime(&probe.held);
    const reporter = try std.Thread.spawn(.{}, Probe.report, .{&probe});
    const finished = testing_event.setWithin(&probe.finished, busy_wait_ms);
    probe.release.set(io_mod.getIo());
    holder.join();
    reporter.join();
    try std.testing.expect(held);
    try std.testing.expect(finished);
    try std.testing.expect(probe.failure == null);

    var trace = try w.trace();
    defer trace.deinit();
    const current = try trace.one("current_state");
    const worker = (current.get("worker") orelse return error.TestExpectedWorkerStatus).object;
    try std.testing.expectEqualStrings("unavailable", try testString(worker, "status"));
    try expectAbsent(current, "pending_questions");
    try std.testing.expect(problemOfKind(&trace, "active_turn") == null);
    const busy = problemOfKind(&trace, "worker_unavailable") orelse return error.TestExpectedWorkerUnavailable;
    try std.testing.expectEqualStrings("lock_busy", try testString(busy, "reason"));
}

test "MCP records do not wait for saved logins to be read" {
    const Status = struct {
        name: []const u8,
        state: enum { ready, failed, retrying, missing_env, invalid_env, idle },
        transport: enum { http, stdio },
        tools: usize,
        signed_in: bool,
        needs_login: bool,
        last_error: ?[]const u8 = null,
        missing: ?[]const u8 = null,
    };
    const FakeApp = struct {
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false } = .{},
            session: struct { agent: struct { history: std.ArrayList(types.HistoryTurn) = .empty } = .{} } = .{},
        } = .{},
        statuses: []const Status = &.{
            .{ .name = "remote", .state = .idle, .transport = .http, .tools = 0, .signed_in = false, .needs_login = false },
            .{ .name = "down", .state = .failed, .transport = .stdio, .tools = 0, .signed_in = false, .needs_login = false, .last_error = "it fell over" },
        },
        /// Set once the saved logins are read, as the MCP host's owner sets
        /// `credentials_restored`.
        credentials_restored: std.Io.Event = .unset,
        waiting_reads: std.atomic.Value(u32) = .init(0),
        immediate_reads: std.atomic.Value(u32) = .init(0),

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }

        /// Waits for the saved logins, as `mcp_host.Runtime.statuses` does. No
        /// report calls it.
        pub fn mcpHostStatuses(self: *@This(), _: std.mem.Allocator) std.mem.Allocator.Error!?[]const Status {
            _ = self.waiting_reads.fetchAdd(1, .monotonic);
            self.credentials_restored.waitUncancelable(io_mod.getIo());
            return self.statuses;
        }

        /// Says whether the saved logins were read without waiting for them,
        /// as `app_mcp_runtime.State.hostStatusesForReport` does.
        pub fn mcpHostStatusesForReport(self: *@This(), _: std.mem.Allocator) std.mem.Allocator.Error!?struct { statuses: []const Status, saved_logins_read: bool } {
            _ = self.immediate_reads.fetchAdd(1, .monotonic);
            return .{ .statuses = self.statuses, .saved_logins_read = self.credentials_restored.isSet() };
        }
    };
    var app: FakeApp = .{};
    defer app.agent().worker.deinit(std.testing.allocator);
    const Probe = struct {
        app: *FakeApp,
        records: *TestWriter,
        finished: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn report(self: *@This()) void {
            defer self.finished.set(io_mod.getIo());
            const r = &self.records.records;
            const mcp = mcpStatusesForReport(self.app, r.arena) catch |err| {
                self.failure = err;
                return;
            };
            writeProblems(r, self.app, mcp, 0) catch |err| {
                self.failure = err;
                return;
            };
            writeRuntimeContext(r, mcp) catch |err| {
                self.failure = err;
            };
        }
    };
    const w = try TestWriter.create();
    defer w.destroy();
    var probe: Probe = .{ .app = &app, .records = w };
    const reporter = try std.Thread.spawn(.{}, Probe.report, .{&probe});
    const finished = testing_event.setInTime(&probe.finished);
    app.credentials_restored.set(io_mod.getIo());
    reporter.join();
    if (!finished) return error.CrashReportWaitedForMcpLogins;
    try std.testing.expect(probe.failure == null);
    try std.testing.expectEqual(@as(u32, 0), app.waiting_reads.load(.monotonic));
    // One read serves the problems and the runtime context.
    try std.testing.expectEqual(@as(u32, 1), app.immediate_reads.load(.monotonic));

    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(i64, 2), try testInt(try trace.one("runtime_context"), "mcp_servers"));
    // Taken before the logins were read, the report says so and states no login.
    try std.testing.expectEqualStrings("not_read", try testString(try trace.one("runtime_context"), "mcp_saved_logins"));
    try expectAbsent(try trace.nth("mcp_server", 0), "signed_in");
    const down = problemOfKind(&trace, "mcp_server") orelse return error.TestExpectedMcpProblem;
    try std.testing.expectEqualStrings("failed", try testString(down, "issue"));
    try std.testing.expectEqualStrings("down", try testString(down, "name"));
}

test "a report lists no MCP server for an app with only the status read that waits" {
    const Status = struct {
        name: []const u8,
        state: enum { ready, failed, retrying, missing_env, invalid_env, idle },
        transport: enum { http, stdio },
        tools: usize,
        signed_in: bool,
        needs_login: bool,
        last_error: ?[]const u8 = null,
        missing: ?[]const u8 = null,
    };
    // An app with no `mcpHostStatusesForReport`: every report needs the read that never waits.
    const StubApp = struct {
        statuses: []const Status,
        reads: usize = 0,

        pub fn mcpHostStatuses(self: *@This(), _: std.mem.Allocator) !?[]const Status {
            self.reads += 1;
            return self.statuses;
        }
    };
    var stub: StubApp = .{ .statuses = &.{
        .{ .name = "down", .state = .failed, .transport = .stdio, .tools = 0, .signed_in = false, .needs_login = false, .last_error = "it fell over" },
    } };
    const w = try TestWriter.create();
    defer w.destroy();
    // `takeSnapshot` gives such an app's report no statuses.
    try writeRuntimeContext(&w.records, null);
    try writeMcpHostProblems(&w.records, &stub, null);
    var trace = try w.trace();
    defer trace.deinit();
    try std.testing.expectEqual(@as(i64, 0), try testInt(try trace.one("runtime_context"), "mcp_servers"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("mcp_server"));
    try std.testing.expectEqual(@as(usize, 0), trace.count("problem"));
    try std.testing.expectEqual(@as(usize, 0), stub.reads);
}

test "crash-mode git record is skipped and runs no git" {
    const w = try TestWriter.create();
    defer w.destroy();
    try writeGit(&w.records, "/nonexistent-fx-2172", .crash_report);
    var trace = try w.trace();
    defer trace.deinit();
    const git = try trace.one("git");
    try std.testing.expectEqualStrings("skipped", try testString(git, "status"));
    try std.testing.expectEqualStrings("crash_report", try testString(git, "reason"));
    try expectAbsent(git, "repository");
    try expectAbsent(git, "branch");
    try expectAbsent(git, "error");
}

test "trace log path for a report never falls back to a refused FX_TRACE_LOG" {
    const alloc = std.testing.allocator;
    io_mod.resetEnvironForTest();
    defer io_mod.resetEnvironForTest();
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const fifo = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(fifo);
    const fifo_z = try alloc.allocSentinel(u8, fifo.len, 0);
    defer alloc.free(fifo_z);
    @memcpy(fifo_z, fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo_z, 0o600));

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("FX_TRACE_LOG", fifo);
    io_mod.setEnvironMap(&env);

    // Configuring refuses the FIFO without blocking, so no file sink is active.
    try debug_trace.configureForTest(alloc, fifo);
    const active = try debug_trace.activeLogPathAlloc(alloc);
    defer if (active) |path| alloc.free(path);
    try std.testing.expectEqual(@as(?[]u8, null), active);
    const report_path = try traceLogPathAlloc(alloc);
    defer if (report_path) |path| alloc.free(path);
    try std.testing.expectEqual(@as(?[]u8, null), report_path);
}

test "golden byte-exact JSONL for trace_report record emitters" {
    const w = try TestWriter.create();
    defer w.destroy();
    const r = &w.records;

    // 1. writeHeader + writeEnd framing (use deterministic version + timestamp).
    try writeHeader(r, "9.9.9", 1_700_000_000_123);

    // 2. writeProcessMemory: parsed shape + fallback lines shape.
    try r.begin("proc_probe");
    try writeProcessMemory(r, "  PID  PPID   RSS    VSZ ELAPSED STAT\n  123     1  4096  16384   01:23 S+\n");
    try r.end();
    try r.begin("proc_lines");
    try writeProcessMemory(r, "unexpected line 1  \nunexpected line 2\t\n");
    try r.end();

    // 3. writeOsErrorFields.
    try r.begin("os_error");
    try writeOsErrorFields(r, .{ .at_ms = 1_700_000_000_000, .call = .connect, .errno = @backingInt(std.posix.E.CONNREFUSED) });
    try r.end();

    // 4. writeCompactionEventFields.
    var ce: diagnostics.CompactionEvent = .{
        .timestamp_ms = 1_700_000_000_500,
        .sequence = 7,
        .turn_id = 3,
        .step_id = 2,
        .subagent_id = 5,
        .failed = true,
        .kind = .summary_transport_failed,
        .truncated = false,
    };
    @memcpy(ce.detail_buf[0.."timeout on web".len], "timeout on web");
    ce.detail_len = "timeout on web".len;
    try r.begin("compaction_event");
    try writeCompactionEventFields(r, &ce);
    try r.end();

    // 5. writeInterruptedTurn.
    var read_name = "read_file".*;
    var shell_name = "shell".*;
    var completed = [_][]u8{ &read_name, &shell_name };
    const history = [_]types.HistoryTurn{.{
        .interrupted = .{
            .user = .{ .text = @constCast("hi") },
            .tool_call = .{
                .id = "c1",
                .name = "shell",
                .arguments_json = "{\"cmd\":\"echo ok\"}",
            },
            .completed_tool_names = &completed,
        },
    }};
    try writeInterruptedTurn(r, &history);

    // 6. writeNetworkCallFields: populated + minimal.
    var nc_full: diagnostics.NetworkCall = .{
        .started_at_ms = 1_700_000_001_000,
        .kind = .gateway,
        .subagent_id = 9,
        .status = 502,
        .duration_ms = 420,
        .response_bytes = 2048,
        .input_tokens = 1200,
        .output_tokens = 300,
        .cache_read_tokens = 500,
        .cache_write_tokens = 100,
        .first_output_ms = 85,
        .is_web_search = true,
        .web_search_requests = 2,
        .turn_id = 4,
        .step_id = 1,
    };
    nc_full.setModel("openai/gpt-5");
    nc_full.setProvider("gateway");
    nc_full.setError("HttpError");
    nc_full.setTerminalStopReason("error");
    nc_full.setProviderStopReason("server_error");
    nc_full.setGenerationId("gen_abc");
    nc_full.setServedBy("edge-1");
    nc_full.setEffort("high");
    nc_full.setGatewayErrorMessage("bad gateway");
    nc_full.setGatewaySchemaDiagnostic("missing field");
    nc_full.setGatewayRequestShape("messages=2");
    try r.begin("network_call");
    try writeNetworkCallFields(r, &nc_full, &.{});
    try r.end();

    var nc_min: diagnostics.NetworkCall = .{ .started_at_ms = 0 };
    nc_min.setModel("openai/gpt-5");
    try r.begin("network_call");
    try writeNetworkCallFields(r, &nc_min, &.{});
    try r.end();

    // 7. writeSignInEventFields + writeModelCatalogEventFields.
    var se: diagnostics.SignInEvent = .{ .timestamp_ms = 1_700_000_002_000, .sequence = 11, .failed = false, .kind = .refresh, .truncated = false };
    try r.begin("sign_in_event");
    try writeSignInEventFields(r, &se);
    try r.end();

    var mce: diagnostics.ModelCatalogEvent = .{ .timestamp_ms = 1_700_000_002_500, .sequence = 12, .failed = true, .kind = .load, .truncated = true };
    @memcpy(mce.detail_buf[0.."offline".len], "offline");
    mce.detail_len = "offline".len;
    try r.begin("model_catalog_event");
    try writeModelCatalogEventFields(r, &mce);
    try r.end();

    // 8. writeToolCallFields + writeOutcomeCounts + writeToolPayload + writeToolResultPreview + writeKeptText + writeRedefinedCommand.
    var tc: diagnostics.ToolCallMetric = .{
        .started_at_ms = 1_700_000_003_000,
        .duration_ms = 15,
        .subagent_id = 0,
        .outcome = .succeeded,
    };
    tc.setName("read_file");
    tc.call_id = .of("call_1");
    tc.setArgs("{\"path\":\"a.txt\"}");
    tc.setResult("hello world\nsecond line");
    try r.begin("tool_call");
    try writeToolCallFields(r, &tc);
    try writeToolPayload(r, "args", tc.args(), tc.args_len, tc.args_total_bytes);
    try writeToolResultPreview(r, tc.result(), tc.result_total_bytes);
    var counts: [std.enums.values(diagnostics.ToolCallOutcome).len]u64 = @splat(0);
    counts[@backingInt(diagnostics.ToolCallOutcome.succeeded)] = 4;
    counts[@backingInt(diagnostics.ToolCallOutcome.rejected)] = 1;
    try writeOutcomeCounts(r, &counts);
    try r.end();

    var kept: diagnostics.KeptText = .{};
    @memcpy(kept.buf[0.."{\"command\":\"ls\"}".len], "{\"command\":\"ls\"}");
    kept.head_len = "{\"command\":\"ls\"}".len;
    kept.total_bytes = "{\"command\":\"ls\"}".len;
    try r.begin("kept_probe");
    try writeKeptText(r, "args", &kept);
    try r.beginArray("redefined");
    var red: shell_snapshot.RedefinedCommand = .{ .name = "ls", .kind = .alias };
    @memcpy(red.target_buf[0.."eza".len], "eza");
    red.target_len = "eza".len;
    try writeRedefinedCommand(r, &red);
    try r.endArray();
    try r.end();

    // 9. writePermissions (unavailable + available).
    try writePermissions(r, null);
    const grants = [_]types.PermissionGrant{.{ .tool_name = @constCast("edit_file"), .target_path = @constCast("/tmp/a.zig"), .shell_epoch = 0 }};
    try writePermissions(r, &grants);

    // 10. writeAutoReviewRecords + writeAutoReviewFields (with attempts).
    var ar: diagnostics.AutoReview = .{
        .at_ms = 1_700_000_004_000,
        .outcome = .caution,
        .risk = .high,
        .origin = .subagent,
        .reused = false,
        .elapsed_ms = 91,
        .attempts_omitted = 1,
    };
    @memcpy(ar.tool_name_buf[0.."shell".len], "shell");
    ar.tool_name_len = "shell".len;
    @memcpy(ar.reason_buf[0.."rm command".len], "rm command");
    ar.reason_len = "rm command".len;
    ar.call_id = .of("call_99");
    @memcpy(ar.action_kind_buf[0.."shell".len], "shell");
    ar.action_kind_len = "shell".len;
    @memcpy(ar.action_buf[0.."rm -rf /tmp/x".len], "rm -rf /tmp/x");
    ar.action_len = "rm -rf /tmp/x".len;
    ar.action_total_bytes = "rm -rf /tmp/x".len;
    @memcpy(ar.rationale_buf[0.."cleanup".len], "cleanup");
    ar.rationale_len = "cleanup".len;
    ar.rationale_total_bytes = "cleanup".len;
    ar.attempts_buf[0] = .{ .result = .transient_failure, .elapsed_ms = 45, .http_status = 503 };
    ar.attempts_len = 1;
    const ar_slice = [_]diagnostics.AutoReview{ar};
    try writeAutoReviewRecords(r, .{ .reviews = 1, .reused = 0, .caution = 1 }, &ar_slice, &ar_slice);

    // 11. writeGitParts (refused + normal + timeout/signal/unfinished).
    try writeGitParts(r, .{ .refused = .git_too_old });
    try writeGitParts(r, .{
        .in_git_repo = true,
        .branch = @constCast("main"),
        .status = @constCast(" M a.zig\n?? b.zig"),
        .log = @constCast("abc1234 init"),
        .staged = @constCast("1\t0\ta.zig"),
        .unstaged = @constCast("2\t1\ta.zig"),
    });
    var unfinished: std.enums.EnumMap(git_context.Part, git_context.Unfinished) = .{};
    unfinished.put(.status, .timeout);
    try writeGitParts(r, .{ .timed_out = true, .signal = 9, .unfinished = unfinished, .in_git_repo = false });

    // 12. writeSkillRecords.
    const skills = [_]skill_runtime.Skill{.{
        .name = "alpha",
        .description = "desc",
        .path = "/tmp/alpha/SKILL.md",
        .source = .global_fx,
    }};
    const skill_probs = [_]skill_runtime.SkillDiagnostic{.{
        .scope = .candidate,
        .path = "/tmp/bad/SKILL.md",
        .source = .workspace_agents,
        .cause = .{ .invalid_metadata = .missing_name },
    }};
    try writeSkillRecords(r, &skills, &skill_probs);

    // 13. writeSubagentRecords (empty + populated).
    const rows = [_]app_agents_runtime.TraceRow{testSubagentRow("sess-1", "worker-1")};
    const turns = [_]diagnostics.SubagentTurn{testSubagentTurn(1, "sess-1", "done", "do work")};
    try writeSubagentRecords(r, .{
        .rows = &rows,
        .registry_read = .skipped,
        .turns = &turns,
        .turns_total = 1,
    });

    // 14. writeLastShutdown + writeLastCrash.
    try writeLastShutdown(r, "{\"total_ms\":120,\"recorded_at_ms\":1700000005000,\"stages\":[{\"name\":\"flush\",\"step_ms\":30}]}");
    try writeLastCrash(r, null, 1_700_000_005_000);

    // 15. writeEnd.
    try writeEnd(r);

    const expected = try std.testing.allocator.print(
        "{{\"type\":\"fx_trace\",\"format_version\":1,\"fx_version\":\"9.9.9\",\"git_commit\":\"{s}\",\"update_channel\":\"{s}\",\"written_at\":\"2023-11-14T22:13:20.123Z\",\"written_at_ms\":1700000000123,\"notice\":\"{s}\"}}\n" ++
            "{{\"type\":\"proc_probe\",\"memory\":{{\"pid\":123,\"ppid\":1,\"rss_kib\":4096,\"vsz_kib\":16384,\"elapsed\":\"01:23\",\"stat\":\"S+\"}}}}\n" ++
            "{{\"type\":\"proc_lines\",\"memory_lines\":[\"unexpected line 1\",\"unexpected line 2\"]}}\n" ++
            "{{\"type\":\"os_error\",\"at\":\"2023-11-14T22:13:20.000Z\",\"at_ms\":1700000000000,\"call\":\"connect\",\"errno\":{d},\"errno_name\":\"ECONNREFUSED\"}}\n" ++
            "{{\"type\":\"compaction_event\",\"at\":\"2023-11-14T22:13:20.500Z\",\"at_ms\":1700000000500,\"sequence\":7,\"event\":\"summary_transport_failed\",\"turn_id\":3,\"step_id\":2,\"subagent_id\":5,\"failed\":true,\"detail\":\"timeout on web\",\"truncated\":false}}\n" ++
            "{{\"type\":\"interrupted_turn\",\"in_flight_tool\":\"shell\",\"in_flight_args\":\"{{\\\"cmd\\\":\\\"echo ok\\\"}}\",\"in_flight_args_bytes\":17,\"completed_tools\":[\"read_file\",\"shell\"]}}\n" ++
            "{{\"type\":\"network_call\",\"at\":\"2023-11-14T22:13:21.000Z\",\"at_ms\":1700000001000,\"model\":\"openai/gpt-5\",\"kind\":\"gateway\",\"provider\":\"gateway\",\"source\":\"subagent\",\"subagent_id\":9,\"error\":\"HttpError\",\"status\":502,\"duration_ms\":420,\"response_bytes\":2048,\"input_tokens\":1200,\"output_tokens\":300,\"cache_read_tokens\":500,\"cache_write_tokens\":100,\"first_output_ms\":85,\"web_search_requests\":2,\"stop_reason\":\"error\",\"provider_stop_reason\":\"server_error\",\"turn_id\":4,\"step_id\":1,\"generation_id\":\"gen_abc\",\"served_by\":\"edge-1\",\"effort\":\"high\",\"gateway_error\":\"bad gateway\",\"gateway_schema\":\"missing field\",\"request_shape\":\"messages=2\"}}\n" ++
            "{{\"type\":\"network_call\",\"model\":\"openai/gpt-5\",\"kind\":\"gateway\",\"source\":\"parent\",\"duration_ms\":0,\"response_bytes\":0}}\n" ++
            "{{\"type\":\"sign_in_event\",\"at\":\"2023-11-14T22:13:22.000Z\",\"at_ms\":1700000002000,\"sequence\":11,\"event\":\"refresh\",\"failed\":false,\"truncated\":false}}\n" ++
            "{{\"type\":\"model_catalog_event\",\"at\":\"2023-11-14T22:13:22.500Z\",\"at_ms\":1700000002500,\"sequence\":12,\"event\":\"load\",\"failed\":true,\"detail\":\"offline\",\"truncated\":true}}\n" ++
            "{{\"type\":\"tool_call\",\"at\":\"2023-11-14T22:13:23.000Z\",\"at_ms\":1700000003000,\"name\":\"read_file\",\"outcome\":\"succeeded\",\"duration_ms\":15,\"source\":\"parent\",\"call_id\":\"call_1\",\"args\":\"{{\\\"path\\\":\\\"a.txt\\\"}}\",\"args_bytes\":16,\"result_preview\":\"hello world\",\"result_bytes\":23,\"outcomes\":{{\"succeeded\":4,\"rejected\":1,\"command_failed\":0,\"tool_failed\":0,\"runtime_failed\":0}}}}\n" ++
            "{{\"type\":\"kept_probe\",\"args\":\"{{\\\"command\\\":\\\"ls\\\"}}\",\"args_bytes\":16,\"redefined\":[{{\"name\":\"ls\",\"kind\":\"alias\",\"alias_of\":\"eza\"}}]}}\n" ++
            "{{\"type\":\"permissions\",\"status\":\"unavailable\",\"reason\":\"lock_busy\"}}\n" ++
            "{{\"type\":\"permissions\",\"grants\":1}}\n" ++
            "{{\"type\":\"permission_grant\",\"tool\":\"edit_file\",\"target\":\"/tmp/a.zig\"}}\n" ++
            "{{\"type\":\"auto_reviews\",\"reviews\":1,\"reused\":0,\"outcomes\":{{\"clear\":0,\"caution\":1,\"unavailable\":0,\"held\":0,\"error\":0}},\"held_retained\":1,\"held_complete\":true,\"recent_retained\":1,\"recent_complete\":true}}\n" ++
            "{{\"type\":\"held_auto_review\",\"at\":\"2023-11-14T22:13:24.000Z\",\"at_ms\":1700000004000,\"outcome\":\"caution\",\"risk\":\"high\",\"reason\":\"rm command\",\"tool\":\"shell\",\"origin\":\"subagent\",\"reused\":false,\"elapsed_ms\":91,\"attempts\":[{{\"result\":\"transient_failure\",\"elapsed_ms\":45,\"http_status\":503}}],\"attempts_omitted\":1,\"call_id\":\"call_99\",\"action_kind\":\"shell\",\"action\":\"rm -rf /tmp/x\",\"action_bytes\":13,\"rationale\":\"cleanup\",\"rationale_bytes\":7}}\n" ++
            "{{\"type\":\"auto_review\",\"at\":\"2023-11-14T22:13:24.000Z\",\"at_ms\":1700000004000,\"outcome\":\"caution\",\"risk\":\"high\",\"reason\":\"rm command\",\"tool\":\"shell\",\"origin\":\"subagent\",\"reused\":false,\"elapsed_ms\":91,\"attempts\":[{{\"result\":\"transient_failure\",\"elapsed_ms\":45,\"http_status\":503}}],\"attempts_omitted\":1,\"call_id\":\"call_99\",\"action_kind\":\"shell\",\"action\":\"rm -rf /tmp/x\",\"action_bytes\":13,\"rationale\":\"cleanup\",\"rationale_bytes\":7}}\n" ++
            "{{\"type\":\"git\",\"refused\":\"git_too_old\"}}\n" ++
            "{{\"type\":\"git\",\"repository\":true,\"branch\":\"main\",\"status\":[\" M a.zig\",\"?? b.zig\"],\"commits\":[\"abc1234 init\"],\"staged\":[\"1\\t0\\ta.zig\"],\"unstaged\":[\"2\\t1\\ta.zig\"]}}\n" ++
            "{{\"type\":\"git\",\"error\":\"timeout\",\"timeout_ms\":3000,\"signal\":9,\"unfinished\":{{\"status\":\"timeout\"}},\"repository\":false}}\n" ++
            "{{\"type\":\"skills\",\"found\":1,\"load_problems\":1}}\n" ++
            "{{\"type\":\"skill\",\"name\":\"alpha\",\"source\":\"global ~/.fx/skills\"}}\n" ++
            "{{\"type\":\"skill_problem\",\"scope\":\"candidate\",\"path\":\"/tmp/bad/SKILL.md\",\"source\":\"workspace .agents/skills\",\"cause\":\"invalid_metadata\",\"metadata\":\"missing_name\"}}\n" ++
            "{{\"type\":\"subagents\",\"open\":1,\"turns_retained\":1,\"turns_total\":1,\"registry\":{{\"status\":\"skipped\",\"reason\":\"crash_report\"}}}}\n" ++
            "{{\"type\":\"subagent\",\"open\":true,\"name\":\"worker-1\",\"session_id\":\"sess-1\",\"profile\":\"agent\",\"state\":\"idle\",\"activity\":\"unknown\",\"last_outcome\":\"unknown\",\"model\":\"openai/gpt-5\",\"effort\":\"high\",\"task\":\"do work\",\"task_bytes\":7,\"turns_retained\":1,\"tool_calls\":{{\"retained\":0,\"not_succeeded\":0}}}}\n" ++
            "{{\"type\":\"subagent_turn\",\"session_id\":\"sess-1\",\"source\":\"subagent\",\"subagent_id\":1,\"outcome\":\"done\",\"model\":\"openai/gpt-5\",\"effort\":\"high\",\"started_at\":\"1970-01-01T00:00:01.000Z\",\"started_at_ms\":1000,\"duration_ms\":25}}\n" ++
            "{{\"type\":\"last_shutdown\",\"status\":\"recorded\",\"total_ms\":120,\"recorded_at\":\"2023-11-14T22:13:25.000Z\",\"recorded_at_ms\":1700000005000,\"stages\":[{{\"name\":\"flush\",\"step_ms\":30}}]}}\n" ++
            "{{\"type\":\"last_crash\",\"status\":\"none\"}}\n" ++
            "{{\"type\":\"end\",\"records\":29}}\n",
        .{ build_options.git_commit, build_options.update_channel, notice_text, @backingInt(std.posix.E.CONNREFUSED) },
    );
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, w.out.written());
}

test "the process snapshot holds at the process door once a close saved" {
    const ProcessRead = struct {
        fn run() void {
            // Only whether the start held counts; ps may be missing.
            const out = processMemorySnapshot(std.testing.allocator, std.c.getpid()) catch return;
            std.testing.allocator.free(out);
        }
    };
    try std.testing.expect(try testing_close_hold.heldAfterSave(ProcessRead.run, .{}));
}

test "a cancelled /trace job stops while it reads a long saved crash report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var report: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    try report.appendSlice(a, crash_panic.formatRecord(&buf, "9.9.9", "abc1234", crash_test_now_ms, "panic", "boom"));
    for (0..2 * crash_lines_per_cancel_check) |_| try report.appendSlice(a, "{\"type\":\"transcript_line\",\"text\":\"x\"}\n");

    var cancelled: std.atomic.Value(bool) = .init(true);
    const stopped = try TestWriter.create();
    defer stopped.destroy();
    stopped.records.cancel = &cancelled;
    try std.testing.expectError(error.Canceled, writeLastCrash(&stopped.records, report.items, crash_test_now_ms));

    // A job that runs on reads it whole.
    cancelled.store(false, .release);
    const read = try TestWriter.create();
    defer read.destroy();
    read.records.cancel = &cancelled;
    try writeLastCrash(&read.records, report.items, crash_test_now_ms);
    var trace = try read.trace();
    defer trace.deinit();
    try std.testing.expectEqualStrings("recorded", try testString(try trace.one("last_crash"), "status"));
}

test "a partial trace with a far future, far past, or future mtime is left, and an old one is still removed" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    // tmpfs keeps a 64-bit tv_sec as it is, where most disk file systems clamp it, so the test runs in /dev/shm
    // when there is one.
    var shm = std.Io.Dir.openDirAbsolute(io, "/dev/shm", .{}) catch return error.SkipZigTest;
    defer shm.close(io);
    var random_bytes: [6]u8 = undefined;
    io.random(&random_bytes);
    const sub = std.fmt.bytesToHex(random_bytes, .lower);
    var name_buf: [64]u8 = undefined;
    const sub_name = try std.mem.print(&name_buf, "fx-trace-mtime-test-{s}", .{&sub});
    shm.createDir(io, sub_name, .default_dir) catch return error.SkipZigTest;
    // A defer cannot return the error; a folder left here holds only the test's empty files.
    defer shm.deleteTree(io, sub_name) catch {};
    var dir = try shm.openDir(io, sub_name, .{});
    defer dir.close(io);
    const dir_path = try std.mem.concat(alloc, u8, &.{ "/dev/shm/", sub_name });
    defer alloc.free(dir_path);

    const now_ms = io_mod.milliTimestamp();
    const Case = struct { name: []const u8, mtime_ns: i96, removed: bool };
    const cases = [_]Case{
        .{ .name = "fx-trace-far-future.jsonl.partial", .mtime_ns = @as(i96, 10_000_000_000_000_000) * std.time.ns_per_s, .removed = false },
        .{ .name = "fx-trace-far-past.jsonl.partial", .mtime_ns = @as(i96, -10_000_000_000_000_000) * std.time.ns_per_s, .removed = false },
        .{ .name = "fx-trace-future.jsonl.partial", .mtime_ns = @as(i96, now_ms + std.time.ms_per_day) * std.time.ns_per_ms, .removed = false },
        .{ .name = "fx-trace-old.jsonl.partial", .mtime_ns = @as(i96, now_ms - stale_partial_trace_age_ms - 60_000) * std.time.ns_per_ms, .removed = true },
    };
    for (cases) |case| {
        try dir.writeFile(io, .{ .sub_path = case.name, .data = "{" });
        var file = try dir.openFile(io, case.name, .{ .mode = .read_write });
        defer file.close(io);
        const at: std.Io.Timestamp = .{ .nanoseconds = case.mtime_ns };
        try file.setTimestamps(io, .{ .access_timestamp = .{ .new = at }, .modify_timestamp = .{ .new = at } });
        // A file system that clamps the time does not hold the case.
        if ((try file.stat(io)).mtime.nanoseconds != case.mtime_ns) return error.SkipZigTest;
    }

    try removeStalePartialTraces(dir_path, now_ms);

    for (cases) |case| {
        const left = if (dir.access(io, case.name, .{})) |_| true else |_| false;
        try std.testing.expectEqual(!case.removed, left);
    }
}

test "a partial trace is stale only between 1970 and the cutoff, for any time the file system gives" {
    const now_ms: i64 = 1_800_000_000_000;
    const cutoff_ns = @as(i96, now_ms - stale_partial_trace_age_ms) * std.time.ns_per_ms;
    try std.testing.expect(partialTraceIsStale(0, now_ms));
    try std.testing.expect(partialTraceIsStale(cutoff_ns, now_ms));
    try std.testing.expect(!partialTraceIsStale(cutoff_ns + 1, now_ms));
    try std.testing.expect(!partialTraceIsStale(@as(i96, now_ms) * std.time.ns_per_ms, now_ms));
    try std.testing.expect(!partialTraceIsStale(-1, now_ms));
    for ([_]i96{ std.math.minInt(i96), @as(i96, -10_000_000_000_000_000) * std.time.ns_per_s }) |far_past| {
        try std.testing.expect(!partialTraceIsStale(far_past, now_ms));
    }
    for ([_]i96{ std.math.maxInt(i96), @as(i96, 10_000_000_000_000_000) * std.time.ns_per_s }) |far_future| {
        try std.testing.expect(!partialTraceIsStale(far_future, now_ms));
    }
    // A clock at either end of its type holds the cutoff instead of overflowing.
    try std.testing.expect(!partialTraceIsStale(0, std.math.minInt(i64)));
    try std.testing.expect(partialTraceIsStale(std.math.maxInt(i64), std.math.maxInt(i64)));
}

/// Waits for the test's cancel, then writes the trace with the cancel still pending, as a job's write that
/// shutdown cancelled before it began (R7.3).
fn writeTraceInTask(io: std.Io, alloc: std.mem.Allocator, dir: []const u8, contents: []const u8) anyerror!WrittenTrace {
    var never_set: std.Io.Event = .unset;
    never_set.wait(io) catch |err| switch (err) {
        error.Canceled => {
            io.recancel();
            return writeTraceIn(alloc, dir, contents);
        },
    };
    unreachable; // nothing sets `never_set`
}

test "a trace write that shutdown cancels before it starts writes no partial trace" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    var task = try io.concurrent(writeTraceInTask, .{ io, alloc, dir, "{\"type\":\"end\",\"records\":0}\n" });
    // The write begins with the cancel pending and meets it at its first wait: the scan for stale partial traces.
    if (task.cancel(io)) |written| {
        var left = written;
        discardTrace(&left);
        left.deinit(alloc);
        return error.TestExpectedCanceled;
    } else |err| try std.testing.expectEqual(error.Canceled, err);

    var entries = tmp.dir.iterate();
    try std.testing.expectEqual(@as(?std.Io.Dir.Entry, null), try entries.next(std.testing.io));
}

fn deleteWhileCancelRequested(io: std.Io, path: []const u8) error{Canceled}!void {
    var never_set: std.Io.Event = .unset;
    never_set.wait(io) catch |err| switch (err) {
        error.Canceled => {
            io.recancel();
            deleteTraceFile(path, "test trace file left");
            return io.checkCancel();
        },
    };
    unreachable; // nothing sets `never_set`
}

test "a trace file's delete runs though a cancel is pending, for the failed write and the discard alike" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fx-trace-x.jsonl.partial", .data = "{" });
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fx-trace-x.jsonl.partial");
    defer alloc.free(path);

    var task = try io.concurrent(deleteWhileCancelRequested, .{ io, path });
    try std.testing.expectError(error.Canceled, task.cancel(io));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "fx-trace-x.jsonl.partial", .{}));
}

test "the trace's settings come from the home its snapshot took, not the one the job's thread reads later" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.fx");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/.fx/settings.json", .data = "{ not json" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    // The snapshot owns both; the process's own HOME is another folder.
    var taken: Snapshot = .{ .bytes = try alloc.dupe(u8, ""), .workspace_root = workspace, .home = home };
    defer taken.deinit(alloc);

    const w = try TestWriter.create();
    defer w.destroy();
    try writePart(&w.records, &taken, .settings, .crash_report);
    var trace = try w.trace();
    defer trace.deinit();
    const settings = try trace.one("settings");
    try expectEndsWith(try testString(settings, "unreadable"), "settings.json");
}
