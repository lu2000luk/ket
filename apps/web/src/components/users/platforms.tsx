// A user's platforms (users.get / users.list `os`, 02 §9.7): one entry per OS name with its type, last use and the
// latest client. `PlatformsInline` is the compact form for table cells and fact lists (two names, then "+n");
// `PlatformsGrid` is the user page's table. Icons follow the type (phone, monitor, server), never a brand mark.
import { CircleDashed, Monitor, Server, Smartphone } from "lucide-react";
import { DataGrid, TwoLine } from "@/components/data-grid";
import { Ago } from "@/components/time";
import type { UserOs } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";

const OS_LABELS: Record<string, string> = {
  android: "Android",
  ios: "iOS",
  win32: "Windows",
  macos: "macOS",
  linux: "Linux",
  chromeos: "ChromeOS",
  windows_phone: "Windows Phone",
};

/** The display name of a normalized OS name ("win32" → "Windows", "harmony_os" → "Harmony OS"). */
export function osLabel(name: string): string {
  if (OS_LABELS[name]) return OS_LABELS[name];
  if (name === "server" || name === "unknown") return t(`user.os_${name}` as MessageKey);
  return name
    .split("_")
    .filter(Boolean)
    .map((w) => w[0].toUpperCase() + w.slice(1))
    .join(" ");
}

const ICONS = {
  mobile: Smartphone,
  desktop: Monitor,
  server: Server,
  other: CircleDashed,
} as const;

export function PlatformIcon({ type }: { type: string }) {
  const Icon = ICONS[type as keyof typeof ICONS] ?? CircleDashed;
  return <Icon aria-hidden className="size-3.5 shrink-0 text-muted-foreground" />;
}

/** "Safari 18.2", "ket-swift 1.2.0 · iPhone 17 Pro", "ket-node 3.0.0". */
export function clientLabel(c: UserOs["associated_client"]): string {
  const join = (a?: string | null, b?: string | null) => [a, b].filter(Boolean).join(" ");
  const main =
    c.kind === "browser" && c.browser
      ? join(c.browser, c.browser_version)
      : join(c.lib, c.lib_version);
  return [main, c.device_model].filter(Boolean).join(" · ");
}

/** Up to `max` OS names with their type icons, then "+n"; the rest on hover and for screen readers. */
export function PlatformsInline({
  os,
  max = 2,
}: {
  os: UserOs[] | null | undefined;
  max?: number;
}) {
  if (!os?.length) return null;
  const shown = os.slice(0, max);
  return (
    <span
      className="inline-flex min-w-0 items-center gap-2"
      title={os.map((o) => osLabel(o.name)).join(", ")}
    >
      {shown.map((o) => (
        <span key={o.name} className="inline-flex min-w-0 items-center gap-1.5">
          <PlatformIcon type={o.type} />
          <span className="truncate">{osLabel(o.name)}</span>
        </span>
      ))}
      {os.length > max && (
        <span className="text-muted-foreground tabular-nums">
          <span aria-hidden>{t("user.os_more", { n: os.length - max })}</span>
          <span className="sr-only">
            {os
              .slice(max)
              .map((o) => osLabel(o.name))
              .join(", ")}
          </span>
        </span>
      )}
    </span>
  );
}

/** The user page's platforms table: OS and version with its type, the client with its kind and app version, last
 *  use, events. */
export function PlatformsGrid({ os }: { os: UserOs[] }) {
  return (
    <DataGrid
      id="user-platforms"
      controls={false}
      label={t("user.platforms")}
      lines={2}
      rows={os}
      rowKey={(o) => o.name}
      columns={[
        {
          id: "os",
          header: t("users.os"),
          cell: (o) => (
            <span className="flex min-w-0 items-center gap-2">
              <PlatformIcon type={o.type} />
              <TwoLine
                primary={[osLabel(o.name), o.os_version].filter(Boolean).join(" ")}
                // "Server / Server" says nothing twice
                secondary={
                  o.name === o.type ? undefined : t(`user.os_type_${o.type}` as MessageKey)
                }
              />
            </span>
          ),
        },
        {
          id: "client",
          header: t("user.client"),
          cell: (o) => (
            <TwoLine
              primary={clientLabel(o.associated_client) || "—"}
              secondary={[
                t(`user.client_${o.associated_client.kind}` as MessageKey),
                o.associated_client.app_version &&
                  t("user.client_app_version", { v: o.associated_client.app_version }),
              ]
                .filter(Boolean)
                .join(" · ")}
            />
          ),
        },
        { id: "last_use", header: t("user.last_used"), cell: (o) => <Ago iso={o.last_use} /> },
        {
          id: "events",
          header: t("users.events"),
          numeric: true,
          cell: (o) => formatNumber(o.event_count),
        },
      ]}
    />
  );
}
