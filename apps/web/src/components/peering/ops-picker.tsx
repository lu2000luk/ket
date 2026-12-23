// The Ops a share allows (21 §8.1, §16), grouped by resource, as `ket_shares.preview` answers for the draft: an Op the
// rest of the share refuses says what to change instead of vanishing. A group's button takes the whole resource as a
// pattern (`flags.*`), so Ops a later version adds to it are shared too.
import { Search, X } from "lucide-react";
import { useState } from "react";
import { QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import type { OpInput } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { useDebounced } from "@/lib/use-debounced";
import { cn } from "@/lib/utils";

interface PreviewOp {
  name: string;
  summary: string;
  risk: string;
  data_kinds: string[];
  allowed: boolean;
  reason: string | null;
  fix: string | null;
}
type Page = { ops: PreviewOp[]; next: string | null; allowed_count: number };

const resourceOf = (op: string) => op.slice(0, op.indexOf("."));
const matches = (pattern: string, op: string) => {
  const parts = pattern.split("*").map((s) => s.replace(/[.+?^${}()|[\]\\]/g, "\\$&"));
  return new RegExp(`^${parts.join(".*")}$`).test(op);
};

export function OpsPicker({
  draft,
  value,
  onChange,
}: {
  /** the `ket_shares.preview` input without `ops` */
  draft: OpInput;
  /** Op names and patterns (`flags.*`) */
  value: string[];
  onChange: (v: string[]) => void;
}) {
  const [search, setSearch] = useState("");
  const q = useDebounced(search.trim(), 250);
  const list = useOpPages<Page>("ket_shares.preview", {
    ...draft,
    // nothing picked yet: what the rest of the draft lets one pick
    ops: value.length ? value : ["*"],
    ...(q ? { q } : {}),
    limit: 100,
  });
  const toggle = (p: string) =>
    onChange(value.includes(p) ? value.filter((x) => x !== p) : [...value, p]);
  const ops = list.data?.pages.flatMap((p) => p.ops) ?? [];
  const groups: [string, PreviewOp[]][] = [];
  for (const op of ops) {
    const r = resourceOf(op.name);
    const last = groups.at(-1);
    if (last?.[0] === r) last[1].push(op);
    else groups.push([r, [op]]);
  }
  return (
    <div className="flex min-w-0 flex-col gap-3">
      <div className="relative">
        <Search
          aria-hidden
          className="-translate-y-1/2 pointer-events-none absolute start-2.5 top-1/2 z-10 size-4 text-muted-foreground"
        />
        <Input
          nativeInput
          aria-label={t("ks.ops_search")}
          placeholder={t("ks.ops_search")}
          className="[&_input]:ps-8"
          value={search}
          onChange={(e) => setSearch(e.target.value)}
        />
      </div>
      <div
        className={cn(
          "h-80 overflow-y-auto rounded-lg border transition-opacity",
          list.isPlaceholderData && "opacity-60",
        )}
      >
        {list.isError && !list.data ? (
          <QueryError error={list.error} retry={() => list.refetch()} className="p-4" />
        ) : list.isPending ? (
          <div className="flex flex-col gap-2 p-3" aria-busy="true">
            <Skeleton className="h-6 w-full" />
            <Skeleton className="h-6 w-full" />
            <Skeleton className="h-6 w-full" />
          </div>
        ) : groups.length === 0 ? (
          <p className="p-4 text-center text-meta text-muted-foreground">{t("ks.ops_none")}</p>
        ) : (
          groups.map(([resource, items]) => {
            const all = `${resource}.*`;
            const on = value.includes(all);
            return (
              <section key={resource} aria-label={resource}>
                <div className="sticky top-0 z-10 flex h-8 items-center justify-between gap-2 border-b bg-card px-3">
                  <h4 className="font-medium font-mono text-mono">{resource}</h4>
                  <Button
                    type="button"
                    size="xs"
                    variant="ghost"
                    aria-pressed={on}
                    onClick={() => toggle(all)}
                  >
                    {on ? t("ks.ops_all_off") : t("ks.ops_all_on")}
                    <span className="sr-only">{all}</span>
                  </Button>
                </div>
                <ul className="flex flex-col py-1">
                  {items.map((op) => {
                    const own = value.includes(op.name);
                    const covered = !own && value.some((p) => matches(p, op.name));
                    // refused by another setting: choosing it would change nothing
                    const blocked = !op.allowed && op.reason !== "ops";
                    return (
                      <li key={op.name}>
                        {/* biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox inside is the control */}
                        <label
                          className={cn(
                            "grid min-h-8 cursor-pointer grid-cols-[auto_minmax(0,1fr)_auto] items-center gap-2.5 px-3 py-1 hover:bg-muted/60",
                            blocked && !own && "cursor-default text-muted-foreground",
                          )}
                        >
                          <Checkbox
                            aria-label={op.name}
                            checked={own || covered}
                            disabled={covered || (blocked && !own)}
                            onCheckedChange={() => toggle(op.name)}
                          />
                          <span className="flex min-w-0 flex-col">
                            <span className="truncate font-mono text-mono">{op.name}</span>
                            <span
                              className="truncate text-meta text-muted-foreground"
                              title={op.fix ?? op.summary}
                            >
                              {blocked ? op.fix : op.summary}
                            </span>
                          </span>
                          {op.risk !== "read" && <Risk risk={op.risk} />}
                        </label>
                      </li>
                    );
                  })}
                </ul>
              </section>
            );
          })
        )}
        {list.hasNextPage && (
          <div className="flex justify-center p-2">
            <Button
              type="button"
              size="sm"
              variant="outline"
              loading={list.isFetchingNextPage}
              onClick={() => list.fetchNextPage()}
            >
              {t("data.load_more")}
            </Button>
          </div>
        )}
      </div>
      <div className="flex min-h-6 flex-wrap items-center gap-1.5">
        {value.map((p) => (
          <Badge key={p} variant="outline" size="lg" className="font-mono">
            {p}
            <button
              type="button"
              aria-label={t("ks.ops_remove", { name: p })}
              className="press -me-1 rounded-sm outline-none focus-visible:ring-2 focus-visible:ring-ring"
              onClick={() => toggle(p)}
            >
              <X aria-hidden className="size-3" />
            </button>
          </Badge>
        ))}
        {list.data && value.length > 0 && (
          <span className="ms-auto text-meta text-muted-foreground tabular-nums">
            {t("ks.ops_allowed", { n: formatNumber(list.data.pages[0]?.allowed_count ?? 0) })}
          </span>
        )}
      </div>
    </div>
  );
}

export const Risk = ({ risk }: { risk: string }) => (
  <StatusBadge
    tone={risk === "read" ? "neutral" : risk === "write" ? "info" : "error"}
    label={t(`kp.risk.${risk as "read"}`) ?? risk}
  />
);
