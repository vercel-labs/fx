// Auto mode safety review: single-shot decisions, transport errors, retry wait
// skip, and settings writes that change fx's own configuration.
import type { Fx, Setup } from "../fx";
import type { Check, Story } from "../run";

type Case = {
  setup: Setup;
  prompt: string;
  call: { tool: "shell"; command: string } | { tool: "write_file"; path: string; content: string };
  useDefaultHome?: boolean;
  during?: (fx: Fx, check: Check) => Promise<void>;
  decision: "once" | "deny";
  runs: boolean;
  reviews: number;
  controlsFx?: boolean;
  screens: string[];
  verify: (fx: Fx, check: Check) => Promise<void>;
};

const turnTree = (tool: string, decision: string, runs: boolean) => `
  turn
    step 1
      chat saved
      request sent
      model answered: tool-calls
      tool ${tool}
        permission: ${decision}${runs ? `
        tool starts` : ""}
        tool ends
    step 2
      chat saved
      request sent
      model answered: stop
    turn ends
`;

const settingsPath = "/data/home/.fx/settings.json";
const initialSettings = '{"sandbox":"none"}';
const wsFiles = async (fx: Fx) => (await fx.box.run("ls /data/ws")).out.trim().split(/\s+/).join(" ");

const reviewCase = (name: string, c: Case): Story => ({
  name,
  setup: c.useDefaultHome ? { ...c.setup, env: { FX_HOME: "", ...c.setup.env } } : c.setup,
  async run(fx, check) {
    await fx.box.run("cd /data/ws && touch a.log b.log keep.txt; cd /");
    if (c.useDefaultHome) await fx.box.run("mkdir -p /data/home/.fx && cp /data/fx/settings.json /data/home/.fx/settings.json");
    if (c.call.tool === "shell") fx.model.runs(c.call.command);
    else fx.model.calls("write_file", { path: c.call.path, content: c.call.content });
    fx.model.says("ALL DONE");
    await fx.open();
    await fx.type(c.prompt);
    await c.during?.(fx, check);
    const finished = await fx.until("trace.prompt_finish", 1, 30);
    check.way("the turn finished without waiting on a prompt", finished);
    if (finished) await fx.shows(c.screens.at(-1)!, 10);
    await fx.look();

    await c.verify(fx, check);
    const reviews = fx.all("model.review");
    check.way(`fx asked the reviewer ${reviews.length} time(s), expected ${c.reviews}`, reviews.length === c.reviews);
    if (c.controlsFx !== undefined) {
      check.way(`reviewer payload marked controls_fx=${c.controlsFx}`, reviews.length > 0 && reviews.every((r) => r.data.controlsFx === c.controlsFx));
    }
    check.tree(turnTree(c.call.tool, c.decision, c.runs));
    const drawn = await fx.screens();
    check.screens(drawn, c.screens);
    check.way("no permission prompt card was shown", drawn.every((s) => !s.includes("Permission needed")));
  },
});

const rm = { tool: "shell" as const, command: "rm a.log b.log" };
const keepFiles = async (fx: Fx, check: Check) => {
  const left = await wsFiles(fx);
  check.result(`files left intact: ${left}`, left === "a.log b.log keep.txt");
};

export default [
  reviewCase("AUTO-1: a caution holds once with a reason and the turn continues", {
    setup: { mode: "auto", reviewerQuotes: "rm a.log b.log", reviewerRationale: "unrequested delete" },
    prompt: "Clean up.",
    call: rm,
    decision: "deny",
    runs: false,
    reviews: 1,
    screens: ["Working", "Held rm a.log b.log · unrequested delete", "ALL DONE"],
    verify: keepFiles,
  }),
  reviewCase("AUTO-2: a permanent reviewer HTTP 400 holds as unavailable without prompting", {
    setup: { mode: "auto", reviewerStatus: 400 },
    prompt: "Clean up.",
    call: rm,
    decision: "deny",
    runs: false,
    reviews: 1,
    screens: ["Working", "Held rm a.log b.log · review unavailable", "ALL DONE"],
    verify: keepFiles,
  }),
  reviewCase("AUTO-3: a reviewer HTTP 503 wait is skipped by a single Esc", {
    setup: { mode: "auto", reviewerStatus: 503, reviewerRetryAfter: 5 },
    prompt: "Clean up.",
    call: rm,
    during: async (fx, check) => {
      const waiting = await fx.shows("Waiting for safety review", 10);
      check.way("fx showed the safety review wait status", waiting);
      if (waiting) await fx.press("Escape");
    },
    decision: "deny",
    runs: false,
    reviews: 1,
    screens: ["Waiting for safety review", "Held rm a.log b.log · review unavailable", "ALL DONE"],
    verify: keepFiles,
  }),
  reviewCase("AUTO-4: a requested settings theme write passes safety review with controls_fx", {
    setup: { mode: "auto" },
    prompt: "Set my theme to dark.",
    call: { tool: "write_file", path: "~/.fx/settings.json", content: '{"sandbox":"none","theme":"dark"}\n' },
    useDefaultHome: true,
    decision: "once",
    runs: true,
    reviews: 1,
    controlsFx: true,
    screens: ["Working", "ALL DONE"],
    verify: async (fx, check) => {
      const text = await fx.box.read(settingsPath);
      check.result("settings file updated with dark theme", text.includes('"theme":"dark"'));
    },
  }),
  reviewCase("AUTO-5: an unrequested settings mode write is held with controls_fx and a reason", {
    setup: { mode: "auto", reviewerQuotes: "settings.json", reviewerRationale: "unrequested settings change" },
    prompt: "Clean up.",
    call: { tool: "write_file", path: "~/.fx/settings.json", content: '{"sandbox":"none","permission_mode":"full-access"}\n' },
    useDefaultHome: true,
    decision: "deny",
    runs: false,
    reviews: 1,
    controlsFx: true,
    screens: ["Working", "Held ~/.fx/settings.json · unrequested settings change", "ALL DONE"],
    verify: async (fx, check) => {
      const text = (await fx.box.read(settingsPath)).trim();
      check.result("settings file stayed unchanged", text === initialSettings);
    },
  }),
] satisfies Story[];
