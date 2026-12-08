// UI Kit gallery (19 §13.1): the project's custom UIs as live thumbnails with their kind, the slots they serve in
// this env, whether this env runs them and their size against the budget; filter by kind, search, New UI and
// Create with agent (19 §12).
import { createFileRoute, Link } from "@tanstack/react-router";
import { Plus, Sparkles } from "lucide-react";
import { useState } from "react";
import { canUseHelper } from "@/components/agent/helper";
import { Ago } from "@/components/detail";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { slotLabel } from "@/components/ui-kit/bind-dialog";
import { CreateDialog } from "@/components/ui-kit/create-dialog";
import { ItemThumb, uiKitTabs, useAppScheme } from "@/components/ui-kit/parts";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { KIND_LABEL, KINDS, type Kind, type UiItem } from "@/lib/ui-kit";

interface GallerySearch {
  kind?: Kind;
  q?: string;
}

export const Route = createFileRoute("/$org/$project/$env/ui-kit/")({
  validateSearch: (s: Record<string, unknown>): GallerySearch => ({
    kind: KINDS.includes(s.kind as Kind) ? (s.kind as Kind) : undefined,
    q: typeof s.q === "string" && s.q ? s.q : undefined,
  }),
  head: () => ({ meta: [{ title: `${t("nav.ui_kit")} · Ket` }] }),
  component: Gallery,
});

const ALL = "__all";

function Gallery() {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const search = Route.useSearch();
  const navigate = Route.useNavigate();
  const scheme = useAppScheme();
  const [creating, setCreating] = useState<false | "plain" | "agent">(false);
  const agent = canUseHelper(project);
  const [q, setQ] = useState(search.q ?? "");
  // shortcut: the first 100 items (the Op's page); add "load more" when projects keep more custom UIs
  const list = useOpQuery<{ items?: UiItem[] }>("ui_kit.list", {
    project_id: project.id,
    limit: 100,
    ...(search.kind ? { kind: search.kind } : {}),
    ...(search.q ? { q: search.q } : {}),
  });
  if (!can(project, "ui:read")) return <NoAccess />;
  const writable = can(project, "ui:write");
  const items = list.data?.items ?? [];
  const filtered = !!(search.kind || search.q);
  const base = `/${params.org}/${params.project}/${params.env}`;

  return (
    <Page>
      <PageHeader
        title={t("nav.ui_kit")}
        tabs={uiKitTabs(base)}
        actions={
          writable && (
            <HideWhenEmpty>
              {agent && (
                <Button variant="outline" onClick={() => setCreating("agent")}>
                  <Sparkles aria-hidden />
                  {t("uikit.create_with_agent")}
                </Button>
              )}
              <Button onClick={() => setCreating("plain")}>
                <Plus aria-hidden />
                {t("uikit.new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      <div className="flex flex-wrap items-center gap-2">
        <form
          className="min-w-0 flex-[1_1_16rem]"
          onSubmit={(e) => {
            e.preventDefault();
            void navigate({ search: { ...search, q: q || undefined } });
          }}
        >
          <Input
            type="search"
            size="sm"
            value={q}
            onChange={(e) => setQ(e.target.value)}
            placeholder={t("uikit.search")}
            aria-label={t("uikit.search")}
          />
        </form>
        <Select
          items={[
            { value: ALL, label: t("uikit.all_kinds") },
            ...KINDS.map((k) => ({ value: k, label: t(KIND_LABEL[k]) })),
          ]}
          value={search.kind ?? ALL}
          onValueChange={(v) =>
            void navigate({ search: { ...search, kind: v === ALL ? undefined : (v as Kind) } })
          }
        >
          <SelectTrigger size="sm" className="w-48" aria-label={t("uikit.kind")}>
            <SelectValue />
          </SelectTrigger>
          <SelectPopup>
            <SelectItem value={ALL}>{t("uikit.all_kinds")}</SelectItem>
            {KINDS.map((k) => (
              <SelectItem key={k} value={k}>
                {t(KIND_LABEL[k])}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
      </div>
      {list.error ? (
        <QueryError error={list.error} retry={() => void list.refetch()} className="" />
      ) : list.isPending ? (
        <div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-3">
          {[0, 1, 2].map((i) => (
            <Skeleton key={i} className="aspect-[16/12] rounded-xl" />
          ))}
        </div>
      ) : items.length === 0 ? (
        filtered ? (
          <EmptyState variant="no-results" title={t("uikit.no_match")} />
        ) : (
          <EmptyState
            firstRun
            title={t("uikit.empty")}
            action={
              writable && (
                <>
                  <Button onClick={() => setCreating("plain")}>
                    <Plus aria-hidden />
                    {t("uikit.new")}
                  </Button>
                  {agent && (
                    <Button variant="outline" onClick={() => setCreating("agent")}>
                      <Sparkles aria-hidden />
                      {t("uikit.create_with_agent")}
                    </Button>
                  )}
                </>
              )
            }
          />
        )
      ) : (
        <ul className="grid gap-4 sm:grid-cols-2 xl:grid-cols-3" aria-label={t("nav.ui_kit")}>
          {items.map((it) => (
            <ItemCard key={it.id} item={it} envId={env.id} envName={env.name} scheme={scheme} />
          ))}
        </ul>
      )}
      <CreateDialog
        open={!!creating}
        onOpenChange={(o) => !o && setCreating(false)}
        kind={search.kind}
        agent={creating === "agent"}
      />
    </Page>
  );
}

function ItemCard({
  item,
  envId,
  envName,
  scheme,
}: {
  item: UiItem;
  envId: string;
  envName: string;
  scheme: "light" | "dark";
}) {
  const params = Route.useParams();
  const live = item.envs?.find((e) => e.env_id === envId);
  const slots = (item.bindings ?? []).filter((b) => b.env_id === envId);
  return (
    <li className="group relative flex min-w-0 flex-col overflow-hidden rounded-xl border bg-card shadow-xs/5 hover:border-ring/40">
      <ItemThumb item={item} envId={envId} scheme={scheme} meter className="border-b" />
      <div className="flex min-w-0 flex-col gap-1.5 p-3">
        <div className="flex min-w-0 items-center gap-2">
          <Link
            to="/$org/$project/$env/ui-kit/$itemId"
            params={{ ...params, itemId: item.id ?? "" }}
            className="min-w-0 flex-1 truncate font-medium text-body outline-none after:absolute after:inset-0 focus-visible:after:rounded-xl focus-visible:after:ring-2 focus-visible:after:ring-ring"
          >
            {item.title || item.path}
          </Link>
          <Badge variant="outline" size="sm" className="shrink-0">
            {t(KIND_LABEL[item.kind as Kind] ?? "uikit.k_component")}
          </Badge>
        </div>
        <span className="truncate font-mono text-meta text-muted-foreground">{item.path}</span>
        <div className="flex min-w-0 flex-wrap items-center gap-1.5 text-meta text-muted-foreground">
          {live ? (
            <Badge variant="success" size="sm">
              {t("uikit.live_in", { env: envName })}
            </Badge>
          ) : (
            <Badge variant="outline" size="sm">
              {t("uikit.not_in", { env: envName })}
            </Badge>
          )}
          {slots.map((b) => (
            <Badge key={b.slot} variant="info" size="sm">
              {slotLabel(b.slot ?? "")}
            </Badge>
          ))}
          <Ago iso={item.updated_at} className="ms-auto" />
        </div>
      </div>
    </li>
  );
}
