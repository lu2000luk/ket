// The R-19 grant matrix editor (08 §2.5 api-keys row): rows = a permission or a built-in role, columns = the whole
// org, each project (all its environments) and each environment, plus an optional name pattern per row.
import { Plus, Trash2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectGroup,
  SelectGroupLabel,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { PERMISSIONS } from "@/lib/api";
import { type MessageKey, roleLabel, t } from "@/lib/i18n";
import { emptyRow, type GrantRow, MATCHERS, type Matcher, ROLES } from "@/lib/keys";
import type { MeOrg } from "@/lib/session";

// `<resource>:*` wildcards first, then each permission
const RESOURCES = [...new Set(PERMISSIONS.map((p) => p.split(":")[0]))];
const SUBJECTS: { value: string; label: string }[] = [
  ...ROLES.map((r) => ({ value: `role:${r}`, label: t("keys.role_row", { role: roleLabel(r) }) })),
  ...RESOURCES.map((r) => ({ value: `perm:${r}:*`, label: `${r}:*` })),
  ...PERMISSIONS.map((p) => ({ value: `perm:${p}`, label: p })),
];
const SUBJECT_LABEL = new Map(SUBJECTS.map((s) => [s.value, s.label]));

const MATCHER_ITEMS = [
  { value: "", label: t("keys.match_none") },
  ...MATCHERS.map((m) => ({ value: m, label: t(`keys.matcher.${m}` as MessageKey) })),
];

export function GrantEditor({
  org,
  rows,
  onChange,
  disabled,
}: {
  org: MeOrg;
  rows: GrantRow[];
  onChange: (rows: GrantRow[]) => void;
  disabled?: boolean;
}) {
  const set = (i: number, patch: Partial<GrantRow>) =>
    onChange(rows.map((r, j) => (j === i ? { ...r, ...patch } : r)));
  const toggle = (list: string[], id: string, on: boolean) =>
    on ? [...new Set([...list, id])] : list.filter((x) => x !== id);

  return (
    <div className="flex flex-col gap-2">
      <div className="overflow-x-auto rounded-lg border">
        <table className="w-full text-sm" aria-label={t("keys.grants")}>
          <thead className="bg-muted/50 text-muted-foreground text-xs">
            <tr>
              <th scope="col" className="p-2 text-start font-medium">
                {t("keys.grant_subject")}
              </th>
              <th scope="col" className="p-2 font-medium">
                {t("keys.everywhere")}
              </th>
              {org.projects.map((p) => (
                <th
                  key={p.id}
                  scope="colgroup"
                  colSpan={p.environments.length + 1}
                  className="border-s p-2 font-medium"
                >
                  {p.name}
                </th>
              ))}
              <th scope="col" className="border-s p-2 text-start font-medium">
                {t("keys.names")}
              </th>
              <th scope="col">
                <span className="sr-only">{t("security.actions")}</span>
              </th>
            </tr>
            <tr>
              <td />
              <td />
              {org.projects.map((p) => [
                <th key={p.id} scope="col" className="border-s px-2 pb-1 font-normal">
                  {t("keys.all_envs")}
                </th>,
                ...p.environments.map((e) => (
                  <th key={e.id} scope="col" className="px-2 pb-1 font-normal">
                    {e.name}
                  </th>
                )),
              ])}
              <td className="border-s" />
              <td />
            </tr>
          </thead>
          <tbody>
            {rows.map((row, i) => {
              const label = SUBJECT_LABEL.get(row.subject) ?? t("keys.row_n", { n: i + 1 });
              return (
                // biome-ignore lint/suspicious/noArrayIndexKey: rows have no identity of their own
                <tr key={i} className="border-t">
                  <td className="p-2">
                    <Select
                      items={SUBJECTS}
                      value={row.subject || null}
                      onValueChange={(v) => set(i, { subject: String(v ?? "") })}
                      disabled={disabled}
                    >
                      <SelectTrigger
                        aria-label={t("keys.subject_of", { n: i + 1 })}
                        className="min-w-48"
                      >
                        <SelectValue placeholder={t("keys.choose_subject")} />
                      </SelectTrigger>
                      <SelectPopup>
                        <SelectGroup>
                          <SelectGroupLabel>{t("keys.roles")}</SelectGroupLabel>
                          {SUBJECTS.filter((s) => s.value.startsWith("role:")).map((s) => (
                            <SelectItem key={s.value} value={s.value}>
                              {s.label}
                            </SelectItem>
                          ))}
                        </SelectGroup>
                        <SelectGroup>
                          <SelectGroupLabel>{t("keys.permissions")}</SelectGroupLabel>
                          {SUBJECTS.filter((s) => s.value.startsWith("perm:")).map((s) => (
                            <SelectItem key={s.value} value={s.value}>
                              {s.label}
                            </SelectItem>
                          ))}
                        </SelectGroup>
                      </SelectPopup>
                    </Select>
                  </td>
                  <td className="p-2 text-center">
                    <Checkbox
                      checked={row.all}
                      disabled={disabled}
                      onCheckedChange={(c) => set(i, { all: c === true })}
                      aria-label={t("keys.cell", { subject: label, scope: t("keys.everywhere") })}
                    />
                  </td>
                  {org.projects.map((p) => {
                    const prjOn = row.projects.includes(p.id);
                    return [
                      <td key={p.id} className="border-s p-2 text-center">
                        <Checkbox
                          checked={row.all || prjOn}
                          disabled={disabled || row.all}
                          onCheckedChange={(c) =>
                            set(i, { projects: toggle(row.projects, p.id, c === true) })
                          }
                          aria-label={t("keys.cell", {
                            subject: label,
                            scope: t("keys.project_all", { project: p.name }),
                          })}
                        />
                      </td>,
                      ...p.environments.map((e) => (
                        <td key={e.id} className="p-2 text-center">
                          <Checkbox
                            checked={row.all || prjOn || row.envs.includes(e.id)}
                            disabled={disabled || row.all || prjOn}
                            onCheckedChange={(c) =>
                              set(i, { envs: toggle(row.envs, e.id, c === true) })
                            }
                            aria-label={t("keys.cell", {
                              subject: label,
                              scope: `${p.name} · ${e.name}`,
                            })}
                          />
                        </td>
                      )),
                    ];
                  })}
                  <td className="border-s p-2">
                    <div className="flex min-w-64 gap-2">
                      <Select
                        items={MATCHER_ITEMS}
                        value={row.matcher}
                        onValueChange={(v) => set(i, { matcher: (v ?? "") as Matcher | "" })}
                        disabled={disabled}
                      >
                        <SelectTrigger
                          aria-label={t("keys.matcher_of", { n: i + 1 })}
                          className="min-w-28"
                        >
                          <SelectValue />
                        </SelectTrigger>
                        <SelectPopup>
                          {MATCHER_ITEMS.map((m) => (
                            <SelectItem key={m.value} value={m.value}>
                              {m.label}
                            </SelectItem>
                          ))}
                        </SelectPopup>
                      </Select>
                      <Input
                        value={row.patterns}
                        disabled={disabled || !row.matcher}
                        placeholder="checkout-*"
                        onChange={(e) => set(i, { patterns: e.target.value })}
                        aria-label={t("keys.patterns_of", { n: i + 1 })}
                      />
                    </div>
                  </td>
                  <td className="p-2">
                    <Button
                      variant="ghost"
                      size="icon-sm"
                      disabled={disabled}
                      onClick={() => onChange(rows.filter((_, j) => j !== i))}
                      aria-label={t("keys.remove_row", { n: i + 1 })}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
      <div>
        <Button
          variant="outline"
          size="sm"
          disabled={disabled}
          onClick={() => onChange([...rows, emptyRow()])}
        >
          <Plus aria-hidden />
          {t("keys.add_row")}
        </Button>
      </div>
    </div>
  );
}
