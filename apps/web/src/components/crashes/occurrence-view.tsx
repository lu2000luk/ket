// One crash occurrence (08 §2.5 `/issues/$issueId/occurrences/$crashId` and `/crashes/$crashId`), Sentry-like:
// <OccurrenceMain> stacks the sections of `crashes.get`'s normalized event (exception chain and threads with
// on-demand symbolication, breadcrumbs, "Before the crash" and "Flags at crash time" from `crashes.context`,
// attachments with signed downloads, contexts, tags, request, extra, debug images, raw JSON) and
// <OccurrenceFacts> is the sidebar of facts (release, user, device, SDK, session…). <OccurrenceMeta> is the badge
// line under the title.
import { useMutation } from "@tanstack/react-query";
import { Link, useParams } from "@tanstack/react-router";
import { ChevronDown, Copy, Download, Paperclip, Sparkles } from "lucide-react";
import { type ReactNode, useState } from "react";
import { StackTrace } from "@/components/crashes/stack-trace";
import { Ago, type Fact, Facts, Mono } from "@/components/detail";
import { Panel, Section } from "@/components/page";
import { ListSkeleton, QueryError } from "@/components/states";
import { StatusBadge, type Tone, toneFromVariant } from "@/components/status-badge";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { JsonInspector } from "@/components/ui/json-inspector";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi, useOpQuery } from "@/lib/api";
import {
  type Attachment,
  type Breadcrumb,
  type CrashContextData,
  type CrashPayload,
  crumbTime,
  exceptionChain,
  formatBytes,
  levelVariant,
  type OccurrenceDetail,
} from "@/lib/crashes";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const levelTone = (level: string | null | undefined): Tone =>
  toneFromVariant(levelVariant(level ?? ""));

/** Level, handled, platform and time: the line under an occurrence's title. */
export function OccurrenceMeta({ c }: { c: OccurrenceDetail }) {
  return (
    <>
      <StatusBadge tone={levelTone(c.level)} label={c.level} />
      <StatusBadge
        tone={c.handled ? "neutral" : "error"}
        label={c.handled ? t("crashes.handled") : t("crashes.unhandled")}
      />
      {c.platform && <span>{c.platform}</span>}
      <Ago iso={c.ts} />
    </>
  );
}

export function OccurrenceMain({
  c,
  envId,
  projectId,
  feedback,
}: {
  c: OccurrenceDetail;
  envId: string;
  projectId: string;
  /** the crash's feedback list (crash page) */
  feedback?: ReactNode;
}) {
  const p = c.payload ?? {};
  const attachments = p.attachments ?? [];
  const crumbs = p.breadcrumbs ?? [];
  return (
    <>
      <Stacks p={p} projectId={projectId} />
      <Section
        title={t("crashes.breadcrumbs")}
        description={
          crumbs.length > 0 ? t("crashes.breadcrumbs_n", { n: formatNumber(crumbs.length) }) : null
        }
      >
        <Breadcrumbs items={crumbs} />
      </Section>
      <CrashContextSections envId={envId} id={c.id} />
      {attachments.length > 0 && (
        <Section
          title={t("crashes.attachments")}
          description={t("crashes.attachments_n", { n: formatNumber(attachments.length) })}
        >
          <Attachments items={attachments} envId={envId} crashId={c.id} />
        </Section>
      )}
      <Section title={t("crashes.context")}>
        <Context p={p} />
      </Section>
      {feedback && <Section title={t("fb.title")}>{feedback}</Section>}
      <Raw p={p} />
    </>
  );
}

/** The occurrence's facts for the sidebar; `compact` drops what an issue page already shows. */
export function occurrenceFacts(
  c: OccurrenceDetail,
  params: Record<string, string>,
  compact = false,
): Fact[] {
  const p = c.payload ?? {};
  const issueId = c.issue_id ?? p.issue_id;
  const user = c.distinct_id ? (
    <span className="flex min-w-0 items-center gap-2">
      <Mono>{c.distinct_id}</Mono>
      {c.identity_verified && <StatusBadge tone="success" label={t("crashes.verified")} />}
    </span>
  ) : (
    <span className="text-muted-foreground">{t("crashes.hidden")}</span>
  );
  return [
    [
      t("crashes.issue"),
      !compact && issueId && params.org ? (
        <Link
          key="issue"
          to="/$org/$project/$env/issues/$issueId"
          params={{ org: params.org, project: params.project, env: params.env, issueId }}
          className="text-mono underline-offset-2 hover:underline"
        >
          {issueId}
        </Link>
      ) : null,
    ],
    [t("crashes.release"), c.release && <Mono>{c.release}</Mono>],
    [t("crashes.dist"), p.dist],
    [t("crashes.user"), user],
    [t("crashes.os"), [c.os, c.os_version].filter(Boolean).join(" ")],
    [t("crashes.device"), c.device_model],
    [t("crashes.sdk"), [p.sdk?.name, p.sdk?.version].filter(Boolean).join(" ")],
    [t("crashes.session"), p.session_id && <Mono>{String(p.session_id)}</Mono>],
    [t("crashes.transaction"), p.transaction && <Mono>{p.transaction}</Mono>],
    [
      t("otel.trace_link"),
      c.trace_id && params.org ? (
        <Link
          key="trace"
          to="/$org/$project/$env/traces/$traceId"
          params={{
            org: params.org,
            project: params.project,
            env: params.env,
            traceId: c.trace_id,
          }}
          className="font-mono text-mono underline-offset-2 hover:underline"
        >
          {c.trace_id}
        </Link>
      ) : null,
    ],
    [t("crashes.ai_conversation"), p.ai?.conversation_id && <Mono>{p.ai.conversation_id}</Mono>],
    [t("crashes.received"), formatDateTime(c.received_at)],
    [
      t("crashes.fingerprint"),
      p.fingerprint?.length ? <Mono key="fp">{p.fingerprint.join(", ")}</Mono> : null,
    ],
    [t("crashes.event_id"), !compact && <Mono>{c.id}</Mono>],
  ];
}

export function OccurrenceFacts({ c, compact }: { c: OccurrenceDetail; compact?: boolean }) {
  const params = useParams({ strict: false }) as Record<string, string>;
  return <Facts label={t("crashes.event_facts")} rows={occurrenceFacts(c, params, compact)} />;
}

/** A two-column key/value table; empty values are left out. */
export function KV({ label, rows }: { label: string; rows: [string, ReactNode][] }) {
  const shown = rows.filter(([, v]) => v !== "" && v != null);
  if (shown.length === 0) return null;
  return (
    <Table aria-label={label} className="table-fixed">
      <TableBody>
        {shown.map(([k, v]) => (
          <TableRow key={k}>
            <TableHead
              scope="row"
              className="h-auto w-40 py-1.5 align-top font-normal text-meta text-muted-foreground"
            >
              {k}
            </TableHead>
            <TableCell className="h-auto whitespace-normal py-1.5 text-mono leading-normal [overflow-wrap:anywhere]">
              {v}
            </TableCell>
          </TableRow>
        ))}
      </TableBody>
    </Table>
  );
}

const scalar = (v: unknown): ReactNode =>
  v == null ? null : typeof v === "object" ? (
    <JsonInspector value={v} label={t("crashes.context")} framed={false} />
  ) : (
    String(v)
  );

type SymbolicateResult = {
  status: "none" | "ok" | "partial" | "missing" | "failed";
  event: CrashPayload;
};

function Stacks({ p, projectId }: { p: CrashPayload; projectId: string }) {
  const api = useApi();
  // not useOpMutation: a dry run stores nothing, so no crash query needs a refetch
  const sym = useMutation({
    mutationFn: () =>
      api.op<SymbolicateResult>("crashes.symbolicate", { project_id: projectId, event: p }),
    onError: (e) => toast.error(e),
  });
  const shown = sym.data?.event ?? p;
  const chain = exceptionChain(shown);
  const threads = shown.threads ?? [];
  const empty = chain.length === 0 && threads.length === 0;
  return (
    <Section
      title={t("crashes.stack")}
      description={
        empty ? undefined : (
          <span aria-live="polite">
            {sym.data
              ? t(`crashes.sym_${sym.data.status}` as "crashes.sym_ok")
              : t("crashes.sym_help")}
          </span>
        )
      }
      actions={
        !empty && (
          <Button variant="outline" size="sm" loading={sym.isPending} onClick={() => sym.mutate()}>
            <Sparkles aria-hidden />
            {t("crashes.symbolicate")}
          </Button>
        )
      }
    >
      {empty ? (
        <p className="text-body text-muted-foreground">{t("crashes.no_stack")}</p>
      ) : (
        <div className="flex flex-col gap-6">
          {chain.map((e, i) => {
            const name = [e.type, e.value].filter(Boolean).join(": ") || t("crashes.no_message");
            return (
              // the chain is positional (outermost first)
              // biome-ignore lint/suspicious/noArrayIndexKey: see above
              <div key={i} className="flex min-w-0 flex-col gap-2">
                {i > 0 && (
                  <p className="text-meta text-muted-foreground">{t("crashes.caused_by")}</p>
                )}
                <h3 className="flex min-w-0 flex-wrap items-baseline gap-x-2 gap-y-1 break-words text-body">
                  <span className="font-semibold">{name}</span>
                  {e.mechanism?.type && (
                    <span className="text-meta text-muted-foreground">
                      {t("crashes.mechanism", { type: e.mechanism.type })}
                    </span>
                  )}
                </h3>
                <StackTrace stack={e.stacktrace} label={name} />
              </div>
            );
          })}
          {threads.length > 0 && (
            <section className="flex flex-col gap-4" aria-label={t("crashes.threads")}>
              <h3 className="font-semibold text-body">{t("crashes.threads")}</h3>
              {threads.map((th, i) => {
                const name = th.name || `#${th.id ?? i}`;
                return (
                  // biome-ignore lint/suspicious/noArrayIndexKey: thread ids may be missing
                  <div key={i} className="flex min-w-0 flex-col gap-2">
                    <h4 className="flex items-center gap-2 text-mono">
                      {name}
                      {th.crashed && <StatusBadge tone="error" label={t("crashes.crashed")} />}
                    </h4>
                    <StackTrace stack={th.stacktrace} label={name} />
                  </div>
                );
              })}
            </section>
          )}
        </div>
      )}
    </Section>
  );
}

const CRUMB_DOT: Record<string, string> = {
  fatal: "bg-destructive",
  error: "bg-destructive",
  warning: "bg-warning",
  info: "bg-info",
};

/** The breadcrumb log: mono 12, a level dot plus the level word, newest last like the SDK sent them. */
function Breadcrumbs({ items }: { items: Breadcrumb[] }) {
  if (items.length === 0)
    return <p className="text-body text-muted-foreground">{t("crashes.breadcrumbs_none")}</p>;
  return (
    <div className="max-h-[28rem] overflow-auto rounded-xl border bg-card">
      <Table aria-label={t("crashes.breadcrumbs")} className="text-mono">
        <TableHeader className="sticky top-0 z-10 bg-muted">
          <TableRow>
            <TableHead className="h-8 w-28 text-micro">{t("crashes.time")}</TableHead>
            <TableHead className="h-8 w-36 text-micro">{t("crashes.category")}</TableHead>
            <TableHead className="h-8 text-micro">{t("crashes.message")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {items.map((b, i) => (
            // biome-ignore lint/suspicious/noArrayIndexKey: breadcrumbs are an ordered log without ids
            <TableRow key={i} className="align-top">
              <TableCell className="whitespace-nowrap py-1.5 text-muted-foreground tabular-nums">
                <CrumbTime ts={b.ts} />
              </TableCell>
              <TableCell className="py-1.5">
                <span className="flex items-center gap-1.5">
                  <span
                    aria-hidden
                    className={cn(
                      "size-1.5 shrink-0 rounded-full",
                      CRUMB_DOT[b.level ?? ""] ?? "bg-gray-600",
                    )}
                  />
                  <span className="truncate">{b.category || b.type || "—"}</span>
                </span>
                {b.level && b.level !== "info" && (
                  <span className="ms-3 text-muted-foreground">{b.level}</span>
                )}
              </TableCell>
              <TableCell className="whitespace-normal py-1.5">
                {b.message && <span className="break-words">{b.message}</span>}
                {b.data != null && (
                  <span className="block">
                    {typeof b.data === "object" ? (
                      <JsonInspector
                        value={b.data}
                        label={t("crashes.breadcrumbs")}
                        framed={false}
                      />
                    ) : (
                      String(b.data)
                    )}
                  </span>
                )}
              </TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
    </div>
  );
}

function CrumbTime({ ts }: { ts: Breadcrumb["ts"] }) {
  const v = crumbTime(ts);
  return v ? (
    <time dateTime={v.iso} title={v.iso}>
      {v.text}
    </time>
  ) : null;
}

/** "Before the crash" and "Flags at crash time" from one `crashes.context` query. */
function CrashContextSections({ envId, id }: { envId: string; id: string }) {
  const q = useOpQuery<CrashContextData>("crashes.context", { env_id: envId, id });
  const body = (part: "before" | "flags") =>
    q.isPending ? (
      <ListSkeleton rows={3} />
    ) : q.isError ? (
      <QueryError error={q.error} retry={() => q.refetch()} className="" />
    ) : part === "before" ? (
      <BeforeCrash ctx={q.data} />
    ) : (
      <FlagsAtCrash ctx={q.data} />
    );
  return (
    <>
      <Section title={t("crashes.before")} description={t("crashes.before_help")}>
        {body("before")}
      </Section>
      <Section title={t("crashes.flags")}>{body("flags")}</Section>
    </>
  );
}

function BeforeCrash({ ctx }: { ctx: CrashContextData }) {
  const events = ctx.events_before ?? [];
  const ai = ctx.ai;
  return (
    <div className="flex flex-col gap-4">
      {events.length === 0 ? (
        <p className="text-body text-muted-foreground">{t("crashes.before_none")}</p>
      ) : (
        <Panel className="overflow-hidden">
          <Table aria-label={t("crashes.before")}>
            <TableHeader className="bg-muted">
              <TableRow>
                <TableHead className="h-8 w-28 text-micro">{t("crashes.time")}</TableHead>
                <TableHead className="h-8 text-micro">{t("crashes.event")}</TableHead>
                <TableHead className="h-8 text-micro">{t("crashes.pathname")}</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {events.map((e) => (
                <TableRow key={e.uuid}>
                  <TableCell className="whitespace-nowrap text-muted-foreground tabular-nums">
                    <time dateTime={e.ts} title={formatDateTime(e.ts)}>
                      {crumbTime(Date.parse(e.ts))?.text ?? formatDateTime(e.ts)}
                    </time>
                  </TableCell>
                  <TableCell className="text-mono">{e.event}</TableCell>
                  <TableCell className="max-w-md truncate text-mono text-muted-foreground">
                    {e.pathname}
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        </Panel>
      )}
      {(ai?.conversation_id || ai?.preceding_request) && (
        <div className="flex flex-col gap-2">
          <h3 className="font-semibold text-body">{t("crashes.ai_context")}</h3>
          <Facts
            label={t("crashes.ai_context")}
            rows={[
              [
                t("crashes.ai_conversation"),
                ai.conversation_id && <Mono>{ai.conversation_id}</Mono>,
              ],
              [t("crashes.ai_message"), ai.message_id && <Mono>{ai.message_id}</Mono>],
              [
                t("crashes.ai_request"),
                ai.preceding_request?.id && <Mono>{ai.preceding_request.id}</Mono>,
              ],
              [
                t("crashes.time"),
                ai.preceding_request?.ts ? formatDateTime(ai.preceding_request.ts) : null,
              ],
            ]}
          />
        </div>
      )}
    </div>
  );
}

function FlagsAtCrash({ ctx }: { ctx: CrashContextData }) {
  const params = useParams({ strict: false }) as Record<string, string>;
  const flags = ctx.flags ?? [];
  if (flags.length === 0)
    return <p className="text-body text-muted-foreground">{t("crashes.flags_none")}</p>;
  return (
    <Panel className="overflow-hidden">
      <Table aria-label={t("crashes.flags")}>
        <TableHeader className="bg-muted">
          <TableRow>
            <TableHead className="h-8 text-micro">{t("crashes.flag")}</TableHead>
            <TableHead className="h-8 text-micro">{t("crashes.variant")}</TableHead>
            <TableHead className="h-8 text-micro">{t("crashes.flag_source")}</TableHead>
            <TableHead className="h-8 text-end text-micro">{t("crashes.flag_version")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {flags.map((f) => (
            <TableRow key={f.key}>
              <TableCell className="max-w-72">
                <span className="flex min-w-0 flex-col">
                  {f.flag_id && params.org ? (
                    <Link
                      to="/$org/$project/$env/flags/$flagKey"
                      params={{
                        org: params.org,
                        project: params.project,
                        env: params.env,
                        flagKey: f.key,
                      }}
                      className="truncate text-mono underline-offset-2 hover:underline"
                    >
                      {f.key}
                    </Link>
                  ) : (
                    <span className="truncate text-mono">{f.key}</span>
                  )}
                  {f.name && (
                    <span className="truncate text-meta text-muted-foreground">{f.name}</span>
                  )}
                </span>
              </TableCell>
              <TableCell className="text-mono">
                {f.variant ?? "—"}
                {f.exposed_variant && f.exposed_variant !== f.variant && (
                  <span className="ms-2 text-muted-foreground">
                    {t("crashes.flag_exposed", { v: f.exposed_variant })}
                  </span>
                )}
              </TableCell>
              <TableCell className="text-muted-foreground">
                {t(
                  `crashes.flag_source_${f.source.replace("+", "_")}` as "crashes.flag_source_sdk",
                )}
              </TableCell>
              <TableCell className="text-end tabular-nums">
                {f.version != null &&
                  f.current_version != null &&
                  f.current_version !== f.version && (
                    <StatusBadge
                      tone="warning"
                      className="me-2"
                      label={t("crashes.flag_changed", { v: f.current_version })}
                    />
                  )}
                {f.version ?? "—"}
              </TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
    </Panel>
  );
}

function ContextPanel({ title: heading, children }: { title: string; children: ReactNode }) {
  return (
    // min-w-0: a long unbreakable value must not widen its grid column
    <Panel className="flex min-w-0 flex-col">
      <h3 className="border-b px-4 py-2.5 font-semibold text-body">{heading}</h3>
      <div className="px-2 py-1">{children}</div>
    </Panel>
  );
}

const IMAGE_KEYS = ["type", "code_file", "debug_id", "image_addr", "image_size", "arch"];

function Context({ p }: { p: CrashPayload }) {
  const contexts = Object.entries(p.contexts ?? {}).filter(([, v]) => v && Object.keys(v).length);
  const tags = Object.entries(p.tags ?? {});
  const headers = Object.entries(p.request?.headers ?? {});
  const images = p.debug_meta?.images ?? [];
  const extra = p.extra && Object.keys(p.extra).length ? p.extra : null;
  const request = p.request && (p.request.url || p.request.method);
  if (!contexts.length && !tags.length && !request && !extra && !images.length)
    return <p className="text-body text-muted-foreground">{t("crashes.contexts_none")}</p>;
  return (
    <div className="grid grid-cols-1 gap-4 xl:grid-cols-2">
      {tags.length > 0 && (
        <ContextPanel title={t("crashes.tags")}>
          <KV label={t("crashes.tags")} rows={tags} />
        </ContextPanel>
      )}
      {contexts.map(([name, v]) => (
        <ContextPanel key={name} title={name}>
          <KV label={name} rows={Object.entries(v ?? {}).map(([k, x]) => [k, scalar(x)])} />
        </ContextPanel>
      ))}
      {request && (
        <ContextPanel title={t("crashes.request")}>
          <KV
            label={t("crashes.request")}
            rows={[
              ["method", p.request?.method],
              ["url", p.request?.url],
              ...headers.map(([k, v]): [string, ReactNode] => [k, v]),
            ]}
          />
        </ContextPanel>
      )}
      {extra && (
        <ContextPanel title={t("crashes.extra")}>
          <JsonInspector
            value={extra}
            label={t("crashes.extra")}
            framed={false}
            expandDepth={1}
            className="flex px-1 py-1.5"
          />
        </ContextPanel>
      )}
      {images.length > 0 && (
        <div className="min-w-0 xl:col-span-2">
          <ContextPanel title={t("crashes.debug_images")}>
            <div className="overflow-x-auto">
              <Table aria-label={t("crashes.debug_images")}>
                <TableHeader>
                  <TableRow>
                    {IMAGE_KEYS.map((k) => (
                      <TableHead key={k} className="h-8 text-micro">
                        {k}
                      </TableHead>
                    ))}
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {images.map((img, i) => (
                    // biome-ignore lint/suspicious/noArrayIndexKey: images are positional
                    <TableRow key={i}>
                      {IMAGE_KEYS.map((k) => (
                        <TableCell key={k} className="break-all text-mono">
                          {scalar(img[k])}
                        </TableCell>
                      ))}
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            </div>
          </ContextPanel>
        </div>
      )}
    </div>
  );
}

type AttachmentLink = { id: string; url: string; expires_at: string };

function Attachments({
  items,
  envId,
  crashId,
}: {
  items: Attachment[];
  envId: string;
  crashId: string;
}) {
  const api = useApi();
  const [links, setLinks] = useState<Record<string, AttachmentLink>>({});
  // a link is a sensitive read (audited) that changes nothing: no invalidation
  const get = useMutation({
    mutationFn: (id: string) =>
      api.op<AttachmentLink>("attachments.get", { env_id: envId, crash_id: crashId, id }),
    onSuccess: (l) => setLinks((m) => ({ ...m, [l.id]: l })),
    onError: (e) => toast.error(e),
  });
  const pending = items.some((a) => !a.stored);
  return (
    <div className="flex flex-col gap-3">
      {pending && (
        <Alert variant="info">
          <AlertDescription>{t("crashes.attachments_pending")}</AlertDescription>
        </Alert>
      )}
      <Panel className="overflow-hidden">
        <Table aria-label={t("crashes.attachments")}>
          <TableHeader className="bg-muted">
            <TableRow>
              <TableHead className="h-8 text-micro">{t("crashes.name")}</TableHead>
              <TableHead className="h-8 text-micro">{t("crashes.attachment_type")}</TableHead>
              <TableHead className="h-8 text-micro">{t("crashes.content_type")}</TableHead>
              <TableHead className="h-8 text-end text-micro">{t("crashes.size")}</TableHead>
              <TableHead className="h-8">
                <span className="sr-only">{t("crashes.download")}</span>
              </TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {items.map((a) => {
              const link = links[a.id];
              return (
                <TableRow key={a.id}>
                  <TableCell className="max-w-60">
                    <span className="flex min-w-0 items-center gap-2">
                      <Paperclip aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />
                      <Mono>{a.name || a.id}</Mono>
                    </span>
                  </TableCell>
                  <TableCell className="text-muted-foreground">{a.attachment_type}</TableCell>
                  <TableCell className="text-mono text-muted-foreground">
                    {a.content_type}
                  </TableCell>
                  <TableCell className="text-end tabular-nums">{formatBytes(a.size)}</TableCell>
                  <TableCell className="text-end">
                    {!a.stored ? (
                      <StatusBadge tone="warning" label={t("crashes.attachment_pending")} />
                    ) : link ? (
                      <a
                        href={link.url}
                        download={a.name || undefined}
                        rel="noopener"
                        className="inline-flex items-center gap-1 rounded-sm text-body underline-offset-2 outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
                      >
                        <Download aria-hidden className="size-4" />
                        {t("crashes.download_ready", { name: a.name || a.id })}
                      </a>
                    ) : (
                      <Button
                        variant="ghost"
                        size="sm"
                        loading={get.isPending && get.variables === a.id}
                        onClick={() => get.mutate(a.id)}
                        aria-label={t("crashes.download_named", { name: a.name || a.id })}
                      >
                        <Download aria-hidden />
                        {t("crashes.download")}
                      </Button>
                    )}
                  </TableCell>
                </TableRow>
              );
            })}
          </TableBody>
        </Table>
      </Panel>
      {Object.keys(links).length > 0 && (
        <p className="text-meta text-muted-foreground">{t("crashes.download_expiry")}</p>
      )}
    </div>
  );
}

/** The raw event, collapsed until asked for (it is long and rarely the first thing read). */
function Raw({ p }: { p: CrashPayload }) {
  const [open, setOpen] = useState(false);
  const json = JSON.stringify(p, null, 2);
  // the Clipboard API exists only on secure origins; plain-http installs select the text by hand
  const canCopy = typeof navigator !== "undefined" && !!navigator.clipboard?.writeText;
  async function copy() {
    try {
      await navigator.clipboard.writeText(json);
      toast.success(t("crashes.copied"));
    } catch (e) {
      toast.error(e);
    }
  }
  return (
    <Section
      title={t("crashes.raw")}
      actions={
        <>
          {open && canCopy && (
            <Button variant="ghost" size="sm" onClick={() => void copy()}>
              <Copy aria-hidden />
              {t("crashes.copy_json")}
            </Button>
          )}
          <Button variant="outline" size="sm" aria-expanded={open} onClick={() => setOpen(!open)}>
            <ChevronDown aria-hidden className={cn(open && "rotate-180")} />
            {open ? t("crashes.raw_hide") : t("crashes.raw_show")}
          </Button>
        </>
      }
    >
      {open && (
        <section
          className="max-h-[60vh] overflow-auto rounded-xl border bg-muted/60 p-3"
          aria-label={t("crashes.raw_json")}
          // biome-ignore lint/a11y/noNoninteractiveTabindex: a scrollable region must be reachable by keyboard
          tabIndex={0}
        >
          <JsonInspector value={p} label={t("crashes.raw_json")} framed={false} expandDepth={1} />
        </section>
      )}
    </Section>
  );
}
