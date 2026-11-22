// Vitest setup: Testing Library cleanup, fresh storage, and the root route without its <html> document shell
// (Start renders that; Testing Library renders into a <div>).
import { cleanup } from "@testing-library/react";
import { afterEach } from "vitest";
import { Route as Root } from "@/routes/__root";

(Root.options as { shellComponent?: unknown }).shellComponent = undefined;

afterEach(() => {
  cleanup();
  localStorage.clear();
  document.documentElement.className = "";
});
