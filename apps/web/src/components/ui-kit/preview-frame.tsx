// The live preview of a UI Kit item (19 §13.3): the compiled item in a sandboxed frame of a device's size, scaled
// to fit its box, on a host page backdrop, with the look, scheme, locale, props, motion speed and reduced motion
// given. Actions come back through `onAction`; `checkRef` runs the accessibility checks inside the frame.
import {
  type RefObject,
  useEffect,
  useImperativeHandle,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { t } from "@/lib/i18n";
import {
  ACTIONS,
  type CompileBuild,
  type Kind,
  type Look,
  linkModules,
  MODAL,
  uiLook,
} from "@/lib/ui-kit";
import type { Motion } from "@/lib/ui-kit-motion";
import { cn } from "@/lib/utils";
import { type A11yResult, frameLibs, HOST_URL } from "./frame-host";

export interface Device {
  id: string;
  w: number;
  h: number;
  /** the Android webview chrome around the frame */
  android?: boolean;
}

export const DEVICES: Device[] = [
  { id: "phone", w: 390, h: 844 },
  { id: "tablet", w: 820, h: 1180 },
  { id: "desktop", w: 1280, h: 800 },
  { id: "android", w: 412, h: 860, android: true },
];

export type Backdrop = "blank" | "app" | "shot";

export interface PreviewHandle {
  check(): Promise<A11yResult[]>;
  /** a screenshot of the frame as a PNG (or JPEG) data URL, null when it failed (19 §12) */
  snap(): Promise<string | null>;
}

export interface PreviewProps {
  build: CompileBuild | null | undefined;
  kind: Kind;
  props: Record<string, unknown>;
  look?: Look | null;
  scheme: "light" | "dark";
  locale?: string;
  dir?: "ltr" | "rtl";
  strings?: Record<string, string>;
  device: Device;
  rotate?: boolean;
  motion?: { enter?: Motion; exit?: Motion };
  rate?: number;
  reduced?: boolean;
  backdrop?: Backdrop;
  image?: string | null;
  /** bump to replay the enter motion */
  replay?: number;
  order?: boolean;
  /** a thumbnail: no pointer or keyboard, no motion */
  still?: boolean;
  onAction?: (name: string, args: unknown[]) => void;
  /** the frame mounted the item, or failed to */
  onState?: (state: "loading" | "mounted" | "failed") => void;
  checkRef?: RefObject<PreviewHandle | null>;
  className?: string;
  label: string;
}

const deviceType = (w: number) => (w < 640 ? "mobile" : w < 1024 ? "tablet" : "desktop");

export function PreviewFrame(p: PreviewProps) {
  const box = useRef<HTMLDivElement>(null);
  const frame = useRef<HTMLIFrameElement>(null);
  const [ready, setReady] = useState(false);
  const [state, setState] = useState<"loading" | "mounted" | "failed">("loading");
  const [scale, setScale] = useState(1);
  const waiting = useRef(new Map<number, (r: A11yResult[]) => void>());
  const shots = useRef(new Map<number, (url: string | null) => void>());
  // axe-core and modern-screenshot go to the frame once per load (it reloads on remount)
  const libsSent = useRef(false);
  const withLibs = async (m: Record<string, unknown>) => {
    if (libsSent.current) return m;
    try {
      const libs = await frameLibs();
      libsSent.current = true;
      return { ...m, libs };
    } catch {
      // the frame falls back to Ket's own checks and its built-in screenshot
      return m;
    }
  };
  const action = useRef(p.onAction);
  action.current = p.onAction;
  const onState = useRef(p.onState);
  onState.current = p.onState;
  useEffect(() => {
    onState.current?.(state);
  }, [state]);

  const w = p.rotate ? p.device.h : p.device.w;
  const h = p.rotate ? p.device.w : p.device.h;
  const chrome = p.device.android ? 24 + 48 : 0;

  // fit the device into the box before the first paint, so the full-size device never shows (or clips) unscaled
  useLayoutEffect(() => {
    const el = box.current;
    if (!el) return;
    const resize = () => {
      // the content box: the box's own padding is not room for the device
      const cs = getComputedStyle(el);
      const bw = el.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
      const bh = el.clientHeight - parseFloat(cs.paddingTop) - parseFloat(cs.paddingBottom);
      if (bw > 0 && bh > 0) setScale(Math.min(1, bw / w, bh / (h + chrome)));
    };
    resize();
    const ro = new ResizeObserver(resize);
    ro.observe(el);
    return () => ro.disconnect();
  }, [w, h, chrome]);

  useEffect(() => {
    const on = (e: MessageEvent) => {
      if (e.source !== frame.current?.contentWindow || !e.data?.ketUiPreview) return;
      const d = e.data;
      if (d.t === "ready") {
        libsSent.current = false;
        setReady(true);
      }
      else if (d.t === "mounted") setState("mounted");
      else if (d.t === "failed") setState("failed");
      else if (d.t === "action") action.current?.(d.name, d.args ?? []);
      else if (d.t === "checks") {
        waiting.current.get(d.id)?.(d.results);
        waiting.current.delete(d.id);
      } else if (d.t === "snap") {
        shots.current.get(d.id)?.(typeof d.url === "string" ? d.url : null);
        shots.current.delete(d.id);
      }
    };
    addEventListener("message", on);
    return () => removeEventListener("message", on);
  }, []);

  const linked = useMemo(() => (p.build ? linkModules(p.build) : null), [p.build]);
  const msg = useMemo(
    () =>
      linked && {
        t: "mount",
        ketUiHost: 1,
        kind: p.kind,
        url: linked.url,
        css: linked.css,
        look: uiLook({ ...p.look, scheme: p.scheme }),
        strings: p.strings ?? {},
        env: {
          locale: p.locale ?? "en",
          dir: p.dir ?? "ltr",
          scheme: p.scheme,
          reducedMotion: !!p.reduced || !!p.still,
          device: deviceType(w),
          platform: p.device.android ? "android" : "web",
        },
        props: p.props,
        actions: ACTIONS[p.kind] ?? [],
        modal: MODAL.includes(p.kind),
        motion: p.motion,
        rate: p.rate ?? 1,
        backdrop: p.backdrop ?? "blank",
        image: p.image ?? null,
        order: !!p.order,
        replay: p.replay ?? 0,
      },
    [
      linked,
      p.kind,
      p.look,
      p.scheme,
      p.strings,
      p.locale,
      p.dir,
      p.reduced,
      p.still,
      p.device,
      w,
      p.props,
      p.motion,
      p.rate,
      p.backdrop,
      p.image,
      p.order,
      p.replay,
    ],
  );

  useEffect(() => {
    if (!ready || !msg) return;
    setState("loading");
    frame.current?.contentWindow?.postMessage(msg, "*");
  }, [ready, msg]);

  useImperativeHandle(p.checkRef, () => ({
    check: () =>
      new Promise<A11yResult[]>((resolve) => {
        const id = Math.random();
        waiting.current.set(id, resolve);
        void withLibs({ t: "check", id, ketUiHost: 1 }).then((m) => {
          frame.current?.contentWindow?.postMessage(m, "*");
          // axe-core needs more than Ket's checks on a busy item
          setTimeout(() => {
            if (waiting.current.delete(id)) resolve([]);
          }, 10_000);
        });
      }),
    snap: () =>
      new Promise<string | null>((resolve) => {
        const id = Math.random();
        shots.current.set(id, resolve);
        void withLibs({ t: "snap", id, ketUiHost: 1 }).then((m) => {
          frame.current?.contentWindow?.postMessage(m, "*");
          setTimeout(() => {
            if (shots.current.delete(id)) resolve(null);
          }, 10_000);
        });
      }),
  }));

  return (
    <div
      ref={box}
      className={cn(
        "relative grid min-h-0 min-w-0 place-items-center overflow-hidden",
        p.className,
      )}
    >
      {/* the box takes the scaled size, so the full-size device inside never overflows it; layout containment makes
          any overflow of the device ink overflow, so its unscaled width never reaches the parent's scroll width
          (Chromium counted it at times) while nothing is clipped (the frame's ring still paints) */}
      <div
        className="relative shrink-0 [contain:layout]"
        style={{ width: w * scale, height: (h + chrome) * scale }}
      >
        <div
          className="absolute start-0 top-0 origin-top-left rtl:origin-top-right"
          style={{ width: w, height: h + chrome, transform: `scale(${scale})` }}
        >
          {p.device.android && (
            <div
              aria-hidden
              className="flex h-6 items-center justify-between bg-gray-1000 px-3 text-[11px] text-gray-100"
            >
              <span>9:41</span>
              <span>●●●</span>
            </div>
          )}
          <iframe
            ref={frame}
            title={p.label}
            src={HOST_URL}
            sandbox="allow-scripts"
            tabIndex={p.still ? -1 : undefined}
            className={cn(
              "block border-0 bg-white",
              !p.device.android && "rounded-xl ring-1 ring-border",
              p.still && "pointer-events-none",
            )}
            style={{ width: w, height: h }}
            inert={p.still || undefined}
          />
          {p.device.android && (
            <div
              aria-hidden
              className="flex h-12 items-center justify-center gap-12 bg-gray-1000 text-gray-100"
            >
              <span className="size-3 rounded-sm border border-current" />
              <span className="size-3.5 rounded-full border border-current" />
              <span className="size-0 border-y-[6px] border-r-[9px] border-y-transparent border-r-current" />
            </div>
          )}
        </div>
      </div>
      {!p.build && p.build !== undefined && (
        <p className="absolute text-meta text-muted-foreground">{t("uikit.no_preview")}</p>
      )}
      {state === "failed" && p.build && (
        <p className="absolute rounded-lg bg-popover px-2 py-1 text-meta text-muted-foreground">
          {t("uikit.preview_failed")}
        </p>
      )}
    </div>
  );
}
