// The script and hook runner panel (30 §8.6): the code, the hook's ctx fixture and the mocked world, then what the
// run did (result, effects, logs, bridge calls with their timing, fetches, triggered events, User Store). Runs in a
// worker with the real script shim; nothing leaves the browser.
import { useEffect, useId, useMemo, useState } from "react";
import type { SlotSpec } from "../components/article.tsx";
import { mock } from "../mock/client.ts";
import { RUN_LIMIT_MS, type RunOutcome, run } from "../runner/client.ts";
import type { Family, Run, WorldSpec } from "../runner/core.ts";
import { type Example, type Fixture, fixturesFor } from "../runner/presets.ts";
import { tryitData } from "./data.ts";
import { Code, JsonTree, Labeled, PanelHead, Tabs } from "./ui.tsx";

type Spec = Extract<SlotSpec, { kind: "script" }>;
type Obj = Record<string, unknown>;

const familyOf = (hook = "") => hook.replace(/:.*$/, "").replace(/\.background$/, "");
const json = (v: unknown) => JSON.stringify(v, null, 2);
const secs = (ms: number) => (ms >= 1000 ? `${ms / 1000} s` : `${ms} ms`);

interface Setup {
  families: Family[];
  example: Example | null;
  fixtures: Fixture[];
  code: string;
  world: WorldSpec;
}

/** A runnable example with a preset (owner examples, recipes) wins over the page's snippet: the snippet's own file,
 * or on the hooks page the hook family's. */
async function setup(spec: Spec): Promise<Setup> {
  const [{ families }, examples] = await Promise.all([tryitData("hooks"), tryitData("examples")]);
  const example =
    examples.find((e) =>
      spec.source
        ? e.file === spec.source
        : spec.mode === "hook" && familyOf(e.hook) === familyOf(spec.hook),
    ) ?? null;
  const hook = example?.hook ?? spec.hook;
  return {
    families,
    example,
    fixtures: hook ? fixturesFor(hook, families, example ?? undefined) : [],
    code: example?.code ?? spec.code,
    world: example?.world ?? {},
  };
}

type View = "Code" | "Context" | "Mocks";

export default function ScriptPanel({ spec, onClose }: { spec: Spec; onClose: () => void }) {
  const id = useId();
  const [s, setS] = useState<Setup | null>(null);
  const [failed, setFailed] = useState(false);
  const [generation, setGeneration] = useState(0);
  const [view, setView] = useState<View>("Code");
  useEffect(() => {
    setup(spec).then(setS, () => setFailed(true));
  }, [spec]);
  const reset = async () => {
    await mock.reset().catch(() => {});
    setView("Code");
    setGeneration((g) => g + 1);
  };
  const views: View[] = s?.fixtures.length ? ["Code", "Context", "Mocks"] : ["Code", "Mocks"];
  return (
    <section className="tryit-panel" aria-label="Try it">
      <PanelHead onReset={reset} onClose={onClose}>
        <Tabs id={`${id}-view`} items={views} value={view} onChange={setView} />
      </PanelHead>
      {failed ? (
        <p className="tp-empty">The runner did not start.</p>
      ) : !s ? (
        <div className="tp-loading" aria-busy="true" />
      ) : (
        <Runner key={generation} spec={spec} setup={s} view={view} />
      )}
    </section>
  );
}

function Runner({ spec, setup: s, view }: { spec: Spec; setup: Setup; view: View }) {
  const [code, setCode] = useState(s.code);
  const [fixture, setFixture] = useState(0);
  const [ctxText, setCtxText] = useState(() => json(s.fixtures[0]?.ctx ?? {}));
  const [worldText, setWorldText] = useState(() => json(s.world));
  const [hook, setHook] = useState(s.example?.hook ?? spec.hook ?? "");
  const [hooks, setHooks] = useState<string[]>([]);
  const [out, setOut] = useState<RunOutcome | null>(null);
  const [busy, setBusy] = useState(false);

  const parsed = useMemo(() => {
    const errors: Record<string, string> = {};
    const read = (name: string, text: string): Obj => {
      try {
        const v = JSON.parse(text || "{}");
        if (v && typeof v === "object" && !Array.isArray(v)) return v;
        errors[name] = "must be a JSON object";
      } catch (e) {
        errors[name] = (e as Error).message;
      }
      return {};
    };
    return { ctx: read("ctx", ctxText), world: read("world", worldText), errors };
  }, [ctxText, worldText]);
  const invalid = Object.keys(parsed.errors).length > 0;
  const fam = s.families.find((f) => f.id === familyOf(hook));
  const deadline = fam?.sync.default_timeout_ms ?? 5000;

  const pick = (i: number) => {
    setFixture(i);
    setCtxText(json(s.fixtures[i]?.ctx ?? {}));
  };
  const go = async () => {
    if (invalid) return;
    setBusy(true);
    const r = await run({
      code,
      mode: s.example ? "hook" : spec.mode,
      hook: hook || undefined,
      ctx: parsed.ctx,
      world: parsed.world as WorldSpec,
      families: s.families,
      deadlineMs: Math.min(deadline, RUN_LIMIT_MS),
    });
    if ("run" in r && r.run.hooks.length) {
      setHooks(r.run.hooks);
      if (r.run.hook) setHook(r.run.hook);
    }
    setOut(r);
    setBusy(false);
  };

  return (
    <div className="tp-body">
      <form
        className="tp-form"
        onSubmit={(e) => {
          e.preventDefault();
          void go();
        }}
      >
        {view === "Code" && (
          <textarea
            className="tp-editor"
            aria-label="Code"
            value={code}
            rows={Math.min(24, Math.max(6, code.split("\n").length + 1))}
            spellCheck={false}
            onChange={(e) => setCode(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) {
                e.preventDefault();
                void go();
              }
            }}
          />
        )}
        {view === "Context" && (
          <>
            {s.fixtures.length > 1 && (
              <Labeled label="Fixture">
                <select value={fixture} onChange={(e) => pick(Number(e.target.value))}>
                  {s.fixtures.map((f, i) => (
                    <option key={f.name} value={i}>
                      {f.name}
                    </option>
                  ))}
                </select>
              </Labeled>
            )}
            <JsonArea label="ctx" value={ctxText} error={parsed.errors.ctx} onChange={setCtxText} />
          </>
        )}
        {view === "Mocks" && (
          <JsonArea
            label="World"
            value={worldText}
            error={parsed.errors.world}
            onChange={setWorldText}
          />
        )}
        <div className="tp-actions">
          <button type="submit" className="tp-primary" disabled={busy || invalid}>
            Run
          </button>
          {hooks.length > 1 ? (
            <select
              className="tp-inline"
              aria-label="Hook"
              value={hook}
              onChange={(e) => setHook(e.target.value)}
            >
              {hooks.map((h) => (
                <option key={h} value={h}>
                  {h}
                </option>
              ))}
            </select>
          ) : hook ? (
            <code className="tp-meta">{hook}</code>
          ) : null}
        </div>
      </form>
      {out && <Output out={out} deadline={deadline} />}
    </div>
  );
}

function JsonArea({
  label,
  value,
  error,
  onChange,
}: {
  label: string;
  value: string;
  error?: string;
  onChange: (v: string) => void;
}) {
  const id = useId();
  return (
    <div className="tp-field" data-wide="">
      <label htmlFor={id}>
        <code>{label}</code>
        <span className="tp-type">JSON</span>
      </label>
      <textarea
        id={id}
        className="tp-editor"
        value={value}
        rows={Math.min(18, Math.max(4, value.split("\n").length))}
        spellCheck={false}
        aria-invalid={error ? true : undefined}
        onChange={(e) => onChange(e.target.value)}
      />
      {error && <span className="tp-error">{error}</span>}
    </div>
  );
}

const STATUS: Record<Run["status"], [string, string]> = {
  ok: ["ok", "ok"],
  error: ["error", "bad"],
  effect_rejected: ["effect rejected", "bad"],
};

function Output({ out, deadline }: { out: RunOutcome; deadline: number }) {
  const id = useId();
  const r = "run" in out ? out.run : null;
  const sections = r
    ? (
        [
          ["Result", true],
          [`Effects ${r.effects.length}`, r.effects.length > 0],
          [`Events ${r.triggered.length}`, r.triggered.length > 0],
          [`Logs ${r.logs.length}`, r.logs.length > 0],
          [`Bridge ${r.spans.length}`, r.spans.length > 0],
          [`Fetches ${r.fetches.length}`, r.fetches.length > 0],
          ["User Store", Object.keys(r.kv).length > 0],
        ] as const
      )
        .filter(([, on]) => on)
        .map(([l]) => l)
    : [];
  const [view, setView] = useState("Result");
  const cur = sections.find((x) => x.split(" ")[0] === view.split(" ")[0]) ?? "Result";
  if (!r)
    return (
      <div className="tp-answer" aria-live="polite">
        <div className="tp-answer-head">
          <span className="tp-status tp-status-bad">stopped</span>
          <span className="tp-meta">
            after {secs(RUN_LIMIT_MS)}; the hook's deadline is {secs(deadline)}
          </span>
        </div>
      </div>
    );
  const [label, tone] = STATUS[r.status];
  return (
    <div className="tp-answer" aria-live="polite">
      <div className="tp-answer-head">
        <span className={`tp-status tp-status-${tone}`}>{label}</span>
        <span className="tp-meta">{r.ms} ms</span>
        {sections.length > 1 && (
          <Tabs id={`${id}-out`} items={sections} value={cur} onChange={setView} small />
        )}
      </div>
      {r.error && (
        <p className="tp-error">
          {r.error.name}
          {r.error.code ? ` (${r.error.code})` : ""}: {r.error.message}
          {r.error.line
            ? ` · line ${r.error.line}${r.error.column ? `:${r.error.column}` : ""}`
            : ""}
        </p>
      )}
      {cur === "Result" && <JsonTree value={r.result} />}
      {cur.startsWith("Effects") && <JsonTree value={r.effects} />}
      {cur.startsWith("Events") && <JsonTree value={r.triggered} collapseAt={2} />}
      {cur.startsWith("Logs") && (
        <pre className="tp-pre">{r.logs.map((l) => `${l.lvl.padEnd(5)} ${l.msg}`).join("\n")}</pre>
      )}
      {cur.startsWith("Bridge") && (
        <table className="tp-table">
          <thead>
            <tr>
              <th>Op</th>
              <th>Status</th>
              <th>Start</th>
              <th>Time</th>
            </tr>
          </thead>
          <tbody>
            {r.spans.map((sp, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: spans have no id and never reorder
              <tr key={i}>
                <td>
                  <code>{sp.op}</code>
                </td>
                <td className={sp.status === "ok" ? "" : "tp-status-bad"}>{sp.status}</td>
                <td>{(sp.start_offset_us / 1000).toFixed(1)} ms</td>
                <td>{(sp.dur_us / 1000).toFixed(1)} ms</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
      {cur.startsWith("Fetches") && (
        <Code
          tabs={r.fetches.map((f, i) => ({
            id: String(i),
            label: `${f.method} ${new URL(f.url, "https://x.invalid").host || f.url}`,
            code: `${f.method} ${f.url}\n${Object.entries(f.headers)
              .map(([k, v]) => `${k}: ${v}`)
              .join("\n")}${f.body ? `\n\n${f.body}` : ""}`,
          }))}
        />
      )}
      {cur === "User Store" && <JsonTree value={r.kv} />}
    </div>
  );
}
