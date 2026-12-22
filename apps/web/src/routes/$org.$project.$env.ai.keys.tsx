// Virtual keys (08 §2.5 `/ai/keys`, 04 §10.1, #82): the environment's `vk` keys with their model allowlist,
// origins, limits, budget and last use; a sheet to create (the token is shown once) or edit one, and revoke with a
// typed confirmation (irreversible). Hub tabs: keys, budgets and limits.
import { createFileRoute } from "@tanstack/react-router";
import { Ban, Check, Copy, Plus } from "lucide-react";
import { useState } from "react";
import {
  ConfirmDelete,
  FieldGroup,
  ListField,
  Mono,
  SelectField,
  SheetForm,
  TextField,
  ToggleRow,
  useHubTabs,
} from "@/components/ai/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { type Budget, intOrNull, type VirtualKey } from "@/lib/ai";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { parseIds } from "@/lib/flags";
import { formatAgo, formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";
import { popIn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/ai/keys")({ component: KeysPage });

const stateOf = (k: VirtualKey) =>
  k.revoked
    ? "revoked"
    : k.expires_at && Date.parse(k.expires_at) < Date.now()
      ? "expired"
      : "active";

function KeysPage() {
  const { project, env } = Route.useRouteContext();
  const tabs = useHubTabs("access");
  const budgets = useOpQuery<{ budgets: Budget[] }>("ai_budgets.list", {
    env_id: env.id,
    limit: 200,
  });
  const budgetName = new Map((budgets.data?.budgets ?? []).map((b) => [b.id, b.name]));
  const [open, setOpen] = useState<VirtualKey | "new" | null>(null);
  const [token, setToken] = useState<{ name: string; token: string } | null>(null);
  const [search, setSearch] = useState("");
  const [showRevoked, setShowRevoked] = useState(false);
  const canWrite = can(project, "keys:write");
  const needle = useDebounced(search.trim(), 250);
  const q = useOpPages<{ virtual_keys: VirtualKey[]; next: string | null; total?: number | null }>(
    "ai_virtual_keys.list",
    {
      env_id: env.id,
      limit: 100,
      ...(showRevoked ? {} : { revoked: false }),
      ...(needle ? { q: needle } : {}),
    },
  );
  const rows = q.data?.pages.flatMap((p) => p.virtual_keys) ?? [];
  const revoke = useOpMutation("ai_virtual_keys.revoke", { onError: (e) => toast.error(e) });
  // the toggle's count covers every revoked key, not only the loaded ones
  const revoked = useOpQuery<{ total?: number | null }>("ai_virtual_keys.list", {
    env_id: env.id,
    revoked: true,
    limit: 1,
  });
  const revokedCount = revoked.data?.total ?? 0;

  const columns: Column<VirtualKey>[] = [
    {
      id: "key",
      header: t("ai.key_name"),
      hideable: false,
      title: (k) => k.name,
      cell: (k) => (
        <div className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{k.name}</span>
          <Mono className="text-muted-foreground" copy={false}>{`${k.display_prefix}…`}</Mono>
        </div>
      ),
    },
    {
      id: "status",
      header: t("ai.status"),
      cell: (k) => <StatusBadge status={stateOf(k)} label={t(`ai.vk_${stateOf(k)}`)} />,
    },
    {
      id: "models",
      header: t("ai.allowed_models"),
      className: "max-w-64",
      cell: (k) =>
        k.allowed_aliases.length === 0 && !k.allow_raw_models ? (
          <span className="text-muted-foreground">{t("ai.all_aliases")}</span>
        ) : (
          <div className="flex flex-wrap gap-1">
            {k.allowed_aliases.slice(0, 3).map((a) => (
              <Badge key={a} variant="secondary" className="font-mono">
                {a}
              </Badge>
            ))}
            {k.allowed_aliases.length > 3 && (
              <span className="text-muted-foreground text-xs">+{k.allowed_aliases.length - 3}</span>
            )}
            {k.allow_raw_models && <Badge variant="warning">{t("ai.raw_models")}</Badge>}
          </div>
        ),
    },
    {
      id: "origins",
      // low priority below lg, so the row's main values stay on screen (DESIGN.md checklist 22)
      className: "max-lg:hidden",
      header: t("ai.origins"),
      numeric: true,
      title: (k) => k.allowed_origins.join(", ") || undefined,
      cell: (k) => (k.allowed_origins.length ? formatNumber(k.allowed_origins.length) : "—"),
    },
    {
      id: "limits",
      className: "max-lg:hidden",
      header: t("ai.limits"),
      cell: (k) => {
        const r = k.rate_limits ?? {};
        const parts = [
          r.rpm ? `${formatNumber(r.rpm)} rpm` : null,
          r.tpm ? `${formatNumber(r.tpm)} tpm` : null,
          r.concurrency ? t("ai.n_concurrent", { n: r.concurrency }) : null,
        ].filter(Boolean);
        return parts.length ? (
          <span className="text-sm tabular-nums">{parts.join(" · ")}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        );
      },
    },
    {
      id: "budget",
      header: t("ai.budget"),
      cell: (k) =>
        k.budget_id ? (
          <span className="truncate text-sm">{budgetName.get(k.budget_id) ?? k.budget_id}</span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "user",
      header: t("ai.end_user"),
      defaultHidden: !rows.some((k) => k.bound_user_id || k.require_user_token),
      cell: (k) =>
        k.bound_user_id ? (
          <Mono>{k.bound_user_id}</Mono>
        ) : k.require_user_token ? (
          <Badge variant="outline">{t("ai.user_token")}</Badge>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "last_used",
      className: "max-lg:hidden",
      header: t("ai.last_used"),
      cell: (k) =>
        k.last_used_at ? (
          <span className="text-muted-foreground text-xs" title={formatDateTime(k.last_used_at)}>
            {formatAgo(k.last_used_at)}
          </span>
        ) : (
          <span className="text-muted-foreground text-xs">{t("ai.never")}</span>
        ),
    },
    {
      id: "expires",
      className: "max-lg:hidden",
      header: t("ai.expires"),
      cell: (k) =>
        k.expires_at ? (
          <span className="text-xs" title={formatDateTime(k.expires_at)}>
            {formatAgo(k.expires_at)}
          </span>
        ) : (
          <span className="text-muted-foreground text-xs">{t("ai.never")}</span>
        ),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("ai.access_title")}
        tabs={tabs}
        actions={
          canWrite && (
            <HideWhenEmpty>
              <Button onClick={() => setOpen("new")}>
                <Plus aria-hidden />
                {t("ai.vk_new")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="ai-keys"
          label={t("ai.tab_keys")}
          columns={columns}
          rows={q.isPending ? undefined : rows}
          paging={q}
          rowKey={(k) => k.id}
          loading={q.isPending}
          onOpen={setOpen}
          canOpen={(k) => !k.revoked}
          rowActions={(k) => [
            canWrite &&
              !k.revoked && {
                id: "revoke",
                label: t("ai.revoke"),
                icon: <Ban aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("ai.vk_revoke_title", { name: k.name }),
                  description: t("ai.vk_revoke_body"),
                  typed: k.name,
                },
                onSelect: () =>
                  revoke
                    .mutateAsync({ env_id: env.id, id: k.id })
                    .then(() => void toast.success(t("ai.vk_revoked_toast", { name: k.name }))),
              },
          ]}
          toolbar={
            <>
              <Input
                type="search"
                aria-label={t("ai.search_keys")}
                placeholder={t("ai.search_keys")}
                className="max-w-sm"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
              />
              {revokedCount > 0 && (
                <Button size="sm" variant="ghost" onClick={() => setShowRevoked((v) => !v)}>
                  {showRevoked ? t("ai.hide_revoked") : t("ai.show_revoked", { n: revokedCount })}
                </Button>
              )}
            </>
          }
          empty={
            <EmptyState
              firstRun
              variant={needle ? "no-results" : "first-run"}
              title={needle ? t("ai.none_match") : t("ai.vks_none")}
              description={needle ? undefined : t("ai.vks_none_body")}
              action={
                !needle &&
                canWrite && (
                  <Button onClick={() => setOpen("new")}>
                    <Plus aria-hidden />
                    {t("ai.vk_new")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {open !== null && (
        <KeySheet
          key={open === "new" ? "new" : open.id}
          vk={open === "new" ? null : open}
          budgets={budgets.data?.budgets ?? []}
          onClose={() => setOpen(null)}
          onCreated={(name, tok) => setToken({ name, token: tok })}
        />
      )}
      <TokenOnce token={token} onClose={() => setToken(null)} />
    </Page>
  );
}

function TokenOnce({
  token,
  onClose,
}: {
  token: { name: string; token: string } | null;
  onClose: () => void;
}) {
  const [copied, setCopied] = useState(false);
  return (
    <Dialog
      open={token !== null}
      onOpenChange={(o) => {
        if (!o) {
          setCopied(false);
          onClose();
        }
      }}
    >
      <DialogPopup className="max-w-lg">
        <DialogHeader>
          <DialogTitle>{t("ai.vk_created", { name: token?.name ?? "" })}</DialogTitle>
          <DialogDescription>{t("ai.vk_once")}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="flex flex-col gap-3">
          <div className="flex items-center gap-2">
            <code className="min-w-0 flex-1 break-all rounded-lg border bg-muted/40 px-3 py-2 font-mono text-xs">
              {token?.token}
            </code>
            <Button
              size="icon"
              variant="outline"
              aria-label={t("ai.copy_token")}
              onClick={() =>
                void navigator.clipboard
                  ?.writeText(token?.token ?? "")
                  .then(() => setCopied(true))
                  .catch(() => {})
              }
            >
              {copied ? <Check aria-hidden className={popIn} /> : <Copy aria-hidden />}
            </Button>
          </div>
          <Alert variant="warning">
            <AlertDescription>{t("ai.vk_once_warning")}</AlertDescription>
          </Alert>
        </DialogPanel>
        <DialogFooter>
          <Button onClick={onClose}>{t("ai.done")}</Button>
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}

function KeySheet({
  vk,
  budgets,
  onClose,
  onCreated,
}: {
  vk: VirtualKey | null;
  budgets: Budget[];
  onClose: () => void;
  onCreated: (name: string, token: string) => void;
}) {
  const { project, env } = Route.useRouteContext();
  const canWrite = can(project, "keys:write");
  const [name, setName] = useState(vk?.name ?? "");
  const [aliases, setAliases] = useState((vk?.allowed_aliases ?? []).join("\n"));
  const [raw, setRaw] = useState(vk?.allow_raw_models ?? false);
  const [origins, setOrigins] = useState((vk?.allowed_origins ?? []).join("\n"));
  const [hosts, setHosts] = useState((vk?.callback_hosts ?? []).join("\n"));
  const [userToken, setUserToken] = useState(vk?.require_user_token ?? false);
  const [user, setUser] = useState(vk?.bound_user_id ?? "");
  const [store, setStore] = useState<"inherit" | "on" | "off">(
    vk?.store_conversations == null ? "inherit" : vk.store_conversations ? "on" : "off",
  );
  const [budget, setBudget] = useState(vk?.budget_id ?? "none");
  const [rpm, setRpm] = useState(vk?.rate_limits?.rpm?.toString() ?? "");
  const [tpm, setTpm] = useState(vk?.rate_limits?.tpm?.toString() ?? "");
  const [conc, setConc] = useState(vk?.rate_limits?.concurrency?.toString() ?? "");
  const [expires, setExpires] = useState("");
  const [revoke, setRevoke] = useState(false);
  const limits = { rpm: intOrNull(rpm), tpm: intOrNull(tpm), concurrency: intOrNull(conc) };
  const limitsOk = Object.values(limits).every((v) => v !== undefined);

  const create = useOpMutation<{ token: string; virtual_key: VirtualKey }>(
    "ai_virtual_keys.create",
    {
      onSuccess: (r) => {
        onClose();
        onCreated(r.virtual_key.name, r.token);
      },
    },
  );
  const update = useOpMutation("ai_virtual_keys.update", {
    onSuccess: () => {
      toast.success(t("ai.vk_saved", { name }));
      onClose();
    },
  });
  const rev = useOpMutation("ai_virtual_keys.revoke", {
    onSuccess: () => {
      toast.success(t("ai.vk_revoked_toast", { name: vk?.name ?? "" }));
      onClose();
    },
  });
  const body = {
    env_id: env.id,
    name: name.trim(),
    allowed_aliases: parseIds(aliases),
    allow_raw_models: raw,
    allowed_origins: parseIds(origins),
    callback_hosts: parseIds(hosts),
    require_user_token: userToken,
    bound_user_id: user.trim() || null,
    store_conversations: store === "inherit" ? null : store === "on",
    budget_id: budget === "none" ? null : budget,
    rate_limits: Object.fromEntries(Object.entries(limits).filter(([, v]) => v != null)),
  };

  return (
    <SheetForm
      open
      onOpenChange={(o) => !o && onClose()}
      title={vk ? vk.name : t("ai.vk_new")}
      description={
        vk ? (
          <span className="font-mono">{vk.display_prefix}…</span>
        ) : (
          t("ai.vk_new_body", { env: env.name })
        )
      }
      submitLabel={vk ? t("ai.save") : t("ai.create")}
      disabled={!canWrite || name.trim() === "" || !limitsOk}
      pending={create.isPending || update.isPending}
      error={create.error ?? update.error}
      onSubmit={() =>
        vk
          ? update.mutate({ ...body, id: vk.id })
          : create.mutate({
              ...body,
              ...(expires ? { expires_at: new Date(expires).toISOString() } : {}),
            })
      }
      extra={
        vk &&
        canWrite && (
          <Button type="button" variant="destructive-outline" onClick={() => setRevoke(true)}>
            {t("ai.revoke")}
          </Button>
        )
      }
    >
      <TextField
        label={t("ai.key_name")}
        value={name}
        onChange={setName}
        autoFocus={!vk}
        placeholder="iOS app"
      />
      <FieldGroup title={t("ai.models_access")} description={t("ai.models_access_body")}>
        <ListField
          label={t("ai.allowed_aliases")}
          value={aliases}
          onChange={setAliases}
          placeholder="smart"
        />
        <ToggleRow
          label={t("ai.allow_raw")}
          description={t("ai.allow_raw_hint")}
          checked={raw}
          onChange={setRaw}
        />
      </FieldGroup>
      <FieldGroup title={t("ai.clients")} description={t("ai.clients_body")}>
        <ListField
          label={t("ai.allowed_origins")}
          value={origins}
          onChange={setOrigins}
          placeholder="https://app.example.com"
        />
        <ListField
          label={t("ai.callback_hosts")}
          value={hosts}
          onChange={setHosts}
          placeholder="hooks.example.com"
          hint={t("ai.callback_hosts_hint")}
        />
        <ToggleRow
          label={t("ai.require_user_token")}
          description={t("ai.require_user_token_hint")}
          checked={userToken}
          onChange={setUserToken}
        />
        <TextField
          label={t("ai.bound_user")}
          value={user}
          mono
          optional
          onChange={setUser}
          hint={t("ai.bound_user_hint")}
        />
        <SelectField
          label={t("ai.vk_store_conversations")}
          value={store}
          options={[
            ["inherit", t("ai.vk_store_inherit")],
            ["on", t("ai.on")],
            ["off", t("ai.off")],
          ]}
          onChange={setStore}
        />
      </FieldGroup>
      <FieldGroup title={t("ai.limits")} description={t("ai.limits_body")}>
        <div className="grid gap-4 sm:grid-cols-3">
          <TextField
            label="RPM"
            value={rpm}
            type="number"
            optional
            onChange={setRpm}
            invalid={limits.rpm === undefined}
          />
          <TextField
            label="TPM"
            value={tpm}
            type="number"
            optional
            onChange={setTpm}
            invalid={limits.tpm === undefined}
          />
          <TextField
            label={t("ai.concurrency")}
            value={conc}
            type="number"
            optional
            onChange={setConc}
            invalid={limits.concurrency === undefined}
          />
        </div>
        <SelectField
          label={t("ai.budget")}
          value={budget}
          options={[
            ["none", t("ai.no_budget")],
            ...budgets.map((b): [string, string] => [b.id, b.name]),
          ]}
          onChange={setBudget}
        />
        {!vk && (
          <TextField
            label={t("ai.expires")}
            value={expires}
            type="date"
            optional
            onChange={setExpires}
            hint={t("ai.expires_hint")}
          />
        )}
      </FieldGroup>
      {vk && (
        <ConfirmDelete
          open={revoke}
          onOpenChange={setRevoke}
          title={t("ai.vk_revoke_title", { name: vk.name })}
          description={t("ai.vk_revoke_body")}
          confirmLabel={t("ai.revoke")}
          typed={vk.name}
          pending={rev.isPending}
          error={rev.error}
          onConfirm={() => rev.mutate({ env_id: env.id, id: vk.id })}
        />
      )}
    </SheetForm>
  );
}
