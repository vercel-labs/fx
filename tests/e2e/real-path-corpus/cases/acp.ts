// ACP output cases: a reply's escapes and links cut across deltas, a
// command's output cut across its 4096-byte lines, the 200-byte shell preview,
// and a reply cut by a provider-run tool. Each checks the text the client got
// live and after `session/load`, and the reply the session saved.
import { expect } from "bun:test";
import { startFakeGateway } from "../../tmux-helpers";
import type { Case, Ctx } from "../lib/case";
import { Acp, agentText, toolTexts } from "../lib/acp";
import { Reply, cutText } from "../lib/gateway";
import { Held, shellCall } from "../lib/hold";
import { until } from "../lib/tui";
import { assistantTexts, logRecords, rootSession, saved } from "../lib/state";

const ACP_FILES = ["src/acp/**", "src/core/shared/display_width.zig", "src/core/session/**"];

/// One prompt through `fx acp`, then the same session loaded in a new `fx acp`.
/// Returns the updates of each.
/// `during` runs while the prompt's turn runs, with the client and the index
/// of the first message of the turn.
async function promptAndLoad(ctx: Ctx, replies: Array<() => Response>, during?: (client: Acp, from: number) => Promise<void>): Promise<{ live: any[]; loaded: any[] }> {
  const gateway = startFakeGateway(replies);
  const first = Acp.start(ctx.run, ctx.bin, gateway);
  let second: Acp | undefined;
  try {
    await first.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const created = await first.request("session/new", { cwd: ctx.run.workspace, mcpServers: [] });
    const from = first.messages.length;
    const turn = first.request("session/prompt", { sessionId: created.sessionId, prompt: [{ type: "text", text: "q1" }] }, 60_000);
    if (during) await during(first, from);
    await turn;
    const live = first.updates(from);
    await first.stop();
    expect(first.stderr).toBe("");
    logRecords(ctx.run.home, rootSession(ctx.run.home));

    second = Acp.start(ctx.run, ctx.bin, gateway);
    await second.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const loadFrom = second.messages.length;
    await second.request("session/load", { sessionId: created.sessionId, cwd: ctx.run.workspace, mcpServers: [] });
    const loaded = second.updates(loadFrom);
    return { live, loaded };
  } finally {
    await first.stop().catch(() => {});
    await second?.stop().catch(() => {});
    gateway.stop();
  }
}

const RED = "Before \x1b[31mred\x1b[0m after";

const c11: Case = {
  id: "C11",
  title: "an escape a delta cuts shows no fragment in ACP, live and after load",
  bugs: ["#6238"],
  covers: ACP_FILES,
  splits: ["whole", "after-esc", "after-bracket", "after-3", "after-31"],
  sameAcrossSplits: true,
  async run(ctx) {
    const at = RED.indexOf("\x1b");
    const cut = { whole: [], "after-esc": [at + 1], "after-bracket": [at + 2], "after-3": [at + 3], "after-31": [at + 4] }[ctx.split] as number[];
    const { live, loaded } = await promptAndLoad(ctx, [() => new Reply(cutText(RED, cut)).response()]);
    // #6238: the second chunk showed "[31mred" or "1mred" on main.
    expect(agentText(live)).toBe("Before red after");
    expect(agentText(loaded)).toBe("Before red after");
    expect(assistantTexts(await saved(ctx.run.home, rootSession(ctx.run.home)))).toEqual([RED]);
    return { rows: [agentText(live)] };
  },
};

const LINK = "see \x1b]8;;https://a.example\x1b\\link\x1b]8;;\x1b\\ end";

/// The text with each Markdown link to https://a.example read as its text.
function unlinked(text: string): string {
  return text.replace(/\[([^\]]*)\]\(https:\/\/a\.example\)/g, "$1");
}

const c12: Case = {
  id: "C12",
  title: "a link a delta cuts keeps its address in ACP, live and after load",
  bugs: ["#6238"],
  covers: ACP_FILES,
  splits: ["whole", "in-opener", "in-text", "in-closer"],
  async run(ctx) {
    const opener = LINK.indexOf("\x1b]8;;https");
    const cut = {
      whole: [],
      "in-opener": [opener + 5],
      "in-text": [LINK.indexOf("link") + 2],
      "in-closer": [LINK.lastIndexOf("\x1b]8;;") + 1],
    }[ctx.split] as number[];
    const { live, loaded } = await promptAndLoad(ctx, [() => new Reply(cutText(LINK, cut)).response()]);
    for (const text of [agentText(live), agentText(loaded)]) {
      // #6238: "https://a.examplelink" lost the address, and "]8;;" showed as text.
      expect(text).not.toContain("]8;;");
      expect(text).not.toContain("\x1b");
      expect(text).toContain("](https://a.example)");
      expect(unlinked(text)).toBe("see link end");
    }
    return {};
  },
};

const c13: Case = {
  id: "C13",
  title: "an escape that the 4096-byte line cut splits shows no fragment in ACP tool output",
  bugs: ["#6238"],
  covers: [...ACP_FILES, "src/tools/shell/**", "src/core/execution/**"],
  splits: ["line-cut"],
  async run(ctx) {
    // The first write fills the runner's 4096-byte chunk and ends inside the
    // escape; the command waits until the client showed it, so the rest of
    // the line comes as the next chunk, as in #6238's report.
    const hold = new Held(ctx.run.workspace, "hold");
    const command = `printf '%4095s' '' | tr ' ' x; printf '\\033'; ${hold.command} > /dev/null; printf '[31mred\\033[0m\\n'`;
    const { live, loaded } = await promptAndLoad(ctx, [
      () => new Reply([shellCall("call_out", command)]).response(),
      () => new Reply([{ text: "TOOL_DONE" }]).response(),
    ], async (client, from) => {
      await until(() => toolTexts(client.updates(from)).some((text) => text.includes("xxxx")), "the first chunk of the command's output");
      hold.release();
    });
    // Live, the streamed output shows "red" after the cut; a load replays
    // only the 200-byte preview. Neither shows a piece of the escape.
    expect(toolTexts(live).join("")).toContain("xred\n");
    for (const updates of [live, loaded]) {
      const output = toolTexts(updates).join("\n");
      expect(output).not.toContain("[31m");
      expect(output).not.toContain("\x1b");
    }
    return {};
  },
};

const c14: Case = {
  id: "C14",
  title: "the 200-byte shell preview keeps its cut marker whole in ACP",
  bugs: ["#6212", "#6279"],
  covers: [...ACP_FILES, "src/tools/shell/**"],
  splits: ["escape-at-cut", "link-at-190"],
  async run(ctx) {
    const command = ctx.split === "escape-at-cut"
      ? "printf '%0199d' 0; printf '\\033[31mred\\033[0m'; printf '%0100d\\n' 0"
      : "printf '%0190d' 0; printf '\\033]8;;https://a.example/%0300d\\033\\\\link\\033]8;;\\033\\\\' 0; printf '%0100d\\n' 0";
    const { live, loaded } = await promptAndLoad(ctx, [
      () => new Reply([shellCall("call_preview", command)]).response(),
      () => new Reply([{ text: "PREVIEW_DONE" }]).response(),
    ]);
    for (const updates of [live, loaded]) {
      const finals = toolTexts(updates.filter((update) => update.status === "completed" || update.sessionUpdate === "tool_call_update"));
      const preview = finals.filter((text) => text.includes("output truncated")).at(-1);
      expect(preview).toBeDefined();
      // #6212: "...000utput truncated ...", a lost marker, or a marker inside a link.
      expect(preview!.endsWith("\n... output truncated ...")).toBe(true);
      const body = preview!.slice(0, -"\n... output truncated ...".length);
      expect(Buffer.byteLength(body)).toBeLessThanOrEqual(200);
      expect(body).not.toContain("\x1b");
      expect(body).not.toMatch(/\[[^\]]*$/);
    }
    return {};
  },
};

const c15: Case = {
  id: "C15",
  title: "a reply cut by a provider-run tool shows its text after the tool in ACP",
  bugs: ["#6360"],
  covers: ACP_FILES,
  splits: ["unfinished-escape"],
  openBug: "#6360",
  async run(ctx) {
    const stream = () => {
      const encoder = new TextEncoder();
      const events = [
        { type: "text-delta", id: "answer_1", delta: "Escape \x1b[3" },
        { type: "tool-call", toolCallId: "search_1", toolName: "exa_search", input: {}, providerExecuted: true },
        { type: "tool-result", toolCallId: "search_1", result: { results: [] } },
        { type: "text-delta", id: "answer_2", delta: "1mafter" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } },
      ];
      return new Response(encoder.encode(events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("") + "data: [DONE]\n\n"), { headers: { "content-type": "text/event-stream" } });
    };
    const { live, loaded } = await promptAndLoad(ctx, [stream]);
    // #6360: a tool in the middle of a reply ends the reply's escapes; the
    // text after it is the model's own new text and stands alone, so
    // "1mafter" shows as text instead of ending the escape before the tool.
    expect(agentText(live)).toBe("Escape 1mafter");
    expect(agentText(loaded)).toBe("Escape 1mafter");
    return {};
  },
};

export const acpCases: Case[] = [c11, c12, c13, c14, c15];
