// An end user's initials in a neutral circle (DESIGN.md: radius full for avatars, no colored tiles).
import { type UserSummary, userLabel } from "@/lib/data";
import { cn } from "@/lib/utils";

/** Up to two letters of the label (email local part or name); `?` for an id-only user. */
export function initials(label: string): string {
  if (/^usr_/.test(label)) return "?";
  const words = label
    .split("@")[0]
    .split(/[\s._-]+/)
    .filter((w) => /\p{L}|\p{N}/u.test(w));
  const letters = words.length > 1 ? [words[0], words[1]] : [words[0] ?? "?"];
  return letters
    .map((w) => [...w][0] ?? "")
    .join("")
    .toUpperCase()
    .slice(0, 2);
}

export function UserAvatar({
  user,
  size = "sm",
}: {
  user: Pick<UserSummary, "user_id" | "app_user_id" | "properties">;
  size?: "sm" | "lg";
}) {
  return (
    <span
      aria-hidden
      className={cn(
        "inline-flex shrink-0 select-none items-center justify-center rounded-full border bg-gray-200 font-medium text-gray-900",
        size === "sm" ? "size-6 text-micro" : "size-10 text-body",
      )}
    >
      {initials(typeof user.properties?.name === "string" ? user.properties.name : userLabel(user))}
    </span>
  );
}
