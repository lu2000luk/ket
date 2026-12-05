// Span, event and log attributes as a key/value list: a value holding JSON (an object or array, also inside a
// string, escaped or double-encoded) opens as a collapsible JsonInspector tree; a multi-line or long string (SQL, a
// stack trace) shows unescaped in a wrapping mono block with a copy button; anything else sits inline.
import { Check, Copy } from "lucide-react";
import { useEffect, useState } from "react";
import { Button } from "@/components/ui/button";
import { writeClipboard } from "@/components/ui/copy-value";
import { copyText, JsonInspector, JsonLeaf, parseJsonish } from "@/components/ui/json-inspector";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

/** a string longer than this (or with a line break) is a block, not an inline value */
const INLINE_MAX = 80;

const isObj = (v: unknown): v is object => v !== null && typeof v === "object";

/** A value as it should render: JSON inside strings parsed (a JSON-encoded string unwrapped once first). */
export function attributeValue(v: unknown): unknown {
  if (typeof v !== "string") return v;
  const s = v.trim();
  if (s.startsWith('"') && s.endsWith('"')) {
    try {
      const inner: unknown = JSON.parse(s);
      const parsed = typeof inner === "string" ? parseJsonish(inner) : undefined;
      if (isObj(parsed)) return parsed;
    } catch {
      return v;
    }
  }
  return parseJsonish(v);
}

/** The render kind of an attribute value. */
export function attributeKind(v: unknown): "json" | "block" | "inline" {
  if (isObj(v)) return Object.keys(v).length > 0 ? "json" : "inline";
  if (typeof v === "string" && (v.includes("\n") || v.length > INLINE_MAX)) return "block";
  return "inline";
}

function CopyButton({
  text,
  label,
  className,
}: {
  text: string;
  label: string;
  className?: string;
}) {
  const [copied, setCopied] = useState(false);
  useEffect(() => {
    if (!copied) return;
    const id = setTimeout(() => setCopied(false), 1500);
    return () => clearTimeout(id);
  }, [copied]);
  return (
    <Button
      size="icon-xs"
      variant="ghost"
      aria-label={t("json.copy_all", { what: label })}
      className={className}
      onClick={() =>
        void writeClipboard(text).then(
          () => setCopied(true),
          () => toast.error(new Error(t("json.copy_failed"))),
        )
      }
    >
      {copied ? <Check aria-hidden /> : <Copy aria-hidden />}
    </Button>
  );
}

function Value({ name, raw }: { name: string; raw: unknown }) {
  const v = attributeValue(raw);
  const kind = attributeKind(v);
  if (kind === "json")
    return <JsonInspector value={v} label={name} framed={false} expandDepth={1} />;
  if (kind === "block")
    return (
      <div className="relative min-w-0">
        <pre className="max-h-72 overflow-auto whitespace-pre-wrap rounded-md border bg-muted/50 py-1.5 ps-2 pe-8 font-mono text-mono [overflow-wrap:anywhere]">
          {v as string}
        </pre>
        <CopyButton text={v as string} label={name} className="absolute end-1 top-1" />
      </div>
    );
  return (
    <span className="font-mono text-mono [overflow-wrap:anywhere]">
      {typeof v === "string" ? v : <JsonLeaf value={v} full />}
    </span>
  );
}

/** Attributes as a key/value list. */
export function AttributeList({
  attributes,
  label,
  className,
}: {
  attributes: Record<string, unknown>;
  label: string;
  className?: string;
}) {
  if (Object.keys(attributes).length === 0) return <span className="text-muted-foreground">—</span>;
  return (
    <dl
      aria-label={label}
      className={cn("flex min-w-0 flex-col divide-y rounded-lg border", className)}
    >
      {Object.entries(attributes).map(([k, v]) => (
        <div
          key={k}
          className="flex min-w-0 flex-col gap-1 px-3 py-1.5 sm:grid sm:grid-cols-[minmax(0,11rem)_minmax(0,1fr)] sm:gap-3"
        >
          <dt title={k} className="truncate font-mono text-mono text-muted-foreground">
            {k}
          </dt>
          <dd className="min-w-0">
            <Value name={k} raw={v} />
          </dd>
        </div>
      ))}
    </dl>
  );
}

/** The attributes section of a span or log drawer: heading, copy-all and the list. */
export function AttributesSection({
  title,
  attributes,
}: {
  title: string;
  attributes: Record<string, unknown>;
}) {
  return (
    <section className="flex flex-col gap-2">
      <div className="flex items-center justify-between gap-2">
        <h3 className="text-meta text-muted-foreground">{title}</h3>
        <CopyButton text={copyText(attributes)} label={title} />
      </div>
      <AttributeList attributes={attributes} label={title} />
    </section>
  );
}
