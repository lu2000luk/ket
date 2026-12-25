// A connected Ket (21 §8.4, §9, §16): what it is and shares, its Ops with a form for each, the copies kept here, what
// is pushed there and questions asked of its data. The forms and tables are the integration page's own.
import { Link } from "@tanstack/react-router";
import { ArrowRight, ChartLine, Play, Plus, RefreshCw, Trash2 } from "lucide-react";
import { lazy, type ReactNode, Suspense, useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { ErrorFix } from "@/components/error-fix";
import { ForwardRules } from "@/components/otel/forward-rules";
import { type KindSchema, schemaFields } from "@/components/settings/kind-schema";
import {
  Ago,
  Coded,
  Facts,
  JsonView,
  Section,
  SettingsForm,
  useSave,
  when,
} from "@/components/settings/kit";
import { ResultsTable } from "@/components/sql/results-table";
import { EmptyState, QueryError } from "@/components/states";
import { ToggleChips } from "@/components/toggle-chips";
import { ActionMenu } from "@/components/ui/action-menu";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { type OpInput, useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { defaultQuery, encodeQuery } from "@/lib/insights/ast";
import type { MeOrg } from "@/lib/session";
import type { RawDialect, SqlResult } from "@/lib/sql";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";
import { Risk } from "./ops-picker";
import { envOptions, kindName, type Peer, type RemoteEnv, ROW_KINDS } from "./types";

const SqlEditor = lazy(() => import("@/components/sql/sql-editor"));

type PeerOp = {
  name: string;
  summary: string;
  description?: string;
  risk: string;
  input_schema?: KindSchema;
};
type OpsPage = { peer: Peer; ops: PeerOp[]; next: string | null };

/** the scope of every `ket_peers.*` call: this env and the integration's id */
export type PeerScope = { env_id: string; integration: string };

export const usePeer = (scope: PeerScope | null) =>
  useOpQuery<OpsPage>("ket_peers.ops", { ...scope, limit: 1 }, { enabled: scope !== null });

const envRef = (e: RemoteEnv) => (e.project_slug ? `${e.project_slug}/${e.slug}` : e.slug);
const pushed = (p: Peer): string[] =>
  Array.isArray(p.share?.push) ? p.share.push : Object.keys(p.share?.push ?? {});

// --- overview --------------------------------------------------------------------------------------------------

export function PeerOverview({ scope, canWrite }: { scope: PeerScope; canWrite: boolean }) {
  const q = usePeer(scope);
  const [trusting, setTrusting] = useState(false);
  const hello = useOpMutation<Peer>("ket_peers.handshake", {
    onSuccess: (p) => {
      setTrusting(false);
      if (!p.error) toast.success(t("kp.hello_done"));
    },
    onError: (e) => toast.error(e),
  });
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="col-span-full" />;
  const p = q.data?.peer;
  return (
    <>
      <Section
        title={t("kp.peer")}
        actions={
          canWrite && (
            <Button
              size="sm"
              variant="outline"
              loading={hello.isPending && !trusting}
              onClick={() => hello.mutate(scope)}
            >
              <RefreshCw aria-hidden />
              {t("kp.hello")}
            </Button>
          )
        }
      >
        {!p ? (
          <Skeleton className="h-48 w-full" />
        ) : (
          <div className="flex flex-col gap-4">
            {p.seen_instance_id ? (
              <Alert variant="error">
                <AlertTitle>{t("kp.identity")}</AlertTitle>
                <AlertDescription>
                  <p>{t("kp.identity_body")}</p>
                  <Facts
                    items={[
                      [t("kp.identity_was"), p.instance_id ?? "—", true],
                      [t("kp.identity_now"), p.seen_instance_id, true],
                    ]}
                  />
                  {canWrite && (
                    <div>
                      <Button size="sm" variant="outline" onClick={() => setTrusting(true)}>
                        {t("kp.trust")}
                      </Button>
                    </div>
                  )}
                </AlertDescription>
              </Alert>
            ) : (
              p.error && (
                <Alert variant="error">
                  <AlertDescription>{p.error}</AlertDescription>
                </Alert>
              )
            )}
            {p.kinds_unsupported.length > 0 && (
              <Alert variant="warning">
                <AlertDescription>
                  {t("kp.unsupported", { kinds: p.kinds_unsupported.map(kindName).join(", ") })}
                </AlertDescription>
              </Alert>
            )}
            <Facts
              items={[
                [t("ks.peer_name"), p.name],
                [t("ks.version"), p.ket_version],
                [t("kp.backend"), p.analytics_backend],
                [t("ks.instance"), p.instance_id ?? "—", !!p.instance_id],
                [t("kp.last_hello"), <Ago key="h" at={p.last_handshake_at} />],
              ]}
            />
          </div>
        )}
      </Section>
      <Section title={t("kp.gives")}>
        {!p ? (
          <Skeleton className="h-48 w-full" />
        ) : (
          <Facts
            items={[
              [
                t("ks.data"),
                (p.share?.data_kinds ?? [])
                  .map((k) =>
                    p.share?.filtered_kinds?.includes(k)
                      ? t("kp.filtered", { kind: kindName(k) })
                      : kindName(k),
                  )
                  .join(", ") || "—",
              ],
              [t("ks.envs"), p.environments.map(envRef).join(", ") || "—"],
              [t("ks.mode"), t(`ks.mode.${p.share?.mode ?? "read"}`)],
              [t("ks.pii"), t(`ks.pii.${p.share?.pii ?? "masked"}`)],
              [t("ks.sql"), p.share?.sql ? t("common.on") : t("common.off")],
              [t("ks.push"), pushed(p).map(kindName).join(", ") || "—"],
              [t("ks.expires"), p.share?.expires_at ? when(p.share.expires_at) : t("ks.never")],
              ...(p.limits?.requests_per_min
                ? [
                    [t("ks.limit.requests_per_min"), formatNumber(p.limits.requests_per_min)] as [
                      ReactNode,
                      ReactNode,
                    ],
                  ]
                : []),
            ]}
          />
        )}
      </Section>
      <ConfirmDialog
        open={trusting}
        onOpenChange={setTrusting}
        title={t("kp.trust_title")}
        description={t("kp.trust_body")}
        confirmLabel={t("kp.trust")}
        typed={p?.seen_instance_id?.slice(-6)}
        keepOpen
        pending={hello.isPending}
        error={hello.error}
        onConfirm={() => hello.mutate({ ...scope, confirm_instance_id: p?.seen_instance_id })}
      />
    </>
  );
}

// --- Ops -------------------------------------------------------------------------------------------------------

export function PeerOps({ scope }: { scope: PeerScope }) {
  const [search, setSearch] = useState("");
  const [open, setOpen] = useState<string | null>(null);
  const s = useDebounced(search.trim(), 250);
  const q = useOpPages<OpsPage>("ket_peers.ops", { ...scope, ...(s ? { q: s } : {}), limit: 100 });
  const columns: Column<PeerOp>[] = [
    {
      id: "name",
      header: t("ks.op"),
      className: "min-w-52 w-1/3",
      cell: (o) => (
        <button
          type="button"
          onClick={() => setOpen(o.name)}
          className="truncate rounded-sm font-medium font-mono text-mono outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
        >
          {o.name}
        </button>
      ),
    },
    {
      id: "summary",
      header: t("kp.op_does"),
      className: "w-2/3 max-w-0 min-w-52",
      title: (o) => o.summary,
      cell: (o) => <span className="truncate text-muted-foreground">{o.summary}</span>,
    },
    { id: "risk", header: t("kp.risk"), cell: (o) => <Risk risk={o.risk} /> },
  ];
  return (
    <Section variant="bare">
      <DataGrid
        id="ket-peer-ops"
        label={t("kp.ops")}
        columns={columns}
        rows={q.data?.pages.flatMap((p) => p.ops)}
        loading={q.isPending}
        paging={q}
        rowKey={(o) => o.name}
        onOpen={(o) => setOpen(o.name)}
        rowActions={(o) => [
          {
            id: "try",
            label: t("kp.try"),
            icon: <Play aria-hidden />,
            onSelect: () => setOpen(o.name),
          },
        ]}
        toolbar={
          <Input
            aria-label={t("ks.ops_search")}
            placeholder={t("ks.ops_search")}
            className="w-64"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
          />
        }
        empty={
          q.isError ? (
            <QueryError error={q.error} retry={() => q.refetch()} />
          ) : (
            <EmptyState
              level={2}
              variant={s ? "no-results" : undefined}
              title={s ? t("ks.ops_none") : t("kp.no_ops")}
              description={s ? undefined : t("kp.no_ops_body")}
            />
          )
        }
      />
      <Sheet open={open !== null} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup className="[--sheet-w:44rem]">
          {open && <TryOp key={open} scope={scope} name={open} />}
        </SheetPopup>
      </Sheet>
    </Section>
  );
}

/** One Op of the other instance as a form made from its input schema, and its answer. */
function TryOp({ scope, name }: { scope: PeerScope; name: string }) {
  const q = useOpQuery<OpsPage>("ket_peers.ops", { ...scope, q: name, schemas: true, limit: 50 });
  const op = q.data?.ops.find((o) => o.name === name);
  const [asking, setAsking] = useState<Record<string, unknown> | null>(null);
  const run = useOpMutation<{ result: unknown }>("ket_peers.op", {
    onSettled: () => setAsking(null),
  });
  const call = (input: Record<string, unknown>) => run.mutate({ ...scope, op: name, input });
  // a schema without titles: the names are what the other side documents
  const fields = schemaFields(op?.input_schema).map((f) => ({ ...f, wide: f.kind === "text" }));
  return (
    <>
      <SheetHeader>
        <SheetTitle className="flex items-center gap-3">
          <span className="truncate font-mono">{name}</span>
          {op && <Risk risk={op.risk} />}
        </SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-6">
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="" />
        ) : !op ? (
          <Skeleton className="h-40 w-full" />
        ) : (
          <>
            {op.description && (
              <p className="whitespace-pre-line text-body text-muted-foreground">
                <Coded>{op.description.trim()}</Coded>
              </p>
            )}
            <SettingsForm
              key={op.name}
              layout="plain"
              action
              value={{}}
              fields={fields}
              saveLabel={t("kp.run")}
              pending={run.isPending}
              onSave={(input) => (op.risk === "read" ? call(input) : setAsking(input))}
            />
            {run.isError && <ErrorFix error={run.error} />}
            {run.data && (
              <div className="flex flex-col gap-2">
                <h3 className="text-section">{t("kp.answer")}</h3>
                <div className="rounded-xl border bg-card p-3">
                  <JsonView value={run.data.result} label={t("kp.answer")} />
                </div>
              </div>
            )}
          </>
        )}
      </SheetBody>
      <ConfirmDialog
        open={asking !== null}
        onOpenChange={(o) => !o && setAsking(null)}
        title={t("kp.run_title", { op: name })}
        description={t("kp.run_body")}
        confirmLabel={t("kp.run")}
        destructive={op?.risk !== "write"}
        keepOpen
        pending={run.isPending}
        onConfirm={() => asking && call(asking)}
      />
    </>
  );
}

// --- sync ------------------------------------------------------------------------------------------------------

export interface SyncMapping {
  remote_env: string;
  env_id?: string;
  kinds?: string[];
  continuous?: boolean;
}

/** The environments copied here: from, into, what, and whether they stay in sync. */
export function PeerSync({
  scope,
  org,
  config,
  target,
  canWrite,
  backfill,
}: {
  scope: PeerScope;
  org: MeOrg;
  config: Record<string, unknown>;
  /** where the install is changed */
  target: OpInput;
  canWrite: boolean;
  /** the button that copies older data */
  backfill: ReactNode;
}) {
  const stored = (config.sync as SyncMapping[] | undefined) ?? [];
  const [maps, setMaps] = useState(stored);
  const save = useSave("integrations.update");
  const peer = usePeer(scope).data?.peer;
  const remote = peer?.environments ?? [];
  const kinds = (peer?.share?.data_kinds ?? ROW_KINDS).filter((k) => ROW_KINDS.includes(k));
  const set = (i: number, m: Partial<SyncMapping>) =>
    setMaps(maps.map((x, j) => (j === i ? { ...x, ...m } : x)));
  const locals = envOptions(org);
  const dirty = JSON.stringify(maps) !== JSON.stringify(stored);
  const add = () =>
    setMaps([
      ...maps,
      {
        remote_env: remote[0] ? envRef(remote[0]) : "",
        env_id: scope.env_id,
        continuous: true,
      },
    ]);
  const addButton = (
    <Button size="sm" variant="outline" onClick={add} disabled={remote.length === 0}>
      <Plus aria-hidden />
      {t("kp.sync_add")}
    </Button>
  );
  return (
    <Section
      title={t("kp.sync")}
      variant="bare"
      actions={
        <span className="flex items-center gap-2">
          {stored.length > 0 && backfill}
          {canWrite && maps.length > 0 && addButton}
        </span>
      }
    >
      {maps.length === 0 && !dirty ? (
        <EmptyState
          level={2}
          title={t("kp.sync_none")}
          description={t("kp.sync_none_body")}
          action={canWrite && addButton}
        />
      ) : (
        <div className="overflow-hidden rounded-xl border bg-card">
          <ul className="divide-y">
            {maps.map((m, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: rows have no id and are only added or removed
              <li key={i} className="flex flex-col gap-3 p-4">
                <div className="grid grid-cols-[minmax(0,1fr)_auto_minmax(0,1fr)_auto] items-center gap-2">
                  <Choice
                    label={t("kp.sync_from_n", { n: i + 1 })}
                    className="w-full"
                    value={m.remote_env}
                    disabled={!canWrite}
                    options={[
                      ...remote.map((e) => ({ value: envRef(e), label: envRef(e) })),
                      // stored by id or slug, or no longer shared: still shown as it is
                      ...(remote.some((e) => envRef(e) === m.remote_env)
                        ? []
                        : [{ value: m.remote_env, label: m.remote_env || "—" }]),
                    ]}
                    onChange={(remote_env) => set(i, { remote_env })}
                  />
                  <ArrowRight aria-hidden className="size-4 text-muted-foreground" />
                  <Choice
                    label={t("kp.sync_into_n", { n: i + 1 })}
                    className="w-full"
                    value={m.env_id ?? scope.env_id}
                    disabled={!canWrite}
                    options={locals.map((o) => ({
                      value: o.value,
                      label: `${o.group} / ${o.label}`,
                    }))}
                    onChange={(env_id) => set(i, { env_id })}
                  />
                  {canWrite && (
                    <ActionMenu
                      label={t("kp.sync_actions_n", { n: i + 1 })}
                      actions={[
                        {
                          id: "remove",
                          label: t("kp.sync_remove"),
                          icon: <Trash2 aria-hidden />,
                          onSelect: () => setMaps(maps.filter((_, j) => j !== i)),
                        },
                      ]}
                    />
                  )}
                </div>
                <div className="flex flex-wrap items-end justify-between gap-3">
                  <ToggleChips
                    label={t("ks.data")}
                    // every kind from the start: the row keeps its height when the share arrives
                    options={ROW_KINDS.map((k) => ({
                      value: k,
                      label: kindName(k),
                      disabled: kinds.includes(k) ? undefined : t("kp.sync_unshared"),
                    }))}
                    value={m.kinds ?? kinds}
                    disabled={!canWrite}
                    // everything: also what the share gives later
                    onChange={(v) =>
                      v.length > 0 && set(i, { kinds: v.length === kinds.length ? undefined : v })
                    }
                  />
                  <Label className="flex h-7 items-center gap-2 font-normal">
                    <Switch
                      checked={m.continuous !== false}
                      disabled={!canWrite}
                      onCheckedChange={(continuous) => set(i, { continuous })}
                    />
                    {t("kp.sync_continuous")}
                  </Label>
                </div>
              </li>
            ))}
            {maps.length === 0 && (
              <li className="p-4 text-body text-muted-foreground">{t("kp.sync_cleared")}</li>
            )}
          </ul>
          {canWrite && (
            <div className="flex min-h-12 items-center justify-between gap-4 border-t bg-muted/50 px-4 py-2.5">
              <p className="text-meta text-muted-foreground" aria-live="polite">
                {dirty ? t("settings.unsaved") : ""}
              </p>
              <span className="flex gap-2">
                {dirty && (
                  <Button variant="ghost" onClick={() => setMaps(stored)}>
                    {t("settings.reset")}
                  </Button>
                )}
                <Button
                  loading={save.isPending}
                  disabled={!dirty}
                  onClick={() => save.mutate({ ...target, config: { sync: maps } })}
                >
                  {t("common.save")}
                </Button>
              </span>
            </div>
          )}
        </div>
      )}
    </Section>
  );
}

// --- push ------------------------------------------------------------------------------------------------------

export function PeerPush({
  scope,
  canWrite,
  canPreview,
}: {
  scope: PeerScope;
  canWrite: boolean;
  canPreview: boolean;
}) {
  const q = usePeer(scope);
  const peer = q.data?.peer;
  const takes = peer ? pushed(peer) : [];
  return (
    <>
      {q.isPending && <Skeleton className="col-span-full h-6 w-64" />}
      {peer && (
        <div className="col-span-full flex min-h-6 flex-wrap items-center gap-2 text-body text-muted-foreground">
          {takes.length > 0 ? t("kp.takes") : t("kp.takes_nothing")}
          {takes.map((k) => (
            <Badge key={k} variant="outline">
              {kindName(k)}
            </Badge>
          ))}
        </div>
      )}
      <ForwardRules
        envId={scope.env_id}
        destination={scope.integration}
        peer
        canWrite={canWrite}
        canPreview={canPreview}
      />
    </>
  );
}

// --- queries ---------------------------------------------------------------------------------------------------

const SAMPLE_SQL = "SELECT event, count() AS n FROM events GROUP BY event ORDER BY n DESC LIMIT 50";

export function PeerQueries({
  scope,
  insightsHref,
}: {
  scope: PeerScope;
  /** the env's `/insights/new` */
  insightsHref: string;
}) {
  const q = usePeer(scope);
  const peer = q.data?.peer;
  const [env, setEnv] = useState("");
  const [sql, setSql] = useState(SAMPLE_SQL);
  const run = useOpMutation<SqlResult>("ket_peers.sql");
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="col-span-full" />;
  if (!peer) return <Skeleton className="col-span-full h-64 w-full rounded-xl" />;
  const envs = peer.environments;
  const at = envs.find((e) => e.id === env) ?? envs[0];
  const countable = peer.share?.data_kinds?.includes("events");
  const exec = () => run.mutate({ ...scope, ...(at ? { env: at.id } : {}), query: sql });
  const newInsight = (e: RemoteEnv) =>
    `${insightsHref}?q=${encodeURIComponent(
      encodeQuery({
        ...defaultQuery("trends"),
        source: `peer:${scope.integration}/${e.id}`,
      }),
    )}`;
  const columns: Column<RemoteEnv>[] = [
    {
      id: "env",
      header: t("ks.envs"),
      cell: (e) => <span className="font-medium font-mono text-mono">{envRef(e)}</span>,
    },
    {
      id: "insight",
      header: <span className="sr-only">{t("kp.new_insight")}</span>,
      cell: (e) =>
        countable && (
          <Button size="xs" variant="outline" render={<Link to={newInsight(e) as "/"} />}>
            <ChartLine aria-hidden />
            {t("kp.new_insight")}
          </Button>
        ),
    },
  ];
  return (
    <>
      <Section title={t("kp.insights")} variant="bare">
        <DataGrid
          id="ket-peer-envs"
          label={t("kp.insights")}
          columns={columns}
          rows={envs}
          rowKey={(e) => e.id}
          controls={false}
          empty={
            <EmptyState level={2} title={t("kp.no_envs")} description={t("kp.no_envs_body")} />
          }
        />
      </Section>
      <Section
        title={t("ks.sql")}
        variant="bare"
        actions={
          peer.share?.sql && (
            <span className="flex items-center gap-2">
              {envs.length > 1 && (
                <Choice
                  label={t("ks.envs")}
                  size="sm"
                  value={at?.id ?? ""}
                  options={envs.map((e) => ({ value: e.id, label: envRef(e) }))}
                  onChange={setEnv}
                />
              )}
              <Button size="sm" loading={run.isPending} onClick={exec}>
                <Play aria-hidden />
                {t("kp.run")}
              </Button>
            </span>
          )
        }
      >
        {!peer.share?.sql ? (
          <EmptyState level={2} title={t("kp.no_sql")} description={t("kp.no_sql_body")} />
        ) : (
          <div className="flex flex-col gap-3">
            <div className="h-40 overflow-hidden rounded-lg border">
              <Suspense fallback={<Skeleton className="size-full" />}>
                <SqlEditor
                  value={sql}
                  onChange={setSql}
                  onRun={exec}
                  dialect="ketql"
                  active={(peer.analytics_backend as RawDialect | null) ?? "clickhouse"}
                  label={t("ks.sql")}
                />
              </Suspense>
            </div>
            <div className="h-80">
              {run.isError ? (
                <QueryError error={run.error} className="" />
              ) : run.data ? (
                <ResultsTable result={run.data} label={t("kp.answer")} />
              ) : (
                <EmptyState level={2} title={t("kp.sql_none")} />
              )}
            </div>
          </div>
        )}
      </Section>
    </>
  );
}
