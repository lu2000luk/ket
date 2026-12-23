// "Connect Cloudflare" from anywhere (28 §8, #588): the button of empty states, the requests banner and the catalog.
// The dialog itself loads when it first opens.
import { Cloud } from "lucide-react";
import { type ComponentProps, lazy, Suspense, useState } from "react";
import { kindIcon } from "@/components/brand-icons";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";
import { can, type MeOrg } from "@/lib/session";
import type { ConnectProps } from "./connect";

const Dialog = lazy(() => import("./connect"));

/** Mounted once opened, so closing still animates. */
export function ConnectCloudflare(props: ConnectProps) {
  const [seen, setSeen] = useState(props.open);
  if (props.open && !seen) setSeen(true);
  return <Suspense fallback={null}>{(seen || props.open) && <Dialog {...props} />}</Suspense>;
}

/** A role that may set it up in this environment: destinations carry a key of their own. */
export function mayConnect(org: MeOrg, envId?: string) {
  const projects = envId
    ? org.projects.filter((p) => p.environments.some((e) => e.id === envId))
    : org.projects;
  return projects.some((p) => can(p, "integrations:write") && can(p, "keys:write"));
}

export function ConnectButton({
  org,
  envId,
  children,
  variant = "outline",
  size,
}: {
  org: MeOrg;
  envId?: string;
  children?: string;
  variant?: ComponentProps<typeof Button>["variant"];
  size?: ComponentProps<typeof Button>["size"];
}) {
  const [open, setOpen] = useState(false);
  if (!mayConnect(org, envId)) return null;
  return (
    <>
      <Button variant={variant} size={size} onClick={() => setOpen(true)}>
        {kindIcon("cloudflare") ?? <Cloud aria-hidden />}
        {children ?? t("cf.connect_cloudflare")}
      </Button>
      <ConnectCloudflare org={org} envId={envId} open={open} onOpenChange={setOpen} />
    </>
  );
}
