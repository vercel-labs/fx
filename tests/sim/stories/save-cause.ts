// Manual /compact whose blob write fails before the session log is touched must
// name the concrete save error, leave the session log and blobs untouched, and
// keep the live session usable once the directory becomes writable again.
//
//   manual /compact with blobs/ read-only
//   ├── names concrete save error (not generic failure or "could not confirm")   SAVE-3
//   ├── leaves blobs/ empty/unchanged and log.jsonl byte-identical               SAVE-3
//   └── after restoring blobs/, a second /compact succeeds in the same session   SAVE-3
import type { Story } from "../run";

const MODEL = "google/gemini-sim-save";
const quote = (s: string) => `'${s.replaceAll("'", `'\\''`)}'`;

type SimFx = Parameters<Story["run"]>[0];

async function fileDigest(fx: SimFx, path: string): Promise<{ size: number; hash: string }> {
  const cmd = `f=${quote(path)}; s=$(wc -c < "$f" | tr -d ' '); h=$(if command -v sha256sum >/dev/null 2>&1; then sha256sum "$f"; else shasum -a 256 "$f"; fi | awk '{print $1}'); printf '%s %s' "$s" "$h"`;
  const { out, code } = await fx.box.run(cmd);
  if (code !== 0) throw new Error(`could not hash ${path}: ${out}`);
  const [sizeText, hash] = out.trim().split(" ");
  const size = Number(sizeText);
  if (!Number.isFinite(size) || !hash) throw new Error(`unexpected digest for ${path}: ${out}`);
  return { size, hash };
}

async function listEntries(fx: SimFx, dir: string): Promise<string[]> {
  const { out, code } = await fx.box.run(`ls -1A ${quote(dir)} 2>/dev/null | LC_ALL=C sort`);
  if (code !== 0) throw new Error(`could not list ${dir}: ${out}`);
  return out.split("\n").map((line) => line.trim()).filter(Boolean);
}

export default [
  {
    name: "SAVE-3: manual /compact names the save error and leaves the session usable",
    // Plain non-server-compacting model so /compact runs local compaction directly without a confirmation card.
    setup: { env: { FX_MODEL: MODEL }, settings: { session_titles: false } },
    async run(fx, check) {
      fx.model.models([MODEL]);
      fx.model.says("FIRST_REPLY_TOKEN");
      fx.model.says("SECOND_REPLY_TOKEN");
      fx.model.says("Summary of turn one.");
      fx.model.says("Summary retry.");

      await fx.open();

      await fx.type("FIRST_TURN_TOKEN");
      check.way("turn 1 finished", await fx.until("trace.prompt_finish", 1, 30));

      await fx.type("SECOND_TURN_TOKEN");
      check.way("turn 2 finished", await fx.until("trace.prompt_finish", 2, 30));
      check.way(
        "both turns were committed to the session log",
        await fx.box.waitFor('[ "$(grep -cF action=EndTurn /box/run/trace 2>/dev/null)" -ge 2 ] 2>/dev/null', 30),
      );

      const found = await fx.box.run(
        'log=$(find /data/fx/sessions/v2 -mindepth 2 -maxdepth 2 -name log.jsonl | LC_ALL=C sort | head -1); [ -n "$log" ] && basename "$(dirname "$log")"',
      );
      const sessionId = found.out.trim();
      if (found.code !== 0 || !/^[A-Za-z0-9._-]+$/.test(sessionId)) {
        throw new Error(`could not locate v2 session directory: code=${found.code} out=${found.out}`);
      }

      const logPath = `/data/fx/sessions/v2/${sessionId}/log.jsonl`;
      const blobsPath = `/data/fx/sessions/v2/${sessionId}/blobs`;
      const mkdirRes = await fx.box.run(`mkdir -p ${quote(blobsPath)}`);
      if (mkdirRes.code !== 0) throw new Error(`could not create blobs dir: ${mkdirRes.out}`);

      const beforeLog = await fileDigest(fx, logPath);
      const beforeBlobs = await listEntries(fx, blobsPath);

      const isRoot = (await fx.box.run("id -u")).out.trim() === "0";
      const mode = isRoot ? "mount" : "chmod";
      const expectedErr = isRoot ? "ReadOnlyFileSystem" : "AccessDenied";
      const expectedMsg = isRoot
        ? "Session could not be saved: the disk is read-only"
        : "Session could not be saved: permission denied";

      let locked = false;
      const unlock = async (strict: boolean) => {
        if (!locked) return;
        const cmd = isRoot ? `umount ${quote(blobsPath)}` : `chmod 755 ${quote(blobsPath)}`;
        const res = await fx.box.run(cmd);
        if (res.code === 0) {
          locked = false;
        } else if (strict) {
          throw new Error(`failed to restore blobs/ via ${mode}: ${res.out}`);
        }
      };

      let sawFailure = false;
      let failureScreen = "";
      let afterFailLog = beforeLog;
      let afterFailBlobs = beforeBlobs;
      try {
        const lockCmd = isRoot
          ? `b=${quote(blobsPath)}; mount --bind "$b" "$b" && (mount -o remount,ro,bind "$b" || { umount "$b"; exit 1; })`
          : `chmod 555 ${quote(blobsPath)}`;
        const lockRes = await fx.box.run(lockCmd);
        if (lockRes.code !== 0) throw new Error(`failed to lock blobs/ via ${mode}: ${lockRes.out}`);
        locked = true;

        await fx.type("/compact");
        // Poll the screen first (real-time wait) so the virtual clock cannot jump past the failure label.
        sawFailure = await fx.shows("Session could not be saved|Compaction failed|could not confirm", 30);
        failureScreen = await fx.screen();
        await fx.until("trace.transaction_failed", 1, 30);
        afterFailLog = await fileDigest(fx, logPath);
        afterFailBlobs = await listEntries(fx, blobsPath);

        await unlock(true);
      } finally {
        await unlock(false);
      }

      const drawnBeforeRetry = await fx.screens();
      const sawExpected = failureScreen.includes(expectedMsg) || drawnBeforeRetry.some((s) => s.includes(expectedMsg));
      const sawGeneric = failureScreen.includes("Compaction failed. Try /compact again.") || drawnBeforeRetry.some((s) => s.includes("Compaction failed. Try /compact again."));
      const sawUncertain = failureScreen.includes("could not confirm") || drawnBeforeRetry.some((s) => s.includes("could not confirm"));

      check.way(`first /compact surfaced a failure while blobs/ was locked (${mode})`, sawFailure);
      check.result(`screen shows "${expectedMsg}" (${mode})`, sawExpected);
      check.result("screen does not show generic failure", !sawGeneric);
      check.result("screen does not falsely report uncertain persistence", !sawUncertain);
      check.result(
        `blobs/ stayed empty and unchanged (${beforeBlobs.length} -> ${afterFailBlobs.length})`,
        beforeBlobs.length === 0 && afterFailBlobs.length === 0,
      );
      check.result(
        `log.jsonl stayed byte-identical (${beforeLog.size} -> ${afterFailLog.size} bytes)`,
        afterFailLog.size === beforeLog.size && afterFailLog.hash === beforeLog.hash,
      );

      await fx.type("/compact");
      const committed = await fx.until("trace.committed", 1, 30);
      const sawCompacted = await fx.shows("Context compacted|Compacted", 30);
      await fx.look();
      const drawn = await fx.screens();
      const afterRecoverLog = await fileDigest(fx, logPath);
      const afterRecoverBlobs = await listEntries(fx, blobsPath);
      const failedEvent = fx.all("trace.transaction_failed")[0];
      const committedEvent = fx.all("trace.committed")[0];

      check.way(
        `trace recorded transaction_failed err=${expectedErr}`,
        fx.count("trace.transaction_failed") === 1 && failedEvent?.data.err === expectedErr,
      );
      check.way(
        "second /compact committed without reopening the session",
        committed && fx.count("trace.committed") === 1 && committedEvent?.data.origin === "manual",
      );
      check.result("second /compact succeeded on screen", sawCompacted);
      check.result(
        `blobs/ populated after recovery (${afterFailBlobs.length} -> ${afterRecoverBlobs.length})`,
        afterRecoverBlobs.length > afterFailBlobs.length,
      );
      check.result(
        `log.jsonl grew after recovery compaction (${beforeLog.size} -> ${afterRecoverLog.size} bytes)`,
        afterRecoverLog.size > beforeLog.size,
      );
      check.screens(drawn, ["FIRST_REPLY_TOKEN", "SECOND_REPLY_TOKEN", expectedMsg, "Context compacted"]);
    },
  },
] satisfies Story[];
