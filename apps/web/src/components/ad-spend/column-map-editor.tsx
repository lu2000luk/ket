// The ad spend column-map editor (22 §9.6, §27): each ad_spend field maps to a column, a constant or (table
// sources) a SQL expression; every change re-runs `ad_spend_sources.test_mapping` against the file, sheet, newest
// object-store file or table and shows the normalized rows, per-field errors, date range and totals. `onPreview`
// hands the result to the source form, which blocks saving while `blocking` is true.
import { useEffect } from "react";
import { QueryError } from "@/components/states";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Badge } from "@/components/ui/badge";
import { Input } from "@/components/ui/input";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Spinner } from "@/components/ui/spinner";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import {
  type ColumnMap,
  DATE_FORMATS,
  FIELDS,
  type FieldMode,
  fieldLabel,
  isRequired,
  type MappingPreview,
  modeOf,
  modesFor,
  type SourceKind,
  setField,
  specValue,
} from "@/lib/ad-spend";
import { useOpQuery } from "@/lib/api";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { useDebounced } from "@/lib/use-debounced";

const MODE_LABEL: Record<FieldMode, MessageKey> = {
  column: "as.mode_column",
  const: "as.mode_const",
  expr: "as.mode_expr",
  none: "as.mode_none",
};

export interface ColumnMapEditorProps {
  envId: string;
  kind: SourceKind;
  value: ColumnMap;
  onChange: (map: ColumnMap) => void;
  /** A saved source (id or name) whose settings the preview starts from. */
  source?: string;
  /** What the preview reads when there is no saved source or to override it: content (base64), url, file, credentials, table. */
  input?: Record<string, unknown>;
  onPreview?: (preview: MappingPreview | null) => void;
}

export function ColumnMapEditor({
  envId,
  kind,
  value,
  onChange,
  source,
  input,
  onPreview,
}: ColumnMapEditorProps) {
  const map = useDebounced(value, 400);
  const req = {
    env_id: envId,
    column_map: map,
    ...(source ? { source } : { kind }),
    ...input,
  };
  const preview = useOpQuery<MappingPreview>("ad_spend_sources.test_mapping", req, {
    enabled: Boolean(source || input),
    retry: false,
  });

  useEffect(() => onPreview?.(preview.data ?? null), [preview.data, onPreview]);

  const modes = modesFor(kind);
  const errorsByField = new Map((preview.data?.errors ?? []).map((e) => [e.field, e]));

  return (
    <div className="flex flex-col gap-6">
      <Table>
        <TableHeader>
          <TableRow>
            <TableHead className="w-48">{t("as.field")}</TableHead>
            <TableHead className="w-56">{t("as.source")}</TableHead>
            <TableHead />
          </TableRow>
        </TableHeader>
        <TableBody>
          {FIELDS.map((f) => {
            const spec = value.fields?.[f];
            const mode = modeOf(spec);
            const err = errorsByField.get(f);
            return (
              <TableRow key={f} data-field={f}>
                <TableCell>
                  <span className="flex items-center gap-2">
                    {t(fieldLabel(f))}
                    {isRequired(f, value) && (
                      <Badge variant="outline" size="sm">
                        {t("as.required")}
                      </Badge>
                    )}
                  </span>
                </TableCell>
                <TableCell>
                  <SegmentedControl size="sm" aria-label={t(fieldLabel(f))}>
                    {modes.map((m) => (
                      <SegmentedControlItem
                        key={m}
                        aria-pressed={mode === m}
                        data-pressed={mode === m ? "" : undefined}
                        onClick={() =>
                          onChange(setField(value, f, m, m === mode ? specValue(spec) : ""))
                        }
                      >
                        {t(MODE_LABEL[m])}
                      </SegmentedControlItem>
                    ))}
                  </SegmentedControl>
                </TableCell>
                <TableCell>
                  {mode !== "none" && (
                    <Input
                      size="sm"
                      aria-label={`${t(fieldLabel(f))} ${t(MODE_LABEL[mode])}`}
                      aria-invalid={err ? true : undefined}
                      className={mode === "expr" ? "font-mono" : undefined}
                      value={specValue(spec)}
                      onChange={(e) => onChange(setField(value, f, mode, e.target.value))}
                    />
                  )}
                  {err && (
                    <p className="mt-1 text-destructive-foreground text-xs">
                      {t("as.error_line", {
                        count: formatNumber(err.count),
                        reason: err.samples[0]?.reason ?? "",
                      })}
                    </p>
                  )}
                </TableCell>
              </TableRow>
            );
          })}
        </TableBody>
      </Table>

      {kind !== "table" && (
        <div className="flex flex-wrap gap-6">
          <Options
            label={t("as.date_format")}
            options={DATE_FORMATS}
            current={value.date_format ?? "YYYY-MM-DD"}
            onPick={(v) => onChange({ ...value, date_format: v })}
          />
          <Options
            label={t("as.decimal")}
            options={[".", ","] as const}
            current={value.decimal ?? "."}
            onPick={(v) => onChange({ ...value, decimal: v })}
          />
        </div>
      )}

      <section aria-label={t("as.preview")} className="flex flex-col gap-3">
        <h3 className="flex items-center gap-2 font-medium text-sm">
          {t("as.preview")}
          {preview.isFetching && <Spinner className="size-3.5" />}
        </h3>
        {preview.error ? (
          <QueryError error={preview.error} className="" />
        ) : preview.data ? (
          <PreviewBody p={preview.data} />
        ) : null}
      </section>
    </div>
  );
}

function Options<T extends string>({
  label,
  options,
  current,
  onPick,
}: {
  label: string;
  options: readonly T[];
  current: string;
  onPick: (v: T) => void;
}) {
  return (
    <div className="flex flex-col gap-1.5">
      <span className="text-muted-foreground text-xs">{label}</span>
      <SegmentedControl size="sm" aria-label={label}>
        {options.map((o) => (
          <SegmentedControlItem
            key={o}
            aria-pressed={current === o}
            data-pressed={current === o ? "" : undefined}
            onClick={() => onPick(o)}
          >
            {o}
          </SegmentedControlItem>
        ))}
      </SegmentedControl>
    </div>
  );
}

function PreviewBody({ p }: { p: MappingPreview }) {
  return (
    <>
      {p.blocking && (
        <Alert variant="error">
          <AlertTitle>{t("as.blocking")}</AlertTitle>
          {p.error && <AlertDescription>{p.error}</AlertDescription>}
        </Alert>
      )}
      <p className="text-muted-foreground text-sm tabular-nums">
        {t("as.rows_summary", {
          read: formatNumber(p.rows_read),
          valid: formatNumber(p.valid),
          rejected: formatNumber(p.rejected),
        })}
        {p.date_range && ` · ${t("as.date_range", p.date_range)}`}
        {p.file && ` · ${t("as.file", { file: p.file })}`}
      </p>
      {p.totals.length > 0 && (
        <div className="flex flex-wrap gap-2">
          {p.totals.map((x) => (
            <Badge key={x.currency} variant="secondary" className="tabular-nums">
              {x.currency} {formatNumber(x.spend)}
            </Badge>
          ))}
        </div>
      )}
      {p.errors.length > 0 && (
        <ul aria-label={t("as.errors")} className="flex flex-col gap-1 text-sm">
          {p.errors.map((e) => (
            <li key={e.field} className="flex flex-wrap gap-x-2">
              <span className="font-medium">{t(fieldLabel(e.field))}</span>
              <span className="text-muted-foreground">
                {t("as.error_line", {
                  count: formatNumber(e.count),
                  reason: e.samples[0]?.reason ?? "",
                })}
                {e.samples[0]?.line != null && ` (${t("as.line", { line: e.samples[0].line })})`}
              </span>
            </li>
          ))}
        </ul>
      )}
      {p.rows.length === 0 ? (
        <p className="text-muted-foreground text-sm">{t("as.no_rows")}</p>
      ) : (
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead>{t("as.col_date")}</TableHead>
              <TableHead>{t("as.col_campaign")}</TableHead>
              <TableHead className="text-right">{t("as.col_spend")}</TableHead>
              <TableHead>{t("as.col_currency")}</TableHead>
              <TableHead className="text-right">{t("as.col_impressions")}</TableHead>
              <TableHead className="text-right">{t("as.col_clicks")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {p.rows.map((r, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: preview rows have no id and never reorder
              <TableRow key={i}>
                <TableCell className="tabular-nums">{r.date}</TableCell>
                <TableCell className="max-w-64 truncate">
                  {r.campaign_name || r.campaign_id}
                </TableCell>
                <TableCell className="text-right tabular-nums">
                  {formatNumber(Number(r.spend))}
                </TableCell>
                <TableCell>{r.currency}</TableCell>
                <TableCell className="text-right tabular-nums">
                  {formatNumber(Number(r.impressions ?? 0))}
                </TableCell>
                <TableCell className="text-right tabular-nums">
                  {formatNumber(Number(r.clicks ?? 0))}
                </TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      )}
    </>
  );
}
