// /settings/git -> Source (14 §8): where the project's scripts live, in Ket or on a forge. The forge's state (last
// sync, branches it could not follow, writes on their way), its settings, and the way there and back (move.tsx).
import { ArrowLeftRight, Cable, ExternalLink, RefreshCw, Settings2 } from "lucide-react";
import { useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { ErrorFix } from "@/components/error-fix";
import { kindLabel } from "@/components/kind-label";
import { useScope } from "@/components/scripts/parts";
import { Ago, type FieldSpec, SettingsForm } from "@/components/settings/kit";
import { QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { type ActionList, ActionMenu, ContextMenu, copyAction } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { forgeCommitUrl, forgeFileUrl, type GitSource, type MapRow } from "@/lib/forges";
import { t } from "@/lib/i18n";
import { type Out, shortSha } from "@/lib/scripts";
import { can } from "@/lib/session";
import { useDismissed } from "@/lib/sidebar";
import { toast } from "@/lib/toast";
import { BranchMap, cleanMap } from "./branch-map";
import { ConnectDialog, leftOver, MoveBackDialog, MoveProgress, useMove } from "./move";

export function SourceCard() {
  const { me, project } = useScope();
  const q = useOpQuery<Out<"git_source.get">>("git_source.get", {
    project_id: project.id,
  });
  const { move, live, isPending: movePending } = useMove();
  const [isDismissed, dismiss] = useDismissed(me.member.id);
  const [open, setOpen] = useState<"connect" | "back" | "settings" | null>(null);

  const source = q.data?.source ?? null;
  const forge = source?.mode === "forge" ? source : null;
  const deploys = project.environments.length > 0 && can(project, "scripts:deploy");
  const connects = deploys && can(project, "integrations:read");
  // where the move went is where the project is
  const there = (move?.direction === "to_forge") === !!forge;
  const failed = move?.status === "failed";
  // a failed move is over once the project got there another way; one with steps left stays until it is dismissed
  const shown =
    !!move &&
    (live || (((failed && !there) || leftOver(move).length > 0) && !isDismissed(move.id ?? "")));
  // the move just ended and the source is not read again yet
  const settling = move?.status === "done" && !there && q.isFetching;

  const sync = useSourceSync();
  const more: ActionList = forge
    ? [
        !!forge.web_url && {
          id: "open",
          label: t("forge.open_repo"),
          icon: <ExternalLink aria-hidden />,
          href: forge.web_url,
          newTab: true,
        },
        !!forge.web_url && copyAction("copy-url", t("menu.copy_url"), forge.web_url),
        !live &&
          deploys && {
            id: "back",
            label: t("move.to_ket_menu"),
            icon: <ArrowLeftRight aria-hidden />,
            onSelect: () => setOpen("back"),
          },
      ]
    : [];
  const menu: ActionList = live
    ? more
    : [
        !!forge &&
          deploys && {
            id: "sync",
            label: t("forge.sync"),
            icon: <RefreshCw aria-hidden />,
            onSelect: sync.run,
          },
        !!forge &&
          connects && {
            id: "settings",
            label: t("forge.settings"),
            icon: <Settings2 aria-hidden />,
            onSelect: () => setOpen("settings"),
          },
        !forge &&
          connects && {
            id: "connect",
            label: t("forge.connect_repo"),
            icon: <Cable aria-hidden />,
            onSelect: () => setOpen("connect"),
          },
        "separator",
        ...more,
      ];

  return (
    <ContextMenu actions={menu} render={<Card />}>
      <CardHeader className="flex flex-row flex-wrap items-center gap-2">
        <CardTitle className="me-auto">{t("forge.source")}</CardTitle>
        {forge && !live && deploys && (
          <>
            <Button size="sm" variant="outline" loading={sync.isPending} onClick={sync.run}>
              <RefreshCw aria-hidden />
              {t("forge.sync")}
            </Button>
            {connects && (
              <Button size="sm" variant="outline" onClick={() => setOpen("settings")}>
                <Settings2 aria-hidden />
                {t("forge.settings")}
              </Button>
            )}
            <ActionMenu size="icon-sm" label={t("forge.more")} actions={more} />
          </>
        )}
      </CardHeader>
      <CardPanel className="flex flex-col gap-4">
        {q.isError ? (
          <QueryError error={q.error} retry={() => q.refetch()} className="" />
        ) : q.isPending || movePending || settling ? (
          <Skeleton className="h-14 w-full" />
        ) : shown ? (
          <MoveProgress
            move={move}
            action={
              !live && (
                <>
                  <Button size="sm" variant="ghost" onClick={() => dismiss(move.id ?? "")}>
                    {t("move.dismiss")}
                  </Button>
                  {failed && connects && (
                    <Button
                      size="sm"
                      onClick={() => setOpen(move.direction === "to_ket" ? "back" : "connect")}
                    >
                      {t("move.again")}
                    </Button>
                  )}
                </>
              )
            }
          />
        ) : null}
        {!q.isPending &&
          !q.isError &&
          !movePending &&
          !settling &&
          !live &&
          (forge ? (
            <ForgeState source={forge} />
          ) : shown && failed ? null : (
            <div className="flex flex-wrap items-center gap-3">
              <span className="me-auto text-body">{t("forge.in_ket")}</span>
              {connects && (
                <Button variant="outline" onClick={() => setOpen("connect")}>
                  <Cable aria-hidden />
                  {t("forge.connect_repo")}
                </Button>
              )}
            </div>
          ))}
      </CardPanel>
      {open === "connect" && <ConnectDialog source={source} onClose={() => setOpen(null)} />}
      {open === "back" && forge && <MoveBackDialog source={forge} onClose={() => setOpen(null)} />}
      {open === "settings" && forge && (
        <SettingsDialog source={forge} onClose={() => setOpen(null)} />
      )}
    </ContextMenu>
  );
}

/** Follow the forge now, and say what came of it. */
export function useSourceSync() {
  const { project } = useScope();
  const sync = useOpMutation<Out<"git_source.sync">>("git_source.sync", {
    onSuccess: (r) => {
      const refused = (r.refs ?? []).filter((x) => x.status === "ng").length;
      if (r.status === "error") toast.error(new Error(r.error ?? ""), t("forge.sync_failed"));
      else if (r.status !== "ok") toast.success(t("forge.sync_queued"));
      else if (refused)
        toast.error(
          new Error(t("forge.sync_refused_body")),
          t("forge.sync_refused", { n: refused }),
        );
      else toast.success(t("forge.synced"));
    },
    onError: (e) => toast.error(e, t("forge.sync_failed")),
  });
  return { ...sync, run: () => sync.mutate({ project_id: project.id, wait: true }) };
}

/** The repository's name with its logo, linking to it. */
export function RepoLink({ source }: { source: GitSource }) {
  const name = (
    <>
      <span className="shrink-0 [&_svg]:size-4">{kindIcon(source.kind ?? "")}</span>
      <span className="truncate">{source.repository}</span>
    </>
  );
  const cls = "inline-flex min-w-0 max-w-full items-center gap-2 font-medium font-mono text-mono";
  return source.web_url ? (
    <a
      href={source.web_url}
      target="_blank"
      rel="noreferrer"
      className={`${cls} rounded-sm underline-offset-4 outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring`}
    >
      {name}
    </a>
  ) : (
    <span className={cls}>{name}</span>
  );
}

export function SyncState({ source }: { source: GitSource }) {
  return (
    <span className="inline-flex items-center gap-2 text-meta text-muted-foreground">
      <StatusBadge
        status={source.status}
        label={t(
          source.status === "error"
            ? "forge.state_error"
            : source.status === "new"
              ? "forge.state_new"
              : "forge.state_ok",
        )}
      />
      {source.last_sync_at && <Ago at={source.last_sync_at} />}
    </span>
  );
}

function ForgeState({ source }: { source: GitSource }) {
  const errors = [source.last_error, source.pulls_error, source.checks_error].filter(
    (e): e is string => !!e,
  );
  const branches = source.branches ?? [];
  const writes = source.writes ?? [];
  const page = (branch: string | null | undefined): ActionList => {
    const href = branch ? forgeFileUrl(source, branch, "", true) : null;
    return [
      !!href && {
        id: "open",
        label: t("forge.view_on", { forge: kindLabel("forge", source.kind ?? "") }),
        icon: <ExternalLink aria-hidden />,
        href,
        newTab: true,
      },
      !!branch && copyAction("copy-name", t("menu.copy_name"), branch),
    ];
  };
  const branchActions = (b: (typeof branches)[number]): ActionList => {
    const commit = b.sha ? forgeCommitUrl(source, b.sha) : null;
    return [
      ...page(b.forge),
      !!commit && {
        id: "commit",
        label: t("forge.commit_link"),
        icon: <ExternalLink aria-hidden />,
        href: commit,
        newTab: true,
      },
      !!b.sha && copyAction("copy-commit", t("menu.copy_commit"), b.sha),
      !!b.error && copyAction("copy-error", t("forge.copy_error"), b.error),
    ];
  };
  return (
    <>
      <div className="flex flex-wrap items-center gap-x-4 gap-y-2">
        <RepoLink source={source} />
        <SyncState source={source} />
      </div>
      {errors.map((e) => (
        <Alert key={e} variant="error">
          <AlertDescription className="text-foreground">{e}</AlertDescription>
        </Alert>
      ))}
      {branches.length > 0 && (
        <ul
          aria-label={t("forge.branches")}
          className="max-h-60 overflow-auto rounded-lg border text-body"
        >
          {branches.map((b) => (
            <ContextMenu
              actions={branchActions(b)}
              render={<li />}
              key={b.forge}
              className="flex min-h-9 flex-wrap items-center gap-x-3 gap-y-0.5 border-b px-3 py-1.5 last:border-b-0"
            >
              <span className="min-w-0 truncate font-mono text-mono">{b.forge}</span>
              {b.local !== b.forge && (
                <span className="min-w-0 truncate text-muted-foreground">
                  →{" "}
                  {b.local?.startsWith("env/") ? (
                    t("forge.to_env", { env: b.local.slice(4) })
                  ) : (
                    <span className="font-mono text-mono">{b.local}</span>
                  )}
                </span>
              )}
              <span className="ms-auto shrink-0 font-mono text-gray-600 text-mono">
                {shortSha(b.sha ?? undefined)}
              </span>
              {b.error && (
                <span className="basis-full break-words text-destructive-foreground text-meta">
                  {b.error}
                </span>
              )}
            </ContextMenu>
          ))}
        </ul>
      )}
      {writes.length > 0 && (
        <ul aria-label={t("forge.writes")} className="flex flex-col gap-1.5 text-body">
          {writes.map((w) => (
            <ContextMenu
              actions={[
                ...page(w.branch),
                !!w.error && copyAction("copy-error", t("forge.copy_error"), w.error),
              ]}
              render={<li />}
              key={w.id}
              className="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5"
            >
              <StatusBadge
                status={w.status}
                label={t(w.status === "failed" ? "forge.write_failed" : "forge.write_waiting")}
              />
              <span className="min-w-0 truncate">{w.message?.split("\n")[0]}</span>
              <span className="font-mono text-mono text-muted-foreground">{w.branch}</span>
              {w.error && (
                <span className="basis-full break-words text-meta text-muted-foreground">
                  {w.error}
                </span>
              )}
            </ContextMenu>
          ))}
        </ul>
      )}
    </>
  );
}

const options = (values: string[], key: string) =>
  values.map((value) => ({ value, label: t(`${key}_${value}` as "forge.settings") }));

/** The settings beside the branch map, the rare ones behind their chips while they hold the default. */
function settingFields(source: GitSource): FieldSpec[] {
  // a value of its own shows at once, the default waits behind its chip
  const rare = (name: keyof GitSource, usual: unknown) => ({ optional: source[name] === usual });
  const number = (name: keyof GitSource, usual: number, min: number, max: number): FieldSpec => ({
    name,
    label: t(`forge.${name}` as "forge.settings"),
    help: t(`forge.${name}_help` as "forge.settings"),
    kind: "number",
    min,
    max,
    step: 1,
    placeholder: String(usual),
    ...rare(name, usual),
  });
  return [
    {
      name: "protected",
      label: t("forge.protected"),
      kind: "select",
      options: options(["pull_request", "refuse"], "forge.protected"),
    },
    {
      name: "deploy_approval",
      label: t("forge.approval"),
      kind: "select",
      options: options(["forge_or_ket", "ket", "forge"], "forge.approval"),
    },
    { name: "checks", label: t("forge.checks"), kind: "bool" },
    { name: "delete_branches", label: t("forge.delete_branches"), kind: "bool" },
    {
      name: "write_via",
      label: t("forge.write_via"),
      help: t("forge.write_via_help"),
      kind: "select",
      options: options(["auto", "push", "api"], "forge.write"),
    },
    {
      name: "match_email",
      label: t("forge.match_email"),
      help: t("forge.match_email_help"),
      kind: "select",
      options: options(["verified", "any", "off"], "forge.match"),
    },
    {
      name: "path_prefix",
      label: t("forge.path_prefix"),
      help: t("forge.path_prefix_help"),
      kind: "text",
      placeholder: "ket",
      ...rare("path_prefix", ""),
    },
    {
      name: "branch_prefix",
      label: t("forge.branch_prefix"),
      help: t("forge.branch_prefix_help"),
      kind: "text",
      placeholder: "ket/",
      ...rare("branch_prefix", "ket/"),
    },
    number("poll_seconds", 60, 0, 86_400),
    number("pr_poll_seconds", 300, 0, 86_400),
    number("write_timeout_s", 60, 5, 300),
    number("fetch_timeout_s", 600, 30, 3600),
    number("max_fetch_mib", 200, 10, 2000),
    number("test_timeout_s", 120, 5, 600),
    number("alert_after", 3, 1, 1000),
    number("write_log_days", 90, 1, 3650),
  ];
}

function SettingsDialog({ source, onClose }: { source: GitSource; onClose: () => void }) {
  const { project } = useScope();
  const [map, setMap] = useState<MapRow[]>(source.branch_map ?? []);
  const save = useOpMutation("git_source.update", {
    onSuccess: () => {
      toast.success(t("settings.saved"));
      onClose();
    },
  });
  // a rare field with its default starts empty behind its chip
  const fields = settingFields(source);
  const value = Object.fromEntries(
    fields.map((f) => [f.name, f.optional ? undefined : source[f.name as keyof GitSource]]),
  );
  const next = cleanMap(map);
  const changed = JSON.stringify(next) !== JSON.stringify(cleanMap(source.branch_map ?? []));
  return (
    <Dialog open onOpenChange={(o) => !o && !save.isPending && onClose()}>
      <DialogPopup className="max-w-2xl">
        <DialogHeader>
          <DialogTitle>{t("forge.source_settings")}</DialogTitle>
        </DialogHeader>
        <SettingsForm
          dialog
          fields={fields}
          value={value}
          pending={save.isPending}
          extra={changed ? { branch_map: next } : {}}
          onSave={(changes) => save.mutate({ project_id: project.id, ...changes })}
        >
          <BranchMap
            rows={map}
            onChange={setMap}
            sample={(source.branches ?? []).map((b) => b.forge ?? "")}
          />
          <ErrorFix error={save.error} className="text-body" />
        </SettingsForm>
      </DialogPopup>
    </Dialog>
  );
}
