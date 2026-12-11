// The try-it panel (30 §8.4, §8.5): a REST tab (generated form, options, answer, code samples) and an MCP tab
// (tools/call and tools/list against the shim, the confirmation flow, client configs). Both talk to the in-browser
// mock only; this chunk and the worker load when a reader opens the first panel.
import { Check, ChevronRight, Copy, RotateCcw, X } from "lucide-react";
import {
  type KeyboardEvent,
  type ReactNode,
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
} from "react";
import { mock, type Started, type ToolInfo } from "../mock/client.ts";
import type { MockResponse } from "../mock/engine.ts";
import { type Field, fieldText, formInput } from "../mock/fields.ts";
import { toRequest } from "../mock/request.ts";
import type { Obj } from "../mock/types.ts";
import type { Described } from "../mock/worker.ts";
import { codeSample, mcpSnippets, SAMPLE_LANGS, type SampleLang } from "./samples.ts";

export interface PanelSpec {
  /** an Op page or a `tryit op=` fence */
  op?: string;
  /** a toolset page: its tools */
  toolset?: string;
  /** the fence's body: the request to start from */
  prefill?: Obj;
}

const KEYS = [
  ["ket_sk_mock", "Secret key"],
  ["ket_sk_mock_other_env", "Secret key, other environment"],
  ["ket_pat_mock", "Member token"],
  ["", "No key"],
] as const;
const LATENCY = [0, 300, 1000, 3000];
const STATUS: Record<number, string> = {
  200: "OK",
  400: "Bad Request",
  401: "Unauthorized",
  403: "Forbidden",
  404: "Not Found",
  405: "Method Not Allowed",
  408: "Request Timeout",
  409: "Conflict",
  410: "Gone",
  413: "Payload Too Large",
  422: "Unprocessable Content",
  429: "Too Many Requests",
  500: "Internal Server Error",
  502: "Bad Gateway",
  503: "Service Unavailable",
  504: "Gateway Timeout",
};

export default function Panel({ spec, onClose }: { spec: PanelSpec; onClose: () => void }) {
  const [started, setStarted] = useState<Started | null>(null);
  const [failed, setFailed] = useState(false);
  const [generation, setGeneration] = useState(0);
  useEffect(() => {
    mock.start().then(setStarted, () => setFailed(true));
  }, []);
  const tool = spec.op ? started?.tools.find((t) => t.op === spec.op) : undefined;
  const tabs: ("REST" | "MCP")[] = spec.op ? (tool ? ["REST", "MCP"] : ["REST"]) : ["MCP"];
  const [tab, setTab] = useState<"REST" | "MCP">(tabs[0]);
  const id = useId();

  const reset = async () => {
    await mock.reset();
    setGeneration((g) => g + 1);
  };

  return (
    <section className="tryit-panel" aria-label="Try it">
      <div className="tp-head">
        <Tabs id={`${id}-tab`} items={tabs} value={tab} onChange={setTab} />
        <span className="tp-mock" title="Answers come from an in-browser mock; nothing is sent">
          Mock
        </span>
        <button
          type="button"
          className="tp-icon"
          aria-label="Reset the mock"
          title="Reset"
          onClick={reset}
        >
          <RotateCcw size={14} />
        </button>
        <button
          type="button"
          className="tp-icon"
          aria-label="Close"
          title="Close"
          onClick={onClose}
        >
          <X size={14} />
        </button>
      </div>
      {failed ? (
        <p className="tp-empty">The mock did not start.</p>
      ) : !started ? (
        <div className="tp-loading" aria-busy="true" />
      ) : tab === "REST" && spec.op ? (
        <Rest key={generation} op={spec.op} prefill={spec.prefill} />
      ) : (
        <Mcp
          key={generation}
          started={started}
          tools={
            tool
              ? [tool.name]
              : started.tools.filter((t) => t.toolset === spec.toolset).map((t) => t.name)
          }
          toolset={tool?.toolset ?? spec.toolset}
        />
      )}
    </section>
  );
}

// -- REST -----------------------------------------------------------------------------------------------------------

function Rest({ op, prefill }: { op: string; prefill?: Obj }) {
  const [d, setD] = useState<Described | null>(null);
  const [values, setValues] = useState<Record<string, string>>({});
  const [key, setKey] = useState<string>("ket_sk_mock");
  const [error, setError] = useState("");
  const [latency, setLatency] = useState(0);
  const [idem, setIdem] = useState("");
  const [res, setRes] = useState<{ r: MockResponse; ms: number } | null>(null);
  const [busy, setBusy] = useState(false);
  const formId = useId();

  useEffect(() => {
    let live = true;
    mock.describe(op).then((x) => {
      if (!live) return;
      setD(x);
      const start = prefill ?? x.example;
      setValues(
        Object.fromEntries(
          x.fields.map((f) => [
            f.name,
            fieldText(f, start[f.name] ?? (f.required ? f.default : undefined)),
          ]),
        ),
      );
    });
    return () => {
      live = false;
    };
  }, [op, prefill]);

  const parsed = useMemo(() => (d ? formInput(d.fields, values) : null), [d, values]);
  if (!d || !parsed) return <div className="tp-loading" aria-busy="true" />;
  const hasBody = !["GET", "DELETE"].includes(d.op.method);

  const send = async () => {
    if (Object.keys(parsed.errors).length) return;
    setBusy(true);
    const t0 = performance.now();
    const req = toRequest(d.op, parsed.input);
    const headers: Record<string, string> = { accept: "application/json" };
    if (key) headers.authorization = `Bearer ${key}`;
    if (req.body) headers["content-type"] = "application/json";
    if (hasBody && idem) headers["idempotency-key"] = idem;
    const r = await mock.rest(
      {
        method: req.method,
        url: req.url,
        headers,
        body: req.body ? JSON.stringify(req.body) : undefined,
      },
      { error: error || undefined, latency },
    );
    setRes({ r, ms: Math.round(performance.now() - t0) });
    setBusy(false);
  };

  return (
    <div className="tp-body">
      <form
        id={formId}
        className="tp-form"
        onSubmit={(e) => {
          e.preventDefault();
          void send();
        }}
      >
        <FieldList
          fields={d.fields}
          values={values}
          errors={parsed.errors}
          onChange={setValues}
          keep={prefill}
        />
        <details className="tp-options">
          <summary>
            <ChevronRight size={14} />
            Options
          </summary>
          <div className="tp-grid">
            <Labeled label="Key">
              <select value={key} onChange={(e) => setKey(e.target.value)}>
                {KEYS.map(([v, l]) => (
                  <option key={v} value={v}>
                    {l}
                  </option>
                ))}
              </select>
            </Labeled>
            <Labeled label="Answer">
              <select value={error} onChange={(e) => setError(e.target.value)}>
                <option value="">As the API answers</option>
                {d.op.errors.map((c) => (
                  <option key={c} value={c}>
                    {c}
                  </option>
                ))}
              </select>
            </Labeled>
            <Labeled label="Latency">
              <select value={latency} onChange={(e) => setLatency(Number(e.target.value))}>
                {LATENCY.map((ms) => (
                  <option key={ms} value={ms}>
                    {ms ? `${ms} ms` : "None"}
                  </option>
                ))}
              </select>
            </Labeled>
            {hasBody && (
              <Labeled label="Idempotency-Key">
                <input
                  value={idem}
                  onChange={(e) => setIdem(e.target.value)}
                  placeholder="order-1001"
                  spellCheck={false}
                />
              </Labeled>
            )}
          </div>
        </details>
        <div className="tp-actions">
          <button
            type="submit"
            className="tp-primary"
            disabled={busy || Object.keys(parsed.errors).length > 0}
          >
            Send
          </button>
        </div>
      </form>
      {res && <Answer r={res.r} ms={res.ms} />}
      <Code
        tabs={SAMPLE_LANGS.map((l) => ({
          id: l.id,
          label: l.label,
          code: codeSample(l.id as SampleLang, d.op, parsed.input, {
            idempotencyKey: hasBody ? idem || undefined : undefined,
            public: d.op.public,
          }),
        }))}
      />
    </div>
  );
}

function Answer({ r, ms }: { r: MockResponse; ms: number }) {
  const [view, setView] = useState<"Body" | "Headers">("Body");
  const id = useId();
  const tone = r.status < 300 ? "ok" : r.status < 500 ? "warn" : "bad";
  return (
    <div className="tp-answer" aria-live="polite">
      <div className="tp-answer-head">
        <span className={`tp-status tp-status-${tone}`}>
          {r.status} {STATUS[r.status] ?? ""}
        </span>
        <span className="tp-meta">{ms} ms</span>
        <Tabs
          id={`${id}-view`}
          items={["Body", "Headers"] as const}
          value={view}
          onChange={setView}
          small
        />
      </div>
      {view === "Body" ? (
        typeof r.body === "string" ? (
          <pre className="tp-pre">{r.body || " "}</pre>
        ) : (
          <JsonTree value={r.body} />
        )
      ) : (
        <dl className="tp-headers">
          {Object.entries(r.headers).map(([k, v]) => (
            <div key={k}>
              <dt>{k}</dt>
              <dd>{v}</dd>
            </div>
          ))}
        </dl>
      )}
    </div>
  );
}

// -- MCP ------------------------------------------------------------------------------------------------------------

const CALL = "tools/call";
const LIST = "tools/list";

function Mcp({ started, tools, toolset }: { started: Started; tools: string[]; toolset?: string }) {
  const [method, setMethod] = useState<typeof CALL | typeof LIST>(tools.length ? CALL : LIST);
  const [version, setVersion] = useState(started.versions[0] ?? "2026-07-28");
  const [name, setName] = useState(tools[0] ?? "");
  const [info, setInfo] = useState<ToolInfo | null>(null);
  const [values, setValues] = useState<Record<string, string>>({});
  const [sets, setSets] = useState(toolset ?? "core");
  const [readOnly, setReadOnly] = useState(false);
  const [sent, setSent] = useState<{ req: Obj; res: Obj | null } | null>(null);
  const [busy, setBusy] = useState(false);
  const seq = useRef(0);
  const id = useId();

  useEffect(() => {
    if (!name) return;
    let live = true;
    mock.tool(name).then((t) => {
      if (!live) return;
      setInfo(t);
      setValues(Object.fromEntries(t.fields.map((f) => [f.name, fieldText(f, t.example[f.name])])));
    });
    return () => {
      live = false;
    };
  }, [name]);

  const parsed = useMemo(() => (info ? formInput(info.fields, values) : null), [info, values]);
  const ctx = () => ({
    era: version >= "2026" ? ("modern" as const) : ("legacy" as const),
    version,
    toolsets:
      method === LIST
        ? sets
            .split(",")
            .map((s) => s.trim())
            .filter(Boolean)
        : ("all" as const),
    readOnly,
  });
  const rpc = async (m: string, params: Obj) => {
    setBusy(true);
    const req = { jsonrpc: "2.0", id: ++seq.current, method: m, params };
    const res = await mock.mcp(req, ctx());
    setSent({ req, res });
    setBusy(false);
    return res;
  };
  const call = (extra: Obj = {}) => rpc(CALL, { name, arguments: { ...parsed?.input, ...extra } });

  const result = (sent?.res?.result ?? null) as Obj | null;
  const sc = (result?.structuredContent ?? null) as Obj | null;
  const proposal =
    result?.isError && sc?.code === "confirmation_required" ? String(sc.proposal_id) : null;
  const decide = async (approve: boolean) => {
    if (!proposal) return;
    await mock.decide(proposal, approve);
    await call({ confirmation_id: proposal });
  };

  return (
    <div className="tp-body">
      <form
        className="tp-form"
        onSubmit={(e) => {
          e.preventDefault();
          void (method === CALL ? call() : rpc(LIST, {}));
        }}
      >
        <div className="tp-grid">
          <Labeled label="Method">
            <select value={method} onChange={(e) => setMethod(e.target.value as typeof CALL)}>
              {tools.length > 0 && <option value={CALL}>{CALL}</option>}
              <option value={LIST}>{LIST}</option>
            </select>
          </Labeled>
          <Labeled label="Protocol">
            <select value={version} onChange={(e) => setVersion(e.target.value)}>
              {started.versions.map((v) => (
                <option key={v} value={v}>
                  {v}
                </option>
              ))}
            </select>
          </Labeled>
          {method === CALL && tools.length > 1 && (
            <Labeled label="Tool">
              <select value={name} onChange={(e) => setName(e.target.value)}>
                {tools.map((t) => (
                  <option key={t} value={t}>
                    {t}
                  </option>
                ))}
              </select>
            </Labeled>
          )}
          {method === LIST && (
            <>
              <Labeled label="Toolsets">
                <input
                  value={sets}
                  onChange={(e) => setSets(e.target.value)}
                  placeholder="core"
                  spellCheck={false}
                />
              </Labeled>
              <label className="tp-check">
                <input
                  type="checkbox"
                  checked={readOnly}
                  onChange={(e) => setReadOnly(e.target.checked)}
                />
                Read only
              </label>
            </>
          )}
        </div>
        {method === CALL && info && parsed && (
          <FieldList
            fields={info.fields.filter((f) => f.name !== "confirmation_id")}
            values={values}
            errors={parsed.errors}
            onChange={setValues}
          />
        )}
        <div className="tp-actions">
          <button
            type="submit"
            className="tp-primary"
            disabled={
              busy || (method === CALL && (!parsed || Object.keys(parsed.errors).length > 0))
            }
          >
            {method === CALL ? "Call" : "List"}
          </button>
          {method === CALL && <code className="tp-meta">{name}</code>}
        </div>
      </form>
      {sent && (
        <div className="tp-answer" aria-live="polite">
          {proposal && (
            <div className="tp-confirm">
              <span>Needs a member's approval</span>
              <button
                type="button"
                className="tp-secondary"
                onClick={() => void decide(true)}
                disabled={busy}
              >
                Approve
              </button>
              <button
                type="button"
                className="tp-secondary"
                onClick={() => void decide(false)}
                disabled={busy}
              >
                Reject
              </button>
            </div>
          )}
          {method === LIST && Array.isArray(result?.tools) && (
            <div className="tp-answer-head">
              <span className="tp-meta">{(result.tools as unknown[]).length} tools</span>
            </div>
          )}
          <Code
            tabs={[{ id: `${id}-req`, label: "Request", code: JSON.stringify(sent.req, null, 2) }]}
          />
          <JsonTree value={sent.res} collapseAt={method === LIST ? 2 : 3} />
        </div>
      )}
      <Code tabs={mcpSnippets(method === LIST ? sets : toolset)} />
    </div>
  );
}

// -- shared bits ----------------------------------------------------------------------------------------------------

function FieldList({
  fields,
  values,
  errors,
  onChange,
  keep,
}: {
  fields: Field[];
  values: Record<string, string>;
  errors: Record<string, string>;
  onChange: (f: (v: Record<string, string>) => Record<string, string>) => void;
  /** a fence's request: its fields stay in view */
  keep?: Obj;
}) {
  const id = useId();
  if (!fields.length) return null;
  const set = (name: string, v: string) => onChange((prev) => ({ ...prev, [name]: v }));
  // a long form keeps Send in view: the optional fields (sorted last, mock/fields.ts) fold away
  const foldable = (f: Field) => !f.required && !(keep && f.name in keep);
  const fold = fields.filter(foldable).length > OPTIONAL_INLINE;
  const shown = fold ? fields.filter((f) => !foldable(f)) : fields;
  const folded = fold ? fields.filter(foldable) : [];
  const input = (f: Field) => {
    const fid = `${id}-${f.name}`;
    const v = values[f.name] ?? "";
    const err = errors[f.name];
    return (
      <div key={f.name} className="tp-field" data-wide={f.type === "json" ? "" : undefined}>
        <label htmlFor={fid}>
          <code>{f.name}</code>
          {f.required ? <span className="tp-req">required</span> : null}
          <span className="tp-type">{f.in === "body" ? f.type : `${f.in} · ${f.type}`}</span>
        </label>
        {f.type === "boolean" ? (
          <select id={fid} value={v} onChange={(e) => set(f.name, e.target.value)}>
            <option value="" />
            <option value="true">true</option>
            <option value="false">false</option>
          </select>
        ) : f.type === "enum" ? (
          <select id={fid} value={v} onChange={(e) => set(f.name, e.target.value)}>
            <option value="" />
            {f.enum?.map((x) => (
              <option key={String(x)} value={String(x)}>
                {String(x)}
              </option>
            ))}
          </select>
        ) : f.type === "json" ? (
          <textarea
            id={fid}
            value={v}
            rows={Math.min(8, Math.max(2, v.split("\n").length))}
            spellCheck={false}
            aria-invalid={err ? true : undefined}
            onChange={(e) => set(f.name, e.target.value)}
          />
        ) : (
          <input
            id={fid}
            value={v}
            inputMode={f.type === "string" ? undefined : "numeric"}
            spellCheck={false}
            aria-invalid={err ? true : undefined}
            onChange={(e) => set(f.name, e.target.value)}
          />
        )}
        {err && <span className="tp-error">{err}</span>}
      </div>
    );
  };
  return (
    <>
      {shown.length > 0 && <div className="tp-fields">{shown.map(input)}</div>}
      {folded.length > 0 && (
        <details className="tp-options" open={folded.some((f) => errors[f.name]) || undefined}>
          <summary>
            <ChevronRight size={14} />
            Optional
          </summary>
          <div className="tp-fields">{folded.map(input)}</div>
        </details>
      )}
    </>
  );
}

/** Optional fields shown inline; more than this fold under "Optional". */
const OPTIONAL_INLINE = 3;

function Labeled({ label, children }: { label: string; children: ReactNode }) {
  return (
    // biome-ignore lint/a11y/noLabelWithoutControl: the control is the child
    <label className="tp-labeled">
      <span>{label}</span>
      {children}
    </label>
  );
}

function Tabs<T extends string>({
  id,
  items,
  value,
  onChange,
  small,
}: {
  id: string;
  items: readonly T[];
  value: T;
  onChange: (v: T) => void;
  small?: boolean;
}) {
  const onKey = (e: KeyboardEvent<HTMLDivElement>) => {
    const i = items.indexOf(value);
    const next =
      e.key === "ArrowRight"
        ? items[(i + 1) % items.length]
        : e.key === "ArrowLeft"
          ? items[(i - 1 + items.length) % items.length]
          : null;
    if (!next) return;
    e.preventDefault();
    onChange(next);
    (e.currentTarget.querySelector(`[data-tab="${next}"]`) as HTMLElement | null)?.focus();
  };
  return (
    <div role="tablist" className={small ? "tp-tabs tp-tabs-sm" : "tp-tabs"} onKeyDown={onKey}>
      {items.map((t) => (
        <button
          key={t}
          type="button"
          role="tab"
          id={`${id}-${t}`}
          data-tab={t}
          aria-selected={t === value}
          tabIndex={t === value ? 0 : -1}
          onClick={() => onChange(t)}
        >
          {t}
        </button>
      ))}
    </div>
  );
}

function Code({ tabs }: { tabs: { id: string; label: string; code: string }[] }) {
  const [at, setAt] = useState(tabs[0]?.id ?? "");
  const [copied, setCopied] = useState(false);
  const id = useId();
  const cur = tabs.find((t) => t.id === at) ?? tabs[0];
  if (!cur) return null;
  const copy = () => {
    void navigator.clipboard?.writeText(cur.code).then(() => {
      setCopied(true);
      setTimeout(() => setCopied(false), 1500);
    });
  };
  return (
    <div className="tp-code">
      <div className="tp-code-head">
        {tabs.length > 1 ? (
          <Tabs
            id={`${id}-code`}
            items={tabs.map((t) => t.label)}
            value={cur.label}
            onChange={(l) => setAt(tabs.find((t) => t.label === l)?.id ?? at)}
            small
          />
        ) : (
          <span className="tp-meta">{cur.label}</span>
        )}
        <button
          type="button"
          className="tp-icon"
          aria-label={copied ? "Copied" : "Copy code"}
          onClick={copy}
        >
          {copied ? <Check size={14} /> : <Copy size={14} />}
        </button>
      </div>
      <pre className="tp-pre">{cur.code}</pre>
    </div>
  );
}

/** A JSON value as a collapsible tree (objects and arrays fold; deep or long ones start folded). */
export function JsonTree({ value, collapseAt = 3 }: { value: unknown; collapseAt?: number }) {
  return (
    <div className="tp-json">
      <Node v={value} depth={0} collapseAt={collapseAt} />
    </div>
  );
}

function Node({
  v,
  depth,
  collapseAt,
  name,
}: {
  v: unknown;
  depth: number;
  collapseAt: number;
  name?: string;
}) {
  const label =
    name !== undefined ? <span className="tj-key">{JSON.stringify(name)}: </span> : null;
  if (v === null || typeof v !== "object")
    return (
      <div className="tj-line">
        {label}
        <span className={`tj-${v === null ? "null" : typeof v}`}>{JSON.stringify(v)}</span>
      </div>
    );
  const entries = Array.isArray(v)
    ? v.map((x, i) => [String(i), x] as const)
    : Object.entries(v as Obj);
  const [open, close] = Array.isArray(v) ? ["[", "]"] : ["{", "}"];
  if (!entries.length)
    return (
      <div className="tj-line">
        {label}
        {open}
        {close}
      </div>
    );
  return (
    <details className="tj-node" open={depth < collapseAt && entries.length <= 50}>
      <summary>
        {label}
        {open}
        <span className="tj-fold">
          <span className="tj-count">
            {Array.isArray(v) ? `${entries.length} items` : `${entries.length} keys`}
          </span>
          {close}
        </span>
      </summary>
      <div className="tj-children">
        {entries.map(([k, x]) => (
          <Node
            key={k}
            v={x}
            depth={depth + 1}
            collapseAt={collapseAt}
            name={Array.isArray(v) ? undefined : k}
          />
        ))}
      </div>
      <div className="tj-line tj-close">{close}</div>
    </details>
  );
}
