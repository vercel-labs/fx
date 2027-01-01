/** OpenAI's own text for a `cyber_policy` refusal, as its API sends it. Its
 * link sits past a status line's 256 bytes, where fx once cut it. */
export const CYBER_POLICY_REFUSAL =
  "This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request. If you're doing authorized security work that requires more cyber permissive safeguards, apply for Daybreak access via https://platform.openai.com/settings/organization/status-and-access before retrying.";

/** The link inside `CYBER_POLICY_REFUSAL`. */
export const CYBER_POLICY_LINK = "https://platform.openai.com/settings/organization/status-and-access";
