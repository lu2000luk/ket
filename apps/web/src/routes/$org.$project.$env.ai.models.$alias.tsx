// One model alias (04 §6.2, §7, §18.2): this environment's targets (provider, model, priority, weight, live health),
// strategy, retries and timeouts, the client-abort action, sticky routing and the response cache, saved with
// ai_aliases.set_targets; a sidebar of the alias's project-level facts and its mapping in every environment.
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { AliasSheet } from "@/components/ai/alias-sheet";
import {
  ConfirmDelete,
  Facts,
  JsonField,
  KexField,
  SelectField,
  TextField,
  ToggleRow,
  useAiBase,
  useProviders,
} from "@/components/ai/parts";
import { Choice } from "@/components/flags/choice";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { NotFound, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { JsonInspector, JsonLeaf } from "@/components/ui/json-inspector";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import {
  type Alias,
  type Mapping,
  type ProviderStatus,
  parseJson,
  pretty,
  RETRY_ON,
  STRATEGIES,
  type Target,
} from "@/lib/ai";
import { ApiError, useOpMutation, useOpQuery } from "@/lib/api";
import { formatAgo, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/ai/models/$alias")({
  component: AliasPage,
});

const ABORT_VARS = [
  "request.model",
  "request.stream",
  "request.est_input_tokens",
  "key.kind",
  "provider.slug",
  "upstream_model",
  "stream.elapsed_ms",
  "stream.output_tokens_est",
];

function AliasPage() {
  const { alias: slug } = Route.useParams();
  const { project } = Route.useRouteContext();
  const base = useAiBase();
  const q = useOpQuery<Alias>("ai_aliases.get", { project_id: project.id, alias: slug });
  const [edit, setEdit] = useState(false);

  if (q.isError)
    return q.error instanceof ApiError && q.error.status === 404 ? (
      <NotFound />
    ) : (
      <QueryError error={q.error} retry={() => q.refetch()} />
    );
  if (q.isPending) return <PageSkeleton />;
  const a = q.data;

  return (
    <Page>
      <PageHeader
        breadcrumb={[{ label: t("ai.models_title"), href: `${base}/models` }, { label: a.slug }]}
        title={<span className="font-mono">{a.slug}</span>}
        description={a.description ?? undefined}
        meta={
          <>
            <Badge variant="outline">{t(`ai.kind_${a.kind}`)}</Badge>
            {a.reserved && <Badge variant="secondary">{t("ai.reserved")}</Badge>}
            {a.updated_at && <span>{t("ai.updated_ago", { ago: formatAgo(a.updated_at) })}</span>}
          </>
        }
        actions={
          can(project, "ai:write") && (
            <Button variant="outline" onClick={() => setEdit(true)}>
              {t("ai.alias_edit_short")}
            </Button>
          )
        }
      />
      <div className="grid gap-6 lg:grid-cols-[minmax(0,1fr)_320px]">
        <MappingEditor key={a.updated_at ?? "new"} alias={a} />
        <AliasSidebar alias={a} />
      </div>
      {edit && <AliasSheet alias={a} onClose={() => setEdit(false)} />}
    </Page>
  );
}

interface Row extends Target {
  key: number;
}

let rowKey = 0;
const toRows = (ts: Target[]): Row[] => ts.map((x) => ({ ...x, key: ++rowKey }));
const num = (s: string) => (s.trim() === "" ? undefined : Number(s));

function MappingEditor({ alias: a }: { alias: Alias }) {
  const { project, env } = Route.useRouteContext();
  const m: Mapping | undefined = a.mappings.find((x) => x.env_id === env.id);
  const providers = useProviders();
  const status = useOpQuery<{ providers: ProviderStatus[] }>("ai_status.get", { env_id: env.id });
  const canWrite = can(project, "ai:write");

  const [rows, setRows] = useState<Row[]>(() => toRows(m?.targets ?? []));
  const [strategy, setStrategy] = useState<Mapping["strategy"]>(m?.strategy ?? "priority_weighted");
  const [sticky, setSticky] = useState(m?.sticky ?? true);
  const [abort, setAbort] = useState<"cancel" | "drain" | "when">(
    m?.on_client_abort_when ? "when" : (m?.on_client_abort ?? "cancel"),
  );
  const [when, setWhen] = useState(m?.on_client_abort_when ?? "");
  const [attempts, setAttempts] = useState(m?.retry?.max_attempts?.toString() ?? "");
  const [perAttempt, setPerAttempt] = useState(m?.retry?.per_attempt_timeout_ms?.toString() ?? "");
  const [ttfb, setTtfb] = useState(m?.retry?.ttfb_timeout_ms?.toString() ?? "");
  const [total, setTotal] = useState(m?.total_timeout_ms?.toString() ?? "");
  const [retryOn, setRetryOn] = useState<string[]>(m?.retry?.retry_on ?? [...RETRY_ON.slice(0, 3)]);
  const [cacheOn, setCacheOn] = useState(m?.response_cache?.enabled ?? false);
  const [ttl, setTtl] = useState(m?.response_cache?.ttl_s?.toString() ?? "");
  const [semantic, setSemantic] = useState(pretty(m?.response_cache?.semantic));
  const [dirty, setDirty] = useState(false);
  const touch =
    <T,>(f: (v: T) => void) =>
    (v: T) => {
      f(v);
      setDirty(true);
    };

  const save = useOpMutation<{ warnings: string[] }>("ai_aliases.set_targets", {
    onSuccess: (r) => {
      setDirty(false);
      toast.success(
        t("ai.mapping_saved", { env: env.name }),
        r.warnings?.length ? r.warnings.join(" · ") : undefined,
      );
    },
  });
  const sem = parseJson(semantic);
  const valid =
    rows.every((r) => r.provider_id && r.upstream_model.trim()) &&
    sem.ok &&
    (abort !== "when" || when.trim() !== "");

  const providerOptions = (providers.data?.providers ?? [])
    .filter((p) => !p.overridden_by)
    .map((p): [string, string] => [p.id, p.slug]);
  const health = (r: Row) =>
    status.data?.providers
      .find((s) => s.provider_id === r.provider_id)
      ?.targets.find((x) => x.upstream_model === r.upstream_model);

  const setRow = (key: number, patch: Partial<Target>) => {
    setRows((rs) => rs.map((r) => (r.key === key ? { ...r, ...patch } : r)));
    setDirty(true);
  };

  function submit() {
    const retry = Object.fromEntries(
      Object.entries({
        max_attempts: num(attempts),
        per_attempt_timeout_ms: num(perAttempt),
        ttfb_timeout_ms: num(ttfb),
      }).filter(([, v]) => v !== undefined),
    );
    save.mutate({
      env_id: env.id,
      alias: a.slug,
      targets: rows.map(({ key: _k, ...x }) => ({
        provider_id: x.provider_id,
        upstream_model: x.upstream_model.trim(),
        ...(x.priority !== undefined ? { priority: x.priority } : {}),
        ...(x.weight !== undefined ? { weight: x.weight } : {}),
        ...(x.max_rpm ? { max_rpm: x.max_rpm } : {}),
        ...(x.forward_provider_prefs ? { forward_provider_prefs: true } : {}),
        ...(x.params_override && Object.keys(x.params_override).length
          ? { params_override: x.params_override }
          : {}),
      })),
      strategy,
      sticky,
      on_client_abort: abort === "drain" ? "drain" : "cancel",
      ...(abort === "when" ? { on_client_abort_when: when.trim() } : {}),
      retry: { ...retry, retry_on: retryOn },
      ...(num(total) !== undefined ? { total_timeout_ms: num(total) } : {}),
      response_cache: {
        enabled: cacheOn,
        ...(num(ttl) !== undefined ? { ttl_s: num(ttl) } : {}),
        ...(sem.ok && semantic.trim() ? { semantic: sem.value } : {}),
      },
    });
  }

  return (
    <form
      className="flex min-w-0 flex-col gap-8"
      onSubmit={(e) => {
        e.preventDefault();
        if (valid && canWrite) submit();
      }}
    >
      <Section
        title={t("ai.targets_in", { env: env.name })}
        description={t("ai.targets_body")}
        actions={
          <Choice
            label={t("ai.strategy")}
            className="w-48"
            value={strategy}
            options={STRATEGIES.map((s): [Mapping["strategy"], string] => [
              s,
              t(`ai.strategy_${s}`),
            ])}
            onChange={touch(setStrategy)}
            disabled={!canWrite}
          />
        }
      >
        {a.kind === "decision" && (
          <Alert variant="warning">
            <AlertDescription>{t("ai.decision_chat_warning")}</AlertDescription>
          </Alert>
        )}
        <Panel className="overflow-x-auto">
          <table className="w-full min-w-[640px] table-fixed text-sm">
            <thead className="text-micro text-muted-foreground">
              <tr className="h-8 border-b">
                <th className="w-9 px-3 text-start font-medium">#</th>
                <th className="w-36 px-2 text-start font-medium">{t("ai.provider")}</th>
                <th className="px-2 text-start font-medium">{t("ai.upstream_model")}</th>
                <th className="w-20 px-2 text-end font-medium">{t("ai.priority")}</th>
                <th className="w-20 px-2 text-end font-medium">{t("ai.weight")}</th>
                <th className="w-28 px-2 text-start font-medium">{t("ai.health")}</th>
                <th className="w-10 px-2" />
              </tr>
            </thead>
            <tbody>
              {rows.length === 0 && (
                <tr>
                  <td colSpan={7} className="px-3 py-6 text-center text-muted-foreground">
                    {t("ai.targets_none", { env: env.name })}
                  </td>
                </tr>
              )}
              {rows.map((r, i) => {
                const h = health(r);
                return (
                  <tr key={r.key} className="h-11 border-b last:border-b-0">
                    <td className="px-3 text-muted-foreground tabular-nums">{i + 1}</td>
                    <td className="px-2">
                      <Choice
                        label={t("ai.provider_of", { n: i + 1 })}
                        className="w-full min-w-0"
                        value={r.provider_id || null}
                        options={providerOptions}
                        onChange={(provider_id) => setRow(r.key, { provider_id })}
                        disabled={!canWrite}
                      />
                    </td>
                    <td className="px-2">
                      <Input
                        aria-label={t("ai.model_of", { n: i + 1 })}
                        className="font-mono"
                        title={r.upstream_model || undefined}
                        value={r.upstream_model}
                        placeholder="anthropic/claude-sonnet-4.5"
                        disabled={!canWrite}
                        onChange={(e) => setRow(r.key, { upstream_model: e.target.value })}
                      />
                    </td>
                    <td className="px-2">
                      <Input
                        aria-label={t("ai.priority_of", { n: i + 1 })}
                        className="text-end tabular-nums"
                        inputMode="numeric"
                        value={r.priority?.toString() ?? ""}
                        placeholder={String(i)}
                        disabled={!canWrite}
                        onChange={(e) => setRow(r.key, { priority: num(e.target.value) })}
                      />
                    </td>
                    <td className="px-2">
                      <Input
                        aria-label={t("ai.weight_of", { n: i + 1 })}
                        className="text-end tabular-nums"
                        inputMode="numeric"
                        value={r.weight?.toString() ?? ""}
                        placeholder="1"
                        disabled={!canWrite}
                        onChange={(e) => setRow(r.key, { weight: num(e.target.value) })}
                      />
                    </td>
                    <td className="px-2">
                      {h ? (
                        <StatusBadge
                          tone={
                            h.state === "closed"
                              ? "success"
                              : h.state === "open"
                                ? "error"
                                : "warning"
                          }
                          label={t(`ai.breaker_${h.state}`)}
                          title={t(`ai.breaker_tip_${h.state}`)}
                        />
                      ) : (
                        <span className="text-muted-foreground text-xs">{t("ai.no_traffic")}</span>
                      )}
                    </td>
                    <td className="px-2">
                      <Button
                        type="button"
                        size="icon-xs"
                        variant="ghost"
                        aria-label={t("ai.remove_target", { n: i + 1 })}
                        disabled={!canWrite}
                        onClick={() => {
                          setRows((rs) => rs.filter((x) => x.key !== r.key));
                          setDirty(true);
                        }}
                      >
                        <Trash2 aria-hidden />
                      </Button>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
          {canWrite && (
            <div className="border-t px-3 py-2">
              <Button
                type="button"
                size="sm"
                variant="ghost"
                onClick={() => {
                  setRows((rs) => [
                    ...rs,
                    {
                      key: ++rowKey,
                      provider_id: providerOptions[0]?.[0] ?? "",
                      upstream_model: "",
                    },
                  ]);
                  setDirty(true);
                }}
              >
                <Plus aria-hidden />
                {t("ai.add_target")}
              </Button>
            </div>
          )}
        </Panel>
      </Section>

      <Section title={t("ai.reliability")} bordered>
        <div className="flex flex-col gap-4 p-4">
          <div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-4">
            <TextField
              label={t("ai.max_attempts")}
              value={attempts}
              type="number"
              placeholder="2"
              onChange={touch(setAttempts)}
              disabled={!canWrite}
            />
            <TextField
              label={t("ai.per_attempt_ms")}
              value={perAttempt}
              type="number"
              placeholder="60000"
              onChange={touch(setPerAttempt)}
              disabled={!canWrite}
            />
            <TextField
              label={t("ai.ttfb_ms")}
              value={ttfb}
              type="number"
              placeholder="30000"
              onChange={touch(setTtfb)}
              disabled={!canWrite}
            />
            <TextField
              label={t("ai.total_ms")}
              value={total}
              type="number"
              placeholder="600000"
              onChange={touch(setTotal)}
              disabled={!canWrite}
            />
          </div>
          <div className="flex flex-col gap-2">
            <span className="font-medium text-sm">{t("ai.retry_on")}</span>
            <div className="flex flex-wrap gap-1.5">
              {RETRY_ON.map((c) => {
                const on = retryOn.includes(c);
                return (
                  <button
                    key={c}
                    type="button"
                    aria-pressed={on}
                    disabled={!canWrite}
                    onClick={() =>
                      touch(setRetryOn)(on ? retryOn.filter((x) => x !== c) : [...retryOn, c])
                    }
                    className="h-6 rounded-sm border px-1.5 font-mono text-micro outline-none hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring disabled:opacity-64 aria-pressed:border-brand aria-pressed:bg-brand-subtle aria-pressed:text-brand-text"
                  >
                    {c}
                  </button>
                );
              })}
            </div>
          </div>
        </div>
      </Section>

      <Section title={t("ai.client_abort")} bordered>
        <div className="flex flex-col gap-4 p-4">
          <SelectField
            label={t("ai.on_client_abort")}
            value={abort}
            options={[
              ["cancel", t("ai.abort_cancel")],
              ["drain", t("ai.abort_drain")],
              ["when", t("ai.abort_when")],
            ]}
            onChange={touch(setAbort)}
            disabled={!canWrite}
          />
          {abort === "when" && (
            <KexField
              label={t("ai.abort_when_expr")}
              value={when}
              onChange={touch(setWhen)}
              error={save.error}
              hint={t("ai.abort_when_hint")}
              vars={ABORT_VARS}
            />
          )}
        </div>
      </Section>

      <Section title={t("ai.caching")} bordered>
        <div className="flex flex-col gap-4 p-4">
          <ToggleRow
            label={t("ai.sticky")}
            description={t("ai.sticky_hint")}
            checked={sticky}
            onChange={touch(setSticky)}
            disabled={!canWrite}
          />
          <ToggleRow
            label={t("ai.response_cache")}
            description={t("ai.response_cache_hint")}
            checked={cacheOn}
            onChange={touch(setCacheOn)}
            disabled={!canWrite}
          />
          {cacheOn && (
            <div className="grid gap-4 sm:grid-cols-[12rem_minmax(0,1fr)]">
              <TextField
                label={t("ai.cache_ttl")}
                value={ttl}
                type="number"
                placeholder="3600"
                onChange={touch(setTtl)}
                disabled={!canWrite}
              />
              <JsonField
                label={t("ai.semantic_cache")}
                value={semantic}
                onChange={touch(setSemantic)}
                disabled={!canWrite}
                hint={t("ai.semantic_cache_hint")}
                rows={4}
              />
            </div>
          )}
        </div>
      </Section>

      {canWrite && (
        <div className="sticky bottom-0 z-10 -mx-4 flex items-center justify-end gap-3 border-t bg-background/95 px-4 py-3 backdrop-blur lg:-mx-6 lg:px-6">
          {save.error && !(save.error instanceof ApiError && save.error.details.line) ? (
            <p role="alert" className="me-auto text-destructive-foreground text-sm">
              {save.error.message}
            </p>
          ) : (
            <span className="me-auto text-meta text-muted-foreground">
              {dirty ? t("ai.unsaved") : m ? t("ai.saved_mapping") : t("ai.unmapped_hint")}
            </span>
          )}
          <Button type="submit" disabled={!valid || !dirty} loading={save.isPending}>
            {t("ai.save_mapping", { env: env.name })}
          </Button>
        </div>
      )}
    </form>
  );
}

function AliasSidebar({ alias: a }: { alias: Alias }) {
  const { org, project, env } = Route.useRouteContext();
  const base = useAiBase();
  const navigate = useNavigate();
  const [del, setDel] = useState(false);
  const remove = useOpMutation("ai_aliases.delete", {
    onSuccess: () => toast.success(t("ai.alias_deleted", { slug: a.slug })),
  });
  return (
    <aside className="flex min-w-0 flex-col gap-6">
      <Section title={t("ai.details")} bordered>
        <div className="p-4">
          <Facts
            items={[
              [t("ai.kind"), t(`ai.kind_${a.kind}`)],
              [t("ai.usage_description"), a.usage_description],
              [
                t("ai.requires"),
                a.requires.length ? (
                  <span key="requires" className="flex flex-wrap gap-1">
                    {a.requires.map((r) => (
                      <Badge key={r} variant="outline" className="font-mono">
                        {r}
                      </Badge>
                    ))}
                  </span>
                ) : null,
              ],
              [t("ai.tags"), a.tags.length ? a.tags.join(", ") : null],
              [
                t("ai.default_params"),
                Object.keys(a.default_params).length ? (
                  <dl key="params" className="flex flex-col gap-0.5 font-mono text-xs">
                    {Object.entries(a.default_params).map(([k, v]) => (
                      <div key={k} className="flex min-w-0 gap-1">
                        <dt className="text-muted-foreground">{k}</dt>
                        <dd className="min-w-0">
                          {v !== null && typeof v === "object" ? (
                            <JsonInspector value={v} label={k} framed={false} />
                          ) : (
                            <JsonLeaf value={v} />
                          )}
                        </dd>
                      </div>
                    ))}
                  </dl>
                ) : null,
              ],
            ]}
          />
        </div>
      </Section>
      <Section title={t("ai.environments")} bordered>
        <ul className="flex flex-col">
          {project.environments.map((e) => {
            const m = a.mappings.find((x) => x.env_id === e.id);
            return (
              <li
                key={e.id}
                className="flex h-10 items-center justify-between gap-2 border-b px-4 last:border-b-0"
              >
                <Link
                  to={
                    `/${org.slug}/${project.slug}/${e.slug}/ai/models/${encodeURIComponent(a.slug)}` as "/"
                  }
                  className="truncate text-sm hover:underline"
                  aria-current={e.id === env.id ? "page" : undefined}
                >
                  {e.name}
                </Link>
                {m?.targets.length ? (
                  <StatusBadge
                    tone="success"
                    label={t(m.targets.length === 1 ? "ai.one_target" : "ai.n_targets", {
                      n: m.targets.length,
                    })}
                  />
                ) : (
                  <StatusBadge tone="neutral" label={t("ai.unmapped")} />
                )}
              </li>
            );
          })}
        </ul>
      </Section>
      {can(project, "ai:write") && !a.reserved && (
        <div>
          <Button variant="destructive-outline" size="sm" onClick={() => setDel(true)}>
            {t("ai.alias_delete")}
          </Button>
        </div>
      )}
      <ConfirmDelete
        open={del}
        onOpenChange={setDel}
        title={t("ai.alias_delete_title", { slug: a.slug })}
        description={t("ai.alias_delete_body")}
        pending={remove.isPending}
        error={remove.error}
        onConfirm={() =>
          remove.mutate(
            { project_id: project.id, alias: a.slug },
            { onSuccess: () => void navigate({ href: `${base}/models` }) },
          )
        }
      />
    </aside>
  );
}
