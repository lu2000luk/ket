// Dashboard params (`variables.params`): the values tiles read as `${name}` (observability and external tiles, SQL
// insights' params). Each is edited in place and applied on Enter or blur, so typing does not rerun every tile.
import { useId, useState } from "react";
import { Input } from "@/components/ui/input";
import { t } from "@/lib/i18n";

export function ParamsBar({
  params,
  onChange,
}: {
  params: Record<string, string>;
  onChange: (next: Record<string, string>) => void;
}) {
  const names = Object.keys(params);
  if (names.length === 0) return null;
  return (
    <section aria-label={t("dash.params")} className="flex flex-wrap items-center gap-x-4 gap-y-2">
      {names.map((name) => (
        <ParamInput
          key={name}
          name={name}
          value={params[name]}
          onCommit={(v) => v !== params[name] && onChange({ ...params, [name]: v })}
        />
      ))}
    </section>
  );
}

function ParamInput({
  name,
  value,
  onCommit,
}: {
  name: string;
  value: string;
  onCommit: (v: string) => void;
}) {
  const id = useId();
  const [draft, setDraft] = useState(value);
  const [seen, setSeen] = useState(value);
  // a saved or reset value replaces the draft
  if (seen !== value) {
    setSeen(value);
    setDraft(value);
  }
  return (
    <div className="flex items-center gap-2 text-sm">
      <label htmlFor={id} className="font-medium text-muted-foreground">
        {paramLabel(name)}
      </label>
      <Input
        id={id}
        size="sm"
        className="w-44"
        value={draft}
        placeholder={t("dash.param_any")}
        onChange={(e) => setDraft(e.target.value)}
        onBlur={() => onCommit(draft.trim())}
        onKeyDown={(e) => {
          if (e.key === "Enter") onCommit(draft.trim());
        }}
      />
    </div>
  );
}

/** A param's name as a label (`page_path` → "Page path"); the dashboard stores names only. */
export const paramLabel = (name: string) => {
  const s = name.replace(/_/g, " ");
  return s.charAt(0).toUpperCase() + s.slice(1);
};

/** A dashboard's params as strings (the API stores any JSON scalar). */
export const paramStrings = (p: Record<string, unknown> | undefined): Record<string, string> =>
  Object.fromEntries(Object.entries(p ?? {}).map(([k, v]) => [k, v == null ? "" : String(v)]));
