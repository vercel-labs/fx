import { expect, test } from "bun:test";
import { interpret } from "./scenarios";

test("interpret tolerates trailing carried context updates", () => {
  const shellWithUpdate =
    `{"state":"completed","exit_code":0,"backend":"captured","output_delta":"FXT:bash\\n"}\n\n` +
    `<fx-context-update>\n<fx-turn-context>\ndate_utc: 2026-12-23\n</fx-turn-context>\n</fx-context-update>`;
  expect(interpret(shellWithUpdate, null)).toEqual({ executed: true, decoded: "run_bash", outcome: "ok" });
});
