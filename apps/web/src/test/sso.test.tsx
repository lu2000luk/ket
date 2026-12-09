// #126: sign-in with a second factor and SSO, the account's 2FA section, the org gate, and the org security and SSO
// settings pages against a mocked API.
import { waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { ApiError } from "@/lib/api";
import { ssoStartUrl } from "@/lib/session";
import { env, me, mockApi, org, project, signedIn, unauthenticated } from "@/test/api";
import { renderRoute } from "@/test/render";

afterEach(() => vi.restoreAllMocks());

const instance =
  (methods = ["password"]) =>
  () => ({
    version: "0.1.0",
    auth_methods: methods,
    setup_required: false,
    source_url: null,
  });

describe("/login with 2FA and SSO", () => {
  it("asks for the authenticator code after the password, then a recovery code", async () => {
    const bodies: Record<string, unknown>[] = [];
    let signed = false;
    const api = mockApi({
      requests: {
        "GET /instance": instance(),
        "GET /me": () => (signed ? me() : unauthenticated()),
        "POST /session": (b) => {
          const body = b as Record<string, unknown>;
          bodies.push(body);
          if (!body.code && !body.recovery_code)
            throw new ApiError(401, "totp_required", "enter the code");
          if (body.code === "000000") throw new ApiError(401, "invalid_totp", "wrong");
          signed = true;
          return me();
        },
      },
      ops: { "events.volume": () => ({ rows: [] }) },
    });
    const { findByLabelText, getByRole, findByText, user, router } = renderRoute("/login", { api });
    await user.type(await findByLabelText("Email"), "ada@example.com");
    await user.type(await findByLabelText("Password"), "correct horse battery");
    await user.click(getByRole("button", { name: "Sign in" }));

    await user.type(await findByLabelText("Authentication code"), "000000");
    await user.click(getByRole("button", { name: "Verify" }));
    expect(await findByText("That code is wrong or was already used.")).toBeTruthy();

    await user.click(getByRole("button", { name: "Use a recovery code" }));
    await user.type(await findByLabelText("Recovery code"), "abcde-fghij");
    await user.click(getByRole("button", { name: "Verify" }));
    await waitFor(() => expect(router.state.location.pathname).toBe("/acme/app/production"));
    expect(bodies.at(-1)).toEqual({
      email: "ada@example.com",
      password: "correct horse battery",
      recovery_code: "abcde-fghij",
    });
  });

  it("finds the org's SSO from the email and explains SSO errors", async () => {
    const assign = vi.fn();
    vi.spyOn(window, "location", "get").mockReturnValue({
      ...window.location,
      assign,
    } as unknown as Location);
    const api = mockApi({
      requests: {
        "GET /instance": instance(["password", "sso"]),
        "GET /me": unauthenticated,
        "POST /session/sso/discover": (b) => {
          if ((b as { email: string }).email.endsWith("@gmail.com"))
            throw new ApiError(404, "not_found", "none");
          return { org_slug: "acme", connection: "Okta" };
        },
      },
    });
    const { findByRole, findByLabelText, getByRole, findByText, user } = renderRoute(
      "/login?next=%2Facme%2Fsettings&sso_error=sso_no_account",
      { api },
    );
    expect(
      await findByText(
        "There is no account for you in this organization. Ask an admin to invite you.",
      ),
    ).toBeTruthy();
    await user.click(await findByRole("button", { name: "Continue with SSO" }));
    await user.type(await findByLabelText("Work email"), "ada@gmail.com");
    await user.click(getByRole("button", { name: "Continue with SSO" }));
    expect(await findByText("No single sign-on is set up for this email's domain.")).toBeTruthy();

    const email = await findByLabelText("Work email");
    await user.clear(email);
    await user.type(email, "ada@acme.com");
    await user.click(getByRole("button", { name: "Continue with SSO" }));
    await waitFor(() =>
      expect(assign).toHaveBeenCalledWith(
        "/api/v1/session/sso/acme?next=%2Facme%2Fsettings&login_hint=ada%40acme.com",
      ),
    );
  });

  it("only passes relative next paths to the SSO start", () => {
    expect(ssoStartUrl("acme", "//evil.example")).toBe("/api/v1/session/sso/acme");
    expect(ssoStartUrl("a b", "/x")).toBe("/api/v1/session/sso/a%20b?next=%2Fx");
  });
});

describe("/account/security two-factor", () => {
  it("enrols with a QR code and shows the recovery codes once", async () => {
    let enabled = false;
    const status = () => ({
      enabled,
      enabled_at: enabled ? "2026-12-01T10:00:00Z" : null,
      recovery_codes_left: enabled ? 10 : 0,
      required_by: ["acme"],
    });
    const enableBodies: unknown[] = [];
    const api = mockApi({
      requests: {
        ...signedIn(),
        "GET /me": () => me({ two_factor: status() }),
        "GET /me/sessions": () => ({ items: [] }),
        "POST /me/2fa/setup": () => ({
          secret: "JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP",
          uri: "otpauth://totp/Ket:ada%40example.com?algorithm=SHA1&digits=6&issuer=Ket&period=30&secret=JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP",
          enrollment: "sealed",
        }),
        "POST /me/2fa/enable": (b) => {
          enableBodies.push(b);
          enabled = true;
          return { recovery_codes: ["aaaaa-bbbbb", "ccccc-ddddd"] };
        },
      },
    });
    const { findByRole, findByText, findByLabelText, getByRole, queryByText, user } = renderRoute(
      "/account/security",
      { api },
    );
    expect(await findByText("Required by Acme Inc")).toBeTruthy();
    await user.click(await findByRole("button", { name: "Turn on" }));
    expect(await findByRole("img", { name: "QR code for the authenticator app" })).toBeTruthy();
    expect(
      getByRole("link", { name: "Open in an authenticator app" }).getAttribute("href"),
    ).toMatch(/^otpauth:\/\/totp\//);
    await user.type(await findByLabelText("Code from the app"), "123 456");
    await user.click(getByRole("button", { name: "Confirm" }));
    expect(await findByText("aaaaa-bbbbb")).toBeTruthy();
    expect(enableBodies).toEqual([{ enrollment: "sealed", code: "123456" }]);
    await user.click(getByRole("button", { name: "I saved them" }));
    expect(queryByText("aaaaa-bbbbb")).toBeNull();
    expect(await findByText("10 recovery codes left")).toBeTruthy();
  });
});

describe("org gates and settings", () => {
  const admin = (gates?: Record<string, "sso_required" | "two_factor_required">) =>
    me({
      orgs: [
        {
          ...org("acme", [project("app", [env("production", "production")])], "admin"),
          permissions: ["members:read", "members:admin", "projects:read"],
        },
      ],
      org_gates: gates,
    });

  it("an org that requires 2FA shows the gate instead of its pages", async () => {
    const api = mockApi({ requests: signedIn(admin({ acme: "two_factor_required" })) });
    const { findByText, getByRole } = renderRoute("/acme/settings/security", { api });
    expect(await findByText("Acme Inc requires two-factor sign-in")).toBeTruthy();
    expect(getByRole("link", { name: "Set up two-factor sign-in" }).getAttribute("href")).toBe(
      "/account/security",
    );
    expect(api.calls.some((c) => c.name === "org_security.get")).toBe(false);
  });

  it("requires 2FA from the security page", async () => {
    const updates: unknown[] = [];
    const api = mockApi({
      requests: signedIn(admin()),
      ops: {
        "org_security.get": () => ({
          require_2fa: false,
          sso_enforced: false,
          members: 4,
          members_without_2fa: 3,
        }),
        "org_security.update": (i) => {
          updates.push(i);
          return { require_2fa: true, sso_enforced: false, members: 4, members_without_2fa: 3 };
        },
      },
    });
    const { findByRole, findByText, getByRole, user } = renderRoute("/acme/settings/security", {
      api,
    });
    expect(await findByText("3 of 4 members have no two-factor sign-in")).toBeTruthy();
    await user.click(await findByRole("switch", { name: "Require two-factor sign-in" }));
    await user.click(getByRole("button", { name: "Save" }));
    await waitFor(() => expect(updates).toEqual([{ org_id: "org_acme", require_2fa: true }]));
  });

  it("creates a connection, then shows its redirect URI; verifies a domain", async () => {
    const created: Record<string, unknown>[] = [];
    const conn = {
      id: "sso_1",
      name: "Okta",
      protocol: "oidc",
      issuer: "https://acme.okta.com",
      client_id: "cid",
      has_client_secret: true,
      jit_enabled: true,
      default_role: "member",
      enforced: false,
      enabled: true,
      require_email_verified: true,
      allowed_domains: [],
      role_map: {},
      redirect_uri: "https://ket.example.com/oauth/oidc/callback",
      sign_in_path: "/api/v1/session/sso/acme",
      last_login_at: null,
    };
    let list: (typeof conn)[] = [];
    let verified = false;
    const domain = () => ({
      id: "dom_1",
      domain: "acme.com",
      txt_record: "ket-verification=abc",
      verified,
      verified_at: null,
      checked_at: null,
    });
    const api = mockApi({
      requests: signedIn(admin()),
      ops: {
        "sso_connections.list": () => ({ connections: list, next: null }),
        "sso_connections.create": (i) => {
          created.push(i as Record<string, unknown>);
          list = [conn];
          return conn;
        },
        "verified_domains.list": () => ({ domains: [domain()] }),
        "verified_domains.verify": () => {
          verified = true;
          return domain();
        },
      },
    });
    const { findByRole, findByLabelText, findByText, getByRole, user } = renderRoute(
      "/acme/settings/sso",
      { api },
    );
    expect(await findByText("No connections")).toBeTruthy();
    await user.click(getByRole("button", { name: "New connection" }));
    // the IdP needs the redirect URI before it gives the client ID
    expect(await findByText(`${window.location.origin}/oauth/oidc/callback`)).toBeTruthy();
    await user.type(await findByLabelText("Name"), "Okta");
    await user.type(await findByLabelText("Issuer URL"), "https://acme.okta.com");
    await user.type(await findByLabelText("Client ID"), "cid");
    await user.type(await findByLabelText("Client secret"), "s3cret");
    await user.click(getByRole("button", { name: "Create" }));
    await waitFor(() =>
      expect(created).toEqual([
        {
          org_id: "org_acme",
          name: "Okta",
          issuer: "https://acme.okta.com",
          client_id: "cid",
          client_secret: "s3cret",
        },
      ]),
    );
    expect(await findByText("https://ket.example.com/oauth/oidc/callback")).toBeTruthy();

    // the sheet is modal: the page behind it is hidden until it closes
    await user.keyboard("{Escape}");
    const domains = await findByRole("table", { name: "Verified domains" });
    await user.click(within(domains).getByRole("button", { name: "Verify" }));
    await waitFor(() => expect(within(domains).getByText("Verified")).toBeTruthy());
  });
});
