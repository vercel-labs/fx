import { expect, test } from "bun:test";
import { existsSync } from "node:fs";
import { tlcToolchain } from "./tlc";

test("the environment and the toolchain cache point at paths that exist", () => {
  for (const key of ["JAVA_HOME", "TLA2TOOLS_JAR"]) {
    const value = process.env[key];
    if (value !== undefined) expect(existsSync(value), `${key} points at a missing path`).toBe(true);
  }
  const found = tlcToolchain();
  expect(existsSync(found.java), "the cached java is missing").toBe(true);
  expect(existsSync(found.jar), "the cached jar is missing").toBe(true);
});
