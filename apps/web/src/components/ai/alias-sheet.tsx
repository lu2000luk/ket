// The alias sheet (04 §6.2): create or edit an alias's project-level fields (slug, kind, descriptions, required
// capabilities, tags, default params); the per-environment targets live on the alias page.
import { useNavigate } from "@tanstack/react-router";
import { useState } from "react";
import {
  JsonField,
  ListField,
  SelectField,
  SheetForm,
  TextField,
  useEnvScope,
} from "@/components/ai/parts";
import type { FilterDef } from "@/components/filter-bar";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Textarea } from "@/components/ui/textarea";
import { type Alias, CAPABILITIES, KINDS, type Kind, parseJson, pretty } from "@/lib/ai";
import { useOpMutation } from "@/lib/api";
import { parseIds } from "@/lib/flags";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

const ALIAS = /^[a-z0-9][a-z0-9_.-]{0,63}$/;

/** The kind filter chip (FilterBar) of the alias and catalog lists. */
export const kindFilter: FilterDef = {
  key: "kind",
  label: t("ai.kind"),
  options: KINDS.map((k) => ({ value: k, label: t(`ai.kind_${k}`) })),
};

/** Toggle chips over the catalog capabilities (alias `requires`, catalog filters). */
export function CapabilityChips({
  value,
  onChange,
}: {
  value: string[];
  onChange: (v: string[]) => void;
}) {
  return (
    <div className="flex flex-wrap gap-1.5">
      {CAPABILITIES.map((c) => {
        const on = value.includes(c);
        return (
          <button
            key={c}
            type="button"
            aria-pressed={on}
            onClick={() => onChange(on ? value.filter((x) => x !== c) : [...value, c])}
            className="h-6 rounded-sm border px-1.5 font-mono text-micro outline-none transition-colors duration-(--duration-fast) hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring aria-pressed:border-brand aria-pressed:bg-brand-subtle aria-pressed:text-brand-text"
          >
            {c}
          </button>
        );
      })}
    </div>
  );
}

export function AliasSheet({
  alias,
  onClose,
  onCreated,
}: {
  alias: Alias | null;
  onClose: () => void;
  /** instead of opening the new alias (a picker selects it, keeping its own form) */
  onCreated?: (a: Alias) => void;
}) {
  const { org, project, env } = useEnvScope();
  const navigate = useNavigate();
  const [slug, setSlug] = useState(alias?.slug ?? "");
  const [kind, setKind] = useState<Kind>(alias?.kind ?? "chat");
  const [description, setDescription] = useState(alias?.description ?? "");
  const [usage, setUsage] = useState(alias?.usage_description ?? "");
  const [tags, setTags] = useState((alias?.tags ?? []).join("\n"));
  const [requires, setRequires] = useState<string[]>(alias?.requires ?? []);
  const [params, setParams] = useState(pretty(alias?.default_params));
  const p = parseJson(params);
  const base = `/${org.slug}/${project.slug}/${env.slug}/ai/models`;
  const create = useOpMutation<Alias>("ai_aliases.create", {
    onSuccess: (a) => {
      toast.success(t("ai.alias_created", { slug: a.slug }));
      onClose();
      if (onCreated) return onCreated(a);
      void navigate({ href: `${base}/${encodeURIComponent(a.slug)}` });
    },
  });
  const update = useOpMutation<Alias>("ai_aliases.update", {
    onSuccess: (a) => {
      toast.success(t("ai.alias_saved", { slug: a.slug }));
      onClose();
    },
  });
  const ok = ALIAS.test(slug) && p.ok;
  const input = {
    project_id: project.id,
    kind,
    description: description || null,
    usage_description: usage || null,
    tags: parseIds(tags),
    requires,
    default_params: p.ok ? (p.value as Record<string, unknown>) : {},
  };

  return (
    <SheetForm
      open
      onOpenChange={(o) => !o && onClose()}
      title={alias ? t("ai.alias_edit", { slug: alias.slug }) : t("ai.alias_new")}
      description={t("ai.alias_new_body")}
      submitLabel={alias ? t("ai.save") : t("ai.create")}
      disabled={!ok}
      pending={create.isPending || update.isPending}
      error={create.error ?? update.error}
      onSubmit={() =>
        alias ? update.mutate({ ...input, alias: alias.slug }) : create.mutate({ ...input, slug })
      }
    >
      <TextField
        label={t("ai.alias")}
        value={slug}
        mono
        autoFocus={!alias}
        disabled={!!alias}
        placeholder="smart"
        invalid={slug !== "" && !ALIAS.test(slug)}
        hint={t("ai.alias_hint")}
        onChange={setSlug}
      />
      <SelectField
        label={t("ai.kind")}
        value={kind}
        options={KINDS.map((k): [Kind, string] => [k, t(`ai.kind_${k}`)])}
        onChange={setKind}
        hint={kind === "decision" ? t("ai.kind_decision_hint") : t("ai.kind_hint")}
      />
      <OptionalFields>
        <OptionalField label={t("ai.description")} set={description !== ""}>
          <TextField label={t("ai.description")} value={description} onChange={setDescription} />
        </OptionalField>
        <OptionalField label={t("ai.usage_description")} set={usage !== ""}>
          <div className="flex w-full flex-col gap-2">
            <label htmlFor="alias-usage" className="font-medium text-sm">
              {t("ai.usage_description")}
            </label>
            <Textarea
              id="alias-usage"
              rows={3}
              value={usage}
              onChange={(e) => setUsage(e.target.value)}
            />
            <p className="text-muted-foreground text-xs">{t("ai.usage_description_hint")}</p>
          </div>
        </OptionalField>
        <OptionalField label={t("ai.requires")} set={requires.length > 0}>
          <div className="flex flex-col gap-2">
            <span className="font-medium text-sm">{t("ai.requires")}</span>
            <CapabilityChips value={requires} onChange={setRequires} />
            <p className="text-muted-foreground text-xs">{t("ai.requires_hint")}</p>
          </div>
        </OptionalField>
        <OptionalField label={t("ai.tags")} set={tags.trim() !== ""}>
          <ListField label={t("ai.tags")} value={tags} onChange={setTags} rows={2} />
        </OptionalField>
        <OptionalField label={t("ai.default_params")} set={params.trim() !== ""}>
          <JsonField
            label={t("ai.default_params")}
            value={params}
            onChange={setParams}
            hint={t("ai.default_params_hint")}
          />
        </OptionalField>
      </OptionalFields>
    </SheetForm>
  );
}
