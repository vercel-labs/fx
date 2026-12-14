// A provider's error message that quotes the keys and access tokens of fx's
// own providers, whole, cut short, and right after a color code, and the text
// fx shows for it with each one masked (RULES.md R4.8). Every key is fake.

const ESC = "\x1b";

export const PROVIDER_KEY_ERROR_MESSAGE = [
  "Whole vck_E2eWhole1234567890ab AIzaSyE2eWhole1234567890 xai-E2eWhole1234567890ab vca_E2eWhole1234567890ab ya29.E2eWhole1234567890ab;",
  "cut vck_E2eCut12... AIzaE2eCut12... xai-E2eCut12\u2026 vca_E2eCut12\u2026 ya29.E2eCut1...;",
  `color ${ESC}[31mvck_E2eColor1234567890${ESC}[0m;`,
  "keep x-xai-token-auth-value-long and xai-grok-cli",
].join(" ");

// Every fake key holds this mark, so shown text that still holds it leaks a key.
export const PROVIDER_KEY_MARK = "E2e";

// The message above with each key masked.
export const PROVIDER_KEY_ERROR_MASKED = [
  "Whole [redacted] [redacted] [redacted] [redacted] [redacted];",
  "cut [redacted]... [redacted]... [redacted]\u2026 [redacted]\u2026 [redacted]...;",
  `color ${ESC}[31m[redacted]${ESC}[0m;`,
  "keep x-xai-token-auth-value-long and xai-grok-cli",
].join(" ");

// What fx shows for an HTTP 403 whose JSON error has `type`
// `invalid_request_error` and the message above. The color code stays, but
// as the visible text `\x1b`.
export const PROVIDER_KEY_ERROR_SHOWN = "API access denied · HTTP 403 · invalid_request_error: " +
  PROVIDER_KEY_ERROR_MASKED.replaceAll(ESC, "\\x1b");

export function providerKeyErrorResponse(): Response {
  return Response.json({ error: { type: "invalid_request_error", message: PROVIDER_KEY_ERROR_MESSAGE } }, { status: 403 });
}
