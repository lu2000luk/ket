import { createFileRoute, redirect } from "@tanstack/react-router";
import { logout } from "@/lib/session";

export const Route = createFileRoute("/logout")({
  beforeLoad: async ({ context }) => {
    await logout(context.api, context.queryClient).catch(() => {});
    throw redirect({ to: "/login" });
  },
});
