// fx theme through the built binary: the themes fx can show and the one a
// run uses, with no terminal and no network.
import { afterEach, describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, fxChildEnv } from "../evals/eval-helpers";

const cleanups: Array<() => void> = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()!();
});

type Root = { home: string; workspace: string; themes: string };

function makeRoot(settings: Record<string, unknown> = {}): Root {
  const root = realpathSync(createIsolatedTestHome());
  cleanups.push(() => cleanupIsolatedTestHome(root));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const themes = join(home, ".fx", "themes");
  for (const dir of [themes, workspace]) mkdirSync(dir, { recursive: true, mode: 0o700 });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));
  return { home, workspace, themes };
}

/** Runs fx with only the theme variables the test names. */
function fx(r: Root, args: string[], theme_env: { COLORFGBG?: string; FX_THEME?: string } = {}) {
  const env = fxChildEnv({ HOME: r.home, FX_DISABLE_KEYCHAIN: "1", COLORFGBG: theme_env.COLORFGBG, FX_THEME: theme_env.FX_THEME });
  const result = spawnSync(FX_BIN, args, { env, cwd: r.workspace, encoding: "utf8", timeout: 20_000 });
  return { status: result.status, stdout: result.stdout, stderr: result.stderr };
}

describe("fx theme list", () => {
  test("lists fx's themes and the person's files, marks the one in use, and says why a file does not load", () => {
    const r = makeRoot({ theme: "xmas" });
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark", colors: { hint: "#00ff00" } }));
    writeFileSync(join(r.themes, "broken.json"), "{ bad");
    const listed = fx(r, ["theme", "ls", "--json"]);
    expect(listed.status).toBe(0);
    expect(listed.stderr).toBe("");
    const list = JSON.parse(listed.stdout);
    expect(list.kind).toBe("theme_list");
    const byName = Object.fromEntries(list.themes.map((t: { name: string }) => [t.name, t]));
    expect(byName.geist).toMatchObject({ source: "shipped", mode: "both", current: false });
    expect(byName.xmas).toMatchObject({ source: "file", mode: "dark", file: "~/.fx/themes/xmas.json", current: true, problem: null });
    expect(byName.broken).toMatchObject({ source: "file", mode: null, problem: "~/.fx/themes/broken.json is not valid JSON" });

    const text = fx(r, ["theme"]);
    expect(text.status).toBe(0);
    expect(text.stdout).toMatch(/^\* xmas +your file, dark$/m);
    expect(text.stdout).toMatch(/^  broken +your file is not valid JSON$/m);
  });
});

describe("fx theme show", () => {
  test("names the value, where it comes from, the file that shows, and the mode with how fx knows it", () => {
    const r = makeRoot({ theme: "pair-dark" });
    writeFileSync(join(r.themes, "pair-dark.json"), JSON.stringify({ type: "dark" }));
    writeFileSync(join(r.themes, "pair-light.json"), JSON.stringify({ type: "light" }));

    const assumed = JSON.parse(fx(r, ["theme", "show", "--json"]).stdout);
    expect(assumed).toMatchObject({ kind: "theme", value: "pair-dark", origin: "settings", shown: "pair-dark", file: "~/.fx/themes/pair-dark.json", mode: "dark", mode_from: "assumed", problem: null });

    const light = JSON.parse(fx(r, ["theme", "show", "--json"], { COLORFGBG: "0;15" }).stdout);
    expect(light).toMatchObject({ shown: "pair-dark", file: "~/.fx/themes/pair-light.json", mode: "light", mode_from: "colorfgbg" });

    const pinned = JSON.parse(fx(r, ["theme", "show", "--json"], { FX_THEME: "light", COLORFGBG: "15;0" }).stdout);
    expect(pinned).toMatchObject({ value: "light", origin: "env", shown: "light", source: "reserved", mode: "light", mode_from: "pin" });
  });

  test("says when the value shows fx's own colors, and why", () => {
    const r = makeRoot({ theme: "xmas" });
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark" }));
    const otherMode = fx(r, ["theme", "show"], { COLORFGBG: "0;15" });
    expect(otherMode.status).toBe(0);
    expect(otherMode.stdout).toContain("shows    fx\n");
    expect(otherMode.stdout).toContain("problem  xmas has no light theme, so fx uses its own colors\n");

    const missing = JSON.parse(fx(r, ["theme", "show", "--json"], { FX_THEME: "nope" }).stdout);
    expect(missing).toMatchObject({ value: "nope", origin: "env", shown: "fx" });
    expect(missing.problem).toStartWith("FX_THEME names nope, which this fx doesn't have");

    const unset = JSON.parse(fx(makeRoot(), ["theme", "show", "--json"]).stdout);
    expect(unset).toMatchObject({ value: "fx", origin: "default", shown: "fx" });
  });

  test("a wrong word or flag is a usage error", () => {
    const r = makeRoot();
    const word = fx(r, ["theme", "current"]);
    expect(word.status).toBe(2);
    expect(word.stdout).toBe("");
    expect(word.stderr).toContain("usage: fx theme [list|show] [--json]");
    const flag = fx(r, ["theme", "show", "--jsno"]);
    expect(flag.status).toBe(2);
    expect(flag.stderr).toContain("unknown flag --jsno (did you mean --json?)");
  });
});
