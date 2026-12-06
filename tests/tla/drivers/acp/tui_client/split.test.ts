import { expect, test } from "bun:test";
import { splitSent } from "./split";

// fx acp writes its session/new answer, then the opener's clients list, then the session's state,
// then its commands (src/acp/sessions.zig). The driver takes the messages after the answer's
// promise resumes, and one read of fx acp's output can hold all four lines, so the clients list
// can come after that cut.
const clients = { method: "_sh.fx/session/clients_update", params: { sessionId: "s1", clients: [{ clientId: "c1", main: true }] } };
const state = { method: "_sh.fx/session/state_update", params: { sessionId: "s1", state: "idle" } };
const commands = { method: "session/update", params: { sessionId: "s1", update: { sessionUpdate: "available_commands_update", availableCommands: [] } } };
const text = { method: "session/update", params: { sessionId: "s1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Hi." } } } };

test("a clients list after the cut is session code, not a turn message", () => {
  const { turn, session } = splitSent([clients, state, commands, text]);
  expect(turn).toEqual([text]);
  expect(session).toEqual([clients, state, commands]);
});

test("a clients list sent during the turn is session code too", () => {
  const { turn, session } = splitSent([state, commands, text, clients, text]);
  expect(turn).toEqual([text, text]);
  expect(session).toEqual([state, commands, clients]);
});
