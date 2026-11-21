import { createFileRoute } from "@tanstack/react-router";
import { lazy, Suspense } from "react";

// Monaco stays a lazy chunk, loaded only on this route (08 §2.4).
const Editor = lazy(() => import("@/spike/editor"));

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId")({
  component: function ScriptRoute() {
    const p = Route.useParams();
    return (
      <main>
        <h1 data-testid="route">
          {p.org}/{p.project}/{p.env}/scripts/{p.scriptId}
        </h1>
        <Suspense fallback="Loading editor">
          <Editor />
        </Suspense>
      </main>
    );
  },
});
