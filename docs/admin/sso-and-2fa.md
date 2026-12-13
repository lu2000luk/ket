<!-- ket: aliases=guides/sso-and-2fa.md -->
# Single sign-on and two-factor sign-in

Members sign in to the dashboard with a password, optionally followed by a code from an authenticator app, or
through their organization's identity provider (OpenID Connect). Org admins can require either.

## Two-factor sign-in (TOTP)

A member turns it on at **Account → Security**: scan the QR code (or enter the setup key) in any authenticator app
(1Password, Google Authenticator, Authy, ...), confirm with a code, and keep the 10 recovery codes shown once.

- Sign-in then asks for the 6-digit code after the password. A code works once: the same code cannot be used
  again, even within its 30 seconds.
- A recovery code (`xxxxx-xxxxx`) signs in once in place of the code. **New recovery codes** replaces all of them.
- Turning it off needs a current code or a recovery code, and a recent password confirmation.
- After 10 wrong codes for an email from one address, sign-in pauses for that pair, as for wrong passwords.
- The key is stored encrypted with the instance's encryption keys (`KET_ENCRYPTION_KEYS`); recovery codes are
  stored as hashes.

### Requiring it in an organization

**Settings → Security → Require two-factor sign-in** (org admins; Op `org_security.update`). Members without it
are refused in that organization (`403 two_factor_required`) until they turn it on; the dashboard shows them the
way. SSO sign-ins pass: the identity provider is responsible for the second factor there.

## Single sign-on (OpenID Connect)

**Settings → Single sign-on → New connection** (org admins). Register Ket at your identity provider (Okta, Entra
ID, Google Workspace, Keycloak, Authentik, ...) as a web application:

- redirect URI: `https://<your Ket host>/oauth/oidc/callback` (shown on the connection);
- grant: authorization code (Ket uses PKCE, `state` and `nonce`);
- scopes: `openid email profile` (add your groups scope for role mapping).

Then enter the issuer URL, the client ID and the client secret. **Test** checks that the issuer's discovery
document answers. The secret is stored encrypted and never shown again.

| Setting | What it does |
|---|---|
| Create accounts on first sign-in | an unknown email gets an account and joins with the default role; off: only existing members of the organization sign in |
| Role of new members | `member`, `viewer` or `admin`; `member` sees no project until it gets a [project role](members.md#give-a-role) |
| Enforce SSO | password sign-in and password sessions are refused in the org (`403 sso_required`); owners keep password sign-in, which is audited (`auth.sso_bypass`) |
| Allowed email domains | only these domains may sign in through the connection |
| Require a verified email | refuse ID tokens whose `email_verified` is not true |
| Group to role mapping | `{"ket-admins": "admin"}`: the highest role of the member's groups claim is applied at each sign-in; an owner keeps its role |
| Claims | the email, name and groups claim names |
| Client authentication | `client_secret_basic` (default) or `client_secret_post` |

Ket validates every ID token fully: signature (RS256/384/512 or ES256/384 against the provider's keys), issuer,
audience and authorized party, expiry, issue time and nonce.

### Verified domains

Add your email domain under **Verified domains** and publish the TXT record shown (`ket-verification=...`), then
**Verify**. A verified domain:

- lets **Continue with SSO** on the sign-in page find your organization from a member's email;
- lets people who already have a Ket account in another organization join yours through SSO (without it, they get
  `sso_no_account`).

A domain belongs to one organization. Removing the TXT record unverifies the domain at its next check.

### Sign-in links

`https://<your Ket host>/sso/<org slug>` starts a sign-in with that organization's identity provider; use it for a
bookmark or an IdP app tile.

## API

All of it is in the app API (and MCP): `sso_connections.*`, `verified_domains.*`, `org_security.get|update`. The
member's own 2FA is on the session routes (`/api/v1/me/2fa/*`), since it belongs to the signed-in browser session.

## Not supported

SAML, SCIM provisioning, IdP-initiated sign-in, passkeys, session lifetime and IP allowlist policies.
