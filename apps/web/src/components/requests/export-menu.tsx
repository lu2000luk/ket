// The request detail's Export menu (21 §5.1, `request_traces.export`): download the kept trace as OTLP JSON, OTLP
// protobuf, Zipkin or Jaeger JSON, optionally with the customer's spans of the same trace, or send it to one of the
// environment's export integrations (`telemetry_sink`).
import { Download, FileJson, Send } from "lucide-react";
import { useState } from "react";
import { Button } from "@/components/ui/button";
import {
  Menu,
  MenuCheckboxItem,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuPopup,
  MenuSeparator,
  MenuSub,
  MenuSubPopup,
  MenuSubTrigger,
  MenuTrigger,
} from "@/components/ui/menu";
import { useApi, useOpQuery } from "@/lib/api";
import { downloadText } from "@/lib/data";
import { type MessageKey, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

export const TRACE_FORMATS = ["otlp_json", "otlp_proto", "zipkin_json", "jaeger_json"] as const;
export type TraceFormat = (typeof TRACE_FORMATS)[number];

export type TraceExport = {
  filename: string | null;
  content_type: string | null;
  encoding: "utf8" | "base64" | null;
  content: string | null;
  sent: { integration_id: string; name: string; kind: string } | null;
};

type Destination = {
  id: string;
  name: string;
  kind: string;
  enabled: boolean;
  overridden_by: unknown;
};

/** The bytes of an export's `content` (base64 for protobuf). */
export function exportBytes(r: Pick<TraceExport, "encoding" | "content">): string | Uint8Array {
  if (r.encoding !== "base64") return r.content ?? "";
  return Uint8Array.from(atob(r.content ?? ""), (c) => c.charCodeAt(0));
}

export function RequestExportMenu({
  scope,
  id,
  canSend,
}: {
  /** the request's environment */
  scope: { org_id: string; project_id: string; env_id: string };
  id: string;
  canSend: boolean;
}) {
  const api = useApi();
  const [customer, setCustomer] = useState(false);
  const dests = useOpQuery<{ integrations: Destination[] }>(
    "integrations.list",
    { ...scope, capability: "telemetry_sink", limit: 100 },
    { enabled: canSend },
  );
  // the installs the env exports to: enabled, not shadowed by a narrower one of the same name
  const destinations = (dests.data?.integrations ?? []).filter(
    (d) => d.enabled && !d.overridden_by,
  );

  const run = async (input: Record<string, unknown>) => {
    try {
      const r = await api.op<TraceExport>("request_traces.export", {
        env_id: scope.env_id,
        id,
        include_federated: customer,
        ...input,
      });
      if (r.sent) toast.success(t("reqtrace.export.sent", { name: r.sent.name }));
      else if (r.filename)
        downloadText(r.filename, exportBytes(r), r.content_type ?? "application/octet-stream");
    } catch (e) {
      toast.error(e, t("reqtrace.export.failed"));
    }
  };

  return (
    <Menu>
      <MenuTrigger render={<Button variant="outline" size="sm" />}>
        <Download aria-hidden />
        {t("reqtrace.export")}
      </MenuTrigger>
      <MenuPopup align="end" className="min-w-52">
        <MenuGroup>
          <MenuGroupLabel>{t("reqtrace.export.download")}</MenuGroupLabel>
          {TRACE_FORMATS.map((f) => (
            <MenuItem key={f} onClick={() => void run({ format: f })} data-format={f}>
              <FileJson aria-hidden />
              {t(`reqtrace.export.${f}` as MessageKey)}
            </MenuItem>
          ))}
        </MenuGroup>
        {destinations.length > 0 && (
          <MenuSub>
            <MenuSubTrigger>
              <Send aria-hidden />
              {t("reqtrace.export.send_to")}
            </MenuSubTrigger>
            <MenuSubPopup>
              {destinations.map((d) => (
                <MenuItem key={d.id} onClick={() => void run({ destination: d.id })}>
                  <span className="truncate">{d.name}</span>
                  <span className="ms-auto ps-3 text-meta text-muted-foreground">{d.kind}</span>
                </MenuItem>
              ))}
            </MenuSubPopup>
          </MenuSub>
        )}
        <MenuSeparator />
        <MenuCheckboxItem checked={customer} onCheckedChange={setCustomer} variant="switch">
          {t("reqtrace.export.customer")}
        </MenuCheckboxItem>
      </MenuPopup>
    </Menu>
  );
}
