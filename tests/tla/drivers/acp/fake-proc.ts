// A stand-in for the process Bun.spawn returns, for the harness tests. Its
// stdout and stderr hand back the given chunks, one read each, then end. Its
// stdin takes writes and drops them, and it never exits.

export function fakeProc(stdout: Uint8Array[], stderr: Uint8Array[]): ReturnType<typeof Bun.spawn> {
  const stream = (chunks: Uint8Array[]) =>
    new ReadableStream<Uint8Array>({
      start(controller) {
        for (const chunk of chunks) controller.enqueue(chunk);
        controller.close();
      },
    });
  return {
    stdout: stream(stdout),
    stderr: stream(stderr),
    stdin: { write() {}, end() {}, flush() {} },
    exited: new Promise<number>(() => {}),
    kill() {},
  } as unknown as ReturnType<typeof Bun.spawn>;
}
