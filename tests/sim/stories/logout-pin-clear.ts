// /logout clears the active workspace fx_login pin in settings.json while
// keeping a non-fx_login top-level source and sibling workspace pins intact.
import type { Story } from "../run";

type Settings = {
  credential_source?: unknown;
  workspaces?: Record<string, Record<string, unknown> | null | undefined>;
};

const SIGNED_OUT = "Signed out of fx.";
const NO_SESSION = "No fx login session found.";

export default [
  {
    name: "LOGOUT-PIN-1: /logout clears only the active workspace fx_login pin",
    setup: {
      login: true,
      settings: {
        credential_source: "stored_key",
        workspaces: {
          "/data/ws": { credential_source: "fx_login" },
          "/data/other": { credential_source: "fx_login" },
        },
      },
    },
    async run(fx, check) {
      // mac/box.ts rewrites /data under its realpath root on write and run,
      // not on read, so resolve both keys inside the box before comparing.
      const wsKey = (await fx.box.run("(cd /data/ws && pwd -P)")).out.trim();
      const otherKey = (await fx.box.run("echo /data/other")).out.trim();
      const before = JSON.parse(await fx.box.read("/data/fx/settings.json")) as Settings;
      if (before.workspaces?.[wsKey]?.credential_source !== "fx_login" || before.workspaces?.[otherKey]?.credential_source !== "fx_login") {
        throw new Error(`seeded workspace keys mismatch (${wsKey}, ${otherKey}): ${JSON.stringify(before.workspaces)}`);
      }

      await fx.open();
      await fx.type("/logout");
      const sawNotice = await fx.shows("Signed out of fx\\.|No fx login session found\\.", 30);
      await fx.look();

      const after = JSON.parse(await fx.box.read("/data/fx/settings.json")) as Settings;
      const wsEntry = after.workspaces?.[wsKey];
      const otherEntry = after.workspaces?.[otherKey];
      const trace = await fx.box.read("/box/run/trace");
      const drawn = await fx.screens();
      const notice = drawn.some((s) => s.includes(NO_SESSION)) ? NO_SESSION : SIGNED_OUT;
      const committed = trace.split("\n").some((l) => l.includes("operation=user_patch") && l.includes("outcome=committed"));
      const clearedTrace = trace.includes("credential choice cleared") && !trace.includes("credential choice not cleared");
      const reqs = fx.count("model.request");
      const wsCleared = wsEntry === undefined || (wsEntry !== null && !("credential_source" in wsEntry));

      check.result(`active workspace credential_source cleared: ${JSON.stringify(wsEntry)}`, wsCleared);
      check.result(`top-level credential_source kept stored_key: ${JSON.stringify(after.credential_source)}`, after.credential_source === "stored_key");
      check.result(`sibling workspace credential_source kept fx_login: ${JSON.stringify(otherEntry)}`, otherEntry?.credential_source === "fx_login");
      check.way(`logout notice=${sawNotice}, patch committed=${committed}, cleared trace=${clearedTrace}, model.request=${reqs}`, sawNotice && committed && clearedTrace && reqs === 0);
      check.screens(drawn, [notice]);
    },
  },
] satisfies Story[];
