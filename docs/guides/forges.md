# Git forges: releases and debug files

Ket reads releases, deploys and debug files from GitHub, GitLab, Bitbucket (Cloud and Data Center), Gitea and Forgejo. A forge can also hold a project's scripts: see [Keep your scripts on a git forge](git-forge-primary.md).

## Connect a forge

Create an integration of kind `github`, `gitlab`, `bitbucket`, `bitbucket_dc`, `gitea` or `forgejo` (`integrations.create`). Set `base_url` for a self-hosted instance (GitHub Enterprise Server `https://<host>/api/v3`, GitLab `https://<host>/api/v4`, Bitbucket Data Center `https://<host>/rest/api/latest`, Gitea/Forgejo `https://<host>/api/v1`). Credentials go to the vault; they are never returned.

| Kind | Credentials |
|---|---|
| `github` | **GitHub App** (`auth: app`): run `integrations.github_app_manifest`, open the returned form, approve on GitHub, then `integrations.github_app_complete` with the `state` and `code` GitHub sends back; install the App on your repositories. Or `auth: token` with a fine-grained personal access token. |
| `gitlab` | project, group or personal access token with `read_api` (or `api`) |
| `bitbucket` | repository/project/workspace access token, or an API token with your Atlassian `email` (`token_type: api_token`); app passwords are not accepted |
| `bitbucket_dc` | HTTP access token |
| `gitea`, `forgejo` | access token with `read:repository` |

In the dashboard, **Settings → Integrations → Source control → GitHub** walks through the App: name it, approve it on GitHub, install it on repositories. Ket notices the installation by itself.

`integrations.test` checks the credentials and lists what they can and cannot do: read releases and CI artifacts, push, open pull requests, post statuses. `forges.repos` and `forges.branches` list what the integration can see.

## Webhooks

Each forge integration has an inbound endpoint (its URL and secret are on the integration). [Moving a project to a forge](git-forge-primary.md#move-with-your-history) adds it by itself; otherwise add it as a repository webhook with the secret:

- GitHub: the App's webhook is set by the manifest; with a token, add a webhook (JSON, secret) for `release`, `create`, `push`, `deployment_status`, `workflow_run`, and `pull_request` and `pull_request_review` if the project's [scripts are there](git-forge-primary.md#pull-requests).
- GitLab: a webhook with the secret as **signing token** (preferred) or secret token, for Push and Merge request (if the project's [scripts are there](git-forge-primary.md)), Tag push, Release, Deployment, Pipeline and Job events.
- Bitbucket Cloud/DC: a webhook with a secret for repository push (Cloud `repo:push`, DC `repo:refs_changed`) and, if the project's scripts are there, every pull request event.
- Gitea/Forgejo: a webhook with a secret for push, create, release and workflow runs, and for pull requests and their reviews if the project's scripts are there.

Webhooks are optional: every source is also polled (5 minutes, Bitbucket Cloud 10; a [git source](git-forge-primary.md) every minute).

## Release source

**Settings → Crashes → Releases & symbols**, or `release_sources.update` on a project: `integration` (`int_` id or name), `repository` (`owner/name`; GitLab group/project path; Bitbucket `workspace/repo`; Data Center `PROJECT/slug`), `enabled` and `config` (merged; a null value removes a key):

- `from`: `releases` (default) or `tags` (Bitbucket has tags only)
- `tag_filter` (glob, default `*`), `include_prereleases` (true), `drafts` (false)
- `version_template` (default `{tag}`) and `templates` (`[{match, template}]`) so the version matches what your SDK sends, e.g. `{"match": "web-v*", "template": "web@{version}"}`. Placeholders: `{tag}`, `{tag_without_v}`, `{version}`.
- `environment_map`: forge environment (or branch, on Gitea/Forgejo/Bitbucket) → Ket env slug, for deploy markers
- `path_map`: stack path prefix → repo path prefix (e.g. `{"webpack://./src/": "src/"}`) for suspect commits

`release_sources.sync_now` syncs at once; `release_sources.get` shows status, stats and the last error. New releases send the `release.imported` webhook. `releases.commits` lists a release's commits; `issues.get` shows up to 3 suspect commits for issues first seen (or regressed) in a release with commits.

## Debug artifact source

**Settings → Crashes → Releases & symbols**, or `artifact_sources.update`: `integration`, `repository` and `config.rules` (≤ 20, first match wins):

```json
{"rules": [
  {"source": "release_asset", "match": {"name_glob": "*.dSYM.zip"}, "type": "dsym", "unzip": true},
  {"source": "ci_artifact", "match": {"name_glob": "sourcemaps", "workflow": "build.yml", "branch": "main"}, "type": "bundle"},
  {"source": "ci_artifact", "match": {"name_glob": "*", "job": "build:android", "path": "app/build/outputs/mapping/release/mapping.txt"}, "type": "proguard"},
  {"source": "download", "match": {"name_glob": "symbols-*.zip"}, "type": "breakpad", "unzip": true}
]}
```

`source`: `release_asset` (GitHub, GitLab release links, Gitea, Forgejo), `ci_artifact` (GitHub Actions, GitLab jobs, Gitea ≥ 1.24, Forgejo ≥ v16) or `download` (Bitbucket Cloud Downloads; Bitbucket has no pipeline artifact API, so upload to Downloads from the pipeline). `type`: `bundle`, `sourcemap`, `dsym`, `proguard`, `breakpad`, `elf`, `pdb`, `macho`, `pe`, `wasm` or `auto`. `release` defaults to `{release}` (the release of the forge release or of the CI run's commit); a template may use `{tag}`, `{branch}`, `{sha}`. Limits: `per_run_bytes` (5 GiB), `per_day_bytes` (20 GiB); GitLab release links on another host need `allow_external: true`.

`forges.preview_rules` shows what the rules would fetch from the last 5 releases and recent runs, without fetching. Files Ket already has (same SHA-256) are not uploaded again.
