// Annotation text is inline Markdown (22 §19): bold, italics, code and links, nothing else. Text of other tools
// (Grafana, scripts) comes through here too, so it is built as elements and never as HTML.
import type { ReactNode } from "react";

const INLINE =
  /`([^`\n]+)`|\*\*(.+?)\*\*|__(.+?)__|\*([^*\s](?:[^*\n]*[^*\s])?)\*|\b_([^_\s](?:[^_\n]*[^_\s])?)_\b|\[([^\]\n]+)\]\((https?:\/\/[^\s)]+)\)/;

export function InlineMarkdown({ text }: { text: string }): ReactNode {
  const out: ReactNode[] = [];
  let rest = text;
  while (rest) {
    const m = INLINE.exec(rest);
    if (!m) {
      out.push(rest);
      break;
    }
    if (m.index > 0) out.push(rest.slice(0, m.index));
    const key = out.length;
    const [all, code, bold, bold2, it, it2, label, href] = m;
    if (code)
      out.push(
        <code key={key} className="rounded bg-muted px-1 text-mono">
          {code}
        </code>,
      );
    else if (bold ?? bold2)
      out.push(
        <strong key={key} className="font-semibold">
          <InlineMarkdown text={(bold ?? bold2) as string} />
        </strong>,
      );
    else if (it ?? it2)
      out.push(
        <em key={key}>
          <InlineMarkdown text={(it ?? it2) as string} />
        </em>,
      );
    else
      out.push(
        <a
          key={key}
          href={href}
          target="_blank"
          rel="noreferrer"
          className="rounded-sm underline underline-offset-2 outline-none focus-visible:ring-2 focus-visible:ring-ring"
        >
          {label}
        </a>,
      );
    rest = rest.slice(m.index + all.length);
  }
  return out;
}

/** The text without its marks, for names and one-line cells. */
export function plainText(text: string): string {
  let rest = text;
  let out = "";
  for (let m = INLINE.exec(rest); m; m = INLINE.exec(rest)) {
    out += rest.slice(0, m.index) + (m[1] ?? plainText(m[2] ?? m[3] ?? m[4] ?? m[5] ?? m[6] ?? ""));
    rest = rest.slice(m.index + m[0].length);
  }
  return out + rest;
}
