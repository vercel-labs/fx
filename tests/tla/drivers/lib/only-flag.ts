// The value of --only in a driver's arguments. Every driver that filters its
// runs by --only reads it here, so each one refuses the same values before it
// writes a report or starts fx: a bare, empty, or flag-like value, the
// --only=<value> form, and a second --only.

const EQUALS_FORM = "--only=<value> is not supported; pass the value after --only";

/// The value after --only in args, or undefined when --only is absent. `need`
/// names what the value is, for the refusal message: "--only needs <need>".
export function onlyValue(args: readonly string[], need: string): string | undefined {
  const at = args.indexOf("--only");
  if (at === -1) {
    if (args.some((arg) => arg.startsWith("--only="))) throw new Error(EQUALS_FORM);
    return undefined;
  }
  const value = args[at + 1];
  if (!value || value.startsWith("--")) throw new Error(`--only needs ${need}`);
  if (args.some((arg) => arg.startsWith("--only="))) throw new Error(EQUALS_FORM);
  if (args.indexOf("--only", at + 1) !== -1) throw new Error("--only may be given only once");
  return value;
}
