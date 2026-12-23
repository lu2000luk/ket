// What can be done to a legal document, the same in the list's row menus, on its page and on the policies: render, send
// for signature, publish, download, archive, void. Render `dialogs` once.
import { useNavigate } from "@tanstack/react-router";
import {
  Archive,
  Ban,
  CircleSlash,
  Download,
  ExternalLink,
  FileCheck2,
  Globe,
  PenLine,
  Sparkles,
} from "lucide-react";
import { type ReactNode, useState } from "react";
import { type AssistAsk, AssistSheet } from "@/components/legal/assist";
import { useFile, useLegal } from "@/components/legal/parts";
import { PublishDialog } from "@/components/legal/publish-dialog";
import { useSave } from "@/components/settings/kit";
import { type ActionList, copyAction, type MenuAction } from "@/components/ui/action-menu";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Textarea } from "@/components/ui/textarea";
import { t } from "@/lib/i18n";
import type { LegalDocument } from "@/lib/legal";
import { can } from "@/lib/session";

/** Whether its text can still change: made from a template, and neither out for signature nor over. */
export const renderable = (d: LegalDocument) =>
  d.template_id !== null && ["draft", "ready", "declined", "published"].includes(d.status);
const live = (d: LegalDocument) => d.published_version !== null;

export function useDocumentActions({ onVoided }: { onVoided?: () => void } = {}): {
  actions: (d: LegalDocument) => ActionList;
  /** the action a page shows as its button: what this document needs next */
  next: (d: LegalDocument) => MenuAction | null;
  dialogs: ReactNode;
  busy: boolean;
} {
  const { pid, project, base, canWrite, canAdmin } = useLegal();
  const navigate = useNavigate();
  const [publishing, setPublishing] = useState<LegalDocument | null>(null);
  const [voiding, setVoiding] = useState<LegalDocument | null>(null);
  const [reason, setReason] = useState("");
  const [last, setLast] = useState(voiding);
  if (voiding && voiding !== last) setLast(voiding);
  const [asking, setAsking] = useState<AssistAsk | null>(null);
  const render = useSave("legal_documents.render", undefined, t("lgd.rendered"));
  const unpublish = useSave("legal_documents.unpublish", undefined, t("lgd.unpublished"));
  const archive = useSave("legal_documents.archive", undefined, t("lgd.archived"));
  const voided = useSave("legal_documents.void", onVoided, t("lgd.voided"));
  const file = useFile("legal_documents.download");
  const id = (d: LegalDocument) => ({ project_id: pid, id: d.id });

  const act = {
    render: (d: LegalDocument): MenuAction => ({
      id: "render",
      label: d.current_version > 0 ? t("lgd.render_again") : t("lgd.render"),
      icon: <FileCheck2 aria-hidden />,
      pending: render.isPending,
      onSelect: () => render.mutateAsync(id(d)),
    }),
    send: (d: LegalDocument): MenuAction => ({
      id: "send",
      label: t("lgd.send"),
      icon: <PenLine aria-hidden />,
      onSelect: () =>
        void navigate({ to: `${base}/signatures/new` as "/", search: { document: d.id } as never }),
    }),
    publish: (d: LegalDocument): MenuAction => ({
      id: "publish",
      label: live(d) ? t("lgd.publish_again") : t("lgd.publish"),
      icon: <Globe aria-hidden />,
      onSelect: () => setPublishing(d),
    }),
  };
  const isPublic = (d: LegalDocument) => d.audience === "public";
  const outdated = (d: LegalDocument) => live(d) && d.published_version !== d.current_version;
  const canPublish = (d: LegalDocument) =>
    canAdmin &&
    isPublic(d) &&
    d.current_version > 0 &&
    (!live(d) || outdated(d)) &&
    d.status !== "draft";
  const canSend = (d: LegalDocument) =>
    canAdmin && d.audience === "customer" && (d.status === "ready" || d.status === "declined");

  const next = (d: LegalDocument): MenuAction | null => {
    if (d.status === "draft" && canWrite) return act.render(d);
    if (canSend(d)) return act.send(d);
    if (canPublish(d)) return act.publish(d);
    return null;
  };

  const actions = (d: LegalDocument): ActionList => {
    const primary = next(d);
    return [
      primary,
      canWrite && renderable(d) && primary?.id !== "render" && act.render(d),
      d.current_version > 0 && {
        id: "download",
        label: t("lgd.download"),
        icon: <Download aria-hidden />,
        onSelect: () => file.mutateAsync(id(d)),
      },
      live(d) &&
        !!d.public_url && {
          id: "page",
          label: t("lgd.open_page"),
          icon: <ExternalLink aria-hidden />,
          href: d.public_url,
          newTab: true,
        },
      live(d) && !!d.public_url && copyAction("copy-url", t("lgd.copy_url"), d.public_url),
      copyAction("copy-number", t("lgd.copy_number"), d.number),
      "separator",
      can(project, "agent:read") &&
        d.current_version > 0 && {
          id: "check",
          label: t("lga.check"),
          icon: <Sparkles aria-hidden />,
          onSelect: () => setAsking({ task: "check", document: d }),
        },
      can(project, "agent:read") &&
        d.current_version > 0 && {
          id: "explain",
          label: t("lga.explain"),
          icon: <Sparkles aria-hidden />,
          onSelect: () => setAsking({ task: "explain", document: d }),
        },
      can(project, "agent:read") &&
        d.audience === "customer" && {
          id: "review",
          label: t("lga.review"),
          icon: <Sparkles aria-hidden />,
          onSelect: () => setAsking({ task: "review", document: d }),
        },
      "separator",
      canAdmin &&
        live(d) && {
          id: "unpublish",
          label: t("lgd.unpublish"),
          icon: <CircleSlash aria-hidden />,
          confirm: {
            title: t("lgd.unpublish_title", { name: d.title }),
            description: t("lgd.unpublish_body", { url: d.public_url ?? "" }),
          },
          onSelect: () => unpublish.mutateAsync(id(d)),
        },
      canWrite &&
        d.status !== "archived" && {
          id: "archive",
          label: t("lgd.archive"),
          icon: <Archive aria-hidden />,
          disabled:
            d.status === "out_for_signature"
              ? t("lgd.archive_open")
              : live(d)
                ? t("lgd.archive_public")
                : undefined,
          confirm: {
            title: t("lgd.archive_title", { number: d.number }),
            description: t("lgd.archive_body"),
          },
          onSelect: () => archive.mutateAsync(id(d)),
        },
      canAdmin &&
        d.audience !== "public" &&
        !["void", "archived", "superseded"].includes(d.status) && {
          id: "void",
          label: t("lgd.void"),
          icon: <Ban aria-hidden />,
          destructive: true,
          confirm: "dialog",
          disabled: d.status === "out_for_signature" ? t("lgd.void_open") : undefined,
          onSelect: () => {
            setReason("");
            setVoiding(d);
          },
        },
    ];
  };

  const dialogs = (
    <>
      <PublishDialog doc={publishing} onClose={() => setPublishing(null)} />
      <AssistSheet ask={asking} onClose={() => setAsking(null)} />
      <ConfirmDialog
        open={!!voiding}
        onOpenChange={(o) => !o && setVoiding(null)}
        title={t("lgd.void_title", { number: last?.number ?? "" })}
        description={t("lgd.void_body")}
        confirmLabel={t("lgd.void")}
        disabled={!reason.trim()}
        extra={
          <Field>
            <FieldLabel>{t("lgd.void_reason")}</FieldLabel>
            <Textarea
              autoFocus
              rows={2}
              maxLength={500}
              value={reason}
              onChange={(e) => setReason(e.target.value)}
            />
          </Field>
        }
        onConfirm={() => last && voided.mutateAsync({ ...id(last), reason: reason.trim() })}
      />
    </>
  );
  return { actions, next, dialogs, busy: render.isPending };
}
