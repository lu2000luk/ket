// A file's lines as a table (08 §13): line numbers that are links (`#L12`, shift-click for `#L12-L20`), optional
// Monaco highlighting and an optional blame gutter. shortcut: every line is a DOM row (files are capped at 5 MiB
// server-side); virtualize with @tanstack/react-virtual if huge files get slow.
import { FileText, Link2 } from "lucide-react";
import { type ReactNode, useEffect, useRef, useState } from "react";
import { ContextMenu, copyAction } from "@/components/ui/action-menu";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { highlightLines } from "./highlight";

export type LineRange = [number, number] | null;

/** `L12` or `L12-L20` (either order) as a range. */
export function parseLineHash(hash: string): LineRange {
  const m = /^#?L(\d+)(?:-L?(\d+))?$/.exec(hash);
  if (!m) return null;
  const a = Number(m[1]);
  const b = m[2] ? Number(m[2]) : a;
  return [Math.min(a, b), Math.max(a, b)];
}

export const lineHash = ([a, b]: [number, number]) => (a === b ? `L${a}` : `L${a}-L${b}`);

export function useHighlight(text: string | null, path: string) {
  // keyed by the input so a cached new file never paints with the previous file's lines
  const [state, setState] = useState<{ text: string; path: string; html: string[] | null }>();
  useEffect(() => {
    if (text === null) return;
    let live = true;
    highlightLines(text, path)
      .then((html) => live && setState({ text, path, html }))
      .catch(() => {});
    return () => {
      live = false;
    };
  }, [text, path]);
  return state && state.text === text && state.path === path ? state.html : null;
}

export function CodeView({
  label,
  lines,
  html,
  selected,
  onSelect,
  gutter,
}: {
  label: string;
  lines: string[];
  html: string[] | null;
  selected: LineRange;
  onSelect: (line: number, extend: boolean) => void;
  /** blame cells: content for the first line of each run, `null` for its other lines */
  gutter?: (line: number) => ReactNode | null;
}) {
  const body = useRef<HTMLTableSectionElement>(null);
  const first = selected?.[0];
  // set by a click here: that row is already under the pointer, so do not scroll it
  const clicked = useRef(false);
  // bring a linked line into view once the rows exist
  useEffect(() => {
    if (clicked.current) {
      clicked.current = false;
      return;
    }
    if (!first) return;
    body.current?.querySelector(`#L${first}`)?.scrollIntoView?.({ block: "center" });
  }, [first]);

  return (
    <div className="overflow-x-auto rounded-b-lg font-mono text-xs leading-5">
      <table aria-label={label} className="w-full border-collapse">
        <ContextMenu
          actions={({ target }) => {
            const n = Number(target.closest("tr[id]")?.id.slice(1));
            if (!n) return [];
            // on a line of the selected range, the whole range
            const at: [number, number] =
              selected && n >= selected[0] && n <= selected[1] ? selected : [n, n];
            const many = at[0] !== at[1];
            return [
              copyAction(
                "copy-lines",
                t(many ? "repo.copy_lines" : "repo.copy_line"),
                lines.slice(at[0] - 1, at[1]).join("\n"),
              ),
              {
                ...copyAction(
                  "copy-link",
                  t("menu.copy_link"),
                  new URL(`#${lineHash(at)}`, window.location.href).href,
                ),
                icon: <Link2 aria-hidden />,
              },
              "separator",
              {
                ...copyAction("copy-file", t("repo.copy_file"), lines.join("\n")),
                icon: <FileText aria-hidden />,
              },
            ];
          }}
          render={<tbody ref={body} />}
        >
          {lines.map((line, i) => {
            const n = i + 1;
            const on = selected !== null && n >= selected[0] && n <= selected[1];
            const g = gutter?.(n);
            return (
              <tr
                // biome-ignore lint/suspicious/noArrayIndexKey: lines are positional
                key={i}
                id={`L${n}`}
                className={cn(on && "bg-warning/16", gutter && g !== null && n > 1 && "border-t")}
              >
                {gutter && (
                  <td className="border-r px-2 align-top font-sans text-muted-foreground">
                    <div className="w-40 overflow-hidden sm:w-60">{g}</div>
                  </td>
                )}
                <td className="w-1 select-none whitespace-nowrap px-0 text-right align-top">
                  <a
                    href={`#L${n}`}
                    aria-label={t("repo.line", { n })}
                    aria-current={on ? "location" : undefined}
                    onClick={(e) => {
                      // let ctrl/cmd/middle-click open the line in a new tab
                      if (e.metaKey || e.ctrlKey || e.button !== 0) return;
                      e.preventDefault();
                      clicked.current = true;
                      onSelect(n, e.shiftKey);
                    }}
                    className="block px-3 text-muted-foreground/70 tabular-nums outline-none hover:text-foreground focus-visible:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                  >
                    {n}
                  </a>
                </td>
                {html?.[i] !== undefined ? (
                  <td
                    className="whitespace-pre pr-4 pl-2"
                    // biome-ignore lint/security/noDangerouslySetInnerHtml: Monaco's colorizer escapes the text
                    dangerouslySetInnerHTML={{ __html: html[i] }}
                  />
                ) : (
                  <td className="whitespace-pre pr-4 pl-2">{line}</td>
                )}
              </tr>
            );
          })}
        </ContextMenu>
      </table>
    </div>
  );
}
