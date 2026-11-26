// Sidebar / palette navigation (08 §2.5, DESIGN.md "Sidebar"): the ONE config of the env sidebar. Each section is a
// collapsible group (its icon is the rail flyout); items may nest one level (`children`). Area pages add their item
// here and the layout, rail, palette, shortcut sheet and breadcrumb follow. Only areas whose server side exists
// today are listed; AI pages, experiments, policies and marketing join when their pages land. Pages not
// built yet render the shell placeholder (`$org.$project.$env.$`).
import {
  Activity,
  BarChart3,
  BellRing,
  Blocks,
  BookOpen,
  Boxes,
  Braces,
  Brain,
  Bug,
  ChartLine,
  ClipboardCheck,
  ClipboardList,
  Code2,
  Database,
  DollarSign,
  FileArchive,
  FileCode2,
  FileLock2,
  Fingerprint,
  Flag,
  FolderGit2,
  GitBranch,
  GitPullRequest,
  Globe,
  Hourglass,
  KeyRound,
  Layers,
  ListChecks,
  ListFilter,
  ListTree,
  LockKeyhole,
  type LucideIcon,
  MessageSquare,
  MessageSquareText,
  Package,
  Plug,
  Settings,
  Settings2,
  Share2,
  ShieldCheck,
  Sigma,
  SlidersHorizontal,
  Sparkles,
  SquareTerminal,
  Table2,
  Tags,
  Terminal,
  Timer,
  TriangleAlert,
  Users,
  UsersRound,
  Wallet,
  Webhook,
  Workflow,
} from "lucide-react";
import type { MessageKey } from "./i18n";

export interface NavItem {
  /** path below `/:org/:project/:env` */
  to: string;
  label: MessageKey;
  icon: LucideIcon;
  /** permission that reads the area; hidden without it (the server still enforces) */
  perm: string;
  /** `g` + key jumps here (shortcut sheet) */
  key?: string;
  /** one nested level, indented under this item */
  children?: NavItem[];
  /** the page is not built yet: the item stays out of the nav until it lands (no "coming later" pages) */
  unbuilt?: true;
}

export interface NavSection {
  /** stable id: the collapsed state is stored under it */
  id: string;
  label: MessageKey;
  /** the section's button in the collapsed rail */
  icon: LucideIcon;
  /** open until the member collapses it (the section of the current page always opens) */
  defaultOpen?: boolean;
  items: NavItem[];
}

const ALL_NAV: NavSection[] = [
  {
    id: "analytics",
    label: "nav.analytics",
    icon: ChartLine,
    defaultOpen: true,
    items: [
      { to: "/insights", label: "nav.insights", icon: BarChart3, perm: "insights:read", key: "i" },
      { to: "/web", label: "nav.web", icon: Globe, perm: "insights:read", key: "w" },
      { to: "/revenue", label: "nav.revenue", icon: DollarSign, perm: "insights:read" },
      { to: "/sql", label: "nav.sql", icon: Terminal, perm: "sql:read", key: "q" },
      { to: "/events/live", label: "nav.live", icon: Activity, perm: "events:read", key: "l" },
      {
        to: "/events/explore",
        label: "nav.explore",
        icon: ListFilter,
        perm: "events:read",
        key: "e",
      },
    ],
  },
  {
    id: "people",
    label: "nav.people",
    icon: Users,
    items: [
      { to: "/users", label: "nav.users", icon: Users, perm: "users:read", key: "u" },
      { to: "/cohorts", label: "nav.cohorts", icon: UsersRound, perm: "cohorts:read", key: "c" },
      { to: "/groups", label: "nav.groups", icon: Boxes, perm: "users:read" },
      { to: "/events/definitions", label: "nav.definitions", icon: BookOpen, perm: "events:read" },
      { to: "/properties", label: "nav.properties", icon: Tags, perm: "events:read" },
      { to: "/events/warnings", label: "nav.warnings", icon: TriangleAlert, perm: "events:read" },
      { to: "/computed", label: "nav.computed", icon: Sigma, perm: "computed:read", unbuilt: true },
      { to: "/user-store", label: "nav.user_store", icon: Database, perm: "users:read" },
    ],
  },
  {
    id: "flags",
    label: "nav.flags_group",
    icon: Flag,
    defaultOpen: true,
    items: [
      { to: "/flags", label: "nav.flags", icon: Flag, perm: "flags:read", key: "f" },
      {
        to: "/behavior",
        label: "nav.behavior",
        icon: Brain,
        perm: "experiments:read",
        unbuilt: true,
      },
    ],
  },
  {
    id: "reliability",
    label: "nav.reliability",
    icon: Bug,
    items: [
      { to: "/issues", label: "nav.issues", icon: Bug, perm: "issues:read", key: "x" },
      { to: "/crashes", label: "nav.crashes", icon: ListTree, perm: "crashes:read" },
      { to: "/releases", label: "nav.releases", icon: Package, perm: "releases:read" },
      {
        to: "/debug-artifacts",
        label: "nav.debug_artifacts",
        icon: FileArchive,
        perm: "artifacts:read",
      },
      {
        to: "/feedback",
        label: "nav.feedback",
        icon: MessageSquare,
        perm: "feedback:read",
        key: "b",
        children: [
          {
            to: "/feedback/clusters",
            label: "nav.feedback_clusters",
            icon: Layers,
            perm: "feedback:read",
          },
        ],
      },
      { to: "/surveys", label: "nav.surveys", icon: ClipboardList, perm: "surveys:read" },
    ],
  },
  {
    id: "ai",
    label: "nav.ai_group",
    icon: Sparkles,
    items: [{ to: "/agent", label: "nav.agent", icon: Sparkles, perm: "agent:read", key: "a" }],
  },
  {
    id: "automation",
    label: "nav.automation",
    icon: Code2,
    items: [
      { to: "/scripts", label: "nav.scripts", icon: FileCode2, perm: "scripts:read", key: "s" },
      { to: "/scratchpad", label: "nav.scratchpad", icon: SquareTerminal, perm: "scripts:test" },
      { to: "/hooks", label: "nav.hooks", icon: Blocks, perm: "scripts:read" },
      { to: "/jobs", label: "nav.jobs", icon: Timer, perm: "jobs:read", key: "j" },
      {
        to: "/git",
        label: "nav.repository",
        icon: FolderGit2,
        perm: "scripts:read",
        children: [
          {
            to: "/deploy-requests",
            label: "nav.deploy_requests",
            icon: GitPullRequest,
            perm: "scripts:read",
          },
        ],
      },
      { to: "/configs", label: "nav.configs", icon: Braces, perm: "config:read" },
      { to: "/secrets", label: "nav.secrets", icon: KeyRound, perm: "secrets:read" },
      { to: "/connectors", label: "nav.connectors", icon: Plug, perm: "connectors:read" },
      { to: "/webhooks", label: "nav.webhooks", icon: Webhook, perm: "pipelines:read" },
      { to: "/exports", label: "nav.exports", icon: Share2, perm: "data:export" },
    ],
  },
  {
    id: "compliance",
    label: "nav.compliance",
    icon: ShieldCheck,
    items: [
      {
        to: "/compliance/consent",
        label: "nav.consent",
        icon: ShieldCheck,
        perm: "compliance:read",
      },
      { to: "/compliance/pii", label: "nav.pii", icon: Fingerprint, perm: "compliance:read" },
      {
        to: "/compliance/retention",
        label: "nav.retention",
        icon: Hourglass,
        perm: "compliance:read",
      },
      { to: "/compliance/requests", label: "nav.requests", icon: FileLock2, perm: "dsr:read" },
      {
        to: "/compliance/encryption",
        label: "nav.encryption",
        icon: LockKeyhole,
        perm: "compliance:read",
      },
      { to: "/compliance/kit", label: "nav.kit", icon: ClipboardCheck, perm: "compliance:read" },
    ],
  },
  {
    id: "settings",
    label: "nav.settings",
    icon: Settings,
    items: [
      {
        to: "/settings/general",
        label: "nav.project_general",
        icon: SlidersHorizontal,
        perm: "projects:read",
      },
      {
        to: "/settings/environments",
        label: "nav.environments",
        icon: Settings2,
        perm: "projects:read",
      },
      { to: "/settings/git", label: "nav.git", icon: GitBranch, perm: "scripts:read" },
      {
        to: "/settings/registries",
        label: "nav.registries",
        icon: ListChecks,
        perm: "projects:read",
        unbuilt: true,
      },
      { to: "/settings/ingest", label: "nav.ingest", icon: Table2, perm: "events:read" },
      { to: "/settings/crashes", label: "nav.crash_settings", icon: Bug, perm: "crashes:read" },
      {
        to: "/settings/crash-alerts",
        label: "nav.crash_alerts",
        icon: BellRing,
        perm: "alerts:read",
      },
      {
        to: "/settings/feedback",
        label: "nav.feedback_settings",
        icon: MessageSquareText,
        perm: "feedback:read",
      },
      {
        to: "/settings/automation",
        label: "nav.automation_settings",
        icon: Workflow,
        perm: "scripts:read",
      },
      {
        to: "/settings/revenue",
        label: "nav.revenue_settings",
        icon: Wallet,
        perm: "pipelines:read",
      },
    ],
  },
];

/** The nav without unbuilt pages (they return with their page). */
export const NAV: NavSection[] = ALL_NAV.map((s) => ({
  ...s,
  items: s.items
    .filter((i) => !i.unbuilt)
    .map((i) => (i.children ? { ...i, children: i.children.filter((c) => !c.unbuilt) } : i)),
}));

const withChildren = (i: NavItem) => [i, ...(i.children ?? [])];

/** Every item, nested ones included (palette, shortcut sheet, breadcrumb, placeholder page). */
export const NAV_ITEMS: NavItem[] = NAV.flatMap((s) => s.items.flatMap(withChildren));

/** The item (longest prefix) and section a path below the env belongs to. */
export function findNav(rest: string): { item: NavItem; section: NavSection } | undefined {
  let best: { item: NavItem; section: NavSection } | undefined;
  for (const section of NAV)
    for (const item of section.items.flatMap(withChildren))
      if (
        (rest === item.to || rest.startsWith(`${item.to}/`)) &&
        (!best || item.to.length > best.item.to.length)
      )
        best = { item, section };
  return best;
}
