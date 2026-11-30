// An end user's generated glass icon (DESIGN.md: radius full for avatars), seeded by name, else label, else id.
import { PersonAvatar } from "@/components/ui/avatar";
import { type UserSummary, userLabel } from "@/lib/data";

export function UserAvatar({
  user,
  size = "sm",
}: {
  user: Pick<UserSummary, "user_id" | "app_user_id" | "properties">;
  size?: "sm" | "lg";
}) {
  return (
    <PersonAvatar
      name={typeof user.properties?.name === "string" ? user.properties.name : userLabel(user)}
      id={user.user_id}
      size={size === "sm" ? 24 : 32}
      className={size === "lg" ? "size-10" : undefined}
    />
  );
}
