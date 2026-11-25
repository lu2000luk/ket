// Sidebar / palette navigation (08 §2.5). Only areas whose server side exists today are listed (Ops in the
// registry); the rest of compliance (track E), experiments, policies, marketing and the agent
// join when their backends land. Pages not built yet render the shell placeholder (`$org.$project.$env.$`).
import {
  Activity,
  BarChart3,
  BellRing,
  Blocks,
  BookOpen,
  Bot,
  Boxes,
  Braces,
  Brain,
  Bug,
  ClipboardCheck,
  ClipboardList,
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
  KeySquare,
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
  Route,
  SearchCode,
  Server,
  Settings2,
  Share2,
  ShieldCheck,
  ShieldHalf,
  Sigma,
  SlidersHorizontal,
  SlidersVertical,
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
  /** other paths below the env that belong to this item (tabs of one area): breadcrumb and active state */
  also?: string[];
}

/** The item's own path and its `also` paths. */
export const navPaths = (i: NavItem) => [i.to, ...(i.also ?? [])];

export interface NavGroup {
  label: MessageKey;
  items: NavItem[];
}

export const NAV: NavGroup[] = [
  {
    label: "nav.analytics",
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
      { to: "/events/definitions", label: "nav.definitions", icon: BookOpen, perm: "events:read" },
      { to: "/properties", label: "nav.properties", icon: Tags, perm: "events:read" },
      { to: "/events/warnings", label: "nav.warnings", icon: TriangleAlert, perm: "events:read" },
      { to: "/users", label: "nav.users", icon: Users, perm: "users:read", key: "u" },
      { to: "/cohorts", label: "nav.cohorts", icon: UsersRound, perm: "cohorts:read", key: "c" },
      { to: "/groups", label: "nav.groups", icon: Boxes, perm: "users:read" },
    ],
  },
  {
    label: "nav.flags_group",
    items: [
      { to: "/flags", label: "nav.flags", icon: Flag, perm: "flags:read", key: "f" },
      { to: "/behavior", label: "nav.behavior", icon: Brain, perm: "experiments:read" },
    ],
  },
  {
    label: "nav.ai",
    items: [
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
    label: "nav.reliability",
    items: [
      { to: "/issues", label: "nav.issues", icon: Bug, perm: "issues:read", key: "x" },
      { to: "/releases", label: "nav.releases", icon: Package, perm: "releases:read" },
      { to: "/crashes", label: "nav.crashes", icon: ListTree, perm: "crashes:read" },
      {
        to: "/debug-artifacts",
        label: "nav.debug_artifacts",
        icon: FileArchive,
        perm: "artifacts:read",
      },
    ],
  },
  {
    label: "nav.feedback_group",
    items: [
      {
        to: "/feedback",
        label: "nav.feedback",
        icon: MessageSquare,
        perm: "feedback:read",
        key: "b",
      },
      {
        to: "/feedback/clusters",
        label: "nav.feedback_clusters",
        icon: Layers,
        perm: "feedback:read",
      },
      { to: "/surveys", label: "nav.surveys", icon: ClipboardList, perm: "surveys:read" },
    ],
  },
  {
    label: "nav.automation",
    items: [
      { to: "/scripts", label: "nav.scripts", icon: FileCode2, perm: "scripts:read", key: "s" },
      { to: "/scratchpad", label: "nav.scratchpad", icon: SquareTerminal, perm: "scripts:test" },
      { to: "/hooks", label: "nav.hooks", icon: Blocks, perm: "scripts:read" },
      { to: "/jobs", label: "nav.jobs", icon: Timer, perm: "jobs:read", key: "j" },
      { to: "/git", label: "nav.repository", icon: FolderGit2, perm: "scripts:read" },
      {
        to: "/deploy-requests",
        label: "nav.deploy_requests",
        icon: GitPullRequest,
        perm: "scripts:read",
      },
      { to: "/configs", label: "nav.configs", icon: Braces, perm: "config:read" },
      { to: "/secrets", label: "nav.secrets", icon: KeyRound, perm: "secrets:read" },
      { to: "/connectors", label: "nav.connectors", icon: Plug, perm: "connectors:read" },
      { to: "/computed", label: "nav.computed", icon: Sigma, perm: "computed:read" },
      { to: "/user-store", label: "nav.user_store", icon: Database, perm: "users:read" },
      { to: "/webhooks", label: "nav.webhooks", icon: Webhook, perm: "pipelines:read" },
      { to: "/exports", label: "nav.exports", icon: Share2, perm: "data:export" },
    ],
  },
  {
    label: "nav.compliance",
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
    label: "nav.settings",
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

export const NAV_ITEMS: NavItem[] = NAV.flatMap((g) => g.items);
