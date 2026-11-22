// A collapsible JSON viewer for a scratch run's result (08 §13): objects and arrays are native <details> (keyboard
// and screen readers for free), the top two levels open; long collections render their first 200 children.
import { useState } from "react";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";
import { pretty } from "@/lib/scripts";

const CHILD_MAX = 200;

function Leaf({ value }: { value: unknown }) {
  const cls =
    typeof value === "string"
      ? "text-success-foreground"
      : typeof value === "number"
        ? "text-info-foreground"
        : "text-muted-foreground";
  return <span className={`break-all ${cls}`}>{JSON.stringify(value) ?? "undefined"}</span>;
}

function Node({ name, value, depth }: { name?: string; value: unknown; depth: number }) {
  const label = name !== undefined && <span className="text-muted-foreground">{name}: </span>;
  if (value === null || typeof value !== "object")
    return (
      <div className="ps-4">
        {label}
        <Leaf value={value} />
      </div>
    );
  const entries = Array.isArray(value)
    ? value.map((v, i) => [String(i), v] as const)
    : Object.entries(value as Record<string, unknown>);
  const [open, close] = Array.isArray(value) ? ["[", "]"] : ["{", "}"];
  return (
    <details open={depth < 2} className="ps-4">
      <summary className="-ms-4 cursor-pointer rounded-sm outline-none focus-visible:ring-2 focus-visible:ring-ring">
        {label}
        {open}
        <span className="text-muted-foreground">
          {" "}
          {t(entries.length === 1 ? "scratch.json_item" : "scratch.json_items", {
            n: entries.length,
          })}{" "}
        </span>
        {close}
      </summary>
      {entries.slice(0, CHILD_MAX).map(([k, v]) => (
        <Node key={k} name={k} value={v} depth={depth + 1} />
      ))}
      {entries.length > CHILD_MAX && (
        <div className="ps-4 text-muted-foreground">
          {t("scratch.json_more", { n: entries.length - CHILD_MAX })}
        </div>
      )}
    </details>
  );
}

export function JsonTree({ value, label }: { value: unknown; label: string }) {
  const [raw, setRaw] = useState(false);
  const [copied, setCopied] = useState(false);
  const text = pretty(value);
  return (
    <section aria-label={label} className="flex min-h-0 flex-col gap-2">
      <div className="flex gap-2">
        <Button size="xs" variant="outline" aria-pressed={raw} onClick={() => setRaw((r) => !r)}>
          {t("scratch.json_raw")}
        </Button>
        <Button
          size="xs"
          variant="outline"
          onClick={() =>
            void navigator.clipboard?.writeText(text).then(
              () => setCopied(true),
              () => setCopied(false),
            )
          }
        >
          {copied ? t("scratch.copied") : t("scratch.copy")}
        </Button>
      </div>
      <div
        // biome-ignore lint/a11y/noNoninteractiveTabindex: a scrollable box must be keyboard scrollable
        tabIndex={0}
        className="min-h-0 overflow-auto rounded-md border bg-muted p-3 font-mono text-xs outline-none focus-visible:ring-2 focus-visible:ring-ring"
      >
        {raw ? (
          <pre className="whitespace-pre-wrap break-all">{text}</pre>
        ) : (
          <div className="-ms-4">
            <Node value={value} depth={0} />
          </div>
        )}
      </div>
    </section>
  );
}
