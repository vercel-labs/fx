import { chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

let cachedBypass: boolean | null = null;

function probeFileModeBypass(): boolean {
  if (process.platform === "win32") return true;
  const probe = mkdtempSync(join(tmpdir(), "fx-e2e-mode-probe-"));
  const roDir = join(probe, "ro-dir");
  const roFile = join(probe, "ro-file");
  const noReadFile = join(probe, "no-read-file");
  const noReadDir = join(probe, "no-read-dir");
  try {
    mkdirSync(roDir, { mode: 0o700 });
    chmodSync(roDir, 0o500);
    try {
      writeFileSync(join(roDir, "write-probe"), "x");
      return true;
    } catch {
      // Expected when write mode bits on directories are enforced.
    }

    writeFileSync(roFile, "x", { mode: 0o600 });
    chmodSync(roFile, 0o400);
    try {
      writeFileSync(roFile, "y");
      return true;
    } catch {
      // Expected when write mode bits on files are enforced.
    }

    writeFileSync(noReadFile, "x", { mode: 0o600 });
    chmodSync(noReadFile, 0o000);
    try {
      readFileSync(noReadFile);
      return true;
    } catch {
      // Expected when read mode bits on files are enforced.
    }

    mkdirSync(noReadDir, { mode: 0o700 });
    chmodSync(noReadDir, 0o000);
    try {
      readdirSync(noReadDir);
      return true;
    } catch {
      // Expected when read/search mode bits on directories are enforced.
    }

    return false;
  } finally {
    try { chmodSync(roDir, 0o700); } catch {}
    try { chmodSync(roFile, 0o600); } catch {}
    try { chmodSync(noReadFile, 0o600); } catch {}
    try { chmodSync(noReadDir, 0o700); } catch {}
    try { chmodSync(probe, 0o700); } catch {}
    rmSync(probe, { recursive: true, force: true });
  }
}

/// Whether this process can bypass POSIX file mode bits (writing into a 0500
/// folder or 0400 file, or reading/listing a 0000 file or folder), as root or
/// a container holding CAP_DAC_OVERRIDE / CAP_DAC_READ_SEARCH can. Cached once
/// per process.
export function ignoresFileModes(): boolean {
  if (cachedBypass === null) cachedBypass = probeFileModeBypass();
  return cachedBypass;
}
