// The fake Google server's own contract: its stop ends a token reply the
// driver still holds, so a case that fails before it releases the hold does
// not leave the handler parked.
import { expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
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
