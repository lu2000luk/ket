// The branch map of a git source (14 §7.1): which forge branch is which environment or branch of Ket, first match
// wins. Rows with an empty forge branch are left out when saved (`cleanMap`).
import { ArrowDown, ArrowRight, ArrowUp, Plus, Trash2 } from "lucide-react";
import { useId } from "react";
import { useScope } from "@/components/scripts/parts";
import { ActionMenu } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { type MapRow, mapTarget } from "@/lib/forges";
import { t } from "@/lib/i18n";

/** The rows as the API takes them. */
export function cleanMap(rows: MapRow[]): MapRow[] {
  return rows.flatMap((r): MapRow[] => {
    const forge = r.forge?.trim();
    if (!forge) return [];
    if (r.env)
      return [
        {
          forge,
          env: r.env,
          ...(r.auto_deploy ? { auto_deploy: r.auto_deploy } : {}),
          ...(r.auto_deploy === "canary" && r.canary_percent
            ? { canary_percent: r.canary_percent }
            : {}),
        },
      ];
    return [{ forge, local: r.local?.trim() || (forge.includes("*") ? "$1" : forge) }];
  });
}

const BRANCH = "branch";

export function BranchMap({
  rows,
  onChange,
  disabled,
  sample = [],
}: {
  rows: MapRow[];
  onChange: (rows: MapRow[]) => void;
  disabled?: boolean;
  /** branches the forge has: where each lands is shown under the map */
  sample?: string[];
}) {
  const { project } = useScope();
  const id = useId();
  const set = (i: number, r: Partial<MapRow>) =>
    onChange(rows.map((x, k) => (k === i ? { ...x, ...r } : x)));
  const move = (i: number, by: number) => {
    const next = [...rows];
    [next[i], next[i + by]] = [next[i + by], next[i]];
    onChange(next);
  };
  const clean = cleanMap(rows);
  const modes = [
    { value: "stable", label: t("forge.deploys") },
    { value: "canary", label: t("forge.deploys_canary") },
    { value: "off", label: t("forge.deploys_ask") },
  ];
  return (
    <fieldset className="flex min-w-0 flex-col gap-2" aria-labelledby={id} disabled={disabled}>
      <legend id={id} className="mb-2 font-medium text-muted-foreground text-sm/4">
        {t("forge.branch_map")}
      </legend>
      {rows.map((r, i) => {
        const targets = [
          ...project.environments.map((e) => ({
            value: `env:${e.slug}`,
            label: t("forge.to_env", { env: e.slug }),
          })),
          ...(r.forge?.includes("*") || r.env === "$1"
            ? [{ value: "env:$1", label: t("forge.to_env_named") }]
            : []),
          { value: BRANCH, label: t("forge.to_branch") },
        ];
        return (
          <div
            // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional, the first match wins
            key={i}
            // the same columns in every row, whatever its last field is
            className="flex min-w-0 flex-wrap items-center gap-2 transition-[opacity,translate] spring-gentle starting:-translate-y-1 starting:opacity-0 sm:grid sm:grid-cols-[minmax(0,1fr)_1rem_11rem_14rem_2rem]"
          >
            <Input
              aria-label={t("forge.row_forge", { n: i + 1 })}
              className="min-w-32 flex-1 font-mono sm:min-w-0"
              placeholder="release/*"
              value={r.forge ?? ""}
              disabled={disabled}
              onChange={(e) => set(i, { forge: e.target.value })}
            />
            <ArrowRight aria-hidden className="size-4 shrink-0 text-gray-600" />
            <Select
              items={targets}
              value={r.env ? `env:${r.env}` : BRANCH}
              disabled={disabled}
              onValueChange={(v) =>
                set(
                  i,
                  v === BRANCH
                    ? { env: undefined, auto_deploy: undefined, canary_percent: undefined }
                    : { env: String(v).slice(4), local: undefined },
                )
              }
            >
              <SelectTrigger
                aria-label={t("forge.row_target", { n: i + 1 })}
                className="w-44 min-w-0"
              >
                <SelectValue />
              </SelectTrigger>
              <SelectPopup>
                {targets.map((o) => (
                  <SelectItem key={o.value} value={o.value}>
                    {o.label}
                  </SelectItem>
                ))}
              </SelectPopup>
            </Select>
            <span className="flex w-56 min-w-0 gap-2">
              {r.env ? (
                <Select
                  items={modes}
                  value={r.auto_deploy ?? "stable"}
                  disabled={disabled}
                  onValueChange={(v) => set(i, { auto_deploy: v as MapRow["auto_deploy"] })}
                >
                  <SelectTrigger
                    aria-label={t("forge.row_deploy", { n: i + 1 })}
                    className="min-w-0 flex-1"
                  >
                    <SelectValue />
                  </SelectTrigger>
                  <SelectPopup>
                    {modes.map((o) => (
                      <SelectItem key={o.value} value={o.value}>
                        {o.label}
                      </SelectItem>
                    ))}
                  </SelectPopup>
                </Select>
              ) : (
                <Input
                  aria-label={t("forge.row_local", { n: i + 1 })}
                  className="min-w-0 flex-1 font-mono"
                  placeholder={r.forge?.includes("*") ? "$1" : r.forge || "main"}
                  value={r.local ?? ""}
                  disabled={disabled}
                  onChange={(e) => set(i, { local: e.target.value })}
                />
              )}
              {r.auto_deploy === "canary" && (
                <Input
                  type="number"
                  min={1}
                  max={100}
                  aria-label={t("forge.row_percent", { n: i + 1 })}
                  className="w-16 shrink-0 transition-[opacity,scale] spring-bouncy starting:scale-90 starting:opacity-0"
                  placeholder="10"
                  value={r.canary_percent ?? ""}
                  disabled={disabled}
                  onChange={(e) => set(i, { canary_percent: Number(e.target.value) || undefined })}
                />
              )}
            </span>
            {!disabled && (
              <ActionMenu
                size="icon-sm"
                label={t("forge.row_more", { n: i + 1 })}
                actions={[
                  i > 0 && {
                    id: "up",
                    label: t("forge.row_up"),
                    icon: <ArrowUp aria-hidden />,
                    onSelect: () => move(i, -1),
                  },
                  i < rows.length - 1 && {
                    id: "down",
                    label: t("forge.row_down"),
                    icon: <ArrowDown aria-hidden />,
                    onSelect: () => move(i, 1),
                  },
                  {
                    id: "remove",
                    label: t("forge.row_remove"),
                    icon: <Trash2 aria-hidden />,
                    onSelect: () => onChange(rows.filter((_, k) => k !== i)),
                  },
                ]}
              />
            )}
          </div>
        );
      })}
      {rows.length === 0 && (
        <p className="text-body text-muted-foreground">{t("forge.map_default")}</p>
      )}
      {!disabled && rows.length < 50 && (
        <Button
          type="button"
          size="sm"
          variant="outline"
          className="self-start"
          onClick={() => onChange([...rows, { forge: "" }])}
        >
          <Plus aria-hidden />
          {t("forge.row_add")}
        </Button>
      )}
      {clean.length > 0 && sample.length > 0 && (
        <ul className="flex flex-col gap-0.5 pt-1 text-meta" aria-label={t("forge.map_result")}>
          {sample.slice(0, 5).map((b) => {
            const to = mapTarget(clean, b);
            return (
              <li key={b} className="flex min-w-0 gap-1.5">
                <span className="min-w-0 truncate font-mono">{b}</span>
                <span aria-hidden className="text-gray-600">
                  →
                </span>
                <span className="min-w-0 truncate text-muted-foreground">
                  {!to ? (
                    t("forge.not_followed")
                  ) : to.env ? (
                    t("forge.to_env", { env: to.env })
                  ) : (
                    <span className="font-mono">{to.local}</span>
                  )}
                </span>
              </li>
            );
          })}
        </ul>
      )}
    </fieldset>
  );
}
