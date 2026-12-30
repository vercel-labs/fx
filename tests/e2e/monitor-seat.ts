// The seat a monitor scenario runs from: main's screen, or the screen of a
// subagent that main started. A subagent runs monitors as main does, so the
// scenarios of `tui-monitor.test.ts` hold from both. `SubagentProfile` starts
// the subagent, goes to its screen, and then gives the scenario only that
// subagent's requests and session, so the same steps and checks apply.
import { existsSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { Profile, type Shell } from "./shell-sessions";
import { fakeGatewayFinalText, fakeGatewayToolCall, type TmuxSession } from "./tmux-helpers";

export const SEAT_NAME = "watcher";
/// Whether the scenarios run from the subagent's screen in this process.
export const onSubagent = () => process.env.FX_MONITOR_SEAT === "subagent";

/// The text of a request's user messages, one string each.
export function userMessages(body: string): string[] {
  try {
    return (JSON.parse(body).prompt ?? []).filter((message: { role?: string }) => message.role === "user").map((message: unknown) => JSON.stringify(message));
  } catch {
    return [];
  }
}

/// Goes from main's screen to the subagent's, by its row in the agent list.
export async function showSubagent(session: TmuxSession, name = SEAT_NAME) {
  await session.sendKeys("C-x");
  await session.waitForText("enter switch", 30_000);
  await session.sendLiteral(name);
  await session.waitForPane((pane) => new RegExp(`[├└] ${name} `).test(pane) && pane.includes("Agents 1"), 30_000);
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => !pane.includes("enter switch") && pane.trimEnd().split("\n").at(-1)!.includes(name), 15_000);
}

export class SubagentProfile extends Profile {
  /// Main's requests, which a scenario's own `gateway.requests` leaves out.
  readonly mainRequests: string[] = [];
  private mainId = "";
  private childId = "";

  constructor(label: string, bin: string = FX_BIN) {
    super(label, bin);
    let body = "";
    this.route((text) => {
      if (!userMessages(text).some((message) => message.includes("SEAT_MAIN"))) return false;
      body = text;
      this.mainRequests.push(text);
      return true;
    }, () => {
      if (body.includes("Subagent report")) return fakeGatewayFinalText("SEAT_HEARD");
      if (body.includes("seat_start")) return fakeGatewayFinalText("SEAT_ASKED");
      return fakeGatewayToolCall("seat_start", "subagent", { request: { action: "message", agent: SEAT_NAME, message: "SEAT_TASK" } });
    });
    this.answer("SEAT_TASK", "SEAT_TAKEN");
    const all = this.gateway.requests;
    const own = () => all.filter((request) => !userMessages(request.body).some((message) => message.includes("SEAT_MAIN") || message.includes("SEAT_TASK\"") && request.body.includes("title")));
    Object.defineProperty(this.gateway, "requests", { get: own });
  }

  override async launch(options: Parameters<Profile["launch"]>[0] = {}): Promise<Shell> {
    const args = (options.args ?? []).map((arg) => (arg === this.childId && arg ? this.mainId : arg));
    const shell = await super.launch({ ...options, args });
    if (this.childId === "") {
      await shell.session.sendText("SEAT_MAIN");
      await shell.session.waitForReplyAndTurnEnd("SEAT_HEARD", 30_000);
      this.mainId = shell.current()!;
      const store = join(this.home, ".fx", "sessions", "v2");
      this.childId = readdirSync(store).find((id) => id !== this.mainId && existsSync(join(store, id, "log.jsonl")))!;
    }
    await showSubagent(shell.session);
    shell.current = () => this.childId;
    return shell;
  }
}

export function monitorProfile(label: string, bin: string = FX_BIN): Profile {
  return onSubagent() ? new SubagentProfile(label, bin) : new Profile(label, bin);
}
