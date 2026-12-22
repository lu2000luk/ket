// In-app messages (08 `/messaging/in-app`, 05 §11.6): the env's banners, modals, slide-ins, tooltips, fullscreen
// takeovers, survey placements and custom messages, with their trigger, audience and state; create, publish, pause
// and archive.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Archive, PanelTop, Pause, Plus, Rocket } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import { F, label, useScope } from "@/components/marketing/shared";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { ConfirmDialog, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import {
  IN_APP_KINDS,
  type InAppKind,
  type InAppMessage,
  type InAppSpec,
  KEY_RE,
  STATUS_TONE,
} from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/in-app/")({
  head: () => ({ meta: [{ title: `${t("mk.in_app")} · Ket` }] }),
  component: InAppPage,
});

/** A trigger as one line: `$pageview where ctx.path…`, `screen Checkout`, `/pricing*`, `flag new-nav = b`. */
export function triggerText(
  tr: (InAppSpec["trigger"] & { manual?: boolean; variant?: string }) | undefined,
): string {
  if (!tr) return "—";
  const where = tr.where ? ` · ${tr.where}` : "";
  if (tr.event) return `${tr.event}${where}`;
  if (tr.screen) return `${t("mk.trig_screen")} ${tr.screen}${where}`;
  if (tr.url) return `${tr.url}${where}`;
  if (tr.flag) return `${t("mk.trig_flag")} ${tr.flag}${tr.variant ? ` = ${tr.variant}` : ""}`;
  if (tr.manual) return t("mk.trigger_manual");
  return "—";
}

/** The starting spec of a new message of `kind`. */
export function starterSpec(kind: InAppKind): InAppSpec {
  if (kind === "survey") return { trigger: { event: "$pageview" }, survey: "" };
  if (kind === "custom") return { trigger: { event: "$pageview" }, content: {} };
  return {
    trigger: { event: "$pageview" },
    content: {
      title: "",
      body: "",
      buttons: [{ label: "OK", action: { type: "dismiss" } }],
      ...(kind === "banner" ? { position: "top" } : {}),
    },
    frequency: { max_impressions: 1, dismiss_forever: true },
    priority: 50,
  };
}

function InAppPage() {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const write = can(project, "messaging:write");
  const send = can(project, "messaging:send");
  const [kind, setKind] = useState("all");
  const [creating, setCreating] = useState(false);
  const [archiving, setArchiving] = useState<InAppMessage | null>(null);
  const q = useOpPages<{ messages: InAppMessage[]; next: string | null }>("in_app.list", {
    env_id: env.id,
    limit: 100,
    ...(kind !== "all" ? { kind } : {}),
  });
  const publish = useSave("in_app.publish", undefined, t("mk.published"));
  const pause = useSave("in_app.pause", undefined, t("mk.paused"));
  const archive = useSave("in_app.archive", () => setArchiving(null), t("mk.archived"));
  if (!can(project, "messaging:read")) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.messages);
  const open = (m: InAppMessage) =>
    navigate({
      to: "/$org/$project/$env/messaging/in-app/$messageId",
      params: { org: org.slug, project: project.slug, env: env.slug, messageId: m.key },
    });

  const columns: Column<InAppMessage>[] = [
    {
      id: "key",
      header: t("mk.message"),
      title: (m) => m.key,
      cell: (m) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{m.spec.content?.title || m.key}</span>
          <span className="truncate font-mono text-meta text-muted-foreground">{m.key}</span>
        </span>
      ),
    },
    { id: "kind", header: t("mk.kind"), cell: (m) => label("kind", m.kind) },
    {
      id: "status",
      header: t("mk.status"),
      cell: (m) => <StatusBadge tone={STATUS_TONE[m.status]} label={label("status", m.status)} />,
    },
    {
      id: "trigger",
      header: t("mk.trigger"),
      hideable: true,
      cell: (m) => (
        <span className="truncate font-mono text-meta">{triggerText(m.spec.trigger)}</span>
      ),
    },
    {
      id: "audience",
      header: t("mk.audience"),
      hideable: true,
      cell: (m) =>
        m.spec.audience ? (
          <span className="truncate font-mono text-meta">{m.spec.audience}</span>
        ) : (
          <span className="text-muted-foreground">{t("mk.everyone")}</span>
        ),
    },
    {
      id: "priority",
      header: t("mk.priority"),
      numeric: true,
      hideable: true,
      cell: (m) => m.spec.priority ?? 0,
    },
    {
      id: "updated",
      header: t("mk.updated"),
      className: "whitespace-nowrap",
      hideable: true,
      cell: (m) => <Ago iso={m.updated_at} />,
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("mk.in_app")}
        actions={
          write && (
            <HideWhenEmpty>
              <Button onClick={() => setCreating(true)}>
                <Plus aria-hidden />
                {t("mk.new_message")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-in-app"
          lines={2}
          label={t("mk.in_app")}
          columns={columns}
          rows={rows}
          rowKey={(m) => m.id}
          rowActions={
            write
              ? (m) =>
                  m.status === "archived"
                    ? []
                    : [
                        send &&
                          m.status !== "live" && {
                            id: "publish",
                            label: t("mk.publish"),
                            icon: <Rocket aria-hidden />,
                            onSelect: () => publish.mutate({ env_id: env.id, key: m.key }),
                          },
                        m.status === "live" && {
                          id: "pause",
                          label: t("mk.pause"),
                          icon: <Pause aria-hidden />,
                          onSelect: () => pause.mutate({ env_id: env.id, key: m.key }),
                        },
                        {
                          id: "archive",
                          label: t("mk.archive"),
                          icon: <Archive aria-hidden />,
                          destructive: true,
                          confirm: "dialog",
                          onSelect: () => setArchiving(m),
                        },
                      ]
              : undefined
          }
          rowActionsLabel={(m) => t("mk.actions_of", { name: m.key })}
          loading={q.isPending}
          onOpen={open}
          paging={q}
          toolbar={
            <HideWhenEmpty>
              <Choice
                label={t("mk.all_kinds")}
                size="sm"
                value={kind}
                onChange={setKind}
                options={[
                  { value: "all", label: t("mk.all_kinds") },
                  ...IN_APP_KINDS.map((k) => ({ value: k, label: label("kind", k) })),
                ]}
              />
            </HideWhenEmpty>
          }
          empty={
            kind !== "all" ? (
              <EmptyState title={t("mk.no_match")} />
            ) : (
              <EmptyState
                firstRun
                icon={<PanelTop aria-hidden />}
                title={t("mk.in_app_empty")}
                action={
                  write && (
                    <Button onClick={() => setCreating(true)}>
                      <Plus aria-hidden />
                      {t("mk.new_message")}
                    </Button>
                  )
                }
              />
            )
          }
        />
      )}
      {creating && <CreateMessage onClose={() => setCreating(false)} onCreated={open} />}
      <ConfirmDialog
        open={!!archiving}
        onOpenChange={(o) => !o && setArchiving(null)}
        destructive
        title={t("mk.archive_message", { name: archiving?.key ?? "" })}
        description={t("mk.archive_message_body")}
        confirmLabel={t("mk.archive")}
        pending={archive.isPending}
        onConfirm={() => archiving && archive.mutate({ env_id: env.id, key: archiving.key })}
      />
    </Page>
  );
}

function CreateMessage({
  onClose,
  onCreated,
}: {
  onClose: () => void;
  onCreated: (m: InAppMessage) => void;
}) {
  const { env } = useScope();
  const [key, setKey] = useState("");
  const [kind, setKind] = useState<InAppKind>("modal");
  const create = useSave<InAppMessage>("in_app.create", onCreated, t("mk.message_created"));
  const ok = KEY_RE.test(key);
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="sm">
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (ok) create.mutate({ env_id: env.id, key, kind, spec: starterSpec(kind) });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("mk.new_message")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <F label={t("mk.key")} hint={t("mk.key_help")}>
              <Input
                value={key}
                required
                autoFocus
                className="font-mono"
                placeholder="upgrade-modal"
                onChange={(e) => setKey(e.target.value.trim().toLowerCase())}
              />
            </F>
            <F label={t("mk.kind")}>
              <Choice
                label={t("mk.kind")}
                className="w-full"
                value={kind}
                onChange={(v) => setKind(v as InAppKind)}
                options={IN_APP_KINDS.map((k) => ({ value: k, label: label("kind", k) }))}
              />
            </F>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ok} loading={create.isPending}>
              {t("mk.create")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
