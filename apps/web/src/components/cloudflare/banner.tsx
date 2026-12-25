// Requests came through Cloudflare, nothing of Cloudflare is connected yet (28 §8, #588): the `/requests` hint, which
// floats over the end of the page, so it moves nothing when it appears, and stays away once dismissed; and the button in
// the Edge section of a request without a row from Cloudflare.
import { X } from "lucide-react";
import { kindIcon } from "@/components/brand-icons";
import { Button } from "@/components/ui/button";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import type { MeOrg } from "@/lib/session";
import { useDismissed } from "@/lib/sidebar";
import { ConnectButton, mayConnect } from "./launcher";

/** Whether to offer the connection: a role that may, and no destination or job in the environment. */
function useOffer(org: MeOrg, envId: string, seen: boolean) {
  const ask = seen && mayConnect(org, envId);
  const input = { env_id: envId, limit: 1 };
  const opts = { enabled: ask, staleTime: 60_000 };
  const destinations = useOpQuery<Out<"cloudflare_destinations.list">>(
    "cloudflare_destinations.list",
    input,
    opts,
  );
  const jobs = useOpQuery<Out<"cloudflare_logpush.list">>("cloudflare_logpush.list", input, opts);
  return ask && destinations.data?.destinations?.length === 0 && jobs.data?.jobs?.length === 0;
}

export function EdgeConnect({ org, envId }: { org: MeOrg; envId: string }) {
  return useOffer(org, envId, true) && <ConnectButton org={org} envId={envId} size="sm" />;
}

export function CloudflareBanner({
  org,
  envId,
  seen,
}: {
  org: MeOrg;
  envId: string;
  /** a listed request came through Cloudflare */
  seen: boolean;
}) {
  const [isDismissed, dismiss] = useDismissed("cloudflare");
  const offer = useOffer(org, envId, seen && !isDismissed(envId));
  if (!offer) return null;
  return (
    <aside
      aria-label={t("cf.title")}
      className="sticky bottom-4 z-20 mx-auto flex w-fit max-w-full items-center gap-3 rounded-xl border border-popover-border bg-popover py-2 ps-3 pe-2 text-popover-foreground shadow-lg transition-[opacity,translate] spring-bouncy starting:translate-y-4 starting:opacity-0 motion-reduce:transition-none"
    >
      <span aria-hidden className="shrink-0">
        {kindIcon("cloudflare")}
      </span>
      <p className="min-w-0 text-body">{t("cf.requests_banner")}</p>
      <ConnectButton org={org} envId={envId} size="sm" variant="default">
        {t("cf.connect")}
      </ConnectButton>
      <Button
        size="icon-sm"
        variant="ghost"
        aria-label={t("cf.dismiss")}
        onClick={() => dismiss(envId)}
      >
        <X aria-hidden />
      </Button>
    </aside>
  );
}
