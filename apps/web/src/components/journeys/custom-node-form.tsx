// The settings form of a custom journey node (05 §11.1.1), generated from its definition's `input` JSON Schema:
// each field is a literal (a control by type: text, number, switch, select for an enum, JSON for objects and
// arrays) or a binding, Liquid over the template variable namespace, built from variable chips. The journey canvas
// mounts it in the node's side sheet; the Journey nodes tab of /hooks previews it.
import { Braces } from "lucide-react";
import { useId, useState } from "react";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { t } from "@/lib/i18n";

export interface JsonSchema {
  type?: string | string[];
  title?: string;
  description?: string;
  default?: unknown;
  enum?: unknown[];
  properties?: Record<string, JsonSchema>;
  required?: string[];
  items?: JsonSchema;
  minimum?: number;
  maximum?: number;
}

export interface NodeUse {
  journey_id: string;
  journey_key: string;
  journey_name: string;
  version: number;
  node: string;
  status: "current" | "compatible" | "mismatch";
}

/** A custom node of `journeys.node_types` (`custom: true`). */
export interface CustomNodeType {
  type: "custom";
  custom: true;
  node: string;
  name: string;
  icon?: string | null;
  description?: string | null;
  fields?: string[];
  outputs: string[];
  input?: JsonSchema | null;
  output?: JsonSchema | null;
  execution?: "sync" | "durable";
  timeout_ms?: number;
  max_attempts?: number;
  script?: string;
  schema_hash?: string;
  conflict?: boolean;
  used_by?: NodeUse[];
}

export type Settings = Record<string, unknown>;

/** A settings value is a binding when it holds Liquid output or tags. */
export const isBinding = (v: unknown): v is string =>
  typeof v === "string" && (v.includes("{{") || v.includes("{%"));

const ROOT_VARIABLES = [
  "user.id",
  "user.appId",
  "user.props",
  "event.name",
  "event.props",
  "vars",
  "journey.key",
  "flags",
  "offers",
  "project.name",
  "env.slug",
  "locale",
  "now",
  "tz",
];

/**
 * The variable paths a binding can name: the namespace roots, then the output fields of the custom nodes that run
 * before this one (`nodes.<id>.output.<field>`).
 */
export function bindingVariables(earlier: { id: string; output?: JsonSchema | null }[] = []) {
  return [
    ...ROOT_VARIABLES,
    ...earlier.flatMap((n) =>
      Object.keys(n.output?.properties ?? {}).map((f) => `nodes.${n.id}.output.${f}`),
    ),
  ];
}

const typeOf = (s: JsonSchema): string =>
  s.enum ? "enum" : ((Array.isArray(s.type) ? s.type[0] : s.type) ?? "string");

export function CustomNodeForm({
  def,
  value,
  onChange,
  variables = bindingVariables(),
  errors = {},
  disabled,
}: {
  def: Pick<CustomNodeType, "input">;
  value: Settings;
  onChange: (next: Settings) => void;
  variables?: string[];
  /** messages by field name (`journeys.validate` errors on `settings.<field>`) */
  errors?: Record<string, string>;
  disabled?: boolean;
}) {
  const props = Object.entries(def.input?.properties ?? {});
  const required = new Set(def.input?.required ?? []);
  if (props.length === 0)
    return <p className="text-body text-muted-foreground">{t("journeys.node_no_settings")}</p>;
  const set = (k: string, v: unknown) => {
    const next = { ...value };
    if (v === undefined) delete next[k];
    else next[k] = v;
    onChange(next);
  };
  return (
    <div className="flex flex-col gap-4">
      {props.map(([k, s]) => (
        <SettingField
          key={k}
          name={k}
          schema={s}
          required={required.has(k)}
          value={value[k]}
          onChange={(v) => set(k, v)}
          variables={variables}
          error={errors[k]}
          disabled={disabled}
        />
      ))}
    </div>
  );
}

function SettingField({
  name,
  schema,
  required,
  value,
  onChange,
  variables,
  error,
  disabled,
}: {
  name: string;
  schema: JsonSchema;
  required: boolean;
  value: unknown;
  onChange: (v: unknown) => void;
  variables: string[];
  error?: string;
  disabled?: boolean;
}) {
  const [bound, setBound] = useState(isBinding(value));
  const id = useId();
  const label = schema.title ?? name;
  return (
    <Field className="w-full gap-1.5" invalid={!!error}>
      <div className="flex w-full items-center justify-between gap-2">
        <FieldLabel htmlFor={id}>
          {label}
          {required && (
            <span className="text-muted-foreground" title={t("journeys.required")}>
              *
            </span>
          )}
        </FieldLabel>
        <Button
          type="button"
          size="xs"
          variant="ghost"
          aria-pressed={bound}
          disabled={disabled}
          onClick={() => {
            setBound(!bound);
            onChange(undefined);
          }}
        >
          <Braces aria-hidden />
          {bound ? t("journeys.bind_off") : t("journeys.bind")}
        </Button>
      </div>
      {bound ? (
        <Binding
          id={id}
          value={typeof value === "string" ? value : ""}
          onChange={onChange}
          variables={variables}
          disabled={disabled}
        />
      ) : (
        <Literal id={id} schema={schema} value={value} onChange={onChange} disabled={disabled} />
      )}
      {schema.description && <FieldDescription>{schema.description}</FieldDescription>}
      {error && (
        <p role="alert" className="text-destructive-foreground text-xs">
          {error}
        </p>
      )}
    </Field>
  );
}

function Binding({
  id,
  value,
  onChange,
  variables,
  disabled,
}: {
  id: string;
  value: string;
  onChange: (v: unknown) => void;
  variables: string[];
  disabled?: boolean;
}) {
  return (
    <div className="flex w-full flex-col gap-1.5">
      <Input
        id={id}
        className="font-mono"
        value={value}
        placeholder={t("journeys.binding_placeholder")}
        disabled={disabled}
        onChange={(e) => onChange(e.target.value)}
      />
      <ul aria-label={t("journeys.variables")} className="flex flex-wrap gap-1">
        {variables.map((p) => (
          <li key={p}>
            <button
              type="button"
              disabled={disabled}
              aria-label={t("journeys.insert_variable", { path: p })}
              className="h-5 rounded-sm bg-gray-200 px-1.5 font-mono text-muted-foreground text-xs outline-none transition-colors hover:bg-gray-300 hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring disabled:opacity-64"
              onClick={() => onChange(`${value}{{ ${p} }}`)}
            >
              {p}
            </button>
          </li>
        ))}
      </ul>
    </div>
  );
}

function Literal({
  id,
  schema,
  value,
  onChange,
  disabled,
}: {
  id: string;
  schema: JsonSchema;
  value: unknown;
  onChange: (v: unknown) => void;
  disabled?: boolean;
}) {
  const kind = typeOf(schema);
  const placeholder = schema.default === undefined ? undefined : String(schema.default);
  switch (kind) {
    case "enum": {
      const items = (schema.enum ?? []).map((v) => ({ value: String(v), label: String(v) }));
      return (
        <Select
          items={items}
          value={value === undefined ? null : String(value)}
          onValueChange={(v) => onChange(schema.enum?.find((x) => String(x) === v) ?? v)}
          disabled={disabled}
        >
          <SelectTrigger id={id} className="w-full">
            <SelectValue placeholder={placeholder ?? t("journeys.choose")} />
          </SelectTrigger>
          <SelectPopup>
            {items.map((o) => (
              <SelectItem key={o.value} value={o.value}>
                {o.label}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
      );
    }
    case "boolean":
      return (
        <Switch
          id={id}
          checked={value === undefined ? schema.default === true : value === true}
          disabled={disabled}
          onCheckedChange={(v) => onChange(v)}
        />
      );
    case "number":
    case "integer":
      return (
        <Input
          id={id}
          type="number"
          inputMode={kind === "integer" ? "numeric" : "decimal"}
          step={kind === "integer" ? 1 : "any"}
          min={schema.minimum}
          max={schema.maximum}
          className="tabular-nums"
          placeholder={placeholder}
          value={typeof value === "number" ? String(value) : ""}
          disabled={disabled}
          onChange={(e) => onChange(e.target.value === "" ? undefined : Number(e.target.value))}
        />
      );
    case "object":
    case "array":
      return <JsonLiteral id={id} value={value} onChange={onChange} disabled={disabled} />;
    default:
      return (
        <Input
          id={id}
          placeholder={placeholder}
          value={typeof value === "string" ? value : ""}
          disabled={disabled}
          onChange={(e) => onChange(e.target.value === "" ? undefined : e.target.value)}
        />
      );
  }
}

function JsonLiteral({
  id,
  value,
  onChange,
  disabled,
}: {
  id: string;
  value: unknown;
  onChange: (v: unknown) => void;
  disabled?: boolean;
}) {
  const [text, setText] = useState(value === undefined ? "" : JSON.stringify(value, null, 2));
  const [bad, setBad] = useState(false);
  return (
    <>
      <Textarea
        id={id}
        rows={3}
        className="font-mono"
        value={text}
        disabled={disabled}
        aria-invalid={bad || undefined}
        onChange={(e) => setText(e.target.value)}
        onBlur={() => {
          if (text.trim() === "") {
            setBad(false);
            onChange(undefined);
            return;
          }
          try {
            onChange(JSON.parse(text));
            setBad(false);
          } catch {
            setBad(true);
          }
        }}
      />
      {bad && <p className="text-destructive-foreground text-xs">{t("journeys.json_invalid")}</p>}
    </>
  );
}
