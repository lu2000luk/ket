// Vitest setup: Testing Library cleanup, fresh storage, and the root route without its <html> document shell
// (Start renders that; Testing Library renders into a <div>).
import { cleanup, configure } from "@testing-library/react";
import { afterEach } from "vitest";
import { Route as Root } from "@/routes/__root";

// findBy*/waitFor wait up to 5 s (default 1 s): a route's first render on a loaded CI runner can take longer
configure({ asyncUtilTimeout: 5_000 });

(Root.options as { shellComponent?: unknown }).shellComponent = undefined;

afterEach(() => {
  cleanup();
  localStorage.clear();
  document.documentElement.className = "";
});

// happy-dom's IntersectionObserver never reports an entry: without one, lazy views ask for every tile at once
delete (globalThis as { IntersectionObserver?: unknown }).IntersectionObserver;
