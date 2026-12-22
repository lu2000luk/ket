import { waitFor } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { ApiError } from "@/lib/api";
import { me, mockApi, signedIn, unauthenticated } from "@/test/api";
import { renderRoute } from "@/test/render";

const instance = signedIn()["GET /instance"];

describe("/login (08 §2.8)", () => {
  it("signs in and continues to next", async () => {
    let body: unknown;
    let signed = false;
    const api = mockApi({
      requests: {
        "GET /instance": instance,
        "GET /me": () => (signed ? me() : unauthenticated()),
        "POST /session": (b) => {
          body = b;
          signed = true;
          return me();
        },
      },
      ops: { "events.volume": () => ({ rows: [] }) },
    });
    const { findByLabelText, getByRole, user, router } = renderRoute(
      "/login?next=%2Facme%2Fapp%2Fstaging",
      { api },
    );
    await user.type(await findByLabelText("Email"), "ada@example.com");
    await user.type(await findByLabelText("Password"), "correct horse battery");
    await user.click(getByRole("button", { name: "Sign in" }));
    await waitFor(() => expect(router.state.location.pathname).toBe("/acme/app/staging"));
    expect(body).toEqual({ email: "ada@example.com", password: "correct horse battery" });
    expect(api.csrf).toBe("csrf-1");
  });

  it("shows why sign-in failed", async () => {
    const api = mockApi({
      requests: {
        "GET /instance": instance,
        "GET /me": unauthenticated,
        "POST /session": () => {
          throw new ApiError(401, "invalid_credentials", "email or password is incorrect");
        },
      },
    });
    const { findByLabelText, getByRole, findByText, user } = renderRoute("/login", { api });
    await user.type(await findByLabelText("Email"), "ada@example.com");
    await user.type(await findByLabelText("Password"), "nope");
    await user.click(getByRole("button", { name: "Sign in" }));
    expect(await findByText("The email or password is incorrect.")).toBeTruthy();
  });

  it("never follows an off-site next", async () => {
    const { router } = renderRoute("/login?next=%2F%2Fevil.example", {
      api: mockApi({ requests: signedIn() }),
    });
    await waitFor(() => expect(router.state.location.pathname).toBe("/acme/app/production"));
  });

  it("tells an empty instance that setup is pending", async () => {
    const api = mockApi({
      requests: {
        "GET /me": unauthenticated,
        "GET /instance": () => ({ ...instance(), setup_required: true }),
      },
    });
    const { findByText } = renderRoute("/login", { api });
    expect(await findByText("Instance not set up")).toBeTruthy();
  });

  it("/logout ends the session and returns to sign-in", async () => {
    let out = false;
    const api = mockApi({
      requests: {
        "GET /instance": instance,
        "GET /me": () => (out ? unauthenticated() : me()),
        "DELETE /session": () => {
          out = true;
        },
      },
    });
    localStorage.setItem("ket:heights", "[]");
    const { router, findByRole } = renderRoute("/logout", { api });
    expect(await findByRole("heading", { name: "Sign in" })).toBeTruthy();
    expect(out).toBe(true);
    expect(localStorage.getItem("ket:heights")).toBeNull();
    expect(router.state.location.pathname).toBe("/login");
  });
});
