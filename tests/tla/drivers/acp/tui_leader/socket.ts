// What the TUI leader drivers read of a TUI-led session: its lock files and the leader
// record in them, and JSON-RPC lines on the leader socket the record names.
import { createConnection } from "node:net";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { basename, dirname, join } from "node:path";

export type Lock = { path: string; bytes: string };
export type LeaderRecord = { socket: string; pid: number };
export type Message = { id?: number; method?: string; params?: any; result?: any; error?: any };

/// Every session lock under the profile at `home`.
export function locks(home: string): Lock[] {
  const root = join(home, ".fx", "sessions");
  if (!existsSync(root)) return [];
  return readdirSync(root, { recursive: true })
    .map(String)
    .filter((path) => basename(path) === "lock")
    .map((path) => ({ path: join(root, path), bytes: readFileSync(join(root, path), "utf8") }));
}

/// The first lock that a live holder has written.
export function heldLock(home: string): Lock | undefined {
  return locks(home).find((lock) => lock.bytes.trim().length > 0);
}

/// The id of the session whose lock `lock` is.
export function lockSession(lock: Lock): string {
  return basename(dirname(lock.path));
}

/// The leader record a lock holds, or null for a PID-only lock or an empty one.
export function recordOf(bytes: string): LeaderRecord | null {
  try {
    const value = JSON.parse(bytes.trim());
    if (typeof value.socket === "string" && typeof value.pid === "number") return value as LeaderRecord;
  } catch {
    // A PID-only lock is not a record.
  }
  return null;
}

/// Sends the lines to a socket and collects the replies. It ends `waitMs` after the
/// connect, or as soon as `done` accepts the replies so far.
export function talk(path: string, lines: string[], waitMs: number, done: (replies: string[]) => boolean = () => false): Promise<string[]> {
  return new Promise((resolve) => {
    const replies: string[] = [];
    let buffer = "";
    const socket = createConnection({ path });
    const finish = () => {
      clearTimeout(timer);
      socket.destroy();
      resolve(replies);
    };
    const timer = setTimeout(finish, waitMs);
    socket.setEncoding("utf8");
    socket.on("connect", () => {
      for (const line of lines) socket.write(`${line}\n`);
    });
    socket.on("data", (chunk: string) => {
      buffer += chunk;
      let end = buffer.indexOf("\n");
      while (end !== -1) {
        replies.push(buffer.slice(0, end));
        buffer = buffer.slice(end + 1);
        end = buffer.indexOf("\n");
      }
      if (done(replies)) finish();
    });
    socket.on("error", finish);
  });
}

/// The replies that parse as JSON.
export function parseAll(lines: string[]): Message[] {
  const out: Message[] = [];
  for (const line of lines) {
    try {
      out.push(JSON.parse(line) as Message);
    } catch {
      // A reply that is not JSON is not an answer.
    }
  }
  return out;
}
