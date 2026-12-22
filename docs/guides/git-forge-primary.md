# Keep your scripts on a git forge

Make a repository on GitHub, GitLab, Bitbucket (Cloud or Data Center), Gitea or Forgejo the primary one of a project. Ket then follows it, and everything you change in Ket goes there first. Reviews, branch rules and history stay on the forge; the script editor, the API, agents and the CLI keep working.

| | Ket's repository (default) | The forge's repository |
|---|---|---|
| Who writes | pushes to Ket, the dashboard, the API, agents, [linked remotes](../scripts/git.md#linked-remotes) | the forge; Ket sends its own changes there first |
| `git push` to Ket | works | refused: `primary is <url>` |
| Clone and fetch from Ket | works | works |
| Forge unreachable | no effect | what runs keeps running; saving and deploying from Ket waits until the forge is back |

A [linked remote](../scripts/git.md#linked-remotes) is the smaller step: Ket only reads it.

## Set it up

1. [Connect the forge](forges.md#connect-a-forge) with credentials that may write:

   | Kind | Needs |
   |---|---|
   | GitHub App | Contents and Pull requests: read and write (the manifest asks for both) |
   | GitHub fine-grained token | Contents and Pull requests: read and write; Metadata: read; Administration: read if classic branch protection requires signed commits |
   | GitLab | `api` and `write_repository`, role Developer or higher |
   | Bitbucket Cloud | repository write, pull request write |
   | Bitbucket Data Center | repository write |
   | Gitea, Forgejo | `write:repository` |

2. Add the integration's [webhook](forges.md#webhooks) with push events, so a push deploys within seconds. Without it Ket looks every `poll_seconds`.
3. Call [`git_source.update`](../reference/api/scripts/git_source.update.md):

   ```json
   {
     "project_id": "prj_...",
     "integration": "github",
     "repository": "acme/app",
     "branch_map": [
       { "forge": "production", "env": "production" },
       { "forge": "main", "local": "main" },
       { "forge": "*", "local": "$1" }
     ]
   }
   ```

The repository needs a `scripts/` folder, or `path_prefix` naming the folder that holds it. Its branches win: Ket's branches of the same name move to where the forge's are, and an environment whose branch exists on the forge deploys what is there. Push Ket's own history to the forge first if you want to keep it (`git clone` from Ket, then push). Ket's other branches stay, and go to the forge with the next change to them. Linked remotes are switched off.

You need `scripts:deploy` on every environment and `integrations:read`. Syncs act as whoever saved the source last, with their permissions at that moment.

## Which branch is what

`branch_map` maps forge branches to Ket's, first match wins. `forge` is a name or a glob, `$1` to `$9` are what its `*`s matched.

- `env`: an environment. A push to the branch deploys there, exactly like a push to `env/<env>` of Ket: builds, approvals and [deploy requests](../scripts/git.md) included. `auto_deploy: canary` (with `canary_percent`) deploys as a canary, `off` always writes a deploy request.
- `local`: a plain branch in Ket, for the editor and branch flags.

Without a map, `env/<env>` is the environment's branch, the forge's default branch is Ket's, and every other branch keeps its name.

A branch that nothing maps is ignored, and Ket cannot write to a branch without a counterpart (`unmapped_branch`). Tags are followed too, unless `path_prefix` is set. With `path_prefix` Ket's commits have ids of their own, since they hold only that folder; without one the ids are the forge's.

## Changes made in Ket

Saving a file, `git_commits.create`, creating, promoting or deleting a branch, and `scripts.deploy` all work the same way:

1. Ket takes over the branch's current state from the forge.
2. It builds the scripts and runs its own checks. What fails here never reaches the forge.
3. It pushes one commit, authored by the member. Only when the forge accepted it does Ket's branch move, or the deploy go live.

The answer's `forge` holds the forge's commit id and page.

`write_via` picks the transport: `push`, `api` (the forge's commit API) or `auto` (default): push, except to a branch that requires signed commits. Those the forge has to make itself; a GitHub App's are signed by GitHub and name the member as co-author. Bitbucket Data Center has no such API, so it takes `push` or `auto`.

### What does not wait for the forge

A rollback, the end of a canary (also an automatic one), an approved deploy request, and a renamed or deleted script take effect in Ket at once; the commit follows in the background and is retried for about a day. `git_source.get` lists such writes. If the forge refuses one, Ket gives it up and sends `git_source.write_failed`: make that commit by hand, or the next push to the branch undoes the change.

### The branch moved meanwhile

Pass the commit you started from as `parent`. When the branch has moved, `on_conflict` decides:

- `fail` (default): 409 with `reason: stale_base`, the new `head` and the `conflicts`
- `rebase`: the change goes on top of the new head if the files it changes did not move
- `branch`: the change becomes a branch of its own and a pull request

Ket never force-pushes.

### Protected branches

When the forge's rules keep Ket from writing to a branch, the change becomes a branch `ket/<member>/<id>` and a pull or merge request; nothing changes in Ket until it is merged. The answer has `forge.pull_request`, and `forge_pull_requests.list` shows them all. A deploy to an environment whose branch is protected works the same way: merging the request deploys it.

Set `protected: refuse` to get the error `forge_protected` instead. To let Ket write directly, allow its App or token to bypass the rule on the forge (on GitHub, "Bypass list" of the ruleset). Ket pushes first and only opens a request when that is refused, so the exemption counts at once. The token of an administrator may be exempt already: use a GitHub App or a token with fewer rights if Ket's changes should always be reviewed.

## Settings

| Setting | Default | |
|---|---|---|
| `path_prefix` | the root | folder that holds `scripts/` |
| `branch_map` | see above | up to 50 entries |
| `write_via` | `auto` | `auto`, `push`, `api` |
| `protected` | `pull_request` | `pull_request`, `refuse` |
| `branch_prefix` | `ket/` | start of the branches Ket opens requests from |
| `poll_seconds` | 60 | 0: webhooks only; up to 86,400 |
| `write_timeout_s` | 60 | 5 to 300 |
| `max_fetch_mib` | 200 | 10 to 2,000; the largest history one sync may download |
| `fetch_timeout_s` | 600 | 30 to 3,600; how long that download may take. 600 MiB need about 160 s at 30 Mbit/s |
| `alert_after` | 3 | 1 to 1,000 failed syncs in a row before `git_source.failing` is sent |
| `write_log_days` | 90 | 1 to 3,650; how long Ket keeps its record of finished writes |

`mode: ket` makes Ket's repository the primary again. It goes on from what it has, and works even when the forge is gone.

## When something is wrong

[`git_source.get`](../reference/api/scripts/git_source.get.md) shows the last error, each branch with its own, and the writes that are on their way or failed. [`git_source.sync`](../reference/api/scripts/git_source.sync.md) follows the forge now and says what it did per branch.

| Message | Fix |
|---|---|
| refused the credentials | give the token or App write access to the repository's contents |
| MiB limit | raise `max_fetch_mib`, or set `path_prefix` |
| timed out | raise the setting the message names: `fetch_timeout_s` for a large history on a slow link, else `write_timeout_s` |
| lists no branches any more | the repository is empty or was replaced: Ket keeps what it has until a branch is back |
| whoever set up this git source can no longer write scripts here | save the source again as a member who can |
| a branch says a build failed | fix the script on the forge or in Ket; Ket tries the same commit again every ten minutes, and at once when the branch moves |

After `alert_after` failed syncs in a row Ket sends the webhook event `git_source.failing`, and `git_source.recovered` after the next clean one. Both, and `git_source.write_failed`, can be [alert rules](../admin/alerts.md). A failure never changes what is deployed.

## Limits

- A repository belongs to one project per `path_prefix`.
- Ket does not follow a pull request after it opened it: its `state` stays `open`.
- Deploys that come from the forge are recorded as the member who set up the source, not as the one who pushed.
