// Decodes one byte stream as UTF-8 across its chunks, for the process readers
// in tests/tla/drivers/ and tests/e2e/. One Utf8Stream serves one stream: push
// each chunk in order, and append end() once the stream has ended.

export class Utf8Stream {
  private readonly decoder = new TextDecoder();

  /** The text of a chunk. A character cut at the chunk's end waits for the next chunk. */
  push(chunk: Uint8Array): string {
    return this.decoder.decode(chunk, { stream: true });
  }

  /** The text the stream's last bytes add. A character the stream cut short becomes U+FFFD. */
  end(): string {
    return this.decoder.decode();
  }
}

/** Reads a child's stdout and stderr to their ends, handing each piece of text to its callback as it arrives. Each stream has its own Utf8Stream. */
export async function readChildText(
  child: { stdout: ReadableStream<Uint8Array>; stderr: ReadableStream<Uint8Array> },
  onStdout: (text: string) => void,
  onStderr: (text: string) => void,
): Promise<void> {
  const pump = async (stream: ReadableStream<Uint8Array>, add: (text: string) => void) => {
    const utf8 = new Utf8Stream();
    for await (const chunk of stream) add(utf8.push(chunk));
    add(utf8.end());
  };
  await Promise.all([pump(child.stdout, onStdout), pump(child.stderr, onStderr)]);
}
