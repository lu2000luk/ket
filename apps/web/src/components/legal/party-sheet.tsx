// A counterparty of the legal documents (22 §12.2): who they are, who signs and who hears about changes. Names and
// emails the server withheld (no `pii:read`) are left out of the form, so saving never clears them.
import { Plus, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { MaybeMasked } from "@/components/compliance/parts";
import { ErrorFix } from "@/components/error-fix";
import { useLegal } from "@/components/legal/parts";
import { Button } from "@/components/ui/button";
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
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { useOpMutation } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { Party } from "@/lib/legal";
import { toast } from "@/lib/toast";

type Text =
  | "country"
  | "registration_number"
  | "vat_number"
  | "website"
  | "group_type"
  | "group_key";
interface Contact {
  name?: string | null;
  email?: string | null;
  phone?: string | null;
  role?: string | null;
}

export function PartySheet({
  open,
  party,
  name,
  onOpenChange,
  onSaved,
}: {
  open: boolean;
  /** what is edited; a new one has none */
  party?: Party;
  /** the name a new one starts with */
  name?: string;
  onOpenChange: (open: boolean) => void;
  onSaved?: (party: Party) => void;
}) {
  return (
    <Sheet open={open} onOpenChange={onOpenChange}>
      <SheetPopup size="md">
        <SheetHeader>
          <SheetTitle>{party ? party.legal_name : t("lgp.new")}</SheetTitle>
        </SheetHeader>
        <PartyForm
          key={`${party?.id}-${open}`}
          party={party}
          name={name}
          onSaved={(p) => {
            onSaved?.(p);
            onOpenChange(false);
          }}
        />
      </SheetPopup>
    </Sheet>
  );
}

function PartyForm({
  party,
  name,
  onSaved,
}: {
  party?: Party;
  name?: string;
  onSaved: (party: Party) => void;
}) {
  const { pid, canWrite } = useLegal();
  const [f, setF] = useState(() => ({
    legal_name: party?.legal_name ?? name ?? "",
    address: party?.address ?? "",
    country: party?.country ?? "",
    registration_number: party?.registration_number ?? "",
    vat_number: party?.vat_number ?? "",
    website: party?.website ?? "",
    group_type: party?.group_type ?? "",
    group_key: party?.group_key ?? "",
    notices: party?.notices ?? true,
  }));
  const masked = !!party?.masked;
  const [signatory, setSignatory] = useState({
    name: party?.signatory?.name ?? "",
    title: party?.signatory?.title ?? "",
    email: party?.signatory?.email ?? "",
  });
  const [contacts, setContacts] = useState<Contact[]>(party?.contacts ?? []);
  const save = useOpMutation<Party>(party ? "legal_parties.update" : "legal_parties.create", {
    onSuccess: (p) => {
      toast.success(party ? t("settings.saved") : t("lgp.created"));
      onSaved(p);
    },
  });
  const submit = (e: FormEvent) => {
    e.preventDefault();
    const text = Object.fromEntries(
      Object.entries(f)
        .filter(([k, v]) => k !== "notices" && (party || v !== ""))
        .map(([k, v]) => [k, typeof v === "string" ? v.trim() || null : v]),
    );
    const some = (o: object) => Object.values(o).some((v) => typeof v === "string" && v.trim());
    save.mutate({
      project_id: pid,
      ...(party && { id: party.id }),
      ...text,
      legal_name: f.legal_name.trim(),
      notices: f.notices,
      ...(!masked && {
        signatory: some(signatory)
          ? Object.fromEntries(Object.entries(signatory).map(([k, v]) => [k, v.trim() || null]))
          : null,
        contacts: contacts.filter(some),
      }),
    });
  };
  const input = (k: Text, props: object = {}) => (
    <Field>
      <FieldLabel>{t(`lg.co.${k}` as "lg.co.country")}</FieldLabel>
      <Input
        value={f[k]}
        maxLength={300}
        onChange={(e) => setF((o) => ({ ...o, [k]: e.target.value }))}
        {...props}
      />
    </Field>
  );
  const person = (k: "name" | "title" | "email") => (
    <Field>
      <FieldLabel>{t(`lgp.${k}`)}</FieldLabel>
      <Input
        type={k === "email" ? "email" : "text"}
        autoComplete="off"
        value={signatory[k]}
        maxLength={320}
        onChange={(e) => setSignatory((s) => ({ ...s, [k]: e.target.value }))}
      />
    </Field>
  );
  const contact = (i: number, v: Contact) =>
    setContacts((list) => list.map((c, n) => (n === i ? { ...c, ...v } : c)));
  return (
    <form onSubmit={submit} className="flex min-h-0 flex-1 flex-col">
      <SheetBody>
        <fieldset disabled={!canWrite} className="flex min-w-0 flex-col gap-5">
          <Field>
            <FieldLabel>{t("lg.co.legal_name")}</FieldLabel>
            <Input
              autoFocus={!party}
              required
              maxLength={300}
              value={f.legal_name}
              placeholder="Example GmbH"
              onChange={(e) => setF((o) => ({ ...o, legal_name: e.target.value }))}
            />
          </Field>
          <Field>
            <FieldLabel>{t("lg.co.address")}</FieldLabel>
            <Textarea
              rows={2}
              maxLength={1000}
              value={f.address}
              onChange={(e) => setF((o) => ({ ...o, address: e.target.value }))}
            />
          </Field>
          <div className="grid gap-4 sm:grid-cols-2">
            {input("country", { placeholder: "DE" })}
            {input("website", { placeholder: "example.com" })}
            {input("registration_number")}
            {input("vat_number")}
          </div>
          <section aria-label={t("lgp.signatory")} className="flex flex-col gap-3">
            <h3 className="text-section">{t("lgp.signatory")}</h3>
            {masked ? (
              <span>
                <MaybeMasked value={null} />
              </span>
            ) : (
              <div className="grid gap-4 sm:grid-cols-2">
                {person("name")}
                {person("title")}
                {person("email")}
              </div>
            )}
          </section>
          {!masked && (
            <section aria-label={t("lgp.contacts")} className="flex flex-col gap-3">
              <div className="flex min-h-7 items-center justify-between gap-2">
                <h3 className="text-section">{t("lgp.contacts")}</h3>
                {canWrite && (
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    disabled={contacts.length >= 20}
                    onClick={() => setContacts((l) => [...l, {}])}
                  >
                    <Plus aria-hidden />
                    {t("lgp.add_contact")}
                  </Button>
                )}
              </div>
              {contacts.map((c, i) => (
                // biome-ignore lint/suspicious/noArrayIndexKey: a contact has no id, and its fields are being typed
                <div key={i} className="flex items-center gap-2">
                  <Input
                    className="min-w-0 flex-1"
                    aria-label={t("lgp.name")}
                    placeholder={t("lgp.name")}
                    value={c.name ?? ""}
                    onChange={(e) => contact(i, { name: e.target.value })}
                  />
                  <Input
                    className="min-w-0 flex-[1.4]"
                    type="email"
                    aria-label={t("lgp.email")}
                    placeholder={t("lgp.email")}
                    value={c.email ?? ""}
                    onChange={(e) => contact(i, { email: e.target.value })}
                  />
                  <Button
                    type="button"
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("lgp.remove_contact", {
                      name: c.name || c.email || String(i + 1),
                    })}
                    onClick={() => setContacts((l) => l.filter((_, n) => n !== i))}
                  >
                    <Trash2 aria-hidden />
                  </Button>
                </div>
              ))}
            </section>
          )}
          <Field>
            <div className="flex w-full items-center justify-between gap-3">
              <FieldLabel>{t("lgp.notices")}</FieldLabel>
              <Switch
                aria-label={t("lgp.notices")}
                checked={f.notices}
                onCheckedChange={(notices) => setF((o) => ({ ...o, notices }))}
              />
            </div>
          </Field>
          <div className="grid gap-4 sm:grid-cols-2">
            {input("group_type", { className: "font-mono", placeholder: "company" })}
            {input("group_key", { className: "font-mono", placeholder: "org_4411" })}
          </div>
        </fieldset>
        <ErrorFix error={save.error} className="pt-4" />
      </SheetBody>
      {canWrite && (
        <SheetFooter>
          <Button type="submit" loading={save.isPending} disabled={!f.legal_name.trim()}>
            {party ? t("common.save") : t("lgp.create")}
          </Button>
        </SheetFooter>
      )}
    </form>
  );
}
