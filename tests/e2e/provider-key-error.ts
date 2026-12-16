// A provider's error message that quotes the keys and access tokens of fx's
// own providers, whole, cut short, right after a color code, after a line
// break or a tab, which the raw JSON body spells `\n` and `\t`, and after a
// C1 CSI written out as text, and the text fx shows for it with each one
// masked (RULES.md R4.8). Every key is fake.

const ESC = "\x1b";

export const PROVIDER_KEY_ERROR_MESSAGE = [
  "Whole vck_E2eWhole1234567890ab AIzaSyE2eWhole1234567890 xai-E2eWhole1234567890ab vca_E2eWhole1234567890ab ya29.E2eWhole1234567890ab;",
  "cut vck_E2eCut12... AIzaE2eCut12... xai-E2eCut12\u2026 vca_E2eCut12\u2026 ya29.E2eCut1...;",
  `color ${ESC}[31mvck_E2eColor1234567890${ESC}[0m;`,
  "lines\nvck_E2eNewline1234567890 tab\tvca_E2eTab1234567890ab cut\nya29.E2eNlCut1...;",
  "spelled \\u009b31mvck_E2eSpelledCsi1234567 \\x9b31mya29.E2eShownCsi1234567;",
  "keep x-xai-token-auth-value-long and xai-grok-cli",
].join(" ");

// Every fake key holds this mark, so shown text that still holds it leaks a key.
export const PROVIDER_KEY_MARK = "E2e";

// The message above with each key masked.
export const PROVIDER_KEY_ERROR_MASKED = [
  "Whole [redacted] [redacted] [redacted] [redacted] [redacted];",
  "cut [redacted]... [redacted]... [redacted]\u2026 [redacted]\u2026 [redacted]...;",
  `color ${ESC}[31m[redacted]${ESC}[0m;`,
  "lines\n[redacted] tab\t[redacted] cut\n[redacted]...;",
  "spelled \\u009b31m[redacted] \\x9b31m[redacted];",
  "keep x-xai-token-auth-value-long and xai-grok-cli",
].join(" ");

// What fx shows for an HTTP 403 whose JSON error has `type`
// `invalid_request_error` and the message above. The color code, the line
// breaks, and the tab stay, but as the visible text `\x1b`, `\x0a`, and `\x09`.
export const PROVIDER_KEY_ERROR_SHOWN = "API access denied · HTTP 403 · invalid_request_error: " +
  PROVIDER_KEY_ERROR_MASKED.replaceAll(ESC, "\\x1b").replaceAll("\n", "\\x0a").replaceAll("\t", "\\x09");

export function providerKeyErrorResponse(): Response {
  return providerKeyErrorWithStatus(403);
}

// The same JSON error as an HTTP 413. fx adds the prompt's limits after the
// body, so it shows the body as raw JSON text, with `\n` and `\t` spelled out.
export function providerKeyTooLargeResponse(): Response {
  return providerKeyErrorWithStatus(413);
}

function providerKeyErrorWithStatus(status: number): Response {
  return Response.json({ error: { type: "invalid_request_error", message: PROVIDER_KEY_ERROR_MESSAGE } }, { status });
}
