// A member's glass icon from only their id (DESIGN.md "Avatars and entity icons"): the display name and email come
// from the org's `members.list` (the same query and input the members page, issue assignees and feedback use, so
// TanStack Query serves it from cache), then the seed is `personSeed` like everywhere else, so one person has one
// icon. The id is the seed only for a member the list does not have (deleted) or when members are not readable.
import { PersonAvatar } from "@/components/ui/avatar";
import { useOpQuery } from "@/lib/api";
import { can, type MeOrg } from "@/lib/session";

interface MemberRow {
  id: string;
  email: string;
  name: string | null;
}

/** `{ name, email, id }` of a member for `personSeed`; just `{ id }` when unknown. */
export function useMember(
  org: MeOrg,
  id: string | null | undefined,
): MemberRow | { id: string } | null {
  const q = useOpQuery<{ members: MemberRow[] }>(
    "members.list",
    { org_id: org.id, limit: 200 },
    { enabled: !!id && can(org, "members:read"), retry: false, staleTime: 300_000 },
  );
  if (!id) return null;
  return q.data?.members?.find((m) => m.id === id) ?? { id };
}

export function MemberAvatar({
  org,
  id,
  size = 16,
}: {
  org: MeOrg;
  id: string | null | undefined;
  size?: 16 | 20 | 24 | 32;
}) {
  const m = useMember(org, id);
  if (!m) return null;
  return (
    <PersonAvatar
      name={"name" in m ? m.name : null}
      email={"email" in m ? m.email : null}
      id={m.id}
      size={size}
    />
  );
}
