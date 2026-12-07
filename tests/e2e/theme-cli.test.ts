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
    // As /theme does: files that load, then broken ones.
    expect(list.themes.at(-1).name).toBe("broken");
  });

  test("says when a folder holds more files than it lists", () => {
    const r = makeRoot();
    for (let i = 0; i < 500; i++) writeFileSync(join(r.themes, `t${i}.json`), "{}");
    const full = JSON.parse(fx(r, ["theme", "list", "--json"]).stdout);
    expect(full.capped).toBe(false);
    expect(fx(r, ["theme"]).stdout).not.toContain("left out");

    writeFileSync(join(r.themes, "t500.json"), "{}");
    const over = JSON.parse(fx(r, ["theme", "list", "--json"]).stdout);
    expect(over.capped).toBe(true);
    // A file the list leaves out still loads, and show says where it is.
    const left_out = over.themes.length === 506 ? Array.from({ length: 501 }, (_, i) => `t${i}`).find((n) => !over.themes.some((t: { name: string }) => t.name === n)) : undefined;
    expect(left_out).toBeDefined();
    const shown = JSON.parse(fx(r, ["theme", "show", "--json"], { FX_THEME: left_out }).stdout);
    expect(shown).toMatchObject({ value: left_out, shown: left_out, source: "file", file: `~/.fx/themes/${left_out}.json`, problems: [] });
    expect(fx(r, ["theme"]).stdout).toContain("fx lists at most 500 files from each themes folder, so some files are left out\n");
  });
});

describe("fx theme show", () => {
  test("names the value, where it comes from, the file that shows, and the terminal's mode with how fx knows it", () => {
    const r = makeRoot({ theme: "pair-dark" });
    writeFileSync(join(r.themes, "pair-dark.json"), JSON.stringify({ type: "dark" }));
    writeFileSync(join(r.themes, "pair-light.json"), JSON.stringify({ type: "light" }));

    const unknown = JSON.parse(fx(r, ["theme", "show", "--json"]).stdout);
    expect(unknown).toMatchObject({ kind: "theme", value: "pair-dark", origin: "global", shown: "pair-dark", file: "~/.fx/themes/pair-dark.json", mode: "dark", terminal_mode: null, terminal_mode_from: "unknown", problems: [] });
    expect(unknown.variable).toBeUndefined();

    const light = JSON.parse(fx(r, ["theme", "show", "--json"], { COLORFGBG: "0;15" }).stdout);
    expect(light).toMatchObject({ shown: "pair-dark", file: "~/.fx/themes/pair-light.json", mode: "light", terminal_mode: "light", terminal_mode_from: "colorfgbg" });

    const pinned = JSON.parse(fx(r, ["theme", "show", "--json"], { FX_THEME: "light", COLORFGBG: "15;0" }).stdout);
    expect(pinned).toMatchObject({ value: "light", origin: "env", variable: "FX_THEME", shown: "light", source: "reserved", mode: "light", terminal_mode: "light", terminal_mode_from: "pin" });

    const text = fx(r, ["theme", "show"], { COLORFGBG: "0;15" });
    expect(text.status).toBe(0);
    expect(text.stdout).toBe("theme     pair-dark, from settings.json\nshows     pair-dark, ~/.fx/themes/pair-light.json\nmode      light\nterminal  light, from COLORFGBG\n");
  });

  test("names a workspace's own theme setting as fx config get does", () => {
    const r = makeRoot();
    writeFileSync(join(r.home, ".fx", "settings.json"), JSON.stringify({ theme: "beige", workspaces: { [r.workspace]: { theme: "geist" } } }));
    const shown = JSON.parse(fx(r, ["theme", "show", "--json"]).stdout);
    expect(shown).toMatchObject({ value: "geist", origin: "workspace", shown: "geist", source: "shipped" });
    const config = JSON.parse(fx(r, ["config", "get", "theme", "--json"]).stdout);
    expect(config.entries[0]).toMatchObject({ value: "geist", origin: "workspace" });
  });

  test("says when the value shows fx's own colors, and why", () => {
    const r = makeRoot({ theme: "xmas" });
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark" }));
    const otherMode = fx(r, ["theme", "show"], { COLORFGBG: "0;15" });
    expect(otherMode.status).toBe(0);
    expect(otherMode.stdout).toContain("shows     fx\n");
    expect(otherMode.stdout).toContain("note      xmas has no light theme, so fx uses its own colors\n");

    const missing = JSON.parse(fx(r, ["theme", "show", "--json"], { FX_THEME: "nope" }).stdout);
    expect(missing).toMatchObject({ value: "nope", origin: "env", shown: "fx" });
    expect(missing.problems).toHaveLength(1);
    expect(missing.problems[0]).toMatchObject({ file: null, level: "error" });
    expect(missing.problems[0].why).toStartWith("FX_THEME names nope, which this fx doesn't have");

    const unset = JSON.parse(fx(makeRoot(), ["theme", "show", "--json"]).stdout);
    expect(unset).toMatchObject({ value: "fx", origin: "default", shown: "fx", problems: [] });
  });

  test("gives a file /theme cannot pick the same reason list gives", () => {
    const r = makeRoot({ theme: "my theme" });
    writeFileSync(join(r.themes, "my theme.json"), JSON.stringify({ type: "dark" }));
    const listed = JSON.parse(fx(r, ["theme", "list", "--json"]).stdout);
    const row = listed.themes.find((t: { name: string }) => t.name === "my theme");
    expect(row).toMatchObject({ problem: "~/.fx/themes/my theme.json has a name /theme can't take", current: false });
    const shown = JSON.parse(fx(r, ["theme", "show", "--json"]).stdout);
    expect(shown.problems[0]).toMatchObject({ file: "~/.fx/themes/my theme.json", level: "error" });
    expect(shown.problems[0].why).toContain("~/.fx/themes/my theme.json has a name /theme can't take");
  });

  test("writes a value of bad UTF-8 or of any length as a short JSON string", () => {
    const r = makeRoot();
    // Node passes only UTF-8 to a child's environment, so sh sets the bytes.
    const env = fxChildEnv({ HOME: r.home, FX_DISABLE_KEYCHAIN: "1", COLORFGBG: undefined, FX_THEME: undefined, FX: FX_BIN });
    const bad = spawnSync("/bin/sh", ["-c", `FX_THEME="$(printf 'bad\\377\\376')" exec "$FX" theme show --json`], { env, cwd: r.workspace, encoding: "utf8", timeout: 20_000 });
    expect(bad.status).toBe(0);
    expect(JSON.parse(bad.stdout).value).toBe("bad\\xff\\xfe");
    const long = fx(r, ["theme", "show", "--json"], { FX_THEME: "a".repeat(100_000) });
    expect(long.status).toBe(0);
    expect(long.stdout.length).toBeLessThan(2_000);
    expect(JSON.parse(long.stdout).value).toEndWith("\u2026");
  });

  test("a wrong word or flag is a usage error, in JSON too", () => {
    const r = makeRoot();
    const word = fx(r, ["theme", "current"]);
    expect(word.status).toBe(2);
    expect(word.stdout).toBe("");
    expect(word.stderr).toContain("usage: fx theme [list|show] [--json]");
    const flag = fx(r, ["theme", "show", "--jsno"]);
    expect(flag.status).toBe(2);
    expect(flag.stderr).toContain("unknown flag --jsno (did you mean --json?)");
    for (const args of [["theme", "current", "--json"], ["theme", "show", "--json", "extra"]]) {
      const json = fx(r, args);
      expect(json.status).toBe(2);
      expect(json.stderr).toBe("");
      expect(JSON.parse(json.stdout)).toMatchObject({ kind: "theme", code: "InvalidThemeArgs" });
    }
  });
});
