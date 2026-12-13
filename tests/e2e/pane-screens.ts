import type { TmuxSession } from "./tmux-helpers";

/// What a pane holds on each of its screens. While a full-screen view such
/// as an approval screen holds the alternate screen, the main screen's rows
/// stay behind it as they were, and `captureFullScrollback` returns the main
/// screen's history with the alternate screen's rows: the main screen's own
/// rows are in neither part.
export type PaneScreens = {
  /// The main screen's history, one line per row.
  history: string;
  /// The main screen's rows: on the pane, or behind the alternate screen.
  main: string;
  /// The alternate screen's rows, or null when the main screen is shown.
  alternate: string | null;
};

/// Reads every screen of `session`'s pane in one tmux call, so no frame lands
/// between the reads. `escapes` keeps the SGR sequences, as
/// `captureFullScrollbackEscapes` does.
export function capturePaneScreens(session: TmuxSession, escapes = false): PaneScreens {
  const capture = ["capture-pane", "-p", ...(escapes ? ["-e"] : []), "-t", session.name];
  const out = session.run(
    [
      "display-message", "-p", "-t", session.name, "#{alternate_on} #{history_size} #{pane_height}",
      ";", ...capture, "-S", "-",
      // `-a` reads the main screen's rows that the alternate screen covers;
      // `-q` prints an empty line instead of an error when none does.
      ";", ...capture, "-q", "-a",
    ],
    { encoding: "utf-8", stdio: "pipe", maxBuffer: 64 * 1024 * 1024 },
  );
  const lines = out.split("\n");
  const [alternateOn, historySize, paneHeight] = lines[0]!.split(" ").map(Number);
  if (![alternateOn, historySize, paneHeight].every(Number.isSafeInteger)) {
    throw new Error(`unreadable pane state ${JSON.stringify(lines[0])}`);
  }
  const shown = lines.slice(1, 1 + historySize! + paneHeight!);
  const history = shown.slice(0, historySize).join("\n");
  const visible = shown.slice(historySize).join("\n");
  if (alternateOn !== 1) return { history, main: visible, alternate: null };
  const behind = lines.slice(1 + historySize! + paneHeight!, 1 + historySize! + 2 * paneHeight!).join("\n");
  return { history, main: behind, alternate: visible };
}

/// The main screen: its history and its rows, also while the alternate
/// screen covers them.
export function mainScreenText(screens: PaneScreens): string {
  return `${screens.history}\n${screens.main}`;
}

/// Every screen, for a check that text shows nowhere.
export function everyScreenText(screens: PaneScreens): string {
  return [screens.history, screens.main, screens.alternate ?? ""].join("\n");
}
