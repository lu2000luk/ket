// Shared parts of the Cloudflare dialog and pages (28 §8, #588): where a destination stands (nothing yet, Cloudflare
// reached Ket, data arrives), delivery states, datasets with their names, a Worker's Wrangler lines in both formats.
import { Check, ExternalLink } from "lucide-react";
import type { ReactNode } from "react";
import { UnifiedDiff } from "@/components/agent/parts";
import { StatusBadge, type Tone } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { CodeBlock } from "@/components/ui/code-block";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { useOpQuery } from "@/lib/api";
import { arrival, type Connection, type Destination } from "@/lib/cloudflare";
import { type MessageKey, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { cn, popIn } from "@/lib/utils";

export type DestinationsPage = Out<"cloudflare_destinations.list">;
export type Guide = Out<"cloudflare_destinations.guide">;
type InstallsPage = Out<"integrations.list">;
export type Install = NonNullable<InstallsPage["integrations"]>[number];

/** How often an open dialog asks whether data has arrived. */
const WATCH_MS = 2000;

/** The Cloudflare connections a place sees: the org's, and in an environment its project's and its own too. */
export function useConnections(
  scope: { org_id: string; project_id?: string; env_id?: string },
  enabled = true,
) {
  return useOpQuery<InstallsPage>(
    "integrations.list",
    { ...scope, kind: "cloudflare", limit: 200 },
    { enabled },
  );
}

/** Every destination of the environment; `watch` asks again until all of `ids` have been reached. */
export function useDestinations(
  envId: string,
  { watch, enabled = true }: { watch?: readonly string[]; enabled?: boolean } = {},
) {
  return useOpQuery<DestinationsPage>(
    "cloudflare_destinations.list",
    { env_id: envId, limit: 200 },
    {
      enabled: enabled && !!envId,
      refetchInterval: (q) =>
        watch?.some((id) => {
          const d = q.state.data?.destinations?.find((x) => x.id === id);
          return arrival(d) === "waiting";
        })
          ? WATCH_MS
          : false,
    },
  );
}

/** "Waiting for Cloudflare" with a pulse, then "Connected" with a check that springs in, on the same width. */
export function Arrival({
  destination,
}: {
  destination: Pick<Destination, "verified_at" | "last_delivery_at"> | undefined;
}) {
  const state = arrival(destination);
  return (
    <span
      role="status"
      data-arrival={state}
      className="inline-flex min-w-28 shrink-0 items-center justify-end gap-1.5 text-meta"
    >
      {state === "waiting" ? (
        <span aria-hidden className="relative flex size-2">
          <span className="absolute inline-flex size-full animate-ping rounded-full bg-info opacity-60 motion-reduce:animate-none" />
          <span className="relative inline-flex size-2 rounded-full bg-info" />
        </span>
      ) : (
        <Check aria-hidden className={cn("size-3.5 text-success-foreground", popIn)} />
      )}
      <span
        className={state === "waiting" ? "text-muted-foreground" : "font-medium text-foreground"}
      >
        {t(`cf.arrival_${state}`)}
      </span>
    </span>
  );
}

const DELIVERY_TONE: Record<string, Tone> = {
  ok: "success",
  waiting: "neutral",
  silent: "warning",
  export_removed: "warning",
  failing: "error",
};

export function DeliveryBadge({
  delivery,
}: {
  delivery: { state?: string; reason?: string | null } | undefined;
}) {
  const s = delivery?.state;
  if (!s) return <StatusBadge status={null} />;
  return (
    <StatusBadge
      tone={DELIVERY_TONE[s] ?? "neutral"}
      label={t(`cf.delivery_${s}` as MessageKey) ?? s}
      title={delivery?.reason ?? undefined}
    />
  );
}

const CONNECTION_TONE: Record<string, Tone> = {
  ok: "success",
  degraded: "warning",
  failing: "error",
};
export function ConnectionBadge({ status }: { status: Connection["status"] }) {
  const s = status ?? "unknown";
  return (
    <StatusBadge
      tone={CONNECTION_TONE[s] ?? "neutral"}
      label={t(`cf.connection_${s}` as MessageKey) ?? s}
    />
  );
}

/** Names of one account share their start, so a long one is cut in the middle and keeps its end. */
export function Middle({ children: name, title }: { children: string; title?: string }) {
  const cut = name.length > 24 ? name.length - 10 : name.length;
  return (
    <span className="flex min-w-0 font-mono text-mono" title={title}>
      <span className="min-w-0 truncate">{name.slice(0, cut)}</span>
      {cut < name.length && <span className="shrink-0 whitespace-pre">{name.slice(cut)}</span>}
    </span>
  );
}

export type Format = "toml" | "jsonc";

export function FormatSwitch({
  format,
  onChange,
}: {
  format: Format;
  onChange: (f: Format) => void;
}) {
  return (
    <SegmentedControl role="group" aria-label={t("cf.format")}>
      {(["toml", "jsonc"] as const).map((f) => (
        <SegmentedControlItem
          key={f}
          aria-pressed={format === f}
          data-pressed={format === f ? "" : undefined}
          onClick={() => onChange(f)}
        >
          wrangler.{f}
        </SegmentedControlItem>
      ))}
    </SegmentedControl>
  );
}

/** A Worker's change as a diff, or the whole block to paste into its config. */
export function WranglerLines({
  script,
  diff,
  text,
}: {
  script: string;
  diff?: string | null;
  text?: string | null;
}) {
  if (diff) return <UnifiedDiff diff={diff.trimEnd()} className="max-h-60" />;
  return text ? (
    <CodeBlock label={t("cf.config_of", { worker: script })} text={text.trimEnd()} />
  ) : null;
}

export function OutLink({
  href,
  children,
  variant = "outline",
  size,
}: {
  href: string | undefined;
  children: ReactNode;
  variant?: "outline" | "ghost";
  size?: "sm";
}) {
  if (!href) return null;
  return (
    <Button
      size={size}
      variant={variant}
      render={<a href={href} target="_blank" rel="noreferrer noopener" />}
    >
      {children}
      <ExternalLink aria-hidden />
    </Button>
  );
}
