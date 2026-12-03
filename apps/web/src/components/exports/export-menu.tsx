// The insight Export menu and options dialog (15 §6.10): a header action on the insight page, builder and SQL
// insight, the same items as a submenu in a tile's menu. Download CSV / XLSX / PNG / PDF, Copy image, Export
// options… (the `export` action's key). The dialog remembers its choices in `ket:export`.
import {
  Copy,
  Download,
  FileImage,
  FileSpreadsheet,
  FileText,
  FileType,
  type LucideIcon,
  Settings2,
} from "lucide-react";
import { type ReactNode, useCallback, useEffect, useId, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Menu,
  MenuItem,
  MenuPopup,
  MenuSeparator,
  MenuShortcut,
  MenuSub,
  MenuSubPopup,
  MenuSubTrigger,
  MenuTrigger,
} from "@/components/ui/menu";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { ariaKeys, shortcutText } from "@/lib/actions";
import { useApi } from "@/lib/api";
import {
  canCopyImage,
  copyImage,
  type ExportFormat,
  type ExportPrefs,
  type ExportTarget,
  FORMATS,
  fitScale,
  fromScreen,
  loadPrefs,
  runExport,
  SIZES,
  type SizePreset,
  savePrefs,
  sizeOf,
} from "@/lib/exports";
import { type MessageKey, t } from "@/lib/i18n";
import { toast } from "@/lib/toast";

const ICON: Record<ExportFormat, LucideIcon> = {
  csv: FileText,
  xlsx: FileSpreadsheet,
  png: FileImage,
  pdf: FileType,
};

/** The export actions of one target, plus its options dialog (render `dialog` outside any menu). */
export function useExport(target: ExportTarget | null) {
  const api = useApi();
  const [open, setOpen] = useState(false);
  const options = useCallback(() => setOpen(true), []);
  const run = (format: ExportFormat, prefs = loadPrefs()) => {
    if (target)
      runExport(api, target, prefs, format).catch((e) => toast.error(e, t("export.failed")));
  };
  const copy = () => {
    if (target)
      copyImage(api, target, loadPrefs()).then(
        () => toast.success(t("export.copied")),
        (e) => toast.error(e, t("export.failed")),
      );
  };
  const dialog = target && (
    <ExportDialog
      open={open}
      target={target}
      onClose={() => setOpen(false)}
      onExport={(p) => run(p.format, p)}
    />
  );
  return { run, copy, options, dialog, ready: !!target };
}

export type ExportActions = ReturnType<typeof useExport>;

function ExportItems({ exp, shortcut }: { exp: ExportActions; shortcut?: boolean }) {
  return (
    <>
      {FORMATS.map((f) => {
        const Icon = ICON[f];
        return (
          <MenuItem key={f} onClick={() => exp.run(f)}>
            <Icon aria-hidden />
            {t(`export.${f}` as MessageKey)}
          </MenuItem>
        );
      })}
      <MenuSeparator />
      {canCopyImage() && (
        <MenuItem onClick={exp.copy}>
          <Copy aria-hidden />
          {t("export.copy_image")}
        </MenuItem>
      )}
      <MenuItem onClick={exp.options}>
        <Settings2 aria-hidden />
        {t("export.options_ellipsis")}
        {shortcut && <MenuShortcut>{shortcutText("export")}</MenuShortcut>}
      </MenuItem>
    </>
  );
}

const typing = (el: EventTarget | null) =>
  el instanceof HTMLElement &&
  (el.isContentEditable || ["INPUT", "TEXTAREA", "SELECT"].includes(el.tagName));

/** The page header's Export action (one per page: it binds the `export` key to the options dialog). */
export function ExportMenu({
  target,
  size = "sm",
}: {
  target: ExportTarget | null;
  size?: "sm" | "default";
}) {
  const exp = useExport(target);
  const { options, ready } = exp;
  useEffect(() => {
    if (!ready) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key.toLowerCase() !== "e" || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
      if (e.defaultPrevented || typing(e.target) || document.querySelector("[role=dialog]")) return;
      e.preventDefault();
      options();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [ready, options]);
  return (
    <>
      <Menu>
        <MenuTrigger
          disabled={!ready}
          render={<Button variant="outline" size={size} aria-keyshortcuts={ariaKeys("export")} />}
        >
          <Download aria-hidden />
          {t("export.action")}
        </MenuTrigger>
        <MenuPopup align="end">
          <ExportItems exp={exp} shortcut />
        </MenuPopup>
      </Menu>
      {exp.dialog}
    </>
  );
}

/** The same items as a submenu (a tile's menu); the caller renders `exp.dialog` outside its menu. */
export function ExportSubmenu({ exp }: { exp: ExportActions }) {
  return (
    <MenuSub>
      <MenuSubTrigger>
        <Download aria-hidden />
        {t("export.action")}
      </MenuSubTrigger>
      <MenuSubPopup>
        <ExportItems exp={exp} />
      </MenuSubPopup>
    </MenuSub>
  );
}

function Choice<T extends string | number>({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: T;
  options: { value: T; label: string }[];
  onChange: (v: T) => void;
}) {
  const id = useId();
  return (
    <div className="flex flex-col gap-1.5">
      <span id={id} className="font-medium text-muted-foreground text-sm">
        {label}
      </span>
      <SegmentedControl role="group" aria-labelledby={id}>
        {options.map((o) => (
          <SegmentedControlItem
            key={String(o.value)}
            aria-pressed={o.value === value}
            data-pressed={o.value === value ? "" : undefined}
            onClick={() => onChange(o.value)}
          >
            {o.label}
          </SegmentedControlItem>
        ))}
      </SegmentedControl>
    </div>
  );
}

function Labelled({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="flex flex-col gap-1.5">
      <span className="font-medium text-muted-foreground text-sm">{label}</span>
      {children}
    </div>
  );
}

const PAPER = { a4: [210, 297], letter: [216, 279] } as const;

export function ExportDialog({
  open,
  target,
  onClose,
  onExport,
}: {
  open: boolean;
  target: ExportTarget;
  onClose: () => void;
  onExport: (p: ExportPrefs) => void;
}) {
  const [p, setP] = useState<ExportPrefs>(loadPrefs);
  const [thumb, setThumb] = useState<string | null>(null);
  const set = (patch: Partial<ExportPrefs>) => setP((cur) => ({ ...cur, ...patch }));
  const chart = target.chart;
  // the target is rebuilt on every render of its page; the picture is taken once per open
  const chartNow = useRef(chart);
  chartNow.current = chart;

  // fresh choices on every open, and one picture of the chart for the thumbnail
  useEffect(() => {
    if (!open) return;
    setP(loadPrefs());
    const el = chartNow.current?.();
    if (!el) return;
    let url: string | null = null;
    let live = true;
    import("@ket/ui/feedback")
      .then((m) => m.captureElement(el))
      .then((b) => {
        if (!live) return;
        url = URL.createObjectURL(b);
        setThumb(url);
      })
      .catch(() => {});
    return () => {
      live = false;
      if (url) URL.revokeObjectURL(url);
      setThumb(null);
    };
  }, [open]);

  const visual = p.format === "png" || p.format === "pdf";
  const sheet = p.format === "xlsx" || p.format === "pdf";
  const [w, h] = sizeOf(p, chart?.());
  const sizes = (Object.keys(SIZES) as SizePreset[]).filter((s) => s !== "shown" || !!chart?.());
  const size = sizes.includes(p.size) ? p.size : "document";
  const sizeLabel = (s: SizePreset) => {
    const d = SIZES[s];
    return d
      ? `${t(`export.size.${s}` as MessageKey)} · ${t("export.px", { w: d[0], h: d[1] })}`
      : t(`export.size.${s}` as MessageKey);
  };
  const paper = PAPER[p.paper];
  const aspect =
    p.format === "png"
      ? `${w} / ${h}`
      : p.format === "pdf"
        ? p.orientation === "portrait"
          ? `${paper[0]} / ${paper[1]}`
          : `${paper[1]} / ${paper[0]}`
        : "4 / 3";
  const caption =
    p.format === "png"
      ? `${t("export.px", { w: Math.floor(w * fitScale(w, h, p.scale)), h: Math.floor(h * fitScale(w, h, p.scale)) })}${
          fitScale(w, h, p.scale) < p.scale ? ` · ${t("export.reduced")}` : ""
        }${fromScreen(target, { ...p, size }) ? ` · ${t("export.as_shown")}` : ""}`
      : p.format === "pdf"
        ? `${t(`export.paper.${p.paper}` as MessageKey)} · ${t(`export.${p.orientation}` as MessageKey)}`
        : t(`export.shape.${p.shape}` as MessageKey);

  return (
    <Dialog open={open} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup size="lg">
        <form
          onSubmit={(e) => {
            e.preventDefault();
            const next = { ...p, size };
            savePrefs(next);
            onClose();
            onExport(next);
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("export.options")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="grid gap-6 sm:grid-cols-[minmax(0,1fr)_14rem]">
            <div className="flex min-w-0 flex-col gap-4">
              <Choice
                label={t("export.format")}
                value={p.format}
                options={FORMATS.map((f) => ({ value: f, label: f.toUpperCase() }))}
                onChange={(format) => set({ format })}
              />
              {visual && (
                <Choice
                  label={t("export.theme")}
                  value={p.theme}
                  options={(["current", "light", "dark"] as const).map((v) => ({
                    value: v,
                    label: t(`export.theme.${v}`),
                  }))}
                  onChange={(theme) => set({ theme })}
                />
              )}
              {p.format === "png" && (
                <>
                  <Choice
                    label={t("export.scale")}
                    value={p.scale}
                    options={([1, 2, 3] as const).map((v) => ({ value: v, label: `${v}×` }))}
                    onChange={(scale) => set({ scale })}
                  />
                  <Labelled label={t("export.size")}>
                    <Select
                      items={sizes.map((s) => ({ value: s, label: sizeLabel(s) }))}
                      value={size}
                      onValueChange={(v) => set({ size: v as SizePreset })}
                    >
                      <SelectTrigger aria-label={t("export.size")} className="w-full">
                        <SelectValue />
                      </SelectTrigger>
                      <SelectPopup>
                        {sizes.map((s) => (
                          <SelectItem key={s} value={s}>
                            {sizeLabel(s)}
                          </SelectItem>
                        ))}
                      </SelectPopup>
                    </Select>
                  </Labelled>
                  {size === "custom" && (
                    <div className="grid grid-cols-2 gap-3">
                      {(["width", "height"] as const).map((k) => (
                        <Label key={k} className="flex flex-col items-start gap-1.5">
                          {t(`export.${k}`)}
                          <Input
                            type="number"
                            min={16}
                            max={4096}
                            value={p[k]}
                            onChange={(e) => set({ [k]: Number(e.target.value) })}
                          />
                        </Label>
                      ))}
                    </div>
                  )}
                </>
              )}
              {sheet && (
                <fieldset className="flex flex-col gap-1.5">
                  <legend className="mb-1.5 font-medium text-muted-foreground text-sm">
                    {t("export.include")}
                  </legend>
                  <div className="flex flex-wrap gap-x-5 gap-y-2">
                    {(["table", "chart", "metadata"] as const).map((k) => (
                      <Label key={k} className="flex items-center gap-2 font-normal">
                        <Checkbox checked={p[k]} onCheckedChange={(v) => set({ [k]: !!v })} />
                        {t(`export.include.${k}`)}
                      </Label>
                    ))}
                  </div>
                </fieldset>
              )}
              {(p.format === "csv" || p.format === "xlsx") && (
                <Choice
                  label={t("export.shape")}
                  value={p.shape}
                  options={(["wide", "long"] as const).map((v) => ({
                    value: v,
                    label: t(`export.shape.${v}`),
                  }))}
                  onChange={(shape) => set({ shape })}
                />
              )}
              {p.format === "pdf" && (
                <div className="flex flex-wrap gap-4">
                  <Choice
                    label={t("export.paper")}
                    value={p.paper}
                    options={(["a4", "letter"] as const).map((v) => ({
                      value: v,
                      label: t(`export.paper.${v}`),
                    }))}
                    onChange={(paper) => set({ paper })}
                  />
                  <Choice
                    label={t("export.orientation")}
                    value={p.orientation}
                    options={(["portrait", "landscape"] as const).map((v) => ({
                      value: v,
                      label: t(`export.${v}`),
                    }))}
                    onChange={(orientation) => set({ orientation })}
                  />
                </div>
              )}
            </div>
            <figure className="flex min-w-0 flex-col gap-2">
              <div
                className="flex max-h-64 w-full flex-col gap-2 overflow-hidden rounded-lg border bg-background p-2"
                style={{ aspectRatio: aspect }}
                data-testid="export-thumbnail"
              >
                {p.format === "pdf" && <div className="h-2 w-1/2 shrink-0 rounded-sm bg-muted" />}
                {(p.format === "png" || (sheet && p.chart)) &&
                  (thumb ? (
                    <img
                      src={thumb}
                      alt=""
                      className="min-h-0 w-full flex-1 object-contain object-top"
                    />
                  ) : (
                    <div className="min-h-0 w-full flex-1 rounded-sm bg-muted" />
                  ))}
                {(p.format === "csv" || (sheet && p.table)) && (
                  <div className="flex shrink-0 flex-col gap-1">
                    {[0, 1, 2, 3, 4].map((i) => (
                      <div
                        key={i}
                        className={
                          i === 0
                            ? "h-2 rounded-sm bg-muted-foreground/40"
                            : "h-2 rounded-sm bg-muted"
                        }
                      />
                    ))}
                  </div>
                )}
              </div>
              <figcaption className="text-meta text-muted-foreground tabular-nums">
                {caption}
              </figcaption>
            </figure>
          </DialogPanel>
          <DialogFooter>
            <Button variant="outline" onClick={onClose}>
              {t("common.cancel")}
            </Button>
            <Button type="submit">
              <Download aria-hidden />
              {t("export.submit")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
