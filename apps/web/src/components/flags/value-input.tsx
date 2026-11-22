// One flag value of a given type (R-14): switch, text, number, enum member or JSON (remote config, 05 §9).
import { Code2 } from "lucide-react";
import { useEffect, useState } from "react";
import { CodeEditor } from "@/components/editor";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import type { ValueType } from "@/lib/flags";
import { t } from "@/lib/i18n";
import { Choice } from "./choice";

const pretty = (v: unknown) => (v === undefined ? "" : JSON.stringify(v, null, 2));

/** JSON text with parse feedback; `onChange` only sees valid JSON. A button swaps in Monaco. */
export function JsonInput({
  label,
  value,
  onChange,
  onValidity,
  rows = 6,
}: {
  label: string;
  value: unknown;
  onChange: (v: unknown) => void;
  onValidity?: (ok: boolean) => void;
  rows?: number;
}) {
  const [text, setText] = useState(() => pretty(value));
  const [error, setError] = useState<string | null>(null);
  const [rich, setRich] = useState(false);

  // a new value from outside (reset, restore) replaces the text unless it is what the text already says
  useEffect(() => {
    setText((cur) => {
      try {
        if (JSON.stringify(JSON.parse(cur)) === JSON.stringify(value)) return cur;
      } catch {
        // invalid text: an outside value wins
      }
      return pretty(value);
    });
  }, [value]);

  function edit(next: string) {
    setText(next);
    try {
      const v = JSON.parse(next);
      setError(null);
      onValidity?.(true);
      onChange(v);
    } catch (e) {
      setError(e instanceof Error ? e.message : t("flags.json_invalid"));
      onValidity?.(false);
    }
  }

  return (
    <div className="flex flex-col gap-1">
      <div className="flex justify-end">
        <Button size="xs" variant="ghost" onClick={() => setRich((r) => !r)} aria-pressed={rich}>
          <Code2 aria-hidden />
          {rich ? t("flags.plain_editor") : t("flags.rich_editor")}
        </Button>
      </div>
      {rich ? (
        <CodeEditor language="json" label={label} value={text} onChange={edit} height={200} />
      ) : (
        <Textarea
          aria-label={label}
          aria-invalid={error ? true : undefined}
          className="font-mono"
          rows={rows}
          spellCheck={false}
          value={text}
          onChange={(e) => edit(e.target.value)}
        />
      )}
      {error && (
        <p role="alert" className="text-destructive-foreground text-xs">
          {t("flags.json_invalid")}: {error}
        </p>
      )}
    </div>
  );
}

export function ValueInput({
  type,
  label,
  value,
  onChange,
  members,
  onValidity,
}: {
  type: ValueType;
  label: string;
  value: unknown;
  onChange: (v: unknown) => void;
  members?: string[] | null;
  onValidity?: (ok: boolean) => void;
}) {
  switch (type) {
    case "boolean":
      return (
        <Switch aria-label={label} checked={value === true} onCheckedChange={(c) => onChange(c)} />
      );
    case "string":
      return (
        <Input
          aria-label={label}
          value={typeof value === "string" ? value : ""}
          onChange={(e) => onChange(e.target.value)}
        />
      );
    case "number":
    case "integer":
      return (
        <Input
          aria-label={label}
          type="number"
          step={type === "integer" ? 1 : "any"}
          value={typeof value === "number" ? String(value) : ""}
          aria-invalid={
            type === "integer" && typeof value === "number" && !Number.isSafeInteger(value)
              ? true
              : undefined
          }
          onChange={(e) => onChange(e.target.value === "" ? null : Number(e.target.value))}
        />
      );
    case "enum":
      return (
        <Choice
          label={label}
          value={typeof value === "string" ? value : null}
          options={(members ?? []).map((m) => [m, m])}
          onChange={onChange}
        />
      );
    case "json":
      return <JsonInput label={label} value={value} onChange={onChange} onValidity={onValidity} />;
  }
}
