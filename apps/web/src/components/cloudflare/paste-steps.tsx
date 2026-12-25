// The copy-and-paste way of the Cloudflare dialog (28 §8.2, #588): each destination as Cloudflare's form asks for it,
// top to bottom, then the Wrangler lines with the options that go in them. Both steps watch for the first delivery:
// Cloudflare sends a test the moment the destination is saved, so a wrong value shows here at once.
import { useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { ConfirmButton } from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { CodeBlock } from "@/components/ui/code-block";
import { CopyValue } from "@/components/ui/copy-value";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { arrival, type Destination, wranglerFor } from "@/lib/cloudflare";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { Arrival, type Format, FormatSwitch, type Guide, OutLink, useDestinations } from "./parts";
import { StepFrame, type StepProps } from "./step";

/** The destinations of `ids` in Cloudflare's order (traces, logs), asked again until each was reached. */
function useWatched(envId: string, ids: string[]) {
  const q = useDestinations(envId, { watch: ids });
  const rows = (q.data?.destinations ?? [])
    .filter((d) => ids.includes(d.id ?? ""))
    .sort((a, b) => (b.signal ?? "").localeCompare(a.signal ?? ""));
  return { q, rows };
}

export function PasteStep({
  envId,
  ids,
  headers,
  onHeader,
  onNext,
  onBack,
}: StepProps & {
  ids: string[];
  headers: Record<string, string>;
  onHeader: (id: string, header: string) => void;
}) {
  const { q, rows } = useWatched(envId, ids);
  const guide = useOpQuery<Guide>("cloudflare_destinations.guide", { env_id: envId });
  // the guide's last note is the one about deploying; the ones before it name what would stop the data
  const problems = (guide.data?.notes ?? []).slice(0, -1);
  return (
    <StepFrame
      onBack={onBack}
      actions={
        <>
          <OutLink href={guide.data?.dashboard_url}>{t("cf.open_cloudflare")}</OutLink>
          <Button type="button" onClick={onNext}>
            {t("cf.next")}
          </Button>
        </>
      }
    >
      {problems.length > 0 && <Notes notes={problems} />}
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : q.isPending ? (
        ids.map((id) => <Skeleton key={id} className="h-56 w-full" />)
      ) : (
        rows.map((d) => (
          <DestinationCard
            key={d.id}
            envId={envId}
            d={d}
            header={headers[d.id ?? ""]}
            onHeader={(h) => onHeader(d.id ?? "", h)}
          />
        ))
      )}
    </StepFrame>
  );
}

function Notes({ notes }: { notes: string[] }) {
  return (
    <Alert variant="warning">
      <AlertDescription>
        {notes.map((n) => (
          <p key={n} className="text-foreground">
            {n}
          </p>
        ))}
      </AlertDescription>
    </Alert>
  );
}

/** One destination, its fields in the order of Cloudflare's "Add destination" form. */
export function DestinationCard({
  envId,
  d,
  header,
  onHeader,
}: {
  envId: string;
  d: Destination;
  /** the header's value, known only right after the key was made */
  header: string | undefined;
  onHeader: (header: string) => void;
}) {
  const rotate = useOpMutation<Destination>("cloudflare_destinations.rotate_key", {
    onSuccess: (r) => {
      if (r.header) onHeader(r.header);
    },
    onError: (e) => toast.error(e),
  });
  const rows: [string, string][] = [
    [t("cf.f_name"), d.name ?? ""],
    [t("cf.f_type"), t(d.signal === "logs" ? "cf.f_type_logs" : "cf.f_type_traces")],
    [t("cf.f_endpoint"), d.endpoint ?? ""],
    [t("cf.f_header_name"), "Authorization"],
  ];
  return (
    <section
      aria-label={d.name}
      data-destination={d.signal}
      className="flex flex-col rounded-xl border"
    >
      <header className="flex min-h-10 items-center justify-between gap-3 border-b px-3">
        <h3 className="font-medium text-body">
          {t(d.signal === "logs" ? "cf.signal_logs" : "cf.signal_traces")}
        </h3>
        <Arrival destination={d} />
      </header>
      <dl className="grid gap-x-6 gap-y-2 p-3 text-body sm:grid-cols-[max-content_minmax(0,1fr)]">
        {rows.map(([k, v]) => (
          <div key={k} className="contents" data-copy-row>
            <dt className="text-muted-foreground max-sm:mt-1">{k}</dt>
            <dd className="min-w-0 [overflow-wrap:anywhere]">
              <CopyValue value={v} label={k} />
            </dd>
          </div>
        ))}
        <div className="contents" data-copy-row>
          <dt className="text-muted-foreground max-sm:mt-1">{t("cf.f_header_value")}</dt>
          <dd className="flex min-w-0 flex-col gap-1">
            {header ? (
              <>
                <span className="min-w-0 [overflow-wrap:anywhere]">
                  <CopyValue value={header} label={t("cf.f_header_value")} />
                </span>
                <span className="text-meta text-warning-foreground">{t("cf.shown_once")}</span>
              </>
            ) : (
              <span className="flex min-h-7 flex-wrap items-center gap-x-3 gap-y-1">
                <span className="font-mono text-mono text-muted-foreground">
                  Bearer {d.key_prefix ?? "ket_sk_"}…
                </span>
                <ConfirmButton
                  label={t("cf.new_key")}
                  ariaLabel={t("cf.new_key_of", { name: d.name ?? "" })}
                  title={t("cf.new_key_title", { name: d.name ?? "" })}
                  description={t("cf.new_key_body")}
                  size="xs"
                  variant="outline"
                  pending={rotate.isPending}
                  onConfirm={() => rotate.mutate({ env_id: envId, id: d.id })}
                />
              </span>
            )}
          </dd>
        </div>
      </dl>
    </section>
  );
}

export function WireStep({ envId, ids, onNext, onBack }: StepProps & { ids: string[] }) {
  const { rows } = useWatched(envId, ids);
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
      <section aria-label={t("cf.first_delivery")} className="flex flex-col rounded-xl border">
        {rows.map((d) => (
          <div
            key={d.id}
            className="flex min-h-10 items-center justify-between gap-3 px-3 not-last:border-b"
          >
            <span className="min-w-0 truncate font-mono text-mono">{d.name}</span>
            <Arrival destination={d} />
          </div>
        ))}
      </section>
      <WranglerConfig envId={envId} destinations={rows} />
    </StepFrame>
  );
}

/** The `[observability]` lines of these destinations, with the options that live in them. */
export function WranglerConfig({
  envId,
  destinations,
}: {
  envId: string;
  destinations: Destination[];
}) {
  const [format, setFormat] = useState<Format>("toml");
  const [persist, setPersist] = useState(false);
  const [invocations, setInvocations] = useState(true);
  const [rate, setRate] = useState("100");
  const share = Number(rate) / 100;
  const valid = rate.trim() !== "" && share >= 0 && share <= 1;
  const logs = destinations.some((d) => d.signal === "logs");
  const guide = useOpQuery<Guide>(
    "cloudflare_destinations.guide",
    {
      env_id: envId,
      ...(destinations.length === 1 ? { id: destinations[0].id } : {}),
      ...(persist ? { persist } : {}),
      ...(invocations ? {} : { invocation_logs: false }),
      ...(valid && share !== 1 ? { head_sampling_rate: share } : {}),
    },
    { enabled: destinations.length > 0, placeholderData: (old) => old },
  );
  const text = guide.data ? wranglerFor(guide.data, format, destinations) : null;
  return (
    <div className="flex flex-col gap-3">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <FormatSwitch format={format} onChange={setFormat} />
        <span className="text-meta text-muted-foreground">{t("cf.wrangler_hint")}</span>
      </div>
      {guide.isError && !text ? (
        <ErrorFix error={guide.error} />
      ) : text === null ? (
        <Skeleton className="h-56 w-full" />
      ) : (
        <CodeBlock label={`wrangler.${format}`} text={text} />
      )}
      <div className="flex flex-col gap-3">
        <Field>
          <FieldLabel>{t("cf.sampling")}</FieldLabel>
          <span className="flex items-center gap-2 text-body text-muted-foreground">
            <Input
              type="number"
              min={0}
              max={100}
              step="any"
              value={rate}
              aria-invalid={!valid || undefined}
              onChange={(e) => setRate(e.target.value)}
              className="w-24"
            />
            {t("cf.percent_of_requests")}
          </span>
        </Field>
        {logs && (
          // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control
          <label className="flex items-center gap-2 text-body">
            <Checkbox checked={invocations} onCheckedChange={(v) => setInvocations(v === true)} />
            {t("cf.invocation_logs")}
          </label>
        )}
        <Field>
          {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control */}
          <label className="flex items-center gap-2 text-body">
            <Checkbox checked={persist} onCheckedChange={(v) => setPersist(v === true)} />
            {t("cf.persist")}
          </label>
          <FieldDescription>
            {t("cf.persist_hint")}{" "}
            {guide.data?.pricing_url && (
              <a
                href={guide.data.pricing_url}
                target="_blank"
                rel="noreferrer noopener"
                className="underline underline-offset-2"
              >
                {t("cf.pricing")}
              </a>
            )}
          </FieldDescription>
        </Field>
      </div>
    </div>
  );
}
