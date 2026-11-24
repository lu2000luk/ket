// Crash occurrences (08 §2.5 Reliability, §2.3 server mode): `crashes.list` newest first, keyset pages, filters in
// the URL. The Reliability index is `/issues` (#103); this raw list stays for ungrouped browsing.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Bug, Layers, Settings2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi } from "@/lib/api";
import { type CrashPage, LEVELS, levelVariant, PLATFORMS, title } from "@/lib/crashes";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export interface CrashSearch {
  level?: string;
  platform?: string;
  release?: string;
  from?: string;
  to?: string;
}

/** History state the list leaves on links to a crash, read back by its "All crashes" link. */
export interface ListState {
  crashList?: CrashSearch;
}

const str = (v: unknown, max: number) =>
  typeof v === "string" && v !== "" && v.length <= max ? v : undefined;
const iso = (v: unknown) => {
  const s = str(v, 40);
  return s && !Number.isNaN(Date.parse(s)) ? s : undefined;
};

export function parseCrashSearch(s: Record<string, unknown>): CrashSearch {
  const out: CrashSearch = {
    level: LEVELS.find((l) => l === s.level),
    platform: str(s.platform, 64),
    release: str(s.release, 200),
    from: iso(s.from),
    to: iso(s.to),
  };
  return Object.fromEntries(Object.entries(out).filter(([, v]) => v !== undefined));
}

export const Route = createFileRoute("/$org/$project/$env/crashes/")({
  validateSearch: parseCrashSearch,
  head: () => ({ meta: [{ title: `${t("crashes.title")} · Ket` }] }),
  component: CrashesPage,
});

const PAGE = 50;
const ALL = "all";

// datetime-local wants local wall time without zone
const toLocalInput = (s?: string) => {
  if (!s) return "";
  const d = new Date(s);
  return new Date(d.getTime() - d.getTimezoneOffset() * 60_000).toISOString().slice(0, 16);
};
const fromLocalInput = (s: string) => (s ? new Date(s).toISOString() : undefined);

function CrashesPage() {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const params = Route.useParams();
  if (!can(project, "crashes:read")) return <NoAccess />;
  return (
    <div className="flex flex-col gap-4 p-6">
      <header className="flex flex-wrap items-start justify-between gap-4">
        <div>
          <h1 className="font-semibold text-2xl">{t("crashes.title")}</h1>
          <p className="text-muted-foreground text-sm">{t("crashes.subtitle")}</p>
        </div>
        <div className="flex flex-wrap gap-2">
          {can(project, "issues:read") && (
            <Button
              variant="outline"
              render={<Link to="/$org/$project/$env/issues" params={params} />}
            >
              <Layers aria-hidden />
              {t("crashes.issues")}
            </Button>
          )}
          <Button
            variant="outline"
            render={<Link to="/$org/$project/$env/settings/crashes" params={params} />}
          >
            <Settings2 aria-hidden />
            {t("crashes.settings")}
          </Button>
        </div>
      </header>
      {/* remount on URL change so the form shows what is applied */}
      <Filters key={JSON.stringify(search)} search={search} />
      <CrashTable search={search} />
    </div>
  );
}

function Filters({ search }: { search: CrashSearch }) {
  const navigate = useNavigate({ from: Route.fullPath });
  const [level, setLevel] = useState(search.level ?? ALL);
  const [platform, setPlatform] = useState(search.platform ?? ALL);

  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    const next = parseCrashSearch({
      level: level === ALL ? undefined : level,
      platform: platform === ALL ? undefined : platform,
      release: String(f.get("release") ?? "").trim(),
      from: fromLocalInput(String(f.get("from") ?? "")),
      to: fromLocalInput(String(f.get("to") ?? "")),
    });
    void navigate({ search: next });
  }

  const levels = [
    { value: ALL, label: t("crashes.all_levels") },
    ...LEVELS.map((l) => ({ value: l, label: l })),
  ];
  const platforms = [
    { value: ALL, label: t("crashes.all_platforms") },
    ...PLATFORMS.map((p) => ({ value: p, label: p })),
    // a link may carry a platform the list does not know (free text in the URL)
    ...(search.platform && !(PLATFORMS as readonly string[]).includes(search.platform)
      ? [{ value: search.platform, label: search.platform }]
      : []),
  ];

  return (
    <form
      aria-label={t("crashes.filters")}
      className="flex flex-wrap items-end gap-3"
      onSubmit={submit}
    >
      <Field className="w-40">
        <FieldLabel>{t("crashes.level")}</FieldLabel>
        <Select items={levels} value={level} onValueChange={(v) => setLevel(String(v ?? ALL))}>
          <SelectTrigger aria-label={t("crashes.level")}>
            <SelectValue />
          </SelectTrigger>
          <SelectPopup>
            {levels.map((o) => (
              <SelectItem key={o.value} value={o.value}>
                {o.label}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
      </Field>
      <Field className="w-44">
        <FieldLabel>{t("crashes.platform")}</FieldLabel>
        <Select
          items={platforms}
          value={platform}
          onValueChange={(v) => setPlatform(String(v ?? ALL))}
        >
          <SelectTrigger aria-label={t("crashes.platform")}>
            <SelectValue />
          </SelectTrigger>
          <SelectPopup>
            {platforms.map((o) => (
              <SelectItem key={o.value} value={o.value}>
                {o.label}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
      </Field>
      <Field className="w-48">
        <FieldLabel>{t("crashes.release")}</FieldLabel>
        <Input
          name="release"
          defaultValue={search.release ?? ""}
          maxLength={200}
          placeholder={t("crashes.release_placeholder")}
        />
      </Field>
      <Field className="w-52">
        <FieldLabel>{t("crashes.from")}</FieldLabel>
        <Input name="from" type="datetime-local" defaultValue={toLocalInput(search.from)} />
      </Field>
      <Field className="w-52">
        <FieldLabel>{t("crashes.to")}</FieldLabel>
        <Input name="to" type="datetime-local" defaultValue={toLocalInput(search.to)} />
      </Field>
      <div className="flex gap-2">
        <Button type="submit">{t("crashes.apply")}</Button>
        <Button type="button" variant="ghost" onClick={() => void navigate({ search: {} })}>
          {t("crashes.reset")}
        </Button>
      </div>
    </form>
  );
}

function CrashTable({ search }: { search: CrashSearch }) {
  const api = useApi();
  const { env } = Route.useRouteContext();
  const params = Route.useParams();
  const input = { env_id: env.id, ...search, limit: PAGE };
  const q = useInfiniteQuery({
    queryKey: ["crashes.list", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<CrashPage>("crashes.list", { ...input, after: pageParam }, { signal }),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
    // live data (08 §2.6)
    staleTime: 0,
    // a focus refetch would re-run every loaded page, one ClickHouse query each
    refetchOnWindowFocus: false,
  });

  // a failed next page or refetch keeps the rows already loaded (error shown under them)
  if (q.isError && !q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  if (q.isPending) return <Skeleton className="h-64 w-full" />;
  const rows = q.data.pages.flatMap((p) => p.occurrences);
  if (rows.length === 0)
    return (
      <Empty>
        <EmptyHeader>
          <EmptyMedia variant="icon">
            <Bug aria-hidden />
          </EmptyMedia>
          <EmptyTitle>{t("crashes.empty")}</EmptyTitle>
          <EmptyDescription>{t("crashes.empty_body")}</EmptyDescription>
        </EmptyHeader>
      </Empty>
    );

  return (
    <>
      <Table aria-label={t("crashes.title")}>
        <TableHeader>
          <TableRow>
            <TableHead>{t("crashes.time")}</TableHead>
            <TableHead>{t("crashes.level")}</TableHead>
            <TableHead>{t("crashes.exception")}</TableHead>
            <TableHead>{t("crashes.release")}</TableHead>
            <TableHead>{t("crashes.platform")}</TableHead>
            <TableHead>{t("crashes.os")}</TableHead>
            <TableHead>{t("crashes.user")}</TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {rows.map((r) => (
            <TableRow key={r.id}>
              <TableCell className="whitespace-nowrap tabular-nums">
                <time dateTime={r.ts}>{formatDateTime(r.ts)}</time>
              </TableCell>
              <TableCell>
                <Badge variant={levelVariant(r.level)}>{r.level}</Badge>
              </TableCell>
              <TableCell className="max-w-xl">
                <Link
                  to="/$org/$project/$env/crashes/$crashId"
                  params={{ ...params, crashId: r.id }}
                  state={(prev) => ({ ...prev, crashList: search }) as typeof prev}
                  className="block truncate font-medium underline-offset-2 hover:underline focus-visible:underline"
                >
                  {title(r)}
                </Link>
                {!r.handled && (
                  <span className="text-destructive-foreground text-xs">
                    {t("crashes.unhandled")}
                  </span>
                )}
              </TableCell>
              <TableCell className="font-mono text-xs">{r.release}</TableCell>
              <TableCell>{r.platform}</TableCell>
              <TableCell>{[r.os, r.os_version].filter(Boolean).join(" ")}</TableCell>
              <TableCell className="font-mono text-xs">
                {r.distinct_id ?? (
                  <span className="text-muted-foreground">{t("crashes.hidden")}</span>
                )}
              </TableCell>
            </TableRow>
          ))}
        </TableBody>
      </Table>
      {q.isError && (
        <QueryError
          error={q.error}
          retry={() => void (q.isFetchNextPageError ? q.fetchNextPage() : q.refetch())}
        />
      )}
      <div className="flex items-center gap-3">
        <span className="text-muted-foreground text-sm" aria-live="polite">
          {t("crashes.loaded", { n: formatNumber(rows.length) })}
        </span>
        {q.hasNextPage && (
          <Button
            variant="outline"
            loading={q.isFetchingNextPage}
            onClick={() => void q.fetchNextPage()}
          >
            {t("crashes.load_more")}
          </Button>
        )}
      </div>
    </>
  );
}
