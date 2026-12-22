// A number that changed rolls its new digits in (DESIGN.md "Motion"): only the characters that differ move, counted
// from the right so 999 → 1,000 keeps its places. The first value is plain text, so nothing moves on load.
import { useState } from "react";

export function NumberRoll({ children: text }: { children: string }) {
  const [shown, setShown] = useState<{ text: string; from: string | null }>({ text, from: null });
  if (shown.text !== text) setShown({ text, from: shown.text });
  if (shown.from === null || shown.text !== text) return text;
  const chars = [...text];
  const before = [...shown.from];
  return (
    <>
      <span className="sr-only">{text}</span>
      <span aria-hidden>
        {chars.map((c, i) => {
          const place = chars.length - i;
          // the key holds the character: a new one is a new element, which starts below and springs into place
          return (
            <span
              key={`${place}${c}`}
              className={
                before[before.length - place] === c
                  ? undefined
                  : "spring-bouncy inline-block transition-[translate,opacity] starting:translate-y-1/2 starting:opacity-0"
              }
            >
              {c}
            </span>
          );
        })}
      </span>
    </>
  );
}
