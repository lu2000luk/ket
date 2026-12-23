// A member's signature in the dashboard (22 §14.6): typed in one of the three hands, drawn, or the one they stored.
// The same strokes and hands as the public signing page (`@ket/ui/sign/ink`), so both look alike in the document.
import { length as inkLength, type Point, path, SIZE, toStroke } from "@ket/ui/sign/ink";
import { Eraser, Undo2 } from "lucide-react";
import { type PointerEvent, useEffect, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Segmented } from "@/components/widgets/look-editor";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export const HANDS = ["flow", "note", "ink"] as const;
export type Hand = (typeof HANDS)[number];
export interface SignatureValue {
  kind: "typed" | "drawn" | "stored";
  name: string;
  hand: Hand;
  strokes: Point[][];
}
export const emptySignature = (name: string, stored = false): SignatureValue => ({
  kind: stored ? "stored" : "typed",
  name,
  hand: "flow",
  strokes: [],
});

/** the server refuses a drawing shorter than this */
const SHORTEST = 100;
export const signed = (v: SignatureValue) =>
  v.kind === "stored" ||
  (v.name.trim() !== "" &&
    (v.kind === "typed" || v.strokes.reduce((n, s) => n + inkLength(s), 0) >= SHORTEST));

/** `v` as `countersign` and `set_signature` take it. */
export const signatureInput = (v: SignatureValue) =>
  v.kind === "stored"
    ? { kind: v.kind }
    : v.kind === "typed"
      ? { kind: v.kind, name: v.name.trim(), hand: v.hand }
      : { kind: v.kind, name: v.name.trim(), strokes: v.strokes };

const loaded = new Set<string>();
/** The typed signature's faces, from the public signing pages; until they are there the name shows in italics. */
export function useHands() {
  useEffect(() => {
    if (typeof FontFace === "undefined") return;
    for (const hand of HANDS) {
      if (loaded.has(hand)) continue;
      loaded.add(hand);
      const face = new FontFace(`Ket ${hand}`, `url(/p/v1/sign/hand-${hand}.woff2)`);
      face.load().then(
        (f) => document.fonts.add(f),
        () => loaded.delete(hand),
      );
    }
  }, []);
}

export function SignaturePad({
  value: v,
  onChange,
  stored,
}: {
  value: SignatureValue;
  onChange: (v: SignatureValue) => void;
  /** the member has a stored one to use */
  stored?: boolean;
}) {
  useHands();
  return (
    <div className="flex flex-col gap-4">
      <Segmented
        label={t("lgs.how")}
        value={v.kind}
        options={[
          ...(stored ? [["stored", t("lgs.stored")] as ["stored", string]] : []),
          ["typed", t("lgs.type")],
          ["drawn", t("lgs.draw")],
        ]}
        onChange={(kind) => onChange({ ...v, kind })}
      />
      {/* one height for every way, so the buttons under it stay where they are */}
      <div className="flex min-h-72 flex-col gap-4">
        {v.kind !== "stored" && (
          <Field>
            <FieldLabel>{t("lgp.name")}</FieldLabel>
            <Input
              maxLength={100}
              autoComplete="name"
              value={v.name}
              onChange={(e) => onChange({ ...v, name: e.target.value })}
            />
          </Field>
        )}
        {v.kind === "typed" && (
          <div role="radiogroup" aria-label={t("lgs.hand")} className="grid gap-2">
            {HANDS.map((hand) => (
              // biome-ignore lint/a11y/useSemanticElements: a card with the drawn name, not a radio dot
              <button
                key={hand}
                type="button"
                role="radio"
                aria-checked={v.hand === hand}
                aria-label={t(`lgs.hand_${hand}`)}
                onClick={() => onChange({ ...v, hand })}
                style={{ fontFamily: `"Ket ${hand}", cursive` }}
                className={cn(
                  "flex h-14 items-center truncate rounded-lg border bg-white px-4 text-2xl text-neutral-900 italic outline-none transition-[border-color,box-shadow,scale] spring-snappy focus-visible:ring-2 focus-visible:ring-ring active:scale-[0.99]",
                  v.hand === hand && "border-brand ring-1 ring-brand",
                )}
              >
                {v.name || t("lgs.your_name")}
              </button>
            ))}
          </div>
        )}
        {v.kind === "drawn" && (
          <Drawing strokes={v.strokes} onChange={(strokes) => onChange({ ...v, strokes })} />
        )}
        {v.kind === "stored" && (
          <p className="flex flex-1 items-center justify-center rounded-lg border border-dashed px-6 text-center text-body text-muted-foreground">
            {t("lgs.stored_used")}
          </p>
        )}
      </div>
    </div>
  );
}

function Drawing({ strokes, onChange }: { strokes: Point[][]; onChange: (s: Point[][]) => void }) {
  const ref = useRef<SVGSVGElement>(null);
  const [live, setLive] = useState<Point[] | null>(null);
  const at = (e: { clientX: number; clientY: number }): Point => {
    const r = ref.current?.getBoundingClientRect();
    if (!r?.width) return [0, 0];
    return [((e.clientX - r.left) / r.width) * SIZE[0], ((e.clientY - r.top) / r.height) * SIZE[1]];
  };
  const down = (e: PointerEvent<SVGSVGElement>) => {
    if (e.button !== 0) return;
    e.preventDefault();
    e.currentTarget.setPointerCapture(e.pointerId);
    setLive([at(e)]);
  };
  const move = (e: PointerEvent<SVGSVGElement>) => {
    if (!live) return;
    // every point of a fast stroke, not only the last of the frame
    const events = e.nativeEvent.getCoalescedEvents?.() ?? [];
    setLive([...live, ...(events.length ? events : [e]).map(at)]);
  };
  const up = () => {
    if (live && live.length > 1) onChange([...strokes, toStroke(live)]);
    setLive(null);
  };
  return (
    <div className="flex flex-col gap-2">
      <svg
        ref={ref}
        role="img"
        aria-label={t("lgs.draw_here")}
        viewBox={`0 0 ${SIZE[0]} ${SIZE[1]}`}
        className="w-full cursor-crosshair touch-none rounded-lg border bg-white text-neutral-900"
        onPointerDown={down}
        onPointerMove={move}
        onPointerUp={up}
        onPointerCancel={up}
      >
        <line x1="24" x2={SIZE[0] - 24} y1="150" y2="150" stroke="#d6d3d1" strokeWidth="1.5" />
        <path
          d={path(live ? [...strokes, live] : strokes)}
          fill="none"
          stroke="currentColor"
          strokeWidth="3"
          strokeLinecap="round"
          strokeLinejoin="round"
        />
      </svg>
      <div className="flex items-center gap-1">
        {/* drawing needs a pointer: typing the name is the way without one */}
        <span className="me-auto text-meta text-muted-foreground">{t("lgs.or_type")}</span>
        <Button
          type="button"
          size="sm"
          variant="ghost"
          disabled={!strokes.length}
          onClick={() => onChange(strokes.slice(0, -1))}
        >
          <Undo2 aria-hidden />
          {t("lgs.undo")}
        </Button>
        <Button
          type="button"
          size="sm"
          variant="ghost"
          disabled={!strokes.length}
          onClick={() => onChange([])}
        >
          <Eraser aria-hidden />
          {t("lgs.clear")}
        </Button>
      </div>
    </div>
  );
}
