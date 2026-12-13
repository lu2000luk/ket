import { describe, expect, it } from "vitest";
import { SECURITY, withSecurity } from "../app/security.ts";

describe("security headers", () => {
  it("sets every header, also on a response with immutable headers", () => {
    for (const res of [new Response("x"), Response.redirect("https://example.test/", 301)]) {
      const out = withSecurity(res);
      for (const [k, v] of Object.entries(SECURITY)) expect(out.headers.get(k)).toBe(v);
      expect(out.status).toBe(res.status);
    }
    expect(
      withSecurity(Response.redirect("https://example.test/a", 302)).headers.get("location"),
    ).toBe("https://example.test/a");
  });
});
