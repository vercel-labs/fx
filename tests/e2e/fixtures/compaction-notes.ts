/**
 * A fake model's compaction notes in the form fx asks for: `text` as the
 * in-between notes of every turn a request can list, and of the turn in
 * progress. fx keeps the notes of only the turns it asked for, so one reply
 * fits any compaction and leaves no turn to ask about again. fx does not save
 * a reply in another form, such as a refusal, as notes (FXC-2040).
 */
export function compactionNotes(text: string, turns = 40): string {
  const headings = Array.from({ length: turns }, (_, index) => `Turn ${index + 1}\nIn between: ${text}`);
  return [...headings, `Turn in progress\nIn between: ${text}`].join("\n\n");
}
