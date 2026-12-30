// Equal-size git index mtime drift on a clean tracked file must not mark
// <fx-turn-context> dirty, while a real dirty tracked file later in the index
// must still be reported as dirty on the following turn.
import type { Story } from "../run";

type PromptMessage = { role: string; content: Array<{ text?: string }> | string };

function messageText(msg: PromptMessage): string {
  if (typeof msg.content === "string") return msg.content;
  if (!Array.isArray(msg.content)) return "";
  return msg.content.map((part) => (typeof part.text === "string" ? part.text : "")).join("");
}

function turnContextBlocks(raw: string, role?: string): string[] {
  const parsed = JSON.parse(raw) as { prompt?: PromptMessage[] };
  const blocks: string[] = [];
  for (const msg of parsed.prompt ?? []) {
    if (role !== undefined && msg.role !== role) continue;
    for (const match of messageText(msg).matchAll(/<fx-turn-context>[\s\S]*?<\/fx-turn-context>/g)) {
      blocks.push(match[0]);
    }
  }
  return blocks;
}

export default [
  {
    name: "GITWT-1: equal-size mtime drift stays non-dirty while a later dirty file is still reported",
    setup: { mode: "full-access", saveRequests: true },
    async run(fx, check) {
      await fx.box.write("/data/ws/a.txt", "hello\n");
      await fx.box.write("/data/ws/b.txt", "world\n");
      const prep = await fx.box.run(
        "cd /data/ws && git config user.email test@example.com && git config user.name Test && GIT_CONFIG_NOSYSTEM=1 git add a.txt b.txt && GIT_CONFIG_NOSYSTEM=1 git commit -q --no-gpg-sign -m init && touch -t 202001010000 a.txt",
      );
      if (prep.code !== 0) throw new Error(`git setup failed: ${prep.out}`);

      fx.model.says("OK_CLEAN");
      fx.model.says("OK_DIRTY");

      await fx.open();
      await fx.type("hi");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("OK_CLEAN", 15);
      const req1 = await fx.box.read("/box/run/req-1.json");

      const mutate = await fx.box.run("printf 'CHANGED_LONGER\\n' > /data/ws/b.txt");
      if (mutate.code !== 0) throw new Error(`file update failed: ${mutate.out}`);

      await fx.type("hi2");
      await fx.until("trace.prompt_finish", 2, 30);
      await fx.shows("OK_DIRTY", 15);
      await fx.look();
      const req2 = await fx.box.read("/box/run/req-2.json");

      const req1Contexts = turnContextBlocks(req1, "system");
      const req1Context = req1Contexts[0] ?? "";
      const req2UserContexts = turnContextBlocks(req2, "user");
      const req2LatestContext = turnContextBlocks(req2).at(-1) ?? "";

      check.result("first request includes <fx-turn-context> with git_branch", req1Context.includes("git_branch:"));
      check.result(
        "first request does not report git_worktree: dirty after mtime-only drift",
        !req1Context.includes("git_worktree: dirty"),
      );
      check.result(
        "first request reports git_worktree: unknown after mtime-only drift",
        req1Context.includes("git_worktree: unknown"),
      );
      check.result(
        "second request reports git_worktree: dirty after modifying b.txt",
        req2LatestContext.includes("git_worktree: dirty"),
      );
      check.way(
        "second request delivers the dirty update in a turn context update",
        req2UserContexts.some((block) => block.includes("git_worktree: dirty")),
      );
      check.way("model received 2 requests", fx.count("model.request") === 2);
      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: stop
          turn ends
        turn
          step 1
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.screens(await fx.screens(), ["Working", "OK_CLEAN", "OK_DIRTY"]);
    },
  },
] satisfies Story[];
