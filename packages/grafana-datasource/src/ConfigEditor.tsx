import type { DataSourcePluginOptionsEditorProps } from "@grafana/data";
import { Field, Input, SecretInput, SecretTextArea, Switch } from "@grafana/ui";
// biome-ignore lint/correctness/noUnusedImports: the classic JSX factory, which every supported Grafana provides
import * as React from "react";
import type { KetOptions, KetSecrets } from "./types.ts";

type Props = DataSourcePluginOptionsEditorProps<KetOptions, KetSecrets>;

const WIDTH = 60;
const LIMITS = [
  { key: "timeout", label: "Timeout", description: "Seconds, 1 to 600", def: 60, max: 600 },
  {
    key: "maxResponseMB",
    label: "Maximum response",
    description: "MB per query, 1 to 1024",
    def: 64,
    max: 1024,
  },
  {
    key: "maxConcurrentQueries",
    label: "Concurrent queries",
    description: "Per panel or alert rule, 1 to 100",
    def: 8,
    max: 100,
  },
] as const;

export function ConfigEditor({ options, onOptionsChange }: Props) {
  const { jsonData, secureJsonData, secureJsonFields } = options;
  const setJson = (patch: Partial<KetOptions>) =>
    onOptionsChange({ ...options, jsonData: { ...jsonData, ...patch } });
  const setSecret = (patch: KetSecrets) =>
    onOptionsChange({ ...options, secureJsonData: { ...secureJsonData, ...patch } });
  const reset = (key: keyof KetSecrets) => () =>
    onOptionsChange({
      ...options,
      secureJsonFields: { ...secureJsonFields, [key]: false },
      secureJsonData: { ...secureJsonData, [key]: "" },
    });
  const disabled = options.readOnly;

  return (
    <div>
      <Field label="Ket URL" description="As the Grafana server reaches it" htmlFor="ket-url">
        <Input
          id="ket-url"
          width={WIDTH}
          disabled={disabled}
          placeholder="https://ket.example.com"
          value={options.url}
          onChange={(e) => onOptionsChange({ ...options, url: e.currentTarget.value })}
        />
      </Field>
      <Field
        label="API key"
        description="insights:read; KetQL also needs sql:read and pii:read"
        htmlFor="ket-key"
      >
        <SecretInput
          id="ket-key"
          width={WIDTH}
          disabled={disabled}
          placeholder="ket_sk_… or ket_sat_…"
          isConfigured={secureJsonFields?.apiKey ?? false}
          value={secureJsonData?.apiKey ?? ""}
          onReset={reset("apiKey")}
          onChange={(e) => setSecret({ apiKey: e.currentTarget.value })}
        />
      </Field>
      <Field
        label="Environment ID"
        description="Empty for a key bound to one environment"
        htmlFor="ket-env"
      >
        <Input
          id="ket-env"
          width={WIDTH}
          disabled={disabled}
          placeholder="env_…"
          value={jsonData.envId ?? ""}
          onChange={(e) => setJson({ envId: e.currentTarget.value })}
        />
      </Field>
      <Field
        label="Project ID"
        description="Only when the key has no projects:read"
        htmlFor="ket-project"
      >
        <Input
          id="ket-project"
          width={WIDTH}
          disabled={disabled}
          placeholder="prj_…"
          value={jsonData.projectId ?? ""}
          onChange={(e) => setJson({ projectId: e.currentTarget.value })}
        />
      </Field>
      {LIMITS.map((l) => (
        <Field key={l.key} label={l.label} description={l.description} htmlFor={`ket-${l.key}`}>
          <Input
            id={`ket-${l.key}`}
            type="number"
            min={1}
            max={l.max}
            width={20}
            disabled={disabled}
            placeholder={`${l.def}`}
            value={jsonData[l.key] ?? ""}
            onChange={(e) =>
              setJson({ [l.key]: Math.trunc(Number(e.currentTarget.value)) || undefined })
            }
          />
        </Field>
      ))}
      <Field label="Private CA certificate" htmlFor="ket-ca">
        <Switch
          id="ket-ca"
          disabled={disabled}
          value={jsonData.tlsAuthWithCACert ?? false}
          onChange={(e) => setJson({ tlsAuthWithCACert: e.currentTarget.checked })}
        />
      </Field>
      {jsonData.tlsAuthWithCACert && (
        <Field label="CA certificate" description="PEM" htmlFor="ket-ca-pem">
          <SecretTextArea
            id="ket-ca-pem"
            cols={WIDTH}
            rows={6}
            disabled={disabled}
            placeholder="-----BEGIN CERTIFICATE-----"
            isConfigured={secureJsonFields?.tlsCACert ?? false}
            value={secureJsonData?.tlsCACert ?? ""}
            onReset={reset("tlsCACert")}
            onChange={(e) => setSecret({ tlsCACert: e.currentTarget.value })}
          />
        </Field>
      )}
      <Field
        label="Skip TLS verification"
        description="Anyone on the network path can then read the API key"
        htmlFor="ket-tls-skip"
      >
        <Switch
          id="ket-tls-skip"
          disabled={disabled}
          value={jsonData.tlsSkipVerify ?? false}
          onChange={(e) => setJson({ tlsSkipVerify: e.currentTarget.checked })}
        />
      </Field>
    </div>
  );
}
