// <StackTrace> (08 §11 crash plan): one stack, crashing frame first, app frames marked, source context when the
// SDK sent it. Library frames can be collapsed when the stack has app frames; symbolicated frames are marked, with
// the original (minified / native) location in the badge title.
import { useId, useState } from "react";
import {
  Accordion,
  AccordionItem,
  AccordionPanel,
  AccordionTrigger,
} from "@/components/ui/accordion";
import { Badge } from "@/components/ui/badge";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import {
  type Frame,
  frameFunction,
  frameLocation,
  framesNewestFirst,
  type Stacktrace,
} from "@/lib/crashes";
import { formatNumber, t } from "@/lib/i18n";

export function StackTrace({
  stack,
  label,
}: {
  stack: Stacktrace | null | undefined;
  label: string;
}) {
  const frames = framesNewestFirst(stack);
  const hasApp = frames.some((f) => f.in_app);
  const [appOnly, setAppOnly] = useState(hasApp);
  const id = useId();
  if (frames.length === 0)
    return <p className="text-muted-foreground text-sm">{t("crashes.no_frames")}</p>;
  // keyed by position in the full stack so toggling the filter keeps the same frames open
  const indexed = frames.map((f, i) => ({ f, key: String(i) }));
  const shown = appOnly ? indexed.filter(({ f }) => f.in_app) : indexed;
  return (
    <section className="flex flex-col gap-2" aria-label={label}>
      <div className="flex items-center gap-3 text-muted-foreground text-sm">
        <span>
          {t(frames.length === 1 ? "crashes.frames_count_one" : "crashes.frames_count", {
            n: formatNumber(frames.length),
          })}
        </span>
        {hasApp && (
          <Label htmlFor={id} className="flex items-center gap-2">
            <Switch id={id} checked={appOnly} onCheckedChange={setAppOnly} />
            {t("crashes.frames_app_only")}
          </Label>
        )}
        {appOnly && frames.length > shown.length && (
          <span>
            {t(
              frames.length - shown.length === 1
                ? "crashes.frames_hidden_one"
                : "crashes.frames_hidden",
              { n: formatNumber(frames.length - shown.length) },
            )}
          </span>
        )}
      </div>
      <Accordion multiple className="rounded-lg border">
        {shown.map(({ f, key }) => (
          // frames have no id; position in the stack is stable for one payload
          <FrameRow key={key} frame={f} value={key} />
        ))}
      </Accordion>
    </section>
  );
}

function FrameRow({ frame: f, value }: { frame: Frame; value: string }) {
  const hasContext = f.context_line != null;
  const head = (
    <span className="flex min-w-0 flex-wrap items-baseline gap-x-2 font-mono text-xs">
      <span className="font-semibold">{frameFunction(f)}</span>
      <span className="min-w-0 truncate text-muted-foreground" title={frameLocation(f)}>
        {frameLocation(f)}
      </span>
      {f.in_app && (
        <Badge variant="info" size="sm">
          {t("crashes.in_app")}
        </Badge>
      )}
      {f.symbolicated && (
        <Badge
          variant="success"
          size="sm"
          title={f.raw ? t("crashes.frame_raw", { at: frameLocation(f.raw) }) : undefined}
        >
          {t("crashes.symbolicated")}
        </Badge>
      )}
      {f.inlined && (
        <Badge variant="outline" size="sm">
          {t("crashes.inlined")}
        </Badge>
      )}
    </span>
  );
  if (!hasContext) return <div className="border-b px-3 py-2 last:border-b-0">{head}</div>;
  const first = (f.lineno ?? 0) - (f.pre_context?.length ?? 0);
  const lines = [...(f.pre_context ?? []), f.context_line ?? "", ...(f.post_context ?? [])];
  const at = f.pre_context?.length ?? 0;
  return (
    <AccordionItem value={value}>
      <AccordionTrigger className="px-3 py-2">{head}</AccordionTrigger>
      <AccordionPanel>
        <pre className="overflow-x-auto bg-muted/40 py-2 font-mono text-xs">
          {lines.map((l, i) => (
            <div
              // biome-ignore lint/suspicious/noArrayIndexKey: source lines are positional
              key={i}
              className={i === at ? "bg-destructive/10 font-semibold" : undefined}
            >
              {i === at && <span className="sr-only">{t("crashes.crashing_line")} </span>}
              <span className="inline-block w-12 select-none pe-3 text-end text-muted-foreground">
                {f.lineno != null ? first + i : ""}
              </span>
              {l}
            </div>
          ))}
        </pre>
      </AccordionPanel>
    </AccordionItem>
  );
}
