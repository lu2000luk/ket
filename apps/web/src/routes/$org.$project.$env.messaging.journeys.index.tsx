// Journeys (08 `/messaging/journeys`, 05 §11): the env's triggered journeys with their status and live version;
// create one (it opens in the builder), pause, resume and archive.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { Archive, Pause, Play, Plus, Workflow } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import { derivedKey, F, NameKeyFields, useScope } from "@/components/marketing/shared";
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
import { useOpPages } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
import { emptyGraph, type Journey, TRIGGERS } from "@/lib/journeys";
import { KEY_RE, STATUS_TONE } from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/journeys/")({
  head: () => ({ meta: [{ title: `${t("journeys.title")} · Ket` }] }),
  component: JourneysPage,
});

function JourneysPage() {
  const { org, project, env } = useScope();
  const navigate = useNavigate();
  const write = can(project, "messaging:write");
  const [status, setStatus] = useState("all");
  const [creating, setCreating] = useState(false);
  const [archiving, setArchiving] = useState<Journey | null>(null);
  const q = useOpPages<{ journeys: Journey[]; next: string | null }>("journeys.list", {
    env_id: env.id,
    limit: 100,
    ...(status !== "all" ? { status } : {}),
  });
  const pause = useSave("journeys.pause", undefined, t("mk.paused"));
  const resume = useSave("journeys.resume", undefined, t("journeys.resumed"));
  const archive = useSave("journeys.archive", () => setArchiving(null), t("mk.archived"));
  if (!can(project, "messaging:read")) return <NoAccess />;
  // broadcasts are journeys too; they have their own pages
  const rows = q.data?.pages.flatMap((p) => p.journeys).filter((j) => j.kind !== "broadcast");
  const open = (j: Journey) =>
    navigate({
      to: "/$org/$project/$env/messaging/journeys/$journeyId",
      params: { org: org.slug, project: project.slug, env: env.slug, journeyId: j.key },
    });

  const columns: Column<Journey>[] = [
    {
      id: "name",
      header: t("journeys.journey"),
      title: (j) => j.name,
      cell: (j) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{j.name}</span>
          <span className="truncate font-mono text-meta text-muted-foreground">{j.key}</span>
        </span>
      ),
    },
    {
      id: "status",
      header: t("mk.status"),
      cell: (j) => (
        <StatusBadge
          tone={STATUS_TONE[j.status]}
          label={t(`journeys.status_${j.status}` as MessageKey)}
        />
      ),
    },
    {
      id: "trigger",
      header: t("journeys.trigger"),
      hideable: true,
      cell: (j) => {
        const tr = j.draft?.trigger as { type?: string; event?: string } | undefined;
        return (
          <span className="truncate">
            {t(`journeys.trigger_${tr?.type ?? "api"}` as MessageKey)}
            {tr?.event && (
              <span className="ms-1.5 font-mono text-meta text-muted-foreground">{tr.event}</span>
            )}
          </span>
        );
      },
    },
    {
      id: "nodes",
      header: t("journeys.nodes"),
      numeric: true,
      hideable: true,
      cell: (j) => Object.keys(j.draft?.nodes ?? {}).length,
    },
    {
      id: "version",
      header: t("journeys.live_version"),
      numeric: true,
      hideable: true,
      cell: (j) => (j.live_version == null ? "—" : `v${j.live_version}`),
    },
    {
      id: "updated",
      header: t("mk.updated"),
      className: "whitespace-nowrap",
      hideable: true,
      cell: (j) => <Ago iso={j.updated_at} />,
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("journeys.title")}
        actions={
          write && (
            <HideWhenEmpty>
              <Button onClick={() => setCreating(true)}>
                <Plus aria-hidden />
                {t("journeys.new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-journeys"
          lines={2}
          label={t("journeys.title")}
          columns={columns}
          rows={rows}
          rowKey={(j) => j.id}
          rowActions={
            write
              ? (j) =>
                  j.status === "archived"
                    ? []
                    : [
                        j.status === "live" && {
                          id: "pause",
                          label: t("mk.pause"),
                          icon: <Pause aria-hidden />,
                          onSelect: () => pause.mutate({ env_id: env.id, id: j.id }),
                        },
                        j.status === "paused" && {
                          id: "resume",
                          label: t("journeys.resume"),
                          icon: <Play aria-hidden />,
                          onSelect: () => resume.mutate({ env_id: env.id, id: j.id }),
                        },
                        {
                          id: "archive",
                          label: t("mk.archive"),
                          icon: <Archive aria-hidden />,
                          destructive: true,
                          confirm: "dialog",
                          onSelect: () => setArchiving(j),
                        },
                      ]
              : undefined
          }
          rowActionsLabel={(j) => t("mk.actions_of", { name: j.name })}
          loading={q.isPending}
          onOpen={open}
          paging={q}
          toolbar={
            <HideWhenEmpty>
              <Choice
                label={t("journeys.all_statuses")}
                size="sm"
                value={status}
                onChange={setStatus}
                options={[
                  { value: "all", label: t("journeys.all_statuses") },
                  ...["draft", "live", "paused", "archived"].map((s) => ({
                    value: s,
                    label: t(`journeys.status_${s}` as MessageKey),
                  })),
                ]}
              />
            </HideWhenEmpty>
          }
          empty={
            status !== "all" ? (
              <EmptyState title={t("mk.no_match")} />
            ) : (
              <EmptyState
                firstRun
                icon={<Workflow aria-hidden />}
                title={t("journeys.empty")}
                action={
                  write && (
                    <Button onClick={() => setCreating(true)}>
                      <Plus aria-hidden />
                      {t("journeys.new")}
                    </Button>
                  )
                }
              />
            )
          }
        />
      )}
      {creating && <CreateJourney onClose={() => setCreating(false)} onCreated={open} />}
      <ConfirmDialog
        open={!!archiving}
        onOpenChange={(o) => !o && setArchiving(null)}
        destructive
        title={t("journeys.archive_title", { name: archiving?.name ?? "" })}
        description={t("journeys.archive_body")}
        confirmLabel={t("mk.archive")}
        pending={archive.isPending}
        onConfirm={() => archiving && archive.mutate({ env_id: env.id, id: archiving.id })}
      />
    </Page>
  );
}

function CreateJourney({
  onClose,
  onCreated,
}: {
  onClose: () => void;
  onCreated: (j: Journey) => void;
}) {
  const { env } = useScope();
  const [name, setName] = useState("");
  const [key, setKey] = useState("");
  const [touched, setTouched] = useState(false);
  const [trigger, setTrigger] = useState("event");
  const create = useSave<Journey>("journeys.create", onCreated, null);
  const k = derivedKey(name, key, touched);
  const ok = name.trim() !== "" && KEY_RE.test(k);
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="sm">
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (!ok) return;
            const draft = emptyGraph();
            draft.trigger = trigger === "event" ? { type: "event", event: "" } : { type: trigger };
            create.mutate({ env_id: env.id, key: k, name: name.trim(), draft });
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("journeys.new")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <NameKeyFields
              name={name}
              setName={setName}
              keyValue={key}
              setKey={setKey}
              touched={touched}
              setTouched={setTouched}
            />
            <F label={t("journeys.trigger_type")}>
              <Choice
                label={t("journeys.trigger_type")}
                className="w-full"
                value={trigger}
                onChange={setTrigger}
                options={TRIGGERS.filter((x) => x !== "broadcast").map((x) => ({
                  value: x,
                  label: t(`journeys.trigger_${x}` as MessageKey),
                }))}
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
