// The Twemoji file name of an emoji (twemoji's `grabTheRightIcon`): its code points in lowercase hex joined by `-`,
// without U+FE0F unless the sequence has a zero-width joiner. Shared by the vendoring script and the renderer.
export function twemojiFile(emoji: string): string {
  const s = emoji.includes("‍") ? emoji : emoji.replace(/️/g, "");
  return Array.from(s, (c) => (c.codePointAt(0) ?? 0).toString(16)).join("-");
}
