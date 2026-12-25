// The variables of a template as a form (`vars_schema`, 22 §12.1): one control per variable by its type, with the
// template's own default as the placeholder. Only what differs from a default is a value.
import { Choice } from "@/components/data/parts";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { t } from "@/lib/i18n";
import { type TemplateContent, type VarSchema, varKind } from "@/lib/legal";
import { cn } from "@/lib/utils";

export type Vars = Record<string, unknown>;

/** `vars` with `name` set, or without it when the value is empty. */
export function withVar(vars: Vars, name: string, value: unknown): Vars {
  const { [name]: _, ...rest } = vars;
  return value === undefined || value === "" ? rest : { ...rest, [name]: value };
}

/** The names a document still needs: required, without a value and without a default. */
export function missingVars(content: TemplateContent, vars: Vars): string[] {
  const props = content.vars_schema.properties ?? {};
  return (content.vars_schema.required ?? []).filter(
    (k) => vars[k] === undefined && props[k]?.default === undefined,
  );
}

/** What was typed as the Ops take it: lists without their empty lines, JSON parsed (the server says what is wrong). */
export function cleanVars(content: TemplateContent, vars: Vars): Vars {
  const props = content.vars_schema.properties ?? {};
  return Object.fromEntries(
    Object.entries(vars).flatMap(([k, v]) => {
      const kind = varKind(props[k]);
      if (kind === "list" && Array.isArray(v)) {
        const lines = v.map((l) => String(l).trim()).filter(Boolean);
        return lines.length ? [[k, lines]] : [];
      }
      if (kind === "json" && typeof v === "string")
        try {
          return [[k, JSON.parse(v)]];
        } catch {
          return [[k, v]];
        }
      return [[k, v]];
    }),
  );
}

const shown = (v: unknown) =>
  Array.isArray(v)
    ? v.join("\n")
    : v !== null && typeof v === "object"
      ? JSON.stringify(v)
      : String(v ?? "");

export function VarsForm({
  content,
  vars,
  onChange,
  disabled,
  className,
}: {
  content: TemplateContent;
  vars: Vars;
  onChange: (vars: Vars) => void;
  disabled?: boolean;
  className?: string;
}) {
  const props = Object.entries(content.vars_schema.properties ?? {});
  const required = new Set(content.vars_schema.required ?? []);
  if (props.length === 0) return null;
  return (
    <div className={cn("@container min-w-0", className)}>
      <div className="grid gap-x-6 gap-y-4 @2xl:grid-cols-2">
        {props.map(([name, schema]) => (
          <VarInput
            key={name}
            name={name}
            schema={schema}
            value={vars[name]}
            required={required.has(name) && schema.default === undefined}
            disabled={disabled}
            onChange={(v) => onChange(withVar(vars, name, v))}
          />
        ))}
      </div>
    </div>
  );
}

function VarInput({
  name,
  schema: s,
  value,
  required,
  disabled,
  onChange,
}: {
  name: string;
  schema: VarSchema;
  value: unknown;
  required: boolean;
  disabled?: boolean;
  onChange: (value: unknown) => void;
}) {
  const kind = varKind(s);
  const label = name.replace(/_/g, " ").replace(/^./, (c) => c.toUpperCase());
  const wide = kind === "long" || kind === "list" || kind === "json";
  const own = value !== undefined;
  const placeholder = s.default === undefined ? undefined : shown(s.default);
  const input =
    kind === "choice" ? (
      <Choice
        className="w-full"
        label={label}
        value={String(own ? value : (s.default ?? ""))}
        options={[
          ...(s.default === undefined ? [{ value: "", label: t("lg.var_unset") }] : []),
          ...(s.enum ?? []).map((v) => ({ value: v, label: v })),
        ]}
        onChange={(v) => onChange(v === s.default ? undefined : v)}
      />
    ) : wide ? (
      <Textarea
        rows={kind === "list" ? 4 : 2}
        disabled={disabled}
        placeholder={placeholder}
        value={own ? shown(value) : ""}
        maxLength={kind === "long" ? s.maxLength : undefined}
        onChange={(e) =>
          onChange(
            kind === "list" && e.target.value !== "" ? e.target.value.split("\n") : e.target.value,
          )
        }
      />
    ) : (
      <Input
        type={kind === "number" ? "number" : "text"}
        min={s.minimum}
        max={s.maximum}
        maxLength={s.maxLength}
        disabled={disabled}
        placeholder={placeholder}
        value={own ? shown(value) : ""}
        onChange={(e) =>
          onChange(
            kind === "number" && e.target.value !== "" ? Number(e.target.value) : e.target.value,
          )
        }
      />
    );
  return (
    <Field className={cn(wide && "@2xl:col-span-2")}>
      <span className="flex min-h-5 w-full items-center justify-between gap-2">
        <FieldLabel>
          {label}
          {required && <span className="text-destructive-foreground"> *</span>}
        </FieldLabel>
        {kind === "bool" ? (
          <Switch
            aria-label={label}
            disabled={disabled}
            checked={Boolean(own ? value : s.default)}
            onCheckedChange={(v) => onChange(v === Boolean(s.default) ? undefined : v)}
          />
        ) : (
          // always there: its place must not move the fields when the first letter is typed
          s.default !== undefined &&
          !disabled && (
            <Button
              type="button"
              size="xs"
              variant="ghost"
              className={cn("text-muted-foreground", !own && "invisible")}
              onClick={() => onChange(undefined)}
            >
              {t("lg.var_reset")}
            </Button>
          )
        )}
      </span>
      {kind !== "bool" && input}
      {s.description && s.description !== label && (
        <FieldDescription>{s.description}</FieldDescription>
      )}
    </Field>
  );
}
