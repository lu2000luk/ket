import { redirect } from "@tanstack/react-router";
import type { RouterContext } from "@/routes/__root";
import { ApiError } from "./api";
import { meQuery } from "./session";

/** `beforeLoad` guard: the signed-in member's `/me`, or a redirect to `/login?next=<here>` (08 §2.8). */
export async function requireMe(context: RouterContext, href: string) {
  try {
    return await context.queryClient.ensureQueryData(meQuery(context.api));
  } catch (e) {
    if (e instanceof ApiError && e.status === 401)
      throw redirect({ to: "/login", search: { next: href } });
    throw e;
  }
}
