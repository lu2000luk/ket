// Lucide icons g-l: one chunk of the set (see lucide-set.ts), so drawing one icon loads only its part.
import type { IconModule } from "../lucide-set";

export default import.meta.glob<IconModule>("/node_modules/lucide-react/dist/esm/icons/[g-l]*.mjs", {
  eager: true,
});
