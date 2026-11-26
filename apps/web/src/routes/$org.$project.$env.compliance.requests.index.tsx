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
import { Choice, LoadMore } from "@/components/data/parts";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { SettingsPage, useSave, when } from "@/components/settings/kit";
import { NoAccess, QueryError } from "@/components/states";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogDescription,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Textarea } from "@/components/ui/textarea";
import { useOpPages } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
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

function RequestsPage() {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const [status, setStatus] = useState(ALL);
  const [type, setType] = useState(ALL);
  const [open, setOpen] = useState(false);
  const q = useOpPages<Schemas["DsrListOutput"]>(
    "dsr.list",
    { env_id: env.id, status: unlessAll(status), type: unlessAll(type), limit: 50 },
    { enabled: can(project, "dsr:read") },
  );
  if (!can(project, "dsr:read")) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.requests ?? []) ?? [];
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
      <div className="flex flex-wrap gap-2">
        <Choice
          label={t("dsr.status")}
          value={status}
          options={withAll(DSR_STATUSES)}
          onChange={setStatus}
        />
        <Choice
          label={t("dsr.type")}
          value={type}
          options={withAll(DSR_TYPES)}
          onChange={setType}
        />
      </div>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : q.isPending ? (
        <Skeleton className="h-48 w-full" />
      ) : rows.length === 0 ? (
        <Empty>
          <EmptyHeader>
            <EmptyMedia variant="icon">
              <FileLock2 aria-hidden />
            </EmptyMedia>
            <EmptyTitle>{t("dsr.empty")}</EmptyTitle>
            <EmptyDescription>{t("dsr.empty_body")}</EmptyDescription>
          </EmptyHeader>
        </Empty>
      ) : (
        <>
          <Table aria-label={t("nav.requests")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("dsr.request")}</TableHead>
                <TableHead>{t("dsr.type")}</TableHead>
                <TableHead>{t("dsr.status")}</TableHead>
                <TableHead>{t("dsr.subject")}</TableHead>
                <TableHead>{t("dsr.reference")}</TableHead>
                <TableHead>{t("dsr.requested")}</TableHead>
                <TableHead>{t("dsr.deadline")}</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {rows.map((r) => (
                <TableRow key={r.id}>
                  <TableCell>
                    <Link
                      to="/$org/$project/$env/compliance/requests/$requestId"
                      params={{ ...params, requestId: r.id ?? "" }}
                      className="font-mono text-xs underline-offset-2 hover:underline focus-visible:underline"
                    >
                      {r.id}
                    </Link>
                  </TableCell>
                  <TableCell>{r.type}</TableCell>
                  <TableCell>
                    <StateBadge state={r.status} />
                  </TableCell>
                  <TableCell>
                    <span className="mr-1 text-muted-foreground text-xs">{r.subject?.kind}</span>
                    <MaybeMasked value={r.subject?.value} />
                  </TableCell>
                  <TableCell className="text-xs">{r.reference ?? "—"}</TableCell>
                  <TableCell className="whitespace-nowrap text-xs">
                    {when(r.requested_at)}
                  </TableCell>
                  <TableCell className="whitespace-nowrap text-xs">{when(r.deadline_at)}</TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
          <p className="text-muted-foreground text-xs" aria-live="polite">
            {t("compliance.loaded", { n: formatNumber(rows.length) })}
          </p>
          <LoadMore q={q} />
        </>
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
    create.mutate({
      env_id: env.id,
      type,
      subject: { [kind]: value },
      region,
      reference: String(f.get("reference") ?? "").trim() || undefined,
      deadline_at: deadline ? new Date(deadline).toISOString() : undefined,
      options: { retain_consent_proof: retainProof, include_derived: derived },
      rectify,
    });
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-xl">
        <DialogHeader>
          <DialogTitle>{t("dsr.new")}</DialogTitle>
          <DialogDescription>{t("dsr.new_body")}</DialogDescription>
        </DialogHeader>
        <DialogPanel>
          <form className="flex flex-col gap-4" onSubmit={submit}>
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
              <p role="alert" className="text-destructive-foreground text-sm">
                {error}
              </p>
            )}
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
        </DialogPanel>
      </DialogPopup>
    </Dialog>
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
    <div className="flex items-center gap-3 text-sm">
      <Switch aria-label={label} checked={checked} onCheckedChange={onChange} />
      <span aria-hidden>{label}</span>
    </div>
  );
}
