// The wait card: a subagent's request that only the person can continue.
//
//   a subagent's request is refused and waits for the person
//   ├── its model does not exist (404 model_not_found)
//   │   ├── Change model is first; picking one finishes it on that model  WAIT-1
//   │   ├── a fast second Enter on its model picker is ignored; after 2s
//   │   │   a deliberate Enter picks once                                WAIT-13
//   │   ├── Open worker's screen switches to it; Enter there answers it   WAIT-8
//   │   ├── Esc ends the subagent's turn, and main goes on                WAIT-2
//   │   ├── Stop closes the subagent, and main goes on                    WAIT-3
//   │   └── a power cut ends the waiting work, and main is told           WAIT-7
//   ├── any other rejected request: five options, Retry first
//   │   ├── Retry sends the same request exactly once                     WAIT-4
//   │   └── Sign in opens the sign-in for it; Esc brings the card back    WAIT-9
//   ├── blocked by the content filter: fx resends three times, then a card
//   │   with three options, Retry first                                   WAIT-10
//   ├── still too long after compaction: a card with four options         WAIT-11
//   ├── out of credits: its question picker opens first, and the card
//   │   appears when the model picker closes without a choice             WAIT-12
//   │   daily_limit also opens its own picker first and can show its card
//   │   only after that picker closes without a choice; WAIT-12 covers
//   │   that picker-first card fallback, so it has no separate story.
//   └── an expired sign-in: countdown beside Retry, a retry after 3m
//       ├── the countdown moves, and fx tries again by itself            WAIT-5
//       └── a moved selection goes back to the first option on a 404      WAIT-6
import type { Fx } from "../fx";
import type { Story } from "../run";

const MISSING = "google/gemini-4-neon-unknown";
const PICKED = "anthropic/claude-sonnet-5.5";
const LISTED = ["anthropic/claude-opus-5.5", PICKED];

// The provider's own words differ from the model's id, so the card must name
// the model fx asked for, not the provider's text.
const missingModel = { error: { message: "The requested model is not available for this team.", type: "model_not_found", code: "model_not_found" } };
const rejected400 = { error: { type: "invalid_request_error", message: "Gateway-executed tool(s) are not available for this team: gateway.exa_search." } };
const unauthorized = { error: { message: "Invalid token", type: "authentication_error" } };
const outOfCredits = { error: { type: "insufficient_funds", message: "AI Gateway requires a positive credit balance for all requests." } };
const tooLarge = { error: { message: "Request entity too large." } };

const missingSetup = { env: { FX_MODEL: MISSING } };

/// Whether a saved session holds `answer`: the subagent's final reply is not
/// drawn on main's screen, only saved.
const savedChildAnswer = async (fx: Fx, answer: string) => (await fx.box.run(`grep -rl '${answer}' /data/fx/sessions 2>/dev/null | head -1`)).out.trim() !== "";

/// Main asks `worker` to do a task. The three answers are the reply after the
/// tool call, the reply to the note that the worker waits, and the reply to the
/// worker's own answer.
const askWorker = (fx: Fx) => {
  fx.model.calls("subagent", { request: { action: "message", agent: "worker", message: "Compare the two files." } });
  fx.model.says("MAIN DONE");
  fx.model.says("MAIN NOTED");
  fx.model.says("MAIN SAW CHILD");
};

// The turns before a wait is answered, and the two turns main runs while the
// worker waits and after it answers.
const mainWithWorker = `
  turn
    step 1
      chat saved
      request sent
      model answered: tool-calls
      tool subagent
        permission: once
        tool starts
        tool ends
    step 2
      chat saved
      request sent
      model answered: stop
    turn ends
`;
const mainNote = `
  turn
    step 1
      chat saved
      request sent
      model answered: stop
    turn ends
`;
const childWait = `
  subagent turn
    step 1
      chat saved
      request sent
      needs the user
`;
const childEnd = `
    turn ends
`;
const childDone = `
  subagent turn
    step 1
      chat saved
      request sent
      model answered: stop
    turn ends
`;
const childSent = `
  subagent turn
    step 1
      chat saved
      request sent
`;
const childTooLong = `
  subagent turn
    step 1
      chat saved
      request sent
      request sent
      model answered: stop
      chat saved
      request sent
      needs the user
`;

export default [{
  name: "WAIT-1: a missing model shows Change model first, and the subagent finishes on the picked one",
  setup: missingSetup,
  async run(fx, check) {
    fx.model.models(LISTED);
    askWorker(fx);
    fx.model.refuses(404, missingModel, "subagent");
    fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the wait card opened", await fx.until("trace.wait_card_lent", 1, 30));
    await fx.press("Enter"); // Change model is the first option
    await fx.press("Down"); // the second model in the list
    await fx.press("Enter");
    check.way("the subagent finished", await fx.until("trace.prompt_finish", 4, 30));
    await fx.look();

    const reqs = fx.all("model.request", { chat: "subagent" });
    check.result(`the subagent sent ${reqs.length} requests, the last on ${reqs.at(-1)?.data.model || "?"}`, reqs.length === 2 && reqs[1]!.data.model === PICKED);
    check.result("the subagent's answer is in the saved session", await savedChildAnswer(fx, "CHILD DONE"));
    check.way("main kept its own model", fx.all("model.request", { chat: "main" }).every((r) => r.data.model === MISSING));
    check.way("the card was lent once", fx.count("trace.wait_card_lent") === 1);
    check.way("Change model was chosen", fx.all("trace.wait_card_answered")[0]?.data.choice === "change_model");
    check.tree(`${mainWithWorker}${childWait}
      model picked, sends again
      chat saved
      request sent
      model answered: stop${childEnd}${mainNote}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      `Model '${MISSING}' not found. What should fx do?`,
      "1) Change model",
      "2) Open worker's screen",
      "3) Stop worker",
      "1–3 choose now",
      "worker asks",
      "worker finished",
      "MAIN SAW CHILD",
    ]);
    const card = drawn.filter((s) => s.includes("What should fx do?"));
    check.way("the card offers neither Retry nor Sign in", card.length > 0 && card.every((s) => !/\bRetry\b/.test(s) && !/\bSign in\b/.test(s)));
  },
}, {
  name: "WAIT-2: Esc on a missing model's card ends the subagent's turn, and main goes on",
  setup: missingSetup,
  async run(fx, check) {
    askWorker(fx);
    fx.model.says("STILL HERE");
    fx.model.refuses(404, missingModel, "subagent");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the wait card opened", await fx.until("trace.wait_card_lent", 1, 30));
    check.way("main answered the note that the worker waits", await fx.until("trace.prompt_finish", 2, 30));
    await fx.press("Escape");
    check.way("Esc ended the subagent's turn", await fx.until("trace.prompt_finish", 3, 30));
    await fx.type("Are you still there?");
    check.way("main went on", await fx.until("trace.prompt_finish", 5, 30));
    await fx.look();

    check.result("the subagent sent one request and main answered again", fx.count("model.request", { chat: "subagent" }) === 1 && fx.count("model.request", { chat: "main" }) === 5);
    check.way("Esc chose cancel to the subagent", fx.all("trace.wait_card_answered")[0]?.data.choice === "cancel");
    check.tree(`${mainWithWorker}${childWait}
      cancelled${childEnd}${mainNote}${mainNote}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      `Model '${MISSING}' not found. What should fx do?`,
      "3) Stop worker",
      "STILL HERE",
    ]);
  },
}, {
  name: "WAIT-3: Stop on the card closes the subagent, and main goes on",
  setup: missingSetup,
  async run(fx, check) {
    askWorker(fx);
    fx.model.says("STILL HERE");
    fx.model.refuses(404, missingModel, "subagent");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the wait card opened", await fx.until("trace.wait_card_lent", 1, 30));
    await fx.press("3"); // Stop worker is the third option
    check.way("Stop closed the subagent", await fx.until("trace.close", 1, 30));
    await fx.type("Are you still there?");
    check.way("main went on", await fx.until("trace.prompt_finish", 5, 30));
    await fx.look();

    check.result("the subagent sent one request and main answered again", fx.count("model.request", { chat: "subagent" }) === 1 && fx.count("model.request", { chat: "main" }) === 5);
    check.way("Stop was chosen", fx.all("trace.wait_card_answered")[0]?.data.choice === "stop");
    check.way("the subagent was closed as the person asked", fx.all("trace.close")[0]?.data.by === "user");
    check.tree(`${mainWithWorker}${childWait}
      cancelled${childEnd}${mainNote}${mainNote}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      `Model '${MISSING}' not found. What should fx do?`,
      "3) Stop worker",
      "STILL HERE",
    ]);
  },
}, {
  name: "WAIT-4: another rejected request shows five options, Retry first, and Retry sends exactly once",
  async run(fx, check) {
    askWorker(fx);
    fx.model.refuses(400, rejected400, "subagent");
    fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the wait card opened", await fx.until("trace.wait_card_lent", 1, 30));
    await fx.press("Enter"); // Retry is the first option
    check.way("the subagent finished", await fx.until("trace.prompt_finish", 4, 30));
    await fx.look();

    const reqs = fx.all("model.request", { chat: "subagent" });
    check.result(`the subagent sent ${reqs.length} requests, and the retry has the same bytes`, reqs.length === 2 && reqs[1]!.data.bytes === reqs[0]!.data.bytes);
    check.result("the subagent's answer is in the saved session", await savedChildAnswer(fx, "CHILD DONE"));
    check.way("Retry was chosen once", fx.count("trace.wait_card_answered", { choice: "retry" }) === 1 && fx.count("trace.wait_card_answered") === 1);
    check.way("the card was lent once", fx.count("trace.wait_card_lent") === 1);
    check.tree(`${mainWithWorker}${childWait}
      user sends again
      chat saved
      request sent
      model answered: stop${childEnd}${mainNote}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      "The provider rejected this request. What should fx do?",
      "1) Retry",
      "2) Sign in",
      "3) Change model",
      "4) Open worker's screen",
      "5) Stop worker",
      "1–5 choose now",
      "worker asks",
      "worker finished",
      "MAIN SAW CHILD",
    ]);
    const card = drawn.filter((s) => s.includes("The provider rejected this request. What should fx do?"));
    const five = card.some((s) => /1\) Retry[\s\S]*2\) Sign in[\s\S]*3\) Change model[\s\S]*4\) Open worker's screen[\s\S]*5\) Stop worker/.test(s));
    check.way("one card frame shows all five options in order", five);
  },
}, {
  name: "WAIT-5: an expired sign-in moves its countdown next to Retry and tries again after three minutes",
  setup: { login: true },
  async run(fx, check) {
    askWorker(fx);
    fx.model.refuses(401, unauthorized, "subagent");
    fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the expired login opened its sign-in", await fx.shows("TEST-CODE", 30));
    await fx.press("Escape");
    check.way("the wait card opened after Esc closed the sign-in", await fx.until("trace.wait_card_lent", 1, 30));
    check.way("main answered the note that the worker waits", await fx.until("trace.prompt_finish", 2, 30));
    await fx.wait(2); // let the countdown move one second
    await fx.wait(182); // three minutes and a little more
    check.way("the subagent finished", await fx.until("trace.prompt_finish", 4, 30));
    await fx.look();

    const reqs = fx.all("model.request", { chat: "subagent" });
    const gap = reqs.length === 2 ? Math.round((reqs[1]!.at - reqs[0]!.at) / 1000) : 0;
    check.result(`fx tried again by itself after ${gap} s, and the subagent finished`, reqs.length === 2 && gap >= 178 && gap <= 186 && fx.count("model.request", { chat: "subagent" }) === 2);
    check.result("the subagent's answer is in the saved session", await savedChildAnswer(fx, "CHILD DONE"));
    check.way("fx refreshed the refused login once", fx.count("model.refresh") === 1);
    check.way("the person answered nothing", fx.count("trace.wait_card_answered") === 0);
    check.way("the card was lent once, after the sign-in closed", fx.count("trace.wait_card_lent") === 1);
    check.tree(`${mainWithWorker}${childWait}
      fx sends again on its own
      chat saved
      request sent
      model answered: stop${childEnd}${mainNote}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      "TEST-CODE",
      "Sign-in expired. What should fx do?",
      "1) Retry",
      "2) Sign in",
      "3) Change model",
      "4) Open worker's screen",
      "5) Stop worker",
      "1–5 choose now",
      "worker asks",
      "worker finished",
      "MAIN SAW CHILD",
    ]);
    const lines = drawn.flatMap((s) => s.split("\n")).filter((l) => l.includes("1) Retry") && l.includes("waiting "));
    const values = new Set(lines.map((l) => /waiting \d+s/.exec(l)?.[0]));
    check.way(`the countdown next to Retry moved through ${values.size} values: ${[...values].slice(0, 3).join(", ")}`, values.size >= 2);
  },
}, {
  name: "WAIT-6: a sign-in card's moved selection goes back to the first option when its own retry gets a 404",
  setup: { login: true, env: { FX_MODEL: MISSING } },
  async run(fx, check) {
    askWorker(fx);
    fx.model.refuses(401, unauthorized, "subagent");
    fx.model.refuses(404, missingModel, "subagent");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the expired login opened its sign-in", await fx.shows("TEST-CODE", 30));
    await fx.press("Escape");
    check.way("the wait card opened after Esc closed the sign-in", await fx.until("trace.wait_card_lent", 1, 30));
    check.way("main answered the note that the worker waits", await fx.until("trace.prompt_finish", 2, 30));
    await fx.press("Down"); // move the selection to Sign in
    await fx.wait(182); // the sign-in wait's own retry
    // Either build redraws the card: the new one names the missing model, the old one says rejected.
    const changed = await fx.shows("The provider rejected this request|not found\\. What should fx do\\?", 30);
    await fx.look();

    const reqs = fx.all("model.request", { chat: "subagent" });
    check.result(`the sign-in wait's own retry was request ${reqs.length}, and it got 404`, reqs.length === 2 && fx.count("model.refused", { status: 404 }) === 1);
    check.way("the card stayed lent and nobody answered it", fx.count("trace.wait_card_lent") === 1 && fx.count("trace.wait_card_answered") === 0);
    const chosen = await fx.piece("Change model"), other = await fx.piece("Open worker's screen");
    check.way(`the card changed, and its first option, Change model, is selected (Change model bold=${chosen?.bold === true}, Open bold=${other?.bold === true})`, changed && chosen?.bold === true && other?.bold !== true);
    check.tree(`${mainWithWorker}${childWait}
      fx sends again on its own
      chat saved
      request sent
      needs the user${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      "TEST-CODE",
      "Sign-in expired. What should fx do?",
      "1) Retry",
      "2) Sign in",
      `Model '${MISSING}' not found. What should fx do?`,
      "1) Change model",
      "2) Open worker's screen",
      "3) Stop worker",
      "1–3 choose now",
      "worker asks",
    ]);
  },
}, {
  name: "WAIT-7: a power cut while a card is open ends the waiting work, and main is told",
  setup: missingSetup,
  async run(fx, check) {
    askWorker(fx);
    fx.model.refuses(404, missingModel, "subagent");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the wait card opened", await fx.until("trace.wait_card_lent", 1, 30));
    check.way("main answered the note that the worker waits", await fx.until("trace.prompt_finish", 2, 30));
    await fx.cutPower();
    fx.model.says("AFTER CUT");
    await fx.open("-c");
    check.way("main answered the interruption report", await fx.until("trace.prompt_finish", 1, 30));
    await fx.look();

    check.result("the worker's waiting request did not go out again, and main answered once", fx.count("model.request", { chat: "subagent" }) === 0 && fx.count("model.request", { chat: "main" }) === 1);
    check.way("the card did not come back", fx.count("trace.wait_card_lent") === 0);
    check.way("the worker's work resumed as interrupted", fx.all("trace.report_resumed")[0]?.data.outcome === "interrupted");
    check.tree(mainNote);
    const drawn = await fx.screens();
    check.screens(drawn, [
      "session resumed: Ask the worker.",
      "worker was interrupted · fx stopped before it finished",
      "AFTER CUT",
    ]);
    check.way("no wait card is drawn after the cut", drawn.every((s) => !s.includes("What should fx do?")));
  },
}, {
  name: "WAIT-8: Open on a missing model's card switches to the subagent, and the wait can be answered there",
  setup: missingSetup,
  async run(fx, check) {
    askWorker(fx);
    fx.model.refuses(404, missingModel, "subagent");
    fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the wait card opened", await fx.until("trace.wait_card_lent", 1, 30));
    check.way("main answered the note that the worker waits", await fx.until("trace.prompt_finish", 2, 30));
    await fx.press("2"); // Open worker's screen is the second option
    check.way("the view switched to the worker", await fx.until("trace.agent_switched", 1, 30));
    await fx.look();
    check.result("opening the screen sent nothing", fx.count("model.request", { chat: "subagent" }) === 1);
    check.way("Open worker's screen was chosen", fx.count("trace.wait_card_answered", { choice: "open_screen" }) === 1);
    check.way("the view switched from main", fx.all("trace.agent_switched")[0]?.data.from === "main" && fx.all("trace.agent_switched")[0]?.data.agent !== "main");
    check.way("the worker's own screen shows its wait", await fx.shows("The provider rejected this request", 10));
    await fx.press("BSpace"); // a key other than Enter spends the Enter guard the card armed
    await fx.press("Enter"); // an empty composer sends the waiting request again
    check.way("the subagent finished", await fx.until("trace.prompt_finish", 4, 30));
    await fx.look();

    const reqs = fx.all("model.request", { chat: "subagent" });
    check.result(`the worker's own Enter sent ${reqs.length} requests in all, on the same model`, reqs.length === 2 && reqs[1]!.data.model === MISSING);
    check.result("the subagent's answer is in the saved session", await savedChildAnswer(fx, "CHILD DONE"));
    check.way("the person answered the card once, with Open worker's screen", fx.count("trace.wait_card_answered", { choice: "open_screen" }) === 1 && fx.count("trace.wait_card_answered") === 1);
    check.way("the card was lent once", fx.count("trace.wait_card_lent") === 1);
    check.tree(`${mainWithWorker}${childWait}
      user sends again
      chat saved
      request sent
      model answered: stop${childEnd}${mainNote}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      `Model '${MISSING}' not found. What should fx do?`,
      "2) Open worker's screen",
      "The provider rejected this request",
      "CHILD DONE",
    ]);
  },
}, {
  name: "WAIT-9: Sign in on a rejected request opens the sign-in, sends nothing, and Esc brings the card back",
  setup: { login: true },
  async run(fx, check) {
    askWorker(fx);
    fx.model.refuses(400, rejected400, "subagent");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the wait card opened", await fx.until("trace.wait_card_lent", 1, 30));
    check.way("main answered the note that the worker waits", await fx.until("trace.prompt_finish", 2, 30));
    await fx.press("2"); // Sign in is the second option on a rejected request's card
    check.way("the sign-in opened with its code", await fx.shows("TEST-CODE", 30));
    await fx.look();
    check.result("opening the sign-in sent nothing", fx.count("model.request", { chat: "subagent" }) === 1);
    check.way("Sign in was chosen", fx.count("trace.wait_card_answered", { choice: "sign_in" }) === 1);
    check.way("the fake issuer gave the sign-in its code", fx.count("model.device") === 1);
    await fx.press("Escape");
    check.way("Esc closed the sign-in and the card came back", await fx.until("trace.wait_card_lent", 2, 30));
    await fx.look();

    check.result("the subagent still sent its one request", fx.count("model.request", { chat: "subagent" }) === 1);
    check.way("the card was lent again, and nobody answered it a second time", fx.count("trace.wait_card_lent") === 2 && fx.count("trace.wait_card_answered") === 1);
    const last = await fx.screen();
    check.way("the card is back and the sign-in code is gone", last.includes("The provider rejected this request. What should fx do?") && !last.includes("TEST-CODE"));
    check.tree(`${mainWithWorker}${childWait}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      "The provider rejected this request. What should fx do?",
      "1) Retry",
      "2) Sign in",
      "TEST-CODE",
      "The provider rejected this request. What should fx do?",
      "1) Retry",
    ]);
  },
}, {
  name: "WAIT-10: the content filter card shows after fx's three resends, with three options and Retry first",
  async run(fx, check) {
    askWorker(fx);
    fx.model.filters(4); // the first reply and the three resends fx makes on its own
    fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the wait card opened", await fx.until("trace.wait_card_lent", 1, 30));
    check.way("main answered the note that the worker waits", await fx.until("trace.prompt_finish", 2, 30));
    await fx.press("Enter"); // Retry is the first option
    check.way("the subagent finished", await fx.until("trace.prompt_finish", 4, 30));
    await fx.look();

    const reqs = fx.all("model.request", { chat: "subagent" });
    check.result(`the subagent sent ${reqs.length} requests: four blocked and one retry, after ${fx.count("trace.content_filter_resend")} resends of fx's own`, reqs.length === 5 && fx.count("trace.content_filter_resend") === 3);
    check.result("the subagent's answer is in the saved session", await savedChildAnswer(fx, "CHILD DONE"));
    check.way("the card was lent once and Retry was chosen", fx.count("trace.wait_card_lent") === 1 && fx.count("trace.wait_card_answered", { choice: "retry" }) === 1 && fx.count("trace.wait_card_answered") === 1);
    check.tree(`${mainWithWorker}${childSent}
      model answered: content-filter
      content filter blocked, sends again
      chat saved
      request sent
      model answered: content-filter
      content filter blocked, sends again
      chat saved
      request sent
      model answered: content-filter
      content filter blocked, sends again
      chat saved
      request sent
      model answered: content-filter
      needs the user
      user sends again
      chat saved
      request sent
      model answered: stop${childEnd}${mainNote}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      "Blocked by the content filter. What should fx do?",
      "1) Retry",
      "2) Open worker's screen",
      "3) Stop worker",
      "1–3 choose now",
      "worker asks",
      "worker finished",
      "MAIN SAW CHILD",
    ]);
    const card = drawn.filter((s) => s.includes("Blocked by the content filter. What should fx do?"));
    check.way("the card shows only three options, Retry first", card.some((s) => /1\) Retry[\s\S]*2\) Open worker's screen[\s\S]*3\) Stop worker/.test(s)) && card.every((s) => !/\bChange model\b/.test(s) && !/\bSign in\b/.test(s)));
  },
}, {
  name: "WAIT-11: a request still too long after compaction shows the card with four options",
  async run(fx, check) {
    fx.model.calls("subagent", { request: { action: "message", agent: "worker", message: "First task." } });
    fx.model.says("MAIN DONE");
    fx.model.calls("subagent", { request: { action: "message", agent: "worker", message: "Second task." } });
    fx.model.says("MAIN DONE 2");
    fx.model.says("MAIN NOTED 2");
    fx.model.subagentSays("FIRST DONE");
    fx.model.refuses(413, tooLarge, "subagent");
    fx.model.subagentSays("Turn 1\nIn between: Read the first task.\nFinal: FIRST DONE");
    fx.model.refuses(413, tooLarge, "subagent");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the wait card opened", await fx.until("trace.wait_card_lent", 1, 30));
    check.way("main answered the note that the worker waits", await fx.until("trace.prompt_finish", 4, 30));
    await fx.look();

    const reqs = fx.all("model.request", { chat: "subagent" });
    check.result(`the worker sent ${reqs.length} requests, with ${fx.count("model.refused", { status: 413 })} refused as too large and one compaction installed`, reqs.length === 4 && fx.count("model.refused", { status: 413 }) === 2 && fx.count("trace.installed") === 1 && fx.all("trace.committed")[0]?.data.origin === "provider_overflow");
    check.way("the card was lent once and nobody answered it", fx.count("trace.wait_card_lent") === 1 && fx.count("trace.wait_card_answered") === 0);
    check.tree(`${mainWithWorker}${childDone}${mainWithWorker}${childTooLong}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      "Still too long after compacting. What should fx do?",
      "1) Retry",
      "2) Change model",
      "3) Open worker's screen",
      "4) Stop worker",
      "1–4 choose now",
      "worker asks",
    ]);
    const card = drawn.filter((s) => s.includes("Still too long after compacting. What should fx do?"));
    check.way("the card shows four options, Retry first", card.some((s) => /1\) Retry[\s\S]*2\) Change model[\s\S]*3\) Open worker's screen[\s\S]*4\) Stop worker/.test(s)) && card.every((s) => !/\bSign in\b/.test(s)));
  },
}, {
  name: "WAIT-12: out of credits opens its question first, and the card comes back after the model picker closes without a choice",
  async run(fx, check) {
    askWorker(fx);
    fx.model.refuses(402, outOfCredits, "subagent");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the out-of-credits question opened", await fx.until("trace.question_lent", 1, 30));
    check.way("main answered the note that the worker waits", await fx.until("trace.prompt_finish", 2, 30));
    await fx.look();
    const lent = fx.count("trace.wait_card_lent");
    const asked = await fx.screen();
    check.result("the out-of-credits question is the prompt on screen, not the card", fx.count("trace.question_lent") === 1 && asked.includes("I added credits, retry") && !asked.includes("2) Change model"));
    await fx.press("2"); // Switch to another model
    check.way("its model picker opened", await fx.shows("anthropic/claude-sonnet-5\\.5", 30));
    await fx.press("Escape");
    check.way("the card appeared after the picker closed without a choice", await fx.until("trace.wait_card_lent", lent + 1, 30) && await fx.shows("2\\) Change model", 30));
    await fx.look();

    check.result("nothing was sent again", fx.count("model.request", { chat: "subagent" }) === 1);
    check.way("the question opened once and nobody answered the card", fx.count("trace.question_lent") === 1 && fx.count("trace.wait_card_answered") === 0);
    check.tree(`${mainWithWorker}${childWait}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      "Out of credits. What should fx do?",
      "1) I added credits, retry",
      "2) Switch to another model",
      "3) Cancel this turn",
      "anthropic/claude-sonnet-5.5",
      "1) Retry",
      "2) Change model",
      "3) Open worker's screen",
      "4) Stop worker",
      "1–4 choose now",
      "worker asks",
    ]);
    const cards = drawn.filter((s) => s.includes("Out of credits. What should fx do?") && !s.includes("I added credits"));
    check.way("the card shows the four options, Retry first", cards.some((s) => /1\) Retry[\s\S]*2\) Change model[\s\S]*3\) Open worker's screen[\s\S]*4\) Stop worker/.test(s)) && cards.every((s) => !/\bSign in\b/.test(s)));
  },
}, {
  name: "WAIT-13: a fast second Enter on the model picker is ignored, and an Enter after 2 s picks once",
  setup: missingSetup,
  async run(fx, check) {
    fx.model.models(LISTED);
    askWorker(fx);
    fx.model.refuses(404, missingModel, "subagent");
    fx.model.subagentSays("CHILD DONE");
    await fx.open();
    await fx.type("Ask the worker.");
    check.way("the wait card opened", await fx.until("trace.wait_card_lent", 1, 30));
    await fx.press("Enter"); // Change model opens the picker
    await fx.press("Enter"); // an immediate second Enter inside the double-press window
    check.way("the quick Enter was dropped", await fx.box.waitFor("grep -q 'wait card enter dropped reason=card_picker_after_answer' /box/run/trace", 5, true));
    check.way("the model picker stayed open", await fx.shows("anthropic/claude-sonnet-5\\.5", 10));
    await fx.look();
    check.result("the picker stayed open and nothing was sent", fx.count("model.request", { chat: "subagent" }) === 1 && (await fx.screen()).includes(PICKED));
    await fx.wait(2); // past the double-press window, in the box's own clock
    await fx.press("Enter"); // a deliberate Enter picks the highlighted model
    check.way("the subagent finished", await fx.until("trace.prompt_finish", 4, 30));
    await fx.look();

    const reqs = fx.all("model.request", { chat: "subagent" });
    check.result(`the subagent sent ${reqs.length} requests, the last on ${reqs.at(-1)?.data.model || "?"}`, reqs.length === 2 && reqs[1]!.data.model === LISTED[0]);
    check.result("the subagent's answer is in the saved session", await savedChildAnswer(fx, "CHILD DONE"));
    check.way("Change model was chosen once and the card was lent once", fx.count("trace.wait_card_answered", { choice: "change_model" }) === 1 && fx.count("trace.wait_card_lent") === 1);
    check.tree(`${mainWithWorker}${childWait}
      model picked, sends again
      chat saved
      request sent
      model answered: stop${childEnd}${mainNote}${mainNote}`);
    const drawn = await fx.screens();
    check.screens(drawn, [
      `Model '${MISSING}' not found. What should fx do?`,
      "1) Change model",
      PICKED,
      "worker finished",
      "MAIN SAW CHILD",
    ]);
    check.way("one Enter was dropped in the picker's window", (await fx.box.read("/box/run/trace")).includes("wait card enter dropped reason=card_picker_after_answer"));
  },
}] satisfies Story[];
