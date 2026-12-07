# sh.fx: fx extensions to the Agent Client Protocol

Status: draft. fx doesn't implement any part of this specification yet. A section that says what it will define is not written yet.

`sh.fx` adds the session features that fx's own clients need to version 1 of the [Agent Client Protocol](https://agentclientprotocol.com) (ACP). It uses only ACP's [extension mechanisms](https://agentclientprotocol.com/protocol/v1/extensibility) and changes no standard message, so a client that knows only ACP works with fx and sees the standard part of each session. A client receives an extension's messages only after fx and the client both advertise the extension in `initialize`.

When ACP has a proposal for a feature, the extension takes the proposal's shape and moves to the standard name once ACP adopts it. A feature that has no proposal yet is a candidate for a new one.

## Conventions

### Names

Every name that `sh.fx` adds starts with `sh.fx`, or with `_sh.fx` for a method or notification. Both prefixes are the fx.sh domain in reverse-DNS order, as ACP's [extension rules](https://agentclientprotocol.com/protocol/v1/extensibility) require:

| Name | Form |
| --- | --- |
| Method or notification | `_sh.fx/<area>/<action>`, in snake_case |
| Capability | `sh.fx/<name>`, in camelCase |
| `_meta` key | `sh.fx/<name>`, in camelCase |

The area is the part of ACP that a method acts on, such as `session`, and the action is what the method does there. Together they form a name in ACP's own style, so a method that ACP adopts unchanged moves to its standard name when fx drops the `_sh.fx/` prefix. Methods use snake_case like ACP's `session/request_permission`, and keys use camelCase like ACP fields such as `sessionId`.

The `MethodName`, `CapabilityName`, and `MetaKey` types in `sh-fx.schema.json` give each form as a regular expression.

Extra data on a standard ACP message goes in that message's `_meta` object under an `sh.fx/` key. fx never adds a field at the root of a standard type, because ACP reserves those names for its own future versions.

### Changes to an extension

fx and its clients ignore fields they don't know. An extension can therefore gain optional fields in its messages and in its capability object and keep its names.

A change that would break a peer that knows the older shape gets a new capability name, made by adding a version number to the old one, such as `sh.fx/promptDelivery2`. Each method or notification whose shape changes is renamed the same way, such as `_sh.fx/session/steer2`. While clients move, fx can advertise and serve the old and the new names together.

## Capabilities

fx lists each extension it supports in `agentCapabilities._meta` of its `initialize` response. A client lists the extensions it wants in `clientCapabilities._meta` of its `initialize` request. The value of each entry is an object, which stays empty unless the extension defines options for it.

In this exchange, `sh.fx/example` stands for a real capability name:

```json
{
  "jsonrpc": "2.0",
  "id": 0,
  "method": "initialize",
  "params": {
    "protocolVersion": 1,
    "clientCapabilities": {
      "_meta": { "sh.fx/example": {} }
    }
  }
}
```

```json
{
  "jsonrpc": "2.0",
  "id": 0,
  "result": {
    "protocolVersion": 1,
    "agentCapabilities": {
      "loadSession": true,
      "_meta": { "sh.fx/example": {} }
    }
  }
}
```

After `initialize`, these rules apply to the connection:

- fx sends an extension's notifications and `_meta` keys to a client only when both lists name the extension. Once fx has moved to the new names and the period that accepts the old ones has ended, a client that lists no `sh.fx/` capability receives only standard ACP messages. Until then, fx sends the `libfx/*` names from the table under Names in use today, as it does today.
- A client calls an extension's methods only when fx's list names the extension. fx answers a method it doesn't support with the JSON-RPC error `-32601`, "Method not found".
- Each side ignores the names it doesn't know in the other side's list.
- A request that would make fx send a client an extension's messages, such as `_sh.fx/journal/open` or a session's hook settings, fails with `-32602` when that client doesn't list the extension.

Each extension's section defines its capabilities, which `AgentCapabilitiesMeta` and `ClientCapabilitiesMeta` in `sh-fx.schema.json` also list. The steering section defines `sh.fx/promptDelivery` and `sh.fx/hostSteering`, the following section defines `sh.fx/logPosition` and `sh.fx/sessionClients`, the status section defines `sh.fx/sessionState` and `sh.fx/listChanges`, the subagents section defines `sh.fx/subagentPrompts`, the fork section defines `sh.fx/fork` and `sh.fx/rewind`, the turn diff section defines `sh.fx/turnDiff`, the turn events section defines `sh.fx/turnProgress`, `sh.fx/modelCalls`, and `sh.fx/usage`, the section on keeping turns after a disconnect defines `sh.fx/keepTurnOnDisconnect`, the sections for a host define `sh.fx/journal`, `sh.fx/hooks`, and `sh.fx/hostTools`, and the section on details defines `sh.fx/toolCall`, `sh.fx/permissionMode`, `sh.fx/modelResponseRecovery`, `sh.fx/contextNotice`, `sh.fx/fxText`, `sh.fx/rawText`, and `sh.fx/toolPresentation`.

## Extensions

Each extension gets its own section here when it is written.

| Extension | What it adds | ACP proposal it follows |
| --- | --- | --- |
| Steering and queued prompts | Input to a running turn, and prompts that wait for the running turn to end | [Prompt delivery](https://github.com/agentclientprotocol/agent-client-protocol/pull/1261), a draft for ACP v2 |
| Following a session | Several clients on one live session, the list of clients that have it open, and catching up after a reconnect | ACP v2's [session setup](https://agentclientprotocol.com/protocol/v2/session-setup), which lets a session be active on several connections, and [Multi-Client Session Attach](https://github.com/agentclientprotocol/agent-client-protocol/pull/533) for the events between clients |
| Session status and list changes | Whether each session is open and running, and a notification when the list of sessions changes | [`session/status`](https://agentclientprotocol.com/rfds/session-status), in ACP's unstable schema, and [session list extensions](https://github.com/agentclientprotocol/agent-client-protocol/pull/2323) |
| Subagents | The child sessions that a turn starts | [Subagent Sessions](https://agentclientprotocol.com/rfds/subagents) |
| Fork and rewind | A new session copied from another, whole or up to a prompt, and the removal of the turns from a prompt on | [`session/fork`](https://agentclientprotocol.com/rfds/session-fork) for fork, and none for rewind |
| Turn diff | The combined file changes of one turn | None |
| Turn events | A turn's progress, its model calls, and how long it ran | None; the turn's tokens use ACP's unstable `usage` field |
| Keeping turns after a disconnect | Running turns and their queued prompts that finish after the last client's input ends, for a client that lists `sh.fx/keepTurnOnDisconnect` | None |
| Finding a session's leader | The lock record that names the fx acp process holding a session, and that process's leader socket | None |
| A host's journal, hooks, and tools | What fx's SDK needs to keep a session's journal itself, observe a turn, and run its own tools | None |
| Details on standard messages | Which tool calls are fx's own steps, the permission mode of each session mode, and the state of a model request that an earlier fx left running | None |

### Steering and queued prompts

This extension follows ACP's [prompt delivery proposal](https://github.com/agentclientprotocol/agent-client-protocol/pull/1261), a draft for ACP v2. The proposal adds a `delivery` field to `session/prompt`, which tells the Agent what to do with a prompt that arrives while a turn runs. ACP v1 has no such field, so fx reads the value from `sh.fx/delivery` in the prompt's `_meta`. When ACP adopts the proposal, clients move the value to the standard field.

fx lists the `sh.fx/promptDelivery` capability with the deliveries it supports:

```json
{ "sh.fx/promptDelivery": { "steer": {}, "queue": {} } }
```

A client lists `sh.fx/promptDelivery` to receive the `sh.fx/steerInput` and `sh.fx/steeringDelivery` keys that this section describes.

#### Deliveries

| `sh.fx/delivery` | What fx does with the prompt |
| --- | --- |
| `"steer"` | Adds the prompt's text to the running turn |
| `"queue"` | Holds the prompt and runs it as a turn of its own after the running turn |

For example, this prompt steers the running turn:

```json
{
  "jsonrpc": "2.0",
  "id": 7,
  "method": "session/prompt",
  "params": {
    "sessionId": "sess_abc123",
    "prompt": [{ "type": "text", "text": "Use the staging database instead." }],
    "_meta": { "sh.fx/delivery": "steer" }
  }
}
```

These rules apply to both deliveries:

- A prompt that arrives while no turn runs starts a turn right away, whatever its delivery. A prompt that starts a turn may hold any content block that `session/prompt` accepts.
- A prompt without `sh.fx/delivery` that arrives while a turn runs fails with `-32600`, "Prompt already in progress".
- fx keeps one order for each session across all of its clients.

A `session/set_config_option` that arrives while a turn runs is answered at once. The running turn keeps the model, provider, credential, Fast, Ultrafast, and effort it started with, and the change applies from the next turn, as in fx's terminal app. A credential that the running turn renews replaces the session's only while the session still has the turn's provider. `tests/tla/acp/AcpConfigTurn.tla` checks these rules, and `tests/tla/drivers/acp/config_turn/driver.ts` checks model changes during a turn on fx.

#### Steers

- A steer that joins a running turn holds only text content blocks. fx joins their text, which must be 1 byte to 64 KiB long. A steer that joins a running turn with any other block fails with `-32602`, and the client can send the same prompt with `"queue"`.
- A session holds at most 64 steers and 1 MiB of steer text that no turn has taken yet. A steer past either limit fails with `-32600`, "Steering queue is full".
- Once fx has sent the turn's model request and no tool call has started in its reply, a steer stops that request, even before the model's first byte. The turn takes the steer at its next safe point, before its next model request.
- A steer waits only while a tool call runs, from the call's first streamed argument until the call ends, or between two model requests. It waits for the turn's next request: after the running tool, or, when the model's reply has ended, the turn goes on with the steer instead of ending.
- When a turn takes a steer, fx sends a `user_message_chunk` update with the steer's text. Its `_meta` holds `sh.fx/steerInput`, whose `requestId` is the steer's request id.

A steer that arrives while the turn finishes, after its last check for steers, and one that arrives after the turn has stopped taking input, run as the next turn. So does every steer still waiting when the client stops the turn. They run together, before any queued prompt.

The response to a steer arrives when the turn that took it ends. It carries that turn's `stopReason`, and its `_meta` holds `sh.fx/steeringDelivery`:

| `sh.fx/steeringDelivery` | Meaning |
| --- | --- |
| `"absorbed"` | The turn that was running took the steer |
| `"next_turn"` | The turn that was running had stopped taking input, or the client stopped it, so the steer ran in the next turn |

A prompt that starts its own turn, because no turn was running, gets the normal answer of that turn with no delivery result: its `_meta` holds no `sh.fx/steeringDelivery`.

#### Queued prompts

- A queued prompt may hold any content that `session/prompt` accepts.
- A session holds at most 64 queued prompts. A prompt past the limit fails with `-32600`, "Prompt queue is full".
- fx starts each queued prompt as a turn of its own when the turn before it ends, in the order it received them. The response to a queued prompt is the response of its own turn.

#### Stopping and withdrawing

- `session/cancel` stops only the running turn. The steers that the turn didn't take and the queued prompts still run after it.
- A client withdraws its own steer or queued prompt that hasn't run yet with `$/cancel_request` and the prompt's request id. fx answers the prompt with `-32800`, "Request cancelled". A steer that a turn has taken can't be withdrawn.
- A `session/close` answers each of that client's waiting steers and queued prompts with `-32800`. See "Leaving a session".

ACP v2's rule for [prompts during active work](https://agentclientprotocol.com/protocol/v2/prompt-lifecycle) differs on one point: there, `session/cancel` also answers the prompts that haven't run with `-32800`. ACP v1 has no such rule. fx revisits this point when it moves to ACP v2.

`tests/tla/acp/AcpPromptDelivery.tla` models these rules, and TLC checks every order of up to five prompts, with one tool call, one stop, and one close, within the bounds of its configs. Its `Today` configs show where fx's ACP path broke them before it followed them, and `tests/tla/drivers/acp/prompt_delivery/driver.ts` runs `fx acp` along the model. The model does not check the caps of 64 steers, 1 MiB of steer text, and 64 queued prompts; the 64 KiB limit on steer text; the `sh.fx/steerInput` update; capability gating; or the host methods.

#### Host steering

A host that keeps the session's journal itself, such as fx's SDK, steers through methods of its own, because each of its steers carries an input id for the journal. fx lists the `sh.fx/hostSteering` capability for these methods, and a host calls them only when fx lists it:

| Method | Params | What it does | Result |
| --- | --- | --- | --- |
| `_sh.fx/session/steer` | `sessionId`, `text`, and an optional input `id` | Adds the text to the running turn. The text limits of a steer apply. A steer that arrives when no turn takes input, such as after a cancel, is kept for the session's next turn, as a steer that no turn took is | `null` |
| `_sh.fx/session/withdraw_steer` | `sessionId` and the input `id` | Takes back a steer that no turn has taken | `{ "result": "withdrawn" }`, or `{ "result": "already_placed" }` when a turn has taken it |
| `_sh.fx/session/end_turn_for_steer` | `sessionId` | Ends the running turn at its next safe point, so that a steer that can't join it, such as one with images, runs next | `null` |
| `_sh.fx/session/follow_up` | `sessionId`, the input `id`, and 1 byte to 64 KiB of `text` | Records in the journal a prompt that the host queued behind the running turn. The host runs the prompt itself | `null` |

A host lists `sh.fx/hostSteering` in `clientCapabilities._meta` to receive `sh.fx/steerInput` on the updates for its steers. For a host steer, that key carries a `requestId` of `null` and the steer's input id as `inputId`.

### Following a session

A session can be open on several connections at once, which ACP v2's [session setup](https://agentclientprotocol.com/protocol/v2/session-setup) allows an Agent to do. A client joins a session that another connection of the same fx process has open, on a leader socket (see "Finding a session's leader"), with ACP's own methods:

- `session/load` replays the saved turns, then the session's saved title when it has one, then the updates that the running turn has sent so far, then its answer.
- `session/resume` sends only its answer. It serves only a client that has every saved turn. Any other client uses `session/load` with its position, as under "Catching up".

fx does the joining and watching this section describes, and it takes input from every client. A joined client's `session/prompt`, `session/cancel`, steers and queued prompts take part in the session's one order (see "Steering and queued prompts"), and each answer goes to the connection that sent its request. A client that is not the main client (see "The main client") gets error `-32600` for `session/set_mode` and `session/set_config_option`, with the message `This session is open on another connection; only that connection can change it.` A `systemPrompt` in a joining request applies from the next turn, and fx ignores that request's hooks and traces them. A client leaves a session when it sends `session/close` for it or its input ends, as "Leaving a session" describes, and a client that has left gets `-32002` for requests to that session. A client that loads or resumes a session whose close has begun, because its last client closed it or left it, gets `-32002` with `data.sessionId` and the message `Session is closing; load it again`, and joins nothing; once the closing copy is gone, a load opens the session from its log. fx doesn't yet send catch-up positions (`sh.fx/logPosition` and `sh.fx/replayFrom`), the sender's `sh.fx/client` in each chunk's `_meta`, a turn-end notice to the other clients (only the prompt's sender gets the stop reason), or the client list.

A load's replay of the running turn holds the updates that its copy kept, in order. For a client that lists `sh.fx/turnProgress`, the turn's latest progress follows them. When fx kept only the start of the running turn's output, a notice comes before the answer: `fx kept only the start of this turn's output, so part of it isn't shown.` It is an ACP `info` notice for a client whose `clientCapabilities` lists `session.notices`, and an agent message for any other client. The copy keeps the running turn's updates up to 16 MiB; once it drops one, it keeps no later one.

After its answer, the joined client gets each update of the session once, in order, with the same capability filter as its own sessions.

A client on a leader socket that reads too slowly is dropped, and no client slows fx down for the others: each frame must reach it within one second, and fx holds at most 4 MiB of frames it has not sent to it yet, counted from its join. Past either limit fx ends that connection, so the client leaves every session it had open, and fx traces `event=leader_frame_cut` or `event=follower_dropped` with `reason=outbox_full`. Known limit: the client that started `fx acp` on its standard input has no such limits. fx waits for it, so an editor that reads slowly still delays the other clients of its sessions.

A load gives each saved message a `messageId` made from its turn's number in the session log and its place in that turn, such as `turn-3-1`. So every load gives a saved message the same id, which can differ from the id the message had while it was live. A turn that the log gave no number gets random ids on replay, as a live message does. A message of the running turn keeps the id it had when it was live, in the running turn's replay too. `tests/tla/acp/AcpFollow.tla` checks the same id on every load as `StableIds`, and `tests/tla/drivers/acp/follow/driver.ts` checks it on fx.

Joining needs no capability, so a client that knows only ACP can follow a session.

While the session is open on another connection, fx keeps the session's `cwd`, `additionalDirectories`, and `mcpServers`, and doesn't use the ones in the joining client's request. The response's `_meta` gives the session's folder as `sh.fx/cwd`. A `systemPrompt` in a `session/load` or `session/resume` request that differs from the session's prompt replaces it from the next turn, for every client. Today fx reads `systemPrompt` only on `session/new`.

Every client of a session may send prompts. A prompt that arrives while a turn runs follows "Steering and queued prompts", and fx keeps one order for the input of all clients.

A joined client's `session/close` or input end is that client leaving, as "Leaving a session" describes.

#### Leaving a session

A client leaves a session when it sends `session/close` for it, or when its input ends. The session stays open while any client has it, and its running turn goes on while another client remains.

When a client leaves and another client remains, the leaving client's waiting prompts and steers are withdrawn with it. A `session/close` answers every request of that client in the session that has no answer yet, before the close's own answer. A waiting steer or queued prompt gets `-32800`, "Request cancelled". The running prompt, and each steer that its running turn has taken, get `stopReason` `cancelled`. The turn goes on for the other clients, and the closed client gets nothing more for that session. When a client's input ends, fx drops them without an answer and traces each drop.

The last client to leave ends the session. Its `session/close` stops all work in the session: it cancels the running turn, whoever started it and even one that a client kept, and every queued prompt and steer that waits, its own and those that an earlier last client left to run. Each of those that a client still reads gets `-32800`. Its input end follows "Keeping turns after a disconnect".

fx acp exits when no client remains and no turn runs.

#### The main client

The main client is the first client in join order. The client that opened the session is the main client until it leaves; after that, the client that joined first among those that remain is. The main client gets a turn's host-tool calls, which run from the main client's own tools, and it is the only client that may send `session/set_mode` and `session/set_config_option`.

When a client leaves while a permission request waits, the request stays with the other clients: the leaving client's copy goes away, and nobody is asked again. Each other request that the leaving client still owes gets an error result.

A compaction changes only what fx sends the model. The saved turns, their positions, and what a load replays stay as they are, so a compaction can happen while connections have the session open. fx sends ACP's `compaction_update` to each open connection that lists the `session.compaction` capability, and gives each other open connection one short text line when a compaction completes. fx never sends the summary text, so it sends no `compaction_summary_chunk`.

#### Catching up

A client that lists `sh.fx/logPosition` learns its place in the session's log, so that after a reconnect it receives only what it misses. A client keeps the messages it holds together with its position. A client that loses its messages sends no position, so its next `session/load` replays the whole session.

fx's session log saves whole turns. A position names the last turn saved, as an opaque string that the client stores and sends back unchanged. fx gives the current position in these places:

- the `_meta` of the response to `session/load` and `session/resume`, as `sh.fx/position`;
- the `_meta` of a `session_info_update` that fx sends to every client of the session when it saves a turn, with `updatedAt` set to the time of the save.

To catch up, the client sends the position in the `_meta` of `session/load` as `sh.fx/replayFrom`. fx replays only the turns saved after that position, then the updates of the running turn so far, then live updates. When fx doesn't know the position, for example one that it never gave the client, it replays the whole session. The response's `sh.fx/replay` says which one happened:

| `sh.fx/replay` | Meaning |
| --- | --- |
| `"after_position"` | fx replayed the turns saved after the position |
| `"full"` | fx didn't know the position and replayed the whole session |

The client keeps the messages it holds when the answer's `sh.fx/replay` is `"after_position"`, and drops them when it is `"full"`. So the value must match what fx sent: after a `"full"` replay, a kept copy gives the client every turn twice, and after an `"after_position"` replay, a dropped copy misses the turns before the position. A `sh.fx/replayFrom` that is not an object with a `position` string fails with `-32602`.

For example, a client that comes back after a lost connection sends:

```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "method": "session/load",
  "params": {
    "sessionId": "sess_abc123",
    "cwd": "/home/user/project",
    "mcpServers": [],
    "_meta": { "sh.fx/replayFrom": { "position": "g7f3a.41" } }
  }
}
```

After the replay, fx answers:

```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "result": {
    "_meta": {
      "sh.fx/replay": "after_position",
      "sh.fx/position": "g7f3a.44",
      "sh.fx/cwd": "/home/user/project"
    }
  }
}
```

`tests/tla/acp/AcpFollow.tla` models the joins, the folder, the position and replay rules, the close rule, a client's copy and its loss, compactions while connections have the session open, and stable message ids (a replayed message keeps the id it had when it was live). TLC checks that every connection that has the session open holds exactly its saved turns, with no gap and no repeat. Its `Today` configs show where fx breaks them now.

The model leaves out these parts of this section: the `systemPrompt` rule; `additionalDirectories` and `mcpServers`, since the model has only the folder; one input order for all clients; the running turn's partial updates; `updatedAt` in `session_info_update`; and capability gating for `sh.fx/logPosition`, since every client in the model catches up.

#### Prompts from other clients

When a prompt starts a turn, or runs after the queue, fx sends its content as `user_message_chunk` updates to every other client that has the session open. ACP v2 requires the Agent to report each prompt it takes, and the sender of a v1 prompt already shows it, so the sender gets no copy. A steer is different: when the turn takes it, every client gets its chunk, the sender included, as "Steers" says, because the chunk marks where the steer joined the turn. For a client that lists `sh.fx/sessionClients`, each prompt or steer chunk that fx sends it carries the sender's id as `sh.fx/client` in its `_meta`, with the id from "Who is connected". A client that doesn't list it gets the chunk without that key.

#### Permission requests

fx sends a turn's `session/request_permission` to every client that has the session open. Each client gets its own copy of the request, under its own request id, and each copy has the same tool call and arguments. A client that joins while the request waits gets its copy after its replay and before its load or resume response. Only the copy for the client that sent the turn's prompt offers "allow for this session". The other copies offer "allow once" and "reject".

The first valid answer decides. An answer is valid when it uses the request id that fx gave the answering client and names an option that client was offered. fx ignores an answer that is not valid, and the request stays open for the other clients. fx also ignores every answer after the decision, including a `cancelled` outcome. When the answer decides, fx sends `$/cancel_request` with its own request id to each other client that received its copy, and the tool call's updates tell every client what happened, as for any permission request.

A client that leaves takes its copy away, and nobody is asked again. The request stays open for the other clients. When no client is left, the request is denied at once. A `session/cancel` of the turn cancels every copy, and each client that received one is told with its own request id.

Not built yet: a subagent's permission request to every client that has the parent session open.

`tests/tla/acp/AcpApprovals.tla` models these rules, and TLC checks that every client gets the request, that the first valid answer decides, that the other clients are told, that only the sender's copy offers "allow for this session", and that a leaving client's copy goes with no re-ask. `tests/tla/drivers/acp/approvals/driver.ts` checks the same rules on the built fx.

#### Stopping a turn

`session/cancel` names a session, so any client that has the session open can stop the running turn, whichever client sent its prompt. The prompt's sender gets its response with `stopReason` `cancelled`. A client that doesn't have the session open gets `-32002`.

#### Who is connected

A client that lists `sh.fx/sessionClients` learns which clients have the session open. fx gives each connection an id when it connects, and returns the caller's own id as `sh.fx/clientId` in the `_meta` of its `initialize` response. An id is `c` followed by a number. An id gives its holder no authority: no request takes a client id as an argument.

fx sends the `_sh.fx/session/clients_update` notification with the whole list, and only to clients that list `sh.fx/sessionClients`:

- after a client opens or closes the session, or its connection ends, to every listing client that has the session open;
- to a client that opens the session with `session/load` or `session/resume`, after its replay and before its response; and to a client that opens it with `session/new`, after its response.

fx sends no list when no client has the session open. A listing client that opens the session gets a list that includes its own entry.

Each entry gives a client's id, the `clientInfo` that the client sent at `initialize`, and whether it is the main client:

- `clientId` is the client's id.
- `clientInfo` holds the `name`, `title` and `version` that the client sent, each string cut to 256 bytes at a character boundary. fx leaves the field out when the client sent none.
- `main` is `true` for the main client and `false` for every other entry. The first client in join order is the main client (see "The main client"), so when the main client leaves, `main` moves to the next entry in the list.

```json
{
  "jsonrpc": "2.0",
  "method": "_sh.fx/session/clients_update",
  "params": {
    "sessionId": "sess_abc123",
    "clients": [
      { "clientId": "c1", "clientInfo": { "name": "fx-desktop", "version": "0.4.0" }, "main": true },
      { "clientId": "c2", "clientInfo": { "name": "zed", "version": "0.190.0" }, "main": false }
    ]
  }
}
```

A prompt or steer chunk that fx sends to a listing client carries the sender's id as `sh.fx/client` in the chunk's `_meta`, with the id from this list. A load's replay of saved turns carries no `sh.fx/client`, because the saved history has no sender.

`tests/tla/acp/AcpSharedSession.tla` models these rules, and TLC checks that a client that has read everything fx sent holds every prompt the others sent while it had the session open and no other prompt, that fx sends a request only to clients that have the session open, that a client gets nothing from the session after it closes it, and that its list of clients is current. `tests/tla/drivers/acp/shared_session/driver.ts` checks the same rules on the built fx. The permission rules are in "Permission requests" and `tests/tla/acp/AcpApprovals.tla`.

The model leaves out these parts of this section: the content and `_meta` of the prompt chunks; steer chunks, which `AcpPromptDelivery.tla` covers; the order of a request or a list of clients against a replay and the response to a load or resume; the `-32002` answer to a client that doesn't have the session open; client ids, `sh.fx/clientId`, and `clientInfo`, since a list in the model is a set of connections; capability gating for `sh.fx/sessionClients`, since every client in the model reads the list; the turn end that every client sees, and the `cancelled` `stopReason` that the prompt's sender gets, after another client stops the turn; the tool call updates after a permission decision; when a queued prompt runs; a connection that ends without closing the session; and a client that closes the session before it has read everything fx sent it, since in the model a client closes only after that.

### Session status and list changes

This extension tells clients what each session is doing, which ACP v1 can't, and when the list of sessions changes. It follows ACP v2's [session states](https://agentclientprotocol.com/protocol/v2/prompt-lifecycle), ACP's unstable [`session/status`](https://agentclientprotocol.com/rfds/session-status), and the [session list extensions](https://github.com/agentclientprotocol/agent-client-protocol/pull/2323) draft.

#### Session state

ACP v2 reports what a session is doing with a `state_update`. ACP v1 has no such update, so fx sends it as the `_sh.fx/session/state_update` notification to a client that lists the `sh.fx/sessionState` capability. Its `update` holds ACP's `StateUpdate`, so the notification becomes v2's `state_update` when fx moves to v2. fx sends these states:

| `sh.fx/state` | Meaning |
| --- | --- |
| `"running"` | A turn runs |
| `"requires_action"` | The running turn waits for the user, such as for a permission request |
| `"idle"` | No turn runs |

These rules apply on each connection that has the session open:

- fx sends a notification each time the state changes, in order with the session's other updates.
- `running` comes before the first update of a turn. `idle` comes after the turn's last update and before the `session/prompt` response, and its `stopReason` is the turn's.
- A turn that goes on with steers, as "Steering and queued prompts" says, stays `running`. When a queued prompt or a steer runs as the next turn, fx sends `idle` for the turn that ended, then `running`.
- A permission request that the turn waits for makes it `requires_action`, and fx sends `running` when the turn goes on.
- A turn whose `session/prompt` is answered with an error ends `idle` with `stopReason` `"error"` and the JSON-RPC error as `error`, as ACP's unstable schema says. An `idle` that no turn ended, such as after `session/new` or a load, has no `stopReason`, which ACP reads as not reported.
- When the client opens the session with `session/load` or `session/resume`, fx sends the current state after any replay and before its response, as ACP v2's resume does, so the client never holds an old one. The client doesn't reset the state when the response arrives. After `session/new`, fx sends `idle` after its response, which gives the client the session's id.

A client that receives a state it doesn't know shows the session as busy until a known state arrives, as ACP v2 says. libfx's WebAssembly core doesn't list `sh.fx/sessionState` and sends no state.

When a turn ends, fx sends:

```json
{
  "jsonrpc": "2.0",
  "method": "_sh.fx/session/state_update",
  "params": {
    "sessionId": "sess_abc123",
    "update": { "state": "idle", "stopReason": "end_turn" }
  }
}
```

#### Session status

fx supports ACP's unstable `session/status`, and lists `sessionCapabilities.status` in its `initialize` response. `status` is `"open"` when this fx process holds the session in memory, for any connection, and `"saved"` when the session exists only on disk, including a session an older fx saved, which `session/list` shows and a load converts; the status read converts nothing. A session that fx doesn't know gets `-32002` with `data.sessionId`, and a request without a `sessionId` gets `-32602`. As the schema says, `session/status` has no side effects: fx doesn't load, resume, create, close, or change the session, and doesn't attach the connection to it. libfx's WebAssembly core holds one session and keeps no store, so it doesn't list `sessionCapabilities.status` and answers `session/status` with `-32601`.

For a client that lists `sh.fx/sessionState`, the response to an open session gives its state as `sh.fx/state` in `_meta`. A response is a snapshot: the state can change right after it, and the state notification tells a client that has the session open when it does.

```json
{
  "jsonrpc": "2.0",
  "id": 4,
  "result": {
    "status": "open",
    "_meta": { "sh.fx/state": "running" }
  }
}
```

#### The session list

fx answers `session/list` at once, also while a turn runs on the connection. For a client that lists `sh.fx/sessionState`, each row of a session that fx holds in memory gives its state as `sh.fx/state` in `_meta`, as the draft's `state` field does. A row of a session that is only saved has no state, which means "not reported", not "idle".

#### List changes

A client that lists `sh.fx/listChanges` receives `_sh.fx/session/list_changed`, the draft's hint that a list changed. The hint names the folder of the session that changed, as `cwd`, and holds no rows:

- fx sends the hint to a connection that has called `session/list` with that `cwd`, or with no `cwd`, which lists every folder.
- A list changes when a session in the folder is saved for the first time, saves a turn, gets a new title, or is deleted. fx saves a session for the first time when its first prompt starts, as fx does today. A change of state isn't a list change, because the state notification reports it.
- fx sends the hint after it saves the change, so a `session/list` that the client sends after the hint returns the change.
- One hint can stand for several changes. The client reads the first page again and drops the pages after it, as the draft says.
- A hint reports the changes this fx process saves, for its own connections. A change that another fx process saves, such as a turn in the terminal, sends no hint here.
- libfx's WebAssembly core doesn't list `sh.fx/listChanges` and sends no hint.

```json
{
  "jsonrpc": "2.0",
  "method": "_sh.fx/session/list_changed",
  "params": { "cwd": "/home/user/project" }
}
```

`tests/tla/acp/AcpSessionState.tla` models these rules, and TLC checks that a connection's view of a session's state is current whenever no state update is on its way, and that a list a connection holds is out of date only while a hint is on its way or after one arrived. Its `Today` configs show fx before these rules, and `tests/tla/drivers/acp/session_state/driver.ts` runs `fx acp` along the model.

The model leaves out these parts of this section: steers and queued prompts that move a session from idle to running; capability gating; `sessionCapabilities.status`; the order of a `session/new` response against a load's; the `sessionId` in `-32002`'s data; the client's rule for an unknown state; and the row state, which only the trace checks.

### Subagents

fx follows ACP's [Subagent Sessions](https://agentclientprotocol.com/rfds/subagents) as written, with ACP's own names, for a client that lists `subagents` in `clientCapabilities`. A client that doesn't list it sees a subagent only through the parent session: the tool call that sent the subagent its work, and the report on that call.

For a client that lists `subagents`:

- fx sends a `subagent_update` in the parent session before any update of a child's work. It gives the child's own session id, its title and description, its `cwd`, and its state, as "Session status and list changes" defines states.
- Every update of a child's work uses the child's session id, including its tool calls and its permission requests.
- Each child's `capabilities` grants `cancel`. `session/cancel` with a child's id stops only that child's current work. The parent's tool call that waits for the child gets the child's cancelled result, and the parent's turn goes on. `session/cancel` of the parent stops its children's work as well.
- Sending a child's permission request to every client that has the parent session open is not built yet. The request stays with the child: when the child's work stops, fx cancels the request with `$/cancel_request`, and it never moves to the parent.
- A child isn't in `session/list`, and a client doesn't load, resume, or close a child.

When a client loads or resumes the parent, fx replays each child's `subagent_update` and history with the child's own session id, before the response. It doesn't send a recorded permission request again, but a request that still waits goes out as current, and fx sends each child's current state.

#### Messages to a subagent

ACP lets an Agent allow more on a child than `cancel`, child by child. fx allows a client to send a child messages, as fx's subagent view does: for a client that lists `sh.fx/subagentPrompts`, each child's `capabilities._meta` holds `sh.fx/prompt`. The client then sends `session/prompt` with the child's session id, and the message works as on any fx session:

- While the child works, the message is a steer, as "Steering and queued prompts" says: it stops a reply the child is writing, waits for a tool the child runs, and runs as the child's next turn if the child's work ends before it takes the steer.
- While the child is idle, the message starts the child's work.

As in fx today, the child's report goes to the parent, where it joins the parent's turn as a steer, or runs as the parent's next turn.

```json
{
  "jsonrpc": "2.0",
  "method": "session/update",
  "params": {
    "sessionId": "sess_parent",
    "update": {
      "sessionUpdate": "subagent_update",
      "sessionId": "sess_child1",
      "title": "reviewer",
      "state": { "state": "running" },
      "capabilities": { "cancel": {}, "_meta": { "sh.fx/prompt": { "steer": {} } } }
    }
  }
}
```

`tests/tla/acp/AcpSubagents.tla` models these rules. TLC checks that a client reads a child's announcement before any of its work, that every update and request of a child carries the child's id, that each child's work and each request it waits on reach the client, and that a child's request ends with the child. It also checks that a child that isn't running sends no work, that a `session/cancel` of a child stops it and makes its report, and that stopping a child leaves the parent's turn running. Stopping the parent stops its children, unless a message waits for them. A message to a child runs as its next turn when its work stops with the message waiting. No message to a child and no child's report is lost. A reload replays each child's announcement, history, and waiting request. Its `Today` configs show where fx breaks these rules now.

The model leaves out these parts of this section: several clients, which `AcpSharedSession.tla` covers, so a child's permission request goes to the one client; capability gating for `subagents` and `sh.fx/subagentPrompts`, and what a client that lists neither sees; the fields of `subagent_update`; that a child isn't in `session/list` and that a client doesn't load, resume, or close a child; each child's current state on a reload, where the model sends a child's history as one message; the codes of a refused child id, since the model records only the refusal; a reload while the client has unread messages; and how a steer stops a reply or waits for a tool, which `AcpPromptDelivery.tla` covers.

### Fork and rewind

fx supports ACP's unstable [`session/fork`](https://agentclientprotocol.com/rfds/session-fork), and lists `sessionCapabilities.fork` in its `initialize` response. As ACP says, the request takes the options of `session/load`, its response gives the new session's id, and the new session is open on the calling connection. A fork copies the saved turns of the source session, and the source doesn't change. Neither a fork nor a rewind changes any file.

#### Fork before a prompt

fx's `/fork` copies a session up to just before a prompt, and ACP's proposal leaves forking at a message for later. A client that lists `sh.fx/fork` sends `sh.fx/forkBefore` in the `_meta` of `session/fork`, with the `messageId` of a prompt, which the session's updates give and which stays the same on every load, since a replayed message's id comes from its place in the session's log. The fork then holds only the turns before that prompt's turn. A `messageId` that names no prompt of the session gets `-32602`.

```json
{
  "jsonrpc": "2.0",
  "id": 5,
  "method": "session/fork",
  "params": {
    "sessionId": "sess_abc123",
    "cwd": "/home/user/project",
    "mcpServers": [],
    "_meta": { "sh.fx/forkBefore": { "messageId": "msg_7" } }
  }
}
```

#### Rewind

A rewind is the same operation as a fork before a prompt, applied to the session itself. A client that lists `sh.fx/rewind` sends `_sh.fx/session/rewind` with the `sessionId` and the same `before`. fx removes that prompt's turn and every turn after it, and the session keeps its id. The response gives the session's new position as `sh.fx/position`, for a client that lists `sh.fx/logPosition`.

```json
{
  "jsonrpc": "2.0",
  "id": 6,
  "method": "_sh.fx/session/rewind",
  "params": { "sessionId": "sess_abc123", "before": { "messageId": "msg_7" } }
}
```

After a rewind:

- fx sends `_sh.fx/session/history_replaced` with the `sessionId` to every other client that has the session open and lists `sh.fx/rewind`. The client loads the session again to get its history.
- A position from before the rewind no longer names a turn, so a catch-up from it replays the whole session, as after a compaction.
- The session's list changes, so fx sends the hint that "List changes" defines.

While a turn runs in the session, `session/fork` and `_sh.fx/session/rewind` both get `-32600`, and the client stops the turn first.

`tests/tla/acp/AcpForkRewind.tla` models these rules, and TLC checks that a fork holds exactly the source's turns before the prompt and leaves the source as it was, that a rewind leaves exactly those turns in place, and that a client of the session holds a history that was replaced only while the notice is on its way. Its `Today` configs show where fx breaks them now.

### Turn diff

A client that lists `sh.fx/turnDiff` asks for the combined file changes of one turn with `_sh.fx/session/turn_diff`. It names the turn by its prompt, as a fork does. fx answers with the changes that its own tools made in that turn, file by file: each file as it was before the turn's first change to it, and after the turn's last. It answers for a saved turn, and for the running turn with what it has changed so far and `running` set. A prompt that names no turn of the session gets `-32602`.

The answer carries what fx's terminal shows, so a client shows a turn's changes the same way:

- For each file, `path`, `additions` and `deletions` count the added and removed lines, and `preview` holds up to 6 changed lines, as the terminal's inline diff does. A preview line holds up to 4 KiB and a preview up to 24 KiB in all, and `truncated` says when fx cut some.
- With `full` set in the request, each file also gets `review`: its changed lines with 5 lines of context around them, as fx's full transcript shows. fx keeps up to 4 MiB of review rows per file, counting each row's text and one byte more, as its full transcript does. It also leaves out rows at a row boundary when the message would pass 6 MiB, so no frame passes the 8 MiB that fx's own reader takes. When rows are left out, `reviewTruncated` is `true` and `reviewOmittedRows` says how many.
- `untracked` is set when the turn ran a shell command, because fx doesn't track the changes a command makes to files.

Each line of `preview` and `review` gives its `op`, which is `context`, `add`, `remove`, or `elision` (lines left out, with their `count` when fx knows it), the `oldLine` and `newLine` numbers that apply to it, and its `text`. A client skips a row whose `op` it doesn't know. A file whose content did not change has no rows, and `additions` and `deletions` are both 0.

```json
{
  "jsonrpc": "2.0",
  "id": 7,
  "method": "_sh.fx/session/turn_diff",
  "params": { "sessionId": "sess_abc123", "turn": { "messageId": "msg_7" } }
}
```

```json
{
  "jsonrpc": "2.0",
  "id": 7,
  "result": {
    "running": false,
    "untracked": false,
    "files": [
      {
        "path": "/home/user/project/src/main.zig",
        "additions": 1,
        "deletions": 1,
        "truncated": false,
        "preview": [
          { "op": "remove", "oldLine": 12, "text": "    const limit = 8;" },
          { "op": "add", "newLine": 12, "text": "    const limit = 16;" }
        ]
      }
    ]
  }
}
```

This extension sets no rule on order or timing, so it has no TLA+ model. The tests of its code check how fx combines a turn's changes.

### Turn events

fx's agent loop reports more about a running turn than ACP's standard updates carry. The standard updates give the reply, the reasoning, the tool calls, the context window's use at the end of the turn, notices, and compactions, and the `session/prompt` response gives the turn's tokens. This extension sends the rest, so a client can show a turn as fx's terminal does. Each part has its own capability, and fx sends a part only to a client that lists it:

| Capability | What fx sends | When |
| --- | --- | --- |
| `sh.fx/turnProgress` | `_sh.fx/session/turn_progress` | Each time the turn's phase, its token counts, or the provider that serves it changes |
| `sh.fx/modelCalls` | `_sh.fx/session/model_call` | Once for each model call that ends, whether it completed, failed, or was cancelled |
| `sh.fx/usage` | `sh.fx/usage` in the `_meta` of the `session/prompt` response: how long the turn ran, and whether its token counts are exact | When the turn ends |

A `_sh.fx/session/turn_progress` notification holds the turn's whole progress, not a change, so the last one a client read is current. fx sends one only when the progress differs from the last one it sent. `phase` is one of these values:

| `phase` | Meaning |
| --- | --- |
| `thinking` | The model reasons before it writes |
| `generating` | The model writes its reply or a tool call |
| `running` | The model calls a tool, and fx runs the turn's tools |
| `waiting_for_subagent` | The turn waits for a subagent's report |

`inputTokens` and `outputTokens` count the turn's tokens so far. `inputExact` and `outputExact` are false while a count is fx's estimate, before the provider reports its own. `provider` names the provider that served the turn's latest request, when the gateway says which one did.

```json
{
  "jsonrpc": "2.0",
  "method": "_sh.fx/session/turn_progress",
  "params": {
    "sessionId": "sess_abc123",
    "phase": "generating",
    "inputTokens": 1820,
    "outputTokens": 96,
    "inputExact": true,
    "outputExact": false,
    "provider": "xai"
  }
}
```

A `_sh.fx/session/model_call` notification gives one model call as fx's full transcript shows it: its `purpose`, which is `turn` or `compaction`, its `outcome`, which is `completed`, `failed`, or `cancelled`, the `provider` and `model` fx asked, and, when known, the provider that served it, the provider's generation id, the finish reason, the failure, the tokens, and how long the provider asked fx to wait before a retry. `endedAt` is when the call ended, as an ISO 8601 time, and `durationMs` how long it ran. A load doesn't replay these notifications yet.

```json
{
  "jsonrpc": "2.0",
  "method": "_sh.fx/session/model_call",
  "params": {
    "sessionId": "sess_abc123",
    "purpose": "turn",
    "outcome": "completed",
    "provider": "gateway",
    "model": "xai/grok-4",
    "servedBy": "xai",
    "finish": "stop",
    "inputTokens": 1820,
    "outputTokens": 412,
    "endedAt": "2026-11-14T22:41:07Z",
    "durationMs": 3120
  }
}
```

The `session/prompt` response carries the turn's tokens in `usage`, the field that ACP's unstable schema defines on it: `inputTokens`, `outputTokens`, `totalTokens`, their sum, and, when the provider reports them, `thoughtTokens`, `cachedReadTokens`, and `cachedWriteTokens`. Where a provider reports no counts, fx gives its own estimate. fx sends `usage` to every client, as before this extension, when it knows the input and output counts. Before, fx named three of them `cacheReadTokens`, `cacheWriteTokens`, and `reasoningTokens`, and sent no `totalTokens`.

`sh.fx/usage` in the response's `_meta` adds what ACP's `usage` lacks: `durationMs`, from the prompt to the end of the turn, `thinkingMs`, the time the model spent reasoning, and `inputExact` and `outputExact`, which are false when a count in `usage` is fx's estimate.

```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "result": {
    "stopReason": "end_turn",
    "usage": { "inputTokens": 1820, "outputTokens": 412, "totalTokens": 2232, "cachedReadTokens": 1536 },
    "_meta": {
      "sh.fx/usage": { "durationMs": 4210, "thinkingMs": 640, "inputExact": true, "outputExact": true }
    }
  }
}
```

fx also sends ACP v1's compaction updates. Each client that lists ACP's `session.compaction` capability gets them, and a client that joins during a turn gets the turn's updates by replay under the same rule. Once a compaction of a session's context starts its summary, fx sends `compaction_update` with `in_progress`. When it ends, fx sends one more `compaction_update` with the same `compactionId`: `completed`, `failed` with the error, or `cancelled`. A client that does not list `session.compaction` gets one short agent text line when a compaction completes, such as `Context compacted (2m10s)`: the terminal's words, with the time from the compaction's start to its end. It gets no line for a failed or cancelled compaction, and a load does not replay the line. The updates carry no `summary`, and no summary text reaches any client, because the summary fx keeps is written for the model and fx's terminal doesn't show it either. A compaction that ends before its summary starts, such as one that finds nothing to compact, sends nothing unless it failed. A load replays each saved compaction as one `completed` update, in its place in the history.

A turn's notifications from this extension, and its compaction updates, reach the client before the turn's `session/prompt` response, in the order the loop reported them. `tests/tla/acp/AcpTurnEvents.tla` models these rules, and TLC checks that a client receives only the parts it lists, every reported event of those parts, each compaction's `in_progress` before its one end and nothing after it, and all of it before the response.

### Keeping turns after a disconnect

When the last client of a session ends its input, a client that lists `sh.fx/keepTurnOnDisconnect` keeps its session's running turn: the turn finishes and is saved, and the prompts it queued run after it. fx lists the capability for every client. A client that doesn't list it gets the usual behavior: fx stops the running turn and saves it as interrupted, and the prompts it queued still run. A running turn also finishes when the client that sent it listed the capability, even if that client has left: the client whose prompt or steers started that turn, which for a queued prompt is the client that queued it, not the client of the turn before. While another client remains, the turn goes on, as "Leaving a session" describes.

Once the last client's input ends, fx never waits for it: a permission request is denied at once, an SDK host tool and an MCP server's question get an error result, and the turn goes on. A session whose host keeps its journal (`sh.fx/journal`) can't save without that host, so its turn stops at its next journal flush. fx keeps writing updates until a write fails, so a client that closed only its input still reads them.

`tests/tla/acp/AcpDisconnect.tla` checks the rules for running turns, queued prompts and permission requests, and `tests/tla/drivers/acp/disconnect/driver.ts` checks them on fx.

### Finding a session's leader

The leader of a session is the `fx acp` process that holds the session's lock: the file `lock` in the session's folder under `~/.fx/sessions/v2/`. Once a session is live in a native `fx acp` that serves a leader socket, the file holds one JSON line with the path of that socket and the process's pid:

```json
{"socket":"/tmp/fx-leader-0123456789abcdef/s","pid":4242}
```

The process makes its socket when it starts, in a new folder named `fx-leader-` and 16 hex characters, with mode `0700`, under `TMPDIR` when the socket's path stays at most 103 bytes, and under `/tmp` when it doesn't or when `TMPDIR` is unset or not an absolute path. It writes the line when a session becomes live, and empties the file before it releases the lock, so a normal exit leaves every lock it held empty and removes the socket and its folder. A process that is killed leaves its line, its socket and its folder behind. The next `fx acp` that takes the lock replaces or empties the line, and removes the old socket and folder when the checks in "When the leader dies" hold. A process that can't make its socket runs without one and writes no line.

The socket speaks newline-delimited JSON-RPC 2.0, as stdio does, and serves ACP as stdio does. A connection on the socket is a full ACP connection of the same process: it gets the same answers as stdio to the same requests, and it shares the process's store and session table, so a session it opens or joins is the one stdio sees. Its `initialize` answer is the stdio answer plus `_meta["sh.fx/leader"]`: the process's `pid` and the ids of the sessions it leads, `sessions`. Before it uses a line, a reader connects to its socket and checks that `sessions` lists the session: a socket that refuses the connection belongs to a process that is gone, and the session has no leader until another process takes its lock.

`tests/tla/acp/AcpLeader.tla` checks which process a line names, when its socket answers, and when that process leads the session, and `tests/tla/drivers/acp/leader/driver.ts` checks the same on fx.

The interactive `fx` also serves a leader socket for the sessions it leads, and writes the same line. Its socket serves less than `fx acp`'s. Its `initialize` answer lists only what it serves: `loadSession` and `sh.fx/sessionState`, with `sh.fx/leader`. `session/load` of its session gives the saved turns, then the updates that its running turn has sent so far, then the answer, in the order a join in `fx acp` keeps. After its answer, the client gets each later update of the turn, as a client of `fx acp` does, the person's prompt that starts a turn among them. The client only reads the session. Known limit: every other request, `session/new` and `session/prompt` among them, gets `-32601`, and a load of another session it leads, such as a subagent's, gets `Session not found`. It does not list `sh.fx/sessionClients` yet, so a client gets no client id and no list of the session's clients. `tests/tla/drivers/acp/tui_leader/join.ts` checks the join on fx.

### When the leader dies

When the `fx acp` process that leads a session dies, the kernel frees its lock at once. The lock's line and the leader's socket folder stay behind until the next `fx acp` takes the lock.

A client that was connected to the dead leader sees its connection close. It must load the session again to reach the next leader.

The next `fx acp` that loads the session takes the lock, and then:

- It marks a turn that was running as interrupted, and it starts no model call until a client sends a prompt.
- It starts with no queued prompts, no open permission questions, and no "allow for this session" grants. These lived in the dead process's memory, and none of them is restored.
- Before it writes its own line to the lock, it removes the old leader's socket and folder only when all of these hold:
  - the folder has the leader's own shape: a folder named `fx-leader-` and 16 lowercase hex characters, under an absolute base, holding a socket named `s`;
  - the folder is a real folder, not a link, with mode `0700`, owned by the same user;
  - a connection to the socket is refused, or the socket is gone. On Linux, a socket that stays busy for 200 ms keeps the folder. On macOS, a socket whose queue is full refuses at once, so the next check is what keeps a live leader's folder;
  - the old process is gone.

  Otherwise the folder stays. A removal that fails does not stop the session from opening. When fx's terminal app loads such a session, the old folder stays, since its takeover is not built yet.

Each check has its reason. The shape check limits the removal to folders that fx makes, so a line cannot name another path. The folder and owner checks refuse a link or another user's folder. A refused connection shows that no live leader serves the socket, and an entry named `s` that is not a socket stays too. The pid check refuses a leader that is only slow to answer: while its process exists, its socket may be busy, so the folder stays until the process is gone.

A process killed before any session became live leaves a folder that no lock names. fx never removes that folder.

A second process that loads a session while another process holds its lock gets `Session is busy` after its wait of 2 seconds. It never joins the process that holds the lock, even when that process's socket answers.

### A host's journal

A host that keeps a session's journal itself, such as fx's SDK, uses these methods. fx lists the `sh.fx/journal` capability for them, and a host lists it to receive the journal's messages:

| Method | Direction | What it does |
| --- | --- | --- |
| `_sh.fx/session/new` | client to fx, request | Creates a session with an id that the host may choose, optional `hooks` settings, and the host's instructions as ACP's standard `systemPrompt` in `append` mode |
| `_sh.fx/session/checkpoint` | client to fx, request | Saves the state of a session that has no running turn as bytes in a binary attachment |
| `_sh.fx/session/restore` | client to fx, request | Loads the state of a session from a checkpoint attachment |
| `_sh.fx/journal/snapshot` | client to fx, request | Returns a snapshot of the session for its journal to store |
| `_sh.fx/journal/open` | client to fx, request | Opens a new session's journal from the events that its host stored |
| `_sh.fx/journal/stage_images` | client to fx, request | Stages images from the host's store for the journal that the session opens next |
| `_sh.fx/journal/append` | fx to client, notification | Sends a journal event for the host to store |
| `_sh.fx/journal/flush` | fx to client, request | Waits until the host holds every journal event sent so far |

`_sh.fx/journal/open` fails with `-32602` when the host doesn't list `sh.fx/journal`, because an open journal sends `_sh.fx/journal/append` and `_sh.fx/journal/flush`.

Its `hostRunsWithdrawnInputs` boolean, default `false`, says that the host runs the inputs a turn ends with unplaced itself, as a durable host does. With `true`, the turn's end records each such input as withdrawn, so the host can run it next. With `false`, the turn keeps it and runs it in its next turn, as a steer that no journal holds does. A value that isn't a boolean fails with `-32602`.

A journaled turn's `session/prompt` carries its host's bookkeeping in `_meta`: `sh.fx/inputId` and `sh.fx/inputAccepted` for the follow-up it runs, `sh.fx/turnId`, `sh.fx/yieldAt`, and for a resumed turn `sh.fx/continueRecovery`, `sh.fx/freshOutput`, and `sh.fx/rerun`. An image block carries `sh.fx/attachment` in place of `data`, and `sh.fx/storedImage` when the host already stored it. "Keys fx used before sh.fx" describes each key.

### Hooks

A client lists `sh.fx/hooks` to observe a turn: fx sends it `_sh.fx/hooks/event` notifications, such as the end of a turn, for each session whose hook settings turn them on. The settings, such as `{ "captureContent": true }`, are the `hooks` field of `_sh.fx/session/new`, or `sh.fx/hooks` in the `_meta` of `session/new`, `session/load`, or `session/resume`. A request with settings fails with `-32602` when the client doesn't list `sh.fx/hooks`. fx lists `sh.fx/hooks` in every build.

### Host tools

A client that runs tools for fx lists them in the value of its `sh.fx/hostTools` capability, as `{ "tools": [...] }`. fx asks it to run one with a `_sh.fx/tools/call` request, and the client answers with the tool's result. Only libfx's kernel lists `sh.fx/hostTools`; `fx acp` ignores the tools a client lists.

### Details on standard messages

Seven keys add fx's details to standard ACP messages. Each has a capability of the same name, which fx always lists and a client lists to receive the key:

| Key | Where | What it carries |
| --- | --- | --- |
| `sh.fx/toolCall` | `tool_call` updates, and the `tool_call_update` that gives a card its outcome | Whether the call is fx's own bookkeeping step, and the server and tool name of an MCP call. A client that also lists `sh.fx/toolPresentation` gets the card's presentation too, as below |
| `sh.fx/permissionMode` | each value of the `mode` config option | The permission mode that the session mode applies, with fx's original names, such as `yolo` for full access |
| `sh.fx/modelResponseRecovery` | `session_info_update` | A model request that an earlier fx process was running when it stopped. fx sends this update only to a client that lists the key |
| `sh.fx/contextNotice` | `agent_message_chunk` | A context notice that a client without ACP notices receives as text. The key marks that text as a notice, so a client that lists it can hide the text and keep the model's own text. fx sends the key only to a client that lists it |
| `sh.fx/commandResult` | the `tool_call_update` that ends a shell call | The command, its folder, how it ended, how long it ran, the size of its output, and where fx saved the whole output |
| `sh.fx/fxText` | `agent_message_chunk`, `notice` | Text that fx wrote, not the model, with its `kind`: `turnFailure` (why the turn failed), `savedReply` (the reply fx saved, such as "Done."), `diffPreview` (a file change's diff preview), `httpFailure` (the HTTP failure that ended a model request), `restart` (the reply starts again), `contextNotice` (a context notice, beside the older `sh.fx/contextNotice` key on the text that a client that shows no notices gets in its place), or `sessionNotice` (a session notice, with its `topic`, such as `served model`). A chunk without the key is the model's reply. On an ACP `notice`, `kind` is the notice's topic. A `restart` comes on the notice, or on the agent text that a client that shows no notices gets in its place, and its `replacesMessageId` is the `messageId` of the message whose text the restart drops, when there is one. A client treats a `kind` it doesn't know as fx's text of no special kind. fx sends the key only to a client that lists it |
| `sh.fx/rawText` | `agent_message_chunk` of the model's reply | The chunk's `text` as the model sent it, on a chunk whose `content.text` lost escape sequences when fx took them out, each chunk on its own. The raw text can hold terminal control sequences, so a client must escape or strip them before it shows them. A client reads `content.text` when the key is absent. fx sends the key only to a client that lists it |

`sh.fx/toolPresentation` has no key of its own. A client that lists it and `sh.fx/toolCall` gets, in `sh.fx/toolCall`, the facts it needs to draw a tool card as fx's terminal does, and it words the card's row itself: no field holds fx's own row text, a glyph, or a terminal escape sequence. fx lists it, and a client that lists only `sh.fx/toolCall` gets the key as before. Each field is left out when fx doesn't know it, and a client ignores the fields it doesn't know. On the `tool_call`:

| Field | What it means |
| --- | --- |
| `provisional` | `true` on a card for a call whose arguments still stream, before the call starts. A `tool_call_update` with new `activity`, `target`, `providerLabel` or `invokedTool` follows when its arguments name them, and the card ends with an `outcome` when the call never runs. The call's own card names it in `replaces` |
| `activity` | What the call does, as fx's terminal names it: `read`, `list`, `write`, `edit`, `open`, `command`, `subagent`, `ask`, or `mcp`. Later activities may follow |
| `group` | The cards that one step started after its text share a group, which fx's terminal shows under one header |
| `replaces` | The `toolCallId` of the provisional card that this card takes the place of |
| `target` | What the call works on, such as a file, a command, or a search, as fx names it. fx writes its control bytes as visible text |
| `path` | The file that the call reads or changes, or its target, as fx resolved it |
| `placement` | Where an admitted shell command runs: `local`, `remote`, or `isolated` |
| `displayTarget` | The display target fx resolved for the call, which fx's terminal words the row with: a prepared file change's path, a terminal session's command, or the subagents that a call concerning all of them names. fx masks its secrets, as in `target`, and sends it whenever it has one, even when it equals `target`. Left out when the call has none, as for a file change denied before it was prepared, whose row names the path from its arguments. It can hold control bytes, so a client makes it safe before it shows it |
| `argumentIntegrity` | On a call's card, `malformedJson` when its arguments were not JSON, or `nonObjectJson` when they were JSON but not an object. fx's terminal draws no start row for such a call, and a blocked call's `rawInput` is `{}`, so only this says it. Absent means the arguments were valid. Later values may follow; a client treats a value it doesn't know as not valid |
| `mcpToolAvailable` | `true` when the call's tool is a dynamic tool that fx offered in the step and that its MCP host had when fx started the call, so fx's terminal words the row as an MCP call. Left out when it is not such a tool, or the tool was gone |
| `invokedTool` | On a provisional card, the tool the model invoked when the card shows the call as another one: `toolbox` for a toolbox run that the card shows as the tool it runs. fx's terminal words the streaming row from it |
| `providerLabel` | On a provisional card or a provider's search, the label the model's provider gave the call when its arguments ended (for fx's Gateway, the first string in them), which fx's terminal shows in the streaming row. fx masks its secrets, as in `target`. It can hold control bytes, so a client makes it safe before it shows it |

A search that the model's provider runs, such as a web search through fx's Gateway, has no start of its own: its card, which every client gets, has the facts a provisional card has, without `provisional`, and a `tool_call_update` with its new `activity`, `target` and `providerLabel` follows when the provider names its query.

When an edit commits its file, which is where fx's terminal shows the change and before the call's completed `tool_call_update`, a `tool_call_update` of its own carries `diff`, the file change as a `FileChange`: its `path`, `additions`, `deletions`, `preview` and `review` rows, as the turn diff section describes them, and `displayPath`, the path fx's terminal shows for the file: the path as the call named it, or the resolved path for a file outside the project. `displayPath` can hold control bytes, so a client makes it safe before it shows it. `created`, always `true` when present, says the file did not exist before the change; absent means it existed. fx's terminal shows a change with no added or removed line as "empty file" for a new file and as "no content changes" otherwise. A resolved path can hold bytes that are not valid UTF-8, such as a folder's real name; then `path` and `displayPath` write each such byte as the text `\xNN`, in lowercase hex, as fx's terminal shows it, and `pathBase64` and `displayPathBase64` carry the bytes themselves, so a client can open the file. ACP's own `diff` content writes its `path` the same way, without a copy.

When one message of 6 MiB cannot hold the review rows, fx sends them in parts, each a `tool_call_update` of its own: the update with `diff` holds the first rows, each later part holds the next rows in `reviewRows`, and each part but the last has `reviewContinues` set beside `diff` or `reviewRows`. A client appends each part's rows, in order, to the rows it has. The 4 MiB row limit is the only cut, with one exception: a single row whose text, as JSON writes it, passes 6 MiB, which takes more than 1 MiB of control bytes in one line, cannot go in any part, so the review ends before it. `reviewTruncated` and `reviewOmittedRows` on `diff` count the rows that were left out, so a client knows the review's end from the first part. A client that joins the session between two parts gets the earlier parts when the turn's updates are replayed to it, and the later ones as they come.

Each `tool_call_update` with a command's output carries `output`: the `stream` the chunk came on (`stdout` or `stderr`), and `rawBase64`, the command's exact bytes for that chunk in base64, when the chunk's `content.text` differs from them. Today `content.text` leaves out escape sequences, writes each byte that is not valid UTF-8 as the visible text `\xNN`, and holds the end of a character that a chunk cuts off until the stream's next chunk, or writes it as `\xNN` when the stream ends. A front end takes each update's bytes, from `rawBase64` when it is present and from `content.text` when it is not, and joins a stream's bytes in order before it decodes them. The bytes can hold terminal control sequences and bytes that are not UTF-8, so a client must escape or strip them before it shows them, as for `sh.fx/rawText`. The bytes ride only on the updates that every client gets, so they hold no more of the output than `content.text` does. When the call returns, a `tool_call_update` of its own carries `output` with `complete` set and no content, after the last output that fx held back: it marks where fx's terminal ends the call's output block. A command that still runs then, such as one that its call left running past its wait, can send more output after it.

While a web fetch or a web search runs, a `tool_call_update` of its own carries `progress`: its `phase` (`fetching`, `converting`, `searching`, or `resultsReceived`), and the fetch's `url`, or the search's `query` and its `results` count.

When the call ends, a `tool_call_update` of its own carries `outcome`, how the call ended, and the `path` that fx resolved then, with `pathBase64` as a file change has it when the path's bytes are not valid UTF-8. A client that gets a `kind`, a `reason` or a `cause` it doesn't know shows the card without that detail, as for `sh.fx/fxText`:

| Field of `outcome` | What it means |
| --- | --- |
| `kind` | `completed`, `denied`, `cancelled`, `failed`, or `deferred` |
| `reason` | A fact beyond the kind: `timedOut`, `outputCaptureFailed`, `stillRunning`, `started`, `conditionMet`, `waitLimitReached`, `stoppedWaiting`, `endedWithFx`, `invalidJson`, `nonObjectArguments`, `cutOff`, `connectionInterrupted`, `unchanged`, `notExecuted` (a check just before the call ran stopped it, for its `cause`); a permission denial's reason, `userDenied`, `policyDenied`, `autoDenied`, `reviewCaution`, `reviewEvidenceIncomplete`, `reviewUnavailable`, `permissionRequired`; or why a shell action failed, `invalidRequest`, `pathOutsideWorkspace`, `unsupportedHost`, `shellUnavailable`, `ptyUnavailable`, `startupFailed`, `processIdentityUnavailable`, `sessionLost`, `sessionNotFound`, `invalidLifecycle`, `authorityDenied`, `authorityRetired`, `leaseConflict`, `cursorGap`, `screenUnavailable`, `protocolIncompatible`, `capacityExceeded`. Later reasons may follow |
| `cause` | Why fx did not run the call, beside the reason `notExecuted`: `scopedInstructionsPending` (instructions that apply to its target are not read yet), `targetChanged` (its target changed after its step was prepared), `targetUnavailable` (its target was deleted or can no longer be resolved), `fileMutationTargetChanged` (the file a file change targets changed), `notFileMutation` (it was prepared as a file change and no longer is one), `fileMutationDecodeFailed` (fx could not read the file change's arguments again), `liveAuthorityDenied` (a subagent's current permissions deny it), or `liveAuthorityUnavailable` (a subagent's current permissions could not be read). Later causes may follow |
| `exitCode`, `signal` | How the command or shell action exited |
| `message` | The tool's own text about the end, such as why it failed: secrets masked and control bytes written as visible text. fx can cut it at 256 bytes |
| `notice` | A shell call's notice lines, joined by newlines, such as the line that says a rule moved the command to this machine, or the host's line for a command it stopped at its time limit. They are the tool's own text, as fx keeps it for a person: fx leaves out the line about startup files, which it shows once in its own notice. fx's terminal shows them under the card's row |
| `invalidFields` | How many fields of a shell request were invalid |
| `commandEnded` | A shell check found its command ended |
| `fetch` | What a web fetch got: `url`, `bytes`, `httpStatus`, `durationMs`, `cacheHit`, and `artifact` (`stored` or `unavailable`) |
| `search` | How many searches a web search ran (`searches`) and for how long (`durationMs`) |
| `mcpToolAvailable` | `true` when the call's tool is a dynamic tool that fx offered in the step and that its MCP host still had when the call ended, so fx's terminal words the row as an MCP call. Left out when it is not such a tool, or the tool was gone by then; the card's own `mcpToolAvailable` can differ |
| `subagent` | For a `subagent` call, what its result says, as the facts fx's terminal words the call's row from: `ok`; `roster`, the subagents a successful result lists, in order; `delivery`, where a message went (`queued`, `applied`, or `notApplied`); `pending`, set when the subagent still runs; `started`, set when the call started its subagent; and `status`, the subagent's `title`, `model`, `effort`, `inputTokens` and `contextWindow` when its turn ended. Each is left out when the result does not say it |
| `outputFile`, `outputFramedBytes` | For a `shell` call, the name under which fx saved its whole output in the session's store on the host that runs fx, the same name as `sh.fx/commandResult`'s `outputFile`, and the saved file's size in bytes. It is a name, not a path: a client opens the output through that host, for example with `read_tool_result`, and a reader checks that the file has that size |
| `outputUnavailable` | For a `shell` call, `true` when fx could not save its whole output. Absent when no saved output applies to the call, or when `outputFile` names it |
| `resultFile` | The name under which fx saved a large result whole in the session's store on the host that runs fx, when the result the model got is cut. A name, never a path: it holds no path separator, and a client opens the result through that host, for example with `read_tool_result`, whose store checks the name |
| `artifactFile` | For a denied or cancelled command, the name under which fx saved the output it printed in the session's store on the host that runs fx. A name, never a path, opened through that host as `resultFile` is |
| `openedRecord` | For a `read_tool_result` call that reopened a saved call, what that call did, `kind` (`read`, `search`, `run`, `fetch`, `edit`, `write`, or `mcp`), and `target`, the one argument that names it, such as the path it read or the command it ran, with its secrets masked. `target` can hold control bytes, so a client makes it safe before it shows it |
| `resultText` | The call's result as fx's terminal keeps it for the card's row and its full view, which `content.text` cuts at 200 bytes. It can hold control bytes, so a client makes it safe before it shows it. Left out when that result is empty, as for an edit, whose card shows its `diff` |

A result text that one message of 6 MiB cannot hold goes in parts, as a file change's review does: the outcome holds the first part in `resultText`, each later `tool_call_update` of its own holds the next part in `resultTextPart`, and each part but the last has `resultTextContinues` set. fx cuts the text between characters. A client joins the parts in order.

When subagent calls run together, fx's terminal shows each one's finished result on its row before fx settles the call's end. A `tool_call_update` of its own carries the same facts in `preview`, and the call's `outcome` replaces it later: `kind`, `completed` or `failed`; `errorCode`, the result's `error_code` as the result writes it; and `subagent`, with the fields of the outcome's `subagent`. fx's terminal words a failed row by the error code when `ok` is false: `child_busy` (the subagent is busy), `feedback_capacity`, `operation_conflict` or `override_after_create` (the message was not sent), and `child_cancelled`, `child_interrupted` or `child_lost` (the subagent was interrupted). Other codes may come, and a client words a row whose code it doesn't know as a plain failure.

fx sends no presentation when it replays a saved session with `session/load`.

```json
{
  "sessionUpdate": "tool_call_update",
  "toolCallId": "call_2",
  "_meta": {
    "sh.fx/toolCall": {
      "outcome": { "kind": "failed", "exitCode": 2, "message": "Expected 1 arguments, but got 3." }
    }
  }
}
```

`sh.fx/commandResult` lets a client show a shell call's result without reading the call's text. Values fx doesn't know, such as the exit code of a command that a signal stopped, are left out, and so are `terminationIndeterminate` and `outputIncomplete` when they are false:

```json
{
  "sessionUpdate": "tool_call_update",
  "toolCallId": "call_7",
  "status": "completed",
  "content": [{ "type": "content", "content": { "type": "text", "text": "exit_code=0\n<stdout>\nok\n</stdout>\n" } }],
  "_meta": {
    "sh.fx/commandResult": {
      "command": "printf ok",
      "cwd": "/home/dev/app",
      "exitCode": 0,
      "timedOut": false,
      "durationMs": 12,
      "stdoutBytes": 2,
      "stderrBytes": 0,
      "truncated": false
    }
  }
}
```

`sh.fx/fxText` lets a client tell fx's own text from the model's reply, for example the reply fx saves for a turn whose model wrote none:

```json
{
  "sessionUpdate": "agent_message_chunk",
  "messageId": "6f1c2a9e0b7d4c3f8a5e1d2c3b4a5f6e",
  "content": { "type": "text", "text": "Done." },
  "_meta": { "sh.fx/fxText": { "kind": "savedReply" } }
}
```

| Field | What it means |
| --- | --- |
| `command` | The command as fx ran it |
| `cwd` | The folder it ran in |
| `exitCode` | Its exit code |
| `signal` | The signal that stopped it |
| `timedOut` | It ran past its time limit |
| `terminationIndeterminate` | fx couldn't confirm how the command ended, so its effects may exist |
| `outputIncomplete` | fx couldn't read all of its output |
| `durationMs` | How long it ran |
| `stdoutBytes`, `stderrBytes` | The bytes it wrote to standard output and standard error |
| `truncated` | The output was larger than fx keeps in the call's text; the saved output holds all of it |
| `outputFile`, `stdoutFile`, `stderrFile` | The names under which fx saved the whole output, and each stream, in the session's own store. They are names, not paths |

#### A resumed request that crashed fx twice

A `session/prompt` with `sh.fx/continueRecovery` resumes the turn that an earlier fx process left interrupted. When that turn's model request was on the wire as fx died twice, fx asks before it sends the request again, as fx's terminal app does. It sends the session's main client an `elicitation/create` request whose `message` is `fx asks: This request crashed fx twice`, as for fx's other questions, and whose form has one field, `choice`, with the values `Retry` and `Cancel`. While it asks, `sh.fx/modelResponseRecovery` reports `need_user` with `need` `crash_loop` and the `message` `This request crashed fx twice`, without the keys that fx's terminal app names. Retry sends the request. A `session/cancel` also withdraws the open `elicitation/create` with `$/cancel_request`, as for an MCP server's question. What every other reply does:

| The client's reply | What fx does |
| --- | --- |
| Cancel, any other answer, such as a decline or a choice that the form does not offer, or a `session/cancel` | The prompt ends with `cancelled`, and the request ends for good, as Esc does in fx's terminal app, so a later `continueRecovery` fails with `-32602`, "No interrupted turn to resume". |
| A JSON-RPC error to the `elicitation/create` | It is no answer, so nobody chose: the prompt fails with `-32602`, "This request crashed fx twice: the question could not be shown or answered. Resume it again to be asked again.". fx ends the turn as a closed window ends it, as when the asked client leaves, so the turn stays interrupted with its request and its question. The next `continueRecovery`, in the same fx acp process or a new one, asks the same question again, since a failed question is no crash, as fx's question before a remote copy asks again after it fails. |
| None, because no client of the session lists `elicitation.form` | fx doesn't ask. The prompt fails at once with `-32602`, "This request crashed fx twice. Resume it from a client that takes questions (elicitation.form), or send a new prompt.", and the turn stays interrupted with its request. |
| None, because the asked client leaves before it answers, with or without `sh.fx/keepTurnOnDisconnect` | fx keeps the request with its question, and the next `continueRecovery` asks again. |

### Keys a client sends

fx reads three keys from any client, with no capability: `sh.fx/alwaysLoaded` on an MCP server the client supplies, `sh.fx/profileMcpServers` in the params of `session/new`, and `sh.fx/terminalUi` in the params of `initialize`. A client that doesn't know them doesn't send them.

## Names fx used before sh.fx

Before sh.fx, fx's ACP server named its additions with a `libfx/` prefix, which doesn't follow ACP's extension rules, and its wasm build accepted `session/remove`, which ACP calls `session/delete`. Each one has the new name in this table:

| Before | Direction | New name | What it does |
| --- | --- | --- | --- |
| `libfx/steer` | client to fx, request | `_sh.fx/session/steer` | Adds text to the running turn, or keeps it for the next turn when the turn stopped taking input |
| `libfx/withdraw` | client to fx, request | `_sh.fx/session/withdraw_steer` | Takes back a steer that the running turn hasn't given to the model yet |
| `libfx/handoff` | client to fx, request | `_sh.fx/session/end_turn_for_steer` | Ends the running turn at its next safe point, so that a steer that can't join the turn, such as one with images, runs next |
| `libfx/yield` | client to fx, request | `_sh.fx/session/yield` | Stops the running turn at its next safe point, the save before a model request after the turn's first, so that a later process can continue it from the session's journal. A session without a journal can't yield |
| `libfx/follow_up` | client to fx, request | `_sh.fx/session/follow_up` | Records a prompt queued behind the running turn, so that the journal keeps it across a crash |
| `libfx/checkpoint` | client to fx, request | `_sh.fx/session/checkpoint` | Saves the state of a session that has no running turn as bytes in a binary attachment |
| `libfx/restore` | client to fx, request | `_sh.fx/session/restore` | Loads the state of a session from a checkpoint attachment |
| `libfx/new` | client to fx, request | `_sh.fx/session/new` | Creates a session with an optional id that the client chooses and optional hooks. ACP's `session/new` requires a folder and MCP servers and lets the agent choose the id |
| `libfx/snapshot` | client to fx, request | `_sh.fx/journal/snapshot` | Returns a snapshot of the session for its journal to store, when no turn is open and no follow-up waits, or at a turn that yielded with nothing waiting for it |
| `libfx/journal_open` | client to fx, request | `_sh.fx/journal/open` | Opens a new session's journal from the events that its host stored |
| `libfx/journal_images` | client to fx, request | `_sh.fx/journal/stage_images` | Stages images from the host's store for the journal that the session opens next |
| `libfx/journal_append` | fx to client, notification | `_sh.fx/journal/append` | Sends a journal event for the host to store, and says whether fx waits until the host has stored it |
| `libfx/journal_flush` | fx to client, request | `_sh.fx/journal/flush` | Waits until the host holds every journal event sent so far |
| `libfx/hook` | fx to client, notification | `_sh.fx/hooks/event` | Reports an observer event, such as the end of a turn, to the client's hooks |
| `libfx/tool_call` | fx to client, request | `_sh.fx/tools/call` | Asks the client to run a tool that the client listed at `initialize` |
| `session/remove` | client to fx, request | `session/delete` | Deletes a session. The new name is ACP's standard method |

fx and its SDK moved to the new names together, so fx accepts only the new names: a client that sends an old one gets `-32601`, "Method not found". `session/delete` returns `{}`, also for a session that doesn't exist.

## Keys fx used before sh.fx

Before sh.fx, fx's ACP server put its extra data under `_meta.fx.<key>`, it read two fields of a custom `libfx` object at the root of `clientCapabilities`, and it sent a shell call's result in a custom field at the root of `tool_call_update`, which ACP forbids. Each one became an `sh.fx/` key or capability in this table, or went away in favor of a standard ACP field:

| Before | Where | New | Kind | What it carries |
| --- | --- | --- | --- | --- |
| `_meta.fx.steering` | `agentCapabilities` in the `initialize` response | `sh.fx/promptDelivery` | capability | fx accepts steering. Its value lists the deliveries fx supports, in place of `true` |
| `_meta.fx.steering` | the `session/prompt` response to a steer | `sh.fx/steeringDelivery` | `_meta` key | How the steer ran: `absorbed` or `next_turn`. Today's `dropped` goes away, because a steer that a turn doesn't take runs in the next turn |
| `_meta.fx.steering` | a `user_message_chunk` update that shows a steer | `sh.fx/steerInput` | `_meta` key | The steer's request id and input id |
| `_meta.fx.steer` | `session/prompt` params | `sh.fx/delivery` | `_meta` key | What fx does with a prompt sent during a running turn: `steer` or `queue`. Today's `true` means `steer` |
| `_meta.fx.hooksVersion` | the `session/new`, `session/load`, `session/resume`, and `libfx/new` responses | `sh.fx/hooks` | capability | That fx supports hooks, now listed in `agentCapabilities` |
| `_meta.fx.hooks` | `session/new`, `session/load`, `session/resume`, and `libfx/new` params | `sh.fx/hooks` | `_meta` key | The client's hook settings, such as `captureContent` |
| `_meta.fx.permissionMode` | each value of the `mode` config option | `sh.fx/permissionMode` | `_meta` key | The permission mode that the session mode applies, with fx's original names, such as `yolo` for full access |
| `_meta.fx.modelResponseRecovery` | `session_info_update` during a running turn | `sh.fx/modelResponseRecovery` | `_meta` key | The live retry status of a model request in a running turn: its state and attempt, plus its cause, need, and message when the status has them. Null clears it |
| `_meta.fx.toolCall` | `tool_call` updates | `sh.fx/toolCall` | `_meta` key | Whether the call is fx's own bookkeeping step, and the server and tool name of an MCP call |
| `_meta.fx.alwaysLoaded` | each MCP server that a client supplies | `sh.fx/alwaysLoaded` | `_meta` key | Whether the server's tools stay advertised on every turn. The default is `true` |
| `_meta.fx.shared` | each MCP server that a client supplies in `session/new`, `session/load`, and `session/resume` params | `sh.fx/shared` | `_meta` key | Whether fx may share the server with other sessions whose launch config matches. The default is `true` |
| `_meta.fx.profileMcpServers` | `session/new`, `session/load`, and `session/resume` params | `sh.fx/profileMcpServers` | `_meta` key | Whether fx also loads the MCP servers of the user's profile |
| `_meta.fx.terminal` | `initialize` params | `sh.fx/terminalUi` | `_meta` key | Whether the client is a terminal UI, which picks fx's system prompt. The default is `true` |
| `_meta.fx.attachment` | an image content block in `session/prompt` | `sh.fx/attachment` | `_meta` key | The id of the binary attachment that holds the image's bytes, in place of `data` |
| `_meta.fx.stored` | an image content block in `session/prompt` | `sh.fx/storedImage` | `_meta` key | The name under which the host already stored the image |
| `_meta.fx.continueRecovery` | `session/prompt` params | `sh.fx/continueRecovery` | `_meta` key | The prompt resumes an interrupted turn, so it may have no text |
| `_meta.fx.freshOutput` | `session/prompt` params | `sh.fx/freshOutput` | `_meta` key | The host holds none of the resumed turn's earlier output, so the turn sends its saved reply again |
| `_meta.fx.inputId` | `session/prompt` params | `sh.fx/inputId` | `_meta` key | The id of the follow-up that the prompt runs |
| `_meta.fx.inputAccepted` | `session/prompt` params | `sh.fx/inputAccepted` | `_meta` key | Whether the host already recorded that follow-up as accepted |
| `_meta.fx.turnId` | `session/prompt` params | `sh.fx/turnId` | `_meta` key | The host's id for the turn that the prompt starts |
| `_meta.fx.rerun` | `session/prompt` params | `sh.fx/rerun` | `_meta` key | Tool calls that a crash left running, which the host asks fx to run again |
| `_meta.fx.yieldAt` | `session/prompt` params | `sh.fx/yieldAt` | `_meta` key | The time, in milliseconds since the epoch, at which a journaled turn yields in place of its next model request |
| `_meta.fx.systemPrompt` | `session/new` params | - | removed | A copy of `systemPrompt`. Clients send ACP's standard `systemPrompt`, which ACP v1 defines as `{ "mode", "content" }`. fx reads only a bare array of text blocks as its value until it reads that object form |
| `systemPromptMode` | `session/new` params, a custom field at the root | - | removed | How fx combines the system prompt with its own. ACP v1 puts it in `systemPrompt.mode` |
| `clientCapabilities.libfx.tools` | the `initialize` request | `sh.fx/hostTools` | capability | The tools that the client runs for fx, as `{ "tools": [...] }` in the capability's value |
| `command_result` | the `tool_call_update` that ends a shell call, a custom field at the root | `sh.fx/commandResult` | `_meta` key | The shell call's result, with camelCase names, for a client that lists the key |
| `clientCapabilities.libfx.instructions` | the `initialize` request | - | removed | Text that the client adds to fx's system prompt. The client sends it as ACP's standard `systemPrompt` in `append` mode on `_sh.fx/session/new` |

The keys and capabilities moved with the method names: fx reads and sends only the new forms, and a client that lists no `sh.fx/` capability receives none of them.

## Schema

`sh-fx.schema.json` holds the JSON Schema for the types this specification defines. It uses the same JSON Schema draft as ACP's schema in `acp/v1/schema.json`, which holds the standard types. It defines these types so far:

| Type | What it describes |
| --- | --- |
| `MethodName` | The name of an `sh.fx` method or notification |
| `CapabilityName` | The name of an `sh.fx` capability |
| `MetaKey` | An `sh.fx` key in a `_meta` object |
| `Capability` | The value of an `sh.fx` capability entry |
| `AgentCapabilitiesMeta` | The `sh.fx` entries in `agentCapabilities._meta` |
| `ClientCapabilitiesMeta` | The `sh.fx` entries in `clientCapabilities._meta` |
| `HostToolsCapability` | The value of the `sh.fx/hostTools` capability that a client lists |
| `PromptDeliveryCapability` | The value of the `sh.fx/promptDelivery` capability that fx lists |
| `PromptDelivery` | The value of `sh.fx/delivery`: `steer` or `queue` |
| `SteeringDelivery` | The value of `sh.fx/steeringDelivery`: `absorbed` or `next_turn` |
| `SteerInput` | The value of `sh.fx/steerInput` |
| `LogPosition` | A position in a session's log: `sh.fx/position`, and the `position` in `sh.fx/replayFrom` |
| `ReplayFrom` | The value of `sh.fx/replayFrom` |
| `Replay` | The value of `sh.fx/replay`: `after_position` or `full` |
| `ClientId` | The id that fx gives a connection: `sh.fx/clientId`, `sh.fx/client`, and the `clientId` of a session client |
| `Leader` | The value of `sh.fx/leader` in the `_meta` of the `initialize` response that a leader socket answers: the pid of the `fx acp` process, and the ids of the sessions it leads |
| `SessionClient` | One entry of the list of clients that have a session open |
| `ClientsUpdateParams` | The params of `_sh.fx/session/clients_update` |
| `SubagentPrompt` | The value of `sh.fx/prompt` in a child's `capabilities._meta`: the deliveries the child accepts |
| `PromptRef` | A prompt of a session, by its `messageId`: the value of `sh.fx/forkBefore`, and the `before` of a rewind |
| `RewindParams` | The params of `_sh.fx/session/rewind` |
| `HistoryReplacedParams` | The params of `_sh.fx/session/history_replaced` |
| `TurnDiffParams` | The params of `_sh.fx/session/turn_diff` |
| `TurnDiffResult` | The result of `_sh.fx/session/turn_diff` |
| `FileChange` | The combined changes of one file in a turn |
| `DiffLine` | One line of a file change's `preview` or `review` |
| `SessionState` | The value of `sh.fx/state`: `running`, `requires_action`, or `idle` |
| `SessionStateUpdate` | The `update` of `_sh.fx/session/state_update`, a part of ACP's `StateUpdate` |
| `SessionStateUpdateParams` | The params of `_sh.fx/session/state_update` |
| `ListChangedParams` | The params of `_sh.fx/session/list_changed` |
| `TurnPhase` | The `phase` of a turn's progress: `thinking`, `generating`, `running`, or `waiting_for_subagent` |
| `TurnProgressParams` | The params of `_sh.fx/session/turn_progress` |
| `ModelCallParams` | The params of `_sh.fx/session/model_call` |
| `TurnUsage` | The value of `sh.fx/usage`: how long the turn ran, and whether its token counts are exact |
| `CommandResult` | The value of `sh.fx/commandResult`: how a shell call ended, the size of its output, and where fx saved it |
| `FxText` | The value of `sh.fx/fxText`: the kind of text fx wrote, not the model, on an `agent_message_chunk` or a `notice`, and the message a restart drops |
| `RawText` | The value of `sh.fx/rawText`: a reply chunk's raw text, on an `agent_message_chunk` whose text lost escape sequences |
| `ToolCall` | The value of `sh.fx/toolCall`: whether a call is fx's own step, its MCP tool, and the card's presentation for a client that lists `sh.fx/toolPresentation` |
