// A member signs in the dashboard (22 §14.6): the document as it was sent, the text fields that are theirs, their
// signature, and their agreement to sign electronically. The server asks for the password again when that is due.
import { type FormEvent, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { DocumentFrame, PdfFrame, useLegal, useLegalSettings } from "@/components/legal/parts";
import {
  emptySignature,
  SignaturePad,
  type SignatureValue,
  signatureInput,
  signed,
} from "@/components/legal/signature";
import { Loaded } from "@/components/settings/kit";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { type DocumentDetail, type Envelope, myTurn } from "@/lib/legal";
import { toast } from "@/lib/toast";

export function CountersignSheet({
  envelope,
  onClose,
}: {
  envelope: Envelope | null;
  onClose: () => void;
}) {
  const [last, setLast] = useState(envelope);
  if (envelope && envelope !== last) setLast(envelope);
  const e = envelope ?? last;
  return (
    <Sheet open={!!envelope} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="lg">
        <SheetHeader>
          <SheetTitle>{t("lge.sign_title", { number: e?.document_number ?? "" })}</SheetTitle>
        </SheetHeader>
        {e && <Sign key={`${e.id}-${!!envelope}`} e={e} onDone={onClose} />}
      </SheetPopup>
    </Sheet>
  );
}

function Sign({ e, onDone }: { e: Envelope; onDone: () => void }) {
  const { pid, me } = useLegal();
  const settings = useLegalSettings();
  const mine = myTurn(e, me.member.id);
  const has = !!settings.data?.stored_signatures.some((s) => s.member_id === me.member.id);
  const [value, setValue] = useState<SignatureValue | null>(null);
  const v = value ?? emptySignature(mine?.name ?? me.member.name ?? "", has);
  const [agreed, setAgreed] = useState(false);
  const [values, setValues] = useState<Record<string, string>>({});
  const texts = e.fields.filter((f) => f.kind === "text" && f.signer === mine?.id);
  const missing = texts.some((f) => f.required !== false && !values[f.key ?? ""]?.trim());
  const doc = useOpQuery<DocumentDetail>("legal_documents.get", {
    project_id: pid,
    id: e.document_id,
    version: e.version,
  });
  const uploaded = doc.data?.version?.source === "uploaded";
  const file = useOpQuery<{ data: string | null }>(
    "legal_documents.download",
    { project_id: pid, id: e.document_id, version: e.version, inline: true },
    { enabled: uploaded },
  );
  const sign = useOpMutation<Envelope>("legal_envelopes.countersign", {
    onSuccess: () => {
      toast.success(t("lge.signed"));
      onDone();
    },
  });
  const ready = agreed && signed(v) && !missing && !!doc.data?.version;
  const submit = (ev: FormEvent) => {
    ev.preventDefault();
    if (!ready) return;
    sign.mutate({
      project_id: pid,
      id: e.id,
      ...signatureInput(v),
      consent: true,
      // the version that was read: the server refuses another one
      sha256: doc.data?.version?.sha256,
      ...(texts.length > 0 && { values }),
    });
  };
  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <SheetBody className="flex flex-col gap-6">
        <Loaded q={doc} rows={4}>
          {(d) =>
            uploaded ? (
              <PdfFrame data={file.data?.data} title={d.document.title} className="h-[45dvh]" />
            ) : (
              <DocumentFrame
                html={d.html ?? ""}
                title={d.document.title}
                lang={d.version?.locale}
                className="h-[45dvh] min-h-72"
              />
            )
          }
        </Loaded>
        {texts.map((f) => (
          <Field key={f.key}>
            <FieldLabel>
              {f.label}
              {f.required !== false && <span className="text-destructive-foreground"> *</span>}
            </FieldLabel>
            <Input
              maxLength={300}
              value={values[f.key ?? ""] ?? ""}
              onChange={(ev) => setValues((x) => ({ ...x, [f.key ?? ""]: ev.target.value }))}
            />
          </Field>
        ))}
        <SignaturePad value={v} onChange={setValue} stored={has} />
      </SheetBody>
      <SheetFooter className="flex-wrap items-center gap-3">
        {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control inside the label */}
        <label className="me-auto flex min-w-0 cursor-pointer items-center gap-2 text-body">
          <Checkbox checked={agreed} onCheckedChange={(on) => setAgreed(on === true)} />
          {t("lge.agree")}
        </label>
        <Button type="submit" loading={sign.isPending} disabled={!ready}>
          {t("lge.sign")}
        </Button>
        {sign.error && (
          <div className="basis-full">
            <ErrorFix error={sign.error} />
          </div>
        )}
      </SheetFooter>
    </form>
  );
}
