// The card of a marker (22 §22): each annotation of its cluster with its text, kind, author, time and where it leads.
import { Link } from "@tanstack/react-router";
import { Eye, EyeOff, Pencil, Trash2 } from "lucide-react";
import { useMemberNames } from "@/components/crashes/assignee";
import { Button } from "@/components/ui/button";
import {
  type Annotation,
  canDelete,
  canEdit,
  colorVar,
  kindIcon,
  kindLabelKey,
} from "@/lib/annotations";
import { locale, type MessageKey, t } from "@/lib/i18n";
import { annotationLinks, type useAnnotationOps } from "./actions";
import type { AnnotationsHere } from "./context";
import { InlineMarkdown } from "./text";

/** Its moment, or its range, in `timeZone` (default: the browser's); the year only when it is not this one. */
export function annotationTime(a: Annotation, timeZone?: string): string {
  const start = new Date(a.starts_at);
  const end = new Date(a.ends_at ?? start);
  const year = new Date().getFullYear();
  const f = new Intl.DateTimeFormat(locale, {
    ...(start.getFullYear() === year && end.getFullYear() === year ? {} : { year: "numeric" }),
    month: "short",
    day: "numeric",
    hour: "numeric",
    minute: "2-digit",
    timeZone,
  });
  if (a.open) return `${f.format(start)} – ${t("ann.ongoing")}`;
  return a.ends_at ? f.formatRange(start, end) : f.format(start);
}

/** Who wrote it: the member's name, else what did. Nothing for automatic ones: the kind says it. */
export function useAuthor(here: AnnotationsHere) {
  const names = useMemberNames(here.org);
  return (a: Annotation): string | null =>
    a.source === "auto"
      ? null
      : ((a.created_by && names.get(a.created_by)) ?? t(`ann.source.${a.source}` as MessageKey));
}

export function AnnotationCard({
  list,
  here,
  ops,
  timeZone,
  onLeave,
}: {
  list: Annotation[];
  here: AnnotationsHere;
  ops: ReturnType<typeof useAnnotationOps>;
  timeZone?: string;
  /** the card's action opens something else in its place */
  onLeave: () => void;
}) {
  const author = useAuthor(here);
  return (
    <ul className="-my-1 flex min-w-0 flex-col divide-y">
      {list.map((a) => {
        const Icon = kindIcon(a.kind);
        const by = author(a);
        const links = annotationLinks(a, here);
        return (
          <li key={a.id} className="flex min-w-0 flex-col gap-1.5 py-2.5 first:pt-0 last:pb-0">
            <div className="flex min-w-0 items-center gap-1.5 text-meta text-muted-foreground">
              <Icon
                aria-hidden
                className="size-3.5 shrink-0"
                style={{ color: colorVar(a.color) }}
              />
              <span className="min-w-0 truncate">
                {t(kindLabelKey(a.kind))}
                {by && ` · ${by}`}
              </span>
              {here.canWrite && (
                <span className="-my-1 ms-auto flex shrink-0">
                  {canEdit(a) && (
                    <Button
                      size="icon-xs"
                      variant="ghost"
                      aria-label={t("ann.edit")}
                      onClick={() => {
                        onLeave();
                        here.write(a);
                      }}
                    >
                      <Pencil aria-hidden />
                    </Button>
                  )}
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-label={t(a.hidden ? "ann.unhide" : "ann.hide")}
                    disabled={ops.pending}
                    onClick={() => (a.hidden ? ops.unhide(a) : ops.hide(a))}
                  >
                    {a.hidden ? <Eye aria-hidden /> : <EyeOff aria-hidden />}
                  </Button>
                  {canDelete(a) && (
                    <Button
                      size="icon-xs"
                      variant="ghost"
                      aria-label={t("ann.delete")}
                      disabled={ops.pending}
                      onClick={() => ops.remove(a)}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  )}
                </span>
              )}
            </div>
            <p className="min-w-0 whitespace-pre-wrap break-words text-body">
              <InlineMarkdown text={a.text} />
            </p>
            <time dateTime={a.starts_at} className="text-meta text-muted-foreground tabular-nums">
              {annotationTime(a, timeZone)}
            </time>
            {links.length > 0 && (
              <div className="flex flex-wrap gap-x-3 gap-y-1 text-meta">
                {links.map((l) =>
                  "newTab" in l ? (
                    <a
                      key={l.id}
                      href={l.href}
                      target="_blank"
                      rel="noreferrer"
                      className="inline-flex items-center gap-1 rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring [&_svg]:size-3"
                    >
                      {l.icon}
                      {l.label}
                    </a>
                  ) : (
                    <Link
                      key={l.id}
                      to={l.href as "/"}
                      className="inline-flex items-center gap-1 rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring [&_svg]:size-3"
                    >
                      {l.icon}
                      {l.label}
                    </Link>
                  ),
                )}
              </div>
            )}
          </li>
        );
      })}
    </ul>
  );
}
