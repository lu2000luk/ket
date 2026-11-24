// One crash occurrence (08 §2.5 `/issues/$issueId/occurrences/$crashId` and `/crashes/$crashId`): `crashes.get`'s
// normalized event (exception chain, threads, breadcrumbs, contexts, tags, request, extra, debug images,
// attachments, raw JSON) plus `crashes.context` (06 §2.8: "Before the crash", "Flags at crash time", AI links),
// attachment downloads (`attachments.get`) and on-demand symbolication against the project's debug artifacts
// (`crashes.symbolicate`, nothing stored).
import { useMutation } from "@tanstack/react-query";
import { Link, useParams } from "@tanstack/react-router";
import { Copy, Download, Sparkles } from "lucide-react";
import { type ReactNode, useState } from "react";
import { StackTrace } from "@/components/crashes/stack-trace";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { QueryError } from "@/components/states";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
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
  title,
} from "@/lib/crashes";
import { formatDateTime, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

export function OccurrenceView({
  c,
  envId,
  projectId,
  heading = "h1",
  actions,
  feedback,
}: {
  c: OccurrenceDetail;
  envId: string;
  projectId: string;
  /** h2 when the view sits inside an issue page */
  heading?: "h1" | "h2";
  actions?: ReactNode;
  /** a Feedback tab (the crash page's feedback list) */
  feedback?: ReactNode;
}) {
  const p = c.payload ?? {};
  const attachments = p.attachments ?? [];
  const H = heading;
  return (
    <div className="flex flex-col gap-4">
      <header className="flex flex-col gap-2">
        <H
          className={
            H === "h1" ? "break-words font-semibold text-2xl" : "break-words font-medium text-lg"
          }
        >
          {title(c)}
        </H>
        <div className="flex flex-wrap items-center gap-2">
          <Badge variant={levelVariant(c.level)}>{c.level}</Badge>
          <Badge variant={c.handled ? "secondary" : "destructive"}>
            {c.handled ? t("crashes.handled") : t("crashes.unhandled")}
          </Badge>
          {c.platform && <Badge variant="outline">{c.platform}</Badge>}
          <span className="text-muted-foreground text-sm">
            <time dateTime={c.ts}>{formatDateTime(c.ts)}</time>
          </span>
          <div className="ms-auto flex flex-wrap gap-2">
            {actions}
            <OpenInScratchpad kind="crash" id={c.id} />
            {p.session_id && (
              <OpenInScratchpad
                kind="session"
                id={String(p.session_id)}
                label={t("scratch.open_session_in")}
              />
            )}
          </div>
        </div>
      </header>
      <Summary c={c} p={p} />
      <Tabs defaultValue="stack">
        <TabsList className="max-w-full overflow-x-auto">
          <TabsTab value="stack">{t("crashes.stack")}</TabsTab>
          <TabsTab value="breadcrumbs">
            {t("crashes.breadcrumbs")} ({p.breadcrumbs?.length ?? 0})
          </TabsTab>
          <TabsTab value="before">{t("crashes.before")}</TabsTab>
          <TabsTab value="flags">{t("crashes.flags")}</TabsTab>
          <TabsTab value="context">{t("crashes.context")}</TabsTab>
          <TabsTab value="attachments">
            {t("crashes.attachments")} ({attachments.length})
          </TabsTab>
          {feedback && <TabsTab value="feedback">{t("fb.title")}</TabsTab>}
          <TabsTab value="raw">{t("crashes.raw")}</TabsTab>
        </TabsList>
        <TabsPanel value="stack" className="pt-4">
          <Stacks p={p} projectId={projectId} />
        </TabsPanel>
        <TabsPanel value="breadcrumbs" className="pt-4">
          <Breadcrumbs items={p.breadcrumbs ?? []} />
        </TabsPanel>
        <TabsPanel value="before" className="pt-4">
          <CrashContextPanel envId={envId} id={c.id} part="before" />
        </TabsPanel>
        <TabsPanel value="flags" className="pt-4">
          <CrashContextPanel envId={envId} id={c.id} part="flags" />
        </TabsPanel>
        <TabsPanel value="context" className="pt-4">
          <Context p={p} />
        </TabsPanel>
        <TabsPanel value="attachments" className="pt-4">
          <Attachments items={attachments} envId={envId} crashId={c.id} />
        </TabsPanel>
        {feedback && (
          <TabsPanel value="feedback" className="pt-4">
            {feedback}
          </TabsPanel>
        )}
        <TabsPanel value="raw" className="pt-4">
          <Raw p={p} />
        </TabsPanel>
      </Tabs>
    </div>
  );
}

/** A two-column key/value table; empty values are left out. */
export function KV({ label, rows }: { label: string; rows: [string, ReactNode][] }) {
  const shown = rows.filter(([, v]) => v !== "" && v != null);
  if (shown.length === 0) return null;
  return (
    <Table aria-label={label}>
      <TableBody>
        {shown.map(([k, v]) => (
          <TableRow key={k}>
            <TableHead scope="row" className="w-48 font-normal text-muted-foreground">
              {k}
            </TableHead>
            <TableCell className="break-all font-mono text-xs">{v}</TableCell>
          </TableRow>
        ))}
      </TableBody>
    </Table>
  );
}

const scalar = (v: unknown): ReactNode =>
  v == null ? null : typeof v === "object" ? JSON.stringify(v) : String(v);

function Summary({ c, p }: { c: OccurrenceDetail; p: CrashPayload }) {
  const params = useParams({ strict: false }) as Record<string, string>;
  const user = c.distinct_id ?? (
    <span className="text-muted-foreground">{t("crashes.hidden")}</span>
  );
  const issueId = c.issue_id ?? p.issue_id;
  return (
    <Card>
      <CardPanel>
        <KV
          label={t("crashes.context")}
          rows={[
            [
              t("crashes.issue"),
              issueId && params.org ? (
                <Link
                  key="issue"
                  to="/$org/$project/$env/issues/$issueId"
                  params={{
                    org: params.org,
                    project: params.project,
                    env: params.env,
                    issueId,
                  }}
                  className="underline-offset-2 hover:underline"
                >
                  {issueId}
                </Link>
              ) : null,
            ],
            [t("crashes.release"), c.release],
            [t("crashes.dist"), p.dist],
            [t("crashes.received"), formatDateTime(c.received_at)],
            [
              t("crashes.user"),
              <>
                {user}
                {c.identity_verified && (
                  <Badge variant="success" size="sm" className="ms-2">
                    {t("crashes.verified")}
                  </Badge>
                )}
              </>,
            ],
            [t("crashes.os"), [c.os, c.os_version].filter(Boolean).join(" ")],
            [t("crashes.device"), c.device_model],
            [t("crashes.session"), p.session_id],
            [t("crashes.transaction"), p.transaction],
            [t("crashes.sdk"), [p.sdk?.name, p.sdk?.version].filter(Boolean).join(" ")],
            [t("crashes.ai_conversation"), p.ai?.conversation_id],
            [t("crashes.fingerprint"), p.fingerprint?.join(", ")],
          ]}
        />
      </CardPanel>
    </Card>
  );
}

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
  if (chain.length === 0 && threads.length === 0)
    return <p className="text-muted-foreground text-sm">{t("crashes.no_stack")}</p>;
  return (
    <div className="flex flex-col gap-4">
      <div className="flex flex-wrap items-center gap-3">
        <Button variant="outline" size="sm" loading={sym.isPending} onClick={() => sym.mutate()}>
          <Sparkles aria-hidden />
          {t("crashes.symbolicate")}
        </Button>
        <p className="text-muted-foreground text-sm" aria-live="polite">
          {sym.data
            ? t(`crashes.sym_${sym.data.status}` as "crashes.sym_ok")
            : t("crashes.sym_help")}
        </p>
      </div>
      {chain.map((e, i) => {
        const name = [e.type, e.value].filter(Boolean).join(": ") || t("crashes.no_message");
        return (
          // the chain is positional (outermost first)
          // biome-ignore lint/suspicious/noArrayIndexKey: see above
          <div key={i} className="flex flex-col gap-2">
            <h2 className="break-words font-medium">
              {name}
              {e.mechanism?.type && (
                <Badge variant="outline" size="sm" className="ms-2">
                  {t("crashes.mechanism", { type: e.mechanism.type })}
                </Badge>
              )}
            </h2>
            <StackTrace stack={e.stacktrace} label={name} />
          </div>
        );
      })}
      {threads.length > 0 && (
        <section className="flex flex-col gap-3" aria-label={t("crashes.threads")}>
          <h2 className="font-medium">{t("crashes.threads")}</h2>
          {threads.map((th, i) => {
            const name = th.name || `#${th.id ?? i}`;
            return (
              // biome-ignore lint/suspicious/noArrayIndexKey: thread ids may be missing
              <div key={i} className="flex flex-col gap-2">
                <h3 className="font-mono text-sm">
                  {name}
                  {th.crashed && (
                    <Badge variant="destructive" size="sm" className="ms-2">
                      {t("crashes.crashed")}
                    </Badge>
                  )}
                </h3>
                <StackTrace stack={th.stacktrace} label={name} />
              </div>
            );
          })}
        </section>
      )}
    </div>
  );
}

function Breadcrumbs({ items }: { items: Breadcrumb[] }) {
  if (items.length === 0)
    return <p className="text-muted-foreground text-sm">{t("crashes.breadcrumbs_none")}</p>;
  return (
    <Table aria-label={t("crashes.breadcrumbs")}>
      <TableHeader>
        <TableRow>
          <TableHead>{t("crashes.time")}</TableHead>
          <TableHead>{t("crashes.type")}</TableHead>
          <TableHead>{t("crashes.category")}</TableHead>
          <TableHead>{t("crashes.level")}</TableHead>
          <TableHead>{t("crashes.message")}</TableHead>
          <TableHead>{t("crashes.data")}</TableHead>
        </TableRow>
      </TableHeader>
      <TableBody>
        {items.map((b, i) => (
          // biome-ignore lint/suspicious/noArrayIndexKey: breadcrumbs are an ordered log without ids
          <TableRow key={i}>
            <TableCell className="whitespace-nowrap tabular-nums">
              <CrumbTime ts={b.ts} />
            </TableCell>
            <TableCell>{b.type}</TableCell>
            <TableCell>{b.category}</TableCell>
            <TableCell>
              {b.level && <Badge variant={levelVariant(b.level)}>{b.level}</Badge>}
            </TableCell>
            <TableCell className="max-w-md break-words">{b.message}</TableCell>
            <TableCell className="max-w-md break-all font-mono text-xs">
              {b.data == null ? "" : JSON.stringify(b.data)}
            </TableCell>
          </TableRow>
        ))}
      </TableBody>
    </Table>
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

/** "Before the crash" or "Flags at crash time" from `crashes.context` (one query shared by both tabs). */
function CrashContextPanel({
  envId,
  id,
  part,
}: {
  envId: string;
  id: string;
  part: "before" | "flags";
}) {
  const q = useOpQuery<CrashContextData>("crashes.context", { env_id: envId, id });
  if (q.isPending) return <Skeleton className="h-32 w-full" />;
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  return part === "before" ? <BeforeCrash ctx={q.data} /> : <FlagsAtCrash ctx={q.data} />;
}

function BeforeCrash({ ctx }: { ctx: CrashContextData }) {
  const events = ctx.events_before ?? [];
  const ai = ctx.ai;
  return (
    <div className="flex flex-col gap-4">
      <p className="text-muted-foreground text-sm">{t("crashes.before_help")}</p>
      {events.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("crashes.before_none")}</p>
      ) : (
        <Table aria-label={t("crashes.before")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("crashes.time")}</TableHead>
              <TableHead>{t("crashes.event")}</TableHead>
              <TableHead>{t("crashes.pathname")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {events.map((e) => (
              <TableRow key={e.uuid}>
                <TableCell className="whitespace-nowrap tabular-nums">
                  <time dateTime={e.ts}>{formatDateTime(e.ts)}</time>
                </TableCell>
                <TableCell className="font-mono text-xs">{e.event}</TableCell>
                <TableCell className="max-w-md break-all font-mono text-xs">{e.pathname}</TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
      {(ai?.conversation_id || ai?.preceding_request) && (
        <Card>
          <CardHeader>
            <CardTitle>
              <h2>{t("crashes.ai_context")}</h2>
            </CardTitle>
          </CardHeader>
          <CardPanel>
            <KV
              label={t("crashes.ai_context")}
              rows={[
                [t("crashes.ai_conversation"), ai.conversation_id],
                [t("crashes.ai_message"), ai.message_id],
                [t("crashes.ai_request"), ai.preceding_request?.id],
                [
                  t("crashes.time"),
                  ai.preceding_request?.ts ? formatDateTime(ai.preceding_request.ts) : null,
                ],
              ]}
            />
          </CardPanel>
        </Card>
      )}
    </div>
  );
}

function FlagsAtCrash({ ctx }: { ctx: CrashContextData }) {
  const params = useParams({ strict: false }) as Record<string, string>;
  const flags = ctx.flags ?? [];
  if (flags.length === 0)
    return <p className="text-muted-foreground text-sm">{t("crashes.flags_none")}</p>;
  return (
    <Table aria-label={t("crashes.flags")}>
      <TableHeader>
        <TableRow>
          <TableHead>{t("crashes.flag")}</TableHead>
          <TableHead>{t("crashes.variant")}</TableHead>
          <TableHead>{t("crashes.flag_source")}</TableHead>
          <TableHead>{t("crashes.flag_version")}</TableHead>
        </TableRow>
      </TableHeader>
      <TableBody>
        {flags.map((f) => (
          <TableRow key={f.key}>
            <TableCell>
              {f.flag_id && params.org ? (
                <Link
                  to="/$org/$project/$env/flags/$flagKey"
                  params={{
                    org: params.org,
                    project: params.project,
                    env: params.env,
                    flagKey: f.key,
                  }}
                  className="font-mono text-xs underline-offset-2 hover:underline"
                >
                  {f.key}
                </Link>
              ) : (
                <span className="font-mono text-xs">{f.key}</span>
              )}
              {f.name && <span className="ms-2 text-muted-foreground text-xs">{f.name}</span>}
            </TableCell>
            <TableCell className="font-mono text-xs">
              {f.variant ?? "—"}
              {f.exposed_variant && f.exposed_variant !== f.variant && (
                <span className="ms-2 text-muted-foreground">
                  {t("crashes.flag_exposed", { v: f.exposed_variant })}
                </span>
              )}
            </TableCell>
            <TableCell>
              {t(`crashes.flag_source_${f.source.replace("+", "_")}` as "crashes.flag_source_sdk")}
            </TableCell>
            <TableCell className="tabular-nums">
              {f.version ?? "—"}
              {f.version != null &&
                f.current_version != null &&
                f.current_version !== f.version && (
                  <Badge variant="warning" size="sm" className="ms-2">
                    {t("crashes.flag_changed", { v: f.current_version })}
                  </Badge>
                )}
            </TableCell>
          </TableRow>
        ))}
      </TableBody>
    </Table>
  );
}

function Section({ title: heading, children }: { title: string; children: ReactNode }) {
  return (
    // min-w-0: a long unbreakable value must not widen its grid column
    <Card className="min-w-0">
      <CardHeader>
        <CardTitle>
          <h2 className="break-words">{heading}</h2>
        </CardTitle>
      </CardHeader>
      <CardPanel>{children}</CardPanel>
    </Card>
  );
}

const IMAGE_KEYS = ["type", "code_file", "debug_id", "image_addr", "image_size", "arch"];

function Context({ p }: { p: CrashPayload }) {
  const contexts = Object.entries(p.contexts ?? {}).filter(([, v]) => v && Object.keys(v).length);
  const tags = Object.entries(p.tags ?? {});
  const headers = Object.entries(p.request?.headers ?? {});
  const images = p.debug_meta?.images ?? [];
  const extra = p.extra && Object.keys(p.extra).length ? p.extra : null;
  return (
    <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
      {contexts.length === 0 && (
        <p className="text-muted-foreground text-sm md:col-span-2">{t("crashes.contexts_none")}</p>
      )}
      {contexts.map(([name, v]) => (
        <Section key={name} title={name}>
          <KV label={name} rows={Object.entries(v ?? {}).map(([k, x]) => [k, scalar(x)])} />
        </Section>
      ))}
      {tags.length > 0 && (
        <Section title={t("crashes.tags")}>
          <KV label={t("crashes.tags")} rows={tags} />
        </Section>
      )}
      {p.request && (p.request.url || p.request.method) && (
        <Section title={t("crashes.request")}>
          <KV
            label={t("crashes.request")}
            rows={[
              ["method", p.request.method],
              ["url", p.request.url],
              ...headers.map(([k, v]): [string, ReactNode] => [k, v]),
            ]}
          />
        </Section>
      )}
      {extra && (
        <Section title={t("crashes.extra")}>
          <pre className="overflow-x-auto font-mono text-xs">{JSON.stringify(extra, null, 2)}</pre>
        </Section>
      )}
      {images.length > 0 && (
        <div className="min-w-0 md:col-span-2">
          <Section title={t("crashes.debug_images")}>
            <Table aria-label={t("crashes.debug_images")}>
              <TableHeader>
                <TableRow>
                  {IMAGE_KEYS.map((k) => (
                    <TableHead key={k}>{k}</TableHead>
                  ))}
                </TableRow>
              </TableHeader>
              <TableBody>
                {images.map((img, i) => (
                  // biome-ignore lint/suspicious/noArrayIndexKey: images are positional
                  <TableRow key={i}>
                    {IMAGE_KEYS.map((k) => (
                      <TableCell key={k} className="break-all font-mono text-xs">
                        {scalar(img[k])}
                      </TableCell>
                    ))}
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </Section>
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
  if (items.length === 0)
    return <p className="text-muted-foreground text-sm">{t("crashes.attachments_none")}</p>;
  const pending = items.some((a) => !a.stored);
  return (
    <div className="flex flex-col gap-3">
      {pending && (
        <Alert variant="info">
          <AlertDescription>{t("crashes.attachments_pending")}</AlertDescription>
        </Alert>
      )}
      <Table aria-label={t("crashes.attachments")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("crashes.name")}</TableHead>
            <TableHead>{t("crashes.attachment_type")}</TableHead>
            <TableHead>{t("crashes.content_type")}</TableHead>
            <TableHead className="text-end">{t("crashes.size")}</TableHead>
            <TableHead>
              <span className="sr-only">{t("crashes.download")}</span>
            </TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {items.map((a) => {
            const link = links[a.id];
            return (
              <TableRow key={a.id}>
                <TableCell className="font-mono text-xs">{a.name || a.id}</TableCell>
                <TableCell>{a.attachment_type}</TableCell>
                <TableCell>{a.content_type}</TableCell>
                <TableCell className="text-end tabular-nums">{formatBytes(a.size)}</TableCell>
                <TableCell className="text-end">
                  {!a.stored ? null : link ? (
                    <a
                      href={link.url}
                      download={a.name || undefined}
                      rel="noopener"
                      className="inline-flex items-center gap-1 text-sm underline-offset-2 hover:underline"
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
      {Object.keys(links).length > 0 && (
        <p className="text-muted-foreground text-xs">{t("crashes.download_expiry")}</p>
      )}
    </div>
  );
}

function Raw({ p }: { p: CrashPayload }) {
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
    <div className="flex flex-col gap-2">
      {canCopy && (
        <div>
          <Button variant="outline" size="sm" onClick={() => void copy()}>
            <Copy aria-hidden />
            {t("crashes.copy_json")}
          </Button>
        </div>
      )}
      <section
        className="max-h-[60vh] overflow-auto rounded-lg border bg-muted/40 p-3"
        aria-label={t("crashes.raw")}
        // biome-ignore lint/a11y/noNoninteractiveTabindex: a scrollable region must be reachable by keyboard
        tabIndex={0}
      >
        <pre className="font-mono text-xs">{json}</pre>
      </section>
    </div>
  );
}
