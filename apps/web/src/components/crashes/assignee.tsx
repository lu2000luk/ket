// Issue assignees: names from `members.list` when the caller may read members (org owner/admin), else the
// `mem_` id; "you" for the signed-in member. The picker sends a member id (or a typed email) to `issues.update`.
import { type FormEvent, useState } from "react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Picker } from "@/components/ui/picker";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can, type MeOrg } from "@/lib/session";

interface MemberRow {
  id: string;
  email: string;
  name: string | null;
  disabled?: boolean;
}

function useMemberList(org: MeOrg): MemberRow[] {
  const q = useOpQuery<{ members: MemberRow[] }>(
    "members.list",
    { org_id: org.id, limit: 200 },
    { enabled: can(org, "members:read"), staleTime: 300_000 },
  );
  return q.data?.members ?? [];
}

export function useMemberNames(org: MeOrg): Map<string, string> {
  return new Map(useMemberList(org).map((m) => [m.id, m.name || m.email]));
}

export function assigneeLabel(id: string | null, meId: string, names: Map<string, string>) {
  if (!id) return null;
  if (id === meId) return t("issues.you");
  return names.get(id) ?? id;
}

/**
 * Assign to me, to a member or unassign. With `members:read` the members are a picker (the shared one: filter
 * focused, Enter picks); without it a typed member id or email.
 */
export function AssigneePicker({
  org,
  meId,
  current,
  onAssign,
  pending,
}: {
  org: MeOrg;
  meId: string;
  current: string | null;
  onAssign: (assignee: string | null) => void;
  pending?: boolean;
}) {
  const members = useMemberList(org).filter((m) => !m.disabled);
  const [value, setValue] = useState("");
  function submit(e: FormEvent) {
    e.preventDefault();
    const v = value.trim();
    if (!v) return;
    onAssign(v);
    setValue("");
  }
  return (
    <div className="flex flex-col gap-2">
      {members.length > 0 ? (
        <Picker
          label={t("issues.assign_to")}
          placeholder={t("issues.assign_to")}
          options={members.map((m) => ({
            value: m.id,
            label: m.id === meId ? `${m.name || m.email} (${t("issues.you")})` : m.name || m.email,
            hint: m.name ? m.email : undefined,
          }))}
          value={current}
          disabled={pending}
          onChange={(id) => id && id !== current && onAssign(id)}
        />
      ) : (
        <form className="flex gap-2" onSubmit={submit}>
          <Input
            aria-label={t("issues.assign_to")}
            placeholder={t("issues.assign_placeholder")}
            value={value}
            maxLength={320}
            onChange={(e) => setValue(e.target.value)}
          />
          <Button type="submit" variant="outline" loading={pending}>
            {t("issues.assign")}
          </Button>
        </form>
      )}
      <div className="flex flex-wrap gap-2">
        {current !== meId && (
          <Button size="sm" variant="ghost" disabled={pending} onClick={() => onAssign(meId)}>
            {t("issues.assign_me")}
          </Button>
        )}
        {current && (
          <Button size="sm" variant="ghost" disabled={pending} onClick={() => onAssign(null)}>
            {t("issues.unassign")}
          </Button>
        )}
      </div>
    </div>
  );
}
