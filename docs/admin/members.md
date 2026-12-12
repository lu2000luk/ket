# Managing members

Members are the people who sign in to the dashboard. This page adds them, gives them roles, takes access away and
handles lost passwords. [How access works](access.md) explains what each role can do.

All of it needs the org role `owner` or `admin`. The dashboard page is **Settings → Members**.

## Add a member

Ket sends no invitation emails. A person becomes a member in one of two ways.

**With single sign-on.** Turn on **Create accounts on first sign-in** on the organization's
[SSO connection](sso-and-2fa.md#single-sign-on-openid-connect). The first sign-in creates the account with the
connection's **Role of new members** (`member`, `viewer` or `admin`). A group to role mapping can raise it at
each sign-in.

**With the `ket` command on the server.** It creates an account with a password and makes it an org owner:

```sh
docker compose exec ket /opt/ket/bin/ket-entry admin create ana@example.com --name "Ana"
```

It prompts for the password (12 or more characters); `--password-file <file>` reads it from a file inside the
container instead. On a server with several organizations, name one with `--org <slug>` (a slug that does not
exist creates that organization). Then lower the role, as in the next section, if Ana should not be an owner.

A member with the org role `member` sees no project until you give it a project role.

## Give a role

**Settings → Members**, open the member's menu and choose the roles. One org role, and at most one role per
project.

Over the API, `members.update` sets the org role and replaces every project role at once:

```sh
curl -X PATCH https://ket.example.com/api/v1/orgs/<org_id>/members/<member_id> \
  -H "Authorization: Bearer ket_pat_…" -H "Content-Type: application/json" \
  -d '{
    "role": "member",
    "grants": [
      {"project_id": "prj_01h455vb4pex5vsknk084sn02q", "role": "developer"},
      {"project_id": "prj_01h455vb4pex5vsknk085bbbb", "role": "viewer"}
    ]
  }'
```

- Leave out `role` to keep the org role; leave out `grants` to keep the project roles.
- `"grants": []` removes every project role.
- Changes apply at the member's next request. Its personal tokens follow at once, since a token acts as its
  member's current roles.
- Every change is audited with the old and new roles.

Find ids with `members.list`. It searches name and email (`q`) and narrows by org role (`role`):

```sh
curl "https://ket.example.com/api/v1/orgs/<org_id>/members?q=ana&limit=20" \
  -H "Authorization: Bearer ket_pat_…"
```

The org id is in `GET /api/v1/me` and on **Settings → General**.

## Owners

- Only an owner gives, changes or removes the `owner` role.
- The organization always keeps at least one owner. Making the last owner an admin, or removing it, is refused.
- An SSO group mapping never changes an owner's role.
- With **Enforce SSO** on, owners can still sign in with a password. Each such sign-in is audited as
  `auth.sso_bypass`.

Keep two owners, so one can recover the other.

## Remove a member

**Settings → Members**, the member's menu, **Remove**. Or `members.remove`:

```sh
curl -X DELETE https://ket.example.com/api/v1/orgs/<org_id>/members/<member_id> \
  -H "Authorization: Bearer ket_pat_…"
```

- The member loses its org role and every project role in this organization. Its account and its other
  organizations stay.
- Its personal tokens for this organization stop working at once: a token has no more authority than its
  member.
- Service account tokens it created keep working. `keys.list` marks those whose grants the creator no longer holds
  with `exceeds_creator: true`; review them in **Settings → API keys**.
- The dashboard asks for confirmation. An MCP client or the agent always does too.

## Require two-factor sign-in

**Settings → Security → Require two-factor sign-in**, or `org_security.update`. Members without a second
factor are refused in the organization (`403 two_factor_required`) until they turn it on at
**Account → Security**. SSO sign-ins pass. The page shows how many members still lack it.
[Single sign-on and two-factor sign-in](sso-and-2fa.md) has the details.

## Lost passwords and lost second factors

There is no password reset email.

- **The member can still sign in:** it changes its password at **Account → Security**. That ends its other
  sessions.
- **Lost authenticator, recovery codes kept:** a recovery code signs in once in place of the 6-digit code; then
  **New recovery codes**.
- **Locked out entirely:** an owner runs on the server

  ```sh
  docker compose exec ket /opt/ket/bin/ket-entry admin create ana@example.com --reset
  ```

  It sets a new password, ends every session of that account and makes it an owner of the organization. Lower the
  role afterwards with `members.update`. Pass `--org <slug>` when the server has several organizations.

## Sessions

**Account → Security** lists the member's own dashboard sessions, with **Revoke** for one or for all others. A
password change or a `--reset` ends them too. Removing a member from the organization stops its access there
at the next request.

## What a member sees

`GET /api/v1/me` answers for the signed-in member or token: its organizations, the projects and environments it
can open, and its roles and permissions in each. The dashboard builds its sidebar from it, so a page a role
cannot use is hidden rather than disabled.
