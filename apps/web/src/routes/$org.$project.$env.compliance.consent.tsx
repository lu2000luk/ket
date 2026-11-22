// `/compliance/consent` (08 §2.5, E): consent mode, enforcement and per-region overrides
// (consent_configs.get / consent_configs.update), the effective region map, and the banner snippet (@ket/sdk-js).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import {
  CodeBlock,
  JsonView,
  Loaded,
  OpSettings,
  Section,
  SettingsPage,
} from "@/components/settings/kit";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/compliance/consent")({
  component: Consent,
});

// code, not UI text: the SDK's consent calls (packages/sdk-js `optIn` / `optOut`)
const SNIPPET = [
  'const ket = init("ket_pk_…", { consent: "pending" });',
  "acceptButton.onclick = () => ket.optIn();",
  "declineButton.onclick = () => ket.optOut();",
].join("\n");

const opts = (values: string[]) => values.map((v) => ({ value: v, label: v }));

function Consent() {
  const { project, env } = Route.useRouteContext();
  const q = useOpQuery<Schemas["ConsentConfig"]>("consent_configs.get", { env_id: env.id });
  return (
    <SettingsPage title={t("nav.consent")} description={t("settings.consent_body")}>
      <Loaded q={q}>
        {(c) => (
          <>
            <Section title={t("settings.consent_config")}>
              <OpSettings
                value={c}
                update="consent_configs.update"
                input={{ env_id: env.id }}
                canWrite={can(project, "compliance:admin")}
                fields={[
                  {
                    name: "mode",
                    label: t("settings.consent_mode"),
                    kind: "select",
                    help: t("settings.consent_mode_help"),
                    options: opts(["auto", "opt_in", "opt_out", "cookieless"]),
                  },
                  {
                    name: "enforcement",
                    label: t("settings.enforcement"),
                    kind: "select",
                    help: t("settings.enforcement_help"),
                    options: opts(["strict", "trust_sdk"]),
                  },
                  {
                    name: "region_overrides",
                    label: t("settings.region_overrides"),
                    kind: "json",
                    help: t("settings.region_overrides_help"),
                  },
                ]}
              />
            </Section>
            <Section title={t("settings.region_map")} description={t("settings.region_map_body")}>
              <JsonView label={t("settings.region_map")} value={c.region_map ?? {}} />
            </Section>
          </>
        )}
      </Loaded>
      <Section title={t("settings.banner_snippet")} description={t("settings.banner_snippet_body")}>
        <CodeBlock label={t("settings.banner_snippet")} text={SNIPPET} />
      </Section>
    </SettingsPage>
  );
}
