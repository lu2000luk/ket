import { createFileRoute } from "@tanstack/react-router";
import { NotBuilt, NotFound } from "@/components/states";
import { t } from "@/lib/i18n";
import { NAV_ITEMS } from "@/lib/nav";

// Nav areas whose page a later roadmap step builds land here; anything else is a 404.
export const Route = createFileRoute("/$org/$project/$env/$")({ component: Placeholder });

function Placeholder() {
  const { _splat } = Route.useParams();
  const path = `/${_splat ?? ""}`;
  const item = NAV_ITEMS.find((i) => path === i.to || path.startsWith(`${i.to}/`));
  return item ? <NotBuilt area={t(item.label)} /> : <NotFound />;
}
