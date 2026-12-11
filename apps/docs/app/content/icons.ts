// Lucide icons as static SVG for the generated HTML (callouts, copy buttons, heading links): rendered once at build
// with the dashboard's look (1.5 px non-scaling stroke, DESIGN.md "Icons").
import {
  Check,
  Copy,
  Info,
  Lightbulb,
  type LucideIcon,
  MessageSquareWarning,
  OctagonAlert,
  Play,
  TriangleAlert,
} from "lucide-react";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";

const svg = (icon: LucideIcon, size: number, className: string) =>
  renderToStaticMarkup(
    createElement(icon, {
      size,
      strokeWidth: 1.5,
      nonScalingStroke: true,
      "aria-hidden": true,
      className,
    }),
  );

export const ICONS = {
  note: svg(Info, 16, "callout-icon"),
  tip: svg(Lightbulb, 16, "callout-icon"),
  important: svg(MessageSquareWarning, 16, "callout-icon"),
  warning: svg(TriangleAlert, 16, "callout-icon"),
  caution: svg(OctagonAlert, 16, "callout-icon"),
  copy: svg(Copy, 14, "icon-copy"),
  check: svg(Check, 14, "icon-check"),
  play: svg(Play, 14, "icon-play"),
};

/** The opener of a try-it panel (30 §8): the panel chunk and the mock load on its first click. */
export const TRYIT_OPEN = `<button type="button" class="tryit-open" data-tryit-open="" data-feature="try-it">${ICONS.play}<span>Try it</span></button>`;
