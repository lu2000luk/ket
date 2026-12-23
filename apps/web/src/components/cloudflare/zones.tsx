// Cloudflare → Zones (28 §15.3, §19, #588): the domains of the connection's accounts; which ones Ket reads traffic
// metrics of, and Cloudflare's own tracing of each, so a trace starts at the edge.
import { useQueryClient } from "@tanstack/react-query";
import { Activity, Waypoints } from "lucide-react";
import { useRef, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Loaded, Section, SettingsForm, useSave } from "@/components/settings/kit";
import { EmptyState, QueryError } from "@/components/states";
import { copyAction } from "@/components/ui/action-menu";
import { Alert, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { Switch } from "@/components/ui/switch";
import { useApi, useOpQuery } from "@/lib/api";
import { invalidateOp } from "@/lib/api/react";
import type { Zone } from "@/lib/cloudflare";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";
import { ownScope } from "./metrics";
import type { CfContext } from "./page";

type ZonesPage = Out<"cloudflare_zones.list">;

/**
 * The zones Ket reads traffic of. An update takes the whole list, so each switch shows at once and its write waits for
 * the one before and builds on it: two quick switches never lose the first.
 */
function useTraffic(c: CfContext) {
  const api = useApi();
  const qc = useQueryClient();
  const saved =
    (c.install?.config as { traffic_zones?: string[] } | undefined)?.traffic_zones ?? [];
  const [asked, setAsked] = useState<Record<string, boolean>>({});
  const written = useRef<string[]>([]);
  const waiting = useRef(0);
  const queue = useRef(Promise.resolve());
  const has = (id: string) => asked[id] ?? saved.includes(id);
  const set = (id: string, on: boolean) => {
    if (waiting.current++ === 0) written.current = saved;
    setAsked((a) => ({ ...a, [id]: on }));
    const target = { ...ownScope(c), id: c.install?.id };
    queue.current = queue.current.then(async () => {
      const rest = written.current.filter((z) => z !== id);
      const list = on ? [...rest, id] : rest;
      try {
        await api.op("integrations.update", { ...target, config: { traffic_zones: list } });
        written.current = list;
        toast.success(t("settings.saved"));
      } catch (e) {
        toast.error(e);
      }
      // read again before the last switch lets go of what it shows
      if (waiting.current === 1) await invalidateOp(qc, "integrations.update", target);
      if (--waiting.current === 0) setAsked({});
    });
    return queue.current;
  };
  return [has, set] as const;
}

export function CloudflareZones({ c }: { c: CfContext }) {
  const [text, setText] = useState("");
  const q = useDebounced(text.trim(), 250);
  const [open, setOpen] = useState<Zone | null>(null);
  const input = { ...c.scope, id: c.install?.id };
  const list = useOpPages<ZonesPage>("cloudflare_zones.list", {
    ...input,
    limit: 100,
    ...(q ? { q } : {}),
  });
  const rows = list.data?.pages.flatMap((p) => p.zones ?? []);
  const [hasTraffic, setTraffic] = useTraffic(c);
  const columns: Column<Zone>[] = [
    {
      id: "zone",
      header: t("cf.zone"),
      className: "min-w-48",
      title: (z) => z.name ?? z.id,
      cell: (z) => z.name ?? z.id,
    },
    {
      id: "traffic",
      header: t("cf.traffic_metrics"),
      cell: (z) => (
        // the row opens on click; the switch must not
        <Switch
          className="align-middle"
          aria-label={t("cf.traffic_metrics_of", { zone: z.name ?? "" })}
          checked={hasTraffic(z.id ?? "")}
          disabled={!c.edit}
          onClick={(e) => e.stopPropagation()}
          onCheckedChange={(on) => setTraffic(z.id ?? "", on)}
        />
      ),
    },
    {
      id: "account",
      header: t("cf.account"),
      className: "max-lg:hidden",
      title: (z) => z.account_id ?? undefined,
      cell: (z) => <span className="font-mono text-mono">{z.account_id}</span>,
    },
  ];
  return (
    <>
      {list.data?.pages[0]?.truncated && (
        <Alert variant="info">
          <AlertTitle>{t("cf.zones_truncated")}</AlertTitle>
        </Alert>
      )}
      <Section variant="bare">
        {list.isError && !list.data ? (
          <QueryError error={list.error} retry={() => list.refetch()} className="" />
        ) : (
          <DataGrid
            id="cloudflare-zones"
            label={t("cf.zones")}
            columns={columns}
            rows={rows}
            loading={list.isPending}
            paging={list}
            rowKey={(z) => z.id ?? ""}
            onOpen={setOpen}
            rowActions={(z) => [
              {
                id: "tracing",
                label: t("cf.tracing"),
                icon: <Waypoints aria-hidden />,
                onSelect: () => setOpen(z),
              },
              c.edit && {
                id: "traffic",
                label: t("cf.traffic_metrics"),
                icon: <Activity aria-hidden />,
                checked: hasTraffic(z.id ?? ""),
                onSelect: () => setTraffic(z.id ?? "", !hasTraffic(z.id ?? "")),
              },
              copyAction("zone-id", t("cf.copy_zone_id"), z.id ?? ""),
            ]}
            toolbar={
              <Input
                type="search"
                size="sm"
                value={text}
                onChange={(e) => setText(e.target.value)}
                aria-label={t("cf.search")}
                placeholder={t("cf.search")}
                className="w-48"
              />
            }
            empty={
              q ? (
                <EmptyState
                  variant="no-results"
                  title={t("cf.no_match")}
                  action={
                    <Button variant="outline" onClick={() => setText("")}>
                      {t("cf.clear_filters")}
                    </Button>
                  }
                />
              ) : (
                <EmptyState title={t("cf.no_zones")} description={t("cf.no_zones_fix")} />
              )
            }
          />
        )}
      </Section>
      <TracingSheet c={c} zone={open} onClose={() => setOpen(null)} />
    </>
  );
}

function TracingSheet({
  c,
  zone,
  onClose,
}: {
  c: CfContext;
  zone: Zone | null;
  onClose: () => void;
}) {
  const [last, setLast] = useState(zone);
  if (zone && zone !== last) setLast(zone);
  const input = { ...c.scope, id: c.install?.id, zone: last?.id };
  const q = useOpQuery<Out<"cloudflare_zones.tracing">>("cloudflare_zones.tracing", input, {
    enabled: !!last,
  });
  const save = useSave("cloudflare_zones.set_tracing");
  return (
    <Sheet open={!!zone} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="sm">
        <SheetHeader>
          <SheetTitle>{last?.name ?? last?.id}</SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-6">
          <Section title={t("cf.tracing")} variant="flush">
            <Loaded q={q}>
              {(z) => (
                <SettingsForm
                  key={JSON.stringify(z)}
                  disabled={!c.admin}
                  fields={[
                    { name: "enabled", label: t("cf.trace_edge"), kind: "bool" },
                    {
                      name: "forward_context",
                      label: t("cf.forward_context"),
                      kind: "bool",
                      help: t("cf.forward_context_hint"),
                    },
                    {
                      name: "sampling_ratio",
                      label: t("cf.keep_share_ratio"),
                      kind: "number",
                      min: 0,
                      max: 1,
                      step: "any",
                    },
                    {
                      name: "propagation_policy",
                      label: t("cf.propagation"),
                      kind: "select",
                      options: [
                        { value: "reject", label: t("cf.policy_reject") },
                        { value: "accept", label: t("cf.policy_accept") },
                        // set at Cloudflare only: shown, not offered
                        ...(z.propagation_policy === "authenticated"
                          ? [{ value: "authenticated", label: t("cf.policy_authenticated") }]
                          : []),
                      ],
                    },
                    {
                      name: "persist",
                      label: t("cf.persist"),
                      kind: "bool",
                      help: t("cf.persist_hint"),
                    },
                  ]}
                  value={z}
                  pending={save.isPending}
                  onSave={(changes) => save.mutate({ ...input, ...changes })}
                />
              )}
            </Loaded>
          </Section>
        </SheetBody>
      </SheetPopup>
    </Sheet>
  );
}
