// Parts the marketing pages share (08 "Marketing", #216): provider and CRM labels, the cohort/template pickers, the
// key field derived from a name, and the row ⋯ menu.
import { Code, Ellipsis } from "lucide-react";
import type { ReactNode } from "react";
import { kindIcon } from "@/components/brand-icons";
import { KindLabel } from "@/components/kind-label";
import { useScope } from "@/components/scripts/parts";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Picker, type PickerOption } from "@/components/ui/picker";
import { useOpQuery } from "@/lib/api";
import { type MessageKey, t } from "@/lib/i18n";
import { KEY_RE, keyOf, type Provider, type Template } from "@/lib/marketing";
import { can } from "@/lib/session";
import { cn } from "@/lib/utils";

export { useScope };

/** A provider as its logo and label; a script provider shows its label and script (`script:<slug>`). */
export function ProviderLabel({
  provider,
  providers,
  className,
}: {
  provider: string;
  providers?: Provider[];
  className?: string;
}) {
  if (provider.startsWith("script:")) {
    const p = providers?.find((x) => x.provider === provider);
    return (
      <span
        title={provider}
        className={cn(
          "inline-flex min-w-0 items-center gap-1.5 [&_svg]:size-4 [&_svg]:shrink-0",
          className,
        )}
      >
        <Code aria-hidden className="text-muted-foreground" />
        <span className="truncate">{p?.label ?? provider.slice(7)}</span>
      </span>
    );
  }
  return <KindLabel set="messaging_provider" value={provider} className={className} />;
}

/** A provider's logo (a script provider: the code mark). */
export const providerIcon = (provider: string): ReactNode =>
  provider.startsWith("script:") ? <Code aria-hidden /> : kindIcon(provider);

/** The env's providers (built-in and script ones), cached for the page. */
export function useProviders() {
  const { env, project } = useScope();
  return useOpQuery<{ providers: Provider[] }>(
    "channels.providers",
    { env_id: env.id },
    { enabled: can(project, "messaging:read"), staleTime: 60_000 },
  );
}

/** The project's cohorts for a picker (needs `cohorts:read`; else the id stays free text where it is shown). */
export function useCohorts() {
  const { project } = useScope();
  const q = useOpQuery<{ cohorts?: { id: string; name: string }[] }>(
    "cohorts.list",
    { project_id: project.id, limit: 200 },
    { enabled: can(project, "cohorts:read") },
  );
  return q.data?.cohorts ?? [];
}

export function CohortPicker({
  value,
  onChange,
  label = t("mk.cohort"),
}: {
  value: string | null;
  onChange: (id: string | null) => void;
  label?: string;
}) {
  const cohorts = useCohorts();
  const options: PickerOption[] = cohorts.map((c) => ({ value: c.id, label: c.name, hint: c.id }));
  if (value && !cohorts.some((c) => c.id === value)) options.push({ value, label: value });
  return (
    <Picker
      label={label}
      className="w-full"
      placeholder={t("mk.pick_cohort")}
      empty={t("mk.no_cohorts")}
      options={options}
      value={value}
      onChange={onChange}
    />
  );
}

/** The cohort's name when it is known, else its id. */
export function CohortName({ id }: { id: string | null }) {
  const cohorts = useCohorts();
  if (!id) return <span className="text-muted-foreground">—</span>;
  const c = cohorts.find((x) => x.id === id);
  return <span className="truncate">{c?.name ?? id}</span>;
}

/** The project's templates for a picker, by key (or id), optionally of one channel. */
export function TemplatePicker({
  value,
  onChange,
  channel,
  by = "key",
  label = t("mk.template"),
  optional,
  size,
}: {
  value: string | null;
  onChange: (v: string | null) => void;
  channel?: string;
  by?: "key" | "id";
  label?: string;
  optional?: boolean;
  size?: "sm" | "default";
}) {
  const { project } = useScope();
  const q = useOpQuery<{ templates: Template[] }>("templates.list", {
    project_id: project.id,
    limit: 200,
    ...(channel ? { channel } : {}),
  });
  const options: PickerOption[] = [
    ...(optional ? [{ value: "", label: t("mk.any_template") }] : []),
    ...(q.data?.templates ?? []).map((tp) => ({
      value: by === "key" ? tp.key : tp.id,
      label: tp.name,
      hint: tp.key,
    })),
  ];
  return (
    <Picker
      label={label}
      className="w-full"
      size={size}
      // the "any" row clears the pick; with nothing picked the trigger shows the muted placeholder
      placeholder={optional ? t("mk.any_template") : t("mk.pick_template")}
      empty={t("mk.no_templates")}
      options={options}
      value={value || null}
      onChange={(v) => onChange(v || null)}
    />
  );
}

/**
 * A name field whose key is derived (DESIGN.md "Derive instead of asking"): the key shows under the name in mono;
 * the key input appears only when the derived key is invalid or the member chose to edit it.
 */
export function NameKeyFields({
  name,
  setName,
  keyValue,
  setKey,
  touched,
  setTouched,
  nameLabel = t("mk.name"),
}: {
  name: string;
  setName: (v: string) => void;
  keyValue: string;
  setKey: (v: string) => void;
  touched: boolean;
  setTouched: (v: boolean) => void;
  nameLabel?: string;
}) {
  const shown = touched ? keyValue : keyOf(name);
  const invalid = name.trim() !== "" && !KEY_RE.test(shown);
  return (
    <>
      <Field>
        <FieldLabel>{nameLabel}</FieldLabel>
        <Input value={name} required maxLength={200} onChange={(e) => setName(e.target.value)} />
        {!touched && shown && !invalid && (
          <FieldDescription className="flex items-center gap-2">
            <span className="font-mono">{shown}</span>
            <button
              type="button"
              className="text-muted-foreground underline-offset-2 hover:text-foreground hover:underline"
              onClick={() => {
                setKey(shown);
                setTouched(true);
              }}
            >
              {t("mk.edit_key")}
            </button>
          </FieldDescription>
        )}
      </Field>
      {(touched || invalid) && (
        <Field>
          <FieldLabel>{t("mk.key")}</FieldLabel>
          <Input
            value={shown}
            required
            className="font-mono"
            aria-invalid={!KEY_RE.test(shown) || undefined}
            pattern="[a-z0-9][a-z0-9_.\-]{0,63}"
            onChange={(e) => {
              setTouched(true);
              setKey(e.target.value);
            }}
          />
          <FieldDescription>{t("mk.key_help")}</FieldDescription>
        </Field>
      )}
    </>
  );
}

/** The derived or typed key of a NameKeyFields pair. */
export const derivedKey = (name: string, key: string, touched: boolean) =>
  touched ? key : keyOf(name);

/** A row's ⋯ menu (actions of one row; destructive ones last). */
export function RowMenu({ label, children }: { label: string; children: ReactNode }) {
  return (
    <Menu>
      <MenuTrigger
        render={<Button size="icon-xs" variant="ghost" aria-label={label} />}
        onClick={(e) => e.stopPropagation()}
      >
        <Ellipsis aria-hidden />
      </MenuTrigger>
      <MenuPopup align="end">{children}</MenuPopup>
    </Menu>
  );
}

/** A translated enum value (`mk.<prefix>_<value>`), the raw value when no message exists. */
export function label(prefix: string, value: string | null | undefined): string {
  if (!value) return "—";
  // a value newer than this build has no message: t() gives undefined for it
  return (t(`mk.${prefix}_${value}` as MessageKey) as string | undefined) ?? value;
}

/** A labelled control in a field grid; `wide` takes the whole row. */
export function F({
  label: l,
  wide,
  hint,
  children,
}: {
  label: string;
  wide?: boolean;
  hint?: string;
  children: ReactNode;
}) {
  return (
    <Field className={cn("min-w-0", wide && "sm:col-span-2")}>
      <FieldLabel>{l}</FieldLabel>
      {children}
      {hint && <FieldDescription>{hint}</FieldDescription>}
    </Field>
  );
}
