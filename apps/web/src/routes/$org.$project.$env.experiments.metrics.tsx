// Experiment metrics of the project (05 §8.2): what experiments and guarded rollouts measure. A list with kind,
// source event and direction; a row opens the editor (`metrics.update`), "New metric" creates one (`metrics.create`):
// conversion, mean and quantile from fields, ratio and funnel as their JSON definition. Delete asks first.
import { createFileRoute } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Choice } from "@/components/flags/choice";
import { JsonInput } from "@/components/flags/value-input";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Sheet, SheetPopup } from "@/components/ui/sheet";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { keyFromName, type Metric } from "@/lib/experiments";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/experiments/metrics")({
  component: Metrics,
});

const KINDS = ["conversion", "mean", "quantile", "ratio", "funnel"] as const;
type Kind = (typeof KINDS)[number];

/** "purchase", "avg(amount) of purchase", "p50(latency_ms) of request" for the list. */
function source(m: Metric): string {
  const d = m.definition as Record<string, unknown>;
  const ev = String(d.event ?? d.source ?? "");
  if (m.kind === "mean")
    return d.agg && d.agg !== "count" ? `${d.agg}(${d.property}) · ${ev}` : `count · ${ev}`;
  if (m.kind === "quantile")
    return `p${Math.round(Number(d.quantile ?? 0.5) * 100)}(${d.property}) · ${ev}`;
  if (m.kind === "ratio") {
    const n = d.numerator as { event?: string } | undefined;
    const dn = d.denominator as { event?: string } | undefined;
    return `${n?.event ?? "?"} / ${dn?.event ?? "?"}`;
  }
  if (m.kind === "funnel")
    return ((d.steps as { event?: string }[] | undefined) ?? []).map((s) => s.event).join(" → ");
  return ev;
}

function Metrics() {
  const { org, project, env } = Route.useRouteContext();
  const [open, setOpen] = useState<Metric | "new" | null>(null);
  const q = useOpQuery<{ metrics: Metric[] }>("metrics.list", {
    project_id: project.id,
    limit: 200,
  });
  const canWrite = can(project, "experiments:write");

  const columns: Column<Metric>[] = [
    {
      id: "metric",
      header: t("exp.metric"),
      title: (m) => m.name,
      cell: (m) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{m.name}</span>
          <span className="truncate text-mono text-muted-foreground">{m.key}</span>
        </span>
      ),
    },
    {
      id: "kind",
      header: t("exp.metric_kind"),
      cell: (m) => (
        <span className="text-muted-foreground">{t(`exp.kind_${m.kind}` as MessageKey)}</span>
      ),
    },
    {
      id: "source",
      header: t("exp.metric_source"),
      title: source,
      cell: (m) => <span className="truncate text-mono">{source(m)}</span>,
    },
    {
      id: "direction",
      header: t("exp.metric_direction"),
      cell: (m) => (m.direction === "decrease" ? t("exp.lower_better") : t("exp.higher_better")),
    },
    {
      id: "created",
      header: t("exp.metric_created"),
      cell: (m) =>
        m.created_at ? (
          <time dateTime={m.created_at} title={formatDateTime(m.created_at)}>
            {formatAgo(m.created_at)}
          </time>
        ) : (
          "—"
        ),
    },
  ];

  return (
    <Page>
      <PageHeader
        breadcrumb={[
          { label: t("exp.title"), href: `/${org.slug}/${project.slug}/${env.slug}/experiments` },
          { label: t("exp.metrics") },
        ]}
        title={t("exp.metrics")}
        actions={
          canWrite && (
            <HideWhenEmpty>
              <Button onClick={() => setOpen("new")}>
                <Plus aria-hidden />
                {t("exp.metric_new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="metrics"
          label={t("exp.metrics")}
          columns={columns}
          rows={q.isPending ? undefined : q.data.metrics}
          rowKey={(m) => m.id}
          loading={q.isPending}
          onOpen={canWrite ? setOpen : undefined}
          empty={
            <EmptyState
              firstRun
              title={t("exp.metrics_none")}
              description={t("exp.metrics_none_body")}
              action={
                canWrite && (
                  <Button variant="outline" onClick={() => setOpen("new")}>
                    {t("exp.metric_new")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {open && <MetricSheet metric={open === "new" ? null : open} onClose={() => setOpen(null)} />}
    </Page>
  );
}

function MetricSheet({ metric: m, onClose }: { metric: Metric | null; onClose: () => void }) {
  const { project } = Route.useRouteContext();
  const d = (m?.definition ?? {}) as Record<string, unknown>;
  const [name, setName] = useState(m?.name ?? "");
  const [key, setKey] = useState(m?.key ?? "");
  const [keyEdited, setKeyEdited] = useState(!!m);
  const [description, setDescription] = useState(m?.description ?? "");
  const [kind, setKind] = useState<Kind>(m?.kind ?? "conversion");
  const [event, setEvent] = useState(String(d.event ?? d.source ?? ""));
  const [agg, setAgg] = useState<"count" | "sum" | "avg">((d.agg as "count") ?? "count");
  const [property, setProperty] = useState(String(d.property ?? ""));
  const [quantile, setQuantile] = useState(String(d.quantile ?? "0.5"));
  const [windowHours, setWindowHours] = useState(
    d.window_hours == null ? "" : String(d.window_hours),
  );
  const [json, setJson] = useState<unknown>(
    m && (m.kind === "ratio" || m.kind === "funnel")
      ? m.definition
      : {
          numerator: { event: "purchase", agg: "count" },
          denominator: { event: "$pageview", agg: "count" },
        },
  );
  const [jsonOk, setJsonOk] = useState(true);
  const [direction, setDirection] = useState<"increase" | "decrease">(m?.direction ?? "increase");
  const [confirm, setConfirm] = useState(false);
  const effectiveKey = keyEdited ? key : keyFromName(name).replace(/\./g, "-");
  const done = (msg: MessageKey) => () => {
    toast.success(t(msg));
    onClose();
  };
  const create = useOpMutation("metrics.create", { onSuccess: done("exp.metric_created_done") });
  const update = useOpMutation("metrics.update", { onSuccess: done("exp.metric_saved") });
  const del = useOpMutation("metrics.delete", { onSuccess: done("exp.metric_deleted") });
  const save = m ? update : create;

  const jsonKind = kind === "ratio" || kind === "funnel";
  const hours = windowHours.trim() === "" ? undefined : Number(windowHours);
  const definition = jsonKind
    ? { ...(json as object), kind }
    : {
        kind,
        event: event.trim(),
        ...(kind === "mean"
          ? { agg, ...(agg !== "count" ? { property: property.trim() } : {}) }
          : {}),
        ...(kind === "quantile" ? { property: property.trim(), quantile: Number(quantile) } : {}),
        ...(hours !== undefined ? { window_hours: hours } : {}),
        // filters come from the API or scripts and have no form field: keep them, or saving would drop them
        ...(m?.kind === kind && d.filters !== undefined ? { filters: d.filters } : {}),
      };
  const ok =
    name.trim() !== "" &&
    /^[a-z0-9_-]{1,64}$/.test(effectiveKey) &&
    (jsonKind
      ? jsonOk
      : event.trim() !== "" &&
        (kind !== "mean" || agg === "count" || property.trim() !== "") &&
        (kind !== "quantile" ||
          (property.trim() !== "" && Number(quantile) > 0 && Number(quantile) < 1))) &&
    (hours === undefined || hours > 0);

  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup side="right" aria-label={m ? t("exp.metric_edit") : t("exp.metric_new")}>
        <form
          className="flex h-full flex-col"
          onSubmit={(e) => {
            e.preventDefault();
            if (!ok) return;
            const body = {
              project_id: project.id,
              name: name.trim(),
              kind,
              definition,
              direction,
              // an edit always sends it, so clearing the field clears the description
              ...(m || description.trim() ? { description: description.trim() } : {}),
            };
            save.mutate(m ? { ...body, id: m.id } : { ...body, key: effectiveKey });
          }}
        >
          <div className="flex flex-col gap-0.5 border-b p-4">
            <h2 className="text-section">{m ? t("exp.metric_edit") : t("exp.metric_new")}</h2>
            <p className="text-meta text-muted-foreground">{t("exp.metric_sheet_help")}</p>
          </div>
          <div className="flex flex-1 flex-col gap-4 overflow-y-auto p-4">
            <Field>
              <FieldLabel>{t("exp.name")}</FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} autoFocus />
            </Field>
            <Field>
              <FieldLabel>{t("exp.key")}</FieldLabel>
              <Input
                className="font-mono"
                value={effectiveKey}
                disabled={!!m}
                onChange={(e) => {
                  setKeyEdited(true);
                  setKey(e.target.value);
                }}
              />
              <FieldDescription>{m ? t("exp.key_locked") : t("exp.key_help")}</FieldDescription>
            </Field>
            <Field>
              <FieldLabel>{t("exp.metric_kind")}</FieldLabel>
              <Choice
                label={t("exp.metric_kind")}
                value={kind}
                options={KINDS.map((k) => [k, t(`exp.kind_${k}` as MessageKey)])}
                onChange={setKind}
              />
              <FieldDescription>{t(`exp.kind_${kind}_help` as MessageKey)}</FieldDescription>
            </Field>
            {jsonKind ? (
              <Field>
                <FieldLabel>{t("exp.metric_definition")}</FieldLabel>
                <JsonInput
                  label={t("exp.metric_definition")}
                  value={json}
                  onChange={setJson}
                  onValidity={setJsonOk}
                  rows={8}
                />
              </Field>
            ) : (
              <>
                <Field>
                  <FieldLabel>{t("exp.metric_event")}</FieldLabel>
                  <Input
                    className="font-mono"
                    value={event}
                    placeholder="purchase"
                    onChange={(e) => setEvent(e.target.value)}
                  />
                </Field>
                {kind === "mean" && (
                  <div className="grid grid-cols-2 gap-3">
                    <Field>
                      <FieldLabel>{t("exp.metric_agg")}</FieldLabel>
                      <Choice
                        label={t("exp.metric_agg")}
                        value={agg}
                        options={[
                          ["count", t("exp.agg_count")],
                          ["sum", t("exp.agg_sum")],
                          ["avg", t("exp.agg_avg")],
                        ]}
                        onChange={setAgg}
                      />
                    </Field>
                    {agg !== "count" && (
                      <Field>
                        <FieldLabel>{t("exp.metric_property")}</FieldLabel>
                        <Input
                          className="font-mono"
                          value={property}
                          onChange={(e) => setProperty(e.target.value)}
                        />
                      </Field>
                    )}
                  </div>
                )}
                {kind === "quantile" && (
                  <div className="grid grid-cols-2 gap-3">
                    <Field>
                      <FieldLabel>{t("exp.metric_property")}</FieldLabel>
                      <Input
                        className="font-mono"
                        value={property}
                        onChange={(e) => setProperty(e.target.value)}
                      />
                    </Field>
                    <Field>
                      <FieldLabel>{t("exp.metric_quantile")}</FieldLabel>
                      <Input
                        type="number"
                        min={0.01}
                        max={0.99}
                        step={0.01}
                        className="text-end tabular-nums"
                        value={quantile}
                        onChange={(e) => setQuantile(e.target.value)}
                      />
                    </Field>
                  </div>
                )}
                <Field>
                  <FieldLabel>
                    {t("exp.metric_window")}{" "}
                    <span className="text-muted-foreground">{t("flags.optional")}</span>
                  </FieldLabel>
                  <Input
                    type="number"
                    min={1}
                    className="w-32 text-end tabular-nums"
                    value={windowHours}
                    placeholder={kind === "conversion" ? "168" : ""}
                    onChange={(e) => setWindowHours(e.target.value)}
                  />
                  <FieldDescription>{t("exp.metric_window_help")}</FieldDescription>
                </Field>
              </>
            )}
            <Field>
              <FieldLabel>{t("exp.metric_direction")}</FieldLabel>
              <Choice
                label={t("exp.metric_direction")}
                value={direction}
                options={[
                  ["increase", t("exp.higher_better")],
                  ["decrease", t("exp.lower_better")],
                ]}
                onChange={setDirection}
              />
            </Field>
            <Field>
              <FieldLabel>
                {t("flags.description")}{" "}
                <span className="text-muted-foreground">{t("flags.optional")}</span>
              </FieldLabel>
              <Textarea
                rows={2}
                value={description}
                onChange={(e) => setDescription(e.target.value)}
              />
            </Field>
            {save.isError && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {errorMessage(save.error)}
              </p>
            )}
          </div>
          <div className="flex items-center gap-2 border-t p-4">
            {m && (
              <Button
                type="button"
                variant="ghost"
                className="text-destructive-foreground"
                onClick={() => setConfirm(true)}
              >
                {t("exp.metric_delete")}
              </Button>
            )}
            <div className="ms-auto flex gap-2">
              <Button type="button" variant="ghost" onClick={onClose}>
                {t("common.cancel")}
              </Button>
              <Button type="submit" disabled={!ok} loading={save.isPending}>
                {m ? t("common.save") : t("exp.metric_create")}
              </Button>
            </div>
          </div>
        </form>
        {m && (
          <AlertDialog open={confirm} onOpenChange={setConfirm}>
            <AlertDialogPopup>
              <AlertDialogHeader>
                <AlertDialogTitle>
                  {t("exp.metric_delete_title", { name: m.name })}
                </AlertDialogTitle>
                <AlertDialogDescription>{t("exp.metric_delete_body")}</AlertDialogDescription>
              </AlertDialogHeader>
              {del.isError && (
                <p role="alert" className="px-6 text-destructive-foreground text-sm">
                  {errorMessage(del.error)}
                </p>
              )}
              <AlertDialogFooter>
                <AlertDialogClose render={<Button variant="outline" />}>
                  {t("common.cancel")}
                </AlertDialogClose>
                <Button
                  variant="destructive"
                  loading={del.isPending}
                  onClick={() => del.mutate({ project_id: project.id, id: m.id })}
                >
                  {t("exp.metric_delete")}
                </Button>
              </AlertDialogFooter>
            </AlertDialogPopup>
          </AlertDialog>
        )}
      </SheetPopup>
    </Sheet>
  );
}
