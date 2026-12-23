// The tabs over the legal pages (22 §27). They belong to the project; the environment in the address only says where
// documents read their facts from.
import type { PageTab } from "@/components/page";
import { type MessageKey, t } from "@/lib/i18n";

const TABS = [
  ["documents", ""],
  ["templates", "/templates"],
  ["signatures", "/signatures"],
  ["parties", "/parties"],
  ["subprocessors", "/subprocessors"],
  ["ropa", "/ropa"],
  ["policies", "/policies"],
  ["pages", "/pages"],
  ["requests", "/requests"],
  ["settings", "/settings"],
] as const;

export const legalTabs = (base: string): PageTab[] =>
  TABS.map(([id, path]) => ({
    label: t(`lg.tab_${id}` as MessageKey),
    href: `${base}${path}`,
    exact: path === "",
  }));
