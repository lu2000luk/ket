// Instance settings → Railway, Scale (27 §14, §24, #575): replicas per region for Ket's service (or a tracked service
// with writes allowed), a preview first (diff, refusals, warnings, role placement, approximate cost), then apply with
// the warnings accepted; while a change is in flight its steps (sent, replicas running, joined the cluster) poll
// `railway_scale.get`; the history lists every change with a rollback.
import { Check, Minus, Plus } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid, Truncate } from "@/components/data-grid";
import { Ago, ConfirmButton, Facts, Loaded, Section } from "@/components/settings/kit";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Progress, ProgressIndicator, ProgressTrack } from "@/components/ui/progress";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import {
  type Change,
  CLUSTER_MAX,
  cleanLayout,
  editorRegions,
  type Layout,
  layoutText,
  layoutTotal,
  OPEN_STATES,
  type Preview,
  progress,
  type ScaleView,
  STEPS,
  type Status,
  sameLayout,
  setRegion,
  usd,
  usdDelta,
} from "@/lib/railway";
import { regionName, rolesText } from "@/lib/railway-nodes";
import type { Out } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { ChangeState, Region } from "./parts";

const seconds = (n: number | null | undefined) =>
  n == null ? "—" : t("rw.seconds", { n: formatNumber(n) });

export function RailwayScale({ orgId, status: s }: { orgId: string; status: Status }) {
  const install = s.connection?.id ?? "";
  const services = useOpQuery<Out<"railway_services.list">>(
    "railway_services.list",
    { org_id: orgId, id: install, limit: 100 },
    { enabled: !!install },
  );
  const writable = (services.data?.services ?? []).filter(
    (x) => x.own || (x.tracked && x.allow_writes),
  );
  const ownId = writable.find((x) => x.own)?.service_id ?? "";
  // "" is Ket's own service: the Ops default to it
  const [serviceId, setServiceId] = useState("");
  const input = { org_id: orgId, ...(serviceId ? { service_id: serviceId } : {}) };
  const q = useOpQuery<ScaleView>("railway_scale.get", input, {
    refetchInterval: (query) =>
      query.state.data?.in_flight && OPEN_STATES.has(query.state.data.in_flight.state ?? "")
        ? 3_000
        : false,
  });
  return (
    <>
      {writable.length > 1 && (
        <Field className="col-span-full w-fit">
          <FieldLabel>{t("rw.scale_service")}</FieldLabel>
          <Choice
            label={t("rw.scale_service")}
            value={serviceId || ownId}
            options={writable.map((x) => ({
              value: x.service_id ?? "",
              label: x.name ?? x.service_id ?? "",
            }))}
            onChange={(v) => setServiceId(v === ownId ? "" : v)}
          />
        </Field>
      )}
      <Loaded q={q}>
        {(v) => (
          <>
            {v.in_flight && <InFlight change={v.in_flight} own={!!v.own} />}
            <Editor
              key={`${v.service_id}:${JSON.stringify(v.layout)}`}
              orgId={orgId}
              view={v}
              serviceId={serviceId}
            />
          </>
        )}
      </Loaded>
      <History orgId={orgId} serviceId={serviceId} />
    </>
  );
}

function InFlight({ change: c, own }: { change: Change; own: boolean }) {
  const p = progress(c, own);
  const steps = own ? STEPS : STEPS.filter((x) => x !== "join");
  const at = steps.indexOf(p.current);
  return (
    <Section title={t("rw.scaling")} wide actions={<ChangeState state={c.state} />}>
      <div className="flex flex-col gap-4">
        <div className="text-sm">
          {layoutText(c.before as Layout)} →{" "}
          <span className="font-medium">{layoutText(c.after as Layout)}</span>
        </div>
        <ol className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4" aria-label={t("rw.scaling")}>
          {steps.map((step, i) => {
            const done = i < at || p.current === "done";
            const active = i === at && p.current !== "done";
            return (
              <li
                key={step}
                aria-current={active ? "step" : undefined}
                className={cn(
                  "flex flex-col gap-2 rounded-lg border border-border p-3",
                  active && "border-primary/50",
                  active && p.failed && "border-destructive/50",
                )}
              >
                <span
                  className={cn(
                    "text-sm",
                    done || active ? "font-medium text-foreground" : "text-muted-foreground",
                  )}
                >
                  {done && (
                    <Check className="me-1.5 inline size-3.5 text-success-foreground" aria-hidden />
                  )}
                  {t(`rw.step.${step}`)}
                </span>
                {step === "deploy" && (
                  <Counter
                    n={p.running}
                    target={p.target}
                    text={t("rw.running_of", { n: p.running, target: p.target })}
                  />
                )}
                {step === "join" && p.clustered !== null && (
                  <Counter
                    n={p.clustered}
                    target={p.target}
                    text={t("rw.clustered_of", { n: p.clustered, target: p.target })}
                  />
                )}
              </li>
            );
          })}
        </ol>
        {c.error && (
          <Alert variant="error">
            <AlertDescription>{c.error}</AlertDescription>
          </Alert>
        )}
      </div>
    </Section>
  );
}

function Counter({ n, target, text }: { n: number; target: number; text: string }) {
  return (
    <Progress value={target ? Math.min(100, Math.round((n / target) * 100)) : 0} aria-label={text}>
      <ProgressTrack>
        <ProgressIndicator />
      </ProgressTrack>
      <span className="text-meta text-muted-foreground tabular-nums">{text}</span>
    </Progress>
  );
}

function Editor({
  orgId,
  view: v,
  serviceId,
}: {
  orgId: string;
  view: ScaleView;
  serviceId: string;
}) {
  const current = cleanLayout((v.layout ?? {}) as Layout);
  const [draft, setDraft] = useState<Layout>(current);
  const [reason, setReason] = useState("");
  const [path, setPath] = useState<"update" | "staged">("update");
  const [draining, setDraining] = useState(false);
  const [force, setForce] = useState(false);
  const [accept, setAccept] = useState(false);
  const preview = useOpMutation<Preview>("railway_scale.preview", {
    onSuccess: () => setAccept(false),
    onError: (e) => toast.error(e),
  });
  const apply = useOpMutation("railway_scale.apply", {
    onSuccess: () => {
      toast.success(t("rw.applied_toast"));
      preview.reset();
    },
    onError: (e) => toast.error(e),
  });
  const max = Math.min(v.max_replicas ?? CLUSTER_MAX, CLUSTER_MAX);
  const total = layoutTotal(draft);
  const running = (v.running ?? {}) as Layout;
  const changed = !sameLayout(draft, current);
  const inFlight = !!v.in_flight && OPEN_STATES.has(v.in_flight.state ?? "");
  const lowDraining = (v.settings?.draining_seconds ?? 0) < 30;
  const p = preview.data;
  const fresh = !!p && sameLayout((p.after ?? {}) as Layout, draft);
  const base = {
    org_id: orgId,
    layout: cleanLayout(draft),
    path,
    ...(serviceId ? { service_id: serviceId } : {}),
    ...(draining ? { set_draining: true } : {}),
    ...(force ? { force: true } : {}),
  };
  const rows = editorRegions(v, draft);
  return (
    <Section
      title={t("rw.layout")}
      variant="bare"
      actions={
        <span className={cn("text-sm tabular-nums", total > max && "text-destructive")}>
          {t("rw.total")} {t("rw.total_of", { n: formatNumber(total), max: formatNumber(max) })}
        </span>
      }
    >
      <div className="flex flex-col gap-4">
        <Facts
          items={[
            [t("rw.service"), v.service_name ?? v.service_id ?? "—"],
            [
              t("rw.plan"),
              `${v.plan ?? "—"} · ${t("rw.max_replicas", { n: formatNumber(v.max_replicas ?? 0) })}`,
            ],
            [t("rw.draining"), seconds(v.settings?.draining_seconds)],
            [t("rw.overlap"), seconds(v.settings?.overlap_seconds)],
            ...(v.settings?.config_as_code
              ? [
                  [t("rw.config_as_code"), v.settings.config_as_code, true] as [
                    string,
                    string,
                    boolean,
                  ],
                ]
              : []),
          ]}
        />
        <div className="overflow-x-auto rounded-lg border border-border">
          <table className="w-full min-w-[30rem] text-sm">
            <caption className="sr-only">{t("rw.layout")}</caption>
            <thead className="bg-muted/40 text-left text-meta text-muted-foreground">
              <tr>
                <th className="px-3 py-2 font-medium">{t("rw.region")}</th>
                <th className="w-20 px-3 py-2 text-right font-medium">{t("rw.running")}</th>
                <th className="w-20 px-3 py-2 text-right font-medium">{t("rw.now")}</th>
                <th className="w-40 px-3 py-2 font-medium">{t("rw.new")}</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-border">
              {rows.map(({ name, location }) => {
                const n = draft[name] ?? 0;
                const was = current[name] ?? 0;
                const label = regionName(name);
                return (
                  <tr key={name} className={cn(n === 0 && was === 0 && "text-muted-foreground")}>
                    <td className="px-3 py-2">
                      <div className="flex min-w-0 flex-col">
                        <Region id={name} />
                        {location && (
                          <span className="truncate text-meta text-muted-foreground">
                            {location}
                          </span>
                        )}
                      </div>
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">
                      {formatNumber(running[name] ?? 0)}
                    </td>
                    <td className="px-3 py-2 text-right tabular-nums">{formatNumber(was)}</td>
                    <td className="px-3 py-2">
                      <div className="flex items-center gap-1">
                        <Button
                          size="icon-xs"
                          variant="outline"
                          aria-label={t("rw.decrease", { region: label })}
                          disabled={n === 0 || inFlight}
                          onClick={() => setDraft((d) => setRegion(d, name, n - 1))}
                        >
                          <Minus aria-hidden />
                        </Button>
                        <Input
                          type="number"
                          size="sm"
                          inputMode="numeric"
                          min={0}
                          max={CLUSTER_MAX}
                          className="w-14 text-center tabular-nums"
                          aria-label={t("rw.replicas_in", { region: label })}
                          value={String(n)}
                          disabled={inFlight}
                          onChange={(e) =>
                            setDraft((d) => setRegion(d, name, Number(e.currentTarget.value)))
                          }
                        />
                        <Button
                          size="icon-xs"
                          variant="outline"
                          aria-label={t("rw.increase", { region: label })}
                          disabled={n >= CLUSTER_MAX || total >= max || inFlight}
                          onClick={() => setDraft((d) => setRegion(d, name, n + 1))}
                        >
                          <Plus aria-hidden />
                        </Button>
                        {n !== was && (
                          <span
                            className={cn(
                              "ms-1 text-meta tabular-nums",
                              n > was ? "text-success-foreground" : "text-warning-foreground",
                            )}
                          >
                            {n > was ? `+${n - was}` : n - was}
                          </span>
                        )}
                      </div>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
        <div className="grid gap-4 sm:grid-cols-[minmax(0,1fr)_auto]">
          <Field>
            <FieldLabel>{t("rw.reason")}</FieldLabel>
            <Input
              size="sm"
              value={reason}
              maxLength={200}
              onChange={(e) => setReason(e.currentTarget.value)}
            />
          </Field>
          <Field>
            <FieldLabel>{t("rw.path")}</FieldLabel>
            <Choice
              size="sm"
              className="w-full"
              label={t("rw.path")}
              value={path}
              options={[
                { value: "update", label: t("rw.path_update") },
                { value: "staged", label: t("rw.path_staged") },
              ]}
              onChange={(x) => setPath(x as "update" | "staged")}
            />
          </Field>
        </div>
        <div className="flex flex-wrap gap-x-6 gap-y-2">
          {lowDraining && (
            // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control
            <label className="flex items-center gap-2 text-sm">
              <Checkbox checked={draining} onCheckedChange={(c) => setDraining(!!c)} />
              <span>{t("rw.set_draining")}</span>
            </label>
          )}
          {v.settings?.config_as_code && (
            // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control
            <label className="flex items-center gap-2 text-sm">
              <Checkbox checked={force} onCheckedChange={(c) => setForce(!!c)} />
              <span>{t("rw.force")}</span>
            </label>
          )}
        </div>
        {p && fresh && <PreviewView preview={p} accept={accept} onAccept={setAccept} />}
        <div className="flex flex-wrap justify-end gap-2">
          <Button
            variant="ghost"
            size="sm"
            disabled={!changed}
            onClick={() => {
              setDraft(current);
              preview.reset();
            }}
          >
            {t("rw.reset")}
          </Button>
          <Button
            variant="outline"
            size="sm"
            disabled={!changed || total === 0 || inFlight}
            loading={preview.isPending}
            onClick={() => preview.mutate(base)}
          >
            {t("rw.preview")}
          </Button>
          <Button
            size="sm"
            disabled={!fresh || !p?.ok || inFlight || ((p?.warnings ?? []).length > 0 && !accept)}
            loading={apply.isPending}
            onClick={() =>
              apply.mutate({
                ...base,
                ...(reason.trim() ? { reason: reason.trim() } : {}),
                ...((p?.warnings ?? []).length > 0 ? { accept_warnings: true } : {}),
              })
            }
          >
            {t("rw.apply")}
          </Button>
        </div>
      </div>
    </Section>
  );
}

function PreviewView({
  preview: p,
  accept,
  onAccept,
}: {
  preview: Preview;
  accept: boolean;
  onAccept: (v: boolean) => void;
}) {
  const refusals = p.refusals ?? [];
  const warnings = p.warnings ?? [];
  const diff = (p.diff ?? []).filter((d) => d.delta !== 0);
  return (
    <div className="flex flex-col gap-3 rounded-lg border border-border p-4">
      {refusals.length > 0 && (
        <Alert variant="error">
          <AlertTitle>{t("rw.refused")}</AlertTitle>
          <AlertDescription>
            <ul className="list-disc ps-4">
              {refusals.map((r) => (
                <li key={`${r.check}-${r.region}`}>
                  {r.region ? `${regionName(r.region)}: ` : ""}
                  {r.message}
                </li>
              ))}
            </ul>
          </AlertDescription>
        </Alert>
      )}
      {warnings.length > 0 && (
        <Alert variant="warning">
          <AlertTitle>{t("rw.warnings")}</AlertTitle>
          <AlertDescription>
            <ul className="list-disc ps-4">
              {warnings.map((w) => (
                <li key={`${w.check}-${w.region}`}>
                  {w.region ? `${regionName(w.region)}: ` : ""}
                  {w.message}
                </li>
              ))}
            </ul>
            {refusals.length === 0 && (
              // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control
              <label className="mt-2 flex items-center gap-2 text-sm">
                <Checkbox checked={accept} onCheckedChange={(c) => onAccept(!!c)} />
                <span>{t("rw.accept_warnings")}</span>
              </label>
            )}
          </AlertDescription>
        </Alert>
      )}
      <dl className="grid gap-x-6 gap-y-3 text-sm sm:grid-cols-3">
        <div className="flex min-w-0 flex-col gap-1">
          <dt className="text-meta text-muted-foreground">{t("rw.diff")}</dt>
          <dd className="flex flex-col gap-0.5">
            {diff.map((d) => (
              <span key={d.region} className="tabular-nums">
                {regionName(d.region ?? "")} {d.before} → {d.after}
              </span>
            ))}
          </dd>
        </div>
        <div className="flex min-w-0 flex-col gap-1">
          <dt className="text-meta text-muted-foreground">{t("rw.placement")}</dt>
          <dd className="flex flex-col gap-0.5">
            {(p.placement ?? []).map((x) => (
              <span key={x.region} className="truncate">
                {regionName(x.region ?? "")}: {rolesText(x.roles ?? []) || "—"}
              </span>
            ))}
          </dd>
        </div>
        <div className="flex min-w-0 flex-col gap-1">
          <dt className="text-meta text-muted-foreground">{t("rw.cost_change")}</dt>
          <dd>
            {p.cost?.delta_usd == null ? (
              <span className="text-muted-foreground">{t("rw.cost_unknown")}</span>
            ) : (
              <span className="flex flex-col gap-0.5">
                <span className="tabular-nums">
                  {t("rw.cost_per_month", { delta: usdDelta(p.cost.delta_usd) })}
                </span>
                {p.cost.month_usd != null && (
                  <span className="text-meta text-muted-foreground tabular-nums">
                    {t("rw.cost_month_now", { usd: usd(p.cost.month_usd) })}
                  </span>
                )}
              </span>
            )}
          </dd>
        </div>
      </dl>
    </div>
  );
}

function History({ orgId, serviceId }: { orgId: string; serviceId: string }) {
  const q = useOpQuery<Out<"railway_scale.changes">>("railway_scale.changes", {
    org_id: orgId,
    ...(serviceId ? { service_id: serviceId } : {}),
    limit: 25,
  });
  const rollback = useOpMutation("railway_scale.rollback", {
    onSuccess: () => toast.success(t("rw.rolled_back_toast")),
    onError: (e) => toast.error(e),
  });
  const columns: Column<Change>[] = [
    {
      id: "change",
      header: t("rw.change"),
      title: (c) => c.reason ?? undefined,
      cell: (c) => (
        <span className="flex min-w-0 items-center gap-2">
          <span className="truncate tabular-nums">
            {layoutText(c.before as Layout)} → {layoutText(c.after as Layout)}
          </span>
          {c.rollback_of && <Badge variant="secondary">{t("rw.rollback")}</Badge>}
        </span>
      ),
    },
    {
      id: "state",
      header: t("rw.state"),
      className: "w-32",
      cell: (c) => <ChangeState state={c.state} />,
    },
    {
      id: "actor",
      header: t("rw.actor"),
      // below lg the change and its time keep their room
      className: "max-lg:hidden",
      cell: (c) => <Truncate>{c.actor ?? "—"}</Truncate>,
    },
    { id: "reason", header: t("rw.reason"), defaultHidden: true, cell: (c) => c.reason ?? "—" },
    {
      id: "started",
      header: t("rw.started"),
      className: "w-32",
      cell: (c) => <Ago at={c.started_at ?? c.inserted_at} />,
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("rw.rollback")}</span>,
      label: t("rw.rollback"),
      hideable: false,
      sticky: true,
      className: "w-28",
      cell: (c) =>
        c.state === "done" ? (
          <ConfirmButton
            label={t("rw.rollback")}
            variant="ghost"
            title={t("rw.rollback_title")}
            description={t("rw.rollback_body", { layout: layoutText(c.before as Layout) })}
            confirmLabel={t("rw.rollback")}
            pending={rollback.isPending}
            onConfirm={() => rollback.mutate({ org_id: orgId, id: c.id })}
          />
        ) : null,
    },
  ];
  return (
    <Section title={t("rw.history")} variant="bare">
      <DataGrid
        id="railway-scale-history"
        label={t("rw.history")}
        columns={columns}
        rows={q.isPending ? undefined : (q.data?.items ?? [])}
        loading={q.isPending}
        rowKey={(c) => c.id ?? ""}
        empty={t("rw.history_empty")}
      />
    </Section>
  );
}
