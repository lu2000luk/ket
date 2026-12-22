// /connectors/$connectorId (08 §2.5, 03 §12): one connector: this env's config (URL or settings, write-only
// credentials, mode, pool, timeouts, private network), test connection, a query console, rename, delete.

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { type FormEvent, useId, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { CreateWithAgent } from "@/components/agent/create-with-agent";
import { ErrorFix } from "@/components/error-fix";
import { KindLabel } from "@/components/kind-label";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import {
  ChoiceField,
  Json,
  JsonField,
  Page,
  PageHeader,
  parseJson,
  StatusBadge,
  useBase,
  When,
} from "@/components/scripts/parts";
import { ConfirmButton } from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { invalidateOp, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { editorContext, useInsertTarget } from "@/lib/insert-target";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/connectors/$connectorId")({
  component: ConnectorPage,
});

type Connector = Out<"connectors.get">;

function ConnectorPage() {
  const { project, env } = Route.useRouteContext();
  const { connectorId } = Route.useParams();
  const navigate = useNavigate();
  const base = useBase();
  const qc = useQueryClient();
  const q = useOpQuery<Connector>("connectors.get", { project_id: project.id, id: connectorId });
  const remove = useOpMutation("connectors.delete", {
    onSuccess: async () => {
      await invalidateOp(qc, "connectors.list");
      void navigate({ href: `${base}/connectors` });
    },
    onError: (e) => toast.error(e),
  });
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (!q.data) return <Skeleton className="m-6 h-40" />;
  const c = q.data;
  const cfg = c.environments?.find((e) => e.env_id === env.id);
  const write = can(project, "connectors:write");

  return (
    <Page>
      <PageHeader
        title={c.name}
        description={c.description || undefined}
        meta={c.kind && <KindLabel set="connector" value={c.kind} />}
        actions={
          write && (
            <ConfirmButton
              size="default"
              label={t("connectors.delete")}
              title={t("connectors.delete_title", { name: c.name ?? "" })}
              description={t("connectors.delete_body")}
              typed={c.name}
              pending={remove.isPending}
              onConfirm={() => remove.mutate({ project_id: project.id, id: c.id })}
            />
          )
        }
      />
      <AgentChangeLine type="connectors" id={c.id} />
      <Status connector={c} />
      {write && <ConfigForm connector={c} key={`${env.id}-${cfg?.version ?? 0}`} />}
      {cfg && <Console connector={c} />}
    </Page>
  );
}

function Status({ connector }: { connector: Connector }) {
  const { env } = Route.useRouteContext();
  const qc = useQueryClient();
  const cfg = connector.environments?.find((e) => e.env_id === env.id);
  const test = useOpMutation<Out<"connectors.test">>("connectors.test", {
    onSuccess: async (r) => {
      await invalidateOp(qc, "connectors.get");
      if (r.ok) toast.success(t("connectors.test_ok", { ms: r.latency_ms ?? 0 }));
      else toast.error(new Error(r.error ?? r.status ?? "failed"), t("connectors.test_failed"));
    },
    onError: (e) => toast.error(e),
  });
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("connectors.in_env", { env: env.name })}</CardTitle>
        <CardDescription>
          {cfg ? (
            <span className="flex items-center gap-2">
              <StatusBadge status={cfg.status} /> {t("connectors.breaker")}{" "}
              <StatusBadge status={cfg.breaker} />
            </span>
          ) : (
            t("connectors.not_configured")
          )}
        </CardDescription>
      </CardHeader>
      {cfg && (
        <CardPanel className="flex flex-col gap-3">
          <dl className="grid grid-cols-4 gap-2 text-xs">
            {!OBS_KINDS.includes(connector.kind ?? "") && (
              <>
                <div>
                  <dt className="text-muted-foreground">{t("connectors.mode")}</dt>
                  <dd>{cfg.mode}</dd>
                </div>
                <div>
                  <dt className="text-muted-foreground">{t("connectors.pool")}</dt>
                  <dd>
                    {cfg.pool_size} / {cfg.max_concurrency}
                  </dd>
                </div>
              </>
            )}
            <div>
              <dt className="text-muted-foreground">{t("connectors.last_tested")}</dt>
              <dd>
                <When at={cfg.last_tested_at} />{" "}
                {cfg.last_latency_ms != null && `· ${cfg.last_latency_ms} ms`}
              </dd>
            </div>
            <div>
              <dt className="text-muted-foreground">{t("connectors.credentials")}</dt>
              <dd>
                {cfg.has_credentials ? `${cfg.username ?? ""} · ${cfg.fingerprint ?? ""}` : "—"}
              </dd>
            </div>
          </dl>
          {cfg.last_error && (
            <p role="alert" className="text-destructive-foreground text-sm">
              {cfg.last_error}
            </p>
          )}
          <Json value={cfg.settings ?? {}} />
          <div>
            <Button
              variant="outline"
              loading={test.isPending}
              onClick={() => test.mutate({ env_id: env.id, id: connector.id })}
            >
              {t("connectors.test")}
            </Button>
          </div>
        </CardPanel>
      )}
    </Card>
  );
}

function ConfigForm({ connector }: { connector: Connector }) {
  const { env } = Route.useRouteContext();
  const api = useApi();
  const qc = useQueryClient();
  const cfg = connector.environments?.find((e) => e.env_id === env.id);
  const [url, setUrl] = useState("");
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [token, setToken] = useState("");
  const web = WEB_KINDS.includes(connector.kind ?? "");
  // prometheus, loki and tempo only GET: no mode, pool or statement timeout; they take a tenant instead
  const obs = OBS_KINDS.includes(connector.kind ?? "");
  const stored = (cfg?.settings ?? {}) as Record<string, unknown>;
  const [tenant, setTenant] = useState(typeof stored.tenant === "string" ? stored.tenant : "");
  const [mode, setMode] = useState<string>(cfg?.mode ?? "read_only");
  const [pool, setPool] = useState(String(cfg?.pool_size ?? ""));
  const [timeout, setTimeoutMs] = useState(String(cfg?.statement_timeout_ms ?? ""));
  const [concurrency, setConcurrency] = useState(String(cfg?.max_concurrency ?? ""));
  const [privateNet, setPrivateNet] = useState(cfg?.private_network ?? true);
  const [enabled, setEnabled] = useState(cfg?.status !== "disabled");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const num = (s: string) => (s.trim() === "" ? undefined : Number(s));

  async function submit(e: FormEvent) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      const credentials = {
        ...(username ? { username } : {}),
        ...(password ? { password } : {}),
        ...(token ? { bearer_token: token } : {}),
      };
      await api.op("connectors.configure", {
        env_id: env.id,
        id: connector.id,
        ...(url ? { url } : {}),
        ...(Object.keys(credentials).length ? { credentials } : {}),
        ...(obs ? tenantSettings(stored, tenant.trim(), url !== "") : { mode }),
        enabled,
        private_network: privateNet,
        ...(!obs && num(pool) !== undefined ? { pool_size: num(pool) } : {}),
        ...(!obs && num(timeout) !== undefined ? { statement_timeout_ms: num(timeout) } : {}),
        ...(num(concurrency) !== undefined ? { max_concurrency: num(concurrency) } : {}),
      });
      setPassword("");
      setToken("");
      await invalidateOp(qc, "connectors.get");
      toast.success(t("connectors.saved"));
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  async function unconfigure() {
    try {
      await api.op("connectors.unconfigure", { env_id: env.id, id: connector.id });
      await invalidateOp(qc, "connectors.get");
    } catch (err) {
      setError(err);
    }
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("connectors.configure", { env: env.name })}</CardTitle>
        <CardDescription>{t("connectors.configure_body")}</CardDescription>
      </CardHeader>
      <CardPanel>
        <form className="grid grid-cols-2 gap-4" onSubmit={submit} autoComplete="off">
          <Field className="col-span-2">
            <FieldLabel>{t("connectors.url")}</FieldLabel>
            <Input
              value={url}
              onChange={(e) => setUrl(e.target.value)}
              placeholder={web ? "https://host/path" : `${connector.kind}://host:port/db`}
              className="w-full font-mono"
            />
            <FieldDescription>{t("connectors.url_body")}</FieldDescription>
          </Field>
          <Field>
            <FieldLabel>{t("connectors.username")}</FieldLabel>
            <Input value={username} onChange={(e) => setUsername(e.target.value)} />
          </Field>
          <Field>
            <FieldLabel>{t("connectors.password")}</FieldLabel>
            <Input
              type="password"
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              autoComplete="new-password"
            />
          </Field>
          {web && (
            <Field className="col-span-2">
              <FieldLabel>{t("connectors.bearer_token")}</FieldLabel>
              <Input
                type="password"
                value={token}
                onChange={(e) => setToken(e.target.value)}
                autoComplete="new-password"
              />
            </Field>
          )}
          {obs ? (
            <Field className="col-span-2">
              <FieldLabel>{t("connectors.tenant")}</FieldLabel>
              <Input
                value={tenant}
                onChange={(e) => setTenant(e.target.value)}
                className="w-full font-mono"
              />
            </Field>
          ) : (
            <ChoiceField
              label={t("connectors.mode")}
              value={mode}
              onChange={setMode}
              choices={[
                { value: "read_only", label: t("connectors.read_only") },
                { value: "read_write", label: t("connectors.read_write") },
              ]}
            />
          )}
          <div className="flex items-center gap-2 text-sm">
            <Switch
              checked={privateNet}
              onCheckedChange={setPrivateNet}
              aria-label={t("connectors.private_network")}
            />
            {t("connectors.private_network")}
          </div>
          <div className="flex items-center gap-2 text-sm">
            <Switch
              checked={enabled}
              onCheckedChange={setEnabled}
              aria-label={t("connectors.enabled")}
            />
            {t("connectors.enabled")}
          </div>
          <OptionalFields className="col-span-2">
            {!obs && (
              <OptionalField label={t("connectors.pool_size")} set={cfg?.pool_size != null}>
                <Field>
                  <FieldLabel>{t("connectors.pool_size")}</FieldLabel>
                  <Input
                    type="number"
                    className="w-32"
                    min={1}
                    value={pool}
                    onChange={(e) => setPool(e.target.value)}
                  />
                </Field>
              </OptionalField>
            )}
            {!obs && (
              <OptionalField
                label={t("connectors.statement_timeout")}
                set={cfg?.statement_timeout_ms != null}
              >
                <Field>
                  <FieldLabel>{t("connectors.statement_timeout")}</FieldLabel>
                  <Input
                    type="number"
                    className="w-32"
                    min={1}
                    value={timeout}
                    onChange={(e) => setTimeoutMs(e.target.value)}
                  />
                </Field>
              </OptionalField>
            )}
            <OptionalField
              label={t("connectors.max_concurrency")}
              set={cfg?.max_concurrency != null}
            >
              <Field>
                <FieldLabel>{t("connectors.max_concurrency")}</FieldLabel>
                <Input
                  type="number"
                  className="w-32"
                  min={1}
                  value={concurrency}
                  onChange={(e) => setConcurrency(e.target.value)}
                />
              </Field>
            </OptionalField>
          </OptionalFields>
          <ErrorFix error={error} className="col-span-2 text-sm" />
          <div className="col-span-2 flex gap-2">
            <Button type="submit" loading={busy}>
              {t("common.save")}
            </Button>
            {cfg && (
              <ConfirmButton
                size="default"
                label={t("connectors.unconfigure")}
                title={t("connectors.unconfigure_title", {
                  name: connector.name ?? "",
                  env: env.name,
                })}
                description={t("connectors.unconfigure_body")}
                onConfirm={() => void unconfigure()}
              />
            )}
          </div>
        </form>
      </CardPanel>
    </Card>
  );
}

const DEFAULT_OP: Record<string, { op: string; payload: string }> = {
  postgres: { op: "sql.query", payload: '{ "sql": "select 1", "params": [] }' },
  mysql: { op: "sql.query", payload: '{ "sql": "select 1", "params": [] }' },
  sqlite: { op: "sql.query", payload: '{ "sql": "select 1", "params": [] }' },
  clickhouse: { op: "sql.query", payload: '{ "sql": "select 1", "params": [] }' },
  redis: { op: "get", payload: '{ "args": ["key"] }' },
  mongodb: { op: "collection.findOne", payload: '{ "collection": "users", "args": [{}] }' },
  http: { op: "get", payload: '{ "args": ["/health"] }' },
  prometheus: { op: "query_range", payload: '{ "query": "sum(up) by (job)", "step": "1m" }' },
  loki: { op: "logs", payload: '{ "query": "{app=\\"api\\"} |= \\"error\\"", "limit": 50 }' },
  tempo: { op: "search", payload: '{ "query": "{ duration > 1s }", "limit": 20 }' },
};

/** Kinds configured by a base URL (and a token) rather than a database URL. */
const WEB_KINDS = ["http", "prometheus", "loki", "tempo"];
/** Read-only observability kinds: a tenant (X-Scope-OrgID), no mode, pool or statement timeout. */
const OBS_KINDS = ["prometheus", "loki", "tempo"];

/** The `settings` of a configure call when the tenant changed: given settings replace the stored ones unless a new
 * URL comes with them (then they merge over the URL's), so without a URL the stored settings are sent back. */
function tenantSettings(
  stored: Record<string, unknown>,
  tenant: string,
  newUrl: boolean,
): { settings?: Record<string, unknown> } {
  if (!newUrl && tenant === (stored.tenant ?? "")) return {};
  const { tenant: _old, ...rest } = stored;
  const base = newUrl ? {} : rest;
  return { settings: tenant ? { ...base, tenant } : base };
}

function Console({ connector }: { connector: Connector }) {
  const { project, env } = Route.useRouteContext();
  const d = DEFAULT_OP[connector.kind ?? "postgres"] ?? DEFAULT_OP.postgres;
  const [op, setOp] = useState(d.op);
  const [payload, setPayload] = useState(d.payload);
  const [access, setAccess] = useState("read");
  const [err, setErr] = useState<string | null>(null);
  const run = useOpMutation<Out<"connectors.query">>("connectors.query");
  // a SQL connector's query is the payload's `sql`: the agent's SQL blocks go there ("Create with agent")
  const sqlTarget = useId();
  const kind = connector.kind ?? "postgres";
  const isSql = op === "sql.query" && DEFAULT_OP[kind]?.op === "sql.query";
  const payloadSql = () => {
    const p = parseJson(payload, {});
    const v = p.ok ? (p.value as Record<string, unknown>) : null;
    return v && typeof v.sql === "string" ? v.sql : "";
  };
  useInsertTarget(
    isSql
      ? {
          id: sqlTarget,
          language: "sql",
          label: t("agent.target_connector"),
          get: payloadSql,
          set: (sql) => {
            const p = parseJson(payload, {});
            const v = p.ok && p.value && typeof p.value === "object" ? p.value : { params: [] };
            setPayload(JSON.stringify({ ...v, sql }, null, 2));
          },
          context: () =>
            editorContext({
              purpose: `query runner of connector "${connector.name}" (sql.query payload)`,
              dialect: kind,
              language: "sql",
              text: payloadSql(),
            }),
        }
      : null,
  );
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("connectors.console")}</CardTitle>
      </CardHeader>
      <CardPanel className="flex flex-col gap-3">
        <div className="flex items-end gap-3">
          <Field className="w-64">
            <FieldLabel>{t("connectors.op")}</FieldLabel>
            <Input value={op} onChange={(e) => setOp(e.target.value)} className="font-mono" />
          </Field>
          {can(project, "connectors:write") && (
            <ChoiceField
              className="w-40"
              label={t("connectors.access")}
              value={access}
              onChange={setAccess}
              choices={[
                { value: "read", label: t("connectors.read") },
                { value: "write", label: t("connectors.write") },
              ]}
            />
          )}
          {isSql && (
            <CreateWithAgent
              target={sqlTarget}
              prompt={t("agent.prompt_connector")}
              className="ms-auto mb-0.5"
            />
          )}
        </div>
        <JsonField
          label={t("connectors.payload")}
          value={payload}
          onChange={setPayload}
          error={err}
        />
        <div>
          <Button
            loading={run.isPending}
            onClick={() => {
              const p = parseJson(payload, {});
              if (!p.ok) return setErr(p.error);
              setErr(null);
              run.mutate({
                env_id: env.id,
                id: connector.id,
                kind_op: op,
                payload: p.value,
                access,
              });
            }}
          >
            {t("connectors.run")}
          </Button>
        </div>
        {run.isError && <ErrorFix error={run.error} className="text-sm" />}
        {run.data && <Json value={run.data.result} />}
      </CardPanel>
    </Card>
  );
}
