// The line a test's wrapper shell writes to stderr when SIGTERM ends the
// child it waits for: `Terminated` from dash, and
// `<script>: line <n>: <pid> Terminated[: 15] <command>` from bash, which is
// `/bin/sh` on macOS. Only that line, so anything fx writes still counts.
const SHELL_TERM_NOTICE = /^(?:Terminated|\S.*: line \d+: +\d+ Terminated(?:: 15)? .*)$/;

/** `stderr` without the wrapper shell's notice that SIGTERM ended its child. */
export function withoutShellTermNotice(stderr: string): string {
  return stderr.split("\n").filter((line) => !SHELL_TERM_NOTICE.test(line)).join("\n");
}
