import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { assert, assertEqual, assertIncludes, runFxWorkload, runWorkload } from "./lib/harness";

await runWorkload("cli-config-errors", async (ctx) => {
  const root = ctx.createRoot("cli-config-errors", { theme: "custom-dark" });
  const env: Record<string, string | undefined> = {
    HOME: root.home,
    FX_DISABLE_KEYCHAIN: "1",
    FX_SOUND: "0",
    NO_COLOR: "1",
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
  };

  // 1. Themes: shipped list, custom theme file, and broken JSON error path.
  const themesDir = join(root.home, ".fx", "themes");
  mkdirSync(themesDir, { recursive: true, mode: 0o700 });
  writeFileSync(
    join(themesDir, "custom-dark.json"),
    JSON.stringify({ type: "dark", colors: { hint: "#00aa88" } }) + "\n",
  );
  writeFileSync(join(themesDir, "broken.json"), "{ invalid json");

  const themeJson = await runFxWorkload(ctx.bin, ["theme", "ls", "--json"], {
    cwd: root.workspace,
    env,
    timeoutMs: 20_000,
  });
  assertEqual(themeJson.code, 0, `theme ls --json exit (stderr: ${themeJson.stderr})`);
  const parsedThemes = JSON.parse(themeJson.stdout) as {
    kind: string;
    themes: Array<{ name: string; current?: boolean; problem?: string | null }>;
  };
  assertEqual(parsedThemes.kind, "theme_list", "theme_list kind");
  const customTheme = parsedThemes.themes.find((t) => t.name === "custom-dark");
  assert(customTheme?.current === true, "custom-dark marked current");
  const brokenTheme = parsedThemes.themes.find((t) => t.name === "broken");
  assert(typeof brokenTheme?.problem === "string" && brokenTheme.problem.length > 0, "broken theme problem");

  const themeText = await runFxWorkload(ctx.bin, ["theme"], {
    cwd: root.workspace,
    env,
    timeoutMs: 20_000,
  });
  assertEqual(themeText.code, 0, `theme text exit (stderr: ${themeText.stderr})`);
  assertIncludes(themeText.stdout, "custom-dark", "theme text includes custom-dark");

  // 2. Permissions CLI and shell completion surfaces.
  const permsEmpty = await runFxWorkload(ctx.bin, ["permissions", "--json"], {
    cwd: root.workspace,
    env,
    timeoutMs: 20_000,
  });
  assertEqual(permsEmpty.code, 0, `permissions --json exit (stderr: ${permsEmpty.stderr})`);

  const completionBash = await runFxWorkload(ctx.bin, ["completion", "bash"], {
    cwd: root.workspace,
    env,
    timeoutMs: 20_000,
  });
  assertEqual(completionBash.code, 0, `completion bash exit (stderr: ${completionBash.stderr})`);
  assert(completionBash.stdout.trim().length > 50, "completion bash output");

  // 3. Cold CLI error paths (exercises compact-error-names + cold rodata strings).
  const badFlag = await runFxWorkload(ctx.bin, ["--pgso-nonexistent-flag"], {
    cwd: root.workspace,
    env,
    timeoutMs: 20_000,
  });
  assert(badFlag.code !== 0, "unknown flag exits non-zero");

  const missingSession = await runFxWorkload(ctx.bin, ["session", "recover", "nonexistent-session-id"], {
    cwd: root.workspace,
    env,
    timeoutMs: 20_000,
  });
  assert(missingSession.code !== 0, "missing session recover exits non-zero");

  // 4. Deterministic replay error handling on malformed tape (exercises cold replay decoder error path).
  const badTape = join(root.workspace, "bad.fxtape");
  writeFileSync(badTape, "NOT_A_VALID_FXTAPE_HEADER\n");
  const replayBad = await runFxWorkload(ctx.bin, ["replay", badTape, "--json"], {
    cwd: root.workspace,
    env,
    timeoutMs: 20_000,
  });
  assert(replayBad.code !== 0, "invalid tape replay exits non-zero");

  // 5. Subcommand help surfaces (cold help rodata).
  for (const sub of [["ask", "--help"], ["sessions", "--help"], ["acp", "--help"], ["mcp", "--help"]]) {
    const res = await runFxWorkload(ctx.bin, sub, {
      cwd: root.workspace,
      env,
      timeoutMs: 20_000,
    });
    assertEqual(res.code, 0, `${sub.join(" ")} exit (stderr: ${res.stderr})`);
    assert(res.stdout.trim().length > 20, `${sub.join(" ")} produced help text`);
  }
});
