#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { listModels as listBrowserModels } from "../browser.js";
import { listModels as listNodeModels } from "../node.js";
import { opaqueRedirect, redirectingIssuer } from "./redirecting-issuer.mjs";

// fx's Zig test "gateway catalog choices leave out the fast variants in the
// shared fixture" (src/builtins/gateway.zig) reads the same catalog.
const fastVariantCatalog = JSON.parse(
  await readFile(new URL("../../src/core/gateway/testdata/fast-variant-catalog.json", import.meta.url), "utf8"),
);

for (const [surface, listModels] of [["node", listNodeModels], ["browser", listBrowserModels]]) {
  let calls = 0;
  const models = await listModels({
    apiKey: "catalog-key",
    async fetch(url, init) {
      calls += 1;
      assert.equal(String(url), "https://ai-gateway.vercel.sh/coding-agent/v1/models");
      assert.equal(init.method, "GET");
      assert.equal(new Headers(init.headers).get("authorization"), "Bearer catalog-key");
      return Response.json({
        object: "list",
        data: [
          { id: "z/model", type: "language" },
          { id: "image/model", type: "image" },
          { id: "vercel/auto", type: "router" },
          { id: "a/model", type: "language" },
          { id: "z/model", type: "language" },
          { id: "", type: "language" },
          { nope: true },
        ],
      });
    },
  });
  assert.deepEqual(models, ["a/model", "vercel/auto", "z/model"]);
  assert.equal(calls, 1, `${surface} listModels must perform one explicit request`);

  // A fast variant whose base is listed with Fast mode is chosen as the base with `fast: true`.
  assert.deepEqual(
    await listModels({ apiKey: "catalog-key", fetch: async () => Response.json(fastVariantCatalog) }),
    fastVariantCatalog.fx_test_choices,
    `${surface} listModels must leave out the fast variants fx's model lists leave out`,
  );

  await assert.rejects(listModels({}), (error) => error instanceof TypeError && error.message.includes("apiKey"));
  let httpErrorCancelled = 0;
  await assert.rejects(
    listModels({
      apiKey: "catalog-key",
      fetch: async () => new Response(new ReadableStream({
        pull() {},
        cancel() {
          httpErrorCancelled += 1;
          throw new Error("injected HTTP cleanup failure");
        },
      }), { status: 503 }),
    }),
    (error) => error instanceof Error && error.message.includes("503") && !error.message.includes("catalog-key"),
  );
  assert.equal(httpErrorCancelled, 1, `${surface} must cancel an HTTP error body without masking the status error`);
  await assert.rejects(
    listModels({ apiKey: "catalog-key", fetch: async () => Response.json({ object: "list" }) }),
    (error) => error instanceof TypeError && error.message.includes("model catalog"),
  );
  let declaredOversizeCancelled = 0;
  await assert.rejects(
    listModels({
      apiKey: "catalog-key",
      fetch: async () => new Response(new ReadableStream({
        pull() {},
        cancel() { declaredOversizeCancelled += 1; },
      }), { headers: { "content-length": String(4 * 1024 * 1024 + 1) } }),
    }),
    (error) => error instanceof RangeError && error.message.includes("4194304"),
  );
  assert.equal(declaredOversizeCancelled, 1, `${surface} must cancel a body rejected by declared size`);
  await assert.rejects(
    listModels({
      apiKey: "catalog-key",
      fetch: async () => new Response(new ReadableStream({
        start(controller) {
          controller.enqueue(new Uint8Array(4 * 1024 * 1024 + 1));
        },
        cancel() {
          throw new Error("injected cancellation failure");
        },
      })),
    }),
    (error) => error instanceof RangeError && error.message.includes("4194304"),
  );

  // The request carries the API key, so it never follows a redirect.
  const issuer = await redirectingIssuer({ object: "list", data: [{ id: "a/model", type: "language" }] });
  try {
    const error = await listModels({ apiKey: "catalog-key", fetch: issuer.send }).then(() => null, (failure) => failure);
    assert.deepEqual(issuer.reached, [], `${surface} listModels must not follow a redirect`);
    assert.equal(error?.code, "LIBFX_REDIRECT_REFUSED");
    assert.equal(error.message.includes("catalog-key"), false);
    // A host fetch that drops `redirect: "manual"` follows the 307 to a 200;
    // listModels refuses that catalog.
    const followed = await listModels({ apiKey: "catalog-key", fetch: issuer.follow }).then(() => null, (failure) => failure);
    assert.equal(issuer.reached.length, 1, `${surface} host fetch followed the redirect`);
    assert.equal(followed?.code, "LIBFX_REDIRECT_REFUSED");
    assert.equal(followed.message.includes("catalog-key"), false);
  } finally {
    await issuer.close();
  }
  const opaque = await listModels({ apiKey: "catalog-key", fetch: opaqueRedirect }).then(() => null, (failure) => failure);
  assert.equal(opaque?.code, "LIBFX_REDIRECT_REFUSED");
  assert.equal(opaque.status, 0);
}

console.log("explicit Node and browser model discovery passed");
