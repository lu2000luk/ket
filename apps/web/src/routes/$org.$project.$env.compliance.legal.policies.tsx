// `/compliance/legal/policies` (22 §15): the public documents with their address, what is live and what waits to be
// published. A kind without a document shows how to start one. Publishing asks about the consent banner.
import { createFileRoute, Link } from "@tanstack/react-router";
import { FileText, History, Pencil, Plus } from "lucide-react";
import { useState } from "react";
import { type NewDocument, NewDocumentSheet } from "@/components/legal/new-document";
import { DocStatus, linkClass, useLegal, useTemplates } from "@/components/legal/parts";
import { legalTabs } from "@/components/legal/tabs";
import { useDocumentActions } from "@/components/legal/use-document-actions";
import { Panel } from "@/components/page";
import { Ago, Loaded, SettingsPage } from "@/components/settings/kit";
import { NoAccess } from "@/components/states";
import { type ActionList, ActionMenu, ContextMenu } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { CopyButton } from "@/components/ui/copy-value";
import { useOpAll } from "@/lib/data";
import { t } from "@/lib/i18n";
import { type LegalDocument, lg } from "@/lib/legal";

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/policies")({
  head: () => ({ meta: [{ title: `${t("lg.tab_policies")} · Ket` }] }),
  component: PoliciesPage,
});

const KINDS = ["privacy_policy", "cookie_policy", "terms", "subprocessors", "ropa"] as const;
const OVER = ["archived", "superseded", "void"];

function PoliciesPage() {
  const { pid, base, params, canRead, canWrite } = useLegal();
  const navigate = Route.useNavigate();
  const [creating, setCreating] = useState<NewDocument | null>(null);
  const { actions, next, dialogs } = useDocumentActions();
  const q = useOpAll<{ documents: LegalDocument[] }>(
    "legal_documents.list",
    { project_id: pid, audience: "public", limit: 200 },
    { enabled: canRead },
  );
  const templates = useTemplates({ audience: "public" }).data?.templates ?? [];
  if (!canRead) return <NoAccess />;
  const open = (id: string, tab?: "versions") =>
    void navigate({
      to: "/$org/$project/$env/compliance/legal/documents/$documentId",
      params: { ...params, documentId: id },
      search: tab ? { tab } : {},
    });
  const start = (type?: string) =>
    setCreating({
      from: "template",
      // one of our own before the built-in one
      template: (
        templates.find((x) => x.type === type && x.source !== "builtin" && x.version > 0) ??
        templates.find((x) => x.type === type)
      )?.id,
    });
  return (
    <SettingsPage
      title={t("nav.legal")}
      tabs={legalTabs(base)}
      actions={
        canWrite && (
          <Button onClick={() => start("custom")}>
            <Plus aria-hidden />
            {t("lgo.new")}
          </Button>
        )
      }
    >
      <Loaded q={q} rows={5}>
        {({ documents }) => {
          const live = documents.filter((d) => !OVER.includes(d.status));
          const others = live.filter((d) => !(KINDS as readonly string[]).includes(d.type));
          const rows: { type: string; doc?: LegalDocument }[] = [
            ...KINDS.flatMap((type) => {
              const own = live.filter((d) => d.type === type);
              return own.length > 0 ? own.map((doc) => ({ type, doc })) : [{ type }];
            }),
            ...others.map((doc) => ({ type: doc.type, doc })),
          ];
          return (
            <Panel className="flex flex-col divide-y">
              {rows.map(({ type, doc }) =>
                doc ? (
                  <PolicyRow
                    key={doc.id}
                    doc={doc}
                    next={next(doc)}
                    actions={[
                      {
                        id: "edit",
                        label: t("lg.edit"),
                        icon: <Pencil aria-hidden />,
                        onSelect: () => open(doc.id),
                      },
                      {
                        id: "versions",
                        label: t("lgd.tab_versions"),
                        icon: <History aria-hidden />,
                        onSelect: () => open(doc.id, "versions"),
                      },
                      "separator",
                      ...actions(doc),
                    ]}
                  />
                ) : (
                  <div key={type} className="flex min-h-16 items-center gap-3 px-4 py-3">
                    <FileText aria-hidden className="size-4 shrink-0 text-muted-foreground" />
                    <span className="min-w-0 flex-1 truncate text-body text-muted-foreground">
                      {lg("type", type)}
                    </span>
                    {canWrite && (
                      <Button size="sm" variant="outline" onClick={() => start(type)}>
                        {t("lgo.create")}
                      </Button>
                    )}
                  </div>
                ),
              )}
            </Panel>
          );
        }}
      </Loaded>
      <NewDocumentSheet
        key={creating?.from === "template" ? creating.template : "new"}
        value={creating}
        onClose={() => setCreating(null)}
        onCreated={(d) => open(d.id)}
      />
      {dialogs}
    </SettingsPage>
  );
}

function PolicyRow({
  doc,
  next,
  actions,
}: {
  doc: LegalDocument;
  next: ReturnType<ReturnType<typeof useDocumentActions>["next"]>;
  actions: ActionList;
}) {
  const { params } = useLegal();
  const outdated = doc.published_version !== null && doc.published_version !== doc.current_version;
  return (
    <ContextMenu
      actions={actions}
      className="flex min-h-16 min-w-0 flex-wrap items-center gap-x-3 gap-y-2 px-4 py-3"
    >
      <FileText aria-hidden className="size-4 shrink-0 text-muted-foreground" />
      <div className="flex min-w-56 flex-1 flex-col gap-0.5">
        <span className="flex min-w-0 items-center gap-2">
          <Link
            to="/$org/$project/$env/compliance/legal/documents/$documentId"
            params={{ ...params, documentId: doc.id }}
            search={{}}
            className={`${linkClass} truncate font-medium text-body`}
          >
            {doc.title}
          </Link>
          <DocStatus status={doc.status} />
          {doc.facts_changed && <Badge variant="warning">{t("lgd.facts_changed")}</Badge>}
        </span>
        <span className="flex min-h-6 min-w-0 items-center gap-1 text-meta text-muted-foreground">
          {doc.published_version !== null && doc.public_url ? (
            <>
              <a
                href={doc.public_url}
                target="_blank"
                rel="noreferrer"
                className={`${linkClass} min-w-0 truncate font-mono`}
              >
                {doc.public_url.replace(/^https?:\/\//, "")}
              </a>
              <CopyButton text={doc.public_url} label={t("lgd.copy_url")} />
            </>
          ) : (
            t("lgo.private")
          )}
        </span>
      </div>
      <span className="text-meta text-muted-foreground tabular-nums">
        {doc.published_version !== null && (
          <>
            {t("lg.version_n", { n: doc.published_version })}
            {" · "}
            <Ago at={doc.published_at} />
          </>
        )}
        {outdated && (
          <Badge variant="outline" className="ms-2">
            {t("lgo.waiting", { n: doc.current_version })}
          </Badge>
        )}
      </span>
      <span className="flex items-center gap-1">
        {next && (
          <Button
            size="sm"
            variant="outline"
            loading={next.pending}
            onClick={() => void next.onSelect?.()}
          >
            {next.label}
          </Button>
        )}
        <ActionMenu size="icon-sm" actions={actions} />
      </span>
    </ContextMenu>
  );
}
