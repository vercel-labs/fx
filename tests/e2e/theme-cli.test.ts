// fx theme through the built binary: the themes fx can show and the one a
// run uses, with no terminal and no network.
import { afterEach, describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdirSync, readdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, fxChildEnv, plainEnv } from "../evals/eval-helpers";
import { spawnFxSync } from "./fx-spawn";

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
  const result = spawnFxSync(args, { env, cwd: r.workspace, encoding: "utf8", timeout: 20_000 });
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
    const bad = spawnSync("/bin/sh", ["-c", `FX_THEME="$(printf 'bad\\377\\376')" exec "$FX" theme show --json`], { env: plainEnv(env), cwd: r.workspace, encoding: "utf8", timeout: 20_000 });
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
    expect(word.stderr).toContain("usage: fx theme [list|show|check <name|path>|set <name>|schema] [--json]");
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

describe("fx theme check", () => {
  test("names each value fx can't use and each key it ignores, with the closest slot, and fails when the theme does not load", () => {
    const r = makeRoot();
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark", colors: { statusLine: "#ff0000", divider: "red", hint: "#00ff00" } }));
    const result = fx(r, ["theme", "check", "xmas", "--json"]);
    expect(result.status).toBe(1);
    const check = JSON.parse(result.stdout);
    expect(check).toMatchObject({ kind: "theme_check", target: "xmas", outcome: "broken", errors: 1, warnings: 1 });
    expect(check.files).toHaveLength(1);
    expect(check.files[0].file).toBe("~/.fx/themes/xmas.json");
    // The same problem shape fx theme show uses.
    const byKey = Object.fromEntries(check.problems.map((p: { key: string }) => [p.key, p]));
    expect(byKey["colors.statusLine"]).toMatchObject({ file: "~/.fx/themes/xmas.json", level: "warning", why: "is not a key fx reads, so fx ignores it", issue: "unknown_key", value: null, suggestion: "statusline" });
    expect(byKey["colors.divider"]).toMatchObject({ file: "~/.fx/themes/xmas.json", level: "error", issue: "not_a_color", value: "red", suggestion: null });

    const text = fx(r, ["theme", "check", "xmas"]);
    expect(text.stdout).toContain("  warning  colors.statusLine is not a key fx reads, so fx ignores it; did you mean statusline?\n");
    expect(text.stdout).toContain('  error    colors.divider "red" is not a color');
    expect(text.stdout).toEndWith("xmas does not load: 1 error, 1 warning\n");
  });

  test("reads a theme's sibling for the other mode, a path, and says when there is nothing to check", () => {
    const r = makeRoot();
    writeFileSync(join(r.themes, "pair-dark.json"), JSON.stringify({ type: "dark" }));
    writeFileSync(join(r.themes, "pair-light.json"), "{ \"type\": \"light\", ");
    const pair = fx(r, ["theme", "check", "pair-dark"]);
    expect(pair.status).toBe(1);
    expect(pair.stdout).toContain("~/.fx/themes/pair-dark.json, dark\n");
    expect(pair.stdout).toContain("~/.fx/themes/pair-light.json\n  error    the file is not valid JSON\n");

    const loose = join(r.workspace, "loose.json");
    writeFileSync(loose, JSON.stringify({ type: "light", colors: { link: "#58A6FF" } }));
    const path = fx(r, ["theme", "check", "./loose.json"]);
    expect([path.status, path.stdout]).toEqual([0, "./loose.json, light\n./loose.json loads\n"]);

    const shipped = fx(r, ["theme", "check", "geist"]);
    expect([shipped.status, shipped.stdout]).toEqual([0, "geist is a theme fx ships, with no file to check\n"]);
    const missing = fx(r, ["theme", "check", "nope"]);
    expect(missing.status).toBe(1);
    expect(missing.stdout).toStartWith("no theme is named nope · themes: off, fx, light, dark, geist");
    const gone = fx(r, ["theme", "check", "./gone.json"]);
    expect(gone.status).toBe(1);
    expect(gone.stdout).toContain("  error    the file is not there\n");
  });

  test("checks a theme whose name starts with a dash", () => {
    const r = makeRoot();
    writeFileSync(join(r.themes, "-dark.json"), JSON.stringify({ type: "dark", colors: { statusLine: "#ff0000" } }));
    const text = fx(r, ["theme", "check", "-dark"]);
    expect([text.status, text.stderr]).toEqual([0, ""]);
    expect(text.stdout).toContain("-dark loads, with 1 warning for keys fx ignores");
    const json = fx(r, ["theme", "check", "--json", "-dark"]);
    expect(json.status).toBe(0);
    expect(JSON.parse(json.stdout)).toMatchObject({ target: "-dark", outcome: "loads", warnings: 1 });
  });

  test("an error past the report's limit still fails the check, and fx's own values have no file to check", () => {
    const r = makeRoot();
    const colors: Record<string, string> = {};
    for (let i = 0; i < 200; i++) colors[`slot_${i}`] = "#fff";
    colors.divider = "red";
    writeFileSync(join(r.themes, "cap.json"), JSON.stringify({ type: "dark", colors }));
    const cap = fx(r, ["theme", "check", "cap", "--json"]);
    expect(cap.status).toBe(1);
    const check = JSON.parse(cap.stdout);
    expect(check).toMatchObject({ outcome: "broken", errors: 1, warnings: 200 });
    expect(check.problems.some((p: { key: string; level: string }) => p.key === "colors.divider" && p.level === "error")).toBe(true);

    // An exit of 1 always comes with a listed error.
    const missing = fx(r, ["theme", "check", "nope", "--json"]);
    expect(missing.status).toBe(1);
    const gone = JSON.parse(missing.stdout);
    expect(gone).toMatchObject({ outcome: "missing", errors: 1, files: [] });
    expect(gone.problems).toEqual([{ file: null, key: null, level: "error", why: gone.summary, issue: "missing", value: null, suggestion: null }]);

    // Counts are totals, as fx doctor and fx config set say them.
    const many: Record<string, string> = {};
    for (let i = 0; i < 300; i++) many[`slot_${i}`] = "#fff";
    writeFileSync(join(r.themes, "many.json"), JSON.stringify({ type: "dark", colors: many }));
    const counted = JSON.parse(fx(r, ["theme", "check", "many", "--json"]).stdout);
    expect(counted).toMatchObject({ outcome: "loads", errors: 0, warnings: 300, summary: "many loads, with 300 warnings for keys fx ignores" });
    expect(counted.files[0].left_out).toBe(100);
    expect(fx(r, ["config", "set", "theme", "many"]).stderr).toContain("fx ignores 300 of its keys");

    for (const value of ["fx", "off", "light", "Dark"]) {
      const own = fx(r, ["theme", "check", value, "--json"]);
      expect(own.status).toBe(0);
      expect(JSON.parse(own.stdout)).toMatchObject({ outcome: "reserved", summary: `${value} is one of fx's own theme values, with no file to check` });
    }
  });

  test("the notice for a theme fx can't read names the key, as fx theme check does", () => {
    const r = makeRoot({ theme: "xmas" });
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark", colors: { divider: "red" } }));
    const shown = JSON.parse(fx(r, ["theme", "show", "--json"]).stdout);
    expect(shown.problems[0].why).toContain('~/.fx/themes/xmas.json is not a theme fx can read (colors.divider "red" is not a color');
    const listed = JSON.parse(fx(r, ["theme", "list", "--json"]).stdout);
    expect(listed.themes.find((t: { name: string }) => t.name === "xmas").problem).toStartWith('~/.fx/themes/xmas.json is not a theme fx can read (colors.divider "red" is not a color');
    const doctor = fx(r, ["doctor", "themes"]);
    expect(doctor.stdout).toContain('~/.fx/themes/xmas.json is not a theme fx can read (colors.divider "red" is not a color');
  });

  test("fx config set names the file and the key of a theme file fx can't read", () => {
    const r = makeRoot();
    writeFileSync(join(r.themes, "pz-dark.json"), JSON.stringify({ type: "dark" }));
    writeFileSync(join(r.themes, "pz-light.json"), JSON.stringify({ type: "light", colors: { divider: "red" } }));
    const set = fx(r, ["config", "set", "theme", "pz-light"]);
    expect(set.status).toBe(2);
    expect(set.stderr).toContain('~/.fx/themes/pz-light.json is not a theme fx can read (colors.divider "red" is not a color');
    // The dark one saves, with a word about its sibling.
    const dark = fx(r, ["config", "set", "theme", "pz-dark"]);
    expect(dark.status).toBe(0);
    expect(dark.stderr).toBe("fx config: pz-dark is saved, but ~/.fx/themes/pz-light.json does not load, so a terminal in its mode shows fx's own colors · fx theme check pz-dark says where\n");
  });

  test("fx theme show says how many problems it left out, and a long detail stays short", () => {
    const r = makeRoot({ theme: "w300" });
    const many: Record<string, string> = {};
    for (let i = 0; i < 300; i++) many[`slot_${i}`] = "#fff";
    writeFileSync(join(r.themes, "w300.json"), JSON.stringify({ type: "dark", colors: many }));
    const shown = JSON.parse(fx(r, ["theme", "show", "--json"]).stdout);
    expect(shown.problems).toHaveLength(200);
    expect(shown.left_out).toBe(100);
    expect(fx(r, ["theme", "show"]).stdout).toEndWith("note      and 100 more\n");

    writeFileSync(join(r.themes, "esc.json"), JSON.stringify({ type: "dark", colors: { divider: "\u001b".repeat(300) } }));
    const esc = JSON.parse(fx(r, ["theme", "show", "--json"], { FX_THEME: "esc" }).stdout);
    const why: string = esc.problems[0].why;
    expect(why).toContain("is not a theme fx can read (colors.divider");
    expect(why).toContain("\u2026)");
    expect(why.length).toBeLessThan(512);
  });

  test("fx theme show lists the keys the theme that shows has and fx ignores", () => {
    const r = makeRoot({ theme: "xmas" });
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark", colors: { statusLine: "#ff0000", hint: "#00ff00" } }));
    const shown = JSON.parse(fx(r, ["theme", "show", "--json"]).stdout);
    expect(shown).toMatchObject({ shown: "xmas", file: "~/.fx/themes/xmas.json" });
    expect(shown.problems).toEqual([{ file: "~/.fx/themes/xmas.json", key: "colors.statusLine", level: "warning", why: "is not a key fx reads, so fx ignores it", issue: "unknown_key", value: null, suggestion: "statusline" }]);
    const text = fx(r, ["theme", "show"]);
    expect(text.stdout).toEndWith("note      colors.statusLine is not a key fx reads, so fx ignores it; did you mean statusline?\n");
  });

  test("fx config set theme and fx doctor point at the keys fx ignores", () => {
    const r = makeRoot();
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark", colors: { statusLine: "#ff0000", accentColor: "#ff0000" } }));
    const set = fx(r, ["config", "set", "theme", "xmas"]);
    expect(set.status).toBe(0);
    expect(set.stdout).toBe("theme set to xmas in ~/.fx/settings.json.\n");
    expect(set.stderr).toBe("fx config: xmas loads, but fx ignores 2 of its keys · fx theme check xmas names them\n");

    const doctor = fx(r, ["doctor", "themes"]);
    expect(doctor.stdout).toMatch(/^  ! themes +~\/\.fx\/themes\/xmas\.json has 2 keys fx ignores$/m);
    expect(doctor.stdout).toContain("fix: fx theme check xmas names them");
  });
});

describe("fx theme schema", () => {
  const SHIPPED = join(import.meta.dirname, "..", "..", "src", "core", "shared", "themes");

  test("lists every slot with a description, and every shipped theme fits it", () => {
    const r = makeRoot();
    const result = fx(r, ["theme", "schema"]);
    expect(result.status).toBe(0);
    const schema = JSON.parse(result.stdout);
    expect(schema.$id).toBe("https://fx.sh/schemas/theme.json");
    const colors = schema.properties.colors.properties;
    const syntax = schema.properties.syntax.oneOf[0].properties;
    for (const slot of ["statusline", "accent", "heading", "agent_6", "foreground", "diff_added_marker"]) expect(colors[slot].description.length).toBeGreaterThan(0);
    for (const slot of ["keyword", "constant", "punctuation"]) expect(syntax[slot].description.length).toBeGreaterThan(0);
    const color = new RegExp(schema.$defs.color.pattern);

    for (const file of readdirSync(SHIPPED).filter((f) => f.endsWith(".json"))) {
      const theme = JSON.parse(readFileSync(join(SHIPPED, file), "utf8"));
      for (const key of Object.keys(theme)) expect(schema.properties).toHaveProperty(key);
      const styles: [Record<string, unknown>, Record<string, unknown>][] = [[theme.colors ?? {}, colors]];
      if (typeof theme.syntax === "object") styles.push([theme.syntax, syntax]);
      for (const [slots, known] of styles) {
        for (const [slot, value] of Object.entries(slots)) {
          expect(known).toHaveProperty(slot);
          const hexes = typeof value === "string" ? [value] : [(value as { fg?: string }).fg, (value as { bg?: string }).bg].filter(Boolean);
          for (const hex of hexes) expect(hex).toMatch(color);
        }
      }
    }
  });

  test("a file fits the schema exactly when fx theme check finds nothing in it", () => {
    const r = makeRoot();
    const schema = JSON.parse(fx(r, ["theme", "schema"]).stdout);
    // fx's own format only: a VS Code theme is read another way.
    const samples: unknown[] = [
      {},
      { type: "dark", colors: { hint: "#fff" } },
      { colors: { hint: "#ffffffff" } },
      { colors: { hint: "#FFFFFFFF" } },
      { colors: { hint: "#ffffff80" } },
      { colors: { hint: "#ffff" } },
      { colors: { hint: { fg: "#ffffffff", bg: "#000", bold: true, italic: false } } },
      { colors: { divider: { bold: true } } },
      { colors: { divider: { fg: "#fff", bold: "yes" } } },
      { colors: { foreground: "#fff" } },
      { colors: { foreground: { fg: "#fff" } } },
      { colors: { foreground: { fg: "#fff", bold: false, italic: false } } },
      { colors: { foreground: { fg: "#fff", bold: true } } },
      { colors: { diff_added_marker: { bg: "#000" } } },
      { colors: { diff_removed_marker: { fg: "#fff", bg: "#000" } } },
      { type: "Dark" },
      { type: "LIGHT" },
      { type: "solarized" },
      { type: 5 },
      { syntax: true },
      { syntax: false },
      { syntax: 3 },
      { syntax: { comment: { fg: "#888", italic: true } } },
      { syntax: { nope: "#fff" } },
      { $schema: 5 },
      { $schema: null },
      { $schema: "https://fx.sh/schemas/theme.json" },
      { name: "" },
      { name: "mine" },
      { colors: { statusLine: "#f00" } },
      { colors: [] },
      { background: "#0b3d0b" },
      { background: "#0B3D0BFF" },
      { background: "#0b3d0b80" },
      { background: "red" },
      { background: 5 },
      { background: { fg: "#0b3d0b" } },
    ];
    for (const [i, sample] of samples.entries()) {
      const file = join(r.workspace, `s${i}.json`);
      writeFileSync(file, JSON.stringify(sample));
      const check = JSON.parse(fx(r, ["theme", "check", `./s${i}.json`, "--json"]).stdout);
      const clean = check.errors === 0 && check.warnings === 0;
      expect({ sample, fits: fits(schema, schema, sample) }).toEqual({ sample, fits: clean });
    }
  });

  test("prints even when the profile does not load, as fx config schema does", () => {
    const r = makeRoot();
    writeFileSync(join(r.home, ".fx", "settings.json"), JSON.stringify({ theme: 5 }));
    const result = fx(r, ["theme", "schema"]);
    expect(result.status).toBe(0);
    expect(JSON.parse(result.stdout).$id).toBe("https://fx.sh/schemas/theme.json");
  });

  test("a theme that names the schema loads with no warning", () => {
    const r = makeRoot();
    writeFileSync(join(r.themes, "named.json"), JSON.stringify({ $schema: "https://fx.sh/schemas/theme.json", type: "dark", colors: { hint: "#00ff00" } }));
    const result = fx(r, ["theme", "check", "named"]);
    expect([result.status, result.stdout]).toEqual([0, "~/.fx/themes/named.json, dark\nnamed loads\n"]);
  });
});

/** Whether `value` fits `node`, for the JSON Schema keywords fx theme schema uses. */
function fits(root: any, node: any, value: unknown): boolean {
  if (node.$ref) return fits(root, root.$defs[node.$ref.replace("#/$defs/", "")], value);
  if (node.oneOf && node.oneOf.filter((n: unknown) => fits(root, n, value)).length !== 1) return false;
  if (node.anyOf && !node.anyOf.some((n: unknown) => fits(root, n, value))) return false;
  if ("const" in node && value !== node.const) return false;
  if (node.enum && !node.enum.includes(value)) return false;
  const kind = value === null ? "null" : Array.isArray(value) ? "array" : typeof value;
  if (node.type && node.type !== kind) return false;
  if (typeof value === "string") {
    if (node.pattern && !new RegExp(node.pattern).test(value)) return false;
    if (node.minLength && value.length < node.minLength) return false;
  }
  if (kind === "object") {
    const object = value as Record<string, unknown>;
    for (const key of node.required ?? []) if (!(key in object)) return false;
    for (const [key, item] of Object.entries(object)) {
      const child = node.properties?.[key];
      if (child) {
        if (!fits(root, child, item)) return false;
      } else if (node.additionalProperties === false) return false;
    }
  }
  return true;
}

describe("fx theme list and show agree", () => {
  test("list marks no theme current when the named one falls back to fx's own colors", () => {
    const r = makeRoot({ theme: "xmas" });
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark" }));
    const show = JSON.parse(fx(r, ["theme", "show", "--json"], { COLORFGBG: "0;15" }).stdout);
    expect(show.shown).toBe("fx");
    const list = JSON.parse(fx(r, ["theme", "list", "--json"], { COLORFGBG: "0;15" }).stdout);
    expect(list.themes.filter((t: { current: boolean }) => t.current)).toEqual([]);
    expect(fx(r, ["theme"], { COLORFGBG: "0;15" }).stdout).not.toContain("* ");
    // On a dark terminal it shows, and is current.
    const dark = JSON.parse(fx(r, ["theme", "list", "--json"], { COLORFGBG: "15;0" }).stdout);
    expect(dark.themes.find((t: { name: string }) => t.name === "xmas").current).toBe(true);

    writeFileSync(join(r.themes, "pair-dark.json"), JSON.stringify({ type: "dark" }));
    writeFileSync(join(r.themes, "pair-light.json"), "{ bad");
    const pair = JSON.parse(fx(r, ["theme", "list", "--json"], { FX_THEME: "pair-dark", COLORFGBG: "0;15" }).stdout);
    expect(pair.themes.find((t: { name: string }) => t.name === "pair-dark").current).toBe(false);
  });

  test("show names the file and source that load, past the list's 500-file limit too", () => {
    const r = makeRoot();
    for (let i = 0; i < 1000; i++) writeFileSync(join(r.themes, `f${String(i).padStart(4, "0")}.json`), "{}");
    const pairs = Array.from({ length: 20 }, (_, i) => `z${String(i).padStart(2, "0")}`);
    for (const name of pairs) {
      writeFileSync(join(r.themes, `${name}-dark.json`), JSON.stringify({ type: "dark" }));
      writeFileSync(join(r.themes, `${name}-light.json`), JSON.stringify({ type: "light" }));
    }
    const shipped = ["geist", "breadbin", "dotmatrix", "beige"];
    for (const name of shipped) writeFileSync(join(r.themes, `${name}.json`), JSON.stringify({ type: "dark" }));
    expect(JSON.parse(fx(r, ["theme", "list", "--json"]).stdout).capped).toBe(true);
    for (const name of pairs) {
      const shown = JSON.parse(fx(r, ["theme", "show", "--json"], { FX_THEME: `${name}-dark`, COLORFGBG: "0;15" }).stdout);
      expect(shown).toMatchObject({ shown: `${name}-dark`, source: "file", file: `~/.fx/themes/${name}-light.json` });
    }
    for (const name of shipped) {
      const shown = JSON.parse(fx(r, ["theme", "show", "--json"], { FX_THEME: name, COLORFGBG: "15;0" }).stdout);
      expect(shown).toMatchObject({ shown: name, source: "file", file: `~/.fx/themes/${name}.json` });
    }
  });

  test("show's origin is where the value a run uses is set", () => {
    const r = makeRoot();
    const settings = join(r.home, ".fx", "settings.json");
    writeFileSync(settings, JSON.stringify({ theme: "beige", workspaces: { [r.workspace]: { theme: "geist" } } }));
    writeFileSync(join(r.workspace, ".fx.json"), "{ invalid json");
    expect(JSON.parse(fx(r, ["theme", "show", "--json"]).stdout)).toMatchObject({ value: "geist", origin: "workspace" });

    writeFileSync(settings, JSON.stringify({ theme: "beige", workspaces: { [r.workspace]: { theme: "" } } }));
    expect(JSON.parse(fx(r, ["theme", "show", "--json"]).stdout)).toMatchObject({ value: "beige", origin: "global" });
  });

  test("a file /theme cannot pick is named in full, whatever its length", () => {
    const stem = `${"a".repeat(64)}é12345`;
    const r = makeRoot({ theme: stem });
    writeFileSync(join(r.themes, `${stem}.json`), JSON.stringify({ type: "dark" }));
    const row = JSON.parse(fx(r, ["theme", "list", "--json"]).stdout).themes.find((t: { name: string }) => t.name === stem);
    expect(row.problem).toBe(`~/.fx/themes/${stem}.json has a name /theme can't take`);
    const shown = JSON.parse(fx(r, ["theme", "show", "--json"]).stdout);
    expect(shown.problems[0].file).toBe(`~/.fx/themes/${stem}.json`);
    expect(shown.problems[0].why).toContain(`~/.fx/themes/${stem}.json has a name /theme can't take`);
  });
});

describe("fx theme check on a VS Code theme", () => {
  test("a type fx can't read is an error on its key, by path and by name, and config set names the broken sibling", () => {
    const r = makeRoot();
    writeFileSync(join(r.workspace, "vscode-bad.json"), JSON.stringify({ type: "bogus", tokenColors: [] }));
    const path = fx(r, ["theme", "check", "./vscode-bad.json", "--json"]);
    expect(path.status).toBe(1);
    expect(path.stderr).toBe("");
    const check = JSON.parse(path.stdout);
    expect(check).toMatchObject({ outcome: "broken", errors: 1 });
    expect(check.problems).toEqual([expect.objectContaining({ key: "type", level: "error", issue: "bad_type", value: "bogus" })]);

    writeFileSync(join(r.workspace, "vscode-num.json"), JSON.stringify({ type: 123, colors: { "editor.background": "#000" } }));
    const num = fx(r, ["theme", "check", "./vscode-num.json"]);
    expect(num.status).toBe(1);
    expect(num.stdout).toContain("  error    type must be");

    writeFileSync(join(r.themes, "vsbad.json"), JSON.stringify({ type: "bogus", tokenColors: [] }));
    expect(fx(r, ["theme", "check", "vsbad"]).status).toBe(1);

    writeFileSync(join(r.themes, "vspair-dark.json"), JSON.stringify({ type: "dark" }));
    writeFileSync(join(r.themes, "vspair-light.json"), JSON.stringify({ type: "bogus", tokenColors: [] }));
    const set = fx(r, ["config", "set", "theme", "vspair-dark"]);
    expect(set.status).toBe(0);
    expect(set.stderr).toContain("~/.fx/themes/vspair-light.json does not load");
  });
});

describe("fx theme show with a long file name", () => {
  test("a file /theme cannot pick, whose escaped name is over 256 bytes, gets the reason and the full name list gives", () => {
    const stem = `${"a".repeat(240)}\t\t\t\t\t`;
    const escaped = `${"a".repeat(240)}${"\\x09".repeat(5)}`;
    const r = makeRoot({ theme: stem });
    writeFileSync(join(r.themes, `${stem}.json`), JSON.stringify({ type: "dark" }));
    const row = JSON.parse(fx(r, ["theme", "list", "--json"]).stdout).themes.find((t: { name: string }) => t.name === escaped);
    expect(row.problem).toBe(`~/.fx/themes/${escaped}.json has a name /theme can't take`);
    // The text list names it in full too.
    expect(fx(r, ["theme"]).stdout).toMatch(new RegExp(`^  ${escaped.replaceAll("\\", "\\\\")} +your file has a name /theme can't take$`, "m"));
    const shown = JSON.parse(fx(r, ["theme", "show", "--json"]).stdout);
    expect(shown.problems).toHaveLength(1);
    expect(shown.problems[0].file).toBe(`~/.fx/themes/${escaped}.json`);
    expect(shown.problems[0].why).toContain(`~/.fx/themes/${escaped}.json has a name /theme can't take`);

    // The text form keeps the whole name and its reason, for the longest
    // file name with every byte escaped.
    expect(fx(r, ["theme", "show"]).stdout).toContain(`~/.fx/themes/${escaped}.json has a name /theme can't take`);
    const control = "\u0001".repeat(250);
    writeFileSync(join(r.themes, `${control}.json`), JSON.stringify({ type: "dark" }));
    writeFileSync(join(r.home, ".fx", "settings.json"), JSON.stringify({ theme: control }));
    const longest = fx(r, ["theme", "show"]);
    expect(longest.stdout).toContain(`~/.fx/themes/${"\\x01".repeat(250)}.json has a name /theme can't take`);
    writeFileSync(join(r.home, ".fx", "settings.json"), JSON.stringify({ theme: stem }));

    // A path to check is named whole too.
    const long = `${"b".repeat(250)}.json`;
    writeFileSync(join(r.workspace, long), JSON.stringify({ type: "dark", colors: { divider: "red" } }));
    const check = JSON.parse(fx(r, ["theme", "check", `./${long}`, "--json"]).stdout);
    expect(check.files[0].file).toBe(`./${long}`);
    expect(check.problems[0].file).toBe(`./${long}`);
  });
});

describe("fx theme text keeps a name's spaces", () => {
  test("list, show, and check print a file name with its runs of spaces, as the JSON does", () => {
    const r = makeRoot();
    writeFileSync(join(r.themes, "my  theme.json"), JSON.stringify({ type: "dark" }));
    writeFileSync(join(r.workspace, "   .json"), JSON.stringify({ type: "dark" }));
    const list = fx(r, ["theme", "list"]);
    expect(list.status).toBe(0);
    expect(list.stdout).toMatch(/^  my  theme +your file has a name \/theme can't take$/m);
    const show = fx(r, ["theme", "show"], { FX_THEME: "my  theme" });
    expect(show.stdout).toContain("~/.fx/themes/my  theme.json has a name /theme can't take");
    const check = fx(r, ["theme", "check", "./   .json"]);
    expect(check.status).toBe(0);
    expect(check.stdout.split("\n")[0]).toBe("./   .json, dark");
  });
});

describe("fx theme schema", () => {
  test("takes no --json, as fx config schema does", () => {
    const r = makeRoot();
    const result = fx(r, ["theme", "schema", "--json"]);
    expect(result.status).toBe(2);
    expect(JSON.parse(result.stdout)).toMatchObject({ kind: "theme" });
  });
});

describe("a theme's background", () => {
  test("fx theme check reads a top-level background and names a bad one by its key", () => {
    const r = makeRoot();
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark", background: "#0b3d0b", colors: { foreground: "#f4f0e0" } }));
    const good = fx(r, ["theme", "check", "xmas", "--json"]);
    expect(good.status).toBe(0);
    expect(JSON.parse(good.stdout)).toMatchObject({ outcome: "loads", errors: 0, warnings: 0, problems: [] });

    writeFileSync(join(r.themes, "bad.json"), JSON.stringify({ type: "dark", background: "red" }));
    const bad = fx(r, ["theme", "check", "bad", "--json"]);
    expect(bad.status).toBe(1);
    const check = JSON.parse(bad.stdout);
    expect(check).toMatchObject({ outcome: "broken", errors: 1, warnings: 0 });
    expect(check.problems[0]).toMatchObject({ key: "background", level: "error", value: "red" });
    expect(fx(r, ["theme", "check", "bad"]).stdout).toContain('  error    background "red" is not a color');
  });

  test("fx theme show names the background the theme sets, or null", () => {
    const r = makeRoot({ theme: "xmas" });
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark", background: "#0B3D0B" }));
    const show = JSON.parse(fx(r, ["theme", "show", "--json"], { COLORFGBG: "15;0" }).stdout);
    expect(show).toMatchObject({ shown: "xmas", mode: "dark", background: "#0b3d0b" });
    // The background shares the mode's line, so every value starts in the same column.
    expect(fx(r, ["theme", "show"], { COLORFGBG: "15;0" }).stdout).toBe(
      "theme     xmas, from settings.json\nshows     xmas, ~/.fx/themes/xmas.json\nmode      dark, with background #0b3d0b\nterminal  dark, from COLORFGBG\n",
    );

    for (const theme of ["fx", "geist", "light"]) {
      const plain = JSON.parse(fx(r, ["theme", "show", "--json"], { FX_THEME: theme, COLORFGBG: "15;0" }).stdout);
      expect(plain).toHaveProperty("background", null);
      expect(fx(r, ["theme", "show"], { FX_THEME: theme, COLORFGBG: "15;0" }).stdout).not.toContain("background");
    }
  });

  test("a file for one mode that sets a background shows in a terminal of the other mode, in its own mode", () => {
    const r = makeRoot({ theme: "xmas" });
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark", background: "#0b3d0b" }));
    const show = JSON.parse(fx(r, ["theme", "show", "--json"], { COLORFGBG: "0;15" }).stdout);
    expect(show).toMatchObject({ shown: "xmas", mode: "dark", terminal_mode: "light", background: "#0b3d0b", problems: [] });
    const list = JSON.parse(fx(r, ["theme", "list", "--json"], { COLORFGBG: "0;15" }).stdout);
    expect(list.themes.find((t: { name: string }) => t.name === "xmas").current).toBe(true);

    // Without a background it still gives way to fx's own colors.
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark" }));
    expect(JSON.parse(fx(r, ["theme", "show", "--json"], { COLORFGBG: "0;15" }).stdout)).toMatchObject({ shown: "fx", background: null });

    // A pair still picks the file for the terminal's mode.
    writeFileSync(join(r.themes, "holly-dark.json"), JSON.stringify({ type: "dark", background: "#0b3d0b" }));
    writeFileSync(join(r.themes, "holly-light.json"), JSON.stringify({ type: "light", background: "#f4f0e0" }));
    const pair = JSON.parse(fx(r, ["theme", "show", "--json"], { FX_THEME: "holly-dark", COLORFGBG: "0;15" }).stdout);
    expect(pair).toMatchObject({ file: "~/.fx/themes/holly-light.json", mode: "light", background: "#f4f0e0" });
  });

  test("fx theme schema describes the background as one color", () => {
    const r = makeRoot();
    const schema = JSON.parse(fx(r, ["theme", "schema"]).stdout);
    expect(schema.properties.background).toMatchObject({ $ref: "#/$defs/color" });
    expect(schema.properties.background.description.length).toBeGreaterThan(0);
  });
});

/** settings.json and every backup the settings store keeps, by its sequence
 * number: a backup's name also holds its time and a random part. */
function savedFiles(r: Root): Record<string, string> {
  const fxDir = join(r.home, ".fx");
  const files: Record<string, string> = { "settings.json": readFileSync(join(fxDir, "settings.json"), "utf8") };
  const backups = join(fxDir, "backups");
  let names: string[] = [];
  try {
    names = readdirSync(backups);
  } catch {
    // No save has made a backup yet.
  }
  for (const name of names) {
    const sequence = /^settings\.json\.backup\.\d+-(\d+)-[0-9a-f]+$/.exec(name)?.[1];
    expect(sequence).toBeDefined();
    files[`backups/settings.json.backup.${sequence}`] = readFileSync(join(backups, name), "utf8");
  }
  return files;
}

/** Two profiles with the same settings and theme files, run in one folder. */
function twoRoots(settings: (workspace: string) => Record<string, unknown>, themeFiles: Record<string, unknown> = {}): [Root, Root] {
  const first = makeRoot();
  const second = makeRoot();
  second.workspace = first.workspace;
  for (const r of [first, second]) {
    writeFileSync(join(r.home, ".fx", "settings.json"), JSON.stringify(settings(first.workspace)));
    for (const [name, body] of Object.entries(themeFiles)) {
      writeFileSync(join(r.themes, name), typeof body === "string" ? body : JSON.stringify(body));
    }
  }
  return [first, second];
}

describe("fx theme set", () => {
  test("saves a theme as fx config set theme does, in the same bytes, and prints one line", () => {
    for (const json of [[], ["--json"]]) {
      // A workspace's own theme is legacy, so the save removes it.
      const [themeRoot, configRoot] = twoRoots((workspace) => ({ fast_mode: true, workspaces: { [workspace]: { theme: "dark" } } }));
      const viaTheme = fx(themeRoot, ["theme", "set", "geist", ...json]);
      const viaConfig = fx(configRoot, ["config", "set", "theme", "geist", ...json]);
      expect(viaTheme).toEqual(viaConfig);
      expect(viaTheme.status).toBe(0);
      expect(viaTheme.stderr).toBe("");
      if (json.length === 0) {
        expect(viaTheme.stdout).toBe("theme set to geist in ~/.fx/settings.json.\n");
      } else {
        expect(viaTheme.stdout.trimEnd().split("\n")).toHaveLength(1);
        expect(JSON.parse(viaTheme.stdout)).toMatchObject({ action: "set", key: "theme", value: "geist", changed: true, file: "~/.fx/settings.json" });
      }
      expect(savedFiles(themeRoot)).toEqual(savedFiles(configRoot));
      expect(JSON.parse(savedFiles(themeRoot)["settings.json"])).toEqual({ fast_mode: true, theme: "geist", workspaces: {} });
      expect(Object.keys(savedFiles(themeRoot)).some((name) => name.startsWith("backups/settings.json.backup."))).toBe(true);
    }
  });

  test("takes fx's own values and a file theme, as fx config set theme does", () => {
    const [themeRoot, configRoot] = twoRoots(() => ({}), { "mine.json": { type: "dark", colors: { hint: "#E0A040" } } });
    for (const [value, saved] of [["OFF", "off"], ["light", "light"], ["mine", "mine"]]) {
      const viaTheme = fx(themeRoot, ["theme", "set", value]);
      expect(viaTheme).toEqual(fx(configRoot, ["config", "set", "theme", value]));
      expect(viaTheme).toMatchObject({ status: 0, stdout: `theme set to ${saved} in ~/.fx/settings.json.\n`, stderr: "" });
    }
    const again = fx(themeRoot, ["theme", "set", "mine"]);
    expect(again).toMatchObject({ status: 0, stdout: "theme is already mine.\n", stderr: "" });
    expect(savedFiles(themeRoot)).toEqual(savedFiles(configRoot));
  });

  test("refuses a theme that is missing or does not load, names the key, and changes nothing", () => {
    const [themeRoot, configRoot] = twoRoots(() => ({ theme: "geist" }), {
      "half.json": '{ "type": "dark", "colors": ',
      "pz-dark.json": { type: "dark" },
      "pz-light.json": { type: "light", colors: { divider: "red" } },
    });
    const before = savedFiles(themeRoot);
    for (const value of ["nope", "half", "pz-light", "bad/name"]) {
      const viaTheme = fx(themeRoot, ["theme", "set", value]);
      const viaConfig = fx(configRoot, ["config", "set", "theme", value]);
      expect(viaTheme.status).toBe(2);
      expect(viaTheme.status).toBe(viaConfig.status!);
      expect(viaTheme.stdout).toBe("");
      expect(viaConfig.stderr).toStartWith("fx config: invalid value for theme: ");
      expect(viaTheme.stderr).toBe(viaConfig.stderr.replace(/^fx config: /, "fx theme: "));

      const jsonTheme = fx(themeRoot, ["theme", "set", value, "--json"]);
      const jsonConfig = fx(configRoot, ["config", "set", "theme", value, "--json"]);
      expect([jsonTheme.status, jsonTheme.stderr]).toEqual([2, ""]);
      expect(JSON.parse(jsonTheme.stdout)).toEqual({ ...JSON.parse(jsonConfig.stdout), kind: "theme" });
      expect(JSON.parse(jsonTheme.stdout)).toMatchObject({ code: "InvalidConfigValue" });
    }
    expect(fx(themeRoot, ["theme", "set", "nope"]).stderr).toBe(
      "fx theme: invalid value for theme: nope (use off, fx, light, dark, geist, breadbin, dotmatrix, beige, or pz-dark)\n",
    );
    expect(fx(themeRoot, ["theme", "set", "pz-light"]).stderr).toContain('~/.fx/themes/pz-light.json is not a theme fx can read (colors.divider "red" is not a color');
    expect(savedFiles(themeRoot)).toEqual(before);
    expect(savedFiles(configRoot)).toEqual(before);
  });

  test("saves a theme with ignored keys or a broken sibling, and says so as fx config set theme does", () => {
    const [themeRoot, configRoot] = twoRoots(() => ({}), {
      "xmas.json": { type: "dark", colors: { statusLine: "#ff0000", accentColor: "#ff0000" } },
      "pz-dark.json": { type: "dark" },
      "pz-light.json": { type: "light", colors: { divider: "red" } },
    });
    const xmas = fx(themeRoot, ["theme", "set", "xmas"]);
    expect(xmas).toEqual({
      status: 0,
      stdout: "theme set to xmas in ~/.fx/settings.json.\n",
      stderr: "fx theme: xmas loads, but fx ignores 2 of its keys · fx theme check xmas names them\n",
    });
    const pz = fx(themeRoot, ["theme", "set", "pz-dark"]);
    expect(pz.status).toBe(0);
    expect(pz.stderr).toBe(
      "fx theme: pz-dark is saved, but ~/.fx/themes/pz-light.json does not load, so a terminal in its mode shows fx's own colors · fx theme check pz-dark says where\n",
    );
    for (const value of ["xmas", "pz-dark"]) fx(configRoot, ["config", "set", "theme", value]);
    expect(savedFiles(themeRoot)).toEqual(savedFiles(configRoot));
  });

  test("with FX_THEME set, says what fx config set theme says", () => {
    const [themeRoot, configRoot] = twoRoots(() => ({}));
    const viaTheme = fx(themeRoot, ["theme", "set", "geist"], { FX_THEME: "dark" });
    expect(viaTheme).toEqual(fx(configRoot, ["config", "set", "theme", "geist"], { FX_THEME: "dark" }));
    expect(viaTheme.status).toBe(0);
    expect(savedFiles(themeRoot)).toEqual(savedFiles(configRoot));
  });

  test("takes a name that starts with a dash, as fx config set theme takes the value", () => {
    const [themeRoot, configRoot] = twoRoots(() => ({}), { "-dark.json": { type: "dark" } });
    const viaTheme = fx(themeRoot, ["theme", "set", "-dark"]);
    expect(viaTheme).toEqual(fx(configRoot, ["config", "set", "theme", "-dark"]));
    expect(viaTheme).toEqual({ status: 0, stdout: "theme set to -dark in ~/.fx/settings.json.\n", stderr: "" });
    expect(savedFiles(themeRoot)).toEqual(savedFiles(configRoot));
    const json = fx(themeRoot, ["theme", "set", "--json", "-dark"]);
    expect(json.status).toBe(0);
    expect(JSON.parse(json.stdout)).toMatchObject({ key: "theme", value: "-dark", changed: false });

    // A dash word where no name goes is a wrong word, as in fx config; a long
    // flag is still read as a flag.
    for (const args of [["theme", "-dark"], ["theme", "set", "-dark", "-x"], ["theme", "show", "-dark"]]) {
      const wrong = fx(themeRoot, args);
      expect([wrong.status, wrong.stdout]).toEqual([2, ""]);
      expect(wrong.stderr).toBe("usage: fx theme [list|show|check <name|path>|set <name>|schema] [--json]\n");
      const json = fx(themeRoot, [...args, "--json"]);
      expect([json.status, json.stderr]).toEqual([2, ""]);
      expect(JSON.parse(json.stdout)).toMatchObject({ kind: "theme", code: "InvalidThemeArgs" });
    }
    expect(fx(themeRoot, ["theme", "set", "--dark"]).stderr).toStartWith("fx theme: unknown flag --dark\n");
    expect(fx(themeRoot, ["theme", "set", "-h"]).stdout).toStartWith("fx theme\n");
    expect(JSON.parse(savedFiles(themeRoot)["settings.json"])).toEqual({ theme: "-dark" });
  });

  test("takes exactly one name and no scope flag, and help names it", () => {
    const r = makeRoot({ theme: "geist" });
    const before = savedFiles(r);
    for (const args of [["theme", "set"], ["theme", "set", "geist", "dark"], ["theme", "set", ""]]) {
      const plain = fx(r, args);
      expect(plain.status).toBe(2);
      expect(plain.stdout).toBe("");
      expect(plain.stderr).toContain("usage: fx theme [list|show|check <name|path>|set <name>|schema] [--json]");
      const json = fx(r, [...args, "--json"]);
      expect([json.status, json.stderr]).toEqual([2, ""]);
      expect(JSON.parse(json.stdout)).toMatchObject({ kind: "theme", code: "InvalidThemeArgs" });
    }
    const scoped = fx(r, ["theme", "set", "dark", "--workspace"]);
    expect(scoped.status).toBe(2);
    expect(scoped.stderr).toContain("unknown flag --workspace");
    expect(savedFiles(r)).toEqual(before);

    const help = fx(r, ["theme", "--help"]);
    expect(help.status).toBe(0);
    expect(help.stdout).toMatch(/^ +set <name> +Save a theme in ~\/\.fx\/settings\.json/m);
    expect(help.stdout).toContain("Choose one with /theme or fx theme set <name>");
    expect(help.stdout).not.toContain("fx config set theme <name>");
  });
});
