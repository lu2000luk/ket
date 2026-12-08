// "Add source" for sheet, object-store and analytics-table spend sources, and "Edit mapping" of a saved one
// (22 §9.3, §9.6, #542): the source's settings, then the column-map editor with its live preview
// (`ad_spend_sources.test_mapping`, nothing written); saving waits until the preview has no blocking errors.
import { useState } from "react";
import { ColumnMapEditor } from "@/components/ad-spend/column-map-editor";
import { Choice } from "@/components/data/parts";
import { F, useScope } from "@/components/marketing/shared";
import { useSave } from "@/components/settings/kit";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import type { ColumnMap, MappingPreview } from "@/lib/ad-spend";
import { type MessageKey, t } from "@/lib/i18n";

export type NewKind = "sheet" | "object_store" | "table";

const START: ColumnMap = {
  fields: {
    date: { column: "date" },
    spend: { column: "spend" },
    campaign_name: { column: "campaign" },
  },
};

interface Draft {
  name: string;
  currency: string;
  url: string;
  provider: string;
  bucket: string;
  prefix: string;
  glob: string;
  format: string;
  pick: string;
  endpoint: string;
  region: string;
  account_id: string;
  access_key_id: string;
  secret_access_key: string;
  account: string;
  key: string;
  table: string;
}

const EMPTY: Draft = {
  name: "",
  currency: "",
  url: "",
  provider: "s3",
  bucket: "",
  prefix: "",
  glob: "",
  format: "",
  pick: "latest",
  endpoint: "",
  region: "",
  account_id: "",
  access_key_id: "",
  secret_access_key: "",
  account: "",
  key: "",
  table: "",
};

const opt = (v: string) => (v.trim() ? v.trim() : undefined);

/** The kind's settings as the create / test_mapping input (blank fields left out). */
export function sourceInput(kind: NewKind, d: Draft): Record<string, unknown> | null {
  if (kind === "sheet") return d.url.startsWith("https://") ? { url: d.url.trim() } : null;
  if (kind === "table") return d.table.trim() ? { table: { table: d.table.trim() } } : null;
  if (!d.bucket.trim()) return null;
  const file = Object.fromEntries(
    Object.entries({
      provider: d.provider,
      bucket: d.bucket.trim(),
      prefix: opt(d.prefix),
      glob: opt(d.glob),
      format: opt(d.format),
      pick: d.pick,
      endpoint: opt(d.endpoint),
      region: opt(d.region),
      account_id: d.provider === "r2" ? opt(d.account_id) : undefined,
    }).filter(([, v]) => v !== undefined),
  );
  const credentials =
    d.provider === "azure"
      ? { account: opt(d.account), key: opt(d.key) }
      : { access_key_id: opt(d.access_key_id), secret_access_key: opt(d.secret_access_key) };
  const creds = Object.fromEntries(Object.entries(credentials).filter(([, v]) => v !== undefined));
  return { file, ...(Object.keys(creds).length ? { credentials: creds } : {}) };
}

export function NewSourceSheet({ kind: initial, onClose }: { kind: NewKind; onClose: () => void }) {
  const { env } = useScope();
  const [kind, setKind] = useState<NewKind>(initial);
  const [d, setD] = useState<Draft>(EMPTY);
  const [map, setMap] = useState<ColumnMap>(START);
  const [preview, setPreview] = useState<MappingPreview | null>(null);
  const create = useSave("ad_spend_sources.create", onClose, t("ads.source_created"));
  const set = (k: keyof Draft) => (e: { target: { value: string } }) =>
    setD((x) => ({ ...x, [k]: e.target.value }));
  const input = sourceInput(kind, d);
  const ok =
    d.name.trim() !== "" && input !== null && !!preview && !preview.blocking && !preview.error;
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="lg">
        <form
          className="flex min-h-0 flex-1 flex-col"
          onSubmit={(e) => {
            e.preventDefault();
            if (!ok || !input) return;
            create.mutate({
              env_id: env.id,
              name: d.name.trim(),
              kind,
              column_map: map,
              ...(opt(d.currency) ? { currency: d.currency.trim().toUpperCase() } : {}),
              ...input,
            });
          }}
        >
          <SheetHeader>
            <SheetTitle>{t("ads.new_source")}</SheetTitle>
          </SheetHeader>
          <SheetBody className="flex flex-col gap-6">
            <div className="grid gap-4 sm:grid-cols-2">
              <F label={t("ads.kind")}>
                <Choice
                  label={t("ads.kind")}
                  className="w-full"
                  value={kind}
                  onChange={(v) => {
                    setKind(v as NewKind);
                    setPreview(null);
                  }}
                  options={(["sheet", "object_store", "table"] as const).map((k) => ({
                    value: k,
                    label: t(`ads.kind_${k}` as MessageKey),
                  }))}
                />
              </F>
              <F label={t("mk.name")}>
                <Input
                  required
                  value={d.name}
                  onChange={set("name")}
                  placeholder="tiktok-exports"
                />
              </F>
              {kind === "sheet" && (
                <F label={t("ads.sheet_url")} wide hint={t("ads.sheet_url_hint")}>
                  <Input
                    type="url"
                    value={d.url}
                    onChange={set("url")}
                    placeholder="https://…"
                    className="font-mono"
                  />
                </F>
              )}
              {kind === "table" && (
                <F label={t("ads.table")} wide hint={t("ads.table_hint")}>
                  <Input
                    value={d.table}
                    onChange={set("table")}
                    placeholder="marketing.spend_daily"
                    className="font-mono"
                  />
                </F>
              )}
              {kind === "object_store" && (
                <>
                  <F label={t("ads.provider")}>
                    <Choice
                      label={t("ads.provider")}
                      className="w-full"
                      value={d.provider}
                      onChange={(v) => setD((x) => ({ ...x, provider: v }))}
                      options={["s3", "r2", "gcs", "azure"].map((p) => ({
                        value: p,
                        label: t(`ads.provider_${p}` as MessageKey),
                      }))}
                    />
                  </F>
                  <F label={d.provider === "azure" ? t("ads.container") : t("ads.bucket")}>
                    <Input value={d.bucket} onChange={set("bucket")} className="font-mono" />
                  </F>
                  <F label={`${t("ads.prefix")} ${t("journeys.optional")}`}>
                    <Input
                      value={d.prefix}
                      onChange={set("prefix")}
                      placeholder="exports/"
                      className="font-mono"
                    />
                  </F>
                  <F label={`${t("ads.glob")} ${t("journeys.optional")}`} hint={t("ads.glob_hint")}>
                    <Input
                      value={d.glob}
                      onChange={set("glob")}
                      placeholder="*.csv"
                      className="font-mono"
                    />
                  </F>
                  <F label={t("ads.format")}>
                    <Choice
                      label={t("ads.format")}
                      className="w-full"
                      value={d.format || "auto"}
                      onChange={(v) => setD((x) => ({ ...x, format: v === "auto" ? "" : v }))}
                      options={["auto", "csv", "xlsx", "json", "ndjson"].map((f) => ({
                        value: f,
                        label: f === "auto" ? t("ads.format_auto") : f.toUpperCase(),
                      }))}
                    />
                  </F>
                  <F label={t("ads.pick")}>
                    <Choice
                      label={t("ads.pick")}
                      className="w-full"
                      value={d.pick}
                      onChange={(v) => setD((x) => ({ ...x, pick: v }))}
                      options={["latest", "all"].map((p) => ({
                        value: p,
                        label: t(`ads.pick_${p}` as MessageKey),
                      }))}
                    />
                  </F>
                  {d.provider === "azure" ? (
                    <>
                      <F label={t("ads.azure_account")}>
                        <Input value={d.account} onChange={set("account")} autoComplete="off" />
                      </F>
                      <F label={t("ads.azure_key")}>
                        <Input
                          type="password"
                          value={d.key}
                          onChange={set("key")}
                          autoComplete="off"
                        />
                      </F>
                    </>
                  ) : (
                    <>
                      <F label={t("ads.access_key_id")}>
                        <Input
                          value={d.access_key_id}
                          onChange={set("access_key_id")}
                          autoComplete="off"
                          className="font-mono"
                        />
                      </F>
                      <F label={t("ads.secret_access_key")}>
                        <Input
                          type="password"
                          value={d.secret_access_key}
                          onChange={set("secret_access_key")}
                          autoComplete="off"
                        />
                      </F>
                    </>
                  )}
                  {d.provider === "r2" && (
                    <F label={t("ads.r2_account")}>
                      <Input
                        value={d.account_id}
                        onChange={set("account_id")}
                        className="font-mono"
                      />
                    </F>
                  )}
                  <F label={`${t("ads.endpoint")} ${t("journeys.optional")}`}>
                    <Input
                      value={d.endpoint}
                      onChange={set("endpoint")}
                      placeholder="https://…"
                      className="font-mono"
                    />
                  </F>
                  <F label={`${t("ads.region")} ${t("journeys.optional")}`}>
                    <Input
                      value={d.region}
                      onChange={set("region")}
                      placeholder="eu-west-1"
                      className="font-mono"
                    />
                  </F>
                </>
              )}
              <F
                label={`${t("mk.spend_currency")} ${t("journeys.optional")}`}
                hint={t("ads.currency_hint")}
              >
                <Input
                  value={d.currency}
                  onChange={set("currency")}
                  placeholder="USD"
                  maxLength={3}
                  className="w-24 font-mono uppercase"
                />
              </F>
            </div>
            {input ? (
              <ColumnMapEditor
                key={kind}
                envId={env.id}
                kind={kind}
                value={map}
                onChange={setMap}
                input={{ kind, ...input }}
                onPreview={setPreview}
              />
            ) : (
              <p className="text-body text-muted-foreground">
                {t(`ads.fill_${kind}` as MessageKey)}
              </p>
            )}
          </SheetBody>
          <SheetFooter>
            <Button type="button" variant="outline" onClick={onClose}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" disabled={!ok} loading={create.isPending}>
              {t("ads.create_source")}
            </Button>
          </SheetFooter>
        </form>
      </SheetPopup>
    </Sheet>
  );
}

/** "Edit mapping" of a saved upload, sheet, object-store or table source. */
export function MappingSheet({
  source,
  onClose,
}: {
  source: { id: string; name: string; kind: string; column_map?: ColumnMap | null };
  onClose: () => void;
}) {
  const { env } = useScope();
  const [map, setMap] = useState<ColumnMap>(source.column_map ?? START);
  const [preview, setPreview] = useState<MappingPreview | null>(null);
  const update = useSave("ad_spend_sources.update", onClose);
  const ok = !!preview && !preview.blocking && !preview.error;
  return (
    <Sheet open onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="lg">
        <SheetHeader>
          <SheetTitle>{t("ads.mapping_of", { name: source.name })}</SheetTitle>
        </SheetHeader>
        <SheetBody>
          <ColumnMapEditor
            envId={env.id}
            kind={source.kind as NewKind | "upload"}
            value={map}
            onChange={setMap}
            source={source.id}
            onPreview={setPreview}
          />
        </SheetBody>
        <SheetFooter>
          <Button variant="outline" onClick={onClose}>
            {t("common.cancel")}
          </Button>
          <Button
            disabled={!ok}
            loading={update.isPending}
            onClick={() => update.mutate({ env_id: env.id, id: source.id, column_map: map })}
          >
            {t("common.save")}
          </Button>
        </SheetFooter>
      </SheetPopup>
    </Sheet>
  );
}
