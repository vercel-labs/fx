// Repository agent profiles stay after the first cache breakpoint and stay
// frozen across turns until the user starts a new session.
import type { Fx } from "../fx";
import type { Story } from "../run";

const PROFILE_PREFIX = "Agent profiles for the subagent tool's profile";
const PROFILE_PATH = "/data/ws/.fx/agents/helper/profile.json";
const KEPT_RE = /\[context\] profile guidance kept bytes=(\d+)/g;

type PromptMessage = {
  role?: unknown;
  content?: unknown;
  providerOptions?: { anthropic?: { cacheControl?: unknown } };
};

const messageText = (msg: PromptMessage): string =>
  typeof msg.content === "string"
    ? msg.content
    : Array.isArray(msg.content)
      ? msg.content.map((part: any) => (typeof part?.text === "string" ? part.text : "")).join("")
      : "";

const hasBp = (msg: PromptMessage): boolean =>
  Boolean(msg.providerOptions?.anthropic?.cacheControl) ||
  (Array.isArray(msg.content) && msg.content.some((part: any) => Boolean(part?.providerOptions?.anthropic?.cacheControl)));

const inspectRequest = (raw: string) => {
  const prompt: PromptMessage[] = JSON.parse(raw).prompt ?? [];
  const bps = prompt.flatMap((msg, i) => (hasBp(msg) ? [i] : []));
  const profileIndices = prompt.flatMap((msg, i) => (messageText(msg).includes(PROFILE_PREFIX) ? [i] : []));
  const profileText = profileIndices.map((i) => messageText(prompt[i]!)).join("\n");
  return { prompt, bps, bp1: bps[0], bp2: bps[1], profileIndices, profileText };
};

const keptCount = (trace: string): number => [...trace.matchAll(KEPT_RE)].length;

const waitCleared = async (fx: Fx, needle: string, timeoutMs = 30_000): Promise<boolean> => {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (!(await fx.screen()).includes(needle)) return true;
    await Bun.sleep(50);
  }
  return false;
};

export default [{
  name: "PROF-1: repository agent profiles stay after BP1 and stay frozen mid-session",
  setup: { saveRequests: true },
  async run(fx, check) {
    await fx.box.run("mkdir -p /data/ws/.fx/agents/helper");
    await fx.box.write(PROFILE_PATH, JSON.stringify({ description: "v1" }));
    fx.model.says("REPLY_1");
    fx.model.says("REPLY_2");
    fx.model.says("REPLY_3");
    await fx.open();

    await fx.type("first turn");
    await fx.until("trace.prompt_finish", 1, 30);
    await fx.shows("REPLY_1", 10);

    await fx.box.write(PROFILE_PATH, JSON.stringify({ description: "v2" }));
    await fx.type("second turn");
    await fx.until("trace.prompt_finish", 2, 30);
    await fx.shows("REPLY_2", 10);
    const traceBeforeNew = await fx.box.read("/box/run/trace");

    await fx.type("/new");
    const cleared = await waitCleared(fx, "REPLY_2");
    await fx.shows("❯|>|┃", 30);

    await fx.type("third turn");
    await fx.until("trace.prompt_finish", 3, 30);
    await fx.shows("REPLY_3", 10);
    const traceAfterNew = await fx.box.read("/box/run/trace");

    await fx.until("model.request", 3, 10);
    await fx.look();

    const r1 = inspectRequest(await fx.box.read("/box/run/req-1.json"));
    const r2 = inspectRequest(await fx.box.read("/box/run/req-2.json"));
    const r3 = inspectRequest(await fx.box.read("/box/run/req-3.json"));

    const between = (r: ReturnType<typeof inspectRequest>) =>
      r.bp1 !== undefined &&
      r.bp2 !== undefined &&
      r.bp2 > r.bp1 &&
      r.profileIndices.length === 1 &&
      r.profileIndices[0]! > r.bp1 &&
      r.profileIndices[0]! <= r.bp2;

    check.result(
      `turn 1 places v1 between BP1 and BP2 (bps=${r1.bps.join(",")}, profile=${r1.profileIndices.join(",")})`,
      between(r1) && r1.profileText.includes(": v1") && !r1.profileText.includes(": v2"),
    );
    const samePrefix =
      r1.bp2 !== undefined &&
      r2.bp2 === r1.bp2 &&
      JSON.stringify(r2.prompt.slice(0, r2.bp2 + 1)) === JSON.stringify(r1.prompt.slice(0, r1.bp2 + 1));
    check.result(
      `turn 2 keeps v1 frozen and identical through BP2 (bps=${r2.bps.join(",")}, profile=${r2.profileIndices.join(",")}, samePrefix=${samePrefix})`,
      between(r2) && samePrefix && r2.profileText.includes(": v1") && !r2.profileText.includes(": v2"),
    );
    check.result(
      `turn 3 after /new reloads v2 between BP1 and BP2 (cleared=${cleared}, bps=${r3.bps.join(",")}, profile=${r3.profileIndices.join(",")})`,
      cleared && between(r3) && r3.profileText.includes(": v2") && !r3.profileText.includes(": v1"),
    );

    const beforeCount = keptCount(traceBeforeNew);
    const afterCount = keptCount(traceAfterNew);
    check.way(`trace kept count before /new is ${beforeCount}, expected 1`, beforeCount === 1);
    check.way(`trace kept count after /new is ${afterCount}, expected 2`, afterCount === 2);
  },
}] satisfies Story[];
