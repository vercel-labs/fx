// Checks that the permission-modes ACP harness decodes fx's output as UTF-8
// across chunk boundaries, with the cases every ACP harness test shares.
//
//   bun test ./tests/tla/drivers/acp/permission_modes/harness.test.ts

import { decodingCases } from "../decoding-cases";
import { Acp } from "./harness";

decodingCases(
  "permission_modes",
  (proc) => new Acp(proc, () => {}),
  async (acp) => (await acp.call("probe", {})).result,
);
