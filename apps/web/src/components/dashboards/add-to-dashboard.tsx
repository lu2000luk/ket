// "Add to dashboard" for a saved insight (the insights list, the builder, the SQL editor): pick a dashboard or name a
// new one, show it as a chart or as one number, then `dashboards.add_tile` (or `dashboards.create` with the tile).
// An unsaved query (the SQL editor's result) is saved as an insight first (`insights.create`) under the name given.

import { useNavigate, useParams } from "@tanstack/react-router";
import { Plus } from "lucide-react";
import { type FormEvent, useState } from "react";
import { EntityIcon } from "@/components/icons/entity-icon";
import { ChoiceField } from "@/components/insights/fields";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { useOpMutation, useOpQuery } from "@/lib/api";
import type { Dashboard, TileType } from "@/lib/dashboards";
import { t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import { errorMessage, toast } from "@/lib/toast";

/** A saved insight, or (no `id`) a query to save as one when it is added. */
export type DashboardCandidate = Pick<SavedInsight, "name" | "query"> & { id?: string };

const NEW = "__new__";

export function AddToDashboardDialog({
  insight,
  projectId,
  viz,
  onClose,
}: {
  insight: DashboardCandidate | null;
  projectId: string;
  /** the tile's own chart, drawn instead of the insight's saved one (chart changes not saved yet) */
  viz?: Record<string, unknown>;
  onClose: () => void;
}) {
  const navigate = useNavigate();
  const params = useParams({ strict: false }) as { org?: string; project?: string; env?: string };
  const list = useOpQuery<{ dashboards: Dashboard[] }>(
    "dashboards.list",
    { project_id: projectId, limit: 200 },
    { enabled: !!insight },
  );
  const dashboards = list.data?.dashboards ?? [];
  const [picked, setPicked] = useState<string | null>(null);
  const [name, setName] = useState("");
  const [insightName, setInsightName] = useState("");
  const [as, setAs] = useState<TileType>("insight");
  const target = picked ?? dashboards[0]?.id ?? NEW;
  const add = useOpMutation<Dashboard>("dashboards.add_tile");
  const create = useOpMutation<Dashboard>("dashboards.create");
  const save = useOpMutation<SavedInsight>("insights.create");
  // a retry after a failed tile write reuses the insight saved by the first attempt
  const [savedId, setSavedId] = useState<string | null>(null);
  const pending = add.isPending || create.isPending || save.isPending;
  const error = add.error ?? create.error ?? save.error;
  const unsaved = !!insight && !insight.id;

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!insight) return;
    let id = insight.id ?? savedId;
    if (!id) {
      const i = await save.mutateAsync({
        project_id: projectId,
        name: insightName.trim(),
        query: insight.query,
      });
      id = i.id;
      setSavedId(id);
    }
    const tile = { type: as, insight_id: id, ...(viz && as === "insight" ? { viz } : {}) };
    const d =
      target === NEW
        ? await create.mutateAsync({ project_id: projectId, name: name.trim(), tiles: [tile] })
        : await add.mutateAsync({ project_id: projectId, id: target, tile });
    const { org, project, env } = params;
    if (org && project && env)
      toast.action(t("dash.added_to", { name: d.name }), t("dash.open_dashboard"), () =>
        navigate({ href: `/${org}/${project}/${env}/dashboards/${d.id}` }),
      );
    else toast.success(t("dash.added_to", { name: d.name }));
    close();
  }

  function close() {
    setPicked(null);
    setName("");
    setInsightName("");
    setSavedId(null);
    setAs("insight");
    add.reset();
    create.reset();
    save.reset();
    onClose();
  }

  return (
    <Dialog open={!!insight} onOpenChange={(o) => !o && close()}>
      <DialogPopup className="max-w-md">
        <form onSubmit={(e) => void submit(e).catch(() => {})}>
          <DialogHeader>
            <DialogTitle>{t("dash.add_to")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            {unsaved && !savedId && (
              <Field>
                <FieldLabel>{t("dash.insight_name")}</FieldLabel>
                <Input
                  value={insightName}
                  onChange={(e) => setInsightName(e.target.value)}
                  required
                  maxLength={200}
                  autoFocus
                />
              </Field>
            )}
            <ChoiceField
              label={t("dash.dashboard")}
              value={target}
              options={[
                ...dashboards.map((d) => ({
                  value: d.id,
                  label: d.name,
                  icon: <EntityIcon icon={d.icon} kind="dashboard" />,
                })),
                { value: NEW, label: t("dash.new_ellipsis"), icon: <Plus aria-hidden /> },
              ]}
              onChange={setPicked}
            />
            {target === NEW && (
              <Field>
                <FieldLabel>{t("dash.name")}</FieldLabel>
                <Input
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  required
                  maxLength={200}
                  autoFocus={!unsaved}
                />
              </Field>
            )}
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
            {error && (
              <p role="alert" className="text-destructive-foreground text-sm">
                {errorMessage(error)}
              </p>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button
              type="submit"
              loading={pending}
              disabled={
                list.isPending ||
                (target === NEW && !name.trim()) ||
                (unsaved && !savedId && !insightName.trim())
              }
            >
              {t("dash.add")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
