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
   | GitHub App | Contents, Pull requests, Checks and Commit statuses: read and write (the manifest asks for them) |
   | GitHub fine-grained token | Contents, Pull requests and Commit statuses: read and write; Metadata: read; Administration: read if classic branch protection requires signed commits |
   | GitLab | `api` and `write_repository`, role Developer or higher |
   | Bitbucket Cloud | repository write, pull request write |
   | Bitbucket Data Center | repository write |
   | Gitea, Forgejo | `write:repository` |

2. Decide whose history counts. To take Ket's branches, tags and history to an empty repository, [move](#move-with-your-history): that does the rest of this list too. To follow a repository that already holds your scripts, go on here.
3. Add the integration's [webhook](forges.md#webhooks) with push and pull request (merge request) events, so a push deploys and an approval counts within seconds. Without it Ket looks every `poll_seconds` and `pr_poll_seconds`.
4. Open **Settings → Git → Connect a repository**, or call [`git_source.update`](../reference/api/scripts/git_source.update.md):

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

The repository needs a `scripts/` folder, or `path_prefix` naming the folder that holds it. Its branches win: Ket's branches of the same name move to where the forge's are, and an environment whose branch exists on the forge deploys what is there. Ket's other branches stay, and go to the forge with the next change to them. Linked remotes are switched off.

You need `scripts:deploy` on every environment and `integrations:read`. Syncs act as whoever saved the source last, with their permissions at that moment.

## Move with your history

**Settings → Git → Connect a repository**, with **This project's branches, tags and history**, pushes every branch and tag to an empty repository and then makes it the primary. No commit gets another id, so nothing deploys again. In the API it is [`git_source.migrate_to_forge`](../reference/api/scripts/git_source.migrate_to_forge.md):

```json
{ "project_id": "prj_...", "integration": "github", "repository": "acme/app", "dry_run": true }
```

`dry_run` changes nothing. It answers the `plan`: each branch and tag with its name on the forge, how many git objects go over, the branch rules worth having there, and the `blockers`:

| `reason` | Fix |
|---|---|
| `pending_deploy_requests` | approve or reject them first |
| `not_empty` | use an empty repository |
| `first_commit` | its only commit is the README the forge made: set `force_into_empty_branches`, and that commit moves to the branch `before-ket` |
| `unmapped_branch` | add an entry to `branch_map`, or delete the branch in Ket |

Without `dry_run` the move starts as a job; [`git_source.migration_status`](../reference/api/scripts/git_source.migration_status.md) shows its steps:

1. Commits, branches, deploys and pushes to Ket wait: they answer `423 migrating`. What runs keeps running, and a rollback still works and goes along.
2. The branches and tags are pushed.
3. The default branch and a webhook are set on the forge. When the token may not, the step ends as a `warning` with the reason, and you do it by hand. **Settings → Git** shows it until you dismiss it.
4. The forge becomes the primary, and writing works again.
5. With `apply_protection`, the branch of every environment is protected: no force pushes, no deletion, and an approved pull request where the environment requires approvals. Without it the plan only lists these rules. A branch that has a rule already keeps it, and the step says so as a `warning`: check that rule yourself.

Until step 4 the project works as before. A move that fails says why and is simply started again; it sends only what is missing. If the server running it stops, writing works again when the longest request it could be waiting for is over: `fetch_timeout_s` and two minutes. A server that comes back later leaves that move alone. If it stopped after step 4, the project has moved, and the step it was at ends as a `warning`.

You need `scripts:deploy` on every environment and `integrations:write`. The token needs to read and write contents; for steps 3 and 5 also administration (GitHub: Administration and Webhooks; GitLab: role Maintainer; Bitbucket: repository admin and webhooks; Gitea, Forgejo: an administrator of the repository). A [linked remote](../scripts/git.md#linked-remotes) of the same repository hands over its branch map.

### Back to Ket

**Move back to Ket** ([`git_source.migrate_to_ket`](../reference/api/scripts/git_source.migrate_to_ket.md)) follows the forge a last time and makes Ket's repository the primary, again with the same commit ids. The forge's repository stays as it is; its open pull requests are closed in Ket only. With `keep_as_mirror` Ket keeps reading it: what is pushed there shows on read-only branches `mirror/<branch>` and never deploys. For a private repository, name a project secret with a token that may read it in `mirror_secret`.

Is the forge gone? `git_source.update` with `mode: ket` switches at once, from what Ket has.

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

When the forge's rules keep Ket from writing to a branch, the change becomes a branch `ket/<member>/<id>` and a pull or merge request; nothing changes in Ket until it is merged. The answer has `forge.pull_request`. A deploy to an environment whose branch is protected works the same way: merging the request deploys it. Ket deletes its branch when the request is over (`delete_branches`).

Set `protected: refuse` to get the error `forge_protected` instead. To let Ket write directly, allow its App or token to bypass the rule on the forge (on GitHub, "Bypass list" of the ruleset). Ket pushes first and only opens a request when that is refused, so the exemption counts at once. The token of an administrator may be exempt already: use a GitHub App or a token with fewer rights if Ket's changes should always be reviewed.

## Pull requests

`forge_pull_requests.list` shows the pull and merge requests into every branch Ket follows: those Ket opened and those opened on the forge. Each head is built when it arrives.

One into an environment's branch also gets a [deploy request](../scripts/git.md): the scripts it changes, against what is live. New commits make a new one, so an approval never covers what nobody saw. What happens on either side shows on the other:

| On the forge | In Ket |
|---|---|
| approved | the deploy request is approved, if the approval counts |
| changes requested by somebody whose approval would count | an approval from the forge is taken back |
| merged | the change deploys, or waits when the environment requires an approval and there is none |
| closed | the deploy request is rejected |

### Which approvals count

`deploy_approval` says where a deploy can be approved: `forge_or_ket` (default), `ket` or `forge`. An approval on the forge counts when:

- it is for the latest commit
- the account belongs to a member of the organization
- that member had no part in the change: they did not open it, and neither committed nor pushed to it, also not with a private email
- they have `scripts:deploy` on the environment, and `scripts:grant` when scripts ask for new capabilities

`forge_pull_requests.get` lists each review with `counts` and, when it does not, `why`.

After the merge Ket compares what arrived on the environment's branch with what was approved. If it holds anything else, say a commit somebody pushed in between, the deploy waits for an approval of its own.

An approval in Ket is also given on the forge, as the integration's account. A forge does not let an account approve its own pull requests, so for those that Ket opened make `ket/approval` a required status check, or let a person review on the forge.

### Whose account is it

Ket takes an account for the member with its email when the forge shows one it verified: the public email on GitHub and GitLab. `match_email: any` trusts every forge's emails, `off` none.

Link an account explicitly when its email is hidden or another one:

```json
{
  "org_id": "org_...",
  "member_id": "mem_...",
  "project_id": "prj_...",
  "link": [{ "integration": "github", "login": "ada" }]
}
```

[`members.forge_identities_update`](../reference/api/projects/members.forge_identities_update.md) links your own accounts; for somebody else's you need `members:manage`. On Bitbucket Cloud `login` is the account id (`557058:...`), since names are not unique there and the API shows no emails.

The same mapping says who a push or merge acts as. A member who may not write scripts in Ket but can push to the forge gets a deploy request instead of a deploy. A push by an account without a member acts as whoever set up the source.

### Merge or close from Ket

`forge_pull_requests.merge` merges on the forge (`method`: `merge`, `squash`, `rebase`; left out, as the repository is set up) and follows it at once. Into an environment's branch you need `scripts:deploy` there, a head that builds and the approval the environment requires. The forge's rules apply too; its refusal comes back as `forge_rejected`. `forge_pull_requests.close` gives one up. On Bitbucket Data Center project and repository tokens cannot merge: use a personal one.

### Forks

Ket shows a pull request from a fork but neither builds nor deploys it: whoever wrote it cannot write to your repository. Push the branch to the repository itself to have it checked.

## Checks on the forge

Ket reports on every branch that moves and every open pull request, with a link to its page in Ket:

| Status | Says |
|---|---|
| `ket/build` | every script of the commit builds, with type-check warnings |
| `ket/test` | the [test cases](../scripts/testing.md#test-cases-in-the-repository) of the scripts that changed passed |
| `ket/approval` | pull requests into an environment's branch: whether the deploy is approved, and why a review does not count |
| `ket/deploy/<env>` | the environment's branch: deployed, waiting for approval, or rejected |

With a GitHub App, build and tests are one check run, `Ket`, with annotations on the lines and the capabilities a change adds. "Re-run" on GitHub builds and tests again. Make them required checks on the forge to gate merges on them.

A forge that does not take a report changes nothing else: `git_source.get` says why in `checks_error`. `checks: false` turns the reports off.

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
| `write_log_days` | 90 | 1 to 3,650; how long Ket keeps its record of finished writes and pushes |
| `deploy_approval` | `forge_or_ket` | `forge_or_ket`, `ket`, `forge` |
| `match_email` | `verified` | `verified`, `any`, `off` |
| `checks` | `true` | report to the forge |
| `delete_branches` | `true` | delete the branches Ket opened a request from when it is over |
| `pr_poll_seconds` | 300 | 0: webhooks only; up to 86,400 |
| `test_timeout_s` | 120 | 5 to 600; for all test cases of one commit |

`mode: ket` makes Ket's repository the primary again without a last look at the forge ([Back to Ket](#back-to-ket) takes one).

## When something is wrong

[`git_source.get`](../reference/api/scripts/git_source.get.md) shows the last error, each branch with its own, and the writes that are on their way or failed. [`git_source.sync`](../reference/api/scripts/git_source.sync.md) follows the forge now and says what it did per branch.

| Message | Fix |
|---|---|
| refused the credentials | give the token or App write access to the repository's contents |
| MiB limit | raise `max_fetch_mib`, or set `path_prefix` |
| timed out | raise the setting the message names: `fetch_timeout_s` for a large history on a slow link, else `write_timeout_s` |
| lists no branches any more | the repository is empty or was replaced: Ket keeps what it has until a branch is back |
| whoever set up this git source can no longer write scripts here | save the source again as a member who can |
| `423 migrating` | a move is running: see its steps under **Settings → Git**, or `git_source.migration_status`, and try again when it is done |
| `acme/app refused the push` | a rule of the forge keeps Ket out: let the App or token bypass it, then start the move again |
| `pulls_error`: ... pull request 7: ... | Ket could not read that pull request; it tries again every `pr_poll_seconds` |
| `checks_error`: did not take ket/build | give the token write access to commit statuses (GitHub App: checks and commit statuses), or set `checks: false` |
| a review does not count: no Ket member | link the account ([above](#whose-account-is-it)) |
| a branch says a build failed | fix the script on the forge or in Ket; Ket tries the same commit again every ten minutes, and at once when the branch moves |

After `alert_after` failed syncs in a row Ket sends the webhook event `git_source.failing`, and `git_source.recovered` after the next clean one. Both, and `git_source.write_failed`, can be [alert rules](../admin/alerts.md). A move sends `git_source.migrated` when it is done. A failure never changes what is deployed.

## Limits

- A repository belongs to one project per `path_prefix`.
- Whoever can push to the repository can have their scripts built, and a branch map sends every branch by default. Elixir scripts are compiled inside Ket: give push access only to people you trust with the server when you use them.
- Ket reads 1,000 commits of a pull request. In a longer one it cannot tell who wrote it, so no approval counts: split it, or merge it on the forge and approve the deploy request of the environment's branch.
- GitLab and Bitbucket Cloud do not say which commit an approval was for. Ket goes by time: it counts when it came after the last commit.
- Bitbucket Cloud merges whatever the head is at that moment. A commit that slips in then waits for an approval of its own.
