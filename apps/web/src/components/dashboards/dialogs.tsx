// The dashboard's dialogs: pick a saved insight for a new tile (chart or number), and write a text tile.

import { Search } from "lucide-react";
import { type FormEvent, useState } from "react";
import { EntityIcon } from "@/components/icons/entity-icon";
import { KindLabel } from "@/components/insights/kinds";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Textarea } from "@/components/ui/textarea";
import type { TileType } from "@/lib/dashboards";
import { formatAgo, t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import { cn } from "@/lib/utils";

export function InsightPickerDialog({
  open,
  insights,
  onClose,
  onPick,
}: {
  open: boolean;
  insights: SavedInsight[];
  onClose: () => void;
  onPick: (v: { insight: SavedInsight; type: TileType }) => Promise<unknown>;
}) {
  const [search, setSearch] = useState("");
  const [picked, setPicked] = useState<string | null>(null);
  const [as, setAs] = useState<TileType>("insight");
  const [busy, setBusy] = useState(false);
  const needle = search.trim().toLowerCase();
  const rows = insights.filter((i) => !needle || i.name.toLowerCase().includes(needle));
  const chosen = insights.find((i) => i.id === picked);

  function close() {
    setSearch("");
    setPicked(null);
    setAs("insight");
    onClose();
  }

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!chosen) return;
    setBusy(true);
    try {
      await onPick({
        insight: chosen,
        type:
          as === "insight" && chosen.query.kind === "sql" && chosen.query.transform ? "view" : as,
      });
      close();
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open={open} onOpenChange={(o) => !o && close()}>
      <DialogPopup className="max-w-lg">
        <form onSubmit={(e) => void submit(e).catch(() => {})}>
          <DialogHeader>
            <DialogTitle>{t("dash.add_insight")}</DialogTitle>
            <DialogDescription>{t("dash.add_insight_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            <div className="relative">
              <Search
                aria-hidden
                className="-translate-y-1/2 pointer-events-none absolute start-2.5 top-1/2 z-10 size-4 text-muted-foreground"
              />
              <Input
                type="search"
                aria-label={t("insights.search")}
                placeholder={t("insights.search_placeholder")}
                className="ps-8"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
                autoFocus
              />
            </div>
            <div
              role="radiogroup"
              aria-label={t("dash.insight")}
              className="flex max-h-72 flex-col overflow-auto rounded-xl border"
            >
              {rows.length === 0 ? (
                <p className="px-3 py-6 text-center text-muted-foreground text-sm">
                  {insights.length === 0 ? t("dash.no_insights") : t("insights.none_match")}
                </p>
              ) : (
                rows.map((i) => (
                  // biome-ignore lint/a11y/useSemanticElements: a rich row (name, age, kind) acting as one radio of the list
                  <button
                    key={i.id}
                    type="button"
                    role="radio"
                    aria-checked={picked === i.id}
                    onClick={() => setPicked(i.id)}
                    className={cn(
                      "flex min-h-10 items-center gap-3 border-b px-3 py-1.5 text-start outline-none last:border-0 hover:bg-muted focus-visible:bg-muted focus-visible:shadow-[inset_2px_0_0_var(--color-brand)]",
                      picked === i.id && "bg-brand-subtle hover:bg-brand-subtle",
                    )}
                  >
                    <EntityIcon icon={i.icon} kind="insight" />
                    <span className="flex min-w-0 flex-1 flex-col">
                      <span className="truncate font-medium text-body">{i.name}</span>
                      <span className="text-meta text-muted-foreground">
                        {formatAgo(i.updated_at)}
                      </span>
                    </span>
                    <KindLabel kind={i.query.kind} className="shrink-0 text-meta" />
                  </button>
                ))
              )}
            </div>
            <div className="flex flex-col gap-1">
              <span className="text-muted-foreground text-xs">{t("dash.show_as")}</span>
              <SegmentedControl size="sm" aria-label={t("dash.show_as")}>
                {(["insight", "stat"] as const).map((v) => (
                  <SegmentedControlItem
                    key={v}
                    aria-pressed={as === v}
                    data-pressed={as === v ? "" : undefined}
                    onClick={() => setAs(v)}
                  >
                    {t(`dash.as_${v}`)}
                  </SegmentedControlItem>
                ))}
              </SegmentedControl>
            </div>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" disabled={!chosen} loading={busy}>
              {t("dash.add")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

export function TextTileDialog({
  open,
  initial,
  onClose,
  onSave,
}: {
  open: boolean;
  initial?: { title?: string; text?: string };
  onClose: () => void;
  onSave: (v: { title: string; text: string }) => Promise<unknown>;
}) {
  const [busy, setBusy] = useState(false);

  async function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    setBusy(true);
    try {
      await onSave({
        title: String(f.get("title") ?? "").trim(),
        text: String(f.get("text") ?? ""),
      });
      onClose();
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open={open} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-lg">
        <form onSubmit={(e) => void submit(e).catch(() => {})}>
          <DialogHeader>
            <DialogTitle>{initial ? t("dash.edit_text") : t("dash.add_text")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>
                {t("dash.tile_title")}{" "}
                <span className="font-normal text-muted-foreground">{t("dash.optional")}</span>
              </FieldLabel>
              <Input name="title" defaultValue={initial?.title ?? ""} maxLength={200} />
            </Field>
            <Field>
              <FieldLabel>{t("dash.text")}</FieldLabel>
              <Textarea
                name="text"
                rows={8}
                required
                maxLength={10_000}
                defaultValue={initial?.text ?? ""}
                className="font-mono"
                autoFocus
              />
              <FieldDescription>{t("dash.text_help")}</FieldDescription>
            </Field>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit" loading={busy}>
              {t("common.save")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

/** A new inline query tile (15 §5.1): a KetQL query drawn as a SQL insight, without saving one. */
export function QueryTileDialog({
  open,
  onClose,
  onSave,
}: {
  open: boolean;
  onClose: () => void;
  onSave: (v: { title: string; query: string }) => void;
}) {
  function submit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    const f = new FormData(e.currentTarget);
    onSave({
      title: String(f.get("title") ?? "").trim(),
      query: String(f.get("query") ?? "").trim(),
    });
    onClose();
  }

  return (
    <Dialog open={open} onOpenChange={(o) => !o && onClose()}>
      <DialogPopup className="max-w-xl">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("views.add_query")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>
                {t("dash.tile_title")}{" "}
                <span className="font-normal text-muted-foreground">{t("dash.optional")}</span>
              </FieldLabel>
              <Input name="title" maxLength={200} />
            </Field>
            <Field>
              <FieldLabel>{t("views.query_ketql")}</FieldLabel>
              <Textarea
                name="query"
                rows={8}
                required
                maxLength={20_000}
                placeholder="SELECT event, count() AS n FROM events GROUP BY event ORDER BY n DESC LIMIT 10"
                className="font-mono"
                autoFocus
              />
              <FieldDescription>{t("views.query_help")}</FieldDescription>
            </Field>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit">{t("views.add_tile_button")}</Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
