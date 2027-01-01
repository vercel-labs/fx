import { expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { createServer, type Socket } from "node:net";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome } from "../../../evals/eval-helpers";
import { waitForCondition } from "../../../e2e/fixtures/shared-helpers";
import { TmuxSession, tmuxAvailable } from "../../../e2e/tmux-helpers";
import { artifacts, binary, shellQuote } from "../lib/context";
import { runTlc, TLA_ROOT } from "../lib/tlc";

test.skipIf(!tmuxAvailable())("Herdr startup reports stay in order while the composer opens", async () => {
  const home = createIsolatedTestHome();
  const path = join(home, "herdr.sock");
  const sockets = new Set<Socket>();
  const methods: string[] = [];
  const ids: number[] = [];
  let release: (() => void) | undefined;
  const server = createServer((socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    let line = "";
    socket.on("data", (chunk) => {
      line += chunk;
      if (!line.endsWith("\n")) return;
      const { id, method } = JSON.parse(line);
      methods.push(method);
      ids.push(Number(id));
      const reply = () => socket.end(JSON.stringify({ id, result: {} }) + "\n");
      if (ids.length === 1) release = reply;
      else reply();
    });
  });
  let session: TmuxSession | undefined;
  try {
    await new Promise<void>((resolve, reject) => server.once("error", reject).listen(path, resolve));
    session = await TmuxSession.create({
      cmd: shellQuote(binary), cwd: home, startupWaitMs: 0,
      env: { HOME: home, FX_SOUND: "0", FX_HERDR: "1", HERDR_SOCKET_PATH: path, HERDR_PANE_ID: "w1:p1" },
    });
    await session.waitForComposer();
    expect(await waitForCondition(() => release !== undefined, 5000)).toBe(true);
    expect(ids).toEqual([1]);
    release!();
    expect(await waitForCondition(() => ids.length >= 4, 5000)).toBe(true);
    expect(methods).toEqual(["pane.report_agent_session", "pane.report_agent", "pane.rename", "agent.rename"]);
    await session.sendText("/quit");
    await session.waitForSessionEnd();
    expect(await waitForCondition(() => ids.length >= 7, 5000)).toBe(true);
    expect(methods.slice(4)).toEqual(["agent.rename", "pane.clear_agent_authority", "pane.rename"]);
  } finally {
    await session?.kill();
    for (const socket of sockets) socket.destroy();
    await new Promise<void>((resolve) => server.close(() => resolve()));
    cleanupIsolatedTestHome(home);
  }
  // Walk the observed send ids in order. A missing next send is a TLC deadlock.
  writeFileSync(join(artifacts, "Observed.tla"), `---- MODULE Observed ----
EXTENDS Reporter
Ids == <<${ids.join(",")}>>
Step == IF issued < Limit THEN Post
        ELSE IF pending # <<>> /\\ sending = 0 THEN Start /\\ sending' = Ids[last+1]
        ELSE IF sending # 0 THEN Finish
        ELSE Close \\/ CloseSocket \\/ (Release /\\ last' = Ids[issued+1]) \\/ (phase = "released" /\\ UNCHANGED vars)
====\n`);
  writeFileSync(join(artifacts, "trace.cfg"), `INIT Init\nNEXT Step\nCONSTANTS Mode = "fifo" Capacity = 8 Limit = 4 Slow = FALSE\nINVARIANTS Ordered Bounded ClosedBeforeRelease\n`);
  const result = await runTlc(artifacts, "Observed", "trace.cfg", ["Reporter.tla"], join(TLA_ROOT, "herdr"));
  expect(result.exitCode, result.output).toBe(0);
}, 30_000);
