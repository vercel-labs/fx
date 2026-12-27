import { expect } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

/// A herdr socket that answers every request and keeps the pane states fx
/// reports, with the environment that points fx at it.
export async function startFakeHerdr() {
  const socketRoot = mkdtempSync(join(tmpdir(), "fx-herdr-"));
  const socketPath = join(socketRoot, "herdr.sock");
  const reports: string[] = [];
  const sockets = new Set<Socket>();
  const server = createServer((socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    let input = "";
    socket.on("data", (chunk) => {
      input += chunk.toString();
      const newline = input.indexOf("\n");
      if (newline < 0) return;
      const request = JSON.parse(input.slice(0, newline));
      if (request.method === "pane.report_agent") {
        expect(request.params.source).toBe("custom:fx");
        expect(request.params.agent).toBe("fx");
        expect(request.params.pane_id).toBe("w1:p1");
        reports.push(request.params.state);
      }
      socket.end(`${JSON.stringify({ id: request.id, result: {} })}\n`);
    });
  });
  try {
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(socketPath, resolve);
    });
  } catch (err) {
    rmSync(socketRoot, { recursive: true, force: true });
    throw err;
  }
  return {
    reports,
    env: { FX_HERDR: "1", HERDR_SOCKET_PATH: socketPath, HERDR_PANE_ID: "w1:p1" },
    waitForReports: async (expected: string[]) => {
      const deadline = Date.now() + 5_000;
      while (reports.length < expected.length && Date.now() < deadline) await Bun.sleep(25);
      expect(reports).toEqual(expected);
    },
    close: async () => {
      for (const socket of sockets) socket.destroy();
      await new Promise<void>((resolve) => server.close(() => resolve()));
      rmSync(socketRoot, { recursive: true, force: true });
    },
  };
}
