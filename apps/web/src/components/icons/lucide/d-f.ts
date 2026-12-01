// Lucide icons d-f: one chunk of the set (see lucide-set.ts), so drawing one icon loads only its part.
import type { IconModule } from "../lucide-set";

export default import.meta.glob<IconModule>(
  "/node_modules/lucide-react/dist/esm/icons/[d-f]*.mjs",
  {
    eager: true,
  },
);
