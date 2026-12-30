// How fx keeps Claude's cache warm. All times are fx's real ones.
import type { Fx } from "../fx";
import type { Story } from "../run";

const second = (a: { at: number }, b: { at: number }) => Math.round((b.at - a.at) / 1000);
// A Mac runs fx at full speed, so it can take a chat of real size: 28 MB.
const side = process.platform === "darwin" ? 840 : 320;
const near = (n: number, want: number) => n >= want - 2 && n <= want + 5;
/// The newest request that started before `ping`.
const latest = (fx: Fx, ping: { at: number }) => fx.all("model.request").filter((r) => r.at < ping.at).at(-1)!.data.n;

export default [{
  name: "WARM-1: a quiet chat gets 6 exact pings, 270 seconds apart",
  async run(fx, check) {
    for (let i = 1; i <= 5; i++) fx.model.runs(`echo step ${i}`);
    fx.model.says("ALL DONE");
    await fx.open();
    await fx.type("run the steps");
    await fx.shows("ALL DONE");
    await fx.wait(2700);
    await fx.look();
    const pings = fx.all("model.ping"), last = fx.all("model.request").at(-1)!;
    const gaps = pings.map((p, i) => second(pings[i - 1] ?? last, p));
    check.result(`${pings.length} pings in 45 minutes, ${gaps.join(", ")} s apart`, pings.length === 6 && gaps.every((g) => near(g, 270)));
    check.result("each ping has the bytes of the last request", pings.length > 0 && pings.every((p) => p.data.of === last.data.n));
    check.result(`no ping lost a header ${pings.map((p) => p.data.lost).join(" ").trim()}`, pings.every((p) => p.data.lost === ""));
    check.way("fx sent only the 6 requests of the chat", fx.count("model.request") === 6);
    check.way("fx stopped at its 30-minute limit", fx.count("trace.stopped", { reason: "cap" }) === 1);
  },
}, {
  name: "WARM-2: a new message stops the old ping",
  async run(fx, check) {
    fx.model.says("FIRST ANSWER");
    fx.model.says("SECOND ANSWER", 120);
    await fx.open();
    await fx.type("one");
    await fx.shows("FIRST ANSWER");
    await fx.wait(200);
    await fx.type("two"); // its answer takes 120 seconds, so the old ping would go out now
    await fx.shows("SECOND ANSWER", 200);
    await fx.wait(200);
    await fx.look();
    const pings = fx.all("model.ping"), second2 = fx.all("model.request")[1]!;
    check.result(`${pings.length} ping, for request ${pings.map((p) => p.data.of).join(", ")}`, pings.length === 1 && pings[0]!.data.of === 2);
    check.way(`the ping came ${pings.map((p) => second(second2, p)).join(", ")} s after the second request`, pings.length === 1 && near(second(second2, pings[0]!), 270));
  },
}, {
  name: "WARM-3: a model change stops the ping",
  async run(fx, check) {
    fx.model.says("FIRST ANSWER");
    fx.model.says("SECOND ANSWER");
    await fx.open();
    await fx.type("one");
    await fx.shows("FIRST ANSWER");
    await fx.wait(60);
    await fx.type("/model anthropic/claude-sonnet-5.5");
    await fx.shows("medium"); // fx asks for the effort too
    await fx.press("Enter");
    await fx.shows("sonnet");
    await fx.wait(600);
    await fx.look();
    check.result(`${fx.count("model.ping")} pings after the change`, fx.count("model.ping") === 0);
    await fx.type("two");
    await fx.shows("SECOND ANSWER");
    await fx.look();
    check.way(`the second request went to ${fx.all("model.request").at(-1)!.data.model || "?"}`, fx.count("model.request") === 2 && fx.all("model.request")[1]!.data.model.includes("sonnet"));
  },
}, {
  name: "WARM-4: a message while a ping is on its way",
  // The C library fills freed memory with garbage at once, with no cache of
  // freed blocks in between, so a late use of it fails.
  setup: { pingSeconds: 30, env: { GLIBC_TUNABLES: "glibc.malloc.perturb=165:glibc.malloc.tcache_count=0", MallocScribble: "1" } },
  async run(fx, check) {
    // Four times, because a memory fault here does not always show at once.
    const rounds = 4;
    for (let i = 0; i <= rounds; i++) fx.model.says(`ANSWER ${i}`);
    fx.model.says("LAST ANSWER");
    await fx.open();
    await fx.type("message 0");
    let quick = await fx.shows("ANSWER 0");
    for (let i = 1; i <= rounds; i++) {
      await fx.until("model.ping", i, 300);
      await fx.type(`message ${i}`);
      quick &&= await fx.shows(`ANSWER ${i}`, 15);
    }
    await fx.wait(60);
    await fx.type("the last message");
    check.result("fx answers at once, and does not wait for the ping", quick);
    check.result("fx still works after it", await fx.shows("LAST ANSWER", 60));
    await fx.look();
    const pings = fx.all("model.ping");
    check.way(`the pings were for requests ${pings.map((p) => p.data.of).join(", ")}`, pings.map((p) => p.data.of).join() === "1,2,3,4");
    check.way("each ping was for the newest request", pings.every((p) => p.data.of === latest(fx, p)));
  },
}, {
  name: "WARM-5: 10 images and 10 steps stay small",
  setup: { memoryMb: 1024 },
  times: 3,
  async run(fx, check) {
    await fx.box.run(`bun /box/images.ts 10 ${side}`);
    fx.model.says("SEEN");
    // Each request is 20 KB larger than the one before. macOS then keeps each
    // copy that fx makes and frees.
    for (let i = 1; i <= 10; i++) fx.model.runs(`head -c 20000 /dev/zero | tr '\\0' ${i % 10} | fold -w 200`);
    fx.model.says("ALL DONE");
    await fx.open();
    for (let i = 0; i < 10; i++) { await fx.type(`/image /data/ws/p${i}.png`); await fx.shows(`attached image: p${i}.png`, 30); }
    await fx.type("look");
    await fx.shows("SEEN");
    const before = await fx.cost();
    await fx.type("run the steps");
    const done = await fx.shows("ALL DONE", 300);
    await fx.until("trace.armed", 12, 10);
    const after = await fx.cost();
    await fx.look();
    const size = fx.all("model.request").at(-1)!.data.bytes / 1e6;
    check.result(`all 10 steps ran, and the last request has ${size.toFixed(1)} MB`, done && fx.count("model.request") === 12 && size > 1);
    check.way("fx kept the request warm after each step", fx.count("trace.armed") === 12);
    check.cost("peak memory in MB", after.peakMb, 8);
    if (before.workMs) check.cost("work for each step in ms", (after.workMs - before.workMs) / 11, 1); // a virtual Mac counts none
    if (after.pages && before.pages) check.cost("new memory pages for each step", (after.pages - before.pages) / 11, 8);
  },
}, {
  name: "WARM-6: a chat and its subagent each stay warm",
  async run(fx, check) {
    fx.model.calls("subagent", { request: { action: "message", agent: "worker", message: "Say CHILD ANSWER." } });
    fx.model.says("MAIN ANSWER");
    fx.model.says("MAIN READ THE REPORT");
    fx.model.subagentSays("CHILD ANSWER");
    await fx.open();
    await fx.type("ask a worker");
    await fx.shows("MAIN READ THE REPORT|MAIN ANSWER");
    await fx.wait(2700);
    await fx.look();
    for (const chat of ["main", "subagent"]) {
      const pings = fx.all("model.ping", { chat }), last = fx.all("model.request", { chat }).at(-1);
      const gaps = pings.map((p, i) => second(pings[i - 1] ?? last!, p));
      check.result(`${chat}: ${pings.length} pings, ${gaps.join(", ")} s apart`, pings.length === 6 && gaps.every((g) => near(g, 270)));
      check.way(`${chat}: each ping has the bytes of its own last request`, pings.every((p) => p.data.of === last!.data.n && p.data.lost === ""));
    }
  },
}, {
  name: "WARM-7: a logout stops the ping",
  setup: { login: true },
  async run(fx, check) {
    fx.model.says("FIRST ANSWER");
    await fx.open();
    await fx.type("one");
    await fx.shows("FIRST ANSWER");
    check.way("the chat was warm before", await fx.until("model.ping", 1, 300));
    await fx.type("/logout");
    await fx.shows("Signed out of fx");
    await fx.wait(900);
    await fx.look();
    check.result(`${fx.count("model.ping")} ping in total, none after the logout`, fx.count("model.ping") === 1);
    check.way("fx gave its token back", fx.count("model.revoke") > 0);
    check.way("the login file is gone", (await fx.box.run("test ! -e /data/fx/auth.json")).code === 0);
  },
}, {
  name: "WARM-8: an effort change stops the ping",
  setup: { settings: { effort: "high" } },
  async run(fx, check) {
    fx.model.says("FIRST ANSWER");
    fx.model.says("SECOND ANSWER");
    await fx.open();
    await fx.type("one");
    await fx.shows("FIRST ANSWER");
    await fx.wait(60);
    await fx.type("/effort low");
    const changed = await fx.shows("effort set to low");
    await fx.wait(900);
    await fx.look();
    check.way("fx changed the effort", changed);
    check.result(`${fx.count("model.ping")} pings after the change`, fx.count("model.ping") === 0);
  },
}, {
  name: "WARM-9: a team change stops the ping",
  setup: { login: true },
  async run(fx, check) {
    fx.model.says("FIRST ANSWER");
    await fx.open();
    await fx.type("one");
    await fx.shows("FIRST ANSWER");
    check.way("the chat was warm before", await fx.until("model.ping", 1, 300));
    await fx.type("/login");
    await fx.shows("[Vv]ercel");
    await fx.press("Enter");
    await fx.shows("[Oo][Aa]uth");
    await fx.press("Enter");
    await fx.shows("beta-team|Beta Team");
    await fx.press("Down");
    await fx.press("Enter");
    const changed = await fx.shows("Changed Vercel team to Beta Team");
    await fx.wait(900);
    await fx.look();
    check.way("fx changed the team", changed);
    check.result(`${fx.count("model.ping")} ping in total, for ${fx.all("model.ping").map((p) => p.data.team).join(", ")}`, fx.count("model.ping") === 1 && fx.all("model.ping")[0]!.data.team === "team_alpha");
  },
}, {
  name: "WARM-10: fx closes at once while a ping is on its way",
  setup: { pingSeconds: 120 },
  async run(fx, check) {
    fx.model.says("FIRST ANSWER");
    await fx.open();
    await fx.type("one");
    const pinged = await fx.until("model.ping", 1, 300);
    await fx.type("/quit");
    const good = await fx.shows("FX ENDED 0", 30);
    await fx.look();
    const at = (event: string) => fx.all(event)[0]?.at ?? NaN, took = at("trace.exit_ready") - at("trace.exit_begun");
    const whole = Number((await fx.box.run("cat /box/run/ended")).out) - at("trace.exit_begun");
    check.way("a ping was on its way", pinged && fx.count("trace.ping_answered") === 0);
    check.result(`the terminal was free after ${whole} ms`, whole < 3000); // a slow Mac needs up to 2 seconds
    const steps = fx.timeline.filter((e) => ["stage_begin", "stage", "exit_ready"].includes(e.name));
    const slowest = steps.slice(0, -1).map((e, i) => ({ name: e.data.name, ms: steps[i + 1]!.at - e.at })).sort((a, b) => b.ms - a.ms)[0];
    // A slow disk makes every step longer. A wait for the ping is one long step.
    check.result(`fx closed without an error in ${took} ms`, good && (took < 500 || (slowest !== undefined && slowest.ms < took / 3)));
    check.way(`its slowest step was ${slowest?.name}, ${slowest?.ms} ms`, slowest !== undefined && slowest.ms < 400);
  },
}, {
  name: "WARM-11: a blocked prompt does not keep warming pings running",
  async run(fx, check) {
    fx.model.filters(4, "main");
    await fx.open();
    await fx.type("blocked prompt");
    const blocked = await fx.shows("Blocked by the content filter");
    const reached = await fx.until("model.request", 4, 30);
    await fx.wait(1800);
    await fx.press("Escape");
    await fx.wait(600);
    await fx.look();
    check.way("the prompt stopped on the content filter after four attempts", blocked && reached && fx.count("model.request", { chat: "main" }) === 4);
    check.result(`${fx.count("model.ping")} warming pings after the blocked prompt`, fx.count("model.ping") === 0);
    check.way(`${fx.count("trace.armed")} armed events recorded for the blocked prompt`, fx.count("trace.armed") === 0);
  },
}] satisfies Story[];
