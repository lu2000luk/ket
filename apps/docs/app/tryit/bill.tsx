// The `bill.toml` panel (30 §8.8): the page's bill, editable, checked as `ket-setup` checks it, and the Docker
// commands its dry run would print.
import { useDeferredValue, useId, useMemo, useState } from "react";
import type { SlotSpec } from "../components/article.tsx";
import { checkBill, startBill } from "./bill-check.ts";
import { Code, PanelHead, Tabs } from "./ui.tsx";

type Spec = Extract<SlotSpec, { kind: "bill" }>;
const VIEWS = ["Check", "Docker"] as const;

export default function BillPanel({ spec, onClose }: { spec: Spec; onClose: () => void }) {
  const id = useId();
  const [view, setView] = useState<(typeof VIEWS)[number]>("Check");
  const start = startBill(spec.text);
  const [text, setText] = useState(start);
  const checked = useDeferredValue(text);
  const r = useMemo(() => checkBill(checked), [checked]);
  return (
    <section className="tryit-panel" aria-label="Try it">
      <PanelHead
        onReset={() => {
          setText(start);
          setView("Check");
        }}
        onClose={onClose}
      >
        <Tabs id={`${id}-view`} items={VIEWS} value={view} onChange={setView} />
      </PanelHead>
      <div className="tp-body">
        {view === "Check" && (
          <textarea
            className="tp-editor"
            aria-label="bill.toml"
            value={text}
            rows={Math.min(24, Math.max(8, text.split("\n").length))}
            spellCheck={false}
            aria-invalid={r.ok ? undefined : true}
            onChange={(e) => setText(e.target.value)}
          />
        )}
        {(view === "Check" || !r.ok) && (
          <div className="tp-answer" aria-live="polite">
            <div className="tp-answer-head">
              {r.ok ? (
                <>
                  <span className="tp-status tp-status-ok">valid</span>
                  <span className="tp-meta">
                    {r.name} · {r.image}
                  </span>
                </>
              ) : (
                <>
                  <span className="tp-status tp-status-bad">exit {r.exit}</span>
                  {r.line ? <span className="tp-meta">line {r.line}</span> : null}
                </>
              )}
            </div>
            {!r.ok && <pre className="tp-pre">✖ {r.message}</pre>}
          </div>
        )}
        {view === "Docker" && r.ok && (
          <Code
            tabs={[
              {
                id: "plan",
                label: "ket-setup --bill bill.toml --dry-run",
                code: r.lines.join("\n"),
              },
            ]}
          />
        )}
      </div>
    </section>
  );
}
