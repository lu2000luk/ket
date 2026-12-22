// Behavior policies of this env (08 §2.5 `/policies`, 05 §8.6): a status summary, URL-synced status chips and
// search, and the list with each policy's candidate flags, explore/holdout shares, delta source (with the
// "possibly biased" badge for observational deltas) and serving model. "New policy" creates a draft from a
// behavior space, one candidate flag, one conditioned target and a preset; the page edits the rest.

import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Pause, Play, Plus, Route as RouteIcon } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { ErrorFix } from "@/components/error-fix";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { Choice } from "@/components/flags/choice";
import { EntityIcon } from "@/components/icons/entity-icon";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { PolicyStatusBadge } from "@/components/policies/status";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Sheet, SheetPopup } from "@/components/ui/sheet";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { keyFromName } from "@/lib/experiments";
import type { EnvFlag } from "@/lib/flags";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import {
  POLICY_STATUSES,
  type Policy,
  type PolicyStatus,
  PRESETS,
  type Preset,
  sharesLabel,
} from "@/lib/policies";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/policies/")({
  validateSearch: (s: Record<string, unknown>): { status?: string } =>
    typeof s.status === "string" && POLICY_STATUSES.includes(s.status as PolicyStatus)
      ? { status: s.status }
      : {},
  component: PoliciesPage,
});

function PoliciesPage() {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const [status] = useUrlFilter("status");
  const [search, setSearch] = useState("");
  const [creating, setCreating] = useState(false);
  const base = `/${org.slug}/${project.slug}/${env.slug}/policies`;
  const canWrite = can(project, "experiments:write");
  const needle = useDebounced(search.trim(), 250);
  const q = useOpPages<{ policies: Policy[]; next: string | null; total?: number | null }>(
    "policies.list",
    { env_id: env.id, limit: 100, ...(status ? { status } : {}), ...(needle ? { q: needle } : {}) },
  );
  const rows = q.data?.pages.flatMap((p) => p.policies) ?? [];
  const filtered = needle !== "" || !!status;
  const done = (msg: MessageKey) => ({
    onSuccess: () => toast.success(t(msg)),
    onError: (e: Error) => toast.error(e),
  });
  const start = useOpMutation("policies.start", done("pol.started"));
  const pause = useOpMutation("policies.pause", done("pol.paused"));
  const resume = useOpMutation("policies.resume", done("pol.resumed"));

  const columns: Column<Policy>[] = [
    {
      id: "policy",
      header: t("pol.policy"),
      className: "min-w-52",
      title: (p) => p.name,
      cell: (p) => (
        <Link
          to={`${base}/${encodeURIComponent(p.key)}` as "/"}
          className="flex min-w-0 flex-col outline-none hover:underline focus-visible:underline"
        >
          <span className="truncate font-medium">{p.name}</span>
          <span className="truncate text-mono text-muted-foreground">{p.key}</span>
        </Link>
      ),
    },
    { id: "status", header: t("pol.status"), cell: (p) => <PolicyStatusBadge status={p.status} /> },
    {
      id: "flags",
      header: t("pol.candidates"),
      title: (p) => p.definition.candidates.map((c) => c.flag).join(", "),
      cell: (p) => (
        <span className="truncate text-mono">
          {p.definition.candidates.map((c) => c.flag).join(", ")}
        </span>
      ),
    },
    {
      id: "shares",
      header: t("pol.shares"),
      cell: (p) => (
        <span className="flex items-center gap-2 whitespace-nowrap">
          {p.preset && <span>{t(`pol.preset_${p.preset}` as MessageKey)}</span>}
          <span className="text-meta text-muted-foreground tabular-nums">
            {sharesLabel(p.definition)}
          </span>
        </span>
      ),
    },
    {
      id: "source",
      header: t("pol.delta_source"),
      cell: (p) =>
        p.definition.delta_source === "observational" ? (
          <StatusBadge
            tone="warning"
            label={t("pol.source_observational")}
            title={t("pol.biased")}
          />
        ) : (
          <span className="text-muted-foreground">{t("pol.source_randomized")}</span>
        ),
    },
    {
      id: "model",
      header: t("pol.model"),
      cell: (p) =>
        p.current_model != null && p.fitted_at ? (
          <span className="whitespace-nowrap">
            <span className="tabular-nums">v{p.current_model}</span>
            <time
              dateTime={p.fitted_at}
              title={formatDateTime(p.fitted_at)}
              className="ms-2 text-meta text-muted-foreground"
            >
              {formatAgo(p.fitted_at)}
            </time>
          </span>
        ) : (
          <span className="text-muted-foreground">{t("pol.not_fitted")}</span>
        ),
    },
    {
      id: "updated",
      header: t("pol.updated"),
      cell: (p) => (
        <time dateTime={p.updated_at} title={formatDateTime(p.updated_at)}>
          {formatAgo(p.updated_at)}
        </time>
      ),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("pol.title")}
        actions={
          canWrite && (
            <HideWhenEmpty>
              <Button onClick={() => setCreating(true)}>
                <Plus aria-hidden />
                {t("pol.new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      <KpiStrip label={t("pol.summary")}>
        {(["learning", "active", "paused", "halted"] as const).map((s) => (
          <StatusCount
            key={s}
            envId={env.id}
            status={s}
            selected={status === s}
            onSelect={() =>
              void navigate({ to: ".", search: status === s ? {} : { status: s }, replace: true })
            }
          />
        ))}
      </KpiStrip>
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="policies"
          label={t("pol.title")}
          columns={columns}
          rows={q.isPending ? undefined : rows}
          rowKey={(p) => p.id}
          loading={q.isPending}
          paging={q}
          onOpen={(p) => void navigate({ href: `${base}/${encodeURIComponent(p.key)}` })}
          rowActions={(p) => {
            const live = p.status === "learning" || p.status === "active";
            const run = p.status === "draft" ? start : live ? pause : resume;
            const label = p.status === "draft" ? "start" : live ? "pause" : "resume";
            return [
              canWrite && {
                id: "run",
                label: t(`pol.action_${label}` as MessageKey),
                icon: live ? <Pause aria-hidden /> : <Play aria-hidden />,
                onSelect: () => run.mutate({ env_id: env.id, id: p.key }),
              },
              copyAction("copy-name", t("menu.copy_name"), p.key),
            ];
          }}
          toolbar={
            <FilterBar
              filters={[
                {
                  key: "status",
                  label: t("pol.status"),
                  options: POLICY_STATUSES.map((s) => ({
                    value: s,
                    label: t(`pol.status_${s}` as MessageKey),
                  })),
                },
              ]}
            >
              <Input
                type="search"
                size="sm"
                aria-label={t("pol.search")}
                placeholder={t("pol.search")}
                className="w-56 max-w-full"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
              />
            </FilterBar>
          }
          empty={
            <EmptyState
              firstRun
              variant={filtered ? "no-results" : "first-run"}
              icon={filtered ? undefined : <RouteIcon aria-hidden />}
              title={filtered ? t("pol.none_match") : t("pol.none")}
              description={filtered ? t("pol.none_match_body") : t("pol.none_body")}
              action={
                !filtered && canWrite ? (
                  <Button variant="outline" onClick={() => setCreating(true)}>
                    {t("pol.new")}
                  </Button>
                ) : undefined
              }
            />
          }
        />
      )}
      {creating && (
        <NewPolicy
          onClose={() => setCreating(false)}
          onCreated={(p) => void navigate({ href: `${base}/${encodeURIComponent(p.key)}` })}
        />
      )}
    </Page>
  );
}

function NewPolicy({
  onClose,
  onCreated,
}: {
  onClose: () => void;
  onCreated: (p: Policy) => void;
}) {
  const { project, env } = Route.useRouteContext();
  const spaces = useOpQuery<{ behavior_spaces: { id: string; key: string; name: string }[] }>(
    "behavior_spaces.list",
    { project_id: project.id, limit: 200 },
  );
  const flags = useOpQuery<{ flags: EnvFlag[] }>("flags.list", { env_id: env.id, limit: 200 });
  const [name, setName] = useState("");
  const [key, setKey] = useState<string | null>(null);
  const [space, setSpace] = useState<string | null>(null);
  const [flagKey, setFlagKey] = useState<string | null>(null);
  const [event, setEvent] = useState("purchase");
  const [preset, setPreset] = useState<Preset>("balanced");
  const [source, setSource] = useState<"randomized" | "observational">("randomized");
  const effectiveKey = key ?? keyFromName(name).replace(/\./g, "-");
  const flag = flags.data?.flags.find((f) => f.key === flagKey);
  const create = useOpMutation<Policy>("policies.create", {
    onSuccess: (p) => {
      toast.success(t("pol.created"));
      onCreated(p);
    },
  });
  const ok =
    name.trim() !== "" &&
    /^[a-z0-9_-]{1,64}$/.test(effectiveKey) &&
    !!space &&
    !!flag &&
    flag.variants.length >= 2 &&
    event.trim() !== "";

  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" aria-label={t("pol.new")}>
        <form
          className="flex h-full flex-col"
          onSubmit={(e) => {
            e.preventDefault();
            if (!ok || !flag || !space) return;
            create.mutate({
              env_id: env.id,
              key: effectiveKey,
              name: name.trim(),
              definition: {
                space,
                candidates: [{ flag: flag.key, variants: flag.variants.map((v) => v.key) }],
                targets: [{ key: "goal", weight: 1, kind: "conditioned", event: event.trim() }],
                preset,
                delta_source: source,
              },
            });
          }}
        >
          <div className="flex flex-col gap-0.5 border-b p-4">
            <h2 className="text-section">{t("pol.new")}</h2>
            <p className="text-meta text-muted-foreground">{t("pol.new_body")}</p>
          </div>
          <div className="flex flex-1 flex-col gap-4 overflow-y-auto p-4">
            <Field>
              <FieldLabel>{t("pol.name")}</FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} autoFocus />
            </Field>
            <Field>
              <FieldLabel>{t("pol.key")}</FieldLabel>
              <Input
                className="font-mono"
                value={effectiveKey}
                onChange={(e) => setKey(e.target.value)}
              />
              <FieldDescription>{t("pol.key_help")}</FieldDescription>
            </Field>
            <Field>
              <FieldLabel>{t("pol.space")}</FieldLabel>
              <Choice
                label={t("pol.space")}
                value={space}
                options={(spaces.data?.behavior_spaces ?? []).map((s) => [s.key, s.name])}
                onChange={setSpace}
              />
              <FieldDescription>{t("pol.space_help")}</FieldDescription>
            </Field>
            <Field>
              <FieldLabel>{t("pol.candidate")}</FieldLabel>
              <Choice
                label={t("pol.candidate")}
                value={flagKey}
                options={(flags.data?.flags ?? []).map((f) => [f.key, f.name || f.key])}
                iconOf={(k) => (
                  <EntityIcon icon={flags.data?.flags.find((f) => f.key === k)?.icon} kind="flag" />
                )}
                onChange={setFlagKey}
              />
              <FieldDescription>
                {flag
                  ? t("pol.candidate_variants", {
                      variants: flag.variants.map((v) => v.key).join(", "),
                    })
                  : t("pol.candidate_help")}
              </FieldDescription>
            </Field>
            <Field>
              <FieldLabel>{t("pol.target_event")}</FieldLabel>
              <Input
                className="font-mono"
                value={event}
                onChange={(e) => setEvent(e.target.value)}
              />
              <FieldDescription>{t("pol.target_event_help")}</FieldDescription>
            </Field>
            <Field>
              <FieldLabel>{t("pol.preset")}</FieldLabel>
              <Choice
                label={t("pol.preset")}
                value={preset}
                options={PRESETS.map((p) => [p, t(`pol.preset_${p}_long` as MessageKey)])}
                onChange={setPreset}
              />
            </Field>
            <Field>
              <FieldLabel>{t("pol.delta_source")}</FieldLabel>
              <Choice
                label={t("pol.delta_source")}
                value={source}
                options={[
                  ["randomized", t("pol.source_randomized")],
                  ["observational", t("pol.source_observational")],
                ]}
                onChange={setSource}
              />
              <FieldDescription>{t("pol.delta_source_help")}</FieldDescription>
            </Field>
            {create.isError && <ErrorFix error={create.error} className="text-sm" />}
          </div>
          <div className="flex items-center justify-end gap-2 border-t p-4">
            <Button type="button" variant="ghost" onClick={onClose}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" disabled={!ok} loading={create.isPending}>
              {t("pol.create")}
            </Button>
          </div>
        </form>
      </SheetPopup>
    </Sheet>
  );
}

/** A summary card: the count of one status over every page (the list Op's `total`), whatever the chips filter. */
function StatusCount({
  envId,
  status,
  selected,
  onSelect,
}: {
  envId: string;
  status: PolicyStatus;
  selected: boolean;
  onSelect: () => void;
}) {
  const q = useOpQuery<{ total?: number | null }>("policies.list", {
    env_id: envId,
    status,
    limit: 1,
  });
  return (
    <KpiCard
      compare={false}
      label={t(`pol.status_${status}` as MessageKey)}
      value={q.isError ? null : (q.data?.total ?? undefined)}
      loading={q.isPending}
      error={q.isError}
      selected={selected}
      onSelect={onSelect}
    />
  );
}
