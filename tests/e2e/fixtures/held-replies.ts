// Replies a fake model server holds, which its stop ends. Shared by the fake
// gateway in tmux-helpers.ts and the custom provider fixture.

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
