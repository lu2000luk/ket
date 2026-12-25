# Deploy with git

Every project has a git repository that Ket serves itself. Each environment is a branch: pushing to
`env/production` deploys to production. Other branches build, and branch flags can route some users to them.

```sh
git clone https://ket.example.com/acme/shop.git
cd shop
git checkout env/staging
$EDITOR scripts/welcome/index.ts
git commit -am "Welcome only verified users"
git push origin env/staging
```

```text
remote: building scripts/welcome ... ok
To https://ket.example.com/acme/shop.git
   3f2a1c0..9b7e4d2  env/staging -> env/staging
```

The repository is a view of the scripts Ket stores; the dashboard editor, the API, the agent and `git push` all
write the same history. Nothing needs to be kept in sync.

## Sign in

The clone URL is `https://<host>/<org>/<project>.git`; the **Repository** page shows it under **Clone**. Git asks for
a user name and a password:

- your member email and your login password, or
- any user name and an API key (`ket_pat_…` personal, `ket_sat_…` service) whose surfaces include `git`.

When the organization requires two-factor sign-in or SSO, only API keys work: git cannot do either. Ten failed
attempts in five minutes from one address and user name are refused with `429`.

## Branches

| Branch | Meaning | Who may push |
|---|---|---|
| `env/<env>` (one per environment) | the scripts of that environment: a push deploys | `scripts:deploy` on the environment; fast-forward only, never deleted by a push |
| `main` (default) | free; starts as production's scripts | `scripts:write` |
| any other branch | free: built on push, deployed only through [branch flags](#branch-flags) | `scripts:write`; force pushes allowed unless the name matches a protected pattern |
| `refs/ket/deployed/<env>` | what is live in that environment (read-only) | Ket only |

`env/<env>` and `refs/ket/deployed/<env>` differ only while a deploy request waits, or after one was rejected. The
**Repository** page shows per environment its head, the deployed commit and how many commits are not deployed.

Branch names follow git's rules, at most 100 bytes; the `env/` prefix is reserved. **Settings → Git** sets the
default branch, the protected branch patterns (`*` globs that refuse force pushes and deletes) and the maximum
number of branches (default 100).

## Repository layout

```text
scripts/
  welcome/
    index.ts          entry (or the file script.json names)
    format.ts
    package.json      npm ranges
    ket.lock          pinned npm imports
    script.json       {"name": "Welcome", "runtime": "js", "entry": "index.ts"}
  crash-alerts/
    index.ts
  orders-to-n8n/
    ket.external.json   an external script's only file
```

Each folder under `scripts/` is one script; its name is the slug. A new folder creates the script. `script.json`
is optional. A folder with `ket.external.json` is an [external script](external-scripts.md). Other non-source files in a folder are ignored. Removing a folder from an environment branch ends that
script's deployment there.

## What a push does

1. **Authorizes** each ref: your permissions, your key's grants (a key can be limited to branch patterns such as
   `ci/*`) and fast-forward rules.
2. **Builds** every changed `scripts/<slug>/` folder, at most four at once. A folder whose exact tree was built
   before reuses that version, so promoting staging to production rebuilds nothing.
3. **Refuses the ref** when a build fails: `ng env/staging build failed: scripts/welcome: <first diagnostic>`.
   Nothing moved; fix and push again.
4. **Commits** the ref update. With `git push --atomic`, all refs move or none.
5. **Deploys** (for `env/<env>`): the changed folders become deployments, with the same capability and approval
   gates as [a dashboard deploy](deploying.md#what-a-deploy-does). When an approval is needed the push is still
   accepted and prints `remote: deploy to production waits for approval: <link>`.

### Push options

```sh
git push -o ket.canary=10 -o ket.message="New welcome copy" origin env/production
```

| Option | Effect |
|---|---|
| `ket.canary=<1..100>` | changed scripts that already run stable deploy as a canary at that share, then step up through those of 25, 50 and 100 % above it while healthy; new scripts deploy stable |
| `ket.message=<text>` | the deploy reason (up to 1000 characters) |

Any other `ket.*` option rejects the push.

### Promote between environments

```sh
git push origin env/staging:env/production
```

A fast-forward from staging to production deploys staging's scripts to production. The **Promote** button on the
**Repository** page and [`git_branches.promote`](../reference/api/scripts/git_branches.promote.md) do the same,
with a merge commit when a fast-forward is not possible.

## Protected environments and deploy requests

An environment can require a second member's approval for deploys: **Settings → Environments → &lt;env&gt; →
Protection**, or [`environments.protection_update`](../reference/api/projects/environments.protection_update.md)
with `require_approval: ["scripts:deploy"]` (add `"flags:write"` to gate flag changes too).

In a protected environment every deploy path (dashboard, API, CLI, git push, linked remote, branch flag) writes a
**deploy request** instead of deploying:

1. The request lists each script's change from the live version to the requested one, with a diff, and the new
   capabilities it asks for.
2. Another member opens **Repository → Deploy requests** and presses **Approve and deploy**. The approver must not
   be the requester, must sign in interactively (not with an API key), needs `scripts:deploy` on the environment,
   and `scripts:grant` when capabilities are added.
3. **Reject** closes it; the requester can **Withdraw** their own. Nothing changes live. The environment branch
   keeps the rejected commit (Ket never rewrites history); the next push carries the changes again.

A newer request for the same environment and branch supersedes a pending one. If a script's live version changed
since the request was made, approving it fails and names the scripts; make a new request.

Operations: [`deploy_requests.list`](../reference/api/scripts/deploy_requests.list.md),
[`get`](../reference/api/scripts/deploy_requests.get.md),
[`approve`](../reference/api/scripts/deploy_requests.approve.md),
[`reject`](../reference/api/scripts/deploy_requests.reject.md). Approving and rejecting are for people only: the
agent and MCP clients cannot do either.

## Branch flags

A **branch flag** routes some users to the scripts of a free branch, for previews and A/B tests of script code.

- **Scope**: which scripts and hooks it routes, as selectors: `"checkout"`, `"pricing-*"`,
  `"pricing-*#http.route:*"` (`*` globs).
- **Variants**: a branch name, `{"base": "<branch>", "scripts": {"<slug>": "<other branch>"}}`, or `null` (no
  routing, the control).
- **Targeting**: the flag's usual rules and rollout decide each user's variant.

For each handler of an invocation, Ket takes the enabled branch flags whose scope matches, most specific first
(script and hook named, then script only, then glob and hook, then glob only), then by the flag's branch priority.
The first flag whose variant names a branch with a deployment of that script wins. Otherwise the handler comes
from the environment branch, so a script missing on a branch always falls back.

Changing a branch flag in an environment is a deploy: it needs `flags:write` and `scripts:deploy`, and goes
through the same capability and approval gates. Branches that become referenced get branch deployments; branches
no longer referenced lose them. In the editor, the branch picker shows which flags route the selected branch.

## Linked remotes

Keep your scripts on GitHub, GitLab or Gitea and let Ket follow them: **Repository → Linked remotes → Link a
remote**, or [`git_remotes.create`](../reference/api/scripts/git_remotes.create.md).

| Setting | Meaning |
|---|---|
| Repository URL | HTTPS only |
| Token secret name, Token | the access token, stored as a project secret |
| Path prefix | the folder of the remote repository that holds `scripts/` |
| Branch map | one rule per line: `main = env/staging`, `feature/* = $1` |
| Auto-deploy | for environment branches: **Deploy stable**, **Deploy as canary** (with **Canary (%)**), or **Off (deploy request)** |
| Poll every (s) | `0` for webhooks only, else 60 to 86400 |

Ket creates an incoming webhook for the link and shows its URL and secret once: add them to the remote's webhook
settings. A delivery triggers a sync; Ket always fetches the content itself. **Sync now** syncs at once.

Each remote commit under the path prefix becomes a Ket commit on the mapped branch, then follows the push flow
above. Mapped branches refuse direct pushes (`ng … mirrored from <url>`), so they never diverge. The link acts as
the member who created it; their permissions are checked on every sync. After three failed syncs in a row Ket
sends the `git_remote.failing` webhook event, and `git_remote.recovered` after the next clean one.

To make the forge the source of truth instead, with Ket pushing its own changes there first, see
[Keep your scripts on a git forge](../guides/git-forge-primary.md).

## Limits

| | Limit |
|---|---|
| Pack size | 50 MB, 100,000 objects |
| Push duration | 120 s (builds are cached by tree, so a retry is fast) |
| Branches | 100 by default |
| Transport | HTTPS smart protocol; fetch uses protocol v2; no SSH |
| Object format | SHA-1 |

## Next

- [Deploy a script](deploying.md): canaries and rollbacks.
- [Write a script](writing.md): the editor's branch picker.
