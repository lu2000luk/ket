// The settings of the legal pages (22 §12, §14, §15) that are more than a form of fields: who may sign for the company
// with their stored signature, the seal, the legal bases, the cookies, and how the public pages look and read.
import { Cookie, FileKey, PenLine, Plus, Trash2, UserMinus } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { Num, Toggle } from "@/components/compliance/dsr-form/kit";
import { LogoRow, Origins } from "@/components/compliance/dsr-form/settings-panels";
import { Choice } from "@/components/data/parts";
import { ErrorFix } from "@/components/error-fix";
import { useMembers } from "@/components/feedback/parts";
import { type FieldSpec, Section, SettingsForm, useSave, when } from "@/components/settings/kit";
import { EmptyState } from "@/components/states";
import { type ActionList, ActionMenu, ContextMenu } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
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
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import { Textarea } from "@/components/ui/textarea";
import { LookEditor, Segmented } from "@/components/widgets/look-editor";
import { useOpMutation } from "@/lib/api";
import { languageName, sendable } from "@/lib/dsr";
import { t } from "@/lib/i18n";
import { formatDay, LEGAL_BASES, type LegalSettings, lgOptions, toBase64 } from "@/lib/legal";
import { withContent } from "@/lib/legal-page";
import { toast } from "@/lib/toast";
import type { Look } from "@/lib/widgets";
import { useLegal } from "./parts";
import { emptySignature, SignaturePad, signatureInput, signed } from "./signature";

type Props = { settings: LegalSettings };

/** Saves the given settings. */
function useSettings(done?: () => void) {
  const { pid } = useLegal();
  const save = useSave<LegalSettings>("legal_settings.update", done);
  return {
    pending: save.isPending,
    set: (v: Record<string, unknown>) => save.mutate({ project_id: pid, ...v }),
    setAsync: (v: Record<string, unknown>) => save.mutateAsync({ project_id: pid, ...v }),
  };
}

function SaveBar({
  dirty,
  pending,
  onReset,
  onSave,
}: {
  dirty: boolean;
  pending: boolean;
  onReset: () => void;
  onSave: () => void;
}) {
  return (
    <div className="flex min-h-12 items-center justify-between gap-4 rounded-b-xl border-t bg-muted/50 px-4 py-2.5">
      <p className="text-meta text-muted-foreground" aria-live="polite">
        {dirty && t("settings.unsaved")}
      </p>
      <div className="flex items-center gap-2">
        {dirty && (
          <Button type="button" variant="ghost" onClick={onReset}>
            {t("settings.reset")}
          </Button>
        )}
        <Button type="button" disabled={!dirty} loading={pending} onClick={onSave}>
          {t("common.save")}
        </Button>
      </div>
    </div>
  );
}

export function Authorities({ settings }: Props) {
  const { pid, me, org, canAdmin } = useLegal();
  const members = useMembers(org.id);
  const { set, setAsync, pending } = useSettings();
  const [storing, setStoring] = useState(false);
  const forget = useSave("legal_settings.delete_signature", undefined, t("lgc.forgotten"));
  const ids = settings.signing_authorities;
  const nameOf = (id: string) => members.get(id)?.name || members.get(id)?.email || id;
  const free = [...members.values()].filter((m) => !ids.includes(m.id));
  return (
    <Section
      title={t("lgc.authorities")}
      variant="flush"
      actions={
        canAdmin && (
          <Picker
            size="sm"
            className="w-44"
            label={t("lgc.add_member")}
            placeholder={t("lgc.add_member")}
            disabled={pending || free.length === 0}
            options={free.map((m) => ({
              value: m.id,
              label: m.name || m.email,
              hint: m.name ? m.email : undefined,
            }))}
            value={null}
            onChange={(id) => id && set({ signing_authorities: [...ids, id] })}
          />
        )
      }
    >
      {ids.length === 0 && (
        <EmptyState icon={<PenLine aria-hidden />} title={t("lgc.no_authorities")} level={2} />
      )}
      <ul className="flex flex-col p-1.5 empty:hidden">
        {ids.map((id) => {
          const own = id === me.member.id;
          const stored = settings.stored_signatures.find((s) => s.member_id === id);
          const actions: ActionList = [
            canAdmin &&
              own && {
                id: "store",
                label: stored ? t("lgc.replace_signature") : t("lgc.store_signature"),
                icon: <PenLine aria-hidden />,
                onSelect: () => setStoring(true),
              },
            canAdmin &&
              !!stored && {
                id: "forget",
                label: t("lgc.forget"),
                icon: <Trash2 aria-hidden />,
                destructive: true,
                confirm: {
                  title: t("lgc.forget_title", { name: nameOf(id) }),
                  description: t("lgc.forget_body"),
                },
                onSelect: () => forget.mutateAsync({ project_id: pid, member_id: id }),
              },
            canAdmin && {
              id: "remove",
              label: t("lgc.remove_authority"),
              icon: <UserMinus aria-hidden />,
              confirm: {
                title: t("lgc.remove_authority_title", { name: nameOf(id) }),
                description: t("lgc.remove_authority_body"),
              },
              onSelect: () => setAsync({ signing_authorities: ids.filter((x) => x !== id) }),
            },
          ];
          return (
            <ContextMenu
              key={id}
              render={<li />}
              actions={actions}
              className="flex min-h-11 items-center gap-3 rounded-lg px-2.5 hover:bg-muted/60"
            >
              <span className="min-w-0 flex-1 truncate text-body">{nameOf(id)}</span>
              {stored ? (
                <Badge variant={stored.auto_countersign ? "success" : "outline"}>
                  {stored.auto_countersign ? t("lgc.signs_auto") : t("lgc.has_signature")}
                </Badge>
              ) : (
                own &&
                canAdmin && (
                  <Button size="sm" variant="outline" onClick={() => setStoring(true)}>
                    {t("lgc.store_signature")}
                  </Button>
                )
              )}
              {canAdmin && <ActionMenu size="icon-sm" actions={actions} />}
            </ContextMenu>
          );
        })}
      </ul>
      <Dialog open={storing} onOpenChange={setStoring}>
        <DialogPopup size="md">
          <DialogHeader>
            <DialogTitle>{t("lgc.store_signature")}</DialogTitle>
          </DialogHeader>
          <StoreSignature
            key={String(storing)}
            auto={
              settings.stored_signatures.find((s) => s.member_id === me.member.id)
                ?.auto_countersign ?? false
            }
            name={me.member.name || (settings.company.signatory_name ?? "")}
            onDone={() => setStoring(false)}
          />
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

function StoreSignature({
  auto: before,
  name,
  onDone,
}: {
  auto: boolean;
  name: string;
  onDone: () => void;
}) {
  const { pid } = useLegal();
  const [v, setValue] = useState(() => emptySignature(name));
  const [auto, setAuto] = useState(before);
  const save = useOpMutation("legal_settings.set_signature", {
    onSuccess: () => {
      toast.success(t("lgc.stored"));
      onDone();
    },
  });
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (signed(v)) save.mutate({ project_id: pid, ...signatureInput(v), auto_countersign: auto });
  };
  return (
    <form onSubmit={submit}>
      <DialogPanel className="flex flex-col gap-5">
        <SignaturePad value={v} onChange={setValue} />
        <Toggle
          label={t("lgc.auto")}
          hint={auto && t("lgc.auto_hint")}
          checked={auto}
          onChange={setAuto}
        />
        <ErrorFix error={save.error} />
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button type="button" variant="outline" />}>
          {t("common.cancel")}
        </DialogClose>
        <Button type="submit" loading={save.isPending} disabled={!signed(v)}>
          {t("common.save")}
        </Button>
      </DialogFooter>
    </form>
  );
}

export function Seal({ settings }: Props) {
  const { pid, canAdmin } = useLegal();
  const [open, setOpen] = useState(false);
  const remove = useSave("legal_settings.delete_seal", undefined, t("lgc.seal_removed"));
  const seal = settings.seal;
  const over = !!seal && seal.not_after < new Date().toISOString();
  const actions: ActionList = [
    canAdmin && {
      id: "replace",
      label: seal ? t("lgc.seal_replace") : t("lgc.seal_set"),
      icon: <FileKey aria-hidden />,
      onSelect: () => setOpen(true),
    },
    canAdmin &&
      !!seal && {
        id: "remove",
        label: t("lgc.seal_remove"),
        icon: <Trash2 aria-hidden />,
        destructive: true,
        confirm: { title: t("lgc.seal_remove_title"), description: t("lgc.seal_remove_body") },
        onSelect: () => remove.mutateAsync({ project_id: pid }),
      },
  ];
  return (
    <Section title={t("lgc.seal")} variant="flush">
      {seal ? (
        <ContextMenu actions={actions} className="flex min-h-16 items-center gap-3 px-4 py-3">
          <FileKey aria-hidden className="size-4 shrink-0 text-muted-foreground" />
          <span className="flex min-w-0 flex-1 flex-col">
            <span className="truncate text-body">{seal.subject}</span>
            <span className="truncate text-meta text-muted-foreground" title={when(seal.not_after)}>
              {seal.self_signed ? t("lgc.self_signed") : seal.issuer}
              {" · "}
              {over
                ? t("lgc.seal_over", { day: formatDay(seal.not_after.slice(0, 10)) })
                : t("lgc.seal_until", { day: formatDay(seal.not_after.slice(0, 10)) })}
            </span>
          </span>
          {over && <Badge variant="warning">{t("lgc.seal_expired")}</Badge>}
          {canAdmin && <ActionMenu size="icon-sm" actions={actions} />}
        </ContextMenu>
      ) : (
        <EmptyState
          icon={<FileKey aria-hidden />}
          title={t("lgc.no_seal")}
          level={2}
          action={
            canAdmin && (
              <Button variant="outline" onClick={() => setOpen(true)}>
                {t("lgc.seal_set")}
              </Button>
            )
          }
        />
      )}
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogPopup size="sm">
          <DialogHeader>
            <DialogTitle>{seal ? t("lgc.seal_replace") : t("lgc.seal_set")}</DialogTitle>
          </DialogHeader>
          <SealForm
            key={String(open)}
            name={settings.company.legal_name ?? ""}
            onDone={() => setOpen(false)}
          />
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

function SealForm({ name: legal, onDone }: { name: string; onDone: () => void }) {
  const { pid } = useLegal();
  const [kind, setKind] = useState<"make" | "file">("make");
  const [name, setName] = useState(legal.slice(0, 64));
  const [years, setYears] = useState(5);
  const [file, setFile] = useState<File | null>(null);
  const [password, setPassword] = useState("");
  const save = useOpMutation("legal_settings.set_seal", {
    onSuccess: () => {
      toast.success(t("lgc.seal_saved"));
      onDone();
    },
  });
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (kind === "make") save.mutate({ project_id: pid, name: name.trim(), years });
    else if (file) save.mutate({ project_id: pid, p12: await toBase64(file), password });
  };
  return (
    <form onSubmit={(e) => void submit(e)}>
      <DialogPanel className="flex flex-col gap-4">
        <Segmented
          label={t("lgc.seal_kind")}
          value={kind}
          options={[
            ["make", t("lgc.seal_make")],
            ["file", t("lgc.seal_file")],
          ]}
          onChange={setKind}
        />
        {kind === "make" ? (
          <>
            <Field>
              <FieldLabel>{t("lgc.seal_name")}</FieldLabel>
              <Input
                autoFocus
                maxLength={64}
                value={name}
                onChange={(e) => setName(e.target.value)}
              />
            </Field>
            <Num
              label={t("lgc.seal_years")}
              unit={t("lgc.years")}
              min={1}
              max={20}
              value={years}
              onChange={setYears}
            />
          </>
        ) : (
          <>
            <Field>
              <FieldLabel>{t("lgc.p12")}</FieldLabel>
              <Input
                type="file"
                accept=".p12,.pfx,application/x-pkcs12"
                onChange={(e) => setFile((e.target as HTMLInputElement).files?.[0] ?? null)}
              />
            </Field>
            <Field>
              <FieldLabel>{t("lgc.p12_password")}</FieldLabel>
              <Input
                type="password"
                autoComplete="off"
                maxLength={1000}
                value={password}
                onChange={(e) => setPassword(e.target.value)}
              />
            </Field>
          </>
        )}
        <ErrorFix error={save.error} />
      </DialogPanel>
      <DialogFooter>
        <DialogClose render={<Button type="button" variant="outline" />}>
          {t("common.cancel")}
        </DialogClose>
        <Button
          type="submit"
          loading={save.isPending}
          disabled={kind === "make" ? !name.trim() : !file}
        >
          {t("common.save")}
        </Button>
      </DialogFooter>
    </form>
  );
}

/** Consent purposes (`Ket.Compliance.Banner.purposes/0`) and processing activities (`Ket.Legal.Ropa.keys/0`). */
const BASES = [
  "analytics",
  "marketing",
  "personalization",
  "replay",
  "ai_logging",
  "crashes",
  "feedback",
  "ai",
  "messaging",
  "privacy",
  "agreements",
  "accounts",
] as const;

export function LegalBases({ settings }: Props) {
  const { canAdmin } = useLegal();
  const { set, pending } = useSettings();
  const value = Object.fromEntries(BASES.map((k) => [k, settings.legal_bases[k] ?? ""]));
  return (
    <Section title={t("lgc.bases")} wide>
      <SettingsForm
        key={JSON.stringify(value)}
        fields={BASES.map((name) => ({
          name,
          label: t(`lgc.b_${name}`),
          kind: "select",
          nullable: true,
          options: [{ value: "", label: t("lgc.basis_open") }, ...lgOptions("basis", LEGAL_BASES)],
        }))}
        value={value}
        disabled={!canAdmin}
        pending={pending}
        onSave={(v) =>
          set({
            legal_bases: Object.fromEntries(Object.entries(v).map(([k, x]) => [k, x || null])),
          })
        }
      />
    </Section>
  );
}

type CookieEntry = LegalSettings["cookies"][number];
const COOKIE_TYPES = [
  "cookie",
  "localStorage",
  "sessionStorage",
  "IndexedDB",
  "pixel",
  "other",
] as const;

const cookieFields = (): FieldSpec[] => [
  { name: "name", label: t("lgc.cookie_name"), kind: "text", required: true, mono: true },
  { name: "purpose", label: t("lgsp.purpose"), kind: "textarea", required: true },
  {
    name: "type",
    label: t("lgd.type"),
    kind: "select",
    options: COOKIE_TYPES.map((value) => ({
      value,
      label:
        value === "cookie"
          ? t("lgc.cookie")
          : value === "pixel"
            ? t("lgc.pixel")
            : value === "other"
              ? t("lgc.other")
              : value,
    })),
  },
  { name: "necessary", label: t("lgc.necessary"), kind: "bool" },
  {
    name: "provider",
    label: t("lgc.cookie_provider"),
    kind: "text",
    nullable: true,
    optional: true,
  },
  {
    name: "lifetime",
    label: t("lgc.lifetime"),
    kind: "text",
    nullable: true,
    optional: true,
    placeholder: t("lgc.lifetime_example"),
  },
  { name: "hidden", label: t("lgc.cookie_hidden"), kind: "bool", optional: true },
];

export function Cookies({ settings }: Props) {
  const { canAdmin } = useLegal();
  // the entry at an index; one past the end is a new one
  const [at, setAt] = useState<number | null>(null);
  const [last, setLast] = useState(at);
  if (at !== null && at !== last) setLast(at);
  const { set, setAsync, pending } = useSettings(() => setAt(null));
  const list = settings.cookies;
  const shown = list[at ?? last ?? list.length];
  return (
    <Section
      title={t("lgc.cookies")}
      variant="flush"
      actions={
        canAdmin && (
          <Button size="sm" variant="outline" onClick={() => setAt(list.length)}>
            <Plus aria-hidden />
            {t("lgc.add_cookie")}
          </Button>
        )
      }
    >
      {list.length === 0 && (
        <EmptyState icon={<Cookie aria-hidden />} title={t("lgc.no_cookies")} level={2} />
      )}
      <ul className="flex max-h-96 flex-col overflow-y-auto p-1.5 empty:hidden">
        {list.map((c, i) => {
          const actions: ActionList = [
            canAdmin && {
              id: "edit",
              label: t("lg.edit"),
              icon: <PenLine aria-hidden />,
              onSelect: () => setAt(i),
            },
            canAdmin && {
              id: "remove",
              label: t("lgc.remove_cookie"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("lgc.remove_cookie_title", { name: c.name }),
                description: t("lgc.remove_cookie_body"),
              },
              onSelect: () => setAsync({ cookies: list.filter((_, n) => n !== i) }),
            },
          ];
          return (
            <ContextMenu
              key={c.name}
              render={<li />}
              actions={actions}
              className="flex min-h-11 items-center gap-3 rounded-lg px-2.5 py-1 hover:bg-muted/60"
            >
              <button
                type="button"
                disabled={!canAdmin}
                onClick={() => setAt(i)}
                className="flex min-h-9 min-w-0 flex-1 flex-col justify-center rounded-md text-start outline-none focus-visible:ring-2 focus-visible:ring-ring"
              >
                <span className="truncate font-mono text-mono">{c.name}</span>
                <span className="truncate text-meta text-muted-foreground">{c.purpose}</span>
              </button>
              {c.necessary && <Badge variant="outline">{t("lgc.necessary_short")}</Badge>}
              {c.hidden && <Badge variant="outline">{t("lgsp.hidden_short")}</Badge>}
              {canAdmin && <ActionMenu size="icon-sm" actions={actions} />}
            </ContextMenu>
          );
        })}
      </ul>
      <Dialog open={at !== null} onOpenChange={(o) => !o && setAt(null)}>
        <DialogPopup size="sm">
          <DialogHeader>
            <DialogTitle>{shown ? t("lgc.edit_cookie") : t("lgc.add_cookie")}</DialogTitle>
          </DialogHeader>
          <SettingsForm
            key={`${at}`}
            dialog
            fields={cookieFields()}
            value={(shown ?? { type: "cookie" }) as Record<string, unknown>}
            pending={pending}
            onSave={(v) => {
              const next = { ...(shown ?? { type: "cookie" }), ...v } as CookieEntry;
              set({
                cookies: shown ? list.map((c) => (c === shown ? next : c)) : [...list, next],
              });
            }}
          />
        </DialogPopup>
      </Dialog>
    </Section>
  );
}

export function PublicPages({ settings }: Props) {
  const { canAdmin } = useLegal();
  const { set, pending } = useSettings(() => setDraft({}));
  const logo = useSettings();
  const [draft, setDraft] = useState<Partial<LegalSettings["page"]>>({});
  const p = { ...settings.page, ...draft };
  const change = (v: Partial<LegalSettings["page"]>) => setDraft((d) => ({ ...d, ...v }));
  const theme = (p.theme ?? {}) as Record<string, unknown> & { logo?: string };
  const { logo: image, ...look } = theme;
  return (
    <Section title={t("lgc.pages")} variant="flush">
      <fieldset disabled={!canAdmin} className="flex min-w-0 flex-col gap-4 p-4">
        <LogoRow
          logo={image}
          saving={logo.pending}
          onLogo={(data) => logo.set({ page: { theme: sendable({ ...look, logo_data: data }) } })}
          onRemove={() => change({ theme: look })}
        />
        <LookEditor
          look={look as Look}
          onChange={(c) =>
            change({
              theme: Object.fromEntries(
                Object.entries({ ...theme, ...c }).filter(([, v]) => v !== undefined && v !== ""),
              ),
            })
          }
          defaultScheme="auto"
          colorsOnly
        />
        <Toggle
          label={t("lgc.subscriptions")}
          checked={p.subscriptions !== false}
          onChange={(subscriptions) => change({ subscriptions })}
        />
        {p.subscriptions !== false && (
          <Num
            label={t("lgc.confirmations")}
            min={1}
            max={10_000}
            value={p.confirmations_per_hour ?? 100}
            onChange={(confirmations_per_hour) => change({ confirmations_per_hour })}
          />
        )}
        <Origins
          title={t("lgc.origins")}
          origins={p.allowed_origins ?? []}
          onChange={(allowed_origins) => change({ allowed_origins })}
        />
      </fieldset>
      {canAdmin && (
        <SaveBar
          dirty={Object.keys(draft).length > 0}
          pending={pending}
          onReset={() => setDraft({})}
          onSave={() => set({ page: sendable(draft) })}
        />
      )}
    </Section>
  );
}

/** Every sentence of the public pages and notice mails, over the English default, per language. */
export function PageTexts({ settings }: Props) {
  const { canAdmin } = useLegal();
  const saved = settings.page.texts ?? {};
  const { set, pending } = useSettings(() => setDraft(null));
  const [draft, setDraft] = useState<Record<string, Record<string, string>> | null>(null);
  const [added, setAdded] = useState<string[]>([]);
  const texts = draft ?? saved;
  const locales = [...new Set([settings.default_locale, ...Object.keys(texts), ...added])];
  const [locale, setLocale] = useState(settings.default_locale);
  const [code, setCode] = useState("");
  const [find, setFind] = useState("");
  const ok = /^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$/.test(code) && !locales.includes(code);
  const q = find.trim().toLowerCase();
  const own = texts[locale] ?? {};
  const keys = Object.keys(settings.page_texts).filter(
    (k) => !q || k.includes(q) || settings.page_texts[k].toLowerCase().includes(q),
  );
  const input = (k: string): ReactNode => {
    const props = {
      value: own[k] ?? "",
      placeholder: settings.page_texts[k],
      maxLength: 5000,
      lang: locale,
      "aria-label": k,
      onChange: (e: { target: { value: string } }) =>
        setDraft(withContent(texts, locale, k, e.target.value)),
    };
    return (
      <Field key={k}>
        <FieldLabel className="font-mono font-normal text-mono text-muted-foreground">
          {k}
        </FieldLabel>
        {settings.page_texts[k].length > 60 ? (
          <Textarea rows={2} {...props} />
        ) : (
          <Input {...props} />
        )}
      </Field>
    );
  };
  return (
    <Section title={t("lgc.texts")} variant="flush" wide>
      <div className="flex flex-wrap items-center gap-2 border-b p-3">
        <Input
          type="search"
          className="w-56"
          aria-label={t("dsrf.find_text")}
          placeholder={t("dsrf.find_text")}
          value={find}
          onChange={(e) => setFind(e.target.value)}
        />
        <Choice
          label={t("lg.language")}
          value={locale}
          options={locales.map((l) => ({ value: l, label: languageName(l) }))}
          onChange={setLocale}
        />
        <form
          className="ms-auto flex items-center gap-2"
          onSubmit={(e) => {
            e.preventDefault();
            if (!ok) return;
            setAdded((l) => [...l, code]);
            setLocale(code);
            setCode("");
          }}
        >
          <Input
            className="w-24 font-mono"
            aria-label={t("lgt.language_code")}
            placeholder="pt-BR"
            maxLength={35}
            value={code}
            aria-invalid={(code !== "" && !ok) || undefined}
            onChange={(e) => setCode(e.target.value.trim())}
          />
          <Button type="submit" variant="outline" disabled={!ok}>
            <Plus aria-hidden />
            {t("lgt.add_language")}
          </Button>
        </form>
      </div>
      <fieldset
        disabled={!canAdmin}
        className="grid max-h-[32rem] min-w-0 content-start items-start gap-4 overflow-y-auto p-4 lg:grid-cols-2"
      >
        {keys.map(input)}
        {keys.length === 0 && <p className="text-body text-muted-foreground">{t("lg.no_match")}</p>}
      </fieldset>
      {canAdmin && (
        <SaveBar
          dirty={draft !== null}
          pending={pending}
          onReset={() => setDraft(null)}
          onSave={() => set({ page: { texts } })}
        />
      )}
    </Section>
  );
}
