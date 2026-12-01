// The one model field (DESIGN.md "Pickers", free text with suggestions): type a model name and pick from the catalog
// models this environment already has, with kind, context and prices beside each. Free text always stays allowed
// (a model not in the catalog yet, a variant). With `providerId` it suggests that provider's upstream ids (alias
// targets, the Add model form); without, aliases and `<provider>/<model>` direct names, and a typed `<slug>/` narrows
// to that provider. With `recentKey` the member's recent picks (this browser, `rememberRecent`) come first.
import { keepPreviousData } from "@tanstack/react-query";
import { useRouteContext } from "@tanstack/react-router";
import { useState } from "react";
import {
  Autocomplete,
  AutocompleteInput,
  AutocompleteItem,
  AutocompleteList,
  AutocompletePopup,
} from "@/components/ui/autocomplete";
import { type Alias, type CatalogModel, type Provider, perMtok, shortTokens } from "@/lib/ai";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { useDebounced } from "@/lib/use-debounced";
import { cn } from "@/lib/utils";

export interface ModelSuggestion {
  value: string;
  alias?: boolean;
  recent?: boolean;
  model?: CatalogModel;
}

const RECENT_MAX = 6;
const recentStore = (key: string) => `ket:ai:recent-models:${key}`;

/** The recent model names under `key`, newest first (empty when storage is unavailable). */
export function readRecent(key: string | undefined): string[] {
  if (!key) return [];
  try {
    const v: unknown = JSON.parse(localStorage.getItem(recentStore(key)) ?? "[]");
    return Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : [];
  } catch {
    return [];
  }
}

/** Puts `values` first in the recent list under `key` (de-duplicated, at most 6). */
export function rememberRecent(key: string, values: string[]): string[] {
  const next = [...new Set([...values, ...readRecent(key)])].slice(0, RECENT_MAX);
  try {
    localStorage.setItem(recentStore(key), JSON.stringify(next));
  } catch {
    // private mode or blocked storage: recents are a convenience
  }
  return next;
}

/** The catalog query input for what was typed: a `<slug>/` prefix of a known provider narrows to it. */
export function catalogQuery(
  typed: string,
  providerId: string | null | undefined,
  providers: Pick<Provider, "id" | "slug">[],
): { provider_id?: string; q?: string } {
  if (providerId !== undefined)
    return { ...(providerId ? { provider_id: providerId } : {}), ...(typed ? { q: typed } : {}) };
  const i = typed.indexOf("/");
  const p = i > 0 ? providers.find((x) => x.slug === typed.slice(0, i)) : undefined;
  if (p) {
    const rest = typed.slice(i + 1);
    return { provider_id: p.id, ...(rest ? { q: rest } : {}) };
  }
  return typed ? { q: typed } : {};
}

/**
 * Suggestions in display order: matching recent picks first, then matching aliases (free mode), then the catalog rows
 * as the server sent them; each name once.
 */
export function suggestions(
  typed: string,
  scoped: boolean,
  models: CatalogModel[],
  aliases: Pick<Alias, "slug">[],
  recent: string[] = [],
): ModelSuggestion[] {
  const needle = typed.toLowerCase();
  const hit = (v: string) => v.toLowerCase().includes(needle);
  const mine = recent.filter(hit).map((value): ModelSuggestion => ({ value, recent: true }));
  const own = scoped
    ? []
    : aliases
        .filter((a) => hit(a.slug))
        .map((a): ModelSuggestion => ({ value: a.slug, alias: true }));
  const rows = models.map(
    (m): ModelSuggestion => ({ value: scoped ? m.upstream_model : m.model, model: m }),
  );
  const seen = new Set<string>();
  return [...mine, ...own, ...rows].filter((s) => !seen.has(s.value) && seen.add(s.value));
}

export function ModelCombobox({
  value,
  onChange,
  label,
  providerId,
  placeholder,
  disabled,
  onBlur,
  invalid,
  size,
  className,
  recentKey,
}: {
  value: string;
  onChange: (v: string) => void;
  /** the accessible name */
  label: string;
  /** suggest this provider's upstream ids (null: none picked yet); undefined suggests aliases and direct names */
  providerId?: string | null;
  /** an example; scoped to a provider it defaults to one of that provider's models */
  placeholder?: string;
  disabled?: boolean;
  onBlur?: () => void;
  invalid?: boolean;
  size?: "sm" | "default";
  className?: string;
  /** list the recent picks stored under this key first (`rememberRecent`) */
  recentKey?: string;
}) {
  const { org, project, env } = useRouteContext({ from: "/$org/$project/$env" });
  const [open, setOpen] = useState(false);
  // the value the popup opened on: until it is edited, suggest everything instead of matches of the current model
  const [openedOn, setOpenedOn] = useState<string | null>(null);
  const scoped = providerId !== undefined;
  const debounced = useDebounced(value.trim(), 200);
  const typed = open && debounced === openedOn ? "" : debounced;
  const providers = useOpQuery<{ providers: Provider[] }>(
    "ai_providers.list",
    { org_id: org.id, project_id: project.id, env_id: env.id, limit: 200 },
    { enabled: !scoped && open, retry: false },
  );
  const filter = catalogQuery(typed, providerId, providers.data?.providers ?? []);
  const catalog = useOpQuery<{ models: CatalogModel[] }>(
    "ai_catalog.list",
    { env_id: env.id, limit: 50, ...filter },
    {
      // scoped and empty: also closed, so the placeholder can show one of the provider's models
      enabled: scoped ? !!providerId && (open || !typed) : open,
      placeholderData: keepPreviousData,
      retry: false,
      staleTime: 60_000,
    },
  );
  const aliases = useOpQuery<{ aliases: Alias[] }>(
    "ai_aliases.list",
    { project_id: project.id, limit: 200 },
    { enabled: !scoped && open, retry: false },
  );
  const recent = open && !scoped ? readRecent(recentKey) : [];
  const items = suggestions(
    typed,
    scoped,
    catalog.data?.models ?? [],
    aliases.data?.aliases ?? [],
    recent,
  );
  const example =
    placeholder ??
    (scoped && providerId && !value.trim() ? catalog.data?.models[0]?.upstream_model : undefined);

  return (
    <Autocomplete
      items={items}
      filteredItems={items}
      itemToStringValue={(s: ModelSuggestion) => s.value}
      value={value}
      onValueChange={(v) => onChange(v)}
      // nothing to suggest: no popup, the typed text stands
      open={open && items.length > 0}
      onOpenChange={(o) => {
        setOpenedOn(o ? value.trim() : null);
        setOpen(o);
      }}
      openOnInputClick
      disabled={disabled}
    >
      <AutocompleteInput
        size={size}
        aria-label={label}
        aria-invalid={invalid || undefined}
        // a long id ends in an ellipsis while the field is narrow (alias target table)
        className={cn("font-mono [&_input]:text-ellipsis", className)}
        title={value || undefined}
        placeholder={example}
        autoComplete="off"
        onBlur={onBlur}
        spellCheck={false}
      />
      <AutocompletePopup className="w-[min(32rem,var(--available-width))]">
        <AutocompleteList>
          {(s: ModelSuggestion) => (
            <AutocompleteItem key={s.value} value={s}>
              <SuggestionRow s={s} />
            </AutocompleteItem>
          )}
        </AutocompleteList>
      </AutocompletePopup>
    </Autocomplete>
  );
}

function SuggestionRow({ s }: { s: ModelSuggestion }) {
  const d = s.model?.data;
  return (
    <span className="flex min-w-0 flex-1 items-center gap-3">
      <span className="min-w-0 flex-1 truncate font-mono text-xs">{s.value}</span>
      <span className="flex shrink-0 items-center gap-2 text-muted-foreground text-xs tabular-nums">
        {s.recent ? (
          t("ai.recent")
        ) : s.alias ? (
          t("ai.alias")
        ) : (
          <>
            {d?.kind && d.kind !== "chat" && <span>{t(`ai.kind_${d.kind}`)}</span>}
            {d?.context_window != null && <span>{shortTokens(d.context_window)}</span>}
            {(d?.price_input != null || d?.price_output != null) && (
              <span>
                {perMtok(d?.price_input)} / {perMtok(d?.price_output)}
              </span>
            )}
          </>
        )}
      </span>
    </span>
  );
}
