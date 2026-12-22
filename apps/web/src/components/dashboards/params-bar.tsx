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
            sources={sources}
            envId={envId}
            params={params}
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

const RE_CHARS = /[.*+?^${}()[\]\\]/g;

type Sources = Record<string, ParamSource> | undefined;
/** Values listed from labels are plain text; a typed, constant or custom one may be a regex, as in Grafana. */
const plain = (s: ParamSource | undefined) => !!s && s.kind !== "options";

/**
 * A label source's selector with the other params filled in (`node_uname_info{job="$job"}`): several values (`a|b`)
 * or none match as a regex, as in a tile's query (`Ket.Obs.Tiles.Text`). LogQL needs one matcher that is not empty,
 * so there "none" is `.+`. Inside a regex, the values of params with a label source (every param without `sources`)
 * match as they are written.
 */
export const fillSelector = (
  query: string,
  params: Record<string, string>,
  loki = false,
  sources?: Sources,
) =>
  query.replace(
    /(?<!\|)(=~|!~|!=|=)(\s*)(?:"((?:[^"\\]|\\.)*)"|`([^`]*)`)/g,
    (whole, op: string, sp: string, quoted?: string, raw?: string) => {
      // a raw literal has no escapes: it is written as the "..." of the same string
      const text = quoted ?? (raw ?? "").replace(/[\\"]/g, "\\$&").replace(/\n/g, "\\n");
      let regex = op.endsWith("~");
      const refs = /\$\{(\w+)(?::\w+)?\}|\$(\w+)|\[\[(\w+)\]\]/g;
      const names = [...text.matchAll(refs)].map((m) => m[1] ?? m[2] ?? m[3]);
      const known = names.filter((n) => Object.hasOwn(params, n));
      if (known.length === 0) return whole;
      regex ||= known.some((n) => !params[n] || params[n].includes("|"));
      const filled = text.replace(refs, (ref, a?: string, b?: string, c?: string) => {
        const name = a ?? b ?? c ?? "";
        if (!Object.hasOwn(params, name)) return ref;
        const v = params[name];
        if (!v) return loki ? ".+" : ".*";
        const asText = regex && (!sources || plain(sources[name]));
        const parts = v.split("|").map((x) => (asText ? x.replace(RE_CHARS, "\\$&") : x));
        const s = parts.length > 1 ? `(${parts.join("|")})` : parts[0];
        return s.replace(/[\\"]/g, "\\$&");
      });
      const to = regex ? (op.startsWith("!") ? "!~" : "=~") : op;
      return `${to}${sp}"${filled}"`;
    },
  );

/** A tile's config with the params picked from label values filled into its queries; the server fills the rest. */
export function fillPicked<
  C extends {
    promql?: string;
    logql?: string;
    traceql?: string;
    queries?: { query: string }[];
  },
>(config: C, params: Record<string, string>, sources: Sources): C {
  const picked = Object.fromEntries(
    Object.entries(params).filter(([k, v]) => v !== "" && plain(sources?.[k])),
  );
  if (Object.keys(picked).length === 0) return config;
  const fill = (q: string) => fillSelector(q, picked, false, sources);
  const next = { ...config };
  for (const k of ["promql", "logql", "traceql"] as const) if (next[k]) next[k] = fill(next[k]);
  if (next.queries) next.queries = next.queries.map((q) => ({ ...q, query: fill(q.query) }));
  return next;
}

interface VariableValue {
  value: string;
  label?: string;
  state?: string;
}

function ParamPicker({
  name,
  value,
  source,
  sources = {},
  envId,
  params,
  onCommit,
}: {
  name: string;
  value: string;
  source: ParamSource;
  sources: Sources;
  envId: string;
  params: Record<string, string>;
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
      ...(source.query
        ? { query: fillSelector(source.query, params, source.kind === "loki_label", sources) }
        : {}),
    },
    { staleTime: 60_000, enabled: source.kind !== "options" },
  );
  const values: VariableValue[] =
    source.kind === "options"
      ? (source.options ?? []).map((v) => ({ value: v }))
      : (q.data?.values ?? []);
  const picked = value.split("|").filter(Boolean);
  // a saved value the source no longer lists stays pickable
  const known = new Set(values.map((v) => v.value));
  const options = [
    ...values.map((v) => ({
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
