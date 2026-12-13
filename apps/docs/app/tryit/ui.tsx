// Building blocks of the try-it panels (30 §8): the panel header with the Mock badge, tabs, labeled controls, code
// with a copy button, generated form fields and a collapsible JSON tree.
import { Check, ChevronRight, Copy, RotateCcw, X } from "lucide-react";
import { type KeyboardEvent, type ReactNode, useId, useState } from "react";
import type { Field } from "../mock/fields.ts";
import type { Obj } from "../mock/types.ts";

/** The header every panel shares: its tabs or title, "Mock", Reset and Close. */
export function PanelHead({
  children,
  onReset,
  onClose,
}: {
  children: ReactNode;
  onReset: () => void;
  onClose: () => void;
}) {
  return (
    <div className="tp-head">
      {children}
      <span className="tp-mock" title="Answers come from an in-browser mock; nothing is sent">
        Mock
      </span>
      <button
        type="button"
        className="tp-icon"
        aria-label="Reset the mock"
        title="Reset"
        onClick={onReset}
      >
        <RotateCcw size={14} />
      </button>
      <button type="button" className="tp-icon" aria-label="Close" title="Close" onClick={onClose}>
        <X size={14} />
      </button>
    </div>
  );
}

// -- shared bits ----------------------------------------------------------------------------------------------------

export function FieldList({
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

export function Labeled({ label, children }: { label: string; children: ReactNode }) {
  return (
    // biome-ignore lint/a11y/noLabelWithoutControl: the control is the child
    <label className="tp-labeled">
      <span>{label}</span>
      {children}
    </label>
  );
}

export function Tabs<T extends string>({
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

export function Code({ tabs }: { tabs: { id: string; label: string; code: string }[] }) {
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
            {`${entries.length} ${Array.isArray(v) ? "item" : "key"}${entries.length === 1 ? "" : "s"}`}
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
