// Checks that the speed driver's ACP harness decodes fx's output as UTF-8
// across chunk boundaries, with the cases every ACP harness test shares.
//
//   bun test ./tests/tla/drivers/acp/speed/trace.test.ts

import { decodingCases } from "../decoding-cases";
import { Acp } from "./trace";

decodingCases(
  "speed",
  (proc) => new Acp(proc, () => {}),
  async (acp) => (await acp.call("probe", {})).result,
);
