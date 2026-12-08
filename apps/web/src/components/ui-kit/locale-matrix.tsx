// The locale matrix (19 §13.5): keys × locales of an item's `strings/<locale>.json`, missing cells marked, inline
// edit, placeholders checked against the default locale, RTL locales shown right to left, and AI translation of the
// missing strings (owner feedback on #380): a wand per locale (every missing key) and per key (every locale that
// lacks it), through `ui_kit.translate`. Drafts land in the cells as unsaved edits to review before Save.
import { Plus, TriangleAlert } from "lucide-react";
import { type FormEvent, useEffect, useMemo, useState } from "react";
import { GenerateWand } from "@/components/generate-wand";
import { useScope } from "@/components/scripts/parts";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { Tip } from "@/components/ui/tooltip";
import { useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import {
  type Files,
  isRtl,
  localeTable,
  manifestOf,
  missingKeys,
  placeholderIssue,
  stringsFile,
} from "@/lib/ui-kit";
import { cn } from "@/lib/utils";

interface TranslateOut {
  translations: Record<string, string>;
  rejected: { key: string; reason: string }[];
}

const LOCALE = /^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$/;
const KEY = /^[A-Za-z0-9_.-]{1,100}$/;

export function LocaleMatrix({
  files,
  item,
  onChange,
  onPreview,
  readOnly,
}: {
  files: Files;
  /** the item's path (the translate Op reads the manifest's default locale from the strings given) */
  item: string;
  onChange: (next: Files) => void;
  /** show this locale in the preview */
  onPreview?: (locale: string) => void;
  readOnly?: boolean;
}) {
  const { env } = useScope();
  const api = useApi();
  const table = useMemo(() => localeTable(files), [files]);
  const manifest = manifestOf(files);
  const [drafts, setDrafts] = useState<Set<string>>(new Set());
  const def = table.default;

  const write = (locale: string, values: Record<string, string>, base: Files = files) => ({
    ...base,
    [`strings/${locale}.json`]: stringsFile(values),
  });
  const setCell = (locale: string, key: string, v: string) => {
    onChange(write(locale, { ...table.values[locale], [key]: v }));
    setDrafts((d) => {
      const n = new Set(d);
      n.delete(`${locale}\u0000${key}`);
      return n;
    });
  };

  async function translate(locales: string[], keys: string[] | null, instruction: string) {
    let next = files;
    const drafted: string[] = [];
    const rejected: string[] = [];
    for (const locale of locales) {
      const want = keys ?? missingKeys(table, locale);
      if (!want.length) continue;
      const out = await api.op<TranslateOut>("ui_kit.translate", {
        env_id: env.id,
        item,
        locale,
        source_locale: def,
        keys: want,
        strings: { source: table.values[def] ?? {}, target: table.values[locale] ?? {} },
        ...(instruction ? { instruction } : {}),
      });
      next = write(locale, { ...localeTable(next).values[locale], ...out.translations }, next);
      for (const k of Object.keys(out.translations)) drafted.push(`${locale}\u0000${k}`);
      for (const r of out.rejected) rejected.push(`${locale}: ${r.key}`);
    }
    onChange(next);
    setDrafts((d) => new Set([...d, ...drafted]));
    if (rejected.length) toast.error(rejected.join(", "), t("uikit.translate_rejected"));
  }

  const [newLocale, setNewLocale] = useState("");
  const [newKey, setNewKey] = useState("");
  const addLocale = (e: FormEvent) => {
    e.preventDefault();
    const l = newLocale.trim();
    if (!LOCALE.test(l) || table.locales.includes(l)) return;
    onChange(write(l, {}));
    setNewLocale("");
  };
  const addKey = (e: FormEvent) => {
    e.preventDefault();
    const k = newKey.trim();
    if (!KEY.test(k) || table.keys.includes(k)) return;
    onChange(write(def, { ...table.values[def], [k]: "" }));
    setNewKey("");
  };
  const others = table.locales.filter((l) => l !== def);
  // a fade on the right edge while more locale columns sit off screen
  const [scroller, setScroller] = useState<HTMLDivElement | null>(null);
  const [more, setMore] = useState(false);
  const measure = () =>
    scroller && setMore(scroller.scrollLeft + scroller.clientWidth < scroller.scrollWidth - 1);
  // biome-ignore lint/correctness/useExhaustiveDependencies: re-measure when columns change
  useEffect(() => {
    if (!scroller) return;
    measure();
    if (typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver(() => measure());
    ro.observe(scroller);
    return () => ro.disconnect();
  }, [scroller, table.locales.length]);

  return (
    <div className="flex min-w-0 flex-col gap-3">
      <div className="relative min-w-0">
        <div
          ref={setScroller}
          onScroll={measure}
          className="relative w-full overflow-x-auto rounded-xl border"
        >
          <table
            className="w-full min-w-max border-collapse text-body"
            aria-label={t("uikit.locales")}
          >
            <thead>
              <tr className="h-8 bg-muted text-micro text-muted-foreground">
                <th
                  scope="col"
                  className="sticky left-0 z-10 w-56 bg-muted px-4 text-start font-medium"
                >
                  {t("uikit.key")}
                </th>
                {table.locales.map((l) => {
                  const missing = l === def ? 0 : missingKeys(table, l).length;
                  return (
                    <th key={l} scope="col" className="min-w-56 px-3 text-start font-medium">
                      <span className="flex items-center gap-1.5">
                        <button
                          type="button"
                          className="font-mono hover:text-foreground"
                          onClick={() => onPreview?.(l)}
                          aria-label={t("uikit.preview_locale", { locale: l })}
                        >
                          {l}
                        </button>
                        {l === def && <Badge variant="outline">{t("uikit.default_locale")}</Badge>}
                        {isRtl(l, manifest) && <Badge variant="outline">RTL</Badge>}
                        {missing > 0 && (
                          <span
                            className="text-destructive-foreground tabular-nums"
                            data-testid={`missing-${l}`}
                          >
                            {t("uikit.missing_n", { n: missing })}
                          </span>
                        )}
                        {missing > 0 && !readOnly && (
                          <span className="ms-auto">
                            <GenerateWand
                              label={t("uikit.translate_locale", { locale: l })}
                              tooltip={t("uikit.translate_locale", { locale: l })}
                              onGenerate={(i) => translate([l], null, i)}
                            />
                          </span>
                        )}
                      </span>
                    </th>
                  );
                })}
              </tr>
            </thead>
            <tbody>
              {table.keys.map((k) => {
                const lacking = others.filter((l) => !(table.values[l]?.[k] ?? ""));
                const src = table.values[def]?.[k] ?? "";
                return (
                  <tr key={k} className="border-t">
                    <th
                      scope="row"
                      className="sticky left-0 z-10 bg-background px-4 py-1 text-start font-normal"
                    >
                      <span className="flex items-center gap-1">
                        <span className="min-w-0 flex-1 truncate font-mono text-meta" title={k}>
                          {k}
                        </span>
                        {lacking.length > 0 && src && !readOnly && (
                          <GenerateWand
                            label={t("uikit.translate_key", { key: k })}
                            tooltip={t("uikit.translate_key", { key: k })}
                            onGenerate={(i) => translate(lacking, [k], i)}
                          />
                        )}
                      </span>
                    </th>
                    {table.locales.map((l) => {
                      const v = table.values[l]?.[k] ?? "";
                      const missing = !v && l !== def;
                      const issue = l !== def && v ? placeholderIssue(src, v) : null;
                      const draft = drafts.has(`${l}\u0000${k}`);
                      return (
                        <td key={l} className="px-2 py-1 align-middle">
                          <span className="flex items-center gap-1">
                            {/* a translation wraps and grows instead of scrolling out of sight */}
                            <Textarea
                              size="sm"
                              rows={1}
                              dir={isRtl(l, manifest) ? "rtl" : "ltr"}
                              value={v}
                              readOnly={readOnly}
                              placeholder={missing ? src : undefined}
                              aria-label={t("uikit.cell", { key: k, locale: l })}
                              aria-invalid={missing || !!issue || undefined}
                              data-draft={draft || undefined}
                              className={cn(
                                // a fixed width: the column never grows with its longest string
                                "w-64 *:resize-none",
                                missing && "bg-destructive/4",
                                draft && "ring-1 ring-brand/40",
                              )}
                              onChange={(e) => setCell(l, k, e.target.value)}
                            />
                            {issue && (
                              <Tip
                                label={t(
                                  issue === "unbalanced" ? "uikit.braces" : "uikit.placeholders",
                                )}
                              >
                                <TriangleAlert
                                  aria-label={t(
                                    issue === "unbalanced" ? "uikit.braces" : "uikit.placeholders",
                                  )}
                                  className="size-3.5 shrink-0 text-warning-foreground"
                                />
                              </Tip>
                            )}
                          </span>
                        </td>
                      );
                    })}
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
        {more && (
          <div
            aria-hidden
            data-testid="locale-scroll-cue"
            className="pointer-events-none absolute inset-y-px end-px w-10 rounded-e-xl bg-gradient-to-l from-background to-transparent"
          />
        )}
      </div>
      {!readOnly && (
        <div className="flex flex-wrap gap-2">
          <form onSubmit={addKey} className="flex gap-2">
            <Input
              size="sm"
              className="w-44 font-mono"
              value={newKey}
              placeholder="button.next"
              aria-label={t("uikit.new_key")}
              onChange={(e) => setNewKey(e.target.value)}
            />
            <Button type="submit" size="sm" variant="outline" disabled={!KEY.test(newKey.trim())}>
              <Plus aria-hidden />
              {t("uikit.add_key")}
            </Button>
          </form>
          <form onSubmit={addLocale} className="flex gap-2">
            <Input
              size="sm"
              className="w-24 font-mono"
              value={newLocale}
              placeholder="de"
              aria-label={t("uikit.new_locale")}
              onChange={(e) => setNewLocale(e.target.value)}
            />
            <Button
              type="submit"
              size="sm"
              variant="outline"
              disabled={!LOCALE.test(newLocale.trim())}
            >
              <Plus aria-hidden />
              {t("uikit.add_locale")}
            </Button>
          </form>
        </div>
      )}
    </div>
  );
}
