// Channels (08 `/messaging/channels`, 05 §11.4, R-28): the env's channel connections (the six email providers,
// script providers, webhook, Slack, Discord) with connect, edit, test, default and remove. Forms come from each
// provider's config schema (components/marketing/channel-forms.tsx).
import { createFileRoute } from "@tanstack/react-router";
import { Plus, RadioTower } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago, Mono } from "@/components/detail";
import { ConnectChannelDialog, ConnectionSheet } from "@/components/marketing/channel-forms";
import {
  label,
  ProviderLabel,
  RowMenu,
  useProviders,
  useScope,
} from "@/components/marketing/shared";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { MenuItem, MenuSeparator } from "@/components/ui/menu";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import type { Connection } from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/channels")({
  head: () => ({ meta: [{ title: `${t("mk.channels")} · Ket` }] }),
  component: ChannelsPage,
});

function ChannelsPage() {
  const { project, env } = useScope();
  const admin = can(project, "messaging:admin");
  const providers = useProviders();
  const q = useOpPages<{ connections: Connection[]; next: string | null }>("channels.list", {
    env_id: env.id,
    limit: 100,
  });
  const [connecting, setConnecting] = useState(false);
  const [open, setOpen] = useState<Connection | null>(null);
  const [removing, setRemoving] = useState<Connection | null>(null);
  const update = useSave("channels.update", undefined, t("mk.default_set"));
  const remove = useSave("channels.remove", () => setRemoving(null), t("mk.channel_removed"));
  if (!can(project, "messaging:read")) return <NoAccess />;
  const list = providers.data?.providers ?? [];
  const rows = q.data?.pages.flatMap((p) => p.connections);

  const columns: Column<Connection>[] = [
    {
      id: "name",
      header: t("mk.name"),
      title: (c) => c.name,
      cell: (c) => (
        <span className="flex min-w-0 items-center gap-2">
          <span className="truncate font-medium">{c.name}</span>
          {c.is_default && (
            <span className="shrink-0 rounded-sm bg-muted px-1.5 text-micro text-muted-foreground">
              {t("mk.default")}
            </span>
          )}
        </span>
      ),
    },
    {
      id: "provider",
      header: t("mk.provider"),
      cell: (c) => <ProviderLabel provider={c.provider} providers={list} />,
    },
    { id: "channel", header: t("mk.channel"), cell: (c) => label("channel", c.channel) },
    {
      id: "from",
      header: t("mk.sender"),
      hideable: true,
      cell: (c) =>
        typeof c.config.from === "string" ? (
          <Mono copy={false}>{c.config.from}</Mono>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "status",
      header: t("mk.status"),
      cell: (c) =>
        c.verified_at ? (
          <StatusBadge tone="success" label={t("mk.verified")} />
        ) : (
          <StatusBadge tone="neutral" label={t("mk.unverified")} />
        ),
    },
    {
      id: "updated",
      header: t("mk.updated"),
      className: "whitespace-nowrap",
      hideable: true,
      cell: (c) => <Ago iso={c.updated_at} />,
    },
    {
      id: "menu",
      header: <span className="sr-only">{t("mk.actions")}</span>,
      className: "w-10",
      cell: (c) =>
        admin && (
          <RowMenu label={t("mk.actions_of", { name: c.name })}>
            <MenuItem onClick={() => setOpen(c)}>{t("mk.edit_and_test")}</MenuItem>
            {!c.is_default && (
              <MenuItem
                onClick={() => update.mutate({ env_id: env.id, id: c.id, is_default: true })}
              >
                {t("mk.make_default")}
              </MenuItem>
            )}
            <MenuSeparator />
            <MenuItem variant="destructive" onClick={() => setRemoving(c)}>
              {t("mk.remove")}
            </MenuItem>
          </RowMenu>
        ),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("mk.channels")}
        actions={
          admin && (
            <HideWhenEmpty>
              <Button onClick={() => setConnecting(true)} disabled={!providers.data}>
                <Plus aria-hidden />
                {t("mk.connect_channel")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-channels"
          label={t("mk.channels")}
          columns={columns}
          rows={rows}
          rowKey={(c) => c.id}
          loading={q.isPending}
          onOpen={setOpen}
          paging={q}
          empty={
            <EmptyState
              firstRun
              icon={<RadioTower aria-hidden />}
              title={t("mk.channels_empty")}
              action={
                admin && (
                  <Button onClick={() => setConnecting(true)} disabled={!providers.data}>
                    <Plus aria-hidden />
                    {t("mk.connect_channel")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {connecting && list.length > 0 && (
        <ConnectChannelDialog providers={list} onClose={() => setConnecting(false)} />
      )}
      {open && (
        <ConnectionSheet
          key={open.id}
          connection={rows?.find((r) => r.id === open.id) ?? open}
          providers={list}
          onClose={() => setOpen(null)}
        />
      )}
      <ConfirmDialog
        open={!!removing}
        onOpenChange={(o) => !o && setRemoving(null)}
        destructive
        title={t("mk.remove_channel", { name: removing?.name ?? "" })}
        description={t("mk.remove_channel_body")}
        confirmLabel={t("mk.remove")}
        pending={remove.isPending}
        onConfirm={() => removing && remove.mutate({ env_id: env.id, id: removing.id })}
      />
    </Page>
  );
}
