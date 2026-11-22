// One crash occurrence (08 §2.5 `/issues/$issueId/occurrences/$crashId`, here under `/crashes` until issues exist):
// `crashes.get` with the full normalized event: exception chain, threads, breadcrumbs, contexts, tags, request,
// extra, debug images, attachments and the raw JSON.
import { createFileRoute, Link, useLocation } from "@tanstack/react-router";
import { ArrowLeft, Copy, Paperclip } from "lucide-react";
import type { ReactNode } from "react";
import { StackTrace } from "@/components/crashes/stack-trace";
import { FeedbackList } from "@/components/feedback/parts";
import { OpenInScratchpad } from "@/components/scratchpad/open-in-scratchpad";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { ApiError, useOpQuery } from "@/lib/api";
import {
  type Breadcrumb,
  type CrashPayload,
  crumbTime,
  exceptionChain,
  formatBytes,
  levelVariant,
  type OccurrenceDetail,
  title,
} from "@/lib/crashes";
import { formatDateTime, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import type { ListState } from "./$org.$project.$env.crashes.index";

export const Route = createFileRoute("/$org/$project/$env/crashes/$crashId")({
  head: () => ({ meta: [{ title: `${t("crashes.title")} · Ket` }] }),
  component: CrashPage,
});

function CrashPage() {
  const { project } = Route.useRouteContext();
  if (!can(project, "crashes:read")) return <NoAccess />;
  return <Crash />;
}

function Crash() {
  const { env, project } = Route.useRouteContext();
  const params = Route.useParams();
  const q = useOpQuery<OccurrenceDetail>("crashes.get", { env_id: env.id, id: params.crashId });
  // the list puts its filters in history state, so "All crashes" returns to the same view
  const listSearch = useLocation({ select: (l) => (l.state as ListState).crashList });
  const back = (
    <Button
      variant="ghost"
      size="sm"
      render={<Link to="/$org/$project/$env/crashes" params={params} search={listSearch ?? {}} />}
    >
      <ArrowLeft aria-hidden />
      {t("crashes.back")}
    </Button>
  );
  if (q.isPending) return <PageSkeleton />;
  if (q.isError)
    return (
      <div className="flex flex-col gap-2 p-6">
        <div>{back}</div>
        {/* a missing crash does not appear on retry */}
        <QueryError
          error={q.error}
          retry={
            q.error instanceof ApiError && q.error.status === 404 ? undefined : () => q.refetch()
          }
        />
      </div>
    );
  const c = q.data;
  const p = c.payload ?? {};
  const attachments = p.attachments ?? [];
  return (
    <div className="flex flex-col gap-4 p-6">
      <div>{back}</div>
      <header className="flex flex-col gap-2">
        <h1 className="break-words font-semibold text-2xl">{title(c)}</h1>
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
          <TabsTab value="context">{t("crashes.context")}</TabsTab>
          <TabsTab value="attachments">
            {t("crashes.attachments")} ({attachments.length})
          </TabsTab>
          <TabsTab value="raw">{t("crashes.raw")}</TabsTab>
          {can(project, "feedback:read") && <TabsTab value="feedback">{t("fb.title")}</TabsTab>}
        </TabsList>
        <TabsPanel value="stack" className="pt-4">
          <Stacks p={p} />
        </TabsPanel>
        <TabsPanel value="breadcrumbs" className="pt-4">
          <Breadcrumbs items={p.breadcrumbs ?? []} />
        </TabsPanel>
        <TabsPanel value="context" className="pt-4">
          <Context p={p} />
        </TabsPanel>
        <TabsPanel value="attachments" className="pt-4">
          <Attachments p={p} />
        </TabsPanel>
        <TabsPanel value="raw" className="pt-4">
          <Raw p={p} />
        </TabsPanel>
        <TabsPanel value="feedback" className="pt-4">
          <FeedbackList
            input={{ env_id: env.id, crash_id: c.id }}
            linkParams={params}
            label={t("fb.crash_feedback")}
          />
        </TabsPanel>
      </Tabs>
    </div>
  );
}

/** A two-column key/value table; empty values are left out. */
function KV({ label, rows }: { label: string; rows: [string, ReactNode][] }) {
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
  const user = c.distinct_id ?? (
    <span className="text-muted-foreground">{t("crashes.hidden")}</span>
  );
  return (
    <Card>
      <CardPanel>
        <KV
          label={t("crashes.context")}
          rows={[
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

function Stacks({ p }: { p: CrashPayload }) {
  const chain = exceptionChain(p);
  const threads = p.threads ?? [];
  if (chain.length === 0 && threads.length === 0)
    return <p className="text-muted-foreground text-sm">{t("crashes.no_stack")}</p>;
  return (
    <div className="flex flex-col gap-4">
      <p className="text-muted-foreground text-sm">{t("crashes.unsymbolicated")}</p>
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
                  {["type", "code_file", "debug_id", "image_addr", "image_size", "arch"].map(
                    (k) => (
                      <TableHead key={k}>{k}</TableHead>
                    ),
                  )}
                </TableRow>
              </TableHeader>
              <TableBody>
                {images.map((img, i) => (
                  // biome-ignore lint/suspicious/noArrayIndexKey: images are positional
                  <TableRow key={i}>
                    {["type", "code_file", "debug_id", "image_addr", "image_size", "arch"].map(
                      (k) => (
                        <TableCell key={k} className="break-all font-mono text-xs">
                          {scalar(img[k])}
                        </TableCell>
                      ),
                    )}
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

function Attachments({ p }: { p: CrashPayload }) {
  const items = p.attachments ?? [];
  if (items.length === 0)
    return <p className="text-muted-foreground text-sm">{t("crashes.attachments_none")}</p>;
  return (
    <div className="flex flex-col gap-3">
      <Alert variant="info">
        <Paperclip aria-hidden />
        <AlertDescription>{t("crashes.attachments_pending")}</AlertDescription>
      </Alert>
      <Table aria-label={t("crashes.attachments")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("crashes.name")}</TableHead>
            <TableHead>{t("crashes.attachment_type")}</TableHead>
            <TableHead>{t("crashes.content_type")}</TableHead>
            <TableHead className="text-end">{t("crashes.size")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {items.map((a) => (
            <TableRow key={a.id}>
              <TableCell className="font-mono text-xs">{a.name || a.id}</TableCell>
              <TableCell>{a.attachment_type}</TableCell>
              <TableCell>{a.content_type}</TableCell>
              <TableCell className="text-end tabular-nums">{formatBytes(a.size)}</TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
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
