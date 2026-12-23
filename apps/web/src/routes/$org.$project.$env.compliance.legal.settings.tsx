// `/compliance/legal/settings` (22 §12, §14, §27): the company facts every template prints, how documents are made and
// signed, who may sign, the seal, legal bases, cookies, and the look and texts of the public pages.
import { createFileRoute } from "@tanstack/react-router";
import { useLegal, useLegalSettings, useProviders } from "@/components/legal/parts";
import {
  Authorities,
  Cookies,
  LegalBases,
  PageTexts,
  PublicPages,
  Seal,
} from "@/components/legal/settings-panels";
import { legalTabs } from "@/components/legal/tabs";
import {
  type FieldSpec,
  Loaded,
  Section,
  SettingsForm,
  SettingsGrid,
  SettingsPage,
  useSave,
} from "@/components/settings/kit";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { COMPANY, type LegalSettings, lg } from "@/lib/legal";

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/settings")({
  head: () => ({ meta: [{ title: `${t("lg.tab_settings")} · Ket` }] }),
  component: LegalSettingsPage,
});

/** What nearly every agreement prints; the rest are chips until they are filled. */
const USUAL: readonly string[] = [
  "legal_name",
  "address",
  "country",
  "email",
  "privacy_email",
  "signatory_name",
  "signatory_title",
  "governing_law",
  "jurisdiction",
];

function LegalSettingsPage() {
  const { base, canRead } = useLegal();
  const q = useLegalSettings();
  if (!canRead) return <NoAccess />;
  return (
    <SettingsPage title={t("nav.legal")} tabs={legalTabs(base)}>
      <Loaded q={q} rows={8}>
        {(s) => (
          <SettingsGrid>
            <Company settings={s} />
            <Defaults settings={s} />
            <div className="flex min-w-0 flex-col gap-6" data-slot="settings-section">
              <Authorities settings={s} />
              <Seal settings={s} />
            </div>
            <Signing settings={s} />
            <PublicPages settings={s} />
            <Cookies settings={s} />
            <LegalBases settings={s} />
            <PageTexts settings={s} />
          </SettingsGrid>
        )}
      </Loaded>
    </SettingsPage>
  );
}

const number = (
  name: string,
  label: string,
  [min, max]: [number, number],
  optional = false,
): FieldSpec => ({ name, label, kind: "number", min, max, step: 1, optional });

const signingFields = (): FieldSpec[] => [
  number("expiry_days", t("lgc.expiry_days"), [1, 180]),
  number("reminder_days", t("lgc.reminder_days"), [0, 90]),
  number("reminder_max", t("lgc.reminder_max"), [0, 20]),
  {
    name: "verification",
    label: t("lgc.verification"),
    kind: "select",
    options: ["link_and_code", "link"].map((value) => ({ value, label: lg("ver", value) })),
  },
  number("code_ttl_min", t("lgc.code_ttl"), [5, 60]),
  number("code_attempts", t("lgc.code_attempts"), [3, 10]),
  number("codes_max", t("lgc.codes_max"), [1, 50]),
  number("access_attempts", t("lgc.access_attempts"), [3, 50]),
  number("session_hours", t("lgc.session_hours"), [1, 72]),
  number("max_signers", t("lgc.max_signers"), [1, 50]),
  number("attach_max_mb", t("lgc.attach_max"), [0, 25]),
  number("retention_days", t("lgc.retention"), [30, 3650]),
  {
    name: "scheme",
    label: t("widgets.scheme"),
    kind: "select",
    options: [
      { value: "auto", label: t("widgets.scheme_auto") },
      { value: "light", label: t("widgets.scheme_light") },
      { value: "dark", label: t("widgets.scheme_dark") },
    ],
  },
  { name: "accent", label: t("widgets.accent"), kind: "text", short: true, placeholder: "#1d4ed8" },
  {
    name: "background",
    label: t("widgets.background"),
    kind: "text",
    short: true,
    placeholder: "#ffffff",
  },
  number("contrast", t("widgets.contrast"), [0, 100]),
  { name: "contact", label: t("lgc.contact"), kind: "text", nullable: true, optional: true },
];

function Company({ settings: s }: { settings: LegalSettings }) {
  const { pid, canAdmin } = useLegal();
  const company = useSave("legal_settings.update");
  return (
    <Section title={t("lgc.company")} wide>
      <SettingsForm
        key={JSON.stringify(s.company)}
        fields={COMPANY.map((name) => ({
          name,
          label: lg("co", name),
          kind: name === "address" ? "textarea" : "text",
          nullable: true,
          optional: !USUAL.includes(name),
        }))}
        value={s.company}
        disabled={!canAdmin}
        pending={company.isPending}
        onSave={(v) => company.mutate({ project_id: pid, company: v })}
      />
    </Section>
  );
}

function Defaults({ settings: s }: { settings: LegalSettings }) {
  const { pid, canAdmin } = useLegal();
  const providers = useProviders();
  const defaults = useSave("legal_settings.update");
  return (
    <Section title={t("lgc.documents")}>
      <SettingsForm
        key={`${s.default_locale}${s.paper}${s.notice_days}${s.esign_provider}${providers.installs.loaded}`}
        fields={[
          {
            name: "default_locale",
            label: t("lg.language"),
            kind: "text",
            short: true,
            required: true,
            placeholder: "en",
          },
          {
            name: "paper",
            label: t("lgc.paper"),
            kind: "select",
            options: [
              { value: "a4", label: "A4" },
              { value: "letter", label: "Letter" },
            ],
          },
          number("notice_days", t("lgc.notice_days"), [1, 365]),
          {
            name: "esign_provider",
            label: t("lge.provider"),
            kind: "select",
            options: providers.options(s.esign_provider),
          },
        ]}
        value={{
          default_locale: s.default_locale,
          paper: s.paper,
          notice_days: s.notice_days,
          esign_provider: s.esign_provider,
        }}
        disabled={!canAdmin}
        pending={defaults.isPending}
        onSave={(v) => defaults.mutate({ project_id: pid, ...v })}
      />
    </Section>
  );
}

function Signing({ settings: s }: { settings: LegalSettings }) {
  const { pid, canAdmin } = useLegal();
  const signing = useSave("legal_settings.update");
  const { disclosure, ...plain } = s.signing;
  const disclosureText = ((disclosure ?? {}) as Record<string, string>)[s.default_locale] ?? null;
  return (
    <Section title={t("lgc.signing")} wide>
      <SettingsForm
        key={JSON.stringify(s.signing)}
        fields={[
          ...signingFields(),
          {
            name: "disclosure",
            label: t("lgc.disclosure", { language: s.default_locale }),
            kind: "textarea",
            nullable: true,
            optional: true,
          },
        ]}
        value={{ ...plain, disclosure: disclosureText }}
        disabled={!canAdmin}
        pending={signing.isPending}
        onSave={({ disclosure: text, ...v }) =>
          signing.mutate({
            project_id: pid,
            signing: {
              ...v,
              ...(text !== undefined && {
                disclosure: withText(disclosure, s.default_locale, text),
              }),
            },
          })
        }
      />
    </Section>
  );
}

/** The consent texts with that of `locale` changed; empty puts it back to Ket's. */
function withText(all: unknown, locale: string, text: unknown) {
  const { [locale]: _, ...rest } = (all ?? {}) as Record<string, string>;
  return typeof text === "string" && text.trim() ? { ...rest, [locale]: text } : rest;
}
