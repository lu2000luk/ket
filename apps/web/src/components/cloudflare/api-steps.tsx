// The API token way of the Cloudflare dialog (28 §8.4, #588): destinations (made, or taken over when Cloudflare has
// them already), Workers (picked, previewed as Wrangler diffs, turned on, with the lines to commit), Workers to read
// metrics of, and the first delivery. Every step reads what exists, so going back or running it again adds only what
// is missing.

import { useQueryClient } from "@tanstack/react-query";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { ConfirmButton } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { invalidateOp } from "@/lib/api/react";
import {
  arrival,
  chunks,
  type ExportResult,
  SIGNALS,
  type Signal,
  type Streams,
  type Worker,
  workerKey,
} from "@/lib/cloudflare";
import { useOpAll } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import type { MeOrg } from "@/lib/session";
import { toast } from "@/lib/toast";
import type { Conn } from "./connect";
import {
  Arrival,
  type DestinationsPage,
  type Format,
  FormatSwitch,
  Middle,
  useDestinations,
  WranglerLines,
} from "./parts";
import { RunError, RunState, StepFrame, type StepProps, useRuns } from "./step";

type ApiStep = StepProps & { org: MeOrg; conn: Conn };
type WorkersPage = Out<"cloudflare_workers.list">;

const accountLabel = (conn: Conn, id: string | null | undefined) =>
  conn.accounts.find((a) => a.id === id)?.name || id || "";

export function AccountChoice({
  conn,
  value,
  onChange,
}: {
  conn: Conn;
  value: string;
  onChange: (id: string) => void;
}) {
  if (conn.accounts.length < 2) return null;
  return (
    <Field>
      <FieldLabel>{t("cf.account")}</FieldLabel>
      <Choice
        label={t("cf.account")}
        value={value}
        options={conn.accounts.map((a) => ({ value: a.id, label: a.name || a.id }))}
        onChange={onChange}
        className="w-full max-w-72"
      />
    </Field>
  );
}

export function DestinationsStep({ envId, conn, onNext, onBack }: ApiStep) {
  const [account, setAccount] = useState(conn.accounts[0]?.id ?? "");
  const [picked, setPicked] = useState<Signal[]>([...SIGNALS]);
  const [name, setName] = useState("");
  const [sample, setSample] = useState("");
  const q = useOpQuery<DestinationsPage>("cloudflare_destinations.list", {
    env_id: envId,
    integration: conn.id,
    limit: 200,
  });
  const create = useOpMutation<Out<"cloudflare_destinations.create">>(
    "cloudflare_destinations.create",
  );
  const adopt = useOpMutation("cloudflare_destinations.adopt", {
    onSuccess: () => toast.success(t("cf.adopted")),
    onError: (e) => toast.error(e),
  });
  const here = (a: string | null | undefined) => !account || !a || a === account;
  const managed = (q.data?.destinations ?? []).filter((d) => here(d.account_id));
  const missing = picked.filter((s) => !managed.some((d) => d.signal === s));
  // Cloudflare has them, Ket does not manage them: only the kinds a Worker's traces and logs can use
  const others = (q.data?.unmanaged ?? []).filter((u) => u.signal && here(u.account_id));
  const inAccount = conn.accounts.length > 1 ? { account_id: account } : {};
  const share = Number(sample);
  const badShare = missing.length > 0 && sample.trim() !== "" && !(share >= 0 && share <= 100);
  const next = () =>
    missing.length === 0
      ? onNext()
      : create.mutate(
          {
            env_id: envId,
            integration: conn.id,
            signals: missing,
            ...inAccount,
            ...(name.trim() ? { name: name.trim() } : {}),
            ...(sample.trim() && share < 100 ? { sample_ratio: share / 100 } : {}),
          },
          { onSuccess: onNext },
        );
  return (
    <StepFrame
      onBack={onBack}
      busy={create.isPending}
      actions={
        <Button
          type="button"
          onClick={next}
          loading={create.isPending}
          disabled={!q.data || badShare}
        >
          {missing.length ? t("cf.create_destinations") : t("cf.next")}
        </Button>
      }
    >
      <AccountChoice conn={conn} value={account} onChange={setAccount} />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <ul className="flex flex-col rounded-xl border" aria-label={t("cf.destinations")}>
          {SIGNALS.map((s) => {
            const d = managed.find((x) => x.signal === s);
            return (
              <li
                key={s}
                className="flex min-h-12 items-center justify-between gap-3 px-3 not-last:border-b"
              >
                {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control */}
                <label className="flex min-w-0 items-center gap-2 text-body">
                  <Checkbox
                    checked={!!d || picked.includes(s)}
                    disabled={!!d || !q.data}
                    onCheckedChange={(on) =>
                      setPicked(SIGNALS.filter((x) => (x === s ? on : picked.includes(x))))
                    }
                  />
                  <span className="shrink-0">{t(`cf.signal_${s}`)}</span>
                  {d && (
                    <span className="truncate font-mono text-mono text-muted-foreground">
                      {d.name}
                    </span>
                  )}
                </label>
                {q.isPending ? <Skeleton className="h-4 w-24" /> : d && <Arrival destination={d} />}
              </li>
            );
          })}
        </ul>
      )}
      {others.length > 0 && (
        <section className="flex flex-col gap-2" aria-label={t("cf.unmanaged")}>
          <h3 className="font-medium text-body text-muted-foreground">{t("cf.unmanaged")}</h3>
          <ul className="flex flex-col rounded-xl border">
            {others.map((u) => (
              <li
                key={`${u.account_id}/${u.name}`}
                className="flex min-h-12 items-center justify-between gap-3 px-3 not-last:border-b"
              >
                <span className="flex min-w-0 flex-col">
                  <span className="truncate font-mono text-mono" title={u.name}>
                    {u.name}
                  </span>
                  <span className="text-meta text-muted-foreground">
                    {[
                      t(u.signal === "logs" ? "cf.signal_logs" : "cf.signal_traces"),
                      (u.workers?.length ?? 0) === 1
                        ? t("cf.workers_1")
                        : t("cf.workers_n", { n: formatNumber(u.workers?.length ?? 0) }),
                    ].join(" · ")}
                  </span>
                </span>
                <ConfirmButton
                  label={t("cf.adopt")}
                  ariaLabel={t("cf.adopt_name", { name: u.name ?? "" })}
                  title={t("cf.adopt_title", { name: u.name ?? "" })}
                  description={t("cf.adopt_body")}
                  variant="outline"
                  size="xs"
                  pending={adopt.isPending}
                  onConfirm={() =>
                    adopt.mutate({
                      env_id: envId,
                      integration: conn.id,
                      name: u.name,
                      account_id: u.account_id,
                    })
                  }
                />
              </li>
            ))}
          </ul>
        </section>
      )}
      {missing.length > 0 && (
        <OptionalFields>
          <OptionalField label={t("cf.name")} set={!!name}>
            <Field>
              <FieldLabel>{t("cf.name")}</FieldLabel>
              <Input
                value={name}
                maxLength={57}
                placeholder="ket-shop"
                onChange={(e) => setName(e.target.value)}
                className="max-w-64 font-mono"
              />
              <FieldDescription>
                {t("cf.name_hint", { name: name.trim() || "ket-shop" })}
              </FieldDescription>
            </Field>
          </OptionalField>
          <OptionalField label={t("cf.keep_share")} set={!!sample}>
            <Field>
              <FieldLabel>{t("cf.keep_share")}</FieldLabel>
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
                {t("cf.percent_of_traces")}
              </span>
            </Field>
          </OptionalField>
        </OptionalFields>
      )}
      {create.error && <ErrorFix error={create.error} />}
    </StepFrame>
  );
}

interface WorkerOptions {
  rate: string;
  persist: "keep" | "on" | "off";
  invocations: "keep" | "on" | "off";
  propagation: "keep" | "authenticated" | "accept";
}
const KEEP: WorkerOptions = {
  rate: "",
  persist: "keep",
  invocations: "keep",
  propagation: "keep",
};

/** Turn the export on for the picked Workers: choose, look at each change, apply. Also a dialog of its own. */
export function WorkersStep({
  org,
  envId,
  conn,
  onNext,
  onBack,
  initial = [],
  onEnabled,
}: ApiStep & { initial?: string[]; onEnabled: (keys: string[]) => void }) {
  const api = useApi();
  const qc = useQueryClient();
  const [search, setSearch] = useState("");
  const [picked, setPicked] = useState<string[]>(initial);
  const [options, setOptions] = useState<WorkerOptions>(KEEP);
  const [format, setFormat] = useState<Format>("toml");
  const [preview, setPreview] = useState<ExportResult[] | null>(null);
  const [results, setResults] = useState<ExportResult[] | null>(null);
  const q = useOpAll<WorkersPage>("cloudflare_workers.list", {
    org_id: org.id,
    id: conn.id,
    env_id: envId,
    limit: 200,
  });
  const all = (q.data?.workers ?? []).filter((w) => w.state !== "gone");
  const find = search.trim().toLowerCase();
  const shown = all.filter((w) => !find || w.script?.toLowerCase().includes(find));
  const open = shown.filter((w) => w.state !== "exporting");
  const [error, setError] = useState<unknown>(null);
  const [busy, setBusy] = useState(false);
  const several = conn.accounts.length > 1;
  const rate = Number(options.rate) / 100;
  const badRate = options.rate.trim() !== "" && !(rate >= 0 && rate <= 1);

  async function send(dry: boolean, keys: readonly string[]) {
    setBusy(true);
    setError(null);
    const rows: ExportResult[] = [];
    try {
      const workers = all.filter((w) => keys.includes(workerKey(w)));
      for (const account of new Set(workers.map((w) => w.account_id)))
        for (const group of chunks(
          workers.filter((w) => w.account_id === account),
          50,
        )) {
          const r = await api.op<Out<"cloudflare_workers.enable">>("cloudflare_workers.enable", {
            org_id: org.id,
            id: conn.id,
            env_id: envId,
            account_id: account,
            scripts: group.map((w) => w.script ?? ""),
            ...(options.rate.trim() ? { head_sampling_rate: rate } : {}),
            ...(options.persist === "keep" ? {} : { persist: options.persist === "on" }),
            ...(options.invocations === "keep"
              ? {}
              : { invocation_logs: options.invocations === "on" }),
            ...(options.propagation === "keep" ? {} : { propagation_policy: options.propagation }),
            ...(dry ? { dry_run: true } : {}),
          });
          rows.push(...(r.workers ?? []));
        }
      if (dry) setPreview(rows);
    } catch (e) {
      setError(e);
    } finally {
      // what went through before an error counts: the rows below say which
      if (!dry && rows.length) {
        const by = new Map((results ?? []).map((r) => [workerKey(r), r]));
        for (const r of rows) by.set(workerKey(r), r);
        setResults([...by.values()]);
        onEnabled(rows.filter((r) => r.ok).map(workerKey));
        void invalidateOp(qc, "cloudflare_workers.enable", { org_id: org.id });
      }
      setBusy(false);
    }
  }

  if (results) {
    const failed = results.filter((r) => !r.ok);
    return (
      <StepFrame
        onBack={() => {
          setResults(null);
          setPreview(null);
          setPicked([]);
        }}
        busy={busy}
        actions={
          <>
            {failed.length > 0 && (
              <Button
                type="button"
                variant="outline"
                loading={busy}
                onClick={() => send(false, failed.map(workerKey))}
              >
                {t("cf.retry_failed")}
              </Button>
            )}
            <Button type="button" onClick={onNext}>
              {t("cf.next")}
            </Button>
          </>
        }
      >
        <div className="flex flex-wrap items-center justify-between gap-2">
          <p className="min-w-0 flex-1 text-body text-muted-foreground">{t("cf.commit_lines")}</p>
          <FormatSwitch format={format} onChange={setFormat} />
        </div>
        <ul className="flex flex-col rounded-xl border">
          {results.map((r) => (
            <li key={workerKey(r)} className="flex flex-col gap-2 px-3 py-2 not-last:border-b">
              <WorkerLine conn={conn} r={r} several={several} done />
              {r.ok && (
                <Disclosure title={`wrangler.${format}`}>
                  <WranglerLines
                    script={r.script ?? ""}
                    text={format === "toml" ? r.wrangler_toml : r.wrangler_jsonc}
                  />
                </Disclosure>
              )}
            </li>
          ))}
        </ul>
        {!!error && <ErrorFix error={error} />}
      </StepFrame>
    );
  }

  if (preview) {
    const change = preview.filter((r) => r.ok && r.changed);
    return (
      <StepFrame
        onBack={() => setPreview(null)}
        busy={busy}
        actions={
          <Button
            type="button"
            loading={busy}
            onClick={() => (change.length ? send(false, change.map(workerKey)) : onNext())}
          >
            {change.length === 0
              ? t("cf.next")
              : change.length === 1
                ? t("cf.turn_on_1")
                : t("cf.turn_on_n", { n: formatNumber(change.length) })}
          </Button>
        }
      >
        <div className="flex justify-end">
          <FormatSwitch format={format} onChange={setFormat} />
        </div>
        <ul className="flex flex-col rounded-xl border">
          {preview.map((r) => (
            <li key={workerKey(r)} className="flex flex-col gap-2 px-3 py-2 not-last:border-b">
              <WorkerLine conn={conn} r={r} several={several} />
              <WranglerLines
                script={r.script ?? ""}
                diff={format === "toml" ? r.diff_toml : r.diff_jsonc}
              />
            </li>
          ))}
        </ul>
        {!!error && <ErrorFix error={error} />}
      </StepFrame>
    );
  }

  return (
    <StepFrame
      onBack={onBack}
      actions={
        <>
          <Button type="button" variant="outline" onClick={onNext}>
            {t("cf.skip")}
          </Button>
          <Button
            type="button"
            loading={busy}
            disabled={picked.length === 0 || badRate}
            onClick={() => send(true, picked)}
          >
            {t("cf.preview")}
          </Button>
        </>
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : q.isPending ? (
        <Skeleton className="h-72 w-full" />
      ) : all.length === 0 ? (
        <EmptyState title={t("cf.no_workers")} level={2} />
      ) : (
        <>
          <CheckList
            label={t("cf.workers")}
            search={all.length > 8 ? { value: search, onChange: setSearch } : undefined}
            rows={shown.map((w) => ({
              key: workerKey(w),
              label: w.script ?? "",
              hint: several ? accountLabel(conn, w.account_id) : undefined,
              fixed: w.state === "exporting" ? t("cf.state_exporting") : undefined,
            }))}
            all={open.map(workerKey)}
            picked={picked}
            onPicked={setPicked}
          />
          <WorkerOptionsForm options={options} onChange={setOptions} bad={badRate} />
        </>
      )}
      {!!error && <ErrorFix error={error} />}
    </StepFrame>
  );
}

function WorkerLine({
  conn,
  r,
  several,
  done,
}: {
  conn: Conn;
  r: ExportResult;
  several: boolean;
  done?: boolean;
}) {
  return (
    <div className="flex min-w-0 flex-col gap-1">
      <span className="flex min-h-6 min-w-0 items-center gap-2">
        {done && (
          <RunState run={r.ok ? { state: "done" } : { state: "failed", error: r.error ?? "" }} />
        )}
        <Middle title={r.script}>{r.script ?? ""}</Middle>
        {several && (
          <span className="ms-auto truncate text-meta text-muted-foreground">
            {accountLabel(conn, r.account_id)}
          </span>
        )}
        {r.ok && !r.changed && (
          <span className="shrink-0 text-meta text-muted-foreground">{t("cf.no_change")}</span>
        )}
      </span>
      {!r.ok && (
        <span className="break-words text-destructive-foreground text-meta">
          {r.error ?? t("cf.failed")}
        </span>
      )}
    </div>
  );
}

function WorkerOptionsForm({
  options: o,
  onChange,
  bad,
}: {
  options: WorkerOptions;
  onChange: (o: WorkerOptions) => void;
  bad: boolean;
}) {
  const onOff = [
    { value: "keep", label: t("cf.keep_as_is") },
    { value: "on", label: t("cf.on") },
    { value: "off", label: t("cf.off") },
  ];
  return (
    <OptionalFields>
      <OptionalField label={t("cf.sampling")} set={!!o.rate}>
        <Field>
          <FieldLabel>{t("cf.sampling")}</FieldLabel>
          <span className="flex items-center gap-2 text-body text-muted-foreground">
            <Input
              type="number"
              min={0}
              max={100}
              step="any"
              value={o.rate}
              aria-invalid={bad || undefined}
              placeholder={t("cf.keep_as_is")}
              onChange={(e) => onChange({ ...o, rate: e.target.value })}
              className="w-32"
            />
            {t("cf.percent_of_requests")}
          </span>
        </Field>
      </OptionalField>
      <OptionalField label={t("cf.persist")} set={o.persist !== "keep"}>
        <Field>
          <FieldLabel>{t("cf.persist")}</FieldLabel>
          <Choice
            label={t("cf.persist")}
            value={o.persist}
            options={onOff}
            onChange={(v) => onChange({ ...o, persist: v as WorkerOptions["persist"] })}
          />
          <FieldDescription>{t("cf.persist_hint")}</FieldDescription>
        </Field>
      </OptionalField>
      <OptionalField label={t("cf.invocation_logs")} set={o.invocations !== "keep"}>
        <Field>
          <FieldLabel>{t("cf.invocation_logs")}</FieldLabel>
          <Choice
            label={t("cf.invocation_logs")}
            value={o.invocations}
            options={onOff}
            onChange={(v) => onChange({ ...o, invocations: v as WorkerOptions["invocations"] })}
          />
        </Field>
      </OptionalField>
      <OptionalField label={t("cf.propagation")} set={o.propagation !== "keep"}>
        <Field>
          <FieldLabel>{t("cf.propagation")}</FieldLabel>
          <Choice
            label={t("cf.propagation")}
            value={o.propagation}
            options={[
              { value: "keep", label: t("cf.keep_as_is") },
              { value: "authenticated", label: t("cf.policy_authenticated") },
              { value: "accept", label: t("cf.policy_accept") },
            ]}
            onChange={(v) => onChange({ ...o, propagation: v as WorkerOptions["propagation"] })}
          />
        </Field>
      </OptionalField>
    </OptionalFields>
  );
}

export interface CheckRow {
  key: string;
  label: string;
  hint?: string;
  /** already so: shown checked, with these words */
  fixed?: string;
}

/** Checkboxes in a scrolling box, with "All" and a filter once the list is long. */
export function CheckList({
  label,
  rows,
  all,
  picked,
  onPicked,
  search,
  mono = true,
}: {
  label: string;
  rows: CheckRow[];
  /** the keys "All" checks (the shown ones that can be) */
  all: string[];
  picked: string[];
  onPicked: (keys: string[]) => void;
  search?: { value: string; onChange: (v: string) => void };
  mono?: boolean;
}) {
  const on = all.filter((k) => picked.includes(k)).length;
  return (
    <div className="flex flex-col gap-2">
      <div className="flex min-h-8 items-center justify-between gap-3">
        {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control */}
        <label className="flex items-center gap-2 ps-3 text-body">
          <Checkbox
            checked={all.length > 0 && on === all.length}
            indeterminate={on > 0 && on < all.length}
            disabled={all.length === 0}
            onCheckedChange={(v) =>
              onPicked(
                v ? [...new Set([...picked, ...all])] : picked.filter((k) => !all.includes(k)),
              )
            }
          />
          {picked.length === 0
            ? label
            : t("cf.selected_n", { label, n: formatNumber(picked.length) })}
        </label>
        {search && (
          <Input
            type="search"
            size="sm"
            aria-label={t("cf.search")}
            placeholder={t("cf.search")}
            value={search.value}
            onChange={(e) => search.onChange(e.target.value)}
            className="max-w-48"
          />
        )}
      </div>
      <ul
        aria-label={label}
        className="flex h-60 flex-col overflow-y-auto overscroll-contain rounded-xl border"
      >
        {rows.length === 0 && (
          <li className="m-auto text-body text-muted-foreground">{t("cf.no_match")}</li>
        )}
        {rows.map((r) => (
          <li key={r.key} className="border-b last:border-b-0">
            {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control */}
            <label className="flex min-h-9 min-w-0 items-center gap-2 px-3 text-body transition-colors duration-(--duration-fast) hover:bg-muted">
              <Checkbox
                checked={!!r.fixed || picked.includes(r.key)}
                disabled={!!r.fixed}
                onCheckedChange={(v) =>
                  onPicked(v ? [...picked, r.key] : picked.filter((k) => k !== r.key))
                }
              />
              {mono ? (
                <Middle title={r.label}>{r.label}</Middle>
              ) : (
                <span className="min-w-0 truncate" title={r.label}>
                  {r.label}
                </span>
              )}
              {(r.fixed || r.hint) && (
                <span className="ms-auto max-w-1/2 shrink-0 truncate text-meta text-muted-foreground">
                  {[r.fixed, r.hint].filter(Boolean).join(" · ")}
                </span>
              )}
            </label>
          </li>
        ))}
      </ul>
    </div>
  );
}

/** Which Workers Ket reads metrics of; those just turned on are checked. */
export function MetricsStep({
  org,
  envId,
  conn,
  enabled,
  onNext,
  onBack,
}: ApiStep & { enabled: string[] }) {
  const api = useApi();
  const qc = useQueryClient();
  const [search, setSearch] = useState("");
  const [picked, setPicked] = useState<string[] | null>(null);
  const scope = { org_id: org.id, id: conn.id };
  const workers = useOpAll<WorkersPage>("cloudflare_workers.list", {
    ...scope,
    env_id: envId,
    limit: 200,
  });
  const streams = useOpQuery<Streams>("cloudflare_metrics.streams", scope);
  const tracked = new Set((streams.data?.workers ?? []).map(workerKey));
  const all = (workers.data?.workers ?? []).filter((w: Worker) => w.state !== "gone");
  const { runs, run, busy } = useRuns(
    (picked ?? enabled).filter((k) => !tracked.has(k)),
    onNext,
  );
  const isDone = (k: string) => tracked.has(k) || runs[k]?.state === "done";
  const chosen = (picked ?? enabled).filter((k) => !isDone(k));
  const find = search.trim().toLowerCase();
  const shown = all.filter((w) => !find || w.script?.toLowerCase().includes(find));
  const failed = all.filter((w) => runs[workerKey(w)]?.state === "failed");

  async function track(keys: readonly string[]) {
    await run(keys, (key) => {
      const w = all.find((x) => workerKey(x) === key);
      return api.op("cloudflare_workers.track", {
        ...scope,
        env_id: envId,
        account_id: w?.account_id,
        script: w?.script ?? "",
      });
    });
    void invalidateOp(qc, "cloudflare_workers.track", { org_id: org.id });
  }
  const query = workers.isError ? workers : streams.isError ? streams : null;
  return (
    <StepFrame
      onBack={onBack}
      busy={busy}
      actions={
        <>
          <Button type="button" variant="outline" onClick={onNext} disabled={busy}>
            {t("cf.skip")}
          </Button>
          <Button
            type="button"
            loading={busy}
            disabled={chosen.length === 0}
            onClick={() => track(chosen)}
          >
            {t("cf.track")}
          </Button>
        </>
      }
    >
      {query && !(workers.data && streams.data) ? (
        <QueryError error={query.error} retry={() => query.refetch()} className="" />
      ) : workers.isPending || streams.isPending ? (
        <Skeleton className="h-72 w-full" />
      ) : all.length === 0 ? (
        <EmptyState title={t("cf.no_workers")} level={2} />
      ) : (
        <CheckList
          label={t("cf.workers")}
          search={all.length > 8 ? { value: search, onChange: setSearch } : undefined}
          rows={shown.map((w) => ({
            key: workerKey(w),
            label: w.script ?? "",
            hint: conn.accounts.length > 1 ? accountLabel(conn, w.account_id) : undefined,
            fixed: isDone(workerKey(w)) ? t("cf.tracked") : undefined,
          }))}
          all={shown.map(workerKey).filter((k) => !isDone(k))}
          picked={chosen}
          onPicked={setPicked}
        />
      )}
      {failed.map((w) => (
        <div key={workerKey(w)} className="flex flex-col gap-1">
          <span className="font-mono text-mono">{w.script}</span>
          <RunError run={runs[workerKey(w)]} onRetry={() => track([workerKey(w)])} />
        </div>
      ))}
    </StepFrame>
  );
}

/** What the connection now does for this environment, with the first delivery of each destination. */
export function FinishStep({ envId, conn, onNext, onBack }: ApiStep) {
  const first = useDestinations(envId);
  const ids = (first.data?.destinations ?? [])
    .filter((d) => d.integration_id === conn.id && d.mode === "api")
    .map((d) => d.id ?? "");
  const q = useDestinations(envId, { watch: ids });
  const rows = (q.data?.destinations ?? []).filter((d) => ids.includes(d.id ?? ""));
  const waiting = rows.some((d) => arrival(d) === "waiting");
  return (
    <StepFrame
      onBack={onBack}
      actions={
        <Button type="button" onClick={onNext} variant={waiting ? "outline" : "default"}>
          {t(waiting ? "cf.finish_later" : "cf.done")}
        </Button>
      }
    >
      {q.isPending ? (
        <Skeleton className="h-24 w-full" />
      ) : rows.length === 0 ? (
        <EmptyState title={t("cf.no_destinations")} level={2} />
      ) : (
        <section aria-label={t("cf.first_delivery")} className="flex flex-col rounded-xl border">
          {rows.map((d) => (
            <div
              key={d.id}
              className="flex min-h-12 items-center justify-between gap-3 px-3 not-last:border-b"
            >
              <span className="min-w-0 truncate font-mono text-mono">{d.name}</span>
              <Arrival destination={d} />
            </div>
          ))}
        </section>
      )}
      {waiting && <p className="text-meta text-muted-foreground">{t("cf.may_take_minutes")}</p>}
    </StepFrame>
  );
}
