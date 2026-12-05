// The fake Google server's own contract: its stop ends a token reply the
// driver still holds, so a case that fails before it releases the hold does
// not leave the handler parked.
import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { startFakeGoogleWorld } from "./fake-google";

test("the fake Google server's stop ends a token reply onTokenRequest still holds", async () => {
  const reached = Promise.withResolvers<void>();
  const home = mkdtempSync(join(tmpdir(), "fx-held-fake-google-"));
  let world: ReturnType<typeof startFakeGoogleWorld> | undefined;
  let stopped = false;
  try {
    world = startFakeGoogleWorld({
      home,
      onTokenRequest: async () => {
        reached.resolve();
        return await new Promise<never>(() => {});
      },
    });
    const call = fetch(`${world.baseUrl}/held/token`, { method: "POST", body: "grant_type=refresh_token&refresh_token=held" }).then(
      (response) => ({ status: response.status }),
      (error: Error) => ({ error: error.name }),
    );
    await reached.promise;
    expect(world.heldReplyCount()).toBe(1);
    world.stop();
    stopped = true;
    expect(world.heldReplyCount()).toBe(0);
    const outcome = await call;
    expect(outcome).not.toHaveProperty("status");
    expect(outcome).toHaveProperty("error");
  } finally {
    if (!stopped) world?.stop();
    rmSync(home, { recursive: true, force: true });
  }
});

// A world whose server fails to start leaves nothing running: its file
// watcher opens only after the server. A child process starts the world with
// Bun.serve made to throw: a watcher still open keeps it from exiting by
// itself, so the test runs out of time, and the cleanup after it kills the
// child and removes its home.
const children: Array<{ kill(): void }> = [];
const homes: string[] = [];
afterEach(() => {
  for (const child of children.splice(0)) child.kill();
  for (const home of homes.splice(0)) rmSync(home, { recursive: true, force: true });
});

test("a fake Google world whose server fails to start leaves no watcher open", async () => {
  const home = mkdtempSync(join(tmpdir(), "fx-fake-google-start-"));
  homes.push(home);
  mkdirSync(join(home, ".fx"));
  const script = `
    import { startFakeGoogleWorld } from ${JSON.stringify(join(import.meta.dir, "fake-google.ts"))};
    Bun.serve = () => {
      throw new Error("planted: the server fails to start");
    };
    try {
      startFakeGoogleWorld({ home: ${JSON.stringify(home)} });
      console.log("started");
    } catch {
      console.log("threw");
    }
  `;
  const child = Bun.spawn([process.execPath, "-e", script], { stdout: "pipe", stderr: "inherit" });
  children.push(child);
  const exitCode = await child.exited;
  expect({ out: (await new Response(child.stdout).text()).trim(), exit: child.signalCode ?? exitCode }).toEqual({ out: "threw", exit: 0 });
}, 15_000);
