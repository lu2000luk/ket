// /settings/git (08 §2.5, 03 §21): the project repo (clone URL, credential help), env branches (head vs
// deployed, ahead, protected, pending request, promote), free branches, protected patterns, history, and linked
// remotes (GitHub / Gitea / GitLab: URL, token secret, branch map, auto-deploy, sync). Above them where the scripts
// live: Ket or a forge (components/forges/source-card.tsx).

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { ArrowUpFromLine, Pencil, RefreshCw, Trash2, Unlink } from "lucide-react";
import { type FormEvent, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { ErrorFix } from "@/components/error-fix";
import { useSourceReady } from "@/components/forges/source-banner";
import { SourceCard } from "@/components/forges/source-card";
import { KindLabel, kindOptions } from "@/components/kind-label";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import {
  ChoiceField,
  EnvLink,
  Json,
  Page,
  PageHeader,
  StatusBadge,
  When,
} from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { ActionRow, copyAction } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Textarea } from "@/components/ui/textarea";
import { invalidateOp, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { gitKindFromUrl, isEnvBranch, type Out, shortSha } from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/settings/git")({
  component: GitSettings,
});

type Remote = Out<"git_remotes.get">;

function GitSettings() {
  const { project } = Route.useRouteContext();
  const repo = useOpQuery<Out<"git_repos.get">>("git_repos.get", { project_id: project.id });
  const ready = useSourceReady();
  if (repo.isError) return <QueryError error={repo.error} retry={() => repo.refetch()} />;
  return (
    <Page>
      <PageHeader
        title={t("git.title")}
        actions={<EnvLink to="/git">{t("repo.browse")}</EnvLink>}
      />
      <AgentChangeLine type="git_settings" op="git_settings.*" />
      {!repo.data || !ready ? (
        <Skeleton className="h-40 w-full" />
      ) : (
        <>
          <SourceCard />
          <RepoCard repo={repo.data} />
          <EnvBranches repo={repo.data} />
          <Branches />
          <Protection repo={repo.data} />
          <Remotes />
          <History branch={repo.data.default_branch ?? "main"} />
        </>
      )}
    </Page>
  );
}

function RepoCard({ repo }: { repo: Out<"git_repos.get"> }) {
  const url = `${globalThis.location?.origin ?? ""}${repo.clone_path ?? ""}`;
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("git.clone")}</CardTitle>
        <CardDescription>{t("git.credentials_help")}</CardDescription>
      </CardHeader>
      <CardPanel className="flex items-center gap-2">
        <Input
          readOnly
          value={`git clone ${url}`}
          aria-label={t("git.clone")}
          className="font-mono"
        />
        <Button
          variant="outline"
          onClick={() =>
            void navigator.clipboard
              ?.writeText(`git clone ${url}`)
              .then(() => toast.success(t("git.copied")))
          }
        >
          {t("git.copy")}
        </Button>
      </CardPanel>
    </Card>
  );
}

function EnvBranches({ repo }: { repo: Out<"git_repos.get"> }) {
  const { project } = Route.useRouteContext();
  const qc = useQueryClient();
  const [promote, setPromote] = useState<{ envId: string; name: string } | null>(null);
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("git.env_branches")}</CardTitle>
        <CardDescription>{t("git.env_branches_body")}</CardDescription>
      </CardHeader>
      <CardPanel>
        <Table aria-label={t("git.env_branches")}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("git.branch")}</TableHead>
              <TableHead>{t("git.head")}</TableHead>
              <TableHead>{t("git.deployed")}</TableHead>
              <TableHead>{t("git.ahead")}</TableHead>
              <TableHead>{t("git.protection")}</TableHead>
              <TableHead>
                <span className="sr-only">{t("versions.actions")}</span>
              </TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {(repo.envs ?? []).map((e) => (
              <ActionRow
                key={e.env_id}
                actions={[
                  can(project, "scripts:deploy") && {
                    id: "promote",
                    label: t("git.promote_into", { env: e.slug ?? "" }),
                    icon: <ArrowUpFromLine aria-hidden />,
                    onSelect: () => setPromote({ envId: e.env_id ?? "", name: e.slug ?? "" }),
                  },
                ]}
                menu={[
                  copyAction("copy-name", t("menu.copy_name"), e.branch ?? ""),
                  !!e.head && copyAction("copy-commit", t("menu.copy_commit"), e.head),
                ]}
              >
                <TableCell className="font-mono text-xs">{e.branch}</TableCell>
                <TableCell className="font-mono text-xs">{shortSha(e.head)}</TableCell>
                <TableCell className="font-mono text-xs">{shortSha(e.deployed)}</TableCell>
                <TableCell>
                  {e.ahead ? (
                    <Badge variant="warning">{t("git.ahead_n", { n: e.ahead })}</Badge>
                  ) : (
                    "0"
                  )}
                  {e.pending_request_id && (
                    <EnvLink
                      to={`/deploy-requests/${e.pending_request_id}`}
                      className="ms-2 text-xs underline"
                    >
                      {t("git.pending_request")}
                    </EnvLink>
                  )}
                </TableCell>
                <TableCell>{e.protected ? t("git.protected") : t("git.unprotected")}</TableCell>
              </ActionRow>
            ))}
          </TableBody>
        </Table>
        {promote && (
          <PromoteDialog
            target={promote}
            sources={(repo.envs ?? [])
              .filter((e) => e.env_id !== promote.envId)
              .map((e) => e.branch ?? "")}
            onClose={async () => {
              setPromote(null);
              await invalidateOp(qc, "git_repos.get");
            }}
          />
        )}
      </CardPanel>
    </Card>
  );
}

function PromoteDialog({
  target,
  sources,
  onClose,
}: {
  target: { envId: string; name: string };
  sources: string[];
  onClose: () => void;
}) {
  const api = useApi();
  const [from, setFrom] = useState(sources[0] ?? "main");
  const [canary, setCanary] = useState("");
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState(false);
  const [result, setResult] = useState<Out<"git_branches.promote"> | null>(null);
  const [error, setError] = useState<unknown>(null);
  async function submit(e: FormEvent) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      setResult(
        await api.op<Out<"git_branches.promote">>("git_branches.promote", {
          env_id: target.envId,
          from,
          ...(canary ? { canary: Number(canary) } : {}),
          ...(message ? { message } : {}),
        }),
      );
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("git.promote_title", { env: target.name })}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            <Field>
              <FieldLabel>{t("git.promote_from")}</FieldLabel>
              <Input value={from} onChange={(e) => setFrom(e.target.value)} required />
              <FieldDescription>
                {t("git.promote_from_body", { list: sources.join(", ") })}
              </FieldDescription>
            </Field>
            <OptionalFields>
              <OptionalField label={t("git.canary_percent")}>
                <Field>
                  <FieldLabel>{t("git.canary_percent")}</FieldLabel>
                  <Input
                    type="number"
                    min={1}
                    max={99}
                    value={canary}
                    onChange={(e) => setCanary(e.target.value)}
                  />
                </Field>
              </OptionalField>
              <OptionalField label={t("deploy.reason")}>
                <Field>
                  <FieldLabel>{t("deploy.reason")}</FieldLabel>
                  <Input value={message} onChange={(e) => setMessage(e.target.value)} />
                </Field>
              </OptionalField>
            </OptionalFields>
            <ErrorFix error={error} className="text-sm" />
            {result && (
              <div className="text-sm" role="status">
                {!result.forge?.pull_request && <StatusBadge status={result.status} />}{" "}
                {result.reason}
                <ul className="mt-1 text-xs">
                  {(result.messages ?? []).map((m) => (
                    <li key={m}>{m}</li>
                  ))}
                </ul>
                {result.forge?.pull_request?.url && (
                  <a
                    href={result.forge.pull_request.url}
                    target="_blank"
                    rel="noreferrer"
                    className="underline"
                  >
                    {t("repo.pr_open")}
                  </a>
                )}
                {result.deploy_request_id && (
                  <EnvLink to={`/deploy-requests/${result.deploy_request_id}`}>
                    {t("git.pending_request")}
                  </EnvLink>
                )}
              </div>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.close")}</DialogClose>
            <Button type="submit" loading={busy}>
              {t("git.promote")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

function Branches() {
  const { project } = Route.useRouteContext();
  const qc = useQueryClient();
  const refs = useOpQuery<Out<"git_refs.list">>("git_refs.list", {
    project_id: project.id,
    prefix: "refs/heads/",
    limit: 200,
  });
  const [name, setName] = useState("");
  const [from, setFrom] = useState("main");
  const create = useOpMutation("git_branches.create", {
    onSuccess: async () => {
      setName("");
      await invalidateOp(qc, "git_refs.list");
    },
    onError: (e) => toast.error(e),
  });
  const restore = useOpMutation("git_branches.create", {
    onSuccess: () => invalidateOp(qc, "git_refs.list"),
    onError: (e) => toast.error(e),
  });
  const remove = useOpMutation("git_branches.delete", {
    onSuccess: () => invalidateOp(qc, "git_refs.list"),
    onError: (e) => toast.error(e),
  });
  const write = can(project, "scripts:write");
  const free = (refs.data?.refs ?? []).filter(
    (r) => !isEnvBranch((r.name ?? "").replace("refs/heads/", "")),
  );
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("git.branches")}</CardTitle>
        <CardDescription>{t("git.branches_body")}</CardDescription>
      </CardHeader>
      <CardPanel className="flex flex-col gap-3">
        {refs.isError ? (
          <QueryError error={refs.error} />
        ) : refs.isPending ? (
          <Skeleton className="h-40 w-full" />
        ) : (
          <Table aria-label={t("git.branches")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("git.branch")}</TableHead>
                <TableHead>{t("git.head")}</TableHead>
                <TableHead>{t("git.updated")}</TableHead>
                <TableHead>
                  <span className="sr-only">{t("versions.actions")}</span>
                </TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {free.map((r) => {
                const b = (r.name ?? "").replace("refs/heads/", "");
                return (
                  <ActionRow
                    key={r.name}
                    actions={[
                      write && {
                        id: "delete",
                        label: t("git.delete"),
                        name: t("git.delete_branch", { name: b }),
                        icon: <Trash2 aria-hidden />,
                        destructive: true,
                        confirm: "undo",
                        onSelect: () =>
                          remove.mutate(
                            { project_id: project.id, name: b },
                            {
                              onSuccess: () =>
                                toast.undo(t("repo.branch_deleted", { name: b }), () =>
                                  restore.mutate({ project_id: project.id, name: b, from: r.sha }),
                                ),
                            },
                          ),
                      },
                    ]}
                    menu={[
                      copyAction("copy-name", t("menu.copy_name"), b),
                      !!r.sha && copyAction("copy-commit", t("menu.copy_commit"), r.sha),
                    ]}
                  >
                    <TableCell className="font-mono text-xs">{b}</TableCell>
                    <TableCell className="font-mono text-xs">{shortSha(r.sha)}</TableCell>
                    <TableCell className="text-xs">
                      <When at={r.updated_at} /> · {r.updated_by}
                    </TableCell>
                  </ActionRow>
                );
              })}
            </TableBody>
          </Table>
        )}
        {write && (
          <form
            className="flex items-end gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              create.mutate({ project_id: project.id, name, from });
            }}
          >
            <Field>
              <FieldLabel>{t("editor.branch_name")}</FieldLabel>
              <Input value={name} onChange={(e) => setName(e.target.value)} required />
            </Field>
            <Field>
              <FieldLabel>{t("git.from")}</FieldLabel>
              <Input value={from} onChange={(e) => setFrom(e.target.value)} />
            </Field>
            <Button type="submit" variant="outline" loading={create.isPending}>
              {t("editor.create_branch")}
            </Button>
          </form>
        )}
      </CardPanel>
    </Card>
  );
}

function Protection({ repo }: { repo: Out<"git_repos.get"> }) {
  const { project } = Route.useRouteContext();
  const [patterns, setPatterns] = useState((repo.protected ?? []).join("\n"));
  const [def, setDef] = useState(repo.default_branch ?? "main");
  const [max, setMax] = useState(String(repo.max_branches ?? 100));
  const save = useOpMutation("git_settings.update", {
    onSuccess: () => toast.success(t("git.saved")),
    onError: (e) => toast.error(e),
  });
  const admin = can(project, "scripts:write");
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("git.settings")}</CardTitle>
      </CardHeader>
      <CardPanel>
        <form
          className="grid grid-cols-3 gap-4"
          onSubmit={(e) => {
            e.preventDefault();
            save.mutate({
              project_id: project.id,
              default_branch: def,
              max_branches: Number(max),
              protected: patterns
                .split("\n")
                .map((p) => p.trim())
                .filter(Boolean),
            });
          }}
        >
          <Field>
            <FieldLabel>{t("git.default_branch")}</FieldLabel>
            <Input value={def} onChange={(e) => setDef(e.target.value)} disabled={!admin} />
          </Field>
          <Field>
            <FieldLabel>{t("git.max_branches")}</FieldLabel>
            <Input
              type="number"
              min={1}
              value={max}
              onChange={(e) => setMax(e.target.value)}
              disabled={!admin}
            />
          </Field>
          <Field className="row-span-2">
            <FieldLabel>{t("git.protected_patterns")}</FieldLabel>
            <Textarea
              rows={4}
              className="font-mono text-xs"
              value={patterns}
              onChange={(e) => setPatterns(e.target.value)}
              disabled={!admin}
            />
            <FieldDescription>{t("git.protected_body")}</FieldDescription>
          </Field>
          {admin && (
            <div>
              <Button type="submit" loading={save.isPending}>
                {t("common.save")}
              </Button>
            </div>
          )}
        </form>
      </CardPanel>
    </Card>
  );
}

function Remotes() {
  const { project } = Route.useRouteContext();
  const qc = useQueryClient();
  const q = useOpQuery<Out<"git_remotes.list">>("git_remotes.list", {
    project_id: project.id,
    limit: 100,
  });
  const [editing, setEditing] = useState<Remote | "new" | null>(null);
  const [created, setCreated] = useState<Remote | null>(null);
  const sync = useOpMutation<Out<"git_remotes.sync">>("git_remotes.sync", {
    onSuccess: async (r) => {
      await invalidateOp(qc, "git_remotes.list");
      if (r.status === "ok" || r.status === "queued")
        toast.success(t("git.synced", { status: r.status }));
      else toast.error(new Error(r.error ?? r.status ?? ""), t("git.sync_failed"));
    },
    onError: (e) => toast.error(e),
  });
  const update = useOpMutation("git_remotes.update", {
    onSuccess: () => invalidateOp(qc, "git_remotes.list"),
    onError: (e) => toast.error(e),
  });
  const remove = useOpMutation("git_remotes.delete", {
    onSuccess: () => invalidateOp(qc, "git_remotes.list"),
    onError: (e) => toast.error(e),
  });
  const admin = can(project, "scripts:write");
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("git.remotes")}</CardTitle>
      </CardHeader>
      <CardPanel className="flex flex-col gap-3">
        {q.isError ? (
          <QueryError error={q.error} />
        ) : !q.data ? (
          <Skeleton className="h-16" />
        ) : (q.data.remotes ?? []).length === 0 ? (
          <p className="text-muted-foreground text-sm">{t("git.no_remotes")}</p>
        ) : (
          <Table aria-label={t("git.remotes")}>
            <TableHeader>
              <TableRow>
                <TableHead>{t("git.url")}</TableHead>
                <TableHead>{t("git.branch_map")}</TableHead>
                <TableHead>{t("git.auto_deploy")}</TableHead>
                <TableHead>{t("git.last_sync")}</TableHead>
                <TableHead>{t("connectors.enabled")}</TableHead>
                <TableHead>
                  <span className="sr-only">{t("versions.actions")}</span>
                </TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {(q.data.remotes ?? []).map((r) => (
                <ActionRow
                  key={r.id}
                  actions={[
                    admin && {
                      id: "sync",
                      label: t("git.sync"),
                      icon: <RefreshCw aria-hidden />,
                      pending: sync.isPending && sync.variables?.id === r.id,
                      onSelect: () => sync.mutate({ project_id: project.id, id: r.id }),
                    },
                    admin && {
                      id: "edit",
                      label: t("configs.edit"),
                      icon: <Pencil aria-hidden />,
                      onSelect: () => setEditing(r),
                    },
                    admin && {
                      id: "unlink",
                      label: t("git.unlink"),
                      name: t("git.unlink_named", { url: r.url ?? "" }),
                      icon: <Unlink aria-hidden />,
                      destructive: true,
                      confirm: {
                        title: t("git.unlink_title", { url: r.url ?? "" }),
                        description: t("git.unlink_body"),
                      },
                      onSelect: () => remove.mutate({ project_id: project.id, id: r.id }),
                    },
                  ]}
                  menu={[copyAction("copy-url", t("menu.copy_url"), r.url ?? "")]}
                >
                  <TableCell className="max-w-72 truncate font-mono text-xs">
                    {r.url}
                    {r.kind && (
                      <Badge variant="outline" className="ms-2 font-sans">
                        <KindLabel set="git" value={r.kind} className="[&_svg]:size-3" />
                      </Badge>
                    )}
                  </TableCell>
                  <TableCell className="font-mono text-xs">
                    {(r.branch_map ?? []).map((m) => `${m.remote} → ${m.local}`).join(", ")}
                  </TableCell>
                  <TableCell>{r.auto_deploy}</TableCell>
                  <TableCell className="text-xs">
                    <When at={r.last_sync_at} />
                    {r.error && <div className="text-destructive-foreground">{r.error}</div>}
                    {r.paused_reason && (
                      <div className="text-warning-foreground">{r.paused_reason}</div>
                    )}
                  </TableCell>
                  <TableCell>
                    <Switch
                      checked={!!r.enabled}
                      disabled={!admin}
                      aria-label={t("git.remote_enabled", { url: r.url ?? "" })}
                      onCheckedChange={(enabled) =>
                        update.mutate({ project_id: project.id, id: r.id, enabled })
                      }
                    />
                  </TableCell>
                </ActionRow>
              ))}
            </TableBody>
          </Table>
        )}
        {admin && (
          <div>
            <Button variant="outline" onClick={() => setEditing("new")}>
              {t("git.link_remote")}
            </Button>
          </div>
        )}
        {created?.webhook && (
          <div className="rounded-md border p-3 text-sm" role="status">
            <p className="font-medium">{t("git.webhook_setup")}</p>
            <Json value={created.webhook} />
          </div>
        )}
      </CardPanel>
      {editing && (
        <RemoteDialog
          remote={editing === "new" ? null : editing}
          onClose={(r) => {
            if (r && editing === "new") setCreated(r);
            setEditing(null);
          }}
        />
      )}
    </Card>
  );
}

function RemoteDialog({
  remote,
  onClose,
}: {
  remote: Remote | null;
  onClose: (r?: Remote) => void;
}) {
  const { project } = Route.useRouteContext();
  const api = useApi();
  const qc = useQueryClient();
  const [url, setUrl] = useState(remote?.url ?? "");
  const [kindChoice, setKind] = useState<string | null>(remote?.kind ?? null);
  // the host names the kind (github.com, a gitlab/gitea/codeberg host); the picker opens for hosts that do not
  const derivedKind = gitKindFromUrl(url);
  const kind = kindChoice ?? derivedKind ?? "github";
  const [map, setMap] = useState(
    (remote?.branch_map ?? [{ remote: "main", local: "env/staging" }])
      .map((m) => `${m.remote} = ${m.local}`)
      .join("\n"),
  );
  const [auto, setAuto] = useState<string>(remote?.auto_deploy ?? "off");
  const [secret, setSecret] = useState(remote?.auth_secret ?? "");
  const [token, setToken] = useState("");
  const [prefix, setPrefix] = useState(remote?.path_prefix ?? "");
  const [poll, setPoll] = useState(String(remote?.poll_seconds ?? 300));
  const [error, setError] = useState<unknown>(null);
  const [busy, setBusy] = useState(false);

  async function submit(e: FormEvent) {
    e.preventDefault();
    const branch_map = map
      .split("\n")
      .map((l) => l.split("=").map((x) => x.trim()))
      .filter((p) => p.length === 2 && p[0] && p[1])
      .map(([r, l]) => ({ remote: r, local: l }));
    if (branch_map.length === 0) return setError(t("git.branch_map_required"));
    setBusy(true);
    setError(null);
    const input = {
      project_id: project.id,
      url,
      kind,
      branch_map,
      auto_deploy: auto,
      path_prefix: prefix,
      poll_seconds: Number(poll),
      ...(secret ? { auth_secret: secret } : {}),
      ...(token ? { token } : {}),
    };
    try {
      const r = remote
        ? await api.op<Remote>("git_remotes.update", { ...input, id: remote.id })
        : await api.op<Remote>("git_remotes.create", input);
      await invalidateOp(qc, "git_remotes.list");
      onClose(r);
    } catch (err) {
      setError(err);
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-xl">
        <form onSubmit={submit} autoComplete="off">
          <DialogHeader>
            <DialogTitle>{remote ? t("git.edit_remote") : t("git.link_remote")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="grid grid-cols-2 gap-3">
            <Field className="col-span-2">
              <FieldLabel>{t("git.url")}</FieldLabel>
              <Input
                type="url"
                value={url}
                onChange={(e) => setUrl(e.target.value)}
                placeholder="https://github.com/acme/app.git"
                required
                className="w-full"
              />
              {kindChoice === null && derivedKind && (
                <FieldDescription className="font-mono">{derivedKind}</FieldDescription>
              )}
            </Field>
            <ChoiceField
              label={t("git.auto_deploy")}
              value={auto}
              onChange={setAuto}
              choices={[
                { value: "off", label: t("git.auto_off") },
                { value: "canary", label: t("git.auto_canary") },
                { value: "stable", label: t("git.auto_stable") },
              ]}
            />
            <Field>
              <FieldLabel>{t("git.token")}</FieldLabel>
              <Input
                type="password"
                value={token}
                onChange={(e) => setToken(e.target.value)}
                autoComplete="new-password"
              />
              <FieldDescription>{t("git.token_body")}</FieldDescription>
            </Field>
            <Field className="col-span-2">
              <FieldLabel>{t("git.branch_map")}</FieldLabel>
              <Textarea
                rows={3}
                className="w-full font-mono text-xs"
                value={map}
                onChange={(e) => setMap(e.target.value)}
              />
              <FieldDescription>{t("git.branch_map_body")}</FieldDescription>
            </Field>
            <OptionalFields className="col-span-2">
              <OptionalField
                label={t("git.kind")}
                set={
                  (!!remote && remote.kind !== derivedKind) || (URL.canParse(url) && !derivedKind)
                }
              >
                <ChoiceField
                  label={t("git.kind")}
                  value={kind}
                  onChange={setKind}
                  choices={kindOptions("git")}
                />
              </OptionalField>
              <OptionalField label={t("git.auth_secret")} set={!!remote?.auth_secret}>
                <Field>
                  <FieldLabel>{t("git.auth_secret")}</FieldLabel>
                  <Input value={secret} onChange={(e) => setSecret(e.target.value)} />
                </Field>
              </OptionalField>
              <OptionalField label={t("git.path_prefix")} set={!!remote?.path_prefix}>
                <Field>
                  <FieldLabel>{t("git.path_prefix")}</FieldLabel>
                  <Input value={prefix} onChange={(e) => setPrefix(e.target.value)} />
                </Field>
              </OptionalField>
              <OptionalField
                label={t("git.poll_seconds")}
                set={(remote?.poll_seconds ?? 300) !== 300}
              >
                <Field>
                  <FieldLabel>{t("git.poll_seconds")}</FieldLabel>
                  <Input
                    type="number"
                    min={0}
                    max={86400}
                    value={poll}
                    onChange={(e) => setPoll(e.target.value)}
                  />
                </Field>
              </OptionalField>
            </OptionalFields>
            <ErrorFix error={error} className="col-span-2 text-sm" />
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={busy}>
              {t("common.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

function History({ branch }: { branch: string }) {
  const { project, env } = Route.useRouteContext();
  // opens on the current environment's branch; `branch` (the clone HEAD) stays a choice
  const [ref, setRef] = useState(`env/${env.slug}`);
  const q = useOpQuery<Out<"git.log">>("git.log", { project_id: project.id, ref, limit: 30 });
  const envs = project.environments.map((e) => `env/${e.slug}`);
  return (
    <Card>
      <CardHeader>
        <CardTitle>{t("git.history")}</CardTitle>
      </CardHeader>
      <CardPanel className="flex flex-col gap-3">
        <ChoiceField
          className="w-64"
          label={t("git.branch")}
          value={ref}
          onChange={setRef}
          choices={[branch, ...envs].map((b) => ({ value: b, label: b }))}
        />
        {q.isError ? (
          <QueryError error={q.error} />
        ) : !q.data ? (
          <Skeleton className="h-16" />
        ) : (
          <ol className="flex flex-col gap-1 text-sm" aria-label={t("git.history")}>
            {(q.data.commits ?? []).map((c) => (
              <li key={c.sha} className="flex gap-2">
                <code className="text-xs">{shortSha(c.sha)}</code>
                <span className="flex-1 truncate">{(c.message ?? "").split("\n")[0]}</span>
                <span className="text-muted-foreground text-xs">
                  {c.author?.name} · <When at={c.author?.time} />
                </span>
              </li>
            ))}
          </ol>
        )}
      </CardPanel>
    </Card>
  );
}
