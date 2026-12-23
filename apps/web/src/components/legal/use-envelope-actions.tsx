// What can be done to an envelope, the same in the list's row menus and on its page: sign it as a member, remind,
// download, open its document, void. Render `dialogs` once.
import { Ban, BellRing, Download, FileText, PenLine, ScrollText, Send } from "lucide-react";
import { type ReactNode, useState } from "react";
import { CountersignSheet } from "@/components/legal/countersign";
import { useFile, useLegal } from "@/components/legal/parts";
import { useSave } from "@/components/settings/kit";
import { type ActionList, copyAction } from "@/components/ui/action-menu";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Textarea } from "@/components/ui/textarea";
import { t } from "@/lib/i18n";
import { type Envelope, myTurn, openEnvelope } from "@/lib/legal";

export function useEnvelopeActions(): {
  actions: (e: Envelope) => ActionList;
  dialogs: ReactNode;
  sign: (e: Envelope) => void;
} {
  const { pid, me, base, canAdmin, canWrite } = useLegal();
  const [voiding, setVoiding] = useState<Envelope | null>(null);
  const [last, setLast] = useState(voiding);
  if (voiding && voiding !== last) setLast(voiding);
  const [reason, setReason] = useState("");
  const [signing, setSigning] = useState<Envelope | null>(null);
  const remind = useSave("legal_envelopes.remind", undefined, t("lge.reminded"));
  const cancel = useSave("legal_envelopes.void", undefined, t("lge.voided"));
  const file = useFile("legal_envelopes.download");
  const actions = (e: Envelope): ActionList => {
    const id = { project_id: pid, id: e.id };
    return [
      canAdmin &&
        !!myTurn(e, me.member.id) && {
          id: "sign",
          label: t("lge.sign_now"),
          icon: <PenLine aria-hidden />,
          onSelect: () => setSigning(e),
        },
      canAdmin &&
        openEnvelope(e.status) &&
        !e.embedded && {
          id: "remind",
          label: t("lge.remind"),
          icon: <BellRing aria-hidden />,
          onSelect: () => remind.mutateAsync(id),
        },
      e.status === "completed" && {
        id: "download",
        label: t("lge.download_signed"),
        icon: <Download aria-hidden />,
        onSelect: () => file.mutateAsync(id),
      },
      e.certificate && {
        id: "certificate",
        label: t("lge.download_certificate"),
        icon: <ScrollText aria-hidden />,
        onSelect: () => file.mutateAsync({ ...id, file: "certificate" }),
      },
      {
        id: "document",
        label: t("lge.open_document"),
        icon: <FileText aria-hidden />,
        href: `${base}/documents/${e.document_id}`,
      },
      canWrite &&
        canAdmin &&
        ["voided", "declined", "expired", "failed"].includes(e.status) && {
          id: "again",
          label: t("lge.send_again"),
          icon: <Send aria-hidden />,
          href: `${base}/signatures/new?document=${e.document_id}`,
        },
      !!e.sha256 && copyAction("hash", t("lgd.copy_hash"), e.sha256),
      canAdmin &&
        (openEnvelope(e.status) || e.status === "draft") && {
          id: "void",
          label: e.status === "draft" ? t("lge.discard") : t("lge.void"),
          icon: <Ban aria-hidden />,
          destructive: true,
          confirm: "dialog",
          onSelect: () => {
            setReason("");
            setVoiding(e);
          },
        },
    ];
  };
  const sent = last?.status !== "draft";
  const dialogs = (
    <>
      <ConfirmDialog
        open={!!voiding}
        onOpenChange={(o) => !o && setVoiding(null)}
        title={
          sent
            ? t("lge.void_title", { number: last?.document_number ?? "" })
            : t("lge.discard_title", { number: last?.document_number ?? "" })
        }
        description={sent ? t("lge.void_body") : t("lge.discard_body")}
        confirmLabel={sent ? t("lge.void") : t("lge.discard")}
        extra={
          sent && (
            <Field>
              <FieldLabel>{t("lge.void_reason")}</FieldLabel>
              <Textarea
                autoFocus
                rows={2}
                maxLength={500}
                value={reason}
                onChange={(x) => setReason(x.target.value)}
              />
            </Field>
          )
        }
        onConfirm={() =>
          last &&
          cancel.mutateAsync({
            project_id: pid,
            id: last.id,
            ...(reason.trim() && { reason: reason.trim() }),
          })
        }
      />
      <CountersignSheet envelope={signing} onClose={() => setSigning(null)} />
    </>
  );
  return { actions, dialogs, sign: setSigning };
}
