// Publishing a policy or record at its public address (22 §15.1): the address, a line for the change log, and for a
// privacy or cookie policy whether the consent banner links to it and asks everybody again.
import { type FormEvent, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { useLegal } from "@/components/legal/parts";
import { Alert, AlertDescription } from "@/components/ui/alert";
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
import { Picker } from "@/components/ui/picker";
import { Switch } from "@/components/ui/switch";
import { useOpMutation } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { LegalDocument } from "@/lib/legal";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

/** The address a type gets when none is given (`Ket.Legal.Publishing`). */
const SLUGS: Record<string, string> = {
  privacy_policy: "privacy",
  cookie_policy: "cookies",
  terms: "terms",
  subprocessors: "subprocessors",
  ropa: "ropa",
};
const onBanner = (type: string) => type === "privacy_policy" || type === "cookie_policy";

export function PublishDialog({
  doc,
  onClose,
}: {
  doc: LegalDocument | null;
  onClose: () => void;
}) {
  const [last, setLast] = useState(doc);
  if (doc && doc !== last) setLast(doc);
  const shown = doc ?? last;
  return (
    <Dialog open={!!doc} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="sm">
        <DialogHeader>
          <DialogTitle>{t("lgd.publish_title", { name: shown?.title ?? "" })}</DialogTitle>
        </DialogHeader>
        {shown && <PublishForm key={`${shown.id}-${!!doc}`} doc={shown} onDone={onClose} />}
      </DialogPopup>
    </Dialog>
  );
}

function PublishForm({ doc, onDone }: { doc: LegalDocument; onDone: () => void }) {
  const { pid, project, env } = useLegal();
  const [slug, setSlug] = useState(doc.slug ?? SLUGS[doc.type] ?? doc.number.toLowerCase());
  const [note, setNote] = useState("");
  const [reprompt, setReprompt] = useState(false);
  const [link, setLink] = useState(false);
  const [envs, setEnvs] = useState<string[]>([doc.env_id ?? env.id]);
  const publish = useOpMutation<{ warning: string | null }>("legal_documents.publish", {
    onSuccess: (r) => {
      if (r.warning) toast.error(new Error(r.warning));
      else toast.success(t("lgd.published"));
      onDone();
    },
  });
  const banner = onBanner(doc.type) && can(project, "compliance:admin");
  const ok = /^[a-z0-9]+(-[a-z0-9]+)*$/.test(slug) && slug.length <= 80;
  const moves = !!doc.slug && doc.published_version !== null && slug !== doc.slug;
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (!ok) return;
    publish.mutate({
      project_id: pid,
      id: doc.id,
      slug,
      ...(note.trim() && { note: note.trim() }),
      ...(banner && (reprompt || link) && { reprompt, set_banner_link: link, env_ids: envs }),
    });
  };
  const toggle = (label: string, on: boolean, set: (v: boolean) => void) => (
    <Field>
      <div className="flex w-full items-center justify-between gap-3">
        <FieldLabel>{label}</FieldLabel>
        <Switch aria-label={label} checked={on} onCheckedChange={set} />
      </div>
    </Field>
  );
  return (
    <form onSubmit={submit}>
      <DialogPanel className="flex flex-col gap-4">
        <Field>
          <FieldLabel>{t("lgd.slug")}</FieldLabel>
          <Input
            className="font-mono"
            value={slug}
            maxLength={80}
            aria-invalid={!ok || undefined}
            onChange={(e) => setSlug(e.target.value.toLowerCase())}
          />
          <FieldDescription className="min-h-4">
            {!ok ? t("lgd.slug_bad") : moves ? t("lgd.slug_moves", { old: doc.slug ?? "" }) : null}
          </FieldDescription>
        </Field>
        <Field>
          <FieldLabel>{t("lgd.change_note")}</FieldLabel>
          <Input
            value={note}
            maxLength={500}
            placeholder={t("lgd.change_note_example")}
            onChange={(e) => setNote(e.target.value)}
          />
        </Field>
        {banner && (
          <>
            {toggle(t("lgd.banner_link"), link, setLink)}
            {toggle(t("lgd.reprompt"), reprompt, setReprompt)}
            {(reprompt || link) && project.environments.length > 1 && (
              <Field>
                <FieldLabel>{t("lgd.banner_envs")}</FieldLabel>
                <Picker
                  multiple
                  label={t("lgd.banner_envs")}
                  placeholder={t("lgd.banner_envs")}
                  options={project.environments.map((x) => ({ value: x.id, label: x.name }))}
                  value={envs}
                  onChange={setEnvs}
                />
              </Field>
            )}
            {reprompt && (
              <Alert variant="warning">
                <AlertDescription>{t("lgd.reprompt_note")}</AlertDescription>
              </Alert>
            )}
          </>
        )}
        <ErrorFix error={publish.error} />
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button type="button" variant="outline" />}>
          {t("common.cancel")}
        </DialogClose>
        <Button
          type="submit"
          loading={publish.isPending}
          disabled={!ok || ((reprompt || link) && envs.length === 0)}
        >
          {t("lgd.publish")}
        </Button>
      </DialogFooter>
    </form>
  );
}
