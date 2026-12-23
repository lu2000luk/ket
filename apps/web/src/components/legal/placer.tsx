// The field placer (22 §14.5): signature, initials, date and text boxes on the pages of an uploaded PDF. A box is put
// down with a button, then dragged, pulled at its corner, moved with the arrow keys, or set by numbers, so nothing here
// needs a drag (WCAG 2.5.7). Behind the boxes, Chromium's own PDF viewer draws the page, alone in its file so that its
// place in the frame is known; elsewhere the boxes stand on a blank page of the real size, and the page with the boxes
// drawn into it is one click away.
import {
  CalendarDays,
  ChevronLeft,
  ChevronRight,
  CopyPlus,
  PenLine,
  Signature,
  Trash2,
  Type,
  Wand2,
} from "lucide-react";
import {
  type CSSProperties,
  type KeyboardEvent,
  type PointerEvent,
  type ReactNode,
  useEffect,
  useRef,
  useState,
} from "react";
import { Choice } from "@/components/data/parts";
import { Panel } from "@/components/page";
import { type ActionList, ActionMenu, ContextMenu } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Switch } from "@/components/ui/switch";
import { t } from "@/lib/i18n";
import { FIELD_KINDS, type FieldKind, fromBase64, lg, type PlacedField } from "@/lib/legal";
import {
  type Box,
  freePlace,
  inside,
  moved,
  nudged,
  type PageSize,
  placed,
  resized,
  signatureBlocks,
} from "@/lib/legal-placer";
import { toast } from "@/lib/toast";
import { cn, popIn } from "@/lib/utils";

const KIND_ICON = {
  signature: PenLine,
  initials: Signature,
  date_signed: CalendarDays,
  text: Type,
} satisfies Record<FieldKind, unknown>;

/** One hue per signer, the same on their row and on their boxes. */
export const HUES = [250, 150, 40, 320, 200, 90, 20, 280];
export const hue = (i: number) => `oklch(0.6 0.17 ${HUES[i % HUES.length]})`;

export interface PlacerSigner {
  id: string;
  name: string;
  /** signs without being asked (no text to fill), or only gets a copy (no boxes at all) */
  auto?: boolean;
}

/** The sizes of the pages as they are seen, read from the file itself. */
export function usePages(data: string | null | undefined): {
  pages: PageSize[] | null;
  failed: boolean;
} {
  const [state, setState] = useState<{ pages: PageSize[] | null; failed: boolean }>({
    pages: null,
    failed: false,
  });
  useEffect(() => {
    if (!data) return;
    let gone = false;
    (async () => {
      const { Pdf } = await import("@ket/pdf");
      const pages = (await (await Pdf.open(fromBase64(data))).pages()).map(
        ({ box: [, , w, h], rotate }) => (rotate % 180 === 0 ? { w, h } : { w: h, h: w }),
      );
      if (!gone) setState({ pages, failed: false });
    })().catch(() => !gone && setState({ pages: null, failed: true }));
    return () => {
      gone = true;
    };
  }, [data]);
  return state;
}

/** Chromium's viewer is the only one that hides its toolbar and fits the page when asked to. */
const drawsPages = () => navigator.pdfViewerEnabled && /Chrome\//.test(navigator.userAgent);

/** The address of one page of `data` as a file of its own, with `boxes` drawn on it. */
function usePageUrl(data: string | null | undefined, page: number, boxes: Box[]) {
  const [url, setUrl] = useState<string>();
  const drawn = JSON.stringify(boxes);
  useEffect(() => {
    if (!data) return;
    let gone = false;
    let next = "";
    (async () => {
      const { onePage } = await import("@ket/pdf");
      const file = await onePage(fromBase64(data), page, JSON.parse(drawn));
      if (gone) return;
      next = URL.createObjectURL(new Blob([file as BlobPart], { type: "application/pdf" }));
      setUrl(next);
    })().catch(() => {}); // the caller already says that the file cannot be read (usePages)
    return () => {
      gone = true;
      setUrl(undefined);
      if (next) URL.revokeObjectURL(next);
    };
  }, [data, page, drawn]);
  return url;
}

export function FieldPlacer({
  data,
  pages,
  signers,
  fields,
  onChange,
  signer,
  onSigner,
}: {
  /** the PDF, base64 */
  data: string | null | undefined;
  pages: PageSize[];
  signers: PlacerSigner[];
  fields: PlacedField[];
  onChange: (f: PlacedField[]) => void;
  /** who the next box is for */
  signer: string;
  onSigner: (id: string) => void;
}) {
  const [page, setPage] = useState(() => fields[0]?.page ?? pages.length);
  const [chosen, setChosen] = useState<number | null>(null);
  const [said, setSaid] = useState("");
  const url = usePageUrl(data, page, drawsPages() ? [] : fields.filter((f) => f.page === page));
  const size = pages[page - 1] ?? { w: 595, h: 842 };
  const at = (id: string | undefined) => signers.findIndex((s) => s.id === id);
  const current = signers.find((s) => s.id === signer) ?? signers[0];
  const picked = chosen === null ? undefined : fields[chosen];
  const patch = (i: number, p: Partial<PlacedField>) =>
    onChange(fields.map((f, n) => (n === i ? { ...f, ...p } : f)));
  const add = (kind: FieldKind) => {
    if (!current) return;
    const taken = fields.filter((f) => f.page === page);
    onChange([
      ...fields,
      {
        signer: current.id,
        kind,
        page,
        required: true,
        ...(kind === "text" && { label: t("lge.text_label") }),
        ...freePlace(kind, taken, size),
      },
    ]);
    setChosen(fields.length);
    setSaid(t("lge.added", { kind: lg("kind", kind), name: current.name, page }));
  };
  // the undo of a toast adds to the boxes there are then
  const latest = useRef(fields);
  latest.current = fields;
  const remove = (i: number) => {
    const gone = fields[i];
    onChange(fields.filter((_, n) => n !== i));
    setChosen(null);
    toast.undo(t("lge.removed"), () => onChange([...latest.current, gone]));
  };
  const copy = (i: number) => {
    const f = fields[i];
    onChange([...fields, { ...f, ...moved(f, 12, 12, size) }]);
    setChosen(fields.length);
  };
  const go = (n: number) => {
    setPage(n);
    setChosen(null);
  };
  const without = signers.filter(
    (s) => !fields.some((f) => f.signer === s.id && f.kind === "signature"),
  );
  const count = fields.filter((f) => f.page !== page).length;
  return (
    <div className="flex min-w-0 flex-col gap-3">
      <div className="flex min-h-8 flex-wrap items-center gap-2">
        {signers.length > 1 && (
          <Choice
            label={t("lge.for")}
            value={current?.id ?? ""}
            options={signers.map((s, i) => ({
              value: s.id,
              label: s.name,
              icon: <Dot i={i} />,
            }))}
            onChange={onSigner}
          />
        )}
        {FIELD_KINDS.map((kind) => (
          <Button
            key={kind}
            type="button"
            size="sm"
            variant="outline"
            disabled={!current || (kind === "text" && current.auto)}
            onClick={() => add(kind)}
          >
            {lg("kind", kind)}
          </Button>
        ))}
        <Button
          type="button"
          size="sm"
          variant="outline"
          disabled={without.length === 0}
          onClick={() => {
            const last = pages.length;
            onChange(
              signatureBlocks(
                without.map((s) => s.id),
                fields,
                last,
                pages[last - 1],
              ),
            );
            go(last);
            setSaid(t("lge.blocks_added", { n: without.length }));
          }}
        >
          <Wand2 aria-hidden />
          {t("lge.blocks")}
        </Button>
        <div className="ms-auto flex items-center gap-1">
          <Button
            type="button"
            size="icon-sm"
            variant="ghost"
            aria-label={t("lge.prev_page")}
            disabled={page <= 1}
            onClick={() => go(page - 1)}
          >
            <ChevronLeft aria-hidden />
          </Button>
          <span className="min-w-20 text-center text-body tabular-nums">
            {t("lge.page_of", { n: page, total: pages.length })}
          </span>
          <Button
            type="button"
            size="icon-sm"
            variant="ghost"
            aria-label={t("lge.next_page")}
            disabled={page >= pages.length}
            onClick={() => go(page + 1)}
          >
            <ChevronRight aria-hidden />
          </Button>
        </div>
      </div>
      <span role="status" className="sr-only">
        {said}
      </span>
      {!drawsPages() && (
        <Alert variant="info">
          <AlertDescription>
            <span>
              {t("lge.no_viewer")}{" "}
              <a href={url} target="_blank" rel="noreferrer" className="underline">
                {t("lge.check_page")}
              </a>
            </span>
          </AlertDescription>
        </Alert>
      )}
      <div className="rounded-xl border bg-muted p-3 sm:p-6">
        <PageCanvas
          key={page}
          src={url && drawsPages() ? `${url}#toolbar=0&navpanes=0&view=Fit` : undefined}
          size={size}
          onClear={() => setChosen(null)}
        >
          {(scale) =>
            fields.map((f, i) =>
              f.page !== page ? null : (
                <FieldBox
                  // positional: boxes have no other name before they are saved
                  // biome-ignore lint/suspicious/noArrayIndexKey: see above
                  key={i}
                  field={f}
                  color={hue(Math.max(0, at(f.signer)))}
                  who={signers[at(f.signer)]?.name ?? "—"}
                  size={size}
                  scale={scale}
                  chosen={chosen === i}
                  onChoose={() => setChosen(i)}
                  onBox={(b) => patch(i, b)}
                  onRemove={() => remove(i)}
                  actions={[
                    ...signers
                      .filter((s) => s.id !== f.signer && !(f.kind === "text" && s.auto))
                      .slice(0, 6)
                      .map((s) => ({
                        id: `to-${s.id}`,
                        label: t("lge.give_to", { name: s.name }),
                        onSelect: () => patch(i, { signer: s.id }),
                      })),
                    {
                      id: "copy",
                      label: t("lge.copy_field"),
                      icon: <CopyPlus aria-hidden />,
                      onSelect: () => copy(i),
                    },
                    {
                      id: "remove",
                      label: t("lge.remove_field"),
                      icon: <Trash2 aria-hidden />,
                      destructive: true,
                      confirm: "undo",
                      onSelect: () => remove(i),
                    },
                  ]}
                />
              ),
            )
          }
        </PageCanvas>
      </div>
      {/* always there, so choosing a box does not push the page */}
      <Panel className="min-h-19 p-3">
        {picked && chosen !== null ? (
          <Inspector
            key={chosen}
            field={picked}
            size={size}
            signers={signers}
            onChange={(p) => patch(chosen, p)}
            onRemove={() => remove(chosen)}
          />
        ) : (
          <p className="flex h-13 items-center text-body text-muted-foreground">
            {without.length > 0
              ? t("lge.needs_signature", { names: without.map((s) => s.name).join(", ") })
              : count > 0
                ? t("lge.other_pages", { n: count })
                : t("lge.pick_field")}
          </p>
        )}
      </Panel>
    </div>
  );
}

export const Dot = ({ i, className }: { i: number; className?: string }) => (
  <span
    aria-hidden
    className={cn("inline-block size-2.5 shrink-0 rounded-full", className)}
    style={{ background: hue(i) }}
  />
);

/** The viewer leaves 5, 3, 5 and 7 px at 100% around a page: a frame larger by that puts the page on the canvas. */
function around({ w, h }: PageSize): CSSProperties {
  const part = (px: number, pt: number) => `${(px / (pt / 0.75)) * 100}%`;
  return {
    left: `-${part(5, w)}`,
    top: `-${part(3, h)}`,
    width: `calc(100% + ${part(10, w)})`,
    height: `calc(100% + ${part(10, h)})`,
  };
}

function PageCanvas({
  src,
  size,
  onClear,
  children,
}: {
  src: string | undefined;
  size: PageSize;
  onClear: () => void;
  children: (scale: () => number) => ReactNode;
}) {
  const ref = useRef<HTMLDivElement>(null);
  /** points per pixel of the drawn page, measured when a drag starts */
  const scale = () => {
    const w = ref.current?.getBoundingClientRect().width;
    return w ? size.w / w : 1;
  };
  return (
    <div
      ref={ref}
      onPointerDown={(e) => e.target === e.currentTarget && onClear()}
      style={{
        aspectRatio: `${size.w} / ${size.h}`,
        maxWidth: `${Math.max(480, size.w * 1.35)}px`,
      }}
      className="relative mx-auto w-full select-none bg-white shadow-md ring-1 ring-black/10"
    >
      {src && (
        <div className="absolute inset-0 [clip-path:inset(0)]">
          <iframe
            title={t("lge.page")}
            src={src}
            tabIndex={-1}
            aria-hidden
            style={around(size)}
            className="pointer-events-none absolute max-w-none border-0"
          />
        </div>
      )}
      {children(scale)}
    </div>
  );
}

export function FieldBox({
  field: f,
  color,
  who,
  size,
  scale,
  chosen,
  onChoose,
  onBox,
  onRemove,
  actions,
}: {
  field: PlacedField;
  color: string;
  who: string;
  size: PageSize;
  scale: () => number;
  chosen: boolean;
  onChoose: () => void;
  onBox: (b: Box) => void;
  onRemove: () => void;
  actions: ActionList;
}) {
  // where the drag began: the box follows the pointer from there and never jumps to it
  const drag = useRef<{ x: number; y: number; box: Box; by: number; how: "move" | "size" } | null>(
    null,
  );
  const start = (how: "move" | "size") => (e: PointerEvent<HTMLElement>) => {
    if (e.button !== 0) return;
    e.stopPropagation();
    e.currentTarget.setPointerCapture(e.pointerId);
    drag.current = { x: e.clientX, y: e.clientY, box: f, by: scale(), how };
    onChoose();
  };
  const move = (e: PointerEvent) => {
    const d = drag.current;
    if (!d) return;
    const [dx, dy] = [(e.clientX - d.x) * d.by, (e.clientY - d.y) * d.by];
    onBox((d.how === "move" ? moved : resized)(d.box, dx, dy, size));
  };
  const end = () => {
    drag.current = null;
  };
  const key = (e: KeyboardEvent) => {
    if (e.key === "Delete" || e.key === "Backspace") {
      e.preventDefault();
      return onRemove();
    }
    const next = nudged(f, e, size);
    if (!next) return;
    e.preventDefault();
    onBox(next);
  };
  const label = f.kind === "text" && f.label ? f.label : lg("kind", f.kind);
  const Icon = KIND_ICON[f.kind];
  return (
    <ContextMenu
      actions={actions}
      style={{ ...placed(f, size), "--c": color } as CSSProperties}
      className={cn(
        popIn,
        "absolute rounded-xs border-2 border-(--c) bg-[color-mix(in_oklab,var(--c)_18%,white_40%)]",
        chosen && "z-10 ring-2 ring-(--c)/40 ring-offset-1",
      )}
    >
      <button
        type="button"
        aria-label={t("lge.box", { kind: label, name: who })}
        aria-pressed={chosen}
        aria-keyshortcuts="ArrowUp ArrowDown ArrowLeft ArrowRight Delete"
        onClick={onChoose}
        onFocus={onChoose}
        onKeyDown={key}
        onPointerDown={start("move")}
        onPointerMove={move}
        onPointerUp={end}
        onPointerCancel={end}
        title={`${label} · ${who}`}
        className="@container flex size-full touch-none cursor-grab items-center justify-center px-1 outline-none focus-visible:ring-2 focus-visible:ring-ring active:cursor-grabbing"
      >
        {/* too narrow for its words: the icon says it */}
        <Icon aria-hidden className="size-2.5 shrink-0 text-neutral-900 @min-[4.5rem]:hidden" />
        <span className="hidden truncate font-medium text-[11px] @min-[4.5rem]:block text-neutral-900 leading-none">
          {label}
          <span className="font-normal text-neutral-700"> · {who}</span>
        </span>
      </button>
      {chosen && (
        <span
          aria-hidden
          onPointerDown={start("size")}
          onPointerMove={move}
          onPointerUp={end}
          onPointerCancel={end}
          className="absolute -right-2 -bottom-2 size-4 cursor-nwse-resize touch-none rounded-full border-2 border-(--c) bg-white"
        />
      )}
    </ContextMenu>
  );
}

function Inspector({
  field: f,
  size,
  signers,
  onChange,
  onRemove,
}: {
  field: PlacedField;
  size: PageSize;
  signers: PlacerSigner[];
  onChange: (p: Partial<PlacedField>) => void;
  onRemove: () => void;
}) {
  const num = (k: keyof Box, label: string) => (
    <Field className="w-18">
      <FieldLabel className="text-meta">{label}</FieldLabel>
      <Input
        type="number"
        size="sm"
        step="any"
        // from the top left corner of the page, as it is read
        value={String(Math.round(k === "y" ? size.h - f.y - f.h : f[k]))}
        onChange={(e) => {
          const n = Number(e.target.value);
          if (e.target.value === "" || !Number.isFinite(n)) return;
          if (k === "y") return onChange(inside({ ...f, y: size.h - f.h - n }, size));
          // a new height keeps the top edge
          if (k === "h") return onChange(resized(f, 0, n - f.h, size));
          onChange(inside({ ...f, [k]: n }, size));
        }}
      />
    </Field>
  );
  return (
    <div className="flex flex-wrap items-end gap-3">
      {signers.length > 1 && (
        <Field>
          <FieldLabel className="text-meta">{t("lge.for")}</FieldLabel>
          <Choice
            size="sm"
            label={t("lge.for")}
            value={f.signer ?? ""}
            options={signers
              .filter((s) => f.kind !== "text" || !s.auto)
              .map((s) => ({ value: s.id, label: s.name }))}
            onChange={(signer) => onChange({ signer })}
          />
        </Field>
      )}
      {f.kind === "text" && (
        <>
          <Field className="min-w-36 flex-1">
            <FieldLabel className="text-meta">{t("lge.label")}</FieldLabel>
            <Input
              size="sm"
              maxLength={200}
              value={f.label ?? ""}
              aria-invalid={!f.label?.trim() || undefined}
              onChange={(e) => onChange({ label: e.target.value })}
            />
          </Field>
          <Field>
            <FieldLabel className="text-meta">{t("lgt.required")}</FieldLabel>
            <span className="flex h-7 items-center">
              <Switch
                aria-label={t("lgt.required")}
                checked={f.required !== false}
                onCheckedChange={(required) => onChange({ required })}
              />
            </span>
          </Field>
        </>
      )}
      {num("x", t("lge.x"))}
      {num("y", t("lge.y"))}
      {num("w", t("lge.w"))}
      {num("h", t("lge.h"))}
      <span className="ms-auto">
        <ActionMenu
          size="icon-sm"
          actions={[
            {
              id: "remove",
              label: t("lge.remove_field"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: "undo",
              onSelect: onRemove,
            },
          ]}
        />
      </span>
    </div>
  );
}
