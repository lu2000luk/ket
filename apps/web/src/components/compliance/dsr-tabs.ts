// The tabs over the data request pages: the requests, what arrived with a form, and the forms.
import type { PageTab } from "@/components/page";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export function dsrTabs(
  params: { org: string; project: string; env: string },
  project: { permissions: string[] },
): PageTab[] {
  const base = `/${params.org}/${params.project}/${params.env}/compliance/requests`;
  return [
    ...(can(project, "dsr:read")
      ? [
          { label: t("dsr.tab_requests"), href: base, exact: true },
          { label: t("dsr.tab_inbox"), href: `${base}/inbox` },
        ]
      : []),
    ...(can(project, "compliance:read")
      ? [{ label: t("dsr.tab_forms"), href: `${base}/forms` }]
      : []),
  ];
}
