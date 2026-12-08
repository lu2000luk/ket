// The Journey nodes tab of /hooks: the custom journey nodes scripts register in this env (`journeys.node(slug,
// def)`, listed by `journeys.node_types`), each opening to its definition, its settings form, its ports and the
// journeys that use it with their schema status (05 §11.1.1).
import { useState } from "react";
import { DataGrid, TwoLine } from "@/components/data-grid";
import { EntityIcon } from "@/components/icons/entity-icon";
import {
  CustomNodeForm,
  type CustomNodeType,
  type Settings,
} from "@/components/journeys/custom-node-form";
import { FactsList, Section } from "@/components/page";
import { useScope } from "@/components/scripts/parts";
import { EmptyState, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { JsonInspector } from "@/components/ui/json-inspector";
import { Sheet, SheetBody, SheetHeader, SheetPopup, SheetTitle } from "@/components/ui/sheet";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";

const ms = (n?: number) =>
  n == null ? "—" : n >= 1000 && n % 1000 === 0 ? `${n / 1000} s` : `${n} ms`;

function Ports({ ports }: { ports: string[] }) {
  return (
    <span className="flex flex-wrap justify-end gap-1">
      {ports.map((p) => (
        <span key={p} className="rounded-sm bg-gray-200 px-1.5 font-mono text-micro leading-5">
          {p}
        </span>
      ))}
    </span>
  );
}

const usedBy = (n: CustomNodeType) => {
  const c = new Set((n.used_by ?? []).map((u) => u.journey_id)).size;
  return c === 0
    ? t("journeys.unused")
    : c === 1
      ? t("journeys.used_by_one")
      : t("journeys.used_by_count", { n: c });
};

export function NodeTypes() {
  const { env } = useScope();
  const [open, setOpen] = useState<string | null>(null);
  const q = useOpQuery<{ node_types: (CustomNodeType | { custom?: false })[] }>(
    "journeys.node_types",
    { env_id: env.id },
    { staleTime: 30_000 },
  );
  if (q.error) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const rows = q.data?.node_types.filter((n): n is CustomNodeType => n.custom === true);
  const current = rows?.find((r) => r.node === open);
  return (
    <>
      <DataGrid<CustomNodeType>
        id="journey-node-types"
        label={t("journeys.nodes_tab")}
        loading={q.isLoading}
        rows={rows}
        rowKey={(r) => r.node}
        onOpen={(r) => setOpen(r.node)}
        empty={<EmptyState title={t("journeys.nodes_none")} />}
        lines={2}
        columns={[
          {
            id: "name",
            header: t("journeys.node"),
            cell: (r) => (
              <span className="flex min-w-0 items-center gap-2">
                <EntityIcon icon={{ type: "icon", value: r.icon ?? "puzzle" }} />
                <TwoLine primary={r.name} secondary={<span className="font-mono">{r.node}</span>} />
              </span>
            ),
          },
          {
            id: "used_by",
            header: t("journeys.used_by"),
            cell: (r) => {
              if (r.conflict)
                return (
                  <StatusBadge status="conflict" tone="error" label={t("journeys.conflict")} />
                );
              const bad = (r.used_by ?? []).some((u) => u.status === "mismatch");
              return bad ? (
                <StatusBadge status="mismatch" tone="error" label={usedBy(r)} />
              ) : (
                <span className="text-muted-foreground">{usedBy(r)}</span>
              );
            },
          },
          {
            id: "execution",
            header: t("journeys.execution"),
            cell: (r) =>
              r.execution === "sync"
                ? t("journeys.execution_sync")
                : `${t("journeys.execution_durable")} · ${t("journeys.attempts", { n: r.max_attempts ?? 3 })}`,
          },
          {
            id: "ports",
            header: t("journeys.ports"),
            title: (r) => r.outputs.join(", "),
            className: "max-w-48",
            cell: (r) => (
              <span className="block truncate font-mono text-mono">{r.outputs.join(" · ")}</span>
            ),
          },
          { id: "script", header: t("journeys.script"), cell: (r) => r.script ?? "—" },
        ]}
      />
      <Sheet open={!!current} onOpenChange={(o) => !o && setOpen(null)}>
        <SheetPopup side="right" size="md">
          {current && <Detail node={current} />}
        </SheetPopup>
      </Sheet>
    </>
  );
}

function Detail({ node: n }: { node: CustomNodeType }) {
  const [settings, setSettings] = useState<Settings>({});
  return (
    <>
      <SheetHeader>
        <SheetTitle className="flex items-center gap-2">
          <EntityIcon icon={{ type: "icon", value: n.icon ?? "puzzle" }} />
          {n.name}
        </SheetTitle>
      </SheetHeader>
      <SheetBody className="flex flex-col gap-6">
        {n.description && <p className="text-body text-muted-foreground">{n.description}</p>}
        <FactsList
          facts={[
            { label: t("journeys.node"), value: n.node, mono: true },
            { label: t("journeys.script"), value: n.script ?? "—" },
            {
              label: t("journeys.execution"),
              value:
                n.execution === "sync"
                  ? t("journeys.execution_sync")
                  : t("journeys.execution_durable"),
            },
            { label: t("journeys.timeout"), value: ms(n.timeout_ms) },
            ...(n.execution === "sync"
              ? []
              : [{ label: t("journeys.max_attempts"), value: String(n.max_attempts ?? 3) }]),
            { label: t("journeys.ports"), value: <Ports ports={n.outputs} /> },
            { label: t("journeys.schema_hash"), value: n.schema_hash ?? "", mono: true },
          ]}
        />
        <Section title={t("journeys.settings")}>
          <CustomNodeForm def={n} value={settings} onChange={setSettings} />
        </Section>
        {(n.used_by?.length ?? 0) > 0 && (
          <Section title={t("journeys.used_by")}>
            <ul className="flex flex-col">
              {n.used_by?.map((u) => (
                <li
                  key={`${u.journey_id}:${u.node}`}
                  className="flex min-h-7 items-center gap-3 text-body"
                  title={u.status === "mismatch" ? t("journeys.use_mismatch_hint") : undefined}
                >
                  <span className="min-w-0 flex-1 truncate">{u.journey_name}</span>
                  <span className="font-mono text-meta text-muted-foreground">
                    {u.node} · {t("journeys.version", { v: u.version })}
                  </span>
                  <StatusBadge
                    status={u.status}
                    tone={
                      u.status === "mismatch"
                        ? "error"
                        : u.status === "current"
                          ? "success"
                          : "neutral"
                    }
                    label={t(`journeys.use_${u.status}`)}
                  />
                </li>
              ))}
            </ul>
          </Section>
        )}
        <Section title={t("journeys.schemas")}>
          <JsonInspector label={t("journeys.input_schema")} value={n.input ?? {}} />
          {n.output && <JsonInspector label={t("journeys.output_schema")} value={n.output} />}
        </Section>
      </SheetBody>
    </>
  );
}
