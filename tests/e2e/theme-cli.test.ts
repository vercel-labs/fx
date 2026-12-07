// fx theme through the built binary: the themes fx can show and the one a
// run uses, with no terminal and no network.
import { afterEach, describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdirSync, readdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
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
    expect(word.stderr).toContain("usage: fx theme [list|show|check <name|path>|schema] [--json]");
    const flag = fx(r, ["theme", "show", "--jsno"]);
    expect(flag.status).toBe(2);
    expect(flag.stderr).toContain("unknown flag --jsno (did you mean --json?)");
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
    const byPath = Object.fromEntries(check.files[0].findings.map((f: { path: string }) => [f.path, f]));
    expect(byPath["colors.statusLine"]).toMatchObject({ level: "warning", issue: "unknown_key", suggestion: "statusline" });
    expect(byPath["colors.divider"]).toMatchObject({ level: "error", issue: "not_a_color", value: "red" });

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

  test("fx config set theme and fx doctor point at the keys fx ignores", () => {
    const r = makeRoot();
    writeFileSync(join(r.themes, "xmas.json"), JSON.stringify({ type: "dark", colors: { statusLine: "#ff0000", accentColor: "#ff0000" } }));
    const set = fx(r, ["config", "set", "theme", "xmas"]);
    expect(set.status).toBe(0);
    expect(set.stdout).toBe("theme set to xmas in ~/.fx/settings.json.\n");
    expect(set.stderr).toBe("fx config: xmas loads, but fx ignores 2 of its keys · fx theme check xmas names them\n");

    const doctor = fx(r, ["doctor"]);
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

  test("a theme that names the schema loads with no warning", () => {
    const r = makeRoot();
    writeFileSync(join(r.themes, "named.json"), JSON.stringify({ $schema: "https://fx.sh/schemas/theme.json", type: "dark", colors: { hint: "#00ff00" } }));
    const result = fx(r, ["theme", "check", "named"]);
    expect([result.status, result.stdout]).toEqual([0, "~/.fx/themes/named.json, dark\nnamed loads\n"]);
  });
});
