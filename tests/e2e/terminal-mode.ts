const DARWIN_PENDIN_BIT = 0x20000000n;

/// Clears BSD/Darwin's kernel-managed `PENDIN` (`0x20000000`) state bit from
/// `stty -g` (`gfmt1:...:lflag=<hex>:...`). On macOS, `TIOCSETA` (`TCSANOW`)
/// sets `PENDIN` whenever `ICANON` transitions 0 -> 1 even on an empty queue,
/// and cannot clear it without `TCSAFLUSH` (which would drop unread input).
/// Every other `lflag` bit and every other field stays intact, and Linux
/// `stty -g` output (which has no `gfmt1:` prefix) passes through unchanged.
export function terminalModeWithoutPendin(mode: string): string {
  if (!mode.startsWith("gfmt1:")) return mode;
  return mode.replace(/(^|:)lflag=([0-9a-fA-F]+)(?=:|$)/, (_, sep: string, hex: string) => {
    const cleared = BigInt(`0x${hex}`) & ~DARWIN_PENDIN_BIT;
    return `${sep}lflag=${cleared.toString(16)}`;
  });
}
