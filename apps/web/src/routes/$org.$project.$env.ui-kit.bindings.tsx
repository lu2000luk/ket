// UI Kit bindings of this env (19 §11): which item serves each slot, its variant mapping and the version the env's
// deployed commit holds; unbind from the row.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { X } from "lucide-react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { SlotName, slotLabel } from "@/components/ui-kit/bind-dialog";
import { uiKitTabs } from "@/components/ui-kit/parts";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import type { UiBinding } from "@/lib/ui-kit";

export const Route = createFileRoute("/$org/$project/$env/ui-kit/bindings")({
  head: () => ({ meta: [{ title: `${t("uikit.tab_bindings")} · ${t("nav.ui_kit")} · Ket` }] }),
  component: Bindings,
});

/** "experiment exp_… · a → b" for a binding's variant map. */
function variantSummary(v: UiBinding["variants"]): string {
  if (!v) return "";
  const src =
    typeof v.experiment === "string" ? v.experiment : typeof v.flag === "string" ? v.flag : "";
  const map = (v.map ?? {}) as Record<string, string | null>;
  const pairs = Object.entries(map).map(([k, x]) => `${k} → ${x ?? t("uikit.base_files")}`);
  return [src, ...pairs].filter(Boolean).join(" · ");
}

function Bindings() {
  const { project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  // shortcut: one page of 100 bindings (slots are few: one per kind plus per-survey and per-message ones)
  const q = useOpQuery<{ bindings?: UiBinding[] }>("ui_kit.bindings", {
    env_id: env.id,
    limit: 100,
  });
  const unbind = useOpMutation<UiBinding>("ui_kit.unbind", {
    onSuccess: (b) => toast.success(t("uikit.unbound", { slot: slotLabel(b.slot ?? "") })),
    onError: (err) => toast.error(err),
  });
  if (!can(project, "ui:read")) return <NoAccess />;
  const deployer = can(project, "ui:deploy");
  const base = `/${params.org}/${params.project}/${params.env}`;
  const columns: Column<UiBinding>[] = [
    {
      id: "slot",
      header: t("uikit.slot"),
      cell: (b) => <SlotName slot={b.slot ?? ""} />,
      className: "min-w-40",
    },
    {
      id: "item",
      header: t("uikit.item"),
      cell: (b) => <span className="font-mono">{b.item_path ?? b.item_id}</span>,
      className: "min-w-48",
    },
    {
      id: "variants",
      header: t("uikit.ab_test"),
      cell: (b) => <span className="text-muted-foreground">{variantSummary(b.variants)}</span>,
    },
    {
      id: "version",
      header: t("uikit.version"),
      cell: (b) =>
        b.version_id ? (
          <span className="font-mono text-muted-foreground">{b.version_id}</span>
        ) : (
          <Badge variant="warning" size="sm">
            {t("uikit.builtin_shows")}
          </Badge>
        ),
    },
    { id: "updated", header: t("uikit.updated"), cell: (b) => <Ago iso={b.updated_at} /> },
    ...(deployer
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("uikit.unbind_slot", { slot: "" })}</span>,
            label: t("uikit.unbind_slot", { slot: "" }),
            sticky: true,
            hideable: false,
            cell: (b: UiBinding) => (
              <Button
                size="icon-xs"
                variant="ghost"
                aria-label={t("uikit.unbind_slot", { slot: slotLabel(b.slot ?? "") })}
                loading={unbind.isPending && unbind.variables?.slot === b.slot}
                onClick={(e) => {
                  e.stopPropagation();
                  unbind.mutate({ env_id: env.id, slot: b.slot ?? "" });
                }}
              >
                <X aria-hidden />
              </Button>
            ),
          } satisfies Column<UiBinding>,
        ]
      : []),
  ];
  return (
    <Page>
      <PageHeader title={t("nav.ui_kit")} tabs={uiKitTabs(base)} />
      {q.error ? (
        <QueryError error={q.error} retry={() => void q.refetch()} className="" />
      ) : (
        <DataGrid
          id="ui-kit-bindings"
          label={t("uikit.tab_bindings")}
          columns={columns}
          rows={q.data?.bindings}
          rowKey={(b) => b.slot ?? ""}
          loading={q.isPending}
          onOpen={(b) =>
            b.item_id &&
            void navigate({
              to: "/$org/$project/$env/ui-kit/$itemId",
              params: { ...params, itemId: b.item_id },
            })
          }
          empty={
            <EmptyState variant="no-results" title={t("uikit.no_bindings", { env: env.name })} />
          }
        />
      )}
    </Page>
  );
}
