// UI Kit starters (19 §13.2): every shown kind's default source and six designs, each previewed live with its
// fixture over this env's look; "Use" creates an item from it (`ui_kit.create` with `starter`).
import { createFileRoute } from "@tanstack/react-router";
import { useMemo, useState } from "react";
import { Page, PageHeader } from "@/components/page";
import { NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { CreateDialog, type Starter } from "@/components/ui-kit/create-dialog";
import { Segmented, Thumb, uiKitTabs, useAppScheme } from "@/components/ui-kit/parts";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { KIND_LABEL, type Kind, SHOWN } from "@/lib/ui-kit";

export const Route = createFileRoute("/$org/$project/$env/ui-kit/starters")({
  validateSearch: (s: Record<string, unknown>): { kind?: Kind } => ({
    kind: SHOWN.includes(s.kind as Kind) ? (s.kind as Kind) : undefined,
  }),
  head: () => ({ meta: [{ title: `${t("uikit.tab_starters")} · ${t("nav.ui_kit")} · Ket` }] }),
  component: Starters,
});

function Starters() {
  const { project } = Route.useRouteContext();
  const params = Route.useParams();
  const search = Route.useSearch();
  const navigate = Route.useNavigate();
  const scheme = useAppScheme();
  const kind = search.kind ?? "consent_banner";
  const [use, setUse] = useState<Starter | null>(null);
  const q = useOpQuery<{ starters?: Starter[] }>("ui_kit.starters", {
    project_id: project.id,
    kind,
  });
  if (!can(project, "ui:read")) return <NoAccess />;
  const base = `/${params.org}/${params.project}/${params.env}`;
  return (
    <Page>
      <PageHeader title={t("nav.ui_kit")} tabs={uiKitTabs(base)} />
      <Segmented
        label={t("uikit.kind")}
        value={kind}
        options={SHOWN.map((k): [Kind, string] => [k, t(KIND_LABEL[k])])}
        onChange={(k) => void navigate({ search: { kind: k } })}
        className="max-w-full overflow-x-auto"
      />
      {q.error ? (
        <QueryError error={q.error} retry={() => void q.refetch()} className="" />
      ) : q.isPending ? (
        <div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-3">
          {[0, 1, 2].map((i) => (
            <Skeleton key={i} className="aspect-[16/12] rounded-xl" />
          ))}
        </div>
      ) : (
        <ul
          className="grid gap-4 sm:grid-cols-2 xl:grid-cols-3"
          aria-label={t("uikit.tab_starters")}
        >
          {(q.data?.starters ?? []).map((s) => (
            <StarterCard
              key={s.id}
              starter={s}
              scheme={scheme}
              onUse={can(project, "ui:write") ? () => setUse(s) : undefined}
            />
          ))}
        </ul>
      )}
      <CreateDialog
        open={!!use}
        onOpenChange={(o) => !o && setUse(null)}
        kind={(use?.kind as Kind) ?? kind}
        starter={use?.id}
      />
    </Page>
  );
}

function StarterCard({
  starter,
  scheme,
  onUse,
}: {
  starter: Starter;
  scheme: "light" | "dark";
  onUse?: () => void;
}) {
  const input = useMemo(
    () => ({
      item: `ui/${starter.kind}/starter-${starter.design}`,
      ref: "HEAD",
      files: Object.entries(starter.files).map(([path, content]) => ({ path, content })),
    }),
    [starter],
  );
  return (
    <li className="flex min-w-0 flex-col overflow-hidden rounded-xl border bg-card shadow-xs/5">
      <Thumb
        kind={starter.kind as Kind}
        label={t("uikit.thumbnail", { title: starter.title })}
        input={input}
        files={starter.files}
        scheme={scheme}
        meter
        className="border-b"
      />
      <div className="flex min-w-0 items-center gap-2 p-3">
        <span className="min-w-0 flex-1 truncate font-medium text-body">{starter.title}</span>
        {onUse && (
          <Button size="sm" variant="outline" onClick={onUse}>
            {t("uikit.use_starter")}
          </Button>
        )}
      </div>
    </li>
  );
}
