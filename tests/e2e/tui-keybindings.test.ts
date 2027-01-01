import { afterEach, describe, expect, test } from "bun:test";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  HAS_API_KEY,
} from "../evals/eval-helpers";
import {
  lastComposerLine,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const LIVE_SKIP = !tmuxAvailable() || !HAS_API_KEY;
const TIMEOUT = 30_000;

let session: TmuxSession | null = null;
let testHome: string | null = null;

afterEach(async () => {
  if (session) { await session.kill(); session = null; }
  if (testHome) { cleanupIsolatedTestHome(testHome); testHome = null; }
});

describe.skipIf(LIVE_SKIP)("tui: key bindings", () => {
  test(
    "Ctrl+C twice exits the app",
    async () => {
      testHome = createIsolatedTestHome();
      session = await TmuxSession.create({ env: { HOME: testHome } });
      await session.waitForComposer(10_000);

      await session.sendKeys("C-c");
      await session.waitForText(/ctrl\+c/i, 5_000);
      await session.sendKeys("C-c");

      const exited = await session.waitForSessionEnd(5_000);
      expect(exited).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "Ctrl+C once during idle shows exit hint",
    async () => {
      testHome = createIsolatedTestHome();
      session = await TmuxSession.create({ env: { HOME: testHome } });
      await session.waitForComposer(10_000);

      await session.sendKeys("C-c");
      const pane = await session.waitForText(/ctrl\+c/i, 5_000);
      expect(pane.toLowerCase()).toContain("ctrl+c");
    },
    TIMEOUT,
  );

  test(
    "Up arrow recalls previous input after clearing",
    async () => {
      testHome = createIsolatedTestHome();
      session = await TmuxSession.create({ env: { HOME: testHome } });
      await session.waitForComposer(10_000);

      await session.sendKeys("-l 'test-history-recall'");
      await session.waitForPane(
        (pane) => lastComposerLine(pane) === "┃ test-history-recall",
        5_000,
      );
      await session.sendKeys("Enter");
      await session.waitForComposer(5_000);

      await session.sendKeys("Up");
      const pane = await session.waitForPane(
        (pane) => lastComposerLine(pane) === "┃ test-history-recall",
        5_000,
      );
      expect(lastComposerLine(pane)).toBe("┃ test-history-recall");
    },
    TIMEOUT,
  );
});
