// Dashboard params (`variables.params`): the values tiles read as `${name}` (observability and external tiles, SQL
// insights' params). Each is edited in place and applied on Enter or blur, so typing does not rerun every tile. A
// param with a source (`variables.param_sources`, 26 §16.2: `$monitor`, a KRM label) is a picker of its values instead.
import { useId, useState } from "react";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import { useOpQuery } from "@/lib/api";
import type { ParamSource } from "@/lib/dashboards";
import { t } from "@/lib/i18n";

export function ParamsBar({
  params,
  sources,
  envId,
  onChange,
}: {
  params: Record<string, string>;
  sources?: Record<string, ParamSource>;
  envId: string;
  onChange: (next: Record<string, string>) => void;
}) {
  const names = Object.keys(params);
  if (names.length === 0) return null;
  return (
    <section aria-label={t("dash.params")} className="flex flex-wrap items-center gap-x-4 gap-y-2">
      {names.map((name) => {
        const commit = (v: string) => v !== params[name] && onChange({ ...params, [name]: v });
        const src = sources?.[name];
        return src ? (
          <ParamPicker
            key={name}
            name={name}
            value={params[name]}
            source={src}
            envId={envId}
            onCommit={commit}
          />
        ) : (
          <ParamInput key={name} name={name} value={params[name]} onCommit={commit} />
        );
      })}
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

interface VariableValue {
  value: string;
  label?: string;
  state?: string;
}

function ParamPicker({
  name,
  value,
  source,
  envId,
  onCommit,
}: {
  name: string;
  value: string;
  source: ParamSource;
  envId: string;
  onCommit: (v: string) => void;
}) {
  const id = useId();
  const q = useOpQuery<{ values: VariableValue[] }>(
    "dashboards.variable_values",
    {
      env_id: envId,
      kind: source.kind,
      ...(source.metric ? { metric: source.metric } : {}),
      ...(source.label ? { label: source.label } : {}),
    },
    { staleTime: 60_000 },
  );
  const picked = value.split("|").filter(Boolean);
  // a saved value the source no longer lists stays pickable
  const known = new Set((q.data?.values ?? []).map((v) => v.value));
  const options = [
    ...(q.data?.values ?? []).map((v) => ({
      value: v.value,
      label: v.label ?? v.value,
      hint: v.state,
    })),
    ...picked.filter((v) => !known.has(v)).map((v) => ({ value: v, label: v })),
  ];
  const common = {
    id,
    label: source.title ?? name,
    size: "sm" as const,
    className: "w-52",
    options,
    placeholder: t("dash.param_any"),
  };
  return (
    <div className="flex items-center gap-2 text-sm">
      {source.title ? (
        <label htmlFor={id} className="text-muted-foreground">
          {source.title}
        </label>
      ) : (
        <label htmlFor={id} className="font-mono text-mono text-muted-foreground">
          {name}
        </label>
      )}
      {source.multi ? (
        <Picker {...common} multiple value={picked} onChange={(vs) => onCommit(vs.join("|"))} />
      ) : (
        <Picker {...common} value={picked[0] ?? null} onChange={(v) => onCommit(v ?? "")} />
      )}
    </div>
  );
}

/** A dashboard's params as strings (the API stores any JSON scalar). */
export const paramStrings = (p: Record<string, unknown> | undefined): Record<string, string> =>
  Object.fromEntries(Object.entries(p ?? {}).map(([k, v]) => [k, v == null ? "" : String(v)]));
