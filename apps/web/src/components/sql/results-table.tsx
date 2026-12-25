// A SQL result grid (08 §2.3 client mode, ≤ 10 000 rows): a real <table> with spacer rows around the virtualized
// window, sticky header, aria-rowcount/rowindex over the full count.
import { useVirtualizer } from "@tanstack/react-virtual";
import { useRef } from "react";
import { cellText, isNumericType, type SqlResult } from "@/lib/sql";
import { cn } from "@/lib/utils";

const ROW = 36;

export function ResultsTable({ result, label }: { result: SqlResult; label: string }) {
  const scroller = useRef<HTMLElement>(null);
  const v = useVirtualizer({
    count: result.rows.length,
    getScrollElement: () => scroller.current,
    estimateSize: () => ROW,
    overscan: 10,
  });
  const measured = v.getVirtualItems();
  // no layout (first paint, a hidden tab, happy-dom): show a first window instead of nothing
  const items = measured.length
    ? measured
    : Array.from({ length: Math.min(result.rows.length, 50) }, (_, i) => ({
        key: i,
        index: i,
        start: i * ROW,
        end: (i + 1) * ROW,
      }));
  const top = items[0]?.start ?? 0;
  const bottom = v.getTotalSize() - (items.at(-1)?.end ?? 0);
  const numeric = result.columns.map((c) => isNumericType(c.type));

  return (
    <section
      ref={scroller}
      className="h-full overflow-auto rounded-md border"
      // biome-ignore lint/a11y/noNoninteractiveTabindex: a scrollable region must take keyboard focus to scroll
      tabIndex={0}
      aria-label={label}
    >
      <table className="w-full border-collapse text-sm" aria-rowcount={result.rows.length + 1}>
        <thead className="sticky top-0 z-10 bg-muted">
          <tr aria-rowindex={1}>
            {result.columns.map((c, i) => (
              <th
                // biome-ignore lint/suspicious/noArrayIndexKey: names repeat in joins (two `id` columns)
                key={i}
                scope="col"
                className={cn(
                  "whitespace-nowrap border-b px-3 py-2 font-medium",
                  numeric[i] ? "text-end" : "text-start",
                )}
              >
                {c.name} <span className="font-normal text-muted-foreground text-xs">{c.type}</span>
              </th>
            ))}
          </tr>
        </thead>
        <tbody className="font-mono">
          {top > 0 && (
            <tr aria-hidden style={{ height: top }}>
              <td colSpan={result.columns.length} />
            </tr>
          )}
          {items.map((it) => (
            <tr
              key={it.key}
              aria-rowindex={it.index + 2}
              className="border-b last:border-0"
              style={{ height: ROW }}
            >
              {result.rows[it.index].map((cell, ci) => (
                <td
                  // biome-ignore lint/suspicious/noArrayIndexKey: columns are positional
                  key={ci}
                  className={cn(
                    "max-w-96 truncate whitespace-nowrap px-3",
                    numeric[ci] && "text-end tabular-nums",
                    cell === null && "text-muted-foreground",
                  )}
                  title={cellText(cell)}
                >
                  {cell === null ? "NULL" : cellText(cell)}
                </td>
              ))}
            </tr>
          ))}
          {bottom > 0 && (
            <tr aria-hidden style={{ height: bottom }}>
              <td colSpan={result.columns.length} />
            </tr>
          )}
        </tbody>
      </table>
    </section>
  );
}
