// Per-user overrides of this flag in this env (05 §10.4, OD-53): every user served a forced variant, who set it and
// until when, whether evaluation honours it; set one for a user, remove one, or remove them all. Audited.
import { useInfiniteQuery } from "@tanstack/react-query";
import { createFileRoute, Link } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Choice } from "@/components/flags/choice";
import { useFlag } from "@/components/flags/use-flag";
import { HideWhenEmpty, Section } from "@/components/page";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { useApi, useOpMutation } from "@/lib/api";
import type { EnvFlag } from "@/lib/flags";
import { formatAgo, formatDateTime, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/flags/$flagKey/overrides")({
  component: Overrides,
});

export interface Override {
  flag_key: string;
  user_id: string;
  variant: string | null;
  source: string | null;
  set_at: number | null;
  expires_at: number | null;
  ignored?: boolean;
  ignored_reason?: string | null;
}

const DAY = 86_400_000;
const iso = (ms: number) => new Date(ms).toISOString();

function When({ ms, fallback }: { ms: number | null; fallback: string }) {
  if (!ms) return <span className="text-muted-foreground">{fallback}</span>;
  return (
    <time dateTime={iso(ms)} title={formatDateTime(iso(ms))}>
      {formatAgo(iso(ms))}
    </time>
  );
}

function Overrides() {
  const { org, project, env } = Route.useRouteContext();
  const { flagKey } = Route.useParams();
  const f = useFlag(env.id, flagKey).data as EnvFlag;
  const api = useApi();
  const [add, setAdd] = useState(false);
  const [clearAll, setClearAll] = useState(false);
  const canWrite = can(project, "flags:write") && !f.archived_at;
  const input = { env_id: env.id, key: flagKey, limit: 100 };

  const list = useInfiniteQuery({
    queryKey: ["flags.list_flag_overrides", input, "pages"],
    queryFn: ({ pageParam, signal }) =>
      api.op<{ overrides: Override[]; next: string | null }>(
        "flags.list_flag_overrides",
        { ...input, ...(pageParam ? { after: pageParam } : {}) },
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  const clear = useOpMutation("flags.clear_user_override", {
    onSuccess: (_d, i) => toast.success(t("flags.override_cleared", { user: String(i.user_id) })),
    onError: (e) => toast.error(e),
  });
  const clearAllOp = useOpMutation("flags.clear_flag_overrides", {
    onSuccess: () => {
      setClearAll(false);
      toast.success(t("flags.overrides_cleared"));
    },
  });

  const rows = list.data?.pages.flatMap((p) => p.overrides) ?? [];
  const users = `/${org.slug}/${project.slug}/${env.slug}/users`;
  const columns: Column<Override>[] = [
    {
      id: "user",
      header: t("flags.user"),
      title: (o) => o.user_id,
      cell: (o) => (
        <Link
          to={`${users}/${encodeURIComponent(o.user_id)}` as "/"}
          className="truncate text-mono outline-none hover:underline focus-visible:underline"
        >
          {o.user_id}
        </Link>
      ),
    },
    {
      id: "variant",
      header: t("flags.variant"),
      cell: (o) => <code className="text-mono">{o.variant ?? "—"}</code>,
    },
    {
      id: "status",
      header: t("flags.status"),
      cell: (o) =>
        o.ignored ? (
          <StatusBadge
            tone="warning"
            label={t("flags.override_ignored_short")}
            title={
              o.ignored_reason
                ? t(`flags.ignored_${o.ignored_reason}` as MessageKey)
                : t("flags.override_ignored")
            }
          />
        ) : (
          <StatusBadge tone="success" label={t("flags.override_served")} />
        ),
    },
    {
      id: "source",
      header: t("flags.override_source"),
      title: (o) => o.source ?? undefined,
      cell: (o) => (
        <span className="truncate text-mono text-muted-foreground">{o.source ?? "—"}</span>
      ),
    },
    {
      id: "set",
      header: t("flags.override_set_at"),
      cell: (o) => <When ms={o.set_at} fallback="—" />,
    },
    {
      id: "expires",
      header: t("flags.override_expires"),
      cell: (o) => <When ms={o.expires_at} fallback={t("flags.never")} />,
    },
    ...(canWrite
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("flags.actions")}</span>,
            hideable: false,
            cell: (o: Override) => (
              <div className="flex justify-end">
                <Button
                  size="xs"
                  variant="ghost"
                  aria-label={t("flags.override_remove_of", { user: o.user_id })}
                  loading={clear.isPending && clear.variables?.user_id === o.user_id}
                  onClick={() => clear.mutate({ env_id: env.id, key: flagKey, user_id: o.user_id })}
                >
                  {t("flags.override_clear")}
                </Button>
              </div>
            ),
          },
        ]
      : []),
  ];

  return (
    <div className="flex min-w-0 flex-col gap-6">
      {!f.allow_user_overrides && (
        <Alert variant="warning">
          <AlertTitle>{t("flags.overrides_off")}</AlertTitle>
          <AlertDescription>{t("flags.overrides_off_body", { env: env.name })}</AlertDescription>
        </Alert>
      )}
      <Section
        title={t("flags.overrides_title")}
        description={t("flags.override_help")}
        actions={
          canWrite && (
            <>
              {rows.length > 0 && (
                <Button variant="ghost" onClick={() => setClearAll(true)}>
                  {t("flags.overrides_clear_all")}
                </Button>
              )}
              <HideWhenEmpty>
                <Button variant="outline" onClick={() => setAdd(true)}>
                  <Plus aria-hidden />
                  {t("flags.override_add")}
                </Button>
              </HideWhenEmpty>
            </>
          )
        }
      >
        {list.isError ? (
          <QueryError error={list.error} retry={() => list.refetch()} className="" />
        ) : (
          <DataGrid
            id="flag-overrides"
            label={t("flags.overrides_title")}
            columns={columns}
            rows={list.isPending ? undefined : rows}
            rowKey={(o) => o.user_id}
            loading={list.isPending}
            empty={
              <EmptyState
                firstRun
                title={t("flags.overrides_none")}
                description={t("flags.overrides_none_body")}
                action={
                  canWrite && (
                    <Button variant="outline" onClick={() => setAdd(true)}>
                      {t("flags.override_add")}
                    </Button>
                  )
                }
              />
            }
            footer={
              list.hasNextPage && (
                <Button
                  variant="outline"
                  size="sm"
                  loading={list.isFetchingNextPage}
                  onClick={() => list.fetchNextPage()}
                >
                  {t("flags.load_more")}
                </Button>
              )
            }
          />
        )}
      </Section>
      {add && <AddOverride flag={f} onOpenChange={setAdd} />}
      <AlertDialog open={clearAll} onOpenChange={setClearAll}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle>{t("flags.overrides_clear_title")}</AlertDialogTitle>
            <AlertDialogDescription>
              {t("flags.overrides_clear_body", { env: env.name })}
            </AlertDialogDescription>
          </AlertDialogHeader>
          {clearAllOp.isError && (
            <p role="alert" className="px-6 text-destructive-foreground text-sm">
              {errorMessage(clearAllOp.error)}
            </p>
          )}
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant="destructive"
              loading={clearAllOp.isPending}
              onClick={() => clearAllOp.mutate({ env_id: env.id, key: flagKey })}
            >
              {t("flags.overrides_clear_all")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </div>
  );
}

function AddOverride({
  flag: f,
  onOpenChange,
}: {
  flag: EnvFlag;
  onOpenChange: (o: boolean) => void;
}) {
  const { env } = Route.useRouteContext();
  const [user, setUser] = useState("");
  const [variant, setVariant] = useState(f.variants.at(-1)?.key ?? "");
  const [days, setDays] = useState("");
  const set = useOpMutation("flags.set_user_override", {
    onSuccess: () => {
      toast.success(t("flags.override_set", { user: user.trim(), variant }));
      onOpenChange(false);
    },
  });
  const ttl = Number(days) > 0 ? Math.min(365, Number(days)) * DAY : undefined;
  const ok = user.trim() !== "" && variant !== "";
  return (
    <Dialog open onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-md">
        <DialogHeader>
          <DialogTitle>{t("flags.override_add")}</DialogTitle>
          <DialogDescription>{t("flags.override_help")}</DialogDescription>
        </DialogHeader>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (ok)
              set.mutate({
                env_id: env.id,
                key: f.key,
                app_user_id: user.trim(),
                variant,
                ...(ttl ? { ttl_ms: ttl } : {}),
              });
          }}
        >
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("flags.app_user_id")}</FieldLabel>
              <Input
                value={user}
                onChange={(e) => setUser(e.target.value)}
                placeholder="u_42"
                autoFocus
              />
            </Field>
            <Field>
              <FieldLabel>{t("flags.variant")}</FieldLabel>
              <Choice
                label={t("flags.override_variant")}
                value={variant}
                options={f.variants.map((v) => [v.key, v.key])}
                onChange={setVariant}
              />
            </Field>
            <Field>
              <FieldLabel>
                {t("flags.override_days")}{" "}
                <span className="text-muted-foreground">{t("flags.optional")}</span>
              </FieldLabel>
              <Input
                type="number"
                min={1}
                max={365}
                className="w-28"
                value={days}
                onChange={(e) => setDays(e.target.value)}
                placeholder={t("flags.never")}
              />
              <FieldDescription>{t("flags.override_days_help")}</FieldDescription>
            </Field>
            {set.isError && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {errorMessage(set.error)}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="ghost" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!ok} loading={set.isPending}>
              {t("flags.override_save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
