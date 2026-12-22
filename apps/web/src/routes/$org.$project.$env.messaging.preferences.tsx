// Messaging preferences (08 `/messaging/preferences`, 05 §11.2): the project's subscription topics (what the
// preference center lists), the env's frequency caps, quiet hours, consent default, the postal address footer and
// the hosted preference pages' branding (#216).
import { createFileRoute } from "@tanstack/react-router";
import { BellDot, Pencil, Plus, Trash2, X } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import { label, useScope } from "@/components/marketing/shared";
import {
  ConfirmDialog,
  type FieldSpec,
  Section,
  SettingsForm,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Dialog, DialogHeader, DialogPopup, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import {
  CATEGORIES,
  type Cap,
  type Category,
  CHANNELS,
  formatMs,
  KEY_RE,
  keyOf,
  type MessagingSettings,
  parseDuration,
  type Topic,
} from "@/lib/marketing";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/preferences")({
  head: () => ({ meta: [{ title: `${t("mk.preferences")} · Ket` }] }),
  component: PreferencesPage,
});

function PreferencesPage() {
  const { project } = useScope();
  if (!can(project, "messaging:read")) return <NoAccess />;
  return (
    <SettingsPage title={t("mk.preferences")}>
      <Topics />
      <EnvSettings />
    </SettingsPage>
  );
}

function Topics() {
  const { project } = useScope();
  const write = can(project, "messaging:write");
  const q = useOpPages<{ topics: Topic[]; next: string | null }>("topics.list", {
    project_id: project.id,
    limit: 200,
  });
  const [editing, setEditing] = useState<Topic | "new" | null>(null);
  const [deleting, setDeleting] = useState<Topic | null>(null);
  const del = useSave("topics.delete", () => setDeleting(null), t("mk.topic_deleted"));
  const columns: Column<Topic>[] = [
    {
      id: "name",
      header: t("mk.name"),
      title: (tp) => tp.name,
      cell: (tp) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate font-medium">{tp.name}</span>
          <span className="truncate font-mono text-meta text-muted-foreground">{tp.key}</span>
        </span>
      ),
    },
    {
      id: "channels",
      header: t("mk.channels"),
      cell: (tp) => tp.channels.map((c) => label("channel", c)).join(", "),
    },
    { id: "default", header: t("mk.default_status"), cell: (tp) => label("ds", tp.default_status) },
    {
      id: "updated",
      header: t("mk.updated"),
      hideable: true,
      className: "whitespace-nowrap",
      cell: (tp) => <Ago iso={tp.updated_at} />,
    },
  ];
  return (
    <Section
      title={t("mk.topics")}
      variant="bare"
      actions={
        write && (
          <Button size="sm" variant="outline" onClick={() => setEditing("new")}>
            <Plus aria-hidden />
            {t("mk.new_topic")}
          </Button>
        )
      }
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="mk-topics"
          lines={2}
          label={t("mk.topics")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.topics)}
          rowKey={(tp) => tp.id}
          rowActions={
            write
              ? (tp) => [
                  {
                    id: "open",
                    label: t("mk.edit"),
                    icon: <Pencil aria-hidden />,
                    onSelect: () => setEditing(tp),
                  },
                  {
                    id: "delete",
                    label: t("mk.delete"),
                    icon: <Trash2 aria-hidden />,
                    destructive: true,
                    confirm: "dialog",
                    onSelect: () => setDeleting(tp),
                  },
                ]
              : undefined
          }
          rowActionsLabel={(tp) => t("mk.actions_of", { name: tp.name })}
          loading={q.isPending}
          onOpen={write ? setEditing : undefined}
          paging={q}
          empty={<EmptyState icon={<BellDot aria-hidden />} title={t("mk.topics_empty")} />}
        />
      )}
      {editing && (
        <TopicDialog topic={editing === "new" ? null : editing} onClose={() => setEditing(null)} />
      )}
      <ConfirmDialog
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        destructive
        title={t("mk.delete_topic", { name: deleting?.name ?? "" })}
        description={t("mk.delete_topic_body")}
        confirmLabel={t("mk.delete")}
        typed={deleting?.key ?? ""}
        pending={del.isPending}
        onConfirm={() => deleting && del.mutate({ project_id: project.id, key: deleting.key })}
      />
    </Section>
  );
}

function TopicDialog({ topic, onClose }: { topic: Topic | null; onClose: () => void }) {
  const { project } = useScope();
  const create = useSave("topics.create", onClose, t("mk.topic_created"));
  const update = useSave("topics.update", onClose, t("mk.saved"));
  const fields: FieldSpec[] = [
    { name: "name", label: t("mk.name"), kind: "text", required: true },
    ...(topic
      ? []
      : [
          {
            name: "key",
            label: t("mk.key"),
            kind: "text" as const,
            help: t("mk.key_help"),
            placeholder: "product_updates",
          },
        ]),
    {
      name: "channels",
      label: t("mk.channels"),
      kind: "multi",
      options: CHANNELS.map((c) => ({ value: c, label: label("channel", c) })),
      required: true,
    },
    {
      name: "default_status",
      label: t("mk.default_status"),
      kind: "select",
      options: ["opted_in", "opted_out"].map((v) => ({ value: v, label: label("ds", v) })),
    },
  ];
  return (
    <Dialog open onOpenChange={(o) => !o && onClose()}>
      <DialogPopup>
        <DialogHeader>
          <DialogTitle>{topic ? topic.name : t("mk.new_topic")}</DialogTitle>
        </DialogHeader>
        <SettingsForm
          dialog
          fields={fields}
          value={
            (topic ?? { channels: ["email"], default_status: "opted_in" }) as Record<
              string,
              unknown
            >
          }
          pending={create.isPending || update.isPending}
          saveLabel={topic ? t("mk.save") : t("mk.create")}
          onSave={(changes) => {
            const channels = (changes.channels as string[] | undefined)?.filter((c) =>
              CHANNELS.includes(c as never),
            );
            const body = { ...changes, ...(channels ? { channels } : {}) };
            if (topic) update.mutate({ project_id: project.id, key: topic.key, ...body });
            else {
              const name = String(changes.name ?? "");
              const key = String(changes.key || keyOf(name).replaceAll("-", "_"));
              if (!KEY_RE.test(key)) return;
              create.mutate({
                project_id: project.id,
                channels: ["email"],
                default_status: "opted_in",
                ...body,
                key,
              });
            }
          }}
        />
      </DialogPopup>
    </Dialog>
  );
}

function EnvSettings() {
  const { project, env } = useScope();
  const admin = can(project, "messaging:admin");
  const q = useOpQuery<MessagingSettings>("messaging_settings.get", { env_id: env.id });
  const save = useSave("messaging_settings.update");
  if (q.isError) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const s = q.data;
  if (!s)
    return (
      <Section title={t("mk.sending_rules")}>
        <Skeleton className="h-40 w-full" />
      </Section>
    );
  const qh = s.quiet_hours ?? {};
  return (
    <>
      <Section title={t("mk.frequency_caps")} wide>
        <Caps key={JSON.stringify(s.caps)} caps={s.caps} disabled={!admin} />
      </Section>
      <Section title={t("mk.sending_rules")} wide>
        <SettingsForm
          key={JSON.stringify(s)}
          disabled={!admin}
          pending={save.isPending}
          fields={[
            {
              name: "on_cap",
              label: t("mk.on_cap"),
              kind: "select",
              options: ["drop", "defer"].map((v) => ({ value: v, label: label("oncap", v) })),
            },
            {
              name: "opt_in_everywhere",
              label: t("mk.opt_in_everywhere"),
              kind: "bool",
              help: t("mk.opt_in_everywhere_help"),
            },
            { name: "qh_from", label: t("mk.quiet_from"), kind: "time" },
            { name: "qh_to", label: t("mk.quiet_to"), kind: "time" },
            {
              name: "qh_channels",
              label: t("mk.quiet_channels"),
              kind: "multi",
              // nothing picked: quiet hours hold every channel
              placeholder: t("mk.all_channels"),
              options: CHANNELS.map((c) => ({ value: c, label: label("channel", c) })),
            },
            {
              name: "qh_tz",
              label: t("mk.fallback_tz"),
              kind: "text",
              placeholder: "Europe/Rome",
              help: t("mk.fallback_tz_help"),
            },
            {
              name: "postal_address",
              label: t("mk.postal_address"),
              kind: "textarea",
              wide: true,
              nullable: true,
              help: t("mk.postal_address_help"),
            },
          ]}
          value={{
            on_cap: s.on_cap,
            opt_in_everywhere: s.opt_in_everywhere,
            postal_address: s.postal_address,
            qh_from: qh.from,
            qh_to: qh.to,
            qh_channels: qh.channels,
            qh_tz: qh.fallback_tz,
          }}
          onSave={(c) => {
            const { qh_from, qh_to, qh_channels, qh_tz, ...rest } = c;
            const touched = [qh_from, qh_to, qh_channels, qh_tz].some((v) => v !== undefined);
            const from = (qh_from ?? qh.from ?? "") as string;
            const to = (qh_to ?? qh.to ?? "") as string;
            save.mutate({
              env_id: env.id,
              ...rest,
              ...(touched && from && to
                ? {
                    quiet_hours: {
                      from,
                      to,
                      channels: (qh_channels ?? qh.channels ?? []) as string[],
                      fallback_tz:
                        ((qh_tz === undefined ? qh.fallback_tz : qh_tz) as string) || null,
                    },
                  }
                : {}),
            });
          }}
        />
      </Section>
      <Section title={t("mk.preference_center")} wide>
        <SettingsForm
          key={JSON.stringify(s.preference_center)}
          disabled={!admin}
          pending={save.isPending}
          fields={[
            {
              name: "logo_url",
              label: t("mk.brand_logo"),
              kind: "text",
              wide: true,
              nullable: true,
              placeholder: "https://",
              help: t("mk.brand_logo_help"),
            },
            {
              name: "accent_color",
              label: t("mk.brand_accent"),
              kind: "text",
              short: true,
              nullable: true,
              placeholder: "#4f46e5",
            },
          ]}
          value={{
            logo_url: s.preference_center?.logo_url ?? null,
            accent_color: s.preference_center?.accent_color ?? null,
          }}
          onSave={(c) => save.mutate({ env_id: env.id, preference_center: c })}
        />
      </Section>
    </>
  );
}

const capKey = (c: Cap, i: number) => `${i}-${c.channel}-${c.category}`;

/** The frequency caps: at most `max` messages of a channel and category per window. */
function Caps({ caps, disabled }: { caps: Cap[]; disabled: boolean }) {
  const { env } = useScope();
  const [rows, setRows] = useState(caps.map((c) => ({ ...c, per: formatMs(c.per_ms) ?? "" })));
  const save = useSave("messaging_settings.update");
  const set = (i: number, p: Partial<(typeof rows)[number]>) =>
    setRows(rows.map((r, j) => (j === i ? { ...r, ...p } : r)));
  const valid = rows.every((r) => r.max > 0 && parseDuration(r.per) != null);
  const dirty =
    JSON.stringify(rows.map(({ per, ...c }) => ({ ...c, per_ms: parseDuration(per) }))) !==
    JSON.stringify(caps.map((c) => ({ ...c, per_ms: c.per_ms ?? null })));
  // the same body and save bar as SettingsForm, so both cards on the page read alike
  return (
    <div data-slot="settings-form" className="flex flex-col">
      <div className="flex flex-col gap-3 p-4">
        {rows.length === 0 && <p className="text-body text-muted-foreground">{t("mk.no_caps")}</p>}
        {rows.map((r, i) => (
          <div key={capKey(r, i)} className="flex flex-wrap items-center gap-2">
            <Choice
              label={t("mk.channel")}
              value={r.channel}
              onChange={(v) => set(i, { channel: v })}
              options={CHANNELS.map((c) => ({ value: c, label: label("channel", c) }))}
            />
            <Choice
              label={t("mk.category")}
              value={r.category}
              onChange={(v) => set(i, { category: v as Category })}
              options={CATEGORIES.map((c) => ({ value: c, label: label("category", c) }))}
            />
            <Input
              type="number"
              min={1}
              aria-label={t("mk.cap_max")}
              value={r.max}
              disabled={disabled}
              className="w-20"
              onChange={(e) => set(i, { max: Number(e.target.value) })}
            />
            <span className="text-body text-muted-foreground">{t("mk.per")}</span>
            <Input
              aria-label={t("mk.cap_window")}
              value={r.per}
              disabled={disabled}
              placeholder="7d"
              aria-invalid={parseDuration(r.per) == null || undefined}
              className="w-24 font-mono"
              onChange={(e) => set(i, { per: e.target.value })}
            />
            {!disabled && (
              <Button
                size="icon-sm"
                variant="ghost"
                aria-label={t("mk.remove_cap")}
                onClick={() => setRows(rows.filter((_, j) => j !== i))}
              >
                <X aria-hidden />
              </Button>
            )}
          </div>
        ))}
        {!disabled && (
          <div>
            <Button
              size="sm"
              variant="ghost"
              onClick={() =>
                setRows([...rows, { channel: "email", category: "marketing", max: 3, per: "7d" }])
              }
            >
              <Plus aria-hidden />
              {t("mk.add_cap")}
            </Button>
          </div>
        )}
      </div>
      {!disabled && (
        <div className="flex min-h-12 flex-wrap items-center justify-between gap-x-4 gap-y-2 rounded-b-xl border-t bg-muted/50 px-4 py-2.5">
          <p className="min-w-0 text-meta text-muted-foreground" aria-live="polite">
            {dirty ? t("settings.unsaved") : null}
          </p>
          <div className="ms-auto flex items-center gap-2">
            {dirty && (
              <Button
                type="button"
                variant="ghost"
                onClick={() => setRows(caps.map((c) => ({ ...c, per: formatMs(c.per_ms) ?? "" })))}
              >
                {t("settings.reset")}
              </Button>
            )}
            <Button
              disabled={!dirty || !valid}
              loading={save.isPending}
              onClick={() =>
                save.mutate({
                  env_id: env.id,
                  caps: rows.map(({ per, window: _w, ...c }) => ({
                    ...c,
                    per_ms: parseDuration(per),
                  })),
                })
              }
            >
              {t("mk.save")}
            </Button>
          </div>
        </div>
      )}
    </div>
  );
}
