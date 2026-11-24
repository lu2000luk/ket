// Issue building blocks shared by the issue list (bulk) and the issue page (06 §2.7.1): status / substatus /
// priority badges and the resolve / ignore / reopen actions, which hand `issues.update`-shaped changes to the caller.
import { CheckCircle2, ChevronDown, EyeOff, RotateCcw } from "lucide-react";
import { type FormEvent, useState } from "react";
import { Choice } from "@/components/data/parts";
import { StatusBadge, toneFromVariant } from "@/components/status-badge";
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
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import {
  effectivePriority,
  type Issue,
  priorityVariant,
  statusVariant,
  substatusVariant,
} from "@/lib/crashes";
import { type MessageKey, t } from "@/lib/i18n";

/** The workflow fields of `issues.update` / `issues.bulk_update`. */
export interface IssueChanges {
  status?: "unresolved" | "resolved" | "ignored";
  resolution?: { mode: "now" | "in_release" | "in_next_release"; release?: string };
  ignore?: {
    mode: "forever" | "until_count" | "until_date" | "until_users";
    count?: number;
    until?: string;
    window_s?: number;
  };
  assignee?: string | null;
  priority_override?: number | null;
}

export function PriorityBadge({ issue }: { issue: Pick<Issue, "priority" | "priority_override"> }) {
  const p = effectivePriority(issue);
  return (
    <StatusBadge
      tone={toneFromVariant(priorityVariant(p))}
      label={t("issues.priority_n", { n: p })}
      title={
        issue.priority_override != null ? t("issues.priority_manual") : t("issues.priority_auto")
      }
    />
  );
}

/** Substatus while unresolved (new, regressed…), else the status; one badge, tone from the state. */
export function StateBadge({ issue }: { issue: Pick<Issue, "status" | "substatus"> }) {
  return issue.status === "unresolved" ? (
    <StatusBadge
      tone={toneFromVariant(substatusVariant(issue.substatus))}
      label={t(`issues.substatus_${issue.substatus}` as MessageKey)}
    />
  ) : (
    <StatusBadge
      tone={toneFromVariant(statusVariant(issue.status))}
      label={t(`issues.status_${issue.status}` as MessageKey)}
    />
  );
}

export function IssueBadges({ issue }: { issue: Issue }) {
  return (
    <>
      <PriorityBadge issue={issue} />
      <StatusBadge
        tone={toneFromVariant(statusVariant(issue.status))}
        label={t(`issues.status_${issue.status}` as MessageKey)}
      />
      {issue.status === "unresolved" && (
        <StatusBadge
          tone={toneFromVariant(substatusVariant(issue.substatus))}
          label={t(`issues.substatus_${issue.substatus}` as MessageKey)}
        />
      )}
      {issue.overflow && <StatusBadge tone="warning" label={t("issues.overflow")} />}
    </>
  );
}

/** One line on why a resolved / ignored issue is in that state. */
export function stateNote(i: Issue): string | null {
  if (i.status === "resolved") {
    const r = i.resolution;
    if (r?.mode === "in_release" && r.release)
      return t("issues.resolved_in", { release: r.release });
    if (r?.mode === "in_next_release")
      return t("issues.resolved_next", { release: r.release ?? "—" });
    return t("issues.resolved_now");
  }
  if (i.status === "ignored") {
    const c = i.ignore_condition;
    if (c?.mode === "until_count") return t("issues.ignored_count", { n: c.count ?? 0 });
    if (c?.mode === "until_users") return t("issues.ignored_users", { n: c.count ?? 0 });
    if (c?.mode === "until_date" && c.until)
      return t("issues.ignored_date", { at: new Date(c.until).toLocaleString() });
    return t("issues.ignored_forever");
  }
  return null;
}

type Dialogs = null | "release" | "ignore";

export function StatusActions({
  status,
  onChange,
  pending,
  size = "default",
}: {
  /** the issue's status; undefined for a bulk selection (every action shown) */
  status?: Issue["status"];
  onChange: (changes: IssueChanges) => void;
  pending?: boolean;
  size?: "default" | "sm";
}) {
  const [open, setOpen] = useState<Dialogs>(null);
  return (
    <>
      {status !== "resolved" && (
        <div className="flex">
          <Button
            size={size}
            className="rounded-e-none"
            loading={pending}
            onClick={() => onChange({ status: "resolved", resolution: { mode: "now" } })}
          >
            <CheckCircle2 aria-hidden />
            {t("issues.resolve")}
          </Button>
          <Menu>
            <MenuTrigger
              render={
                <Button
                  size={size}
                  className="rounded-s-none border-s border-s-primary-foreground/20 px-2"
                  aria-label={t("issues.resolve_options")}
                  disabled={pending}
                />
              }
            >
              <ChevronDown aria-hidden />
            </MenuTrigger>
            <MenuPopup align="end">
              <MenuItem
                onClick={() =>
                  onChange({ status: "resolved", resolution: { mode: "in_next_release" } })
                }
              >
                {t("issues.resolve_next")}
              </MenuItem>
              <MenuItem onClick={() => setOpen("release")}>{t("issues.resolve_in")}</MenuItem>
            </MenuPopup>
          </Menu>
        </div>
      )}
      {status !== "ignored" && (
        <Menu>
          <MenuTrigger render={<Button size={size} variant="outline" disabled={pending} />}>
            <EyeOff aria-hidden />
            {t("issues.ignore")}
            <ChevronDown aria-hidden />
          </MenuTrigger>
          <MenuPopup align="end">
            <MenuItem onClick={() => onChange({ status: "ignored", ignore: { mode: "forever" } })}>
              {t("issues.ignore_forever")}
            </MenuItem>
            <MenuSeparator />
            <MenuItem onClick={() => setOpen("ignore")}>{t("issues.ignore_until")}</MenuItem>
          </MenuPopup>
        </Menu>
      )}
      {status !== "unresolved" && (
        <Button
          size={size}
          variant="outline"
          disabled={pending}
          onClick={() => onChange({ status: "unresolved" })}
        >
          <RotateCcw aria-hidden />
          {t("issues.reopen")}
        </Button>
      )}
      <ResolveInRelease
        open={open === "release"}
        onOpenChange={(o) => setOpen(o ? "release" : null)}
        onSubmit={(release) => {
          setOpen(null);
          onChange({ status: "resolved", resolution: { mode: "in_release", release } });
        }}
      />
      <IgnoreUntil
        open={open === "ignore"}
        onOpenChange={(o) => setOpen(o ? "ignore" : null)}
        onSubmit={(ignore) => {
          setOpen(null);
          onChange({ status: "ignored", ignore });
        }}
      />
    </>
  );
}

function ResolveInRelease({
  open,
  onOpenChange,
  onSubmit,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  onSubmit: (release: string) => void;
}) {
  const [release, setRelease] = useState("");
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-md">
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (release.trim()) onSubmit(release.trim());
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("issues.resolve_in")}</DialogTitle>
            <DialogDescription>{t("issues.resolve_in_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("crashes.release")}</FieldLabel>
              <Input
                value={release}
                maxLength={200}
                required
                placeholder={t("crashes.release_placeholder")}
                onChange={(e) => setRelease(e.target.value)}
                autoFocus
              />
            </Field>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit">{t("issues.resolve")}</Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

const IGNORE_MODES = ["until_count", "until_users", "until_date"] as const;
// datetime-local wants local wall time without zone
const localNow = (plusDays: number) => {
  const d = new Date(Date.now() + plusDays * 86_400_000);
  return new Date(d.getTime() - d.getTimezoneOffset() * 60_000).toISOString().slice(0, 16);
};

function IgnoreUntil({
  open,
  onOpenChange,
  onSubmit,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  onSubmit: (ignore: NonNullable<IssueChanges["ignore"]>) => void;
}) {
  const [mode, setMode] = useState<(typeof IGNORE_MODES)[number]>("until_count");
  const [count, setCount] = useState("100");
  const [windowH, setWindowH] = useState("");
  const [until, setUntil] = useState(() => localNow(7));

  function submit(e: FormEvent) {
    e.preventDefault();
    if (mode === "until_date") return onSubmit({ mode, until: new Date(until).toISOString() });
    const n = Math.max(1, Math.round(Number(count)));
    const w = Math.round(Number(windowH) * 3600);
    onSubmit({ mode, count: n, ...(w >= 60 ? { window_s: Math.min(w, 2_592_000) } : {}) });
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup className="max-w-md">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("issues.ignore_until")}</DialogTitle>
            <DialogDescription>{t("issues.ignore_until_body")}</DialogDescription>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("issues.ignore_condition")}</FieldLabel>
              <Choice
                label={t("issues.ignore_condition")}
                value={mode}
                options={IGNORE_MODES.map((m) => ({
                  value: m,
                  label: t(`issues.ignore_${m}` as MessageKey),
                }))}
                onChange={(v) => setMode(v as typeof mode)}
              />
            </Field>
            {mode === "until_date" ? (
              <Field>
                <FieldLabel>{t("issues.ignore_date")}</FieldLabel>
                <Input
                  type="datetime-local"
                  required
                  value={until}
                  onChange={(e) => setUntil(e.target.value)}
                />
              </Field>
            ) : (
              <>
                <Field>
                  <FieldLabel>
                    {mode === "until_users"
                      ? t("issues.ignore_users_n")
                      : t("issues.ignore_count_n")}
                  </FieldLabel>
                  <Input
                    type="number"
                    min={1}
                    required
                    value={count}
                    onChange={(e) => setCount(e.target.value)}
                  />
                </Field>
                <Field>
                  <FieldLabel>{t("issues.ignore_window")}</FieldLabel>
                  <Input
                    type="number"
                    min={0}
                    max={720}
                    step="any"
                    value={windowH}
                    onChange={(e) => setWindowH(e.target.value)}
                  />
                  <FieldDescription>{t("issues.ignore_window_help")}</FieldDescription>
                </Field>
              </>
            )}
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
            <Button type="submit">{t("issues.ignore")}</Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
