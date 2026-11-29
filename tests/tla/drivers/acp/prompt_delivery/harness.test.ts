// Checks that the prompt-delivery ACP harness decodes fx's output as UTF-8
// across chunk boundaries, with the cases every ACP harness test shares.
//
//   bun test ./tests/tla/drivers/acp/prompt_delivery/harness.test.ts

import { decodingCases } from "../decoding-cases";
import { Acp } from "./harness";

decodingCases(
  "prompt_delivery",
  (proc) => new Acp(proc, () => {}),
  async (acp) => (await acp.request("probe", {})).result,
);
