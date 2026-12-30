import type { Story } from "../run";

export default [{
  name: "REP-1: a colliding 2-byte repeating stream is cut and retried cleanly",
  setup: { saveRequests: true },
  async run(fx, check) {
    // 40,000 bytes of "/I": both 32-byte rotations collide in bucket 2923.
    fx.model.says("/I".repeat(20_000));
    fx.model.says("RECOVERED_OK");
    await fx.open();
    await fx.type("Reply clearly.");
    await fx.until("trace.prompt_finish", 1, 30);
    await fx.look();
    if (fx.count("model.request") >= 2) await fx.shows("RECOVERED_OK", 5);

    const hasReq2 = (await fx.box.run("test -f /box/run/req-2.json")).code === 0;
    const req2 = hasReq2 ? await fx.box.read("/box/run/req-2.json") : "";
    const screen = await fx.screen();

    check.result("retry request exists and omits the colliding repeat", hasReq2 && !req2.includes("/I".repeat(64)));
    check.result("retry request carries repetition recovery note", req2.includes("Last reply repeated and was discarded."));
    check.result("final screen shows RECOVERED_OK without the colliding repeat", screen.includes("RECOVERED_OK") && !screen.includes("/I".repeat(16)));
    check.way("model received two requests", fx.count("model.request") === 2);
    check.way("trace recorded sse_termination with cause=repetition", fx.count("trace.sse_termination", { cause: "repetition" }) === 1);
    check.tree(`
      turn
        step 1
          chat saved
          request sent
          model answered: (none)
          fx sends again on its own
          chat saved
          request sent
          model answered: stop
        turn ends
    `);
    check.screens(await fx.screens(), ["Working", "RECOVERED_OK"]);
  },
}] satisfies Story[];
