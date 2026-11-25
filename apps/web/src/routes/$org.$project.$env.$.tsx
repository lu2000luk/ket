import { createFileRoute } from "@tanstack/react-router";
import { NotFound } from "@/components/states";

// Any path below an env without a page is a 404 (unbuilt areas stay out of the nav: `unbuilt` in lib/nav.ts).
export const Route = createFileRoute("/$org/$project/$env/$")({ component: NotFound });
