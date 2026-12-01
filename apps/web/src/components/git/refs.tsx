// Branches and tags of the repo page (08 §13): grouped branch list (default, environments with their deployed
// state, the rest) with compare and delete (undo by re-creating), tags with create and delete. Writes are the git
// Ops git_branches.create/delete and git_refs.update (tags), so protection and key grants apply as for a push.
import { useQueryClient } from "@tanstack/react-query";
import {
  GitBranch,
  GitCompareArrows,
  MoreHorizontal,
  Plus,
  Search,
  Tag,
  Trash2,
} from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { Panel } from "@/components/page";
import { EnvLink, useScope } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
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
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { Skeleton } from "@/components/ui/skeleton";
import { invalidateOp, useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import { type Out, shortSha } from "@/lib/scripts";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { EmptyRepo, RefSwitcher } from "./browser";
import {
  Ago,
  branchesOf,
  GitLink,
  type GitRef,
  globMatch,
  isSha,
  plural,
  type RepoEnv,
  tagsOf,
  useEnvBranch,
  useGo,
  useRepo,
} from "./shared";

const ZERO = "0".repeat(40);
const short = (name?: string) => (name ?? "").replace(/^refs\/(heads|tags)\//, "");

/** A commit id for `rev`: a branch, a tag or an id. */
export function shaOf(refs: GitRef[], rev: string) {
  if (isSha(rev)) return rev;
  return (
    refs.find((r) => r.name === `refs/heads/${rev}`)?.sha ??
    refs.find((r) => r.name === `refs/tags/${rev}`)?.sha ??
    refs.find((r) => r.name === rev)?.sha
  );
}

function Toolbar({
  filter,
  onFilter,
  label,
  children,
}: {
  filter: string;
  onFilter: (v: string) => void;
  label: string;
  children?: ReactNode;
}) {
  return (
    <div className="flex flex-wrap items-center gap-2">
      <div className="relative w-full max-w-72">
        <Search
          aria-hidden
          className="pointer-events-none absolute start-2.5 top-1/2 z-10 size-4 -translate-y-1/2 text-muted-foreground"
        />
        <Input
          type="search"
          aria-label={label}
          placeholder={label}
          value={filter}
          onChange={(e) => onFilter(e.target.value)}
          className="ps-7"
        />
      </div>
      <div className="ms-auto flex items-center gap-2">{children}</div>
    </div>
  );
}

function RefRow({
  icon,
  name,
  search,
  ref,
  badge,
  actions,
}: {
  icon: ReactNode;
  name: string;
  search: { ref: string };
  ref: GitRef;
  badge?: ReactNode;
  actions?: ReactNode;
}) {
  return (
    <li className="flex min-h-12 flex-wrap items-center gap-x-3 gap-y-1 px-4 py-2 hover:bg-muted/40">
      <span className="flex min-w-0 flex-1 items-center gap-2 [&_svg]:size-4 [&_svg]:shrink-0 [&_svg]:text-muted-foreground">
        {icon}
        <GitLink
          search={search}
          title={name}
          className="truncate font-medium font-mono text-mono underline-offset-4 hover:underline"
        >
          {name}
        </GitLink>
        {badge}
      </span>
      <span className="flex shrink-0 items-center gap-3 text-meta text-muted-foreground">
        {ref.updated_at && (
          <span>
            {t("repo.updated")} <Ago at={ref.updated_at} />
            {ref.updated_by && <span className="hidden md:inline"> · {ref.updated_by}</span>}
          </span>
        )}
        <GitLink
          search={{ ref: search.ref, sha: ref.sha, view: "commit" }}
          className="font-mono text-mono underline-offset-4 hover:text-foreground hover:underline"
        >
          {shortSha(ref.sha)}
        </GitLink>
        {actions}
      </span>
    </li>
  );
}

function Group({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section aria-label={title} className="flex flex-col gap-2">
      <h2 className="text-section">{title}</h2>
      <Panel className="overflow-hidden">
        <ul className="divide-y">{children}</ul>
      </Panel>
    </section>
  );
}

function EnvBadge({ env }: { env: RepoEnv }) {
  if (!env.head) return null;
  return (
    <>
      {env.ahead ? (
        <StatusBadge tone="warning" status="ahead" label={plural("repo.ahead", env.ahead)} />
      ) : (
        <StatusBadge tone="success" status="deployed" label={t("repo.deployed")} />
      )}
      {env.pending_request_id && (
        <EnvLink
          to={`/deploy-requests/${env.pending_request_id}`}
          className="text-meta text-muted-foreground underline-offset-4 hover:underline"
        >
          {t("repo.pending_request")}
        </EnvLink>
      )}
    </>
  );
}

export function BranchesView() {
  const { project } = useScope();
  const { repo, refs } = useRepo();
  const envBranch = useEnvBranch();
  const api = useApi();
  const qc = useQueryClient();
  const [filter, setFilter] = useState("");
  const [creating, setCreating] = useState(false);
  if (refs.isError) return <QueryError error={refs.error} retry={() => refs.refetch()} />;
  if (!refs.data || !repo.data) return <Skeleton className="h-64 w-full" />;
  const def = repo.data.default_branch ?? "main";
  const write = can(project, "scripts:write");
  const all = branchesOf(refs.data.refs).filter((r) =>
    short(r.name).toLowerCase().includes(filter.toLowerCase()),
  );
  const envs = all.filter((r) => short(r.name).startsWith("env/"));
  const others = all.filter((r) => !short(r.name).startsWith("env/") && short(r.name) !== def);
  const defRef = all.find((r) => short(r.name) === def);

  async function remove(name: string, sha: string) {
    try {
      await api.op("git_branches.delete", { project_id: project.id, name });
      await invalidateOp(qc, "git_refs.list");
      toast.undo(t("repo.branch_deleted", { name }), async () => {
        try {
          await api.op("git_branches.create", { project_id: project.id, name, from: sha });
          await invalidateOp(qc, "git_refs.list");
        } catch (e) {
          toast.error(e);
        }
      });
    } catch (e) {
      toast.error(e);
    }
  }

  const row = (r: GitRef) => {
    const name = short(r.name);
    const env = repo.data?.envs?.find((e) => e.branch === name);
    const isProtected = !env && globMatch(repo.data?.protected, name);
    const deletable = write && !env && name !== def && !isProtected;
    return (
      <RefRow
        key={r.name}
        icon={<GitBranch aria-hidden />}
        name={name}
        search={{ ref: name }}
        ref={r}
        badge={
          env ? (
            <EnvBadge env={env} />
          ) : name === def ? (
            <span className="rounded-sm bg-muted px-1.5 text-meta text-muted-foreground">
              {t("repo.default")}
            </span>
          ) : isProtected ? (
            <span className="rounded-sm bg-muted px-1.5 text-meta text-muted-foreground">
              {t("repo.protected")}
            </span>
          ) : null
        }
        actions={
          <>
            {name === def && <span aria-hidden className="size-6" />}
            {name !== def && (
              <Button
                size="icon-xs"
                variant="ghost"
                aria-label={t("repo.compare_named", { name })}
                title={t("repo.compare_named", { name })}
                render={<GitLink search={{ view: "compare", base: def, head: name, ref: name }} />}
              >
                <GitCompareArrows aria-hidden />
              </Button>
            )}
            {/* an empty slot keeps the columns of rows without actions aligned */}
            {!deletable && <span aria-hidden className="size-6" />}
            {deletable && (
              <Menu>
                <MenuTrigger
                  render={
                    <Button
                      size="icon-xs"
                      variant="ghost"
                      aria-label={t("repo.branch_actions", { name })}
                      title={t("repo.more")}
                    />
                  }
                >
                  <MoreHorizontal aria-hidden />
                </MenuTrigger>
                <MenuPopup align="end">
                  <MenuItem variant="destructive" onClick={() => void remove(name, r.sha ?? "")}>
                    <Trash2 aria-hidden />
                    {t("repo.delete_branch")}
                  </MenuItem>
                </MenuPopup>
              </Menu>
            )}
          </>
        }
      />
    );
  };

  return (
    <div className="flex flex-col gap-6">
      <Toolbar filter={filter} onFilter={setFilter} label={t("repo.filter_branches")}>
        {write && (
          <Button onClick={() => setCreating(true)}>
            <Plus aria-hidden />
            {t("repo.new_branch")}
          </Button>
        )}
      </Toolbar>
      {all.length === 0 ? (
        <EmptyRepo
          title={filter ? t("repo.no_match") : t("repo.no_branches")}
          body={filter ? t("repo.no_match_body", { q: filter }) : t("repo.empty_body")}
        />
      ) : (
        <>
          {defRef && <Group title={t("repo.default_branch")}>{row(defRef)}</Group>}
          {envs.length > 0 && <Group title={t("repo.envs")}>{envs.map(row)}</Group>}
          {others.length > 0 && <Group title={t("repo.branches")}>{others.map(row)}</Group>}
        </>
      )}
      {creating && (
        <CreateRefDialog
          kind="branch"
          refs={refs.data.refs ?? []}
          defaultFrom={envBranch}
          onClose={() => setCreating(false)}
        />
      )}
    </div>
  );
}

export function TagsView() {
  const { project } = useScope();
  const { refs } = useRepo();
  const envBranch = useEnvBranch();
  const api = useApi();
  const qc = useQueryClient();
  const [filter, setFilter] = useState("");
  const [creating, setCreating] = useState(false);
  if (refs.isError) return <QueryError error={refs.error} retry={() => refs.refetch()} />;
  if (!refs.data) return <Skeleton className="h-64 w-full" />;
  const write = can(project, "scripts:write");
  const tags = tagsOf(refs.data.refs).filter((r) =>
    short(r.name).toLowerCase().includes(filter.toLowerCase()),
  );

  async function setTag(name: string, old: string, sha: string | null) {
    const out = await api.op<Out<"git_refs.update">>("git_refs.update", {
      project_id: project.id,
      refs: [{ name: `refs/tags/${name}`, old, new: sha }],
    });
    const r = out.refs?.[0];
    if (r?.status !== "ok") throw new Error(r?.reason ?? t("error.unknown"));
    await invalidateOp(qc, "git_refs.list");
  }

  async function remove(name: string, sha: string) {
    try {
      await setTag(name, sha, null);
      toast.undo(t("repo.tag_deleted", { name }), () =>
        setTag(name, ZERO, sha).catch((e) => toast.error(e)),
      );
    } catch (e) {
      toast.error(e);
    }
  }

  return (
    <div className="flex flex-col gap-6">
      <Toolbar filter={filter} onFilter={setFilter} label={t("repo.filter_tags")}>
        {write && (
          <Button onClick={() => setCreating(true)}>
            <Plus aria-hidden />
            {t("repo.new_tag")}
          </Button>
        )}
      </Toolbar>
      {tags.length === 0 ? (
        <EmptyRepo
          title={filter ? t("repo.no_match") : t("repo.no_tags")}
          body={filter ? t("repo.no_match_body", { q: filter }) : t("repo.no_tags_body")}
        />
      ) : (
        <Group title={t("repo.tags")}>
          {tags.map((r) => {
            const name = short(r.name);
            return (
              <RefRow
                key={r.name}
                icon={<Tag aria-hidden />}
                name={name}
                search={{ ref: name }}
                ref={r}
                actions={
                  write && (
                    <Button
                      size="icon-xs"
                      variant="ghost"
                      aria-label={t("repo.delete_tag", { name })}
                      title={t("repo.delete_tag", { name })}
                      onClick={() => void remove(name, r.sha ?? "")}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  )
                }
              />
            );
          })}
        </Group>
      )}
      {creating && (
        <CreateRefDialog
          kind="tag"
          refs={refs.data.refs ?? []}
          defaultFrom={envBranch}
          onClose={() => setCreating(false)}
          onTag={(name, sha) => setTag(name, ZERO, sha)}
        />
      )}
    </div>
  );
}

function CreateRefDialog({
  kind,
  refs,
  defaultFrom,
  onClose,
  onTag,
}: {
  kind: "branch" | "tag";
  refs: GitRef[];
  defaultFrom: string;
  onClose: () => void;
  onTag?: (name: string, sha: string) => Promise<void>;
}) {
  const { project } = useScope();
  const api = useApi();
  const qc = useQueryClient();
  const go = useGo();
  const [name, setName] = useState("");
  const [from, setFrom] = useState(defaultFrom);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const reserved = kind === "branch" && name.startsWith("env/");

  async function submit(e: FormEvent) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      if (kind === "branch") {
        await api.op("git_branches.create", { project_id: project.id, name, from });
        await invalidateOp(qc, "git_refs.list");
        toast.success(t("repo.branch_created", { name }));
        go({ ref: name });
      } else {
        const sha = shaOf(refs, from);
        if (!sha) throw new Error(t("repo.unknown_rev", { rev: from }));
        await onTag?.(name, sha);
        toast.success(t("repo.tag_created", { name }));
      }
      onClose();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open onOpenChange={(o) => !o && !busy && onClose()}>
      <DialogPopup className="max-w-[400px]">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>
              {kind === "branch" ? t("repo.new_branch") : t("repo.new_tag")}
            </DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>
                {kind === "branch" ? t("repo.branch_name") : t("repo.tag_name")}
              </FieldLabel>
              <Input
                value={name}
                onChange={(e) => setName(e.target.value)}
                required
                maxLength={100}
                pattern="[^\s~^:?*\[\\]+"
                autoFocus
                className="font-mono"
              />
              {reserved && <FieldDescription>{t("repo.env_reserved")}</FieldDescription>}
            </Field>
            <Field>
              <FieldLabel>{t("repo.from")}</FieldLabel>
              <RefSwitcher
                label={t("repo.from")}
                value={from}
                refs={refs}
                onChange={setFrom}
                className="w-full max-w-none"
              />
            </Field>
            {error && (
              <p role="alert" className="text-body text-destructive-foreground">
                {error}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" disabled={busy} />}>
              {t("common.cancel")}
            </DialogClose>
            <Button type="submit" loading={busy} disabled={!name || reserved}>
              {kind === "branch" ? t("repo.create_branch") : t("repo.create_tag")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
