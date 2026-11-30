// The metric editor sheet (05 §8.2), shared by the metrics page and the experiment wizard (which creates a metric
// in place and selects it): conversion, mean and quantile from fields, ratio and funnel as their JSON definition.
import { useState } from "react";
import { Choice } from "@/components/flags/choice";
import { JsonInput } from "@/components/flags/value-input";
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
import { useOpMutation } from "@/lib/api";
import { keyFromName, type Metric } from "@/lib/experiments";
import { type MessageKey, t } from "@/lib/i18n";
import { errorMessage, toast } from "@/lib/toast";

const KINDS = ["conversion", "mean", "quantile", "ratio", "funnel"] as const;
type Kind = (typeof KINDS)[number];

export function MetricSheet({
  projectId,
  metric: m,
  onClose,
  onCreated,
}: {
  projectId: string;
  metric: Metric | null;
  onClose: () => void;
  /** after a create, with the new metric (the wizard selects it) */
  onCreated?: (m: Metric) => void;
}) {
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
  const create = useOpMutation<Metric>("metrics.create", {
    onSuccess: (created) => {
      done("exp.metric_created_done")();
      onCreated?.(created);
    },
  });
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
              project_id: projectId,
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
                  onClick={() => del.mutate({ project_id: projectId, id: m.id })}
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
