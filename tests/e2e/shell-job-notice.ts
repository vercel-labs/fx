// The line a test's wrapper shell writes to stderr when SIGTERM ends the
// child it waits for: `Terminated` from dash, `Terminated` and the padded
// command from bash on Linux, and
// `<script>: line <n>: <pid> Terminated: 15` and the padded command from
// bash 3.2, which is `/bin/sh` on macOS. Only that line, so anything fx
// writes still counts.
const SHELL_TERM_NOTICE = /^(?:\S.*: line \d+: +\d+ +)?Terminated(?:: 15)?(?: {2,}\S.*)?$/;

/** `stderr` without the wrapper shell's notice that SIGTERM ended its child. */
export function withoutShellTermNotice(stderr: string): string {
  return stderr.split("\n").filter((line) => !SHELL_TERM_NOTICE.test(line)).join("\n");
}
