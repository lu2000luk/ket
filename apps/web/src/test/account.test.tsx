import { waitFor, within } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { me, mockApi, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";

const sessions = [
  {
    id: "mss_1",
    ip: "10.0.0.1",
    user_agent: "Firefox",
    inserted_at: "2026-11-20T10:00:00Z",
    last_seen_at: "2026-11-22T09:00:00Z",
    expires_at: "2026-12-04T10:00:00Z",
    current: true,
  },
  {
    id: "mss_2",
    ip: "10.0.0.2",
    user_agent: "Safari",
    inserted_at: "2026-11-19T10:00:00Z",
    last_seen_at: "2026-11-21T09:00:00Z",
    expires_at: "2026-12-03T10:00:00Z",
    current: false,
  },
];

describe("/account", () => {
  it("lists sessions and revokes another one", async () => {
    const revoked: string[] = [];
    const api = mockApi({
      requests: {
        ...signedIn(),
        "GET /me/sessions": () => ({ items: sessions.filter((s) => !revoked.includes(s.id)) }),
        "DELETE /me/sessions/mss_2": () => {
          revoked.push("mss_2");
        },
      },
    });
    const { findByRole, user } = renderRoute("/account/security", { api });
    const table = await findByRole("table", { name: "Sessions" });
    expect(await within(table).findByText("This session")).toBeTruthy();
    expect(within(table).queryByRole("button", { name: "Sign out session Firefox" })).toBeNull();
    await user.click(within(table).getByRole("button", { name: "Sign out session Safari" }));
    await waitFor(() => expect(within(table).queryByText("Safari")).toBeNull());
    expect(revoked).toEqual(["mss_2"]);
  });

  it("checks the new password twice before sending", async () => {
    const sent: unknown[] = [];
    const api = mockApi({
      requests: {
        ...signedIn(),
        "GET /me/sessions": () => ({ items: sessions }),
        "POST /me/password": (b) => {
          sent.push(b);
        },
      },
    });
    const { findByLabelText, getByRole, findByText, user } = renderRoute("/account/security", {
      api,
    });
    await user.type(await findByLabelText("Current password"), "old password!!");
    await user.type(await findByLabelText("New password"), "a long new passphrase");
    await user.type(await findByLabelText("Repeat new password"), "a different one!!!");
    await user.click(getByRole("button", { name: "Change password" }));
    expect(await findByText("The new passwords do not match.")).toBeTruthy();
    expect(sent).toEqual([]);
    await user.clear(await findByLabelText("Repeat new password"));
    await user.type(await findByLabelText("Repeat new password"), "a long new passphrase");
    await user.click(getByRole("button", { name: "Change password" }));
    await waitFor(() =>
      expect(sent).toEqual([
        { current_password: "old password!!", new_password: "a long new passphrase" },
      ]),
    );
  });

  it("saves the profile name", async () => {
    let body: unknown;
    const api = mockApi({
      requests: {
        ...signedIn(),
        "PATCH /me": (b) => {
          body = b;
          return me({ member: { id: "mem_1", email: "ada@example.com", name: "Ada" } });
        },
      },
    });
    const { findByLabelText, getByRole, user } = renderRoute("/account/profile", { api });
    const name = await findByLabelText("Name");
    await user.clear(name);
    await user.type(name, "Ada");
    await user.click(getByRole("button", { name: "Save" }));
    await waitFor(() => expect(body).toEqual({ name: "Ada" }));
  });

  it("switches the theme", async () => {
    const { findByRole, user } = renderRoute("/account/appearance", {
      api: mockApi({ requests: signedIn() }),
    });
    const group = await findByRole("radiogroup", { name: "Theme" });
    await user.click(within(group).getByRole("radio", { name: "Dark" }));
    expect(localStorage.getItem("ket:theme")).toBe("dark");
    expect(document.documentElement.classList.contains("dark")).toBe(true);
  });

  it("applies a preset, edits the theme live and resets it", async () => {
    localStorage.setItem("ket:theme", "light");
    const { findByRole, getAllByRole, getByRole, getByLabelText, user } = renderRoute(
      "/account/appearance",
      {
        api: mockApi({ requests: signedIn() }),
      },
    );
    await user.click(await findByRole("button", { name: "Midnight" }));
    expect(localStorage.getItem("ket:theme")).toBe("dark");
    expect(JSON.parse(localStorage.getItem("ket:theme:dark") ?? "null").background).toEqual([
      0.2, 0.03, 264,
    ]);
    expect(getByRole("button", { name: "Midnight" }).getAttribute("aria-pressed")).toBe("true");
    const el = document.documentElement;
    expect(el.style.getPropertyValue("--gray-100")).toBe("oklch(0.2 0.03 264)");
    expect(getByLabelText("Accent picker").getAttribute("type")).toBe("color");
    // the hex field applies a full #rgb or #rrggbb (the dark theme keeps its background dark)
    const hex = getByLabelText("Accent");
    await user.clear(hex);
    await user.type(hex, "#f00");
    expect(localStorage.getItem("ket:theme:dark")).toContain("accent");
    await user.clear(hex);
    await user.type(hex, "#e5484d");
    expect(localStorage.getItem("ket:theme:dark:css")).toContain("--brand:");
    expect(getByRole("button", { name: "Midnight" }).getAttribute("aria-pressed")).toBe("false");
    await user.click(getByRole("button", { name: "Reset" }));
    expect(localStorage.getItem("ket:theme:dark")).toBeNull();
    expect(document.activeElement).toBe(getByLabelText("Background"));
    expect(el.style.getPropertyValue("--gray-100")).toBe("");
    // the Dark preset is selected again, and the Dark theme is still the one being edited
    expect(getAllByRole("button", { name: "Dark", pressed: true })).toHaveLength(2);
  });
});
