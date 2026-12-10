// "Running on Railway" (27 §5.2, #575): the banner for instance admins while Railway is detected and no instance
// connection exists, and the connect dialog: token kinds with the recommendation, `railway.token_check` shown as a
// capability list, the env for Ket's metrics and the edge sync mode, `railway.connect`, then the service picker
// (`railway_services.track` with an env per service). Sign in with Railway when an OAuth app is registered. The
// same dialog replaces the token of an existing connection (`rotate`).
import { Check, ExternalLink, Minus, TrainFront } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Choice } from "@/components/data/parts";
import { Panel } from "@/components/page";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { CAN_KEYS, type Service, type Status, type Check as TokenCheck } from "@/lib/railway";
import type { Out } from "@/lib/scripts";
import { can, type MeOrg } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { useRailwayStatus } from "./parts";

type Connected = Out<"railway.connect">;
type OAuth = Out<"railway_oauth.get">;

const KINDS = ["project", "workspace", "account"] as const;
const EDGE = ["errors", "kept", "all", "off"] as const;

/** Envs of the org as `Project · Env` choices; production first (where Ket's own metrics usually go). */
export function envChoices(org: Pick<MeOrg, "projects">) {
  return org.projects
    .flatMap((p) => p.environments.map((e) => ({ p, e })))
    .sort((a, b) => Number(b.e.kind === "production") - Number(a.e.kind === "production"))
    .map(({ p, e }) => ({ value: e.id, label: `${p.name} · ${e.name}` }));
}

/** The banner (home page and the Railway page): only for instance admins, only on Railway without a connection. */
export function RailwayBanner({ org }: { org: MeOrg }) {
  const admin = can(org, "instance:admin");
  const q = useRailwayStatus(org.id, admin);
  const [open, setOpen] = useState(false);
  const s = q.data;
  if (!admin || !s?.detected || (s.connection && !open)) return null;
  // the dialog outlives the banner: connecting refetches the status, and the service picker comes after that
  return <Banner org={org} status={s} open={open} setOpen={setOpen} />;
}

function Banner({
  org,
  status,
  open,
  setOpen,
}: {
  org: MeOrg;
  status: Status;
  open: boolean;
  setOpen: (o: boolean) => void;
}) {
  const r = status.railway;
  const replicas = 1 + (status.strategy?.peers?.length ?? 0);
  const facts = [
    r?.project_name ?? r?.project_id,
    r?.environment_name ?? r?.environment_id,
    r?.service_name ?? r?.service_id,
  ]
    .filter(Boolean)
    .join(" · ");
  return (
    <>
      {!status.connection && (
        <Panel
          className="flex flex-wrap items-center gap-x-4 gap-y-3 p-4"
          data-slot="railway-banner"
        >
          <span className="flex size-10 shrink-0 items-center justify-center rounded-xl bg-gray-200">
            <TrainFront className="size-5" aria-hidden />
          </span>
          <div className="flex min-w-0 flex-1 flex-col gap-0.5">
            <h2 className="font-semibold text-section">{t("rw.banner_title")}</h2>
            <p className="min-w-0 truncate text-meta text-muted-foreground" title={facts}>
              {facts}
              {facts && " · "}
              {replicas === 1 ? t("rw.replica_1") : t("rw.replicas_n", { n: replicas })}
            </p>
          </div>
          <Button onClick={() => setOpen(true)}>{t("rw.connect")}</Button>
        </Panel>
      )}
      <ConnectDialog org={org} status={status} open={open} onOpenChange={setOpen} />
    </>
  );
}

export function ConnectDialog({
  org,
  status,
  open,
  onOpenChange,
  rotate = false,
}: {
  org: MeOrg;
  status: Status;
  open: boolean;
  onOpenChange: (o: boolean) => void;
  /** replace the token of the existing connection: no settings, no service step */
  rotate?: boolean;
}) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="lg">
        {open && (
          <ConnectFlow
            org={org}
            status={status}
            rotate={rotate}
            onDone={() => onOpenChange(false)}
          />
        )}
      </DialogPopup>
    </Dialog>
  );
}

function ConnectFlow({
  org,
  status,
  rotate,
  onDone,
}: {
  org: MeOrg;
  status: Status;
  rotate: boolean;
  onDone: () => void;
}) {
  const [connected, setConnected] = useState<Connected | null>(null);
  if (connected?.connection?.id && !rotate)
    return <PickServices org={org} install={connected.connection.id} onDone={onDone} />;
  return (
    <TokenStep
      org={org}
      status={status}
      rotate={rotate}
      onConnected={(c) => {
        toast.success(t("rw.connected_toast"));
        if (rotate) onDone();
        else setConnected(c);
      }}
      onCancel={onDone}
    />
  );
}

function TokenStep({
  org,
  status,
  rotate,
  onConnected,
  onCancel,
}: {
  org: MeOrg;
  status: Status;
  rotate: boolean;
  onConnected: (c: Connected) => void;
  onCancel: () => void;
}) {
  const envs = envChoices(org);
  const [token, setToken] = useState("");
  const [checked, setChecked] = useState<{ token: string; result: TokenCheck } | null>(null);
  const [envId, setEnvId] = useState(envs[0]?.value ?? "");
  const [edge, setEdge] = useState<(typeof EDGE)[number]>("errors");
  const oauth = useOpQuery<OAuth>("railway_oauth.get", { org_id: org.id }, { enabled: !rotate });
  const check = useOpMutation<TokenCheck>("railway.token_check");
  const connect = useOpMutation<Connected>("railway.connect", {
    onSuccess: onConnected,
    onError: (e) => toast.error(e),
  });
  const start = useOpMutation<Out<"railway_oauth.start">>("railway_oauth.start", {
    onSuccess: (r) => r.url && window.location.assign(r.url),
    onError: (e) => toast.error(e),
  });
  const result = checked?.token === token ? checked.result : null;
  const checkError = check.error && !check.isPending ? check.error : null;

  function submit(e: FormEvent) {
    e.preventDefault();
    if (token.trim().length < 8) return;
    if (!result) {
      check.mutate(
        { org_id: org.id, token: token.trim() },
        { onSuccess: (r) => setChecked({ token, result: r }) },
      );
      return;
    }
    connect.mutate({
      org_id: org.id,
      token: token.trim(),
      ...(rotate ? {} : { edge_sync: edge, ...(envId ? { env_id: envId } : {}) }),
    });
  }

  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <DialogHeader>
        <DialogTitle>{rotate ? t("rw.rotate_title") : t("rw.connect_title")}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-5">
        <ul className="flex flex-col gap-2" aria-label={t("rw.token_kind")}>
          {KINDS.map((k) => (
            <li key={k} className="flex items-start gap-3">
              <span className="flex min-w-0 flex-1 flex-col">
                <span className="flex items-center gap-2 font-medium text-body">
                  {t(`rw.kind_${k}` as MessageKey)}
                  {k === "project" && <Badge variant="secondary">{t("rw.recommended")}</Badge>}
                </span>
                <span className="text-meta text-muted-foreground">
                  {t(`rw.kind_${k}_hint` as MessageKey)}
                </span>
              </span>
              {k === "project" && status.token_page_url && (
                <Button
                  size="sm"
                  variant="outline"
                  render={
                    <a href={status.token_page_url} target="_blank" rel="noreferrer noopener" />
                  }
                >
                  {t("rw.create_token")}
                  <ExternalLink aria-hidden />
                </Button>
              )}
            </li>
          ))}
        </ul>
        <Field invalid={!!checkError}>
          <FieldLabel>{t("rw.token")}</FieldLabel>
          <Input
            type="password"
            autoComplete="off"
            spellCheck={false}
            value={token}
            onChange={(e) => setToken(e.target.value)}
            className="font-mono"
            autoFocus
          />
          {checkError ? (
            <p role="alert" className="text-destructive-foreground text-meta">
              {errorMessage(checkError)}
            </p>
          ) : (
            <FieldDescription>{t("rw.token_hint")}</FieldDescription>
          )}
        </Field>
        {result && <CheckResult r={result} />}
        {result && !rotate && (
          <div className="grid gap-4 sm:grid-cols-2">
            <Field>
              <FieldLabel>{t("rw.metrics_env")}</FieldLabel>
              <Choice
                label={t("rw.metrics_env")}
                value={envId}
                options={envs}
                onChange={setEnvId}
                className="w-full"
              />
            </Field>
            <Field>
              <FieldLabel>{t("rw.edge_sync")}</FieldLabel>
              <Choice
                label={t("rw.edge_sync")}
                value={edge}
                options={EDGE.map((v) => ({ value: v, label: t(`rw.edge_${v}` as MessageKey) }))}
                onChange={(v) => setEdge(v as (typeof EDGE)[number])}
                className="w-full"
              />
            </Field>
          </div>
        )}
      </DialogPanel>
      <DialogFooter>
        {!rotate && oauth.data?.configured && !result && (
          <Button
            variant="outline"
            className="sm:me-auto"
            loading={start.isPending}
            onClick={() => start.mutate({ org_id: org.id, ...(envId ? { env_id: envId } : {}) })}
          >
            {t("rw.sign_in")}
          </Button>
        )}
        <Button variant="outline" onClick={onCancel}>
          {t("common.cancel")}
        </Button>
        {result ? (
          <Button type="submit" loading={connect.isPending}>
            {rotate ? t("rw.rotate_save") : t("rw.connect_save")}
          </Button>
        ) : (
          <Button type="submit" loading={check.isPending} disabled={token.trim().length < 8}>
            {t("rw.check")}
          </Button>
        )}
      </DialogFooter>
    </form>
  );
}

/** The check as a capability list: what the token can read and whether it can scale. */
export function CheckResult({ r }: { r: TokenCheck }) {
  const kind = t(`rw.kind_${r.kind ?? "project"}` as MessageKey);
  const n = r.projects_visible ?? 0;
  return (
    <Alert variant="success" aria-live="polite">
      <Check aria-hidden />
      <AlertTitle>
        {t("rw.check_result", {
          kind,
          projects:
            n === 1 ? t("rw.project_visible") : t("rw.projects_visible", { n: formatNumber(n) }),
        })}
      </AlertTitle>
      <AlertDescription className="flex flex-col gap-3">
        {r.guidance && <span>{r.guidance}</span>}
        <ul className="grid gap-x-6 gap-y-1.5 sm:grid-cols-2" aria-label={t("rw.check")}>
          {CAN_KEYS.map((k) => {
            const yes = !!r.can?.[k];
            return (
              <li key={k} className="flex items-center gap-2 text-body text-foreground">
                {yes ? (
                  <Check className="size-3.5 shrink-0 text-success-foreground" aria-hidden />
                ) : (
                  <Minus className="size-3.5 shrink-0 text-muted-foreground" aria-hidden />
                )}
                <span className={yes ? undefined : "text-muted-foreground"}>
                  {t(`rw.can_${k}` as MessageKey)}
                </span>
                <span className="sr-only">{yes ? t("rw.can_yes") : t("rw.can_no")}</span>
              </li>
            );
          })}
        </ul>
      </AlertDescription>
    </Alert>
  );
}

/** After connecting: tick the other services of the environment, each into a Ket env. */
function PickServices({
  org,
  install,
  onDone,
}: {
  org: MeOrg;
  install: string;
  onDone: () => void;
}) {
  const api = useApi();
  const envs = envChoices(org);
  const q = useOpQuery<Out<"railway_services.list">>("railway_services.list", {
    org_id: org.id,
    id: install,
    limit: 100,
  });
  const [picked, setPicked] = useState<Record<string, string>>({});
  const [busy, setBusy] = useState(false);
  const others = (q.data?.services ?? []).filter((s) => !s.own && !s.tracked);
  const n = Object.keys(picked).length;

  async function track() {
    setBusy(true);
    try {
      for (const [service_id, env_id] of Object.entries(picked))
        await api.op("railway_services.track", { org_id: org.id, id: install, service_id, env_id });
      onDone();
    } catch (e) {
      toast.error(e);
    } finally {
      setBusy(false);
    }
  }

  return (
    <>
      <DialogHeader>
        <DialogTitle>{t("rw.pick_services")}</DialogTitle>
      </DialogHeader>
      <DialogPanel className="flex flex-col gap-2">
        {q.isPending ? (
          <Skeleton className="h-24 w-full" />
        ) : others.length === 0 ? (
          <p className="text-body text-muted-foreground">{t("rw.pick_none")}</p>
        ) : (
          <ul className="flex flex-col" aria-label={t("rw.pick_services")}>
            {others.map((s: Service) => {
              const id = s.service_id ?? "";
              const on = id in picked;
              return (
                <li
                  key={id}
                  className="flex min-h-10 flex-wrap items-center gap-x-3 gap-y-2 border-b py-2 last:border-b-0"
                >
                  {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control */}
                  <label className="flex min-w-0 flex-1 items-center gap-3 text-body">
                    <Checkbox
                      checked={on}
                      onCheckedChange={(v) =>
                        setPicked((p) => {
                          const next = { ...p };
                          if (v) next[id] = envs[0]?.value ?? "";
                          else delete next[id];
                          return next;
                        })
                      }
                    />
                    <span className="min-w-0 truncate" title={s.name ?? id}>
                      {s.name ?? id}
                    </span>
                    {s.deployment_status && (
                      <StatusBadge status={s.deployment_status.toLowerCase()} />
                    )}
                  </label>
                  {on && (
                    <Choice
                      label={t("rw.env")}
                      value={picked[id]}
                      options={envs}
                      onChange={(v) => setPicked((p) => ({ ...p, [id]: v }))}
                      size="sm"
                    />
                  )}
                </li>
              );
            })}
          </ul>
        )}
      </DialogPanel>
      <DialogFooter>
        <Button variant="outline" onClick={onDone}>
          {n ? t("rw.skip") : t("rw.done")}
        </Button>
        {n > 0 && (
          <Button loading={busy} onClick={track}>
            {t("rw.track_n", { n })}
          </Button>
        )}
      </DialogFooter>
    </>
  );
}
