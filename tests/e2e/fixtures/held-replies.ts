// Replies a test server holds, which its stop ends. Used by the fake gateway in
// tmux-helpers.ts, the custom provider fixture, and the tests and drivers that
// run their own Bun.serve with a reply that waits on the test.

/** `reply`, or a fresh 503 if `endPending(pending)` runs first. */
export function untilStopped(pending: Set<() => void>, reply: Promise<Response>, why: string): Promise<Response> {
  let end!: () => void;
  const ended = new Promise<Response>((resolve) => (end = () => resolve(new Response(why, { status: 503 }))));
  pending.add(end);
  const done = () => { pending.delete(end); };
  reply.then(done, done);
  return Promise.race([reply, ended]);
}

/** Ends every reply in `pending`. */
export function endPending(pending: Set<() => void>) {
  for (const end of [...pending]) end();
  pending.clear();
}
