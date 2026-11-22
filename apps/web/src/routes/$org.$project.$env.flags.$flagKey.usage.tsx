// Where the flag is used: exposures in this env (`flags.exposures`), code references uploaded by `ket flags scan`
// (`flags.list_code_refs`, 05 §7.2) and how app code reads it.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import { Choice } from "@/components/flags/choice";
import { ExposureChart, type ExposureRow } from "@/components/flags/exposure-chart";
import { useFlag } from "@/components/flags/use-flag";
import { QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardAction,
  CardDescription,
  CardHeader,
  CardPanel,
  CardTitle,
} from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useApi, useOpQuery } from "@/lib/api";
import { type EnvFlag, sdkSnippet } from "@/lib/flags";
import { formatDateTime, t } from "@/lib/i18n";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/usage")({
  component: Usage,
});

interface CodeRef {
  repo: string;
  branch: string;
  path: string;
  line: number;
  commit_sha: string;
  uploaded_at: string;
}

const RANGES = ["7", "30", "90"] as const;

function Usage() {
  const { project, env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const f = useFlag(env.id, flagKey).data as EnvFlag;
  const api = useApi();
  const [days, setDays] = useState<(typeof RANGES)[number]>("30");

  // live analytics: never stale (08 §2.6)
  const exposures = useOpQuery<{ series: ExposureRow[] }>(
    "flags.exposures",
    { env_id: env.id, key: flagKey, days: Number(days) },
    { staleTime: 0 },
  );
  const refsInput = { project_id: project.id, key: flagKey, limit: 100 };
  const refs = useInfiniteQuery({
    queryKey: ["flags.list_code_refs", refsInput],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ refs: CodeRef[]; next: string | null }>(
        "flags.list_code_refs",
        { ...refsInput, ...(pageParam ? { after: pageParam } : {}) },
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  const snippet = sdkSnippet(f);
  const allRefs = refs.data?.pages.flatMap((p) => p.refs) ?? [];

  return (
    <div className="flex flex-col gap-4">
      <Card>
        <CardHeader>
          <CardTitle>{t("flags.exposures_in", { env: env.name })}</CardTitle>
          <CardDescription>
            {f.track_exposures ? t("flags.exposures_help") : t("flags.exposures_off")}
          </CardDescription>
          <CardAction>
            <Choice
              label={t("flags.range")}
              value={days}
              options={RANGES.map((d) => [d, t("flags.last_days", { n: d })])}
              onChange={setDays}
            />
          </CardAction>
        </CardHeader>
        <CardPanel>
          {exposures.isError ? (
            <QueryError error={exposures.error} retry={() => exposures.refetch()} />
          ) : exposures.isPending ? (
            <Skeleton className="h-60 w-full" />
          ) : (
            <ExposureChart rows={exposures.data.series} />
          )}
        </CardPanel>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle>{t("flags.code_refs")}</CardTitle>
          <CardDescription>{t("flags.code_refs_help")}</CardDescription>
        </CardHeader>
        <CardPanel className="flex flex-col gap-3">
          {refs.isError ? (
            <QueryError error={refs.error} retry={() => refs.refetch()} />
          ) : refs.isPending ? (
            <Skeleton className="h-24 w-full" />
          ) : allRefs.length === 0 ? (
            <p className="text-muted-foreground text-sm">{t("flags.no_code_refs")}</p>
          ) : (
            <Table aria-label={t("flags.code_refs")}>
              <TableHeader>
                <TableRow>
                  <TableHead>{t("flags.repo")}</TableHead>
                  <TableHead>{t("flags.branch")}</TableHead>
                  <TableHead>{t("flags.location")}</TableHead>
                  <TableHead>{t("flags.commit")}</TableHead>
                  <TableHead>{t("flags.uploaded")}</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {allRefs.map((r) => (
                  <TableRow key={`${r.repo}|${r.branch}|${r.path}|${r.line}`}>
                    <TableCell className="font-mono text-xs">{r.repo}</TableCell>
                    <TableCell className="font-mono text-xs">{r.branch}</TableCell>
                    <TableCell className="font-mono text-xs">
                      {r.path}:{r.line}
                    </TableCell>
                    <TableCell className="font-mono text-xs">{r.commit_sha.slice(0, 12)}</TableCell>
                    <TableCell className="text-xs">{formatDateTime(r.uploaded_at)}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
          {refs.hasNextPage && (
            <div>
              <Button
                size="sm"
                variant="outline"
                loading={refs.isFetchingNextPage}
                onClick={() => refs.fetchNextPage()}
              >
                {t("flags.load_more")}
              </Button>
            </div>
          )}
          <p className="text-muted-foreground text-xs">
            {t("flags.scan_hint")}{" "}
            <code className="font-mono">ket flags scan --repo . --branch main</code>
          </p>
        </CardPanel>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle>{t("flags.snippet")}</CardTitle>
          <CardDescription>{t("flags.snippet_help")}</CardDescription>
        </CardHeader>
        <CardPanel className="flex flex-col gap-2">
          <span className="font-medium text-xs">{t("flags.snippet_js")}</span>
          <pre className="overflow-auto rounded-md border bg-muted p-3 font-mono text-xs">
            {snippet.js}
          </pre>
          <span className="font-medium text-xs">{t("flags.snippet_react")}</span>
          <pre className="overflow-auto rounded-md border bg-muted p-3 font-mono text-xs">
            {snippet.react}
          </pre>
        </CardPanel>
      </Card>
    </div>
  );
}
