import { createFileRoute } from "@tanstack/react-router";
import { NotFound } from "@/components/states";

// `/:org/settings/*` without a page is a 404 (no "coming later" placeholders; DESIGN.md "No useless text").
export const Route = createFileRoute("/$org/settings/$")({ component: NotFound });
