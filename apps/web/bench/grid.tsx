// UP11 grid harness page: TanStack Virtual over 100k rows, real <table> with spacer rows (08 §2.3).
import { useVirtualizer } from "@tanstack/react-virtual";
import { useRef } from "react";
import { createRoot } from "react-dom/client";

const rows = Array.from({ length: 100_000 }, (_, i) => ({
  id: i,
  name: `row ${i}`,
  v: (i * 7919) % 1000,
}));

// shortcut: rows rendered straight from data; the Table v9 row model is wired in the real <DataGrid> (roadmap).
function Grid() {
  const ref = useRef<HTMLDivElement>(null);
  const v = useVirtualizer({
    count: rows.length,
    getScrollElement: () => ref.current,
    estimateSize: () => 36,
    overscan: 10,
  });
  const items = v.getVirtualItems();
  const top = items[0]?.start ?? 0;
  const bottom = v.getTotalSize() - (items.at(-1)?.end ?? 0);
  return (
    <div ref={ref} id="scroller" style={{ height: 600, overflow: "auto" }}>
      <table aria-rowcount={rows.length}>
        <tbody>
          <tr style={{ height: top }} />
          {items.map((it) => (
            <tr key={it.key} aria-rowindex={it.index + 1} style={{ height: 36 }}>
              <td>{rows[it.index].id}</td>
              <td>{rows[it.index].name}</td>
              <td>{rows[it.index].v}</td>
            </tr>
          ))}
          <tr style={{ height: bottom }} />
        </tbody>
      </table>
    </div>
  );
}

createRoot(document.getElementById("root") as HTMLElement).render(<Grid />);
