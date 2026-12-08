// The motion curve editor (19 §13.4): a cubic-bezier graph with two handles (drag, or focus and use the arrow keys,
// Shift for bigger steps) or a spring (stiffness, damping, mass), the duration and the list stagger. It edits a
// `ui.json` motion spec; the preset names the keyframes, the curve only how they are timed.
import { type KeyboardEvent, type PointerEvent, useId, useRef } from "react";
import { Input } from "@/components/ui/input";
import { Slider } from "@/components/ui/slider";
import { type MessageKey, t } from "@/lib/i18n";
import {
  type Bezier,
  bezierPoint,
  DEFAULT_SPRING,
  formatBezier,
  type MotionSpec,
  parseBezier,
  resolveMotion,
  type Spring,
  springSamples,
} from "@/lib/ui-kit-motion";
import { Segmented } from "./parts";

const SIZE = 160;
// y can overshoot (springy curves): the graph shows -0.5..1.5
const toX = (x: number) => x * SIZE;
const toY = (y: number) => SIZE - ((y + 0.5) / 2) * SIZE;
const fromY = (py: number) => ((SIZE - py) / SIZE) * 2 - 0.5;
const clamp = (n: number, a: number, b: number) => Math.min(b, Math.max(a, n));
const r2 = (n: number) => Math.round(n * 100) / 100;

export function CurveEditor({
  value,
  onChange,
}: {
  value: MotionSpec;
  onChange: (v: MotionSpec) => void;
}) {
  const id = useId();
  const r = resolveMotion(value);
  const mode = value.spring ? "spring" : "curve";
  const bez: Bezier = parseBezier(r.easing) ?? [0.2, 0.8, 0.2, 1];

  return (
    <div className="flex flex-col gap-3">
      <Segmented
        label={t("uikit.curve_mode")}
        value={mode}
        options={[
          ["curve", t("uikit.curve")],
          ["spring", t("uikit.spring")],
        ]}
        onChange={(m) =>
          onChange(
            m === "spring"
              ? { ...value, easing: undefined, duration: undefined, spring: { ...DEFAULT_SPRING } }
              : { ...value, spring: undefined, easing: formatBezier(bez) },
          )
        }
      />
      {mode === "curve" ? (
        <BezierGraph
          value={bez}
          onChange={(b) => onChange({ ...value, easing: formatBezier(b) })}
        />
      ) : (
        <SpringControls
          value={value.spring ?? DEFAULT_SPRING}
          onChange={(spring) => onChange({ ...value, spring })}
        />
      )}
      <div className="grid grid-cols-2 gap-2">
        {mode === "curve" && (
          <label
            className="flex flex-col gap-1 text-meta text-muted-foreground"
            htmlFor={`${id}-ms`}
          >
            {t("uikit.duration_ms")}
            <Input
              id={`${id}-ms`}
              type="number"
              min={0}
              max={5000}
              step={10}
              value={r.ms}
              onChange={(e) => {
                const n = Math.round(Number(e.target.value));
                if (Number.isFinite(n)) onChange({ ...value, duration: clamp(n, 0, 5000) });
              }}
            />
          </label>
        )}
        <label
          className="flex flex-col gap-1 text-meta text-muted-foreground"
          htmlFor={`${id}-stagger`}
        >
          {t("uikit.stagger_ms")}
          <Input
            id={`${id}-stagger`}
            type="number"
            min={0}
            max={1000}
            step={10}
            value={value.stagger ?? 0}
            onChange={(e) => {
              const n = Math.round(Number(e.target.value));
              if (Number.isFinite(n))
                onChange({ ...value, stagger: clamp(n, 0, 1000) || undefined });
            }}
          />
        </label>
      </div>
      <p className="font-mono text-meta text-muted-foreground break-all" data-testid="easing">
        {mode === "curve" ? formatBezier(bez) : t("uikit.spring_settles", { ms: r.ms })}
      </p>
    </div>
  );
}

function BezierGraph({ value, onChange }: { value: Bezier; onChange: (b: Bezier) => void }) {
  const svg = useRef<SVGSVGElement>(null);
  const drag = useRef<0 | 1 | null>(null);
  const [x1, y1, x2, y2] = value;
  const path = Array.from({ length: 41 }, (_, i) => {
    const [x, y] = bezierPoint(i / 40, value);
    return `${i ? "L" : "M"}${toX(x).toFixed(1)},${toY(y).toFixed(1)}`;
  }).join("");

  const set = (h: 0 | 1, x: number, y: number) => {
    const nx = r2(clamp(x, 0, 1));
    const ny = r2(clamp(y, -0.5, 1.5));
    onChange(h === 0 ? [nx, ny, x2, y2] : [x1, y1, nx, ny]);
  };
  const move = (e: PointerEvent<SVGSVGElement>) => {
    if (drag.current === null || !svg.current) return;
    const b = svg.current.getBoundingClientRect();
    set(
      drag.current,
      (e.clientX - b.left) / b.width,
      fromY(((e.clientY - b.top) / b.height) * SIZE),
    );
  };
  const key = (h: 0 | 1) => (e: KeyboardEvent) => {
    const step = e.shiftKey ? 0.1 : 0.01;
    const [x, y] = h === 0 ? [x1, y1] : [x2, y2];
    const d: Record<string, [number, number]> = {
      ArrowLeft: [-step, 0],
      ArrowRight: [step, 0],
      ArrowUp: [0, step],
      ArrowDown: [0, -step],
    };
    const m = d[e.key];
    if (!m) return;
    e.preventDefault();
    set(h, x + m[0], y + m[1]);
  };

  const handle = (h: 0 | 1, x: number, y: number) => (
    <g key={h}>
      <line
        x1={h ? SIZE : 0}
        y1={h ? toY(1) : toY(0)}
        x2={toX(x)}
        y2={toY(y)}
        className="stroke-muted-foreground"
        strokeWidth={1}
      />
      <circle
        role="slider"
        tabIndex={0}
        aria-label={t(h === 0 ? "uikit.handle_1" : "uikit.handle_2")}
        aria-valuetext={`${x}, ${y}`}
        aria-valuenow={x}
        aria-valuemin={0}
        aria-valuemax={1}
        cx={toX(x)}
        cy={toY(y)}
        r={6}
        className="cursor-grab fill-background stroke-brand outline-none focus-visible:stroke-[3]"
        strokeWidth={2}
        onPointerDown={(e) => {
          drag.current = h;
          (e.currentTarget.ownerSVGElement as SVGSVGElement).setPointerCapture(e.pointerId);
        }}
        onKeyDown={key(h)}
      />
    </g>
  );

  return (
    // biome-ignore lint/a11y/useSemanticElements: an SVG graph holding the two control points, not a form fieldset
    <svg
      ref={svg}
      viewBox={`-8 -8 ${SIZE + 16} ${SIZE + 16}`}
      className="h-44 w-full touch-none select-none rounded-lg border bg-background"
      onPointerMove={move}
      onPointerUp={() => {
        drag.current = null;
      }}
      aria-label={t("uikit.curve")}
      role="group"
    >
      <rect x={0} y={toY(1)} width={SIZE} height={toY(0) - toY(1)} className="fill-muted" />
      <line
        x1={0}
        y1={toY(0)}
        x2={SIZE}
        y2={toY(1)}
        className="stroke-border"
        strokeDasharray="3 3"
      />
      <path d={path} className="fill-none stroke-foreground" strokeWidth={2} />
      {handle(0, x1, y1)}
      {handle(1, x2, y2)}
    </svg>
  );
}

function SpringControls({ value, onChange }: { value: Spring; onChange: (s: Spring) => void }) {
  const [pts] = springSamples(value);
  const path = pts
    .map((y, i) => `${i ? "L" : "M"}${toX(i / (pts.length - 1)).toFixed(1)},${toY(y).toFixed(1)}`)
    .join("");
  const row = (k: keyof Spring, min: number, max: number, step: number) => (
    <div className="grid grid-cols-[5rem_1fr_3rem] items-center gap-2 text-meta">
      <span className="text-muted-foreground">{t(`uikit.${k}` as MessageKey)}</span>
      <Slider
        min={min}
        max={max}
        step={step}
        value={value[k]}
        getAriaLabel={() => t(`uikit.${k}` as MessageKey)}
        onValueChange={(v) => onChange({ ...value, [k]: Array.isArray(v) ? v[0] : v })}
        className="min-w-0 [&_[data-slot=slider-control]]:min-w-0"
      />
      <span className="text-end tabular-nums">{value[k]}</span>
    </div>
  );
  return (
    <div className="flex flex-col gap-2">
      <svg
        viewBox={`-8 -8 ${SIZE + 16} ${SIZE + 16}`}
        className="h-44 w-full rounded-lg border bg-background"
        aria-hidden
      >
        <rect x={0} y={toY(1)} width={SIZE} height={toY(0) - toY(1)} className="fill-muted" />
        <path d={path} className="fill-none stroke-foreground" strokeWidth={2} />
      </svg>
      {row("stiffness", 1, 1000, 1)}
      {row("damping", 0, 100, 1)}
      {row("mass", 0.1, 10, 0.1)}
    </div>
  );
}
