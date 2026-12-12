# Troubleshooting

Problems with members, sign-in, keys, approvals, instance settings, the audit log and the docs settings, and how
to fix them. Problems with the server itself are under [Hosting](../hosting/README.md).

Two tools answer most access questions:

- `GET /api/v1/me` with the member's token lists its organizations, projects, environments, roles and
  permissions. With the dashboard cookie it also lists `org_gates`: organizations where SSO or two-factor sign-in
  still blocks the session.
- [`keys.check`](keys.md#check-what-a-key-can-do) says whether a key may call an Op on an environment, and why
  not.

## Sign-in

- **`403 two_factor_required`.** The organization requires two-factor sign-in and the member has none. It turns
  it on at **Account → Security**, or an admin turns the requirement off at **Settings → Security**. SSO
  sign-ins are never blocked by it.
- **`403 sso_required`.** The organization enforces SSO, so password sessions are refused there. Sign in with
  **Continue with SSO** or `https://<your Ket host>/sso/<org slug>`. Owners may still use a password.
- **`sso_no_account`.** The connection does not create accounts on first sign-in, or the person has an account
  in another organization and your email domain is not verified. Turn on **Create accounts on first sign-in**, or
  [verify the domain](sso-and-2fa.md#verified-domains).
- **`sso_email_unverified`.** An owner with two-factor sign-in can only link through a connection that requires
  verified emails. Turn on **Require a verified email** on the connection.
- **Sign-in pauses after wrong attempts.** Repeated wrong passwords, or ten wrong codes, for one email from one
  address pause sign-in for that pair. Wait, then try again.
- **Forgotten password or lost authenticator.** See
  [Lost passwords and lost second factors](members.md#lost-passwords-and-lost-second-factors).

## A member cannot see something

- **"No projects you can open".** The member's org role is `member` and it has no project role, or the
  organization has no project. Give it a project role ([Give a role](members.md#give-a-role)) or create a project
  ([Environments and approvals](environments.md#create-a-project)).
- **A settings page is missing from the sidebar.** The dashboard hides pages the member's roles cannot use. Members,
  security, SSO and the audit log need the org role `owner` or `admin`; API keys need `keys:read` (org owner,
  admin or `project_admin`); **Instance admin** needs `instance:admin` (org owner or admin).
- **A new SSO member sees nothing.** The connection's role of new members is `member`, which grants nothing by
  itself. Add project roles, map an IdP group to `viewer` or `admin`, or change the default role.
- **A role change did not apply.** Roles are read on every request. If a page still shows the old state, reload
  it.
- **Cannot change or remove an owner.** Only owners change the `owner` role, and the organization keeps at least
  one owner.

## A key or token is refused

| Answer | Likely cause | Fix |
|---|---|---|
| `401 unauthenticated` | the token is mistyped, revoked or expired; a rotated token past its grace | issue or rotate a key; check `expires_at` and `revoked_at` in `keys.get` |
| `403 forbidden` from a secret key | an org-level Op (members, SSO, instance, audit) or a `keys.*` Op | use a personal token or a service account |
| `403 forbidden` from a key with grants | no grant covers the permission, place or name | run `keys.check`; create a new key with the right grants |
| `403 forbidden` from a personal token | the member lost the role, or was removed | `members.update`, or a service account for automation |
| refused from one machine only | `ip_allow` does not list the caller's address, or Ket sees the proxy's address | add the CIDR; behind a proxy, set the [trusted proxies](../hosting/reverse-proxy.md) |
| refused on one surface only | `surfaces` leaves out `rest`, `mcp`, `git`, `sdk` or `obs` | `keys.update` with the missing surface |

More cases:

- **A service account cannot open `/mcp`.** It needs `mcp` in `surfaces` and a grant covering `mcp:connect`.
- **A grant with name patterns refuses a call.** A grant with `match` covers only calls that name a flag, script,
  branch, insight or dashboard. An Op without a name is refused; a list Op returns only the matching items.
- **`grants exceed the caller's permissions`.** You tried to grant something you do not hold, or a permission on a
  place outside your roles. Grants of members, instance and audit permissions need an org owner. The error's
  `details.violations` names each one.
- **`a key with grants can only issue keys with grants`.** Your own token is restricted. Pass grants, or create
  the key from the dashboard.
- **`grants can only shrink`.** `keys.update` never widens a key. Create a new one and revoke the old.
- **`only a member can create a personal access token`.** Service accounts and secret keys cannot make personal
  tokens.
- **A key shows "Exceeds its creator".** The member who created this service account lost some of the roles its
  grants need. The key still works: narrow it with `keys.update`, or revoke it.

## Approvals

- **No Approve button, or the approval is refused.** The requester cannot approve its own request, only a member
  in a dashboard session decides (never a token or an MCP client), and the approver needs the request's
  permission. A deploy that adds capabilities also needs `scripts:grant`.
- **An approved flag change failed.** The flag changed since the request. Read the new state; approve with
  `force` to apply it anyway, or reject it.
- **An approved deploy failed.** A script in it was deployed differently since. Push again to make a new request.
- **A deploy waits although the environment is not protected.** It adds script capabilities its author may not
  grant. Someone with `scripts:grant` approves it.

## Instance settings

- **A setting is read-only.** Its environment variable is set, and the environment wins. Change or remove the
  variable on the host.
- **A saved setting has no effect.** It is a *restart* setting. Restart the instance, or the container.
- **No Restart instance button.** `KET_ALLOW_DASHBOARD_RESTART` is not true. Set it, or restart the container the
  way you deployed it.
- **A value is refused.** Stored values pass the same checks as their variable: a list of CIDRs and presets for
  `trusted_proxies`, `full` or `docs-only` for `mcp_profile`, an absolute `http(s)` URL for `public_url`.
- **The vault counts unreadable values.** A key was dropped from `KET_ENCRYPTION_KEYS` while values still used it.
  Put the old key back (after the active one), restart, run **Re-encrypt with the active key**, and drop it only
  when **Values on old keys** is 0.
- **Plugin files cannot be edited.** `KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS` is not true, or `KET_PLUGINS_DIR`
  is not set.

## Audit log

- **`audit.export` is refused.** It needs `data:export` besides `audit:read`.
- **`audit.verify` reports `mismatch` or `chain_broken`.** Entries or checkpoints changed after the day was
  sealed. Compare with the roots you kept outside Ket (`audit.checkpoints`, or a sink with `publish_checkpoints`),
  and treat it as a security incident.
- **`audit.verify` reports `missing`.** A past day has entries but no checkpoint: the daily checkpoint job did not
  run that day. Check the job queues under **Instance admin → Job queues**.
- **A sink stopped sending.** `audit_sinks.get` shows the last error. `audit_sinks.test` sends one probe and
  reports the error and latency. Fix the target and `audit_sinks.update` resumes from the cursor.

## Docs settings

- **The agent answers from the bundled docs although `docs_mcp` is set.** The docs MCP failed three times in a
  row, so `auto` reads the local docs for 60 seconds. `docs.status` shows the last error; `docs.mcp_test` tries the
  server again.
- **`docs_mcp` is `instance` or `public` but nothing is remote.** `instance` needs `KET_DOCS_UPSTREAM`, `public`
  needs `docs_public_url`.
- **Another Ket as docs MCP answers `unauthenticated`.** Ket sends no credentials. Set
  `KET_MCP_PUBLIC_DOCS=true` on the other Ket.
- **`no bundle source`.** A refresh needs `docs_bundle_url`, `KET_DOCS_UPSTREAM` or `docs_public_url`.
- **`the bundle index lists no bundle for x.y`.** The docs site was not built for this server's release line. A
  refresh only takes the server's own line.
- **A refresh failed on size or SHA-256.** The tarball does not match its index entry: the site was rebuilt
  during the download, or something in between changed it. Run the refresh again.
- **`docs.activate` answers `conflict`.** Only a `ready` bundle activates.
- **`docs.bundles_delete` answers `conflict`.** The bundle is active. Activate another one, or `bundled`, first.
- **One node still serves the old docs.** It could not read the new bundle and stayed on the bundled docs;
  `docs.status` names the node and the error.
