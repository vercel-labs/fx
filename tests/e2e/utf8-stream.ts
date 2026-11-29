// Decodes one byte stream as UTF-8 across its chunks, for the process readers
// in tests/tla/drivers/ and tests/e2e/.

export class Utf8Stream {
  push(chunk: Uint8Array): string {
    return new TextDecoder().decode(chunk);
  }

  end(): string {
    return "";
  }
}
