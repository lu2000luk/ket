import type { QueryEditorProps } from "@grafana/data";
import {
  Alert,
  CodeEditor,
  type CodeEditorSuggestionItem,
  type CodeEditorSuggestionItemKind,
  Combobox,
  type ComboboxOption,
  InlineField,
  InlineFieldRow,
  InlineSwitch,
  Input,
  MultiCombobox,
  RadioButtonGroup,
  TagsInput,
} from "@grafana/ui";
import * as React from "react";
import type { KetDataSource } from "./datasource.ts";
import {
  ANNOTATION_KINDS,
  type Format,
  type Insight,
  type KetOptions,
  type KetQuery,
  type QueryType,
  type Schema,
} from "./types.ts";
import { declaredParams } from "./variables.ts";

type Props = QueryEditorProps<KetDataSource, KetQuery, KetOptions>;

const LABEL = 14;
const TYPES: { label: string; value: QueryType }[] = [
  { label: "Insight", value: "insight" },
  { label: "KetQL", value: "ketql" },
  { label: "Annotations", value: "annotations" },
];
const FORMATS: { label: string; value: Format; description: string }[] = [
  {
    label: "Time series",
    value: "time_series",
    description: "Text columns become labels; alert rules need this",
  },
  { label: "Table", value: "table", description: "Rows as Ket returns them" },
  { label: "Long table", value: "long", description: "One row per bucket and series" },
];
const KINDS = ANNOTATION_KINDS.map((value) => {
  const label = value.replace("_", " ");
  return { value, label: label[0]?.toUpperCase() + label.slice(1) };
});

/** What the KetQL editor completes: Ket's variables, then views, columns and properties. */
export function suggestions(schema: Schema | undefined): CodeEditorSuggestionItem[] {
  const kind = (k: string) => k as CodeEditorSuggestionItemKind;
  return [
    ...["date_from", "date_to", "interval", "tz"].map((v) => ({
      label: `{${v}}`,
      detail: "Ket variable",
      kind: kind("constant"),
    })),
    ...(schema?.views ?? []).flatMap((v) => [
      { label: v.name, detail: "view", kind: kind("text") },
      ...v.columns.map((c) => ({
        label: c.name,
        detail: `${v.name} · ${c.type}`,
        kind: kind("field"),
      })),
    ]),
    ...(schema?.properties ?? []).map((p) => ({
      label: `${p.scope === "user" ? "user." : ""}properties.${p.key}`,
      detail: p.type,
      kind: kind("property"),
    })),
  ];
}

function option(i: Insight): ComboboxOption<string> {
  return { label: i.name, value: i.id, description: i.kind };
}

export function QueryEditor({ datasource, query, onChange, onRunQuery }: Props) {
  const type = query.queryType ?? "insight";
  const id = (name: string) => `ket-${query.refId}-${name}`;
  const known = React.useRef(new Map<string, Insight>());
  const [declared, setDeclared] = React.useState<Insight["params"]>([]);
  const [failed, setFailed] = React.useState("");
  const [schema, setSchema] = React.useState<Schema>();

  React.useEffect(() => {
    if (type !== "ketql") return;
    let live = true;
    // completion is an extra: the query itself reports a bad key or address
    datasource.schema().then(
      (s) => live && setSchema(s),
      () => {},
    );
    return () => {
      live = false;
    };
  }, [datasource, type]);

  // the parameters of a saved SQL insight opened from a dashboard: known only once Ket lists it
  const { insightId, insightName } = query;
  React.useEffect(() => {
    const seen = insightId ? known.current.get(insightId) : undefined;
    setDeclared(seen?.params ?? []);
    if (type !== "insight" || !insightId || !insightName || seen) return;
    let live = true;
    datasource.insights(insightName).then(
      (items) => live && setDeclared(items.find((i) => i.id === insightId)?.params ?? []),
      (e) => live && setFailed(message(e)),
    );
    return () => {
      live = false;
    };
  }, [datasource, type, insightId, insightName]);

  const edit = (patch: Partial<KetQuery>) => onChange({ ...query, ...patch });
  const run = (patch: Partial<KetQuery>) => {
    edit(patch);
    onRunQuery();
  };
  const search = async (text: string) => {
    try {
      const items = await datasource.insights(text);
      for (const i of items) known.current.set(i.id, i);
      setFailed("");
      return items.map(option);
    } catch (e) {
      setFailed(message(e));
      return [];
    }
  };

  const params =
    type === "ketql"
      ? declaredParams(query.ketql ?? "").map((name) => ({ name, hint: `$${name}` }))
      : type === "insight"
        ? declared.map((p) => ({ name: p.name, hint: p.default == null ? p.type : `${p.default}` }))
        : [];

  return (
    <div>
      <InlineFieldRow>
        <InlineField label="Query" labelWidth={LABEL}>
          <RadioButtonGroup
            aria-label="Query type"
            options={TYPES}
            value={type}
            onChange={(queryType) => run({ queryType })}
          />
        </InlineField>
        {type !== "annotations" && (
          <InlineField label="Format">
            <RadioButtonGroup
              aria-label="Format"
              options={FORMATS}
              value={query.format ?? "time_series"}
              onChange={(format) => run({ format })}
            />
          </InlineField>
        )}
      </InlineFieldRow>

      {failed !== "" && type === "insight" && (
        <Alert severity="error" title="Insights could not be listed">
          {failed}
        </Alert>
      )}

      {type === "insight" && (
        <InlineField label="Insight" labelWidth={LABEL} grow htmlFor={id("insight")}>
          <Combobox
            id={id("insight")}
            placeholder="Search insights"
            createCustomValue
            options={search}
            value={
              query.insightId
                ? { value: query.insightId, label: query.insightName ?? query.insightId }
                : null
            }
            onChange={(o) =>
              // parameters belong to the insight they were typed for
              run({
                insightId: o.value,
                insightName: known.current.get(o.value)?.name,
                params: undefined,
              })
            }
          />
        </InlineField>
      )}

      {type === "ketql" && (
        <CodeEditor
          language="sql"
          height="180px"
          showLineNumbers
          showMiniMap={false}
          value={query.ketql ?? ""}
          getSuggestions={() => suggestions(schema)}
          onBlur={(ketql) => ketql !== query.ketql && run({ ketql })}
          onSave={(ketql) => run({ ketql })}
        />
      )}

      {params.length > 0 && (
        <InlineFieldRow>
          {params.map((p) => (
            <InlineField
              key={p.name}
              label={p.name}
              labelWidth={LABEL}
              htmlFor={id(`param-${p.name}`)}
            >
              <Input
                id={id(`param-${p.name}`)}
                width={24}
                placeholder={p.hint}
                value={query.params?.[p.name] ?? ""}
                onChange={(e) =>
                  edit({ params: { ...query.params, [p.name]: e.currentTarget.value } })
                }
                onBlur={onRunQuery}
              />
            </InlineField>
          ))}
        </InlineFieldRow>
      )}

      {type !== "annotations" && (
        <InlineField
          label="Time zone"
          labelWidth={LABEL}
          htmlFor={id("timezone")}
          tooltip="IANA name, e.g. Europe/Rome"
        >
          <Input
            id={id("timezone")}
            width={24}
            placeholder="Project's"
            value={query.timezone ?? ""}
            onChange={(e) => edit({ timezone: e.currentTarget.value })}
            onBlur={onRunQuery}
          />
        </InlineField>
      )}

      {type === "annotations" && (
        <>
          <InlineFieldRow>
            <InlineField label="Kinds" labelWidth={LABEL} grow htmlFor={id("kinds")}>
              <MultiCombobox
                id={id("kinds")}
                placeholder="All"
                options={KINDS}
                value={query.kinds ?? []}
                onChange={(kinds) => run({ kinds: kinds.map((k) => k.value) })}
              />
            </InlineField>
            <InlineField label="Tags" grow htmlFor={id("tags")}>
              <TagsInput
                id={id("tags")}
                placeholder="Any of"
                tags={query.tags ?? []}
                onChange={(tags) => run({ tags })}
              />
            </InlineField>
          </InlineFieldRow>
          <InlineFieldRow>
            <InlineField label="Text" labelWidth={LABEL} grow htmlFor={id("search")}>
              <Input
                id={id("search")}
                placeholder="Contains"
                value={query.search ?? ""}
                onChange={(e) => edit({ search: e.currentTarget.value })}
                onBlur={onRunQuery}
              />
            </InlineField>
            <InlineField label="Limit" htmlFor={id("limit")}>
              <Input
                id={id("limit")}
                type="number"
                min={1}
                max={10000}
                width={12}
                placeholder="500"
                value={query.limit ?? ""}
                onChange={(e) =>
                  edit({ limit: Math.trunc(Number(e.currentTarget.value)) || undefined })
                }
                onBlur={onRunQuery}
              />
            </InlineField>
            <InlineField
              label="Include Ket dashboards and insights"
              htmlFor={id("scopes")}
              tooltip="Also annotations made on a single dashboard or insight in Ket"
            >
              <InlineSwitch
                id={id("scopes")}
                value={query.allScopes ?? false}
                onChange={(e) => run({ allScopes: e.currentTarget.checked })}
              />
            </InlineField>
          </InlineFieldRow>
        </>
      )}
    </div>
  );
}

/** The backend's own words, which say how to fix it. */
function message(e: unknown): string {
  const err = e as { data?: { message?: string }; message?: string };
  return err?.data?.message ?? err?.message ?? String(e);
}
