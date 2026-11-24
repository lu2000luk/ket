// Issue assignees: names from `members.list` when the caller may read members (org owner/admin), else the
// `mem_` id; "you" for the signed-in member. The picker sends a member id or email to `issues.update`.
import { type FormEvent, useState } from "react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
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

/** Assign to me, to a member (id or email; a datalist of members when readable) or unassign. */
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
  const listId = `assignees-${org.id}`;
  function submit(e: FormEvent) {
    e.preventDefault();
    const v = value.trim();
    if (!v) return;
    // a picked name from the datalist resolves to its member id
    const m = members.find((x) => x.email === v || x.name === v || x.id === v);
    onAssign(m?.id ?? v);
    setValue("");
  }
  return (
    <div className="flex flex-col gap-2">
      <form className="flex gap-2" onSubmit={submit}>
        <Input
          aria-label={t("issues.assign_to")}
          placeholder={t("issues.assign_placeholder")}
          value={value}
          maxLength={320}
          list={members.length ? listId : undefined}
          onChange={(e) => setValue(e.target.value)}
        />
        {members.length > 0 && (
          <datalist id={listId}>
            {members.map((m) => (
              <option key={m.id} value={m.email}>
                {m.name ?? m.email}
              </option>
            ))}
          </datalist>
        )}
        <Button type="submit" variant="outline" loading={pending}>
          {t("issues.assign")}
        </Button>
      </form>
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
