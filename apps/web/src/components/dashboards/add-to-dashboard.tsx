// "Add to dashboard" for a saved insight (the insights list and the builder): pick a dashboard or name a new one,
// show it as a chart or as one number, then `dashboards.add_tile` (or `dashboards.create` with the tile).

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

const NEW = "__new__";

export function AddToDashboardDialog({
  insight,
  projectId,
  onClose,
}: {
  insight: Pick<SavedInsight, "id" | "name" | "query"> | null;
  projectId: string;
  onClose: () => void;
}) {
  const list = useOpQuery<{ dashboards: Dashboard[] }>(
    "dashboards.list",
    { project_id: projectId, limit: 200 },
    { enabled: !!insight },
  );
  const dashboards = list.data?.dashboards ?? [];
  const [picked, setPicked] = useState<string | null>(null);
  const [name, setName] = useState("");
  const [as, setAs] = useState<TileType>("insight");
  const target = picked ?? dashboards[0]?.id ?? NEW;
  const add = useOpMutation<Dashboard>("dashboards.add_tile");
  const create = useOpMutation<Dashboard>("dashboards.create");
  const pending = add.isPending || create.isPending;
  const error = add.error ?? create.error;

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!insight) return;
    const tile = { type: as, insight_id: insight.id };
    const d =
      target === NEW
        ? await create.mutateAsync({ project_id: projectId, name: name.trim(), tiles: [tile] })
        : await add.mutateAsync({ project_id: projectId, id: target, tile });
    toast.success(t("dash.added_to", { name: d.name }));
    close();
  }

  function close() {
    setPicked(null);
    setName("");
    setAs("insight");
    add.reset();
    create.reset();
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
                  autoFocus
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
              disabled={list.isPending || (target === NEW && !name.trim())}
            >
              {t("dash.add")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
