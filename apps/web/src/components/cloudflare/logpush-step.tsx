// Logpush in the Cloudflare dialog and as a dialog of its own (28 §9, #588): the datasets as switches to check, the
// zones and accounts they are read from, and one job per pair, each with its own result. Without a connection
// (`PasteJob`), one job at a time with the destination to paste.
import { useQueryClient } from "@tanstack/react-query";
import { ArrowLeft } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { QueryError } from "@/components/states";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { CodeBlock } from "@/components/ui/code-block";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import { Skeleton } from "@/components/ui/skeleton";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { invalidateOp } from "@/lib/api/react";
import {
  DATASETS,
  datasetLabel,
  defaultScope,
  type JobPlan,
  MAIN_DATASETS,
  newPlans,
  planJobs,
  type Zone,
} from "@/lib/cloudflare";
import { useOpAll } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import type { MeOrg } from "@/lib/session";
import type { Conn } from "./connect";
import { OutLink } from "./parts";
import { RunError, RunState, STEP_HEIGHT, StepFrame, type StepProps, useRuns } from "./step";

type JobsPage = Out<"cloudflare_logpush.list">;
type ZonesPage = Out<"cloudflare_zones.list">;
type Issued = Out<"cloudflare_logpush.create">;

const planKey = (p: JobPlan) => `${p.dataset}/${p.scope}/${p.scope_id}`;
const others = Object.keys(DATASETS).filter(
  (d) => !(MAIN_DATASETS as readonly string[]).includes(d),
);
const datasetOption = (d: string) => ({
  value: d,
  label: datasetLabel(d),
  hint: t(defaultScope(d) === "zone" ? "cf.scope_zone" : "cf.scope_account"),
});

export function LogpushStep({
  org,
  envId,
  conn,
  onNext,
  onBack,
  alone,
}: StepProps & {
  org: MeOrg;
  conn: Conn;
  /** a dialog of its own, where Back leads to a job by hand */
  alone?: boolean;
}) {
  const api = useApi();
  const qc = useQueryClient();
  const [datasets, setDatasets] = useState<string[]>([]);
  const [zoneIds, setZoneIds] = useState<string[]>([]);
  const [accountIds, setAccountIds] = useState<string[] | null>(null);
  const [hits, setHits] = useState(false);
  const [sample, setSample] = useState("");
  const jobs = useOpAll<JobsPage>("cloudflare_logpush.list", { env_id: envId, limit: 200 });
  const zones = useOpAll<ZonesPage>("cloudflare_zones.list", {
    org_id: org.id,
    id: conn.id,
    env_id: envId,
    limit: 200,
  });
  const zoneRows: Zone[] = zones.data?.zones ?? [];
  const accounts = conn.accounts.filter((a) =>
    (accountIds ?? [conn.accounts[0]?.id]).includes(a.id),
  );
  const plans = planJobs(
    datasets,
    zoneRows.filter((z) => zoneIds.includes(z.id ?? "")),
    accounts,
  );
  // a job made a moment ago stays on the list with its check until the next choice
  const fresh = newPlans(plans, jobs.data?.jobs ?? []);
  const { runs, run, busy } = useRuns(fresh.map(planKey), onNext);
  const todo = fresh.filter((p) => runs[planKey(p)]?.state !== "done");
  const needsZone = datasets.some((d) => defaultScope(d) === "zone");
  const needsAccount = datasets.some((d) => defaultScope(d) === "account");
  const share = Number(sample) / 100;
  const badShare = sample.trim() !== "" && !(share > 0 && share <= 1);

  async function create(list: readonly JobPlan[]) {
    const by = new Map(list.map((p) => [planKey(p), p]));
    await run([...by.keys()], (key) => {
      const p = by.get(key);
      return api.op("cloudflare_logpush.create", {
        env_id: envId,
        integration: conn.id,
        dataset: p?.dataset,
        scope: p?.scope,
        scope_id: p?.scope_id,
        ...(p?.dataset === "http_requests" && hits ? { filter: null } : {}),
        ...(sample.trim() ? { sample_rate: share } : {}),
      });
    });
    void invalidateOp(qc, "cloudflare_logpush.create", { env_id: envId });
  }

  const missingPlace =
    (needsZone && zoneIds.length === 0) || (needsAccount && accounts.length === 0);
  return (
    <StepFrame
      onBack={onBack}
      backLabel={alone ? t("cf.by_hand") : undefined}
      busy={busy}
      actions={
        <>
          <Button type="button" variant="outline" disabled={busy} onClick={onNext}>
            {t(alone ? "common.cancel" : "cf.skip")}
          </Button>
          <Button
            type="button"
            loading={busy}
            disabled={datasets.length === 0 || missingPlace || badShare || !jobs.data}
            onClick={() => (todo.length ? create(todo) : onNext())}
          >
            {todo.length === 0
              ? t(!alone ? "cf.next" : plans.length ? "cf.done" : "cf.create_job")
              : todo.length === 1
                ? t("cf.create_jobs_1")
                : t("cf.create_jobs_n", { n: formatNumber(todo.length) })}
          </Button>
        </>
      }
    >
      <fieldset className="grid gap-x-6 gap-y-2 sm:grid-cols-2">
        <legend className="mb-2 font-medium text-body text-muted-foreground">
          {t("cf.datasets")}
        </legend>
        {MAIN_DATASETS.map((d) => (
          // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control
          <label key={d} className="flex min-w-0 items-start gap-2 text-body">
            <span className="flex h-lh items-center">
              <Checkbox
                checked={datasets.includes(d)}
                onCheckedChange={(on) =>
                  setDatasets(on ? [...datasets, d] : datasets.filter((x) => x !== d))
                }
              />
            </span>
            <span className="flex min-w-0 flex-col">
              {datasetLabel(d)}
              <span className="text-meta text-muted-foreground">
                {t(`cf.dataset_${d}` as MessageKey)}
              </span>
            </span>
          </label>
        ))}
        <div className="sm:col-span-2">
          <Picker
            multiple
            chips
            label={t("cf.more_datasets")}
            placeholder={t("cf.more_datasets")}
            options={others.map(datasetOption)}
            value={datasets.filter((d) => others.includes(d))}
            onChange={(v) => setDatasets([...datasets.filter((d) => !others.includes(d)), ...v])}
            className="w-full"
          />
        </div>
      </fieldset>
      <div className="grid gap-4 sm:grid-cols-2">
        {/* always there: checking a dataset must not move the ones below */}
        <Field>
          <FieldLabel>{t("cf.zones")}</FieldLabel>
          {zones.isPending ? (
            <Skeleton className="h-8 w-full" />
          ) : (
            <Picker
              multiple
              label={t("cf.zones")}
              placeholder={t("cf.pick_zones")}
              disabled={!needsZone || zoneRows.length === 0}
              options={zoneRows.map((z) => ({ value: z.id ?? "", label: z.name ?? z.id ?? "" }))}
              value={zoneIds}
              onChange={setZoneIds}
              className="w-full"
            />
          )}
          {zones.isError ? (
            <ErrorFix error={zones.error} />
          ) : (
            zones.data?.truncated && <FieldDescription>{t("cf.zones_truncated")}</FieldDescription>
          )}
        </Field>
        {conn.accounts.length > 1 && (
          <Field>
            <FieldLabel>{t("cf.accounts")}</FieldLabel>
            <Picker
              multiple
              label={t("cf.accounts")}
              disabled={!needsAccount}
              options={conn.accounts.map((a) => ({ value: a.id, label: a.name || a.id }))}
              value={accounts.map((a) => a.id)}
              onChange={setAccountIds}
              className="w-full"
            />
          </Field>
        )}
      </div>
      <OptionalFields>
        <OptionalField label={t("cf.send_hits")} set={hits} onOpen={() => setHits(true)}>
          <Field>
            {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control */}
            <label className="flex items-center gap-2 text-body">
              <Checkbox checked={hits} onCheckedChange={(v) => setHits(v === true)} />
              {t("cf.send_hits")}
            </label>
            <FieldDescription>{t("cf.send_hits_hint")}</FieldDescription>
          </Field>
        </OptionalField>
        <OptionalField label={t("cf.sampling")} set={!!sample}>
          <Field>
            <FieldLabel>{t("cf.sampling")}</FieldLabel>
            <span className="flex items-center gap-2 text-body text-muted-foreground">
              <Input
                type="number"
                min={0}
                max={100}
                step="any"
                value={sample}
                aria-invalid={badShare || undefined}
                placeholder="100"
                onChange={(e) => setSample(e.target.value)}
                className="w-24"
              />
              {t("cf.percent_of_records")}
            </span>
          </Field>
        </OptionalField>
      </OptionalFields>
      {jobs.isError && !jobs.data && (
        <QueryError error={jobs.error} retry={() => jobs.refetch()} className="" />
      )}
      {plans.length > 0 && (
        <ul aria-label={t("cf.jobs")} className="flex flex-col rounded-xl border">
          {plans.map((p) => {
            const key = planKey(p);
            const exists = !fresh.includes(p) && !runs[key];
            return (
              <li key={key} className="flex flex-col px-3 not-last:border-b">
                <span className="flex min-h-9 min-w-0 items-center gap-2 text-body">
                  <span className="shrink-0">{datasetLabel(p.dataset)}</span>
                  <span className="min-w-0 truncate text-muted-foreground" title={p.place}>
                    {p.place}
                  </span>
                  <span className="ms-auto shrink-0">
                    {exists ? (
                      <span className="text-meta text-muted-foreground">{t("cf.exists")}</span>
                    ) : (
                      <RunState run={runs[key]} />
                    )}
                  </span>
                </span>
                <RunError run={runs[key]} onRetry={() => create([p])} />
              </li>
            );
          })}
        </ul>
      )}
    </StepFrame>
  );
}

/** "New Logpush job": with a connection the step above, else one job to create at Cloudflare by hand. */
export default function JobDialog({
  org,
  envId,
  conn,
  open,
  onOpenChange,
}: {
  org: MeOrg;
  envId: string;
  conn: Conn | null;
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="lg" className={STEP_HEIGHT}>
        <DialogHeader>
          <DialogTitle>{t("cf.new_job")}</DialogTitle>
        </DialogHeader>
        {/* the popup unmounts once closed, so its choices start over and stay drawn while it goes */}
        <JobForm org={org} envId={envId} conn={conn} onDone={() => onOpenChange(false)} />
      </DialogPopup>
    </Dialog>
  );
}

function JobForm({
  org,
  envId,
  conn,
  onDone,
}: {
  org: MeOrg;
  envId: string;
  conn: Conn | null;
  onDone: () => void;
}) {
  const [manual, setManual] = useState(false);
  return conn && !manual ? (
    <LogpushStep
      org={org}
      envId={envId}
      conn={conn}
      onNext={onDone}
      onBack={() => setManual(true)}
      alone
    />
  ) : (
    <PasteJob envId={envId} onDone={onDone} onBack={conn ? () => setManual(false) : undefined} />
  );
}

function PasteJob({
  envId,
  onDone,
  onBack,
}: {
  envId: string;
  onDone: () => void;
  /** to the connection's form, when there is one */
  onBack?: () => void;
}) {
  const [dataset, setDataset] = useState<string>("http_requests");
  const [scope, setScope] = useState<string>(defaultScope("http_requests"));
  const [scopeId, setScopeId] = useState("");
  const create = useOpMutation<Issued>("cloudflare_logpush.create");
  const guide = useOpQuery<Out<"cloudflare_logpush.guide">>("cloudflare_logpush.guide", {
    env_id: envId,
    dataset,
    scope,
  });
  const scopes = DATASETS[dataset] ?? ["account"];
  if (create.data) return <PastedJob job={create.data} guide={guide.data} onDone={onDone} />;
  return (
    <form
      onSubmit={(e) => {
        e.preventDefault();
        create.mutate({
          env_id: envId,
          dataset,
          scope,
          ...(scopeId.trim() ? { scope_id: scopeId.trim() } : {}),
        });
      }}
    >
      <DialogPanel className="flex min-h-96 flex-col gap-4">
        <Field>
          <FieldLabel>{t("cf.dataset")}</FieldLabel>
          <Picker
            label={t("cf.dataset")}
            options={[...MAIN_DATASETS, ...others].map(datasetOption)}
            value={dataset}
            onChange={(v) => {
              if (!v) return;
              setDataset(v);
              setScope(defaultScope(v));
            }}
            className="w-full max-w-md"
          />
        </Field>
        <div className="grid gap-4 sm:grid-cols-2">
          <Field>
            <FieldLabel>{t("cf.read_from")}</FieldLabel>
            <Choice
              label={t("cf.read_from")}
              value={scope}
              options={scopes.map((s) => ({
                value: s,
                label: t(s === "zone" ? "cf.scope_zone" : "cf.scope_account"),
              }))}
              onChange={setScope}
              className="w-full"
            />
          </Field>
          <Field>
            <FieldLabel>{t(scope === "zone" ? "cf.zone_id" : "cf.account_id")}</FieldLabel>
            <Input
              value={scopeId}
              spellCheck={false}
              onChange={(e) => setScopeId(e.target.value)}
              className="font-mono"
            />
            <FieldDescription>{t("cf.scope_id_hint")}</FieldDescription>
          </Field>
        </div>
        {create.error && <ErrorFix error={create.error} />}
      </DialogPanel>
      <DialogFooter>
        {onBack && (
          <Button
            type="button"
            variant="ghost"
            className="sm:me-auto"
            disabled={create.isPending}
            onClick={onBack}
          >
            <ArrowLeft aria-hidden className="rtl:rotate-180" />
            {t("cf.back")}
          </Button>
        )}
        <Button type="button" variant="outline" onClick={onDone}>
          {t("common.cancel")}
        </Button>
        <Button type="submit" loading={create.isPending} disabled={!scopeId.trim()}>
          {t("cf.create_job")}
        </Button>
      </DialogFooter>
    </form>
  );
}

/** The one time the job's key is shown: its destination, and the call that creates it. */
export function PastedJob({
  job,
  guide,
  onDone,
}: {
  job: Issued;
  guide?: Out<"cloudflare_logpush.guide">;
  onDone: () => void;
}) {
  return (
    <>
      <DialogPanel className="flex min-h-96 flex-col gap-4">
        <Alert variant="warning">
          <AlertDescription className="text-foreground">{t("cf.job_shown_once")}</AlertDescription>
        </Alert>
        {job.destination_conf && (
          <div className="flex flex-col gap-1.5">
            <span className="font-medium text-body text-muted-foreground">
              {t("cf.destination_conf")}
            </span>
            <CodeBlock
              label={t("cf.destination_conf")}
              text={job.destination_conf}
              className="whitespace-pre-wrap break-all"
            />
          </div>
        )}
        {job.curl && (
          <Disclosure title={t("cf.with_curl")} defaultOpen>
            <CodeBlock label="curl" text={job.curl} />
          </Disclosure>
        )}
        {guide?.notes?.map((n) => (
          <p key={n} className="text-meta text-muted-foreground">
            {n}
          </p>
        ))}
      </DialogPanel>
      <DialogFooter>
        <OutLink href={guide?.dashboard_url}>{t("cf.open_cloudflare")}</OutLink>
        <Button type="button" onClick={onDone}>
          {t("cf.done")}
        </Button>
      </DialogFooter>
    </>
  );
}
