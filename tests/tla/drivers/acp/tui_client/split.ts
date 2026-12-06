// The split of the messages fx acp sends after its session/new answer (driver.ts): the turn
// messages, which the driver compares with the TUI's, and the ones fx acp's session code sends.

/// Messages that fx acp's session code sends around a turn (the session's
/// state, its clients, its commands, its title, its context use), not one of
/// the turn's hook points. The TUI's shadow builds none of them; the driver
/// lists them apart and compares the rest.
export function fromSessionCode(message: any): boolean {
  if (message.method === "_sh.fx/session/state_update" || message.method === "_sh.fx/session/clients_update") return true;
  const kind = message.params?.update?.sessionUpdate;
  return kind === "available_commands_update" || kind === "session_info_update" || kind === "usage_update";
}

/// `sent` split in two, each in order: the turn messages and the ones from session code.
export function splitSent(sent: any[]): { turn: any[]; session: any[] } {
  return { turn: sent.filter((message) => !fromSessionCode(message)), session: sent.filter(fromSessionCode) };
}
