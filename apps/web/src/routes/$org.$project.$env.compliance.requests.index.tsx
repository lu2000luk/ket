// `/compliance/requests` (08 §2.5, 06 §5.6): data subject requests (dsr.list, filters status/type) and the create
// dialog (dsr.create: access, erase, object, restrict, rectify). Subject values are masked without pii:read.
import type { Schemas } from "@ket/api";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { FileLock2, Plus } from "lucide-react";
import { type FormEvent, useState } from "react";
import {
  ALL,
  codes,
  MaybeMasked,
  StateBadge,
  unlessAll,
  withAll,
} from "@/components/compliance/parts";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { KpiCard, KpiStrip } from "@/components/kpi";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Ago, SettingsPage, useSave } from "@/components/settings/kit";
import { EmptyState, KpiStripSkeleton, NoAccess, QueryError } from "@/components/states";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetDescription,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import type { OpInput } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/compliance/requests/")({
  head: () => ({ meta: [{ title: `${t("nav.requests")} · Ket` }] }),
  component: RequestsPage,
});

export const DSR_TYPES = ["access", "erase", "object", "restrict", "rectify"] as const;
export const DSR_STATUSES = [
  "received",
  "resolving",
  "processing",
  "logically_complete",
  "complete",
  "failed",
  "canceled",
] as const;
const SUBJECT_KINDS = ["app_user_id", "anonymous_id", "user_id", "email"] as const;
/** dsr.create takes only these identifiers for a rectification. */
const RECTIFY_KINDS = ["app_user_id", "anonymous_id"] as const;
const REGIONS = ["gdpr", "ccpa", "lgpd"] as const;

type Dsr = NonNullable<Schemas["DsrListOutput"]["requests"]>[number];
const OPEN = new Set(["received", "resolving", "processing"]);

/** Open requests, open ones past their deadline and finished ones among the loaded rows. Exported for tests. */
export function dsrStats(rows: Dsr[], now = Date.now()) {
  const open = rows.filter((r) => OPEN.has(r.status ?? ""));
  return {
    open: open.length,
    overdue: open.filter((r) => r.deadline_at && Date.parse(r.deadline_at) < now).length,
    done: rows.filter((r) => r.status === "complete" || r.status === "logically_complete").length,
  };
}

function RequestsPage() {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const [status, setStatus] = useState(ALL);
  const [type, setType] = useState(ALL);
  const [open, setOpen] = useState(false);
  const q = useOpPages<Schemas["DsrListOutput"]>(
    "dsr.list",
    { env_id: env.id, status: unlessAll(status), type: unlessAll(type), limit: 50 },
    { enabled: can(project, "dsr:read") },
  );
  if (!can(project, "dsr:read")) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.requests ?? []);
  const stats = dsrStats(rows ?? []);
  const filtered = status !== ALL || type !== ALL;
  const go = (r: Dsr) =>
    r.id &&
    void navigate({
      to: "/$org/$project/$env/compliance/requests/$requestId",
      params: { ...params, requestId: r.id },
    });
  const columns: Column<Dsr>[] = [
    {
      id: "id",
      header: t("dsr.request"),
      className: "min-w-44",
      cell: (r) => (
        <span className="flex min-w-0 flex-col">
          <Link
            to="/$org/$project/$env/compliance/requests/$requestId"
            params={{ ...params, requestId: r.id ?? "" }}
            className="truncate rounded-sm font-mono font-normal text-mono outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
          >
            {r.id}
          </Link>
          {r.reference && (
            <span className="truncate font-normal text-meta text-muted-foreground">
              {r.reference}
            </span>
          )}
        </span>
      ),
    },
    { id: "type", header: t("dsr.type"), cell: (r) => r.type },
    { id: "status", header: t("dsr.status"), cell: (r) => <StateBadge state={r.status} /> },
    {
      id: "subject",
      header: t("dsr.subject"),
      className: "max-w-64",
      cell: (r) => (
        <span className="flex min-w-0 items-center gap-1.5">
          <span className="shrink-0 text-meta text-muted-foreground">{r.subject?.kind}</span>
          <MaybeMasked value={r.subject?.value} />
        </span>
      ),
    },
    { id: "region", header: t("dsr.region"), cell: (r) => r.region ?? "—", defaultHidden: true },
    { id: "requested", header: t("dsr.requested"), cell: (r) => <Ago at={r.requested_at} /> },
    {
      id: "deadline",
      header: t("dsr.deadline"),
      cell: (r) =>
        r.deadline_at && OPEN.has(r.status ?? "") && Date.parse(r.deadline_at) < Date.now() ? (
          <span className="text-destructive-foreground">
            <Ago at={r.deadline_at} />
          </span>
        ) : (
          <Ago at={r.deadline_at} />
        ),
    },
  ];
  return (
    <SettingsPage
      title={t("nav.requests")}
      actions={
        can(project, "dsr:write") && (
          <Button onClick={() => setOpen(true)}>
            <Plus aria-hidden />
            {t("dsr.new")}
          </Button>
        )
      }
    >
      {q.isPending && !filtered && <KpiStripSkeleton count={3} />}
      {rows && rows.length > 0 && !filtered && (
        <KpiStrip label={t("dsr.stats_label")}>
          <KpiCard delta={false} label={t("dsr.stat_open")} value={stats.open} />
          <KpiCard
            delta={false}
            label={t("dsr.stat_overdue")}
            value={stats.overdue}
            footer={
              stats.overdue > 0 && (
                <span className="text-destructive-foreground text-meta">
                  {t("dsr.stat_overdue_hint")}
                </span>
              )
            }
          />
          <KpiCard delta={false} label={t("dsr.stat_done")} value={stats.done} />
        </KpiStrip>
      )}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="dsr"
          label={t("nav.requests")}
          columns={columns}
          rows={rows}
          loading={q.isPending}
          rowKey={(r) => r.id ?? ""}
          onOpen={go}
          toolbar={
            <>
              <Choice
                label={t("dsr.status")}
                value={status}
                options={withAll(DSR_STATUSES, t("dsr.all_statuses"))}
                onChange={setStatus}
              />
              <Choice
                label={t("dsr.type")}
                value={type}
                options={withAll(DSR_TYPES, t("dsr.all_types"))}
                onChange={setType}
              />
            </>
          }
          empty={
            filtered ? (
              <EmptyState
                variant="no-results"
                title={t("dsr.no_match")}
                action={
                  <Button
                    variant="outline"
                    onClick={() => {
                      setStatus(ALL);
                      setType(ALL);
                    }}
                  >
                    {t("filter.clear_all")}
                  </Button>
                }
              />
            ) : (
              <EmptyState
                icon={<FileLock2 aria-hidden />}
                title={t("dsr.empty")}
                description={t("dsr.empty_body")}
              />
            )
          }
          paging={q}
        />
      )}
      <CreateDialog open={open} onOpenChange={setOpen} />
    </SettingsPage>
  );
}

function CreateDialog({
  open,
  onOpenChange,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const { env } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const [type, setType] = useState<string>("access");
  const [kind, setKind] = useState<string>("app_user_id");
  const [region, setRegion] = useState<string>("gdpr");
  const [retainProof, setRetainProof] = useState(true);
  const [derived, setDerived] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [erasing, setErasing] = useState<{ subject: string; input: OpInput } | null>(null);
  const create = useSave<Schemas["DataSubjectRequest"]>(
    "dsr.create",
    (r) => {
      onOpenChange(false);
      if (r.id)
        void navigate({
          to: "/$org/$project/$env/compliance/requests/$requestId",
          params: { ...params, requestId: r.id },
        });
    },
    t("dsr.created"),
  );

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const value = String(f.get("subject") ?? "").trim();
    if (!value) return setError(t("settings.required"));
    let rectify: unknown;
    if (type === "rectify") {
      try {
        rectify = { set: JSON.parse(String(f.get("set") ?? "")) };
      } catch {
        return setError(t("settings.bad_json"));
      }
    }
    const deadline = String(f.get("deadline") ?? "");
    setError(null);
    const input = {
      env_id: env.id,
      type,
      subject: { [kind]: value },
      region,
      reference: String(f.get("reference") ?? "").trim() || undefined,
      deadline_at: deadline ? new Date(deadline).toISOString() : undefined,
      options: { retain_consent_proof: retainProof, include_derived: derived },
      rectify,
    };
    if (type === "erase") setErasing({ subject: value, input });
    else create.mutate(input);
  }

  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetPopup className="[--sheet-w:34rem]">
        <SheetHeader>
          <SheetTitle>{t("dsr.new")}</SheetTitle>
          <SheetDescription>{t("dsr.new_body")}</SheetDescription>
        </SheetHeader>
        <SheetBody>
          <form className="flex flex-col gap-5" onSubmit={submit}>
            <Field>
              <FieldLabel>{t("dsr.type")}</FieldLabel>
              <Choice
                label={t("dsr.type")}
                value={type}
                options={codes(DSR_TYPES)}
                onChange={(v) => {
                  setType(v);
                  if (v === "rectify" && !(RECTIFY_KINDS as readonly string[]).includes(kind))
                    setKind("app_user_id");
                }}
              />
              <FieldDescription>{t(`dsr.type_help.${type}` as MessageKey)}</FieldDescription>
            </Field>
            {type === "erase" && (
              <Alert variant="warning">
                <AlertDescription>{t("dsr.erase_warning")}</AlertDescription>
              </Alert>
            )}
            <div className="flex flex-wrap gap-3">
              <Field className="w-44">
                <FieldLabel>{t("dsr.subject_kind")}</FieldLabel>
                <Choice
                  label={t("dsr.subject_kind")}
                  value={kind}
                  options={codes(type === "rectify" ? RECTIFY_KINDS : SUBJECT_KINDS)}
                  onChange={setKind}
                />
              </Field>
              <Field className="min-w-48 flex-1">
                <FieldLabel>{t("dsr.subject")}</FieldLabel>
                <Input name="subject" maxLength={512} autoComplete="off" required />
              </Field>
            </div>
            <Field className="w-32">
              <FieldLabel>{t("dsr.region")}</FieldLabel>
              <Choice
                label={t("dsr.region")}
                value={region}
                options={codes(REGIONS)}
                onChange={setRegion}
              />
            </Field>
            {type === "rectify" && (
              <Field>
                <FieldLabel>{t("dsr.rectify_set")}</FieldLabel>
                <Textarea
                  name="set"
                  rows={4}
                  className="font-mono"
                  placeholder='{"email": "new@example.com"}'
                />
              </Field>
            )}
            {type === "erase" && (
              <div className="flex flex-col gap-3">
                <Toggle
                  label={t("dsr.retain_proof")}
                  checked={retainProof}
                  onChange={setRetainProof}
                />
                <Toggle label={t("dsr.include_derived")} checked={derived} onChange={setDerived} />
              </div>
            )}
            <OptionalFields>
              <OptionalField label={t("dsr.reference")}>
                <Field>
                  <FieldLabel>{t("dsr.reference")}</FieldLabel>
                  <Input name="reference" maxLength={200} placeholder="ZD-4411" />
                </Field>
              </OptionalField>
              <OptionalField label={t("dsr.deadline")}>
                <Field className="w-56">
                  <FieldLabel>{t("dsr.deadline")}</FieldLabel>
                  <Input name="deadline" type="datetime-local" />
                  <FieldDescription>{t("dsr.deadline_help")}</FieldDescription>
                </Field>
              </OptionalField>
            </OptionalFields>
            {error && (
              <p role="alert" className="text-body text-destructive-foreground">
                {error}
              </p>
            )}
            <ConfirmDialog
              open={!!erasing}
              onOpenChange={(o) => !o && setErasing(null)}
              title={t("dsr.erase_title", { subject: erasing?.subject ?? "" })}
              description={t("dsr.erase_warning")}
              confirmLabel={t("dsr.submit")}
              typed={erasing?.subject ?? ""}
              onConfirm={() => erasing && create.mutate(erasing.input)}
            />
            <div>
              <Button
                type="submit"
                variant={type === "erase" ? "destructive" : "default"}
                loading={create.isPending}
              >
                {t("dsr.submit")}
              </Button>
            </div>
          </form>
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}

function Toggle({
  label,
  checked,
  onChange,
}: {
  label: string;
  checked: boolean;
  onChange: (v: boolean) => void;
}) {
  return (
    <div className="flex items-center gap-3 text-body">
      <Switch aria-label={label} checked={checked} onCheckedChange={onChange} />
      <span aria-hidden>{label}</span>
    </div>
  );
}
