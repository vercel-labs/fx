import { expect, test } from "bun:test";
import { CASES, measureRequest } from "./system_prompt";

test("measureRequest counts the base and all system text of a request", () => {
  const body = JSON.stringify({
    prompt: [
      { role: "system", content: "Base é" },
      { role: "system", content: [{ type: "text", text: "Rules" }] },
      { role: "user", content: "hi" },
    ],
    tools: [{ name: "read_file" }],
  });
  const measured = measureRequest(body);
  expect(measured.base_sha256).toHaveLength(64);
  expect(() => measureRequest('{"prompt":[]}')).toThrow("Missing base prompt");
  expect(measured.base_bytes).toBe(Buffer.byteLength("Base é"));
  expect(measured.system_bytes).toBe(Buffer.byteLength("Base é") + Buffer.byteLength("Rules"));
  expect(measured.messages).toBe(3);
  expect(measured.tools).toBe(1);
  expect(measured.request_bytes).toBe(Buffer.byteLength(body));
});

test("the fixed cases cover a blank folder and repositories with and without project rules", () => {
  expect(CASES.map((kase) => kase.name)).toEqual(["blank", "code", "rules", "code-and-rules"]);
  expect(CASES[0]!.files).toEqual({});
  expect(CASES.filter((kase) => kase.files["AGENTS.md"] !== undefined).map((kase) => kase.name)).toEqual(["rules", "code-and-rules"]);
});
