// The `.env` panel of the env vars page (30 §8.8): a pasted `.env` checked line by line against the catalog, and
// the configuration Ket would run with.
import { useDeferredValue, useEffect, useId, useMemo, useState } from "react";
import type { EnvVar } from "./build.ts";
import { tryitData } from "./data.ts";
import { checkEnv } from "./env-check.ts";
import { PanelHead, Tabs } from "./ui.tsx";

const SAMPLE = `KET_PUBLIC_URL=https://ket.example.com
KET_SECRETS_DIR=/run/ket-secrets
KET_APP_DB_URL=file:/var/lib/ket/app.db
KET_ANALYTICS_DB=duckdb
KET_HTTP_PORT=80800
`;
const VIEWS = ["Check", "Effective"] as const;

export default function EnvPanel({ onClose }: { onClose: () => void }) {
  const id = useId();
  const [vars, setVars] = useState<EnvVar[] | null>(null);
  const [failed, setFailed] = useState(false);
  const [view, setView] = useState<(typeof VIEWS)[number]>("Check");
  const [text, setText] = useState(SAMPLE);
  const checked = useDeferredValue(text);
  useEffect(() => {
    tryitData("config").then(
      (c) => setVars(c.vars),
      () => setFailed(true),
    );
  }, []);
  const r = useMemo(() => (vars ? checkEnv(checked, vars) : null), [checked, vars]);
  const errors = r?.problems.filter((p) => p.level === "error").length ?? 0;
  return (
    <section className="tryit-panel" aria-label="Try it">
      <PanelHead
        onReset={() => {
          setText(SAMPLE);
          setView("Check");
        }}
        onClose={onClose}
      >
        <Tabs id={`${id}-view`} items={VIEWS} value={view} onChange={setView} />
      </PanelHead>
      {failed ? (
        <p className="tp-empty">The catalog did not load.</p>
      ) : !r ? (
        <div className="tp-loading" aria-busy="true" />
      ) : view === "Check" ? (
        <div className="tp-body">
          <textarea
            className="tp-editor"
            aria-label=".env"
            value={text}
            rows={Math.min(20, Math.max(6, text.split("\n").length))}
            spellCheck={false}
            onChange={(e) => setText(e.target.value)}
          />
          <div className="tp-answer" aria-live="polite">
            <div className="tp-answer-head">
              <span
                className={`tp-status tp-status-${errors ? "bad" : r.problems.length ? "warn" : "ok"}`}
              >
                {errors
                  ? `${errors} error${errors > 1 ? "s" : ""}`
                  : r.problems.length
                    ? "warnings"
                    : "valid"}
              </span>
            </div>
            {r.problems.length > 0 && (
              <ul className="tp-problems">
                {r.problems.map((p, i) => (
                  // biome-ignore lint/suspicious/noArrayIndexKey: one row per finding, recomputed whole
                  <li key={i} data-level={p.level}>
                    <span className="tp-meta">{p.line ? `line ${p.line}` : "missing"}</span>
                    {p.name && <code>{p.name}</code>}
                    <span>{p.message}</span>
                  </li>
                ))}
              </ul>
            )}
          </div>
        </div>
      ) : (
        <div className="tp-body tp-scroll">
          <table className="tp-table">
            <thead>
              <tr>
                <th>Variable</th>
                <th>Value</th>
              </tr>
            </thead>
            <tbody>
              {r.effective.map((e) => (
                <tr key={e.name}>
                  <td>
                    <code>{e.name}</code>
                  </td>
                  <td data-default={e.source === "default" ? "" : undefined}>
                    <code>{e.secret && e.source === "set" ? "••••••" : e.value}</code>
                    {e.source === "default" && <span className="tp-meta"> default</span>}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}
