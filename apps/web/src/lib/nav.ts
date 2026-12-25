// Sidebar / palette navigation (08 §2.5, DESIGN.md "Sidebar"): the ONE config of the env sidebar. Each section is a
// collapsible group (its icon is the rail flyout); items never nest (a sub-page is a tab of its parent). Area pages add their item
// here and the layout, rail, palette, shortcut sheet and breadcrumb follow. Only areas whose server side exists
// today are listed; the rest join when their pages land. Pages not
// built yet render the shell placeholder (`$org.$project.$env.$`).
import {
  Activity,
  BarChart3,
  BellDot,
  BellRing,
  Blocks,
  BookOpen,
  Bot,
  Boxes,
  Braces,
  Brain,
  Bug,
  Cable,
  CalendarClock,
  ChartLine,
  ChartNoAxesGantt,
  ClipboardCheck,
  ClipboardList,
  Code2,
  Coins,
  Contact,
  Cpu,
  Database,
  DatabaseBackup,
  DollarSign,
  FileArchive,
  FileCode2,
  FileLock2,
  Fingerprint,
  Flag,
  FlaskConical,
  FolderGit2,
  Gauge,
  GitBranch,
  Globe,
  HeartPulse,
  Hourglass,
  KeyRound,
  KeySquare,
  LayoutDashboard,
  Link2,
  ListChecks,
  ListFilter,
  ListTree,
  LockKeyhole,
  Logs,
  type LucideIcon,
  Mail,
  MailCheck,
  Megaphone,
  MessageSquare,
  MessageSquareText,
  MessagesSquare,
  NotebookPen,
  Package,
  PackageOpen,
  PanelBottom,
  PanelTop,
  Plug,
  RadioTower,
  Route,
  Scale,
  ScrollText,
  SearchCode,
  Send,
  Server,
  Settings,
  Settings2,
  Shapes,
  Share2,
  ShieldCheck,
  ShieldHalf,
  Sigma,
  Siren,
  SlidersHorizontal,
  SlidersVertical,
  Smile,
  SquareTerminal,
  Table2,
  Tags,
  Target,
  Telescope,
  Terminal,
  TicketPercent,
  Timer,
  TriangleAlert,
  Users,
  UsersRound,
  Wallet,
  Waypoints,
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
  /** other paths below the env that belong to this item (tabs of one area): breadcrumb and active state */
  also?: string[];
  /** the page is not built yet: the item stays out of the nav until it lands (no "coming later" pages) */
  unbuilt?: true;
}

/** The item's own path and its `also` paths. */
export const navPaths = (i: NavItem) => [i.to, ...(i.also ?? [])];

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
      {
        to: "/dashboards",
        label: "nav.dashboards",
        icon: LayoutDashboard,
        perm: "insights:read",
        key: "d",
      },
      {
        to: "/annotations",
        label: "nav.annotations",
        icon: MessageSquareText,
        perm: "insights:read",
      },
      { to: "/reports", label: "nav.reports", icon: CalendarClock, perm: "insights:read" },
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
        to: "/experiments",
        label: "nav.experiments",
        icon: FlaskConical,
        perm: "experiments:read",
      },
      { to: "/policies", label: "nav.policies", icon: Route, perm: "experiments:read" },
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
    id: "marketing",
    label: "nav.marketing",
    icon: Megaphone,
    items: [
      {
        to: "/messaging/journeys",
        label: "nav.mk_journeys",
        icon: Workflow,
        perm: "messaging:read",
      },
      {
        to: "/messaging/broadcasts",
        label: "nav.mk_broadcasts",
        icon: Send,
        perm: "messaging:read",
        also: ["/messaging/lists"],
      },
      { to: "/messaging/templates", label: "nav.mk_templates", icon: Mail, perm: "messaging:read" },
      { to: "/messaging/in-app", label: "nav.mk_in_app", icon: PanelTop, perm: "messaging:read" },
      {
        to: "/messaging/deliveries",
        label: "nav.mk_deliveries",
        icon: MailCheck,
        perm: "messaging:read",
      },
      { to: "/messaging/links", label: "nav.mk_links", icon: Link2, perm: "messaging:read" },
      { to: "/offers", label: "nav.mk_offers", icon: TicketPercent, perm: "offers:read" },
      {
        to: "/attribution",
        label: "nav.mk_attribution",
        icon: Target,
        perm: "insights:read",
        // Campaigns, Landing pages and Explorer are tabs of Attribution (no nested rows)
        also: ["/attribution/campaigns", "/attribution/landing-pages", "/attribution/explorer"],
      },
      { to: "/messaging/crm", label: "nav.mk_crm", icon: Contact, perm: "messaging:read" },
      {
        to: "/messaging/channels",
        label: "nav.mk_channels",
        icon: RadioTower,
        perm: "messaging:read",
      },
      {
        to: "/messaging/preferences",
        label: "nav.mk_preferences",
        icon: BellDot,
        perm: "messaging:read",
      },
    ],
  },
  {
    id: "ai",
    label: "nav.ai",
    icon: Bot,
    items: [
      { to: "/ai", label: "nav.ai_overview", icon: LayoutDashboard, perm: "ai:read" },
      { to: "/ai/requests", label: "nav.ai_requests", icon: ScrollText, perm: "ai:read", key: "a" },
      { to: "/ai/spend", label: "nav.ai_spend", icon: Coins, perm: "ai:read" },
      {
        to: "/ai/conversations",
        label: "nav.ai_conversations",
        icon: MessagesSquare,
        perm: "ai:read",
      },
      { to: "/ai/satisfaction", label: "nav.ai_satisfaction", icon: Smile, perm: "ai:read" },
      { to: "/ai/prompts", label: "nav.ai_prompts", icon: NotebookPen, perm: "ai:read" },
      { to: "/ai/playground", label: "nav.ai_playground", icon: FlaskConical, perm: "ai:write" },
      { to: "/ai/evals", label: "nav.ai_evals", icon: Gauge, perm: "ai:read" },
      { to: "/ai/jobs", label: "nav.ai_jobs", icon: PackageOpen, perm: "ai:read" },
      { to: "/ai/status", label: "nav.ai_status", icon: HeartPulse, perm: "ai:read" },
      { to: "/ai/providers", label: "nav.ai_providers", icon: Server, perm: "ai:read" },
      {
        to: "/ai/models",
        label: "nav.ai_models",
        icon: Bot,
        perm: "ai:read",
        key: "m",
        also: ["/ai/catalog", "/ai/presets"],
      },
      { to: "/ai/routing", label: "nav.ai_routing", icon: Route, perm: "ai:read" },
      { to: "/ai/guardrails", label: "nav.ai_guardrails", icon: ShieldHalf, perm: "ai:read" },
      {
        to: "/ai/keys",
        label: "nav.ai_keys",
        icon: KeySquare,
        perm: "keys:read",
        also: ["/ai/budgets"],
      },
      { to: "/ai/search-providers", label: "nav.ai_search", icon: SearchCode, perm: "ai:read" },
      { to: "/ai/settings", label: "nav.ai_settings", icon: SlidersVertical, perm: "ai:read" },
    ],
  },
  {
    id: "reliability",
    label: "nav.reliability",
    icon: Bug,
    items: [
      { to: "/issues", label: "nav.issues", icon: Bug, perm: "issues:read", key: "x" },
      { to: "/crashes", label: "nav.crashes", icon: ListTree, perm: "crashes:read" },
      { to: "/alerts", label: "nav.ops_alerts", icon: Siren, perm: "alerts:read" },
      {
        to: "/requests",
        label: "nav.request_traces",
        icon: ChartNoAxesGantt,
        perm: "analytics:read",
      },
      { to: "/traces", label: "nav.traces", icon: Waypoints, perm: "analytics:read" },
      { to: "/logs", label: "nav.logs", icon: Logs, perm: "analytics:read" },
      {
        to: "/nodes",
        label: "nav.nodes",
        icon: Cpu,
        perm: "monitors:read",
      },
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
        // Clusters is a tab of the Inbox page (no nested rows)
        also: ["/feedback/clusters"],
      },
      { to: "/surveys", label: "nav.surveys", icon: ClipboardList, perm: "surveys:read" },
      {
        to: "/ui-kit",
        label: "nav.ui_kit",
        icon: Shapes,
        perm: "ui:read",
        // Starters and Bindings are tabs of the gallery; an item's editor is below it
        also: ["/ui-kit/starters", "/ui-kit/bindings"],
      },
    ],
  },
  {
    id: "automation",
    label: "nav.automation",
    icon: Code2,
    items: [
      { to: "/scripts", label: "nav.scripts", icon: FileCode2, perm: "scripts:read", key: "s" },
      { to: "/scratchpad", label: "nav.scratchpad", icon: SquareTerminal, perm: "scripts:write" },
      { to: "/hooks", label: "nav.hooks", icon: Blocks, perm: "scripts:read" },
      { to: "/jobs", label: "nav.jobs", icon: Timer, perm: "jobs:read", key: "j" },
      {
        to: "/git",
        label: "nav.repository",
        icon: FolderGit2,
        perm: "scripts:read",
        // Deploy requests is a tab of the Repository page (no nested rows)
        also: ["/deploy-requests"],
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
      { to: "/compliance/legal", label: "nav.legal", icon: Scale, perm: "legal:read" },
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
        to: "/settings/observability",
        label: "nav.obs_settings",
        icon: Telescope,
        perm: "analytics:read",
      },
      {
        to: "/settings/product-metrics",
        label: "nav.product_metrics",
        icon: Gauge,
        perm: "analytics:read",
      },
      {
        to: "/settings/annotations",
        label: "nav.annotations",
        icon: MessageSquareText,
        perm: "insights:read",
      },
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
      { to: "/settings/widgets", label: "nav.widgets", icon: PanelBottom, perm: "feedback:read" },
      {
        to: "/settings/automation",
        label: "nav.automation_settings",
        icon: Workflow,
        perm: "scripts:read",
      },
      {
        to: "/settings/integrations",
        label: "nav.integrations",
        icon: Cable,
        perm: "integrations:read",
      },
      {
        to: "/settings/revenue",
        label: "nav.revenue_settings",
        icon: Wallet,
        perm: "pipelines:read",
      },
      { to: "/settings/backups", label: "nav.backups", icon: DatabaseBackup, perm: "backups:read" },
    ],
  },
];

/** The nav without unbuilt pages (they return with their page). */
export const NAV: NavSection[] = ALL_NAV.map((s) => ({
  ...s,
  items: s.items.filter((i) => !i.unbuilt),
}));

/** Every item (palette, shortcut sheet, breadcrumb, placeholder page). */
export const NAV_ITEMS: NavItem[] = NAV.flatMap((s) => s.items);

/** The item (longest prefix) and section a path below the env belongs to. */
export function findNav(rest: string): { item: NavItem; section: NavSection } | undefined {
  let best: { item: NavItem; section: NavSection } | undefined;
  let bestLen = 0;
  for (const section of NAV)
    for (const item of section.items)
      for (const to of navPaths(item))
        if ((rest === to || rest.startsWith(`${to}/`)) && (!best || to.length > bestLen)) {
          best = { item, section };
          bestLen = to.length;
        }
  return best;
}
