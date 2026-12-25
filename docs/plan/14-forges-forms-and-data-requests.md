# 14 — Forges, form platforms and the data request form

Status: v1 plan · 2026-11-30. Owner ruling R-32 (10-decisions Part 2). Roadmap track **H** (09, #265–#278). This file is binding for git forges (GitHub, GitLab, Bitbucket, Gitea, Forgejo) as release, debug-artifact and primary git sources; for form platforms as survey sources; and for the data request form. It builds on the integrations framework of 12 §2 (R-30) and does not repeat it. Where it disagrees with 03 §21, 06 §2.5.4, §2.7.3, §3.5 or §5.6, or 12 §2.3, this file wins.

Why a new file and not more of 12: 12 covers tools that sit next to Ket (notifications, automation, telemetry, analytics imports). The forge work changes where a project's source of truth lives (03 §21) and the form generator is compliance intake on the public listener; both need their own model sections, and 12 is already long. The new integration kinds are still listed in the 12 §2.3 catalog.

Every API fact below was checked against the vendor's docs or source on 2026-11-30; sources are linked inline. Where an API cannot do what the owner asked, the section says so.

## 1. Goals and non-goals

Goals

- **G1 Releases from the forge.** A project linked to a repository on GitHub, GitLab, Bitbucket, Gitea or Forgejo gets its releases (version, date, notes, commit, URL) and deploy markers from the forge continuously, so crash health, regressions and suspect commits tie to them without `ket releases new` in CI.
- **G2 Debug artifacts from the forge.** Source maps, dSYMs, ProGuard/R8 mappings and Breakpad symbols attached to releases or produced by CI are pulled into Ket's debug artifact store and matched by release and debug id.
- **G3 The forge as the primary git repository.** Instead of the Ket-hosted repository (03 §21), a project may make a forge repository its source of truth: Ket follows it, deploys from its branches, writes every Ket-side edit back to it, and maps deploy approvals to pull/merge requests with Ket's results posted as checks.
- **G4 Form platforms as survey sources.** A Ket survey may be a form on Google Forms, Typeform, Tally, Jotform, SurveyMonkey, Formbricks, LimeSurvey or Fillout (and any tool through a generic webhook kind); definitions and responses are imported continuously, respondents are linked to Ket users through hidden fields, and imported responses behave like native ones.
- **G5 A data request form generator.** The Ket admin builds a data request form for the app's end users, served as a hosted page, an embeddable widget and an Op; verified submissions become Ket DSR requests with jurisdiction deadlines and status messages to the requester.

Non-goals

- No SSH transport, no git LFS and no flags/config-as-code files in the repository (they stay in Later #189).
- No two-way sync where both Ket and the forge accept writes independently: in forge-primary mode the forge is the only writer of record (§7.1).
- No forge issue tracker sync beyond the existing tracker links (06 §2.7, `issues.link`).
- No form builder for the platforms: Ket imports forms, it does not create or edit them on Google Forms or Typeform.
- No legal advice: deadlines and request types ship as editable defaults, and the docs say so.
- No benchmarks run by agents (owner rule).

## 2. What exists today

| Piece | Where | Used for |
|---|---|---|
| Ket-hosted git repo per project, `env/<env>` branches, deploy requests, `refs/ket/deployed/<env>` | `Ket.Git`, `Ket.Scripts.GitDeploy`, `deploy_requests` (03 §21.1–§21.5, #158/#159) | unchanged in `ket` mode; the follower and deploy engine of forge mode |
| Linked remotes: pull mirroring from GitHub, GitLab, Gitea with webhook presets and polling, branch map, auto-deploy | `Ket.Git.Client`, `Ket.Git.Mirror`, `Ket.Scripts.GitRemotes`, `git_remotes` (03 §21.6, #161); settings copy "Mirror a GitHub, Gitea or GitLab repository" | the import half of forge-primary mode (§7.2) |
| Releases, deploy markers, semver ordering, regressions, release health | `Ket.Crashes.Releases`, `releases`, `release_deploys`, Ops `releases.create/deploy/deploys/list/health` (06 §2.7, #87) | targets of the release import (§5) |
| Debug artifact uploads and processing | `artifacts.create_upload` / `artifacts.finalize`, `debug_artifact_uploads` (`aup_`), `Ket.Crashes.Jobs.ProcessArtifact`, `ket-symbolizer` (06 §2.5, #86) | targets of the artifact import (§6) |
| Surveys: per-question types `nps`, `csat`, `ces`, `rating`, `single_choice`, `multi_choice`, `open_text`; responses as feedback items; `surveys.results` | `Ket.Feedback.Surveys`, `surveys`, `survey_states` (06 §3.5, #91) | targets of the form import (Part B) |
| DSR pipeline: `access`, `erase`, `object`, `restrict`, `rectify`, store registry, exports, suppressions | `Ket.Compliance.DSR`, `data_subject_requests`, Ops `dsr.create/list/get/cancel/download` (06 §5.6, #95) | where form submissions go (Part C) |
| Integrations framework, inbound endpoints with Verify schemes, runs and cursors, Cap verification | `Ket.Integrations` (12 §2, §8, #230, #242) | every new kind here is an integration kind |
| Public pages served by Ket | preference center `/p/v1/prefs/<token>` (05 §11.8, #118, not built yet) | the data request page uses the same `/p/v1` family (§16.1) |

## 3. New integration capabilities and kinds (added to 12 §2.3)

| Capability | Direction | Meaning |
|---|---|---|
| `release_source` | in | releases, tags and deployments become Ket releases and deploy markers (§5) |
| `artifact_source` | in | release assets and CI artifacts become debug artifacts (§6) |
| `git_source` | in + out | the project's primary git repository (§7) |
| `survey_source` | in | form definitions and responses become Ket surveys and survey responses (Part B) |

| Kind | Provides | Section |
|---|---|---|
| `github` (github.com, GitHub Enterprise Server/Cloud), `gitlab` (gitlab.com, self-managed), `bitbucket` (Cloud; Data Center as `bitbucket_dc`), `gitea`, `forgejo` | `release_source`, `artifact_source`, `git_source` | Part A |
| `google_forms`, `typeform`, `tally`, `jotform`, `surveymonkey`, `formbricks`, `limesurvey`, `fillout`, `form_webhook` | `survey_source` | Part B |

A forge integration is installed at org level (one GitHub App installation or token for many projects) or project level; each project that uses it names the repository in its own config (`integration_env_overrides` are not used for forges: the repository is project-level, like the git repo).

# Part A — Git forges

## 4. Forge kinds (`Ket.Forges`)

`Ket.Forges` is a new Boundary context (01 §3.1) holding one client module per forge behind `Ket.Forges.Forge` (`repos/2`, `branches/3`, `tags/3`, `releases/3`, `release_assets/3`, `ci_artifacts/3`, `download/3`, `compare/4`, `commit_files/4`, `create_pr/3`, `pr/3`, `reviews/3`, `approve/3`, `merge/4`, `post_status/4`, `protection/3`, `verify_webhook/3`). It depends only on `Ket.Integrations` (credentials, egress) and is used by integrations (the kinds), git (§7) and crashes (§5, §6). All traffic goes through `Ket.Egress` (private networks allowed, R-1), HTTPS only, with each forge's base URL configurable for self-hosted instances.

### 4.1 Versions and auth

| Forge | Base URL (config `base_url`) | Credentials (vault) | Git over HTTPS username | Notes |
|---|---|---|---|---|
| `github` | `https://api.github.com`; GHES `https://<host>/api/v3` | **GitHub App (recommended)**: app id/client id, private key (PEM), installation id; Ket signs an RS256 JWT (`iat` −60 s, `exp` ≤ 10 min, `iss` = client id) and exchanges it at `POST /app/installations/{id}/access_tokens` for a 1 h installation token scoped to the chosen repositories and permissions (refreshed at 50 min) ([JWT](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-json-web-token-jwt-for-a-github-app), [apps API](https://docs.github.com/en/rest/apps/apps)). Alternative: fine-grained PAT (single owner, selected repos, expiry up to 366 days or none; **cannot use the Checks API**) ([PATs](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens)) | `x-access-token` | installation tokens may change format; Ket stores them opaque |
| `gitlab` | `https://gitlab.com/api/v4`; self-managed `https://<host>/api/v4` | project or group access token (bot user with a role; Premium/Ultimate on gitlab.com, any tier self-managed; expiry required by default, max 365 days unless the admin changes it) or a personal access token; scopes `api` (or `read_api` + `read_repository` + `write_repository`) ([project tokens](https://docs.gitlab.com/user/project/settings/project_access_tokens/), [group tokens](https://docs.gitlab.com/user/group/settings/group_access_tokens/)) | `oauth2` (any non-blank name works) | Ket warns 14 days before the stored token's expiry (health `degraded`, alert metric `integration.failing` when expired) |
| `bitbucket` (Cloud) | `https://api.bitbucket.org/2.0` | repository / project / workspace **access token** (Bearer; project and workspace tokens need Premium) or a scoped **API token** (Basic `email:token` or Bearer; push needs `write:repository:bitbucket`) ([access tokens](https://support.atlassian.com/bitbucket-cloud/docs/using-access-tokens/), [API tokens](https://support.atlassian.com/bitbucket-cloud/docs/using-api-tokens/)). **App passwords are not accepted**: no new ones since 2025-09-09 and existing ones were disabled on 2026-06-09 ([Atlassian](https://www.atlassian.com/blog/bitbucket/bitbucket-cloud-enters-phase-2-of-app-password-deprecation)) | `x-token-auth` (access tokens), `x-bitbucket-api-token-auth` (API tokens) | |
| `bitbucket_dc` (Data Center 9.x/10.x) | `https://<host>/rest/api/latest` | HTTP access token (personal, project or repository; Bearer for project/repo tokens) ([docs](https://confluence.atlassian.com/bitbucketserver/http-access-tokens-939515499.html)) | `x-token-auth` | Atlassian's Data Center end of life (2029-03-28) **exempts Bitbucket Data Center** ([licensing](https://www.atlassian.com/licensing/data-center-end-of-life)), so the kind is kept; the docs note project/repository tokens "cannot merge pull requests", so merge-from-Ket needs a personal token there |
| `gitea` | `https://<host>/api/v1` | access token with scopes `write:repository` (+ `read:user` for member mapping), `Authorization: token <t>` ([API usage](https://docs.gitea.com/development/api-usage)) | token as password | Gitea moved from 1.x to v28.x in 2026-09; Ket needs ≥ 1.20 (multi-file contents) and ≥ 1.24 for CI artifacts |
| `forgejo` (incl. Codeberg) | `https://<host>/api/v1`; Codeberg `https://codeberg.org/api/v1` | access token, optionally repository-scoped (`repositories[]`, Forgejo ≥ v15) | token as password | `/api/v1/version` answers e.g. `17.0.2+gitea-1.22.0`; Ket reads it at install and turns off features the version lacks |

**GitHub App setup in one click.** `integrations.github_app_manifest` returns a form that posts an app manifest (name `Ket (<instance host>)`, webhook URL = the integration's inbound endpoint, permissions: Contents read/write, Metadata read, Pull requests read/write, Checks read/write, Commit statuses read/write, Actions read, Deployments read; events: `push`, `create`, `release`, `pull_request`, `pull_request_review`, `check_run`, `workflow_run`, `deployment_status`, `installation`) to `https://github.com/settings/apps/new` (or the org's page, or the GHES host); GitHub redirects back with `?code=`, and Ket finishes with `POST /app-manifests/{code}/conversions`, which returns the app id, client id, client secret, webhook secret and private key, stored in the vault (all within the 1 h the code is valid) ([manifest flow](https://docs.github.com/en/apps/sharing-github-apps/registering-a-github-app-from-a-manifest)). The installation id comes from the `installation` webhook or `GET /repos/{o}/{r}/installation`. On GHES the same flow uses the host's URLs (not documented for GHES 3.22; `integrations.test` checks it).

### 4.2 Endpoints used (verified 2026-11-30)

| Need | GitHub | GitLab | Bitbucket Cloud | Bitbucket DC | Gitea / Forgejo |
|---|---|---|---|---|---|
| Releases | `GET /repos/{o}/{r}/releases` (100 per page; drafts only with push access) ([docs](https://docs.github.com/en/rest/releases/releases)) | `GET /projects/:id/releases` (`tag_name`, `description`, `released_at`, `commit.id`, `assets.links`) ([docs](https://docs.gitlab.com/api/releases/)) | **no release object**: tags `GET /repositories/{w}/{r}/refs/tags` (`name`, `target.hash`, `message`/`date` only for annotated tags) | **no release object**: tags `…/repos/{r}/tags` (no message or date) | `GET /repos/{o}/{r}/releases` ([Gitea API](https://gitea.com/api/swagger)) |
| Release files | assets: `GET …/releases/assets/{id}` with `Accept: application/octet-stream` (answers 200 or 302; ≤ 2 GiB per file) ([docs](https://docs.github.com/en/rest/releases/assets)) | release **links** only (to the generic package registry or any URL, `direct_asset_url`) ([links](https://docs.gitlab.com/api/releases/links/)) | Downloads: `GET /downloads`, `GET /downloads/{filename}` (redirect) | none | `GET /releases/{id}/assets`, `browser_download_url` |
| CI artifacts | `GET …/actions/runs/{run_id}/artifacts`, `GET …/actions/artifacts/{id}/zip` (302 to a URL valid 1 minute; needs Actions read; default retention 90 days) ([docs](https://docs.github.com/en/rest/actions/artifacts)) | `GET /projects/:id/jobs/:job_id/artifacts`, `…/jobs/artifacts/:ref/download?job=` (default expiry 30 days) ([docs](https://docs.gitlab.com/api/job_artifacts/)) | **none**: no public pipeline-artifact API ([BCLOUD-19330](https://jira.atlassian.com/browse/BCLOUD-19330)); pipelines upload to Downloads instead | none | `GET …/actions/runs/{run}/artifacts`, `…/actions/artifacts/{id}/zip` (Gitea ≥ 1.24, Forgejo ≥ v16; not in Forgejo v15 LTS) |
| Multi-file commit (`write_via: api`) | `POST /git/blobs` → `POST /git/trees` (`base_tree`) → `POST /git/commits` (`parents`) → `PATCH /git/refs/heads/{b}` `force: false` ([trees](https://docs.github.com/en/rest/git/trees)) | `POST /projects/:id/repository/commits` with `actions[]` (create/update/delete/move/chmod, `last_commit_id` per file) ([docs](https://docs.gitlab.com/api/commits/)) | `POST /repositories/{w}/{r}/src` multipart, `parents` = expected tip (409 if not) | `PUT …/browse/{path}` **one file per commit** (`sourceCommitId`) → Ket uses `push` on DC | `POST /repos/{o}/{r}/contents` `files[]` with `sha` per file (Gitea ≥ 1.20) |
| Compare / commits | `GET /compare/{base}...{head}` (250 commits unpaged, 300 files on page 1) | `GET /repository/compare?from&to` (`compare_timeout` flag) | `GET /commits?include=&exclude=`, `/diffstat/{a..b}` | `GET …/commits?since=&until=` | `GET /repos/{o}/{r}/compare/{base}...{head}` |
| PR / MR | `POST /pulls`, `PUT /pulls/{n}/merge` (405 not mergeable, 409 head moved), reviews `GET /pulls/{n}/reviews` | `POST /merge_requests`, `PUT …/merge` (`sha`), approvals `GET …/approvals` (Free), `POST …/approve` ([docs](https://docs.gitlab.com/api/merge_request_approvals/)) | `POST /pullrequests`, `POST …/merge` (202 + task status when slow or queued), approvals = participants with `approved: true`, `POST …/approve` | `POST …/pull-requests`, `…/merge`, reviewers' `status` | `POST /pulls`, `POST /pulls/{i}/merge` (`head_commit_id`), reviews `APPROVED`, `POST /pulls/{i}/reviews` |
| Protection | `GET /rules/branches/{b}` (rulesets incl. org) and `GET /branches/{b}/protection` | `GET /protected_branches/:name` | `GET /branch-restrictions` | `…/restrictions` (ref restrictions) | `GET /branch_protections` |
| Status back | check runs `POST /check-runs` (**GitHub App only**; ≤ 50 annotations per request) or statuses `POST /statuses/{sha}` (≤ 1000 per sha + context) ([checks](https://docs.github.com/en/rest/checks/runs), [statuses](https://docs.github.com/en/rest/commits/statuses)) | `POST /projects/:id/statuses/:sha` (`pending`, `running`, `success`, `failed`, `canceled`, `skipped`; 409 while an update for the sha is in flight → retry) | `POST /commit/{c}/statuses/build` (`key`, `SUCCESSFUL`/`FAILED`/`INPROGRESS`/`STOPPED`) | `POST …/commits/{sha}/builds` | `POST /repos/{o}/{r}/statuses/{sha}` (`pending`, `success`, `error`, `failure`, `warning`) |

### 4.3 Webhooks

Each forge integration owns an inbound endpoint (12 §2.1, `whk_`). Verification per forge (new `Ket.Webhooks.Verify` schemes, constant-time compares, raw body):

| Forge | Verification | Events Ket subscribes to | Caveats |
|---|---|---|---|
| GitHub | `X-Hub-Signature-256: sha256=<hex HMAC-SHA256>` (existing `github` scheme); dedupe on `X-GitHub-Delivery` ([docs](https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries)) | `push`, `create`, `release`, `deployment_status`, `pull_request`, `pull_request_review`, `check_run` (`rerequested`), `workflow_run` (`completed`), `installation` | answer within 10 s (Ket stores and returns 202); payloads over 25 MB are not sent; no tag events when more than three tags are pushed at once; failed deliveries are not retried by GitHub → the poll (§4.4) closes the gaps |
| GitLab | **signing token** (Standard Webhooks `webhook-id`, `webhook-timestamp`, `webhook-signature: v1,<base64>`, GA in GitLab 19.1; the existing `standard_webhooks` scheme) when the instance supports it, else `X-Gitlab-Token` (plain shared secret, which GitLab now calls not recommended; existing `gitlab` scheme) ([docs](https://docs.gitlab.com/user/project/integrations/webhooks/)) | Push, Tag push, Release, Deployment, Merge request (`approval`/`approved`/`unapproval`/`merge`/`close`), Pipeline, Job | 10 s timeout on gitlab.com; more than 3 tags or branches in one push fire no events (`push_event_hooks_limit`); GitLab disables a hook after 4 consecutive failures (temporarily) and 40 (permanently) → health shows it and `integrations.test` re-arms |
| Bitbucket Cloud | `X-Hub-Signature: sha256=<hex>` (new scheme `bitbucket`: parses the `method=` prefix, Atlassian says the algorithm may change) ([docs](https://support.atlassian.com/bitbucket-cloud/docs/manage-webhooks/)) | `repo:push` (branch and tag changes), `pullrequest:created/updated/approved/unapproved/fulfilled/rejected`, `repo:commit_status_created/updated` | no release or pipeline-artifact events exist |
| Bitbucket DC | `X-Hub-Signature: sha256=<hex>` (scheme `bitbucket`) | `repo:refs_changed`, `pr:opened`, `pr:from_ref_updated`, `pr:reviewer:approved`, `pr:reviewer:unapproved`, `pr:merged`, `pr:declined` ([events](https://confluence.atlassian.com/bitbucketserver/event-payload-938025882.html)) | |
| Gitea | `X-Gitea-Signature` (hex HMAC-SHA256; existing `gitea` scheme; `X-Hub-Signature-256` is sent too) | `push`, `create`, `release`, `pull_request`, `pull_request_review_approved`, `pull_request_review_rejected`, `workflow_run` (≥ 1.25) | with no secret the signature headers are empty: Ket always sets one |
| Forgejo | `X-Forgejo-Signature` (same scheme; `X-Gitea-Signature` also sent) | as Gitea, but CI events are `action_run_success` / `action_run_failure` and `workflow_run_*` variants instead of `workflow_run` | |

Ket registers the webhook through the forge API when the token may (`POST /repos/{o}/{r}/hooks`, GitLab `POST /projects/:id/hooks`, Bitbucket `POST /repositories/{w}/{r}/hooks`, Gitea/Forgejo `POST /repos/{o}/{r}/hooks`), else shows the URL and secret to paste; a GitHub App gets its webhook from the manifest.

### 4.4 Polling and rate limits

Every forge integration polls as a fallback (webhooks can be missed, disabled or blocked by a firewall): default every 5 min for releases and tags, 60 s for branches of forge-primary repos, 5 min for open PRs; conditional requests (`If-None-Match` with the stored ETag) where the forge supports them, so an unchanged poll costs nothing on GitHub's primary limit.

Limits respected (one request at a time per integration and repository, 12 §9.6 rules):

| Forge | Published limit | Ket behaviour |
|---|---|---|
| GitHub | PAT 5000/h; App installation 5000/h scaling to 12 500 (15 000 on Enterprise Cloud); secondary: 100 concurrent, 900 REST points/min, content-creating requests 80/min and 500/h; GHES has limits off by default ([docs](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api)) | reads `x-ratelimit-remaining`/`-reset`; on 403/429 honours `retry-after`, else waits until reset, else ≥ 1 min with exponential backoff; write-back commits count against the 80/min content budget, so bulk operations (migration, §7.6) use one push instead of API commits |
| GitLab | gitlab.com authenticated API per user (Free 100/min burst, 5000/h; Premium/Ultimate higher, being restructured from January 2027), Git over HTTPS 10 000/min ([docs](https://docs.gitlab.com/user/gitlab_com/rate_limits/)) | `RateLimit-Remaining`, `Retry-After` on 429 (some 429s carry no headers → exponential backoff) |
| Bitbucket Cloud | 1000/h per user on `/2.0/repositories/*` (rolling hour; scaled to 10 000/h only for workspace/project/repo access tokens on Standard/Premium with ≥ 100 paid users), git 60 000/h ([docs](https://support.atlassian.com/bitbucket-cloud/docs/api-request-limits/)) | polling defaults doubled (10 min / 2 min); `X-RateLimit-NearLimit` slows polling further |
| Bitbucket DC, Gitea, Forgejo | none built in (admin/proxy configured); Codeberg answers with `ratelimit-policy` (about 2000 requests per 10 min unauthenticated, undocumented) | reads IETF `ratelimit` headers when present; 429 backoff |

**As built (H, #265).** `Ket.Forges` (Boundary; deps add `Ket.Crashes`, `Ket.Egress`, `Ket.Storage`, `Ket.Vault`, `Ket.Webhooks`) with one client per forge behind `Ket.Forges.Forge`: `Ket.Forges.GitHub`, `GitLab`, `Bitbucket`, `BitbucketDC`, `Gitea` and `Forgejo` (Gitea's client with Forgejo's headers and events), registered as integration kinds `github`, `gitlab`, `bitbucket`, `bitbucket_dc`, `gitea`, `forgejo` in `Ket.Integrations.Kinds`. The behaviour as built is the read half: `auth/1`, `base/1`, `repos/2`, `branches/3`, `tags/3`, `releases/3`, `tag_sha/3`, `ci_artifacts/3`, `downloads/3`, `compare/4`, `commit_paths/3`, `events/2`, `repo_of/1`, `poll_seconds/0`, `check/1`; the write half of §4 (`commit_files/4`, `create_pr/3`, `pr/3`, `reviews/3`, `approve/3`, `merge/4`, `post_status/4`, `protection/3`) is left to #268–#270 and named in the behaviour's moduledoc. `Ket.Forges.HTTP` is the one HTTP path (through `Ket.Egress`, HTTPS, `base_url` per install): `Link`/`next`/`isLastPage`/`page` paging, `If-None-Match` with ETags kept in the source cursor (304 = unchanged), `x-ratelimit-*`/`ratelimit`/`retry-after` waits (a wait over the job's budget returns `rate_limited` and the run retries later), redirects followed for downloads (GitHub's 1-minute artifact URL is fetched at once) and a byte cap on every download. GitHub Apps: the GitHub client signs the RS256 JWT (`iat` −60 s, `exp` +9 min) and exchanges it for an installation token kept in the vault and reused until 10 min before expiry (`Ket.Forges.Tokens`); `integrations.github_app_manifest` / `github_app_complete` run the manifest flow (`state` binds the callback to the org, the conversion's secrets go straight to the vault). Webhooks: GitHub `github`, GitLab `gitlab` (now also accepting GitLab's signing-token Standard Webhooks headers, ±5 min, deduped on `webhook-id`), Gitea/Forgejo `gitea`, Bitbucket Cloud and DC the generic `hmac` scheme on `x-hub-signature` (`sha256=` prefix; no delivery id to dedupe on, so a redelivery only costs a no-op sync). Forge kinds set `inbound.oversize: :trigger`: a payload over the 48 KiB inline cap is accepted with headers only and triggers a sync instead of being rejected. Polling: `Ket.Forges.Jobs.Poll` (cron every minute, queue `forges`) queues `Ket.Forges.Jobs.Sync` for every enabled source past `next_sync_at` (5 min, Bitbucket Cloud 10 min); each sync is an `integration_runs` row (`sync`, `params.source`). Not built: webhook registration through the forge API (the endpoint URL and secret are shown to paste), Forgejo version sniffing at install (a missing CI artifact API answers 404 and the rule yields nothing), and the 14-day GitLab token expiry warning (the generic health check reports a 401).

## 5. Releases source

### 5.1 What becomes a Ket release

Per project, the forge integration's `release_source` config: repository, `from` = `releases` (default where the forge has them: GitHub, GitLab, Gitea, Forgejo) or `tags` (default and only option on Bitbucket), a tag filter glob (`v*`), a **version template** that turns the tag into the Ket release version the SDKs send (default `{tag}`; e.g. `web@{tag_without_v}` when the SDK sends `web@1.4.2`; one template per platform in a multi-app repo, matched by tag prefix), `include_prereleases` (default true) and `drafts` (default false).

`releases` gains `source` (`sdk` | `cli` | `api` | `forge`), `integration_id`, `external_url`, `commit_sha`, `notes` (markdown, ≤ 64 KiB), `released_at`, `prerelease`. A forge release creates the Ket release if it does not exist and fills these fields; an SDK-created release with the same version is enriched in place (first seen stays the SDK's). Mapping:

| Forge | version from | date | commit | notes |
|---|---|---|---|---|
| GitHub | `tag_name` | `published_at` (null for drafts) | `target_commitish` resolved to a sha through the tag | `body` |
| GitLab | `tag_name` | `released_at` (`upcoming_release` marks a future one) | `commit.id` | `description` |
| Gitea / Forgejo | `tag_name` | `published_at` | `target_commitish` → tag sha | `body` |
| Bitbucket Cloud / DC | tag `name` | annotated tag `date`, else the commit date | `target.hash` / `latestCommit` | annotated tag `message` |

Triggers: release webhooks (`release` published/released/edited/deleted; GitLab Release Hook create/update/delete; Gitea/Forgejo `release`), tag pushes (`push`/`create`, Tag Push Hook, `repo:push` tag changes, `repo:refs_changed`) and the 5 min poll (the only path for more than three tags in one push). A deleted forge release keeps the Ket release (crash history points at it) and clears `external_url`.

### 5.2 Deploy markers

`release_deploys` (06 §2.7.3) also come from the forge when the integration maps forge environments to Ket envs (`environment_map`: `{"production": "production", "prod-eu": "production"}`): GitHub `deployment_status` with state `success`, GitLab Deployment Hook with status `success`, Gitea/Forgejo and Bitbucket from a successful CI run on a mapped branch (`workflow_run` / `action_run_success`, `repo:commit_status_updated` with `SUCCESSFUL` on the mapped branch). The release is the one whose commit the deployment ran; a deploy of a commit with no release creates no marker (the run stats count it).

### 5.3 Release commits and suspect commits

`release_commits` (app DB: `release_id, sha, parent_sha, author_name, author_email, authored_at, message (first line), files jsonb (paths, ≤ 300), position`) are filled per new release from the forge's compare between the previous release's commit (by `release_order`, 06 §2.7.2) and this one, paged (GitHub returns 250 unpaged and 300 files on the first page; Ket pages commits and fetches files per commit for releases above 300 files, capped at 1000 commits per release with `truncated: true`).

**Suspect commits** (06 §1, now v1): when a crash issue is first seen in (or regresses in) a release with commits, Ket ranks that release's commits by how many of the issue's in-app stack frame paths (after symbolication, normalized to repo paths with the integration's `path_map`, e.g. `webpack://./src/` → `src/`) they touched, newest first on ties, and stores the top 3 on the issue (`issues.suspect_commits`, recomputed on regression). The issue page shows them with author, message and a forge link; the agent's issue explanation (07) gets them as evidence. Ownership rules (06 §2.7.1) may assign the issue to the member mapped to the top suspect's author (`assign_suspect_author: false` by default).

**As built (H, #266).** Sources are `forge_sources` rows (`fsr_`, one `release` and one `artifact` per project; `integration_id`, `repository`, `config`, `cursor` (ETags, seen ids), `status`, `stats`, `next_sync_at`; migration `20270101026500_create_forge_sources`, project backup class; `release_commits` follow their release). `Ket.Forges.Releases` holds the config of §5.1 (`from`, `tag_filter`, `version_template`, `templates` per tag glob with `{tag}`, `{tag_without_v}`, `{version}`, `include_prereleases`, `drafts`, `environment_map`, `path_map`); `Ket.Crashes.Releases.import_forge/3` creates or enriches the release (`source: "forge"`, `integration_id`, `external_url`, `commit_sha`, `notes`, `released_at`, `prerelease`, `commits_truncated`) and the first import sends the org webhook `release.imported`. A deleted forge release clears `external_url` only. Deploy markers come from `{:deployment, …}` (GitHub `deployment_status`, GitLab Deployment Hook) and `{:ci_success, …}` (Gitea/Forgejo/Bitbucket on a mapped branch) once per release, env and time. `release_commits` (`release_id`, `position`, `sha`, `parent_sha`, author, `authored_at`, first-line `message`, `url`, `files`) come from `compare/4` against the previous release by `released_at` (else first seen), paged, ≤ 1000 with `commits_truncated`, files from the compare or per commit (`commit_paths/3`) up to 300 per commit; the first release of a project has no base and records no commits. `releases.commits` pages them. Suspects: the issue writer records the in-app frame paths with the release (`issues.suspect_commits.paths`); `Ket.Forges.Suspects` ranks the release's commits by touched paths (normalized by `path_map` on the raw path, else the path with the host or `webpack://` prefix stripped, then matched by suffix), newest first on ties, top 3, when commits arrive and on read; `issues.get` returns `suspect_commits`. `assign_suspect_author` waits for the member mapping of #269. libSQL note: the previous-release query spells out `released_at < t or (released_at is null and first_seen_at < t)` because `coalesce(a, b) < ?` compares wrongly there.

## 6. Debug artifacts source

### 6.1 Sources and rules

`artifact_source` config per project: a list of **rules** `{source: "release_asset" | "ci_artifact" | "download", match: {name_glob, workflow?, job?, branch?}, type: "bundle" | "sourcemap" | "dsym" | "proguard" | "breakpad" | "elf" | "pdb" | "auto", release: "{release}" | template, dist?, unzip: bool}`. Examples: GitHub release asset `*.dSYM.zip` → `dsym`; GitHub Actions artifact named `sourcemaps` of workflow `build.yml` on `main` → `bundle` with the run's release; GitLab job `build:android` artifacts path `app/build/outputs/mapping/release/mapping.txt` → `proguard`; Bitbucket Downloads `symbols-*.zip` → `breakpad`.

| Forge | `release_asset` | `ci_artifact` | `download` |
|---|---|---|---|
| GitHub | yes | yes (Actions; zip; URL valid 1 min, fetched at once) | — |
| GitLab | release links whose URL is on the same GitLab (package registry or `direct_asset_path`); external links when `allow_external: true` | yes (job artifacts archive, or single files by path) | — |
| Gitea | yes | Gitea ≥ 1.24 | — |
| Forgejo | yes | Forgejo ≥ v16 (not v15 LTS) | — |
| Bitbucket Cloud | — (no releases) | **not possible**: no public pipeline artifact API; the docs give a pipeline step that uploads to Downloads | yes (Downloads) |
| Bitbucket DC | — | — (no CI in Bitbucket DC itself; Bamboo/Jenkins upload with `ket debug-files upload`) | — |

Triggers: a new release (assets), `workflow_run` completed / Pipeline and Job hooks / `action_run_success` (CI artifacts) and the poll. Each matched file is downloaded by `Ket.Integrations.Jobs.FetchArtifact` (queue `symbolicate`) straight into the `debug_artifact_uploads` flow (`artifacts.create_upload` with `source: "forge"`, then `artifacts.finalize`), so processing, lookup, the cache and the 180-day retention of 06 §2.5.4 apply unchanged.

### 6.2 Matching, limits, dedupe, retention

- **Matching**: native files carry their debug id (dSYM UUID, ELF build id, PDB GUID+age, Breakpad `MODULE` id, ProGuard mapping UUID) and are matched by it as today; JS bundles by debug id, else by the rule's release/dist and file paths. The release comes from the rule template, the release the asset belongs to, or the run's commit → release.
- **Limits**: the 06 limits (source map bundle ≤ 500 MiB, debug file ≤ 2 GiB) plus a per-integration cap per run (default 5 GiB) and per day (20 GiB); oversize files are skipped with a run warning (`artifact_too_large`). Archives are unpacked with the 06 bundle limits (≤ 10 000 entries, ≤ 2 GiB unpacked).
- **Dedupe**: the forge's digest when it gives one (GitHub asset/artifact `digest`), else Ket's streaming SHA-256; `(project_id, sha256)` already processed → linked to the new release without reprocessing. A re-delivered webhook or a re-run poll fetches nothing twice (cursor per source: last release id, last run id).
- **Retention**: Ket keeps its own processed copy, so CI artifact expiry on the forge (GitHub 90 days default, GitLab 30) does not matter after the fetch; the 180-days-after-last-use rule applies. Originals are deleted after processing unless `keep_originals: true`.

**As built (H, #267).** `Ket.Forges.Artifacts` validates rules (≤ 20, first match wins; `match` also takes `path` for one file of a GitLab job's artifacts; types add `macho`, `pe`, `wasm`), lists candidates (newest 10 releases' assets, GitLab release links on the same host unless `allow_external`, successful CI runs after the cursor, Bitbucket Downloads) and queues one `Ket.Forges.Jobs.FetchArtifact` (queue `symbolicate`) per new file, keyed in the cursor (last 1000 keys). A fetch downloads within the type cap (bundle or source map 500 MiB, debug file 2 GiB, 2 GiB for zips that are unpacked) and the source's `per_day_bytes` (default 20 GiB; `per_run_bytes` 5 GiB caps one sync's queue), skips with a run warning (`artifact_too_large`, `day_cap_reached`, `unknown_file_type`, `archive_too_many_entries`, …), dedupes by the forge digest or SHA-256 against `debug_artifact_uploads.sha256` (now stored, with `source: "forge"`), unzips within 10 000 entries / 2 GiB (`auto` types each entry by name and magic) and uploads each file through `Ket.Crashes.Artifacts`. `forges.preview_rules` runs the rules against the last 5 releases and recent runs without fetching. Shortcuts: a download is held in memory up to its cap before upload (streaming to storage would avoid that); originals are not kept (`keep_originals` not built), and a deduped file is skipped rather than relinked to the new release (lookup is by debug id, so symbolication is unaffected).

## 7. Git source: the forge as the primary repository

### 7.1 Modes

`git_repos.settings.source` (new, per project):

| Mode | Source of truth | Who writes | Ket's smart-HTTP endpoint |
|---|---|---|---|
| `ket` (default, today) | the app DB (03 §21.1) | pushes to Ket, dashboard, API, agent, linked remotes (read-only mirrors) | read and write |
| `forge` | the forge repository | the forge only; every Ket-side write is sent to the forge first and recorded here when the forge accepted it | read only (clone and fetch work, so `ket` CLI users can still read; pushes answer `ng <ref> primary is <forge url>`) |

In `forge` mode Ket keeps its own copy of the repository (the same `git_objects` / `git_refs` tables) as a **follower**: deploys, builds, branch flags, the repo browser and blame keep working on local data, and a forge outage never stops a running env. The follower only ever moves to commits the forge has.

Config (`git_repos.settings.forge`):

```jsonc
{
  "integration": "github-acme",          // a forge integration with git_source (§4)
  "repository": "acme/shop-scripts",     // owner/name, GitLab full path, Bitbucket workspace/slug
  "path_prefix": "",                     // subdirectory holding scripts/ (as git_remotes, 03 §21.6)
  "branch_map": [                        // forge branch → Ket role; first match wins
    { "forge": "production", "env": "production" },
    { "forge": "staging",    "env": "staging" },
    { "forge": "main",       "local": "main" },
    { "forge": "*",          "local": "$1" }
  ],
  "write_via": "auto",                   // auto | push | api (§7.3)
  "protected": "pull_request",           // pull_request | refuse: what a Ket write to a protected forge branch does
  "deploy_approval": "forge_or_ket",     // forge_or_ket | ket | forge (§7.5)
  "checks": true                         // post build/typecheck/test results to the forge (§7.5)
}
```

The default map, when none is given, is the Ket convention itself: forge `env/<env>` ↔ Ket env branch, forge default branch ↔ `main`, every other branch ↔ the same name. A mapped env branch behaves exactly like `env/<env>` in 03 §21.4 (a move is a deploy, gated by the env's approval rule); internally Ket still names it `refs/heads/env/<env>` so branch flags, deploy requests and `refs/ket/deployed/<env>` do not change.

### 7.2 Following the forge

The import half is the linked-remote machinery of 03 §21.6 with three changes:

1. **All mapped branches and tags**, with full history (no `deepen 1`): `Ket.Git.Client` fetches every changed mapped tip with `have` lines for what the follower already has, so only new objects transfer. Tags are imported as `refs/tags/*`.
2. **No re-commit**: a remote link imports the subtree at `path_prefix` as a new Ket commit (`Ket-Remote-Sha:` trailer). In forge mode with `path_prefix = ""` the forge's commits are stored **as is**, so Ket's shas equal the forge's (the repo browser, check runs and PR links all name the same commit). With a non-empty `path_prefix` Ket keeps the remote-link behaviour (rewritten commits with the trailer) and write-back writes into that subdirectory (§7.3).
3. **Triggers**: the forge's push webhooks (signature per forge, §4.3) and a poll every `poll_seconds` (default 60 s in forge mode; the forge rate limits of §4.4 bound it) queue `Ket.Scripts.Jobs.SyncRemote` for the repo; the webhook payload is a trigger only, content is always fetched.

Deploys from the forge: a forge push to a mapped env branch runs 03 §21.4 step 5 with the pusher's mapped Ket member (§7.5) or the integration's creator as actor; `auto_deploy` (`off` | `canary` | `stable`) keeps its 03 §21.6 meaning per env.

### 7.3 Writing back

Every Ket-side write goes through `Ket.Git.Apply.ref_update/4` as today; in forge mode the pipeline adds a step between build (step 2–3) and commit (step 4): **forward to the forge, then commit locally**.

Writers: the script editor's Save and Deploy, `git_commits.create`, `git_branches.create/delete/promote`, `scripts.deploy` / `scripts.rollback` synthetic commits on env branches (03 §21.4), canary end and auto-rollback commits, scratchpad "Save as script", the agent's script authoring loop (07, #112), `scripts.delete`.

Two transports, chosen by `write_via`:

| Transport | How | Commit identity | Used when |
|---|---|---|---|
| `push` | Ket builds the commit locally (author = the member, committer = `Ket <ket@<host>>`), then pushes it with `Ket.Git.Client.push/4` (new: smart-HTTP receive-pack client, `report-status`, `atomic`, using the pack writer of the upload-pack side) with the integration's token | the forge stores Ket's exact commit, so the sha is known before the push | default for every forge |
| `api` | Ket calls the forge's commit API (§4.2: GitHub Git Database or Contents API, GitLab Commits API with `actions`, Bitbucket `POST …/src`, Gitea/Forgejo `POST …/contents`) and then imports the commit the forge created | the forge creates the commit, so the sha is learned from the response; on GitHub a commit created by a GitHub App is signed by GitHub and shows as Verified only when the request sets no `author`/`committer` ([signature verification](https://docs.github.com/en/authentication/managing-commit-signature-verification/about-commit-signature-verification)), so Ket then records the member as a `Co-authored-by:` trailer instead of the author | `auto` picks it when the target branch requires signed commits (GitHub rulesets / branch protection `required_signatures`, GitLab push rule "reject unsigned commits", Gitea/Forgejo "require signed commits"), since Ket does not sign commits |

The local ref moves only after the forge acknowledged the update (push `ok <ref>`, or the API's 2xx with the new sha); a rejected update leaves the follower untouched and the Op answers with the forge's reason (`forge_rejected:<short reason>`). Which error a protected branch produces on the commit APIs is not documented by GitHub or GitLab (pushes answer `GH006: Protected branch update failed` on GitHub), so Ket classifies a refusal as `protected` from the cached protection data (§4.2 Protection row) plus the error text, and treats any other 403/409/422 on a ref update as a conflict to retry once after a fresh import. Builds still run before the forward, so a broken script never reaches the forge from Ket.

Concurrency: the forward is a compare-and-swap against the forge. `push` sends the old sha Ket believes the branch has (receive-pack fails a stale old sha); `api` passes the parent (`sha` / `last_commit_id` / `parents` per forge, §4.2). A lost race (the forge branch moved since Ket's last import) is the **stale base** case of §7.4.

### 7.4 Stale bases, protected branches and pull/merge requests

The forge is the source of truth, so Ket never force-pushes and never merges on the user's behalf behind their back.

- **Stale base.** A Ket write whose base is not the forge branch's current head is refused (`conflict:stale_base` with the forge head). The editor then offers, and the API does with `on_conflict: "branch"`: push the change as a new branch `ket/<member-handle>/<short-id>` based on the commit the author edited, and open a pull/merge request from it to the target (`fpr_` row, §7.5). If the change touches no file that moved on the forge, `on_conflict: "rebase"` (default in the editor) re-applies the changed `scripts/<slug>/` directories onto the new head as a fresh commit (a tree-level replay, not a text merge) and forwards that; the deploy diff is computed again.
- **Protected target.** When the forge refuses the update because the branch is protected (push answer or API error per §4.2), or the branch is known to need reviews from the cached protection data, `protected: "pull_request"` (default) turns the write into branch + PR/MR exactly as for a stale base; `refuse` returns `forge_protected`. Env branches on the forge are usually protected; in that case "Deploy to production" in Ket opens a PR to the mapped forge branch, and the deploy happens when it is merged (the merge is a forge push to the env branch, §7.2).
- **Branch names.** Ket's branches use the prefix `ket/` (setting `branch_prefix`); they are deleted on the forge after merge or close when the forge does not do it itself.

**As built (Milestone H, #268; §7.1–§7.4).** `Ket.GitSource` (Boundary; exports `BranchMap`, `Follow`, `Forward`, the jobs and the schemas). Storage is a table of its own instead of `git_repos.settings.source`/`.forge`, so state, refs and writes can be queried and updated without rewriting one JSON value: `git_sources` (`gsr_`, one per project: mode, integration, repository, clone and web URL, `path_prefix`, `branch_map`, `write_via`, `protected`, `branch_prefix`, `poll_seconds`, `write_timeout_s`, `max_fetch_mib`, `fetch_timeout_s`, `alert_after`, `write_log_days`, sync state), `git_source_refs` (what each forge ref was last followed as), `git_forge_writes` (`gfw_`) and `forge_pull_requests` (`fpr_`); `git_repos.forge_url` set is what makes `Ket.Git.Apply` answer `ng primary is <url>` to every update that is not `forge: :follow` or `:forwarded` (migration `20270201160001`). `deploy_approval` and `checks` come with #269.
- *Following* (`Follow`): `Ket.GitSource.Jobs.Sync` (queue `git_source`, unique per project while it waits; not `Ket.Scripts.Jobs.SyncRemote`, whose state is a `git_remotes` row) from `Ket.GitSource.forge_events/3`, a listener of `Ket.Forges` (`config :ket, :forge_listeners`; the clients' `events/2` gained `:push`), from the every-minute `Jobs.Poll`, or `git_source.sync`. `Ket.Git.Client` gained `remote_refs/3`, `fetch_pack/5` (haves, no depth) and `push/5` (receive-pack v0, `report-status`, `side-band-64k`, compare-and-swap, never forced). Free branches follow forced moves, deletions and broken builds as they are; an env branch still needs its builds, approvals and gates. An env or default branch gone from the forge is forgotten, never deleted, and a forge that suddenly lists no branch at all is an error. A ref moves only from where Ket's was before the forge was listed, so a write that lands during a sync stays. A sync acts as the source's last saver until #269 maps forge users; a commit Ket itself pushed keeps its member.
- *Writing* (`Forward`): the Ops send in `prepare/3`, outside the transaction, and move Ket's copy in `run/3` (`git_commits.create`, which the script editor, UI Kit and scratchpad saves use, `git_branches.create|delete|promote`, `scripts.deploy`, and `scripts.rollback` to a version in a protected env). Order: follow the branch, build and run `Ket.Git.Apply.check/4`, ask the forge for the branch's rules (per write, not cached, so a changed rule counts at once; GitHub lists a required pull request whoever may bypass it, so there the refused push decides), record a `pending` write (the follower leaves that branch alone meanwhile), send, record. A lost answer is settled by reading the branch again; a write Ket could not record is taken over by the next sync. The committer is the member, as in Ket's own commits, not `Ket <ket@host>`.
- *What cannot wait* for a forge takes effect at once and is committed there after (`config :ket, :forge_writer`, `Jobs.WriteBack`, 16 tries over about a day): rollbacks, canary ends, approved requests, script renames and deletes. A refusal ends it with `git_source.write_failed`.
- *Refusals*: `stale_base` (details `head`, `conflicts`), `forge_protected`, `forge_rejected`, `unmapped_branch`, `forge_out_of_sync` in `details.reason`. The rebase of `on_conflict: rebase` works on the changed paths, not on whole `scripts/<slug>/` directories. Only a branch-and-pull-request opened through `git_commits.create`, `git_branches.promote` or a deploy exists; Ket's branches are deleted by the forge on merge where its API has the switch (GitLab, Bitbucket Cloud), the rest is #269's.
- *Not built here*: the editor's offers and the settings page (UI), pull request state (#269), migrations (#270), LFS.

### 7.5 Deploy requests and pull/merge requests

`forge_pull_requests` (`fpr_`) links a forge PR/MR to Ket: `{id, project_id, integration_id, number, url, source_branch, target_branch, head_sha, state (open | merged | closed), deploy_request_id?, opened_by_ket, approvals jsonb, checks jsonb, updated_at}`, kept current by the forge's PR webhooks and a poll of open ones every 5 min.

- **Opening.** A Ket write that becomes a PR (§7.4) creates it; a PR opened on the forge against a mapped env branch is picked up too. When the target is an env branch, Ket creates or updates the env's **deploy request** (`deploy_requests.source = 'forge_pr'`, new value) with the PR head's diff against the live set, so the Ket deploy request page and the PR show the same change.
- **Approval.** `deploy_approval` decides what counts:
  - `forge_or_ket` (default): a PR approval on the forge by a user mapped to a Ket member who has `scripts:deploy` on the env (and `scripts:grant` when the capability diff is non-empty) approves the deploy request, as does an approval in Ket; the approver must not be the change's author (03 §21.4 rule). An approval in Ket posts an approving review on GitHub, Gitea and Forgejo (as the App/token user), approves the MR on GitLab and approves the PR on Bitbucket, so the forge's own required reviews can be satisfied. Forges do not let a PR's author approve it: a PR that Ket opened as the GitHub App or the token's user cannot get Ket's approval as a forge review, so for those Ket's approval is shown as the `ket/approval` status (which a required status check can demand) and the forge's own review rule needs a human reviewer. On Bitbucket Data Center project/repository tokens cannot merge pull requests, so merging from Ket there needs a personal token.
  - `ket`: only Ket approvals count; forge approvals are shown.
  - `forge`: only forge approvals count (for teams whose review process lives on the forge); Ket still checks the mapped member's permissions.
- **Member mapping.** Forge users map to Ket members by verified email (forge user API) or by an explicit link on the member's account page (`members.forge_identities`: forge integration + forge user id). An unmapped forge approver does not count; the PR shows a Ket check line "approval by @x does not count: no Ket member".
- **Applying.** When the PR is merged, the forge push to the env branch arrives (§7.2) and the deploy request is applied with the approver recorded; when it is closed unmerged, the request is `rejected`. Merging from Ket (`forge_pull_requests.merge`, `scripts:deploy` on the env) calls the forge's merge endpoint with the method the forge repository allows.
- **Checks back to the forge.** For every commit on a mapped branch or open PR, Ket posts its results: build (per changed script), typecheck, the script test suites (03 §16, `scripts.test`), the capability diff and "deploy: waiting for approval / deployed to production at …". GitHub with a GitHub App: one check run `Ket` with a summary and per-script annotations (check runs need an App); GitHub with a token and the other forges: commit statuses per context (`ket/build`, `ket/test`, `ket/deploy/<env>`) with a `target_url` to the Ket page. Required status checks on the forge can then gate merges on Ket's results.

**As built (Milestone H, #269).** `Ket.GitSource.PullRequests` (sync, approvals, reconcile, merge, close), `.Checks` (reports), `.Suite` (test cases), `Ket.Forges.Identities` (accounts), and the pull request half of `Ket.Forges.Forge` (`pulls`, `pull`, `reviews`, `merge_base`, `user`, `approve`, `merge`, `close_pull`, `post_status`, `check_run`); jobs `PullRequests` and `Report` on queue `git_source`, the poll of every minute covers `pr_poll_seconds` too.

- **The request.** Source `forge_pr`, branch `pull/<number>`: the script directories that differ between the merge base and the head, put into the live set. The same head and changes keep it, anything else supersedes it. Applying is not special-cased in the push: the merge arrives as any push, a protected env writes its usual `env/<env>` request, and `reconcile` applies that one with the approver of the merged pull requests' approved requests when they cover it (same versions, tracks, capabilities and other top-level entries); else it keeps waiting. So a commit pushed in between, or a merge Ket never saw approved, is never deployed on somebody else's approval.
- **Which approvals count**: of the current head (GitHub, Gitea, Data Center say the commit; GitLab and Bitbucket Cloud are dated against the push of the head), a mapped, enabled member with the permissions, who neither opened the pull request nor committed or pushed to it. Commits count by the forge account of author and committer (GitHub, Gitea, Bitbucket; GitLab: the id in its private address) and by email, pushes by `git_source_pushes`. With more commits than Ket reads (1,000) nobody's approval counts, on the forge or in Ket. A counting reviewer's "changes requested" takes the forge's approval back. The review Ket posts for an approval in Ket is remembered by account and never counts as that account's own.
- **Mapping** (`member_forge_identities`): by forge host and account id, `match_email: verified | any | off`; verified emails exist on GitHub and GitLab only. The same mapping decides who a push or merge acts as; a member without `scripts:write` gets a request.
- **Forks** are shown, never built: their authors cannot write to the repository.
- **Reports**: `ket/build`, `ket/test`, `ket/approval` (new: env pull requests, with why a review does not count) and `ket/deploy/<env>`; with a GitHub App the check run `Ket` replaces the first two and carries the capability diff. Only changes are sent. Test suites: the 03 §16 `*.test.ts` files need Node and are not run on the server; `scripts/<slug>/ket.tests.json` (cases for `scripts.test`) is what a commit carries for Ket. Elixir and external scripts have no cases.
- Settings added to `git_sources`: `deploy_approval`, `match_email`, `checks`, `delete_branches`, `pr_poll_seconds`, `test_timeout_s`.
- Not built: `assign_suspect_author` (§5.3), which can use `Ket.Forges.Identities` now.

### 7.6 Migration between modes

- **Ket-hosted → forge** (`git_source.migrate_to_forge`, `scripts:deploy` on every env plus `integrations:write`): requires an **empty** forge repository (or `force_into_empty_branches: true` for a repository whose only commit is an initial README, which Ket then makes the parent of nothing and leaves on its own branch). Steps: freeze Ket-side writes for the project (writes answer `423 migrating`), push all branches, tags and their full history with `Ket.Git.Client.push/4` (shas unchanged), set the default branch, create the env branch protection suggestions (shown, not applied: Ket does not change forge settings without being asked; `apply_protection: true` applies them where the token may), install the webhook, switch `source` to `forge`, unfreeze. Pending deploy requests block the migration (approve or reject them first). History, refs and deployed markers are unchanged, so nothing redeploys.
- **Forge → Ket-hosted** (`git_source.migrate_to_ket`): a final full fetch, then `source = ket`; the forge repository is left as it is and may be kept as a read-only mirror (`keep_as_mirror: true` creates a 03 §21.6 link). Open `fpr_` rows are closed in Ket (not on the forge).
- **Existing remote links** (03 §21.6) on a project that switches to `forge` are disabled; a link whose URL is the chosen repository is converted into the forge config (branch map carried over).
- Both migrations run as a job with progress (`git_source.migration_status`), are audited, and can be dry-run (lists refs, object counts and the protection suggestions).

**As built (Milestone H, #270).** `Ket.GitSource.Migration` (table `git_migrations`, `gmg_`) surveys, starts and runs a move; `Ket.GitSource.Jobs.Migrate` is its job, once at a time per project. Differences and additions:

- The freeze is a lease (`git_repos.frozen_until`), renewed at every step, so a node that dies never leaves a project frozen; the minute job marks such a run failed (done, with a warning, when it had switched already). Every write of a run requires that the move is still `running`, so one that was ended never switches, pushes on or freezes again. Until the switch nothing changed for the project, and starting again pushes only what is missing. There is no cancel.
- A rollback, an approved deploy or a canary's end does not wait for the freeze: the switch happens in one transaction only if Ket's refs are still what was pushed, else the push runs again (up to 5 rounds).
- "Empty" means that the repository holds no commit Ket does not have, so a rerun and a repository that was a push mirror are accepted. The lone first commit moves to `before-ket`, only when a branch of Ket needs its place; a rerun recognises it there (servers without atomic pushes take it in a push of its own).
- `apply_protection` runs after the switch, since the rules would refuse Ket's own push. Default branch, webhook and protection are warnings when the token may not set them, protection also when the branch had a rule, which Ket keeps.
- Both directions refuse while any deploy request is pending. `git_source.update` still switches either way without moving history.
- `keep_as_mirror` links the forge as a remote on `mirror/*` with auto deploy off; `mirror_secret` names its token.
- Webhook event and alert source `git_source.migrated`.

### 7.7 What moves from Later #189 and what stays

| Item of #189 | Now |
|---|---|
| Write-back to remotes | **v1, this plan**, for forge-primary projects (push or API, §7.3). A plain mirror link (03 §21.6) stays read-only. |
| SSH transport (Ket serving git over SSH, and Ket pushing to forges over SSH with deploy keys) | stays Later: Ket's forge traffic is HTTPS with tokens only, so GitHub/GitLab deploy keys (SSH only) are not used. |
| Flags/config-as-code files in the repository | stays Later. |
| Git LFS | stays Later: an LFS pointer file in `scripts/` is stored as a regular blob and refused by the build with a clear message. |

## 8. Dashboard

- **Integrations** (12 §2.6): the forge kinds in a "Source control" group; the GitHub kind opens a wizard (create the App through the manifest flow or paste credentials, install it on repositories, pick repositories); the other kinds a token form with the self-hosted URL and a scope check (`integrations.test` lists what the token can and cannot do: read releases, read CI artifacts, push, open PRs, post statuses).
- **Project settings → Releases & symbols** (new tab on `/settings/crashes`): release source (repository, releases or tags, version templates, environment map, path map for suspect commits) and artifact rules with a "dry run on the last 5 releases" preview (`forges.preview_rules`).
- **`/settings/git` → Source** (08): mode, forge repository picker, branch map editor, write mode, protected-branch behaviour, approval mode, checks toggle, migration wizard with dry run and progress.
- **Repo page** (08 §13): a source banner ("Primary: github.com/acme/shop-scripts", last sync, open PRs); file view links to the forge.
- **Script editor**: in forge mode "Save" opens a small dialog when needed (stale base → "Rebase onto latest" / "Save as branch and open a pull request"; protected target → "Open pull request"); the saved commit links to the forge.
- **Deploy requests**: a PR panel (state, approvals with member mapping, checks, merge button).
- **Releases page** (08): source badge, notes, commits, suspect commits on new issues.
- Built to `apps/web/DESIGN.md` with screenshot reviews; no page description copy.

**As built (H).** No dashboard pages were built with #265–#267 (left for a UI pass); their Ops (§9) are in the app API, MCP and the dashboard client (`ops.gen.ts`).

**As built (Milestone H, #270).** All of the above, for #265–#269 as well (`components/forges/`). Choices:

- Integrations: the GitHub App wizard posts the manifest to GitHub, takes the `code` back on the integrations page and then waits for the installation by asking `forges.repos`, so it needs no public URL. `integrations.test` answers `can` and `cannot` for every forge kind.
- Releases & symbols is the second tab of `/settings/crashes` (`/settings/crashes/releases`).
- `/settings/git` starts with the source. "Connect a repository" is one dialog for both ways in: move Ket's repository there (with the dry run in place, renewed when a field changes) or follow what is there. A running move shows its steps on the page and survives a reload.
- The script editor saves as before; the repo page's commit dialog opens only on a stale base, with rebase or a branch and pull request.

## 9. Forge Ops

| Op | Permission | Effect |
|---|---|---|
| `forges.repos`, `forges.branches`, `forges.preview_rules` | `integrations:read` | pickers and rule preview |
| `integrations.github_app_manifest`, `integrations.github_app_complete` | `integrations:admin` | the manifest flow (§4.1) |
| `release_sources.get`, `release_sources.update`, `release_sources.sync_now` | `releases:write` (get: `releases:read`) | §5 |
| `artifact_sources.get`, `artifact_sources.update`, `artifact_sources.sync_now` | `artifacts:write` (get: `artifacts:read`) | §6 |
| `git_source.get`, `git_source.update`, `git_source.migrate_to_forge`, `git_source.migrate_to_ket`, `git_source.migration_status` | `scripts:deploy` on every env of the project + `integrations:read` on the integration; migrations `confirm: :always` | §7 |
| `forge_pull_requests.list`, `forge_pull_requests.get`, `forge_pull_requests.merge`, `forge_pull_requests.close` | `scripts:read` / `scripts:deploy` on the target env | §7.5 |
| `members.forge_identities_update` | own account, or `members:manage` | member mapping |

`git_commits.create`, `git_branches.*` and `scripts.deploy` gain `on_conflict` (`fail` | `rebase` | `branch`) and answer `{forge: {sha, url, pr?}}` in forge mode. Webhook events: `forge_pr.opened`, `forge_pr.merged`, `git_source.migrated`, `release.imported`. Alert metric (12 §4.2, kind `event`): `git_source.write_failed`.

**As built (H, #265–#267).** Built: `forges.repos` and `forges.branches` (org scope, `integrations:read`, paged), `forges.preview_rules` (`integrations:read`), `integrations.github_app_manifest` and `integrations.github_app_complete` (`integrations:admin`; `state` and `code` are sensitive inputs), `release_sources.get|update|sync_now` (`releases:read` / `releases:write`), `artifact_sources.get|update|sync_now` (`artifacts:read` / `artifacts:write`), plus `releases.commits` (`releases:read`, paged by position); `releases.get`/`list` show the forge fields and `issues.get` the suspect commits. Webhook event `release.imported` is built. Not built here (forge-primary git source, #268–#270): the `git_source.*`, `forge_pull_requests.*` (`fpr_`) and `members.forge_identities_update` Ops, `on_conflict` on git writes, `forge_pr.*`/`git_source.migrated` events and `git_source.write_failed`. Seams for them: the write half of `Ket.Forges.Forge` (above), `Ket.Forges.HTTP` for the calls, the forge kinds' webhooks (`events/2` returns `:sync` for tag pushes today; branch push and PR events are where the git source plugs in), `git_repos.settings.forge` as the planned home of the mode, and `Ket.Forges.Suspects`' `assign_suspect_author` hook for the member mapping.

**As built (Milestone H, #268).** `git_source.get` (`scripts:read`), `git_source.update` and `git_source.sync` (`scripts:deploy`; update also wants it on every env, plus `integrations:read`, and `confirm: always`), `forge_pull_requests.list` and `.get` (`scripts:read`). `git_commits.create` has `on_conflict` (`rebase: true` stays as its older spelling); branch and deploy Ops need none, since they are always made on the forge's head. `git_commits.create`, `git_branches.*`, `scripts.deploy` and the UI Kit writes answer `forge: {repository, branch, sha, url, pull_request}` (null without a forge). Org webhook events `forge_pr.opened`, `git_source.failing`, `git_source.recovered`, `git_source.write_failed`; the last three are alert event metrics. Left to #269: `forge_pull_requests.merge|close`, `forge_pr.merged`, `members.forge_identities_update`; to #270: `git_source.migrate_*`, `git_source.migrated`.

**As built (Milestone H, #270).** `git_source.migrate_to_forge`, `git_source.migrate_to_ket` (`scripts:deploy` on every env and `integrations:write`; `dry_run` answers the plan) and `git_source.migration_status` (`scripts:read`). `forge_pull_requests.list` filters by `deploy_request_id`.

**As built (Milestone H, #269).** `forge_pull_requests.merge` and `.close` (`scripts:write`, and `scripts:deploy` on the env whose branch it is; `confirm: always`), `members.forge_identities_get` and `members.forge_identities_update` (own account, else `members:read` / `members:manage`). `deploy_requests.*` answer `approved_by|approved_via|approved_at`; approving one of source `forge_pr` records it, the merge applies it. Org webhook events `forge_pr.merged` and `forge_pr.closed`; `forge_pr.opened` also for those opened on the forge.

# Part B — Form platforms as survey sources

## 10. Model and pipeline

### 10.1 A survey linked to a form

A Ket survey (06 §3.5) gains `external` (null for native surveys): `{integration, form_id, mapping, respondent: {param, kind: "app_user_id" | "distinct_id" | "email"}, cursor, last_definition_hash, status}`. Linking a form creates or updates the survey's `questions` from the form definition through the mapping (§10.2); `survey_states` (per env status, targeting) keep working: `active` means "importing and, when targeting is set, offered", `paused` stops offering but keeps importing, `completed` stops both. A linked survey is never served by `/f/v1/evaluate` as a Ket-rendered survey; instead the evaluate response (when the client asks `include: ["surveys"]`) carries `{key, kind: "external", url}` with the prefilled per-user link (§10.4), so the widget or the app opens the platform's form for the users the targeting picks, with the same cooldown rules.

One form maps to one survey per project; the integration may be org-level (one Typeform account for several projects).

### 10.2 Question mapping

`forms.preview_mapping` reads the form definition and proposes a mapping per question; the admin confirms or edits it in the survey's Source tab.

| Platform question | Ket type | Rule |
|---|---|---|
| explicit NPS question (0–10) | `nps` | platform type when it has one, else a 0–10 scale whose title matches the NPS wording (proposed, confirmed by the admin) |
| rating / stars / opinion or linear scale with bounds `a..b` | `rating` with `scale = b` (offset when the scale starts at 0), or `csat` when 1–5 and marked CSAT, or `ces` when 1–7 and marked CES | the admin picks CSAT/CES; the default is `rating` |
| single choice, dropdown, yes/no, picture choice | `single_choice` (yes/no → two options) | option ids kept as Ket option ids |
| multiple choice, checkboxes | `multi_choice` | |
| short or long text, email, number, date, URL | `open_text` (non-text values stored as text) | |
| matrix / grid / ranking / file upload / payment / signature / statements | not mapped: kept in `metadata.import.raw` and shown on the response, not counted in results | |
| the hidden field or question that carries the user id | none: used for respondent linking (§10.4) | |

A definition change on the platform (webhook or the hash of the polled definition) re-runs the proposal: new questions are added unmapped and flagged on the survey; removed questions stay with their history; a changed type stops importing that question until the admin confirms.

### 10.3 Import

`Ket.Feedback.Imports` (adapters per platform behind `Ket.Integrations.Kind.sync/3` and `receive/3`, 12 §2.3):

- **Push first, poll always**: webhooks or watches deliver new responses in seconds where the platform has them (§11); a poll on the cursor runs every 5 min (Typeform, Tally, Jotform, SurveyMonkey, Formbricks) or per the platform's limits, and is the only path for platforms without push. A pushed response is re-fetched through the API when the push carries only an id (Google Forms).
- **Dedupe**: feedback uuid = UUIDv8 of (integration id, form id, platform response id), so a webhook, a poll and a backfill of the same response collapse; an edited response (platforms that allow edits) updates the item and keeps one.
- **Source marking**: the feedback item has `source = 'survey'` (unchanged), `survey_id`, `metadata.survey_id`, `metadata.answers` in Ket's shape (06 §3.5), and `metadata.import = {integration, platform, form_id, response_id, submitted_at, raw}` (raw answers of unmapped questions, ≤ 64 KiB); `$survey_response` events carry `$import_integration` and `$survey_source` = the platform. Insights and the inbox can filter by platform.
- **Backfill**: linking a form imports its history (newest first, resumable, `integration_runs` of kind `backfill`); backfilled responses do not fire hooks (12 §9.3 rule), live ones do.
- **Effects**: imported responses are survey responses in every way 06 §3.5 describes: `surveys.results` (NPS promoters/detractors, CSAT %, averages, choice counts) counts them with native ones; the feedback inbox, AI triage and clustering, sentiment, cohorts on `$survey_response` properties ("NPS detractors in the last 30 days"), `ctx.user` (User Store `$survey.<srv_id>`, event counts), the `feedback.surveyResponse` hook and its `.background` twin all apply.
- **PII**: answers go through the env's PII policy like feedback text (06 §5.4); respondent emails collected by the platform are stored only when `store_respondent_email: true` and then classified PII; DSR erase removes imported responses like native ones, and the DSR report notes that the platform still holds its copy (Ket never deletes in another tool, 12 §9.3).

### 10.4 Linking respondents to users

The respondent id travels in the link, not in the form: Ket generates a **per-user link** that sets the platform's hidden field (or prefilled question) named in `external.respondent.param` to a **respondent token**: by default an opaque, signed token `ket_rt_<base64url>` (HMAC over env, user id and survey, no expiry) rather than the raw user id, so a respondent cannot change the value into another user's id and the id never shows in the platform's UI or exports. `respondent.kind: "app_user_id"` with `signed: false` sends the raw app user id for teams that want it visible on the platform.

- Op `surveys.link {survey_id, user_id | app_user_id, env_id, extra_params?}` → `{url}` (`surveys:read`); the same as script API `surveys.link(key, {userId?})` (types land with #271, below), as a journey template variable `{{ survey_link.<survey_key> }}` in messages (05 messaging, when G ships), and in the evaluate response for the widget (§10.1).
- On import the token is verified; a valid one links the response to the user (`app_user_id`, events attributed to that user, `ctx.user` sees it). A missing or invalid token imports the response as anonymous (counted, not linked; `metadata.import.unlinked_reason`).
- Platforms differ in how hidden a hidden field is (§11): where the value is a visible prefilled question (Google Forms), a respondent can edit it; the signed token makes an edited value fail verification instead of linking to someone else.

```ts nocheck lands with roadmap #271
interface SurveyLinkOptions { userId?: string; params?: Readonly<Record<string, string>> }
interface Surveys { link(surveyKey: string, opts?: SurveyLinkOptions): Promise<{ url: string }> }
```

(Exposed as `utils.surveys` in both `.d.ts` copies by #271; allowed in every hook class, it is a local HMAC and a template.)

**As built (#271).** `surveys.external` (migration `…100271`) holds `{integration, kind, form_id, title, url, link_url, prefill_url, mapping, respondent: {param, kind, signed}, store_respondent_email, cursors, polled_at, last_definition_hash, definition_checked_at, pending, changed, push, last_response_at, last_error, linked_at}` (no `status`: the per-env `survey_states` decide). Capability `survey_source` = `Ket.Integrations.Kind` plus the `Ket.Integrations.Forms` behaviour (`forms/2`, `definition/3`, `responses/4`, `poll_minutes/0`, `link_style/0`; optional `response/4`, `push/3`, `watch/4`, `renew/4`); context `Ket.Feedback.Imports` (link, preview, update_mapping, unlink, sync/backfill runs through `Integrations.start_run`, `import_one/5`, `links/3`), the 5 min poll `Ket.Feedback.Jobs.FormPoll` (cron `*/5`, each kind's own minimum interval on top). Migration `…100272` rebuilds the `webhook_incoming` scheme check with `typeform`, `tally`, `surveymonkey` and `url_secret`; `url_secret` reads the secret from the `?key=` query parameter (not a path segment); Google's Pub/Sub OIDC token is checked inside the `google_forms` kind, not as a Verify scheme. Mapping checks (`Imports.entry_error/1`): NPS needs 0–10, CSAT 5 points, CES 7 points, rating 2–10, choices 2–20 with `^[a-z][a-z0-9_]{0,31}$` values, ids unique, at most one `respondent` entry, 1–20 mapped questions. The respondent token is `ket_rt_` + `Plug.Crypto.encrypt` (salt `ket-respondent:<env>:<survey>`, so it is encrypted and signed, not a bare HMAC). Op `surveys.link` takes `app_user_id` or `anonymous_id` plus `params` (no `usr_` user id); the evaluate response carries `kind: "external"`, `url`, `platform`, with a token only for a verified appId, else the anonymousId, else the plain link. Messages get `{{ survey_link.<survey key> }}` (only built when a locale uses it). Script API `utils.surveys.link(survey, {userId?, anonymousId?, params?})`. `surveys.import_runs` pages over the integration's runs, so a page may hold fewer rows than `limit`. Typeform and Google Forms adapters with recorded fixtures (`server/test/support/fixtures/forms/`) and a Bandit fake (`Ket.Test.FakeForms`).

## 11. Platforms (verified 2026-11-30)

### 11.1 Per platform

| Kind | Auth (vault) | Definition → mapping | Responses (poll) | Push | Respondent parameter |
|---|---|---|---|---|---|
| `google_forms` | Google OAuth (scopes `forms.body.readonly`, `forms.responses.readonly`) through an admin consent flow, or a service account the form is shared with | `GET https://forms.googleapis.com/v1/forms/{formId}`: `choiceQuestion` (`RADIO`/`DROP_DOWN` → single, `CHECKBOX` → multi), `scaleQuestion` (`low`/`high`; 0–10 → NPS proposal), `ratingQuestion` (`ratingScaleLevel`, stars/hearts/thumbs → rating), `textQuestion`; grids not mapped; no NPS, CSAT or hidden-field types ([forms](https://developers.google.com/workspace/forms/api/reference/rest/v1/forms)) | `GET /v1/forms/{formId}/responses?filter=timestamp >= <cursor>` (up to 5000 per page; order undocumented, so Ket sorts and dedupes; re-reads a 10 min overlap because whether the filter uses `createTime` or `lastSubmittedTime` is not documented) ([responses](https://developers.google.com/workspace/forms/api/reference/rest/v1/forms.responses/list)) | **watches** via Cloud Pub/Sub: `POST /v1/forms/{formId}/watches` (`RESPONSES`, and `SCHEMA` for definition changes) to a topic in the customer's Google Cloud project with publish rights for `forms-notifications@system.gserviceaccount.com`, a push subscription to the integration's inbound URL (Pub/Sub OIDC token verified, new Verify scheme `google_oidc`); watches expire after 7 days, `…/watches/{id}:renew` every 6 days, an expired watch is recreated; at most one notification per 30 s per watch, "usually within minutes". The notification carries only `eventType`, `formId`, `watchId`, so it triggers a poll ([push guide](https://developers.google.com/workspace/forms/api/guides/push-notifications)) | **no hidden fields**: a visible short-answer question holds the token. Google does not document how `entry.<n>` prefill parameters relate to API question ids, so the admin creates a prefilled link in Google Forms (More → Get pre-filled link) with `ket-respondent` typed in that question and pastes it; Ket learns the `entry.<n>` name from it. The respondent can see and edit the value (the signed token makes an edited value fail, §10.4) |
| `typeform` | personal access token or OAuth (Typeform scopes forms:read, responses:read, webhooks:read, webhooks:write and offline); EU accounts on `api.eu.typeform.com` ([scopes](https://www.typeform.com/developers/get-started/scopes/)) | `GET /forms/{id}`: `nps` → NPS, `opinion_scale` (`steps`, `start_at_one`) and `rating` (`steps`) → rating, `multiple_choice` (`allow_multiple_selection`), `dropdown`, `picture_choice`, `yes_no` → choice, `short_text`/`long_text` → open text; `matrix`, `ranking` not mapped; hidden fields listed in `hidden` | `GET /forms/{id}/responses?since=&page_size=&after=` (2 requests/s per account); "very recent responses (within the last 30 minutes) may not be returned", so the poll re-reads the last hour and webhooks are the fresh path ([responses](https://www.typeform.com/developers/responses/reference/retrieve-responses/)) | webhooks created by Ket: `PUT /forms/{id}/webhooks/{tag}` with `secret`, events `form_response`; `Typeform-Signature: sha256=<base64 HMAC-SHA256 of the raw body>` (new Verify scheme `typeform`); 30 s timeout, retries for up to 10 h, a 410 disables the webhook ([webhooks](https://www.typeform.com/developers/webhooks/), [security](https://www.typeform.com/developers/webhooks/secure-your-webhooks/)) | hidden field in the URL hash: `https://<acct>.typeform.com/to/<id>#ket_respondent=<token>`; not shown, editable in the URL ([help](https://help.typeform.com/hc/en-us/articles/360052676612-Using-URL-parameters-formerly-Hidden-Fields)) |
| `tally` | API key (Bearer, user-wide, no scopes) ([API](https://developers.tally.so/api-reference/introduction)) | `GET /forms/{id}` `blocks[]`: `LINEAR_SCALE` (`start`/`end`, default 0–10 → NPS proposal), `RATING` (`stars`), `MULTIPLE_CHOICE_OPTION`/`DROPDOWN_OPTION` → single, `CHECKBOX`/`MULTI_SELECT_OPTION` → multi, `INPUT_TEXT`/`TEXTAREA` → open text; `MATRIX`, `RANKING_OPTION` not mapped | `GET /forms/{id}/submissions?afterId=&limit=500` (100 requests/min) | `POST /webhooks` (`eventTypes: ["FORM_RESPONSE"]`, `signingSecret`); `Tally-Signature` = base64 HMAC-SHA256 computed by Tally's own example over `JSON.stringify(body)`, not the raw bytes, so Ket verifies over the raw body first and then over a canonical re-serialization (new Verify scheme `tally`, fixture-tested); 10 s timeout, retries up to a day ([webhooks](https://tally.so/help/webhooks)) | hidden field as a query parameter `?ket_respondent=<token>` (free, not shown) ([help](https://tally.so/help/hidden-fields)) |
| `jotform` | API key (`APIKEY` header), US / EU / HIPAA hosts | `GET /form/{id}/questions` (scale, star rating, choice and text fields; field type names are confirmed against recorded fixtures by #272, Jotform's reference page did not render for verification) | `GET /form/{id}/submissions?filter={"created_at:gt":"…"}&limit=1000&orderby=created_at` (a malformed filter returns everything, so Ket validates the reply's dates); daily API limits by plan (Starter 1000/day … Enterprise unlimited): polling every 15 min by default | `POST /form/{id}/webhooks` (`webhookURL`); **no signature scheme exists**: Ket registers a URL carrying a 32-byte secret path segment (Verify scheme `url_secret`) and re-fetches the submission by id through the API before trusting it | Hidden Box field prefilled by its unique name `?ket_respondent=<token>` ([help](https://www.jotform.com/help/71-prepopulating-fields-to-your-jotform-via-url-parameters/)) |
| `surveymonkey` | private app access token (all users on one paid team plan with API access) or OAuth (`surveys_read`, `responses_read`, `responses_read_detail`, `webhooks_write`); EU and CA hosts | `GET /v3/surveys/{id}/details`: `single_choice`, `multiple_choice`, `matrix` (rating/star subtypes → rating when single-row), `open_ended`; how NPS questions appear is not documented: mapped from fixtures and confirmed by the admin | `GET /v3/surveys/{id}/responses/bulk?start_modified_at=&sort_by=date_modified&per_page=100`; private apps get 120 requests/min and from 500/day, so polling is hourly and push is the main path; free plans see only 25 responses per survey (error 1005) ([docs](https://api.surveymonkey.com/v3/docs)) | `POST /v3/webhooks` (`response_completed`, `response_updated`, `response_deleted`); `Sm-Signature` = base64 HMAC-SHA1 with key `<client_id>&<client_secret>` over the raw body (Verify scheme `surveymonkey`); the payload carries ids only → Ket fetches the response; the URL must answer a HEAD with 200 | custom variable on the weblink collector `?ket_respondent=<token>` (paid feature, not shown) |
| `formbricks` (cloud and self-hosted, AGPL) | management API key (`x-api-key`, Read access to the workspace) | `GET /api/v1/management/surveys/{id}`: native `nps`, `csat` (5), `ces` (5 or 7), `rating` (`range` 3–10), `multipleChoiceSingle`/`Multi`, `openText` map one to one; `matrix`, `ranking`, `cta`, `consent` not mapped | `GET /api/v2/management/responses?surveyId=&filterDateField=updatedAt&startDate=&limit=250&sortBy=updatedAt` (100 requests/min per key on cloud) | `POST /api/v2/management/webhooks` (`responseFinished`, `responseUpdated`), **Standard Webhooks** signed (`webhook-id`, `webhook-timestamp`, `webhook-signature`, `whsec_` secret; existing `standard_webhooks` scheme), full answers and hidden fields in the payload, 5 retries ([webhooks](https://formbricks.com/docs/platform/features/integrations/webhooks.md)) | hidden field `?ket_respondent=<token>` (keys `^[a-z][a-z0-9_]*$`; `userId` is reserved by Formbricks) ([hidden fields](https://formbricks.com/docs/surveys/general-features/hidden-fields.md)) |
| `limesurvey` (self-hosted, GPL) | RemoteControl 2 JSON-RPC user + password (`get_session_key`, plugin `Authdb`), session released after each run ([manual](https://www.limesurvey.org/manual/RemoteControl_2_API)) | `list_questions`, `get_question_properties`: type codes `L`/`!` single, `M` multi, `5` 5-point, `Y` yes/no, `S`/`T`/`U` text, `N` numeric; an Array question with codes 0–10 is the usual NPS (proposed when it matches) | `export_responses(…, 'json', …, 'complete', …, iFromResponseID = cursor + 1)`: no date filter, so the cursor is the last response id; edited responses are not detected | **none native** (only community plugins on `afterSurveyComplete`): polling every 5 min | panel integration maps `?ket_respondent=<token>` to a hidden short-text question ([panel integration](https://www.limesurvey.org/manual/Panel_integration)); LimeSurvey participant tokens are an alternative the admin may map instead |
| `fillout` | API key (Bearer), US and EU hosts | `GET /forms/{id}`: `OpinionScale`, `StarRating`, `Slider` → rating, `MultipleChoice`/`Dropdown`/`Switch` → single, `Checkboxes`/`MultiSelect` → multi, `ShortAnswer`/`LongAnswer` → open text; `urlParameters[]` listed | `GET /forms/{id}/submissions?afterDate=&sort=asc&limit=150` (5 requests/s) ([API](https://www.fillout.com/help/fillout-rest-api)) | `POST /webhook/create {formId, url}`: **unsigned and not retried**: `url_secret` scheme, re-fetch by id, and the 5 min poll catches missed deliveries | URL parameter declared on the form (`ket_respondent`) |
| `form_webhook` | — | mapping defined by hand (JSON paths per Ket question) | — | any tool that can POST JSON: Standard Webhooks, HMAC header, bearer or URL secret (existing schemes) | whatever the tool passes; the token is read from a JSON path |

**Microsoft Forms** has no public REST or Graph API for forms or responses (confirmed by Microsoft in March 2026, [Q&A](https://learn.microsoft.com/en-us/answers/a/12657652)); the only supported path is the Power Automate / Logic Apps connector ("When a new response is submitted" → "Get response details", organisational accounts, 300 calls/min per connection, [connector](https://learn.microsoft.com/en-us/connectors/microsoftforms/)), which returns no question schema. Ket therefore has no `microsoft_forms` kind: the docs ship a Power Automate flow that posts each response to a `form_webhook` integration, and the admin builds the mapping by hand. Pre-filled links exist in Microsoft Forms but the parameter format is not officially documented; the docs use the same "paste a pre-filled link" step as Google Forms.

**As built (#272).** Kinds `tally`, `jotform`, `surveymonkey`, `formbricks`, `limesurvey`, `fillout` and `form_webhook` under `server/lib/ket/integrations/kinds/forms/`, each tested against the fake with recorded fixtures. Jotform, Fillout and SurveyMonkey pushes carry ids only, so Ket re-fetches the response; Formbricks and SurveyMonkey return their own signing secret on `watch/4`, which the inbound endpoint adopts (SurveyMonkey's key is `client_id&client_secret`). LimeSurvey has no push and exports from the cursor to the newest response in one call (shortcut: no `iToResponseID` paging yet); hidden short-text questions whose code names ket/user/respondent are proposed as the respondent. `form_webhook` takes its questions and JSON paths in config, scheme `url_secret`, `bearer` or `standard_webhooks`, the token at `respondent_path` (default `respondent`), served as hidden field `ket_respondent`. Per-platform docs are one guide, `docs/guides/form-platforms.md`, including the Microsoft Forms via Power Automate recipe.

### 11.2 What the APIs cannot do

- **No platform signs or protects the value in a link**: every hidden field and URL parameter can be edited by the respondent. Ket's signed respondent token (§10.4) is the protection; raw ids (`signed: false`) are trusted only as far as the link is.
- **Google Forms**: no hidden fields (visible question instead), no HTTP webhooks (Pub/Sub in the customer's Google Cloud project), notifications carry no response, watches lapse after 7 days.
- **Typeform**: the Responses API lags up to about 30 minutes; no update or delete events.
- **Tally**: one event type, signature over re-serialized JSON.
- **Jotform** and **Fillout**: unsigned webhooks; Jotform's per-day API caps on lower plans.
- **SurveyMonkey**: 500 requests/day for private apps, webhook payloads carry ids only, free plans see 25 responses per survey, NPS representation undocumented.
- **LimeSurvey**: no webhooks, no date filter, no edit detection.
- **Microsoft Forms**: no API at all (Power Automate only).

## 12. Ops and dashboard

| Op | Permission | Effect |
|---|---|---|
| `forms.list` (forms visible to a `survey_source` integration), `forms.preview_mapping` | `surveys:read` + `integrations:read` | pickers and the mapping proposal |
| `surveys.link_form`, `surveys.update_mapping`, `surveys.unlink_form` | `surveys:write` | §10.1–§10.2; linking starts the backfill |
| `surveys.import_now`, `surveys.import_runs` | `surveys:write` / `surveys:read` | runs (`isr_` rows of the integration) |
| `surveys.link` | `surveys:read` (scripts: allowed in every hook class) | the per-user link (§10.4) |

Dashboard: the survey page (08 `/surveys/$surveyId`) gets a **Source** tab: "Native" or a form (integration and form picker), the mapping editor (platform question → Ket question type with scale preview, unmapped questions listed), the respondent parameter with the prefilled-link paste box for Google Forms and Microsoft Forms, import status (last response, lag, runs) and a link builder (pick a user, copy the link). Results, the inbox and triage show a platform badge on imported responses. Built to `apps/web/DESIGN.md` with screenshot reviews.

**As built (#273).** `components/feedback/survey-source.tsx` on the survey page's `?tab=source`: unlinked, a platform and form picker (`integrations.list` with capability `survey_source`, `forms.list`, `forms.preview_mapping`) or one line plus "Connect a form platform"; linked, the form facts (platform, form link, push state, webhook URL when manual, last response, last error), a warning when the platform added or changed questions (rows flagged New / Changed), the mapping editor, the respondent field, the pre-filled link box (Google Forms only: Microsoft Forms goes through `form_webhook`), the email switch, import runs with Import now and Re-import everything, and the per-user link builder (user id, anonymous id, extra parameters as a query string: a text field, not a people picker). Unlink sits in the page's ⋯ menu. `lib/forms.ts` repeats the server's mapping checks so Save is blocked before the call (Vitest `test/survey-source.test.tsx`). Imported responses show "Imported from <platform>" on the feedback detail; the inbox list and results have no platform badge or filter yet. Import runs are not auto-refreshed while running. Screenshots `feedback/survey-source*`.

# Part C — The data request form

## 13. Goal and shape

The Ket admin builds a **data request form** for the end users of their app (the data subjects) in the compliance settings, and Ket serves it: a hosted public page, an embeddable widget and an Op for the app's own UI. Every verified submission becomes an ordinary Ket DSR request (06 §5.6), so deadlines, per-store tasks, exports, erasure, suppression and audit are the existing pipeline; this part adds the intake in front of it, the requester's verification, the messages to the requester and two request types the pipeline lacks.

End users stay untrusted (R-1): everything here is on the public listener, validated, rate limited and never trusted for identity until verified.

## 14. Model

```sql
CREATE TABLE dsr_forms (
  id            uuid PRIMARY KEY,               -- dsf_
  org_id uuid NOT NULL, project_id uuid NOT NULL,
  env_id        uuid NOT NULL,                  -- requests land in this env (usually production)
  slug          text NOT NULL,                  -- URL segment, unique per project (§16.1)
  name          text NOT NULL,
  status        text NOT NULL DEFAULT 'draft',  -- draft | published | closed (closed pages answer 410 with the contact text)
  request_types jsonb NOT NULL,                 -- [{type, enabled, label?, help?, jurisdictions?}] (§14.1)
  fields        jsonb NOT NULL,                 -- identity and custom fields (§14.2)
  verification  jsonb NOT NULL,                 -- {email: "link"|"code"|"off", user_token: "optional"|"required"|"off", manual: bool, expires_s} (§17)
  jurisdictions jsonb NOT NULL DEFAULT '{}',    -- {selector: "ask"|"geo"|"fixed", fixed?, notes: {gdpr: md, ccpa: md, ...}, deadlines: {...}} (§14.3)
  content       jsonb NOT NULL,                 -- per locale: {title, intro_md, legal_md, success_md, email_templates} (§14.4)
  locales       jsonb NOT NULL DEFAULT '["en"]',-- first = default; Accept-Language and ?lang= pick
  theme         jsonb NOT NULL DEFAULT '{}',    -- {accent, background, contrast, logo_object?, radius?} (§14.4)
  protection    jsonb NOT NULL DEFAULT '{}',    -- {captcha: {integration, mode: "off"|"suspicious"|"always"}, rate: {...}, allowed_origins: [...]} (§19)
  routing       jsonb NOT NULL DEFAULT '{}',    -- {notify: [{integration}], assignee_member_id?, auto_create: bool}
  version       integer NOT NULL DEFAULT 1,     -- bumped on publish; submissions record the version they saw
  published     jsonb,                          -- the frozen published copy served to the public; edits go to the draft columns
  created_by text NOT NULL, inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, deleted_at timestamp(6),
  UNIQUE (project_id, slug)
);
CREATE TABLE dsr_submissions (
  id            uuid PRIMARY KEY,               -- dss_
  form_id uuid NOT NULL, form_version integer NOT NULL, env_id uuid NOT NULL,
  status        text NOT NULL,                  -- unverified | verified | needs_review | accepted | rejected | expired | spam
  request_type  text NOT NULL, jurisdiction text,
  identity_enc  bytea NOT NULL,                 -- Ket.Vault envelope: the identity fields as typed
  answers_enc   bytea,                          -- custom fields and the free text
  subject_hash  bytea NOT NULL,                 -- HMAC(env pepper, normalized email | app user id): dedupe and rate limits
  contact_email_enc bytea NOT NULL,             -- where status messages go (the verified email)
  verified_via  jsonb NOT NULL DEFAULT '[]',    -- ["email","user_token","manual:mem_…"]
  dsr_id        uuid,                           -- set when accepted: the dsr_ it created
  source        text NOT NULL,                  -- page | widget | api
  client        jsonb NOT NULL DEFAULT '{}',    -- {ip_hash, country, ua_family, locale, captcha: "passed"|"skipped"}; no raw IP
  status_token_hash bytea NOT NULL,             -- the requester's status-page token (§18.3), stored hashed
  reason        text,                           -- rejection or review note shown to the requester when set
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL, verified_at timestamp(6), expires_at timestamp(6)
);
CREATE INDEX dsr_submissions_form ON dsr_submissions (form_id, status, inserted_at);
CREATE INDEX dsr_submissions_subject ON dsr_submissions (env_id, subject_hash, inserted_at);
```

Adapter-neutral (01 §5.3). `data_subject_requests` gains `submission_id` (the `dss_` it came from, nullable), `jurisdiction` (replaces the as-built `region` values, which stay accepted as aliases), `contact` (`none` | `email`: whether Ket messages the requester) and the two new types of §14.1.

### 14.1 Request types

| Form option | Ket DSR `type` | What runs | Default deadline (editable per form) |
|---|---|---|---|
| Access / copy of my data (portability) | `access` | 06 §5.6.4 export; the requester gets a download link (§18.2) | GDPR / UK GDPR 1 month, CCPA/CPRA 45 days, US state laws 45 days, LGPD 15 days |
| Delete my data | `erase` | 06 §5.6.3 | same |
| Correct my data | `rectify` | the form's rectification fields map to profile properties the admin allows (`rectify_properties`, e.g. `$email`, `$name`); anything else becomes a manual task | same |
| Object to processing | `object` | suppression `object` (06 §5.6.5) | same |
| Restrict processing | `restrict` | suppression `restrict` + `restrict/2` per store | same |
| Opt out of sale or sharing (CCPA/CPRA and other US state laws) | **`opt_out_sale`** (new) | a server-side consent decision for the subject: `marketing` denied (06 §5.3.1, "under CCPA this is sale/share") written as a `consent_records` row with `source = 'dsr'`; a `subject_suppressions` row of new kind `marketing_opt_out` that the edge applies (the marketing bit is cleared on that subject's events, like GPC) and that the messaging send pipeline, audiences sync and destinations marked `marketing` honour | 15 business days (CCPA regulations); no identity verification beyond what the admin chooses, since the law does not require verification for opt-outs (the form defaults `verification.email` to `off` for this type) |
| Limit use of sensitive personal information (CPRA) | **`limit_sensitive`** (new) | drops properties classified sensitive (06 §5.2) for the subject at ingest (suppression kind `limit_sensitive`) and erases stored ones through the stores' property erasure | 15 business days |
| Appeal a decision (VA, CO, CT and other state laws require an appeal process) | `appeal` (new, manual) | no automation: a submission linked to the earlier request, tracked with its deadline until a member closes it | 45 days (60 in some states; per jurisdiction table) |
| Other request | `manual` (new) | a tracked request with deadline and notes, closed by a member | form setting |

`manual` and `appeal` requests use the `data_subject_requests` row with no store tasks: status `received → processing → complete | rejected`, changed by members through `dsr.update_status` (new, `dsr:write`). Deadlines come from the `jurisdictions.deadlines` map (`{type: {jurisdiction: days}}`, business days where marked); the defaults above ship as data, the docs say they are defaults and not legal advice, and the admin edits them.

### 14.2 Fields

Identity fields (at least one is required and verified, §17): `email` (default, required), `app_user_id` ("Account or user id"), `account_id` (a group key of a group type the admin picks, 02 groups), `phone` (stored, not verified by Ket, matched only by an admin). Custom fields: `text`, `textarea`, `select`, `multi_select`, `checkbox` (e.g. "I confirm I am the account holder"), `date`, `file` (an ID document upload when the admin's process requires one: off by default, ≤ 10 MiB, images and PDF only, stored as an encrypted object linked to the submission, deleted with it, §20), each with label and help per locale, required flag and an optional `maps_to` (a profile property for `rectify`, or `reference` for the DSR's reference field). Request-type-specific fields show only for their types (e.g. "what is wrong and the correct value" for rectify).

### 14.3 Jurisdictions

`selector`: `ask` (a "Where do you live?" select listing the jurisdictions the admin enabled), `geo` (preselected from the edge geo of the request, 12 §3.4, and editable by the requester), or `fixed`. Built-in jurisdictions: `gdpr` (EEA), `uk_gdpr`, `ch_fadp`, `ccpa` (California), `us_state` (other US states with comprehensive laws), `lgpd` (Brazil), `pipeda` (Canada), `other`. Each carries the request types it offers, its deadlines and the admin's notes (markdown shown under the type picker). The jurisdiction is stored on the submission and the DSR.

### 14.4 Content, locales and theme

- Content per locale: title, intro, the legal text the admin writes (markdown, rendered with the dashboard's markdown sanitizer; links open in a new tab), the success text and the email templates (§18). Ket ships default copy in English for every string (labels, errors, emails); other locales fall back to English for strings the admin left empty, and the builder shows which are missing.
- Theme: the **three-input theme** of the dashboard (accent, background, contrast; every other token derived in OKLCH, apps/web/DESIGN.md) applied to the widget's CSS variables (06 §3.1, `@ket/ui` coss-style tokens) and to the hosted page; plus an optional logo (object storage), corner radius and font stack (system fonts only; no font downloads from the page). There is no separate widget studio in the plan, so this is the one theming model for the DSR form; the feedback widget can adopt it later without changing the form.

**As built (Milestone H, #274).** Context `Ket.DataRequests` (`Definition`, `Copy`, `Forms`, `Submissions`, `Input`, `Match`, `Captcha`, `Limits`, `Tokens`, `Files`, `Mail`, `DSRStore`, jobs `Process`, `Mail`, `Progress`, `Notify`, `Sweep`; the last hourly), migration `20270201110001_create_data_request_forms`. Differences from the DDL: `dsr_forms.version` starts at 0 and the slug is unique among live forms only; `dsr_submissions` adds the hashes, expiries and counters of the verification and download secrets, `ip_hash`, `person_hash` (the matched person, so an erasure finds the rows), `files`, `messages_enc` (the information thread), `contact_ok`, `locale`, `deadline_at`, `info_requested_at`, `closed_at` and `redacted_at`; identity, answers and hashes are nullable because retention and erasure clear them and keep the row. `verification`, `protection` and `request_types` also carry `code_ttl_s`, `link_ttl_s`, `code_attempts`, `min_fill_s`, `max_answer_bytes`, `max_file_bytes`, `max_files`, `max_downloads`, the email limits, and `auto_create` and `email` per type, so no limit of §17-§19 is fixed in code. `data_subject_requests.jurisdiction` is filled from `region`, whose values stay accepted. `Ket.Compliance.Jurisdictions` holds the default deadlines (one month is 30 days; business days skip weekends, not holidays), counted from the submission. `limit_sensitive` drops the properties tagged `special` or `sensitive` at the edge and erases them from events, crashes, feedback, AI requests, revenue and the profile through the new dialect callback `json_drop/3` (ClickHouse, DuckDB, Doris); free text, crash payloads and prompts are not searched. `opt_out_sale` writes the consent record and the `marketing_opt_out` suppression that the edge, the message sends, CRM and audience sync honour. Files are sniffed (PDF, PNG, JPEG, WebP). A theme and its logo are stored and checked, not rendered (#275). Looking a person up uses the ClickHouse DSR resolver, as every DSR does; on another backend submissions wait for a member and only `manual` and `appeal` can be filed.

## 15. Builder (dashboard)

`/settings/compliance/requests` lists forms (status, published version, submissions in the last 30 days, open/verified/needs-review counts). The editor has tabs **Requests** (types and per-jurisdiction deadlines and notes), **Fields** (drag to reorder, per-type visibility), **Verification**, **Content** (per locale, missing-string markers), **Look** (three-input theme, logo, live preview in light and dark), **Protection** (captcha, rate limits, allowed origins) and **Get code**. The right half is a live preview rendered by the same server template as the public page (`dsr_forms.preview` returns HTML for the draft), in desktop and phone widths. "Publish" freezes the draft into `published` and bumps `version`; the page always serves the published copy. Submissions appear under `/compliance/dsr` in a new **Inbox** tab (unverified, needs review, accepted), next to the existing request list; a submission opens a drawer with the decrypted fields (needs `pii:read`), verification state, the linked app user if matched, and Accept / Reject / Mark spam / Ask for more information. Built to apps/web/DESIGN.md with screenshot reviews; no description copy (owner rule).

**As built (Milestone H, #276).** Under `/compliance/requests`, which now has the tabs Requests, Inbox (`/inbox`) and Forms (`/forms`), so the links of the existing request list stay. The builder (`/forms/$formId?tab=`) has seven tabs: Requests (types in order with label, help, places, email check and automatic start; how the place is asked, notes and own deadlines), Fields, Verification, Texts (languages, page texts over the defaults shown as placeholders, email templates with their variables and rendered result), Look (the widget studio's editor without branding, z-index and CSS variables, plus the logo), Protection (origins, captcha, every limit) and Routing (automatic start, responsible member, notifications). Get code is a dialog. Edits stay in the page until Save draft or Publish (which saves first); the preview is `dsr_forms.preview` with the new `draft` input, so it shows unsaved edits, and its document is replaced in place, keeping the scroll position and what was chosen. Below 1024 px the preview is a tab. The inbox lists what waits by default (`dsr_submissions.list` has a new `undecided` filter), with the days left; its drawer goes on with the next submission after a decision, and accepting can name the person. Manual requests and appeals got Mark complete and Reject on their page (`dsr.update_status`). A logo is uploaded through `theme.logo_data` of `dsr_forms.create` and `update`. Not built: submissions show no assignee filter, since the responsible member is a setting of the form.

## 16. Outputs

### 16.1 Hosted page

`GET /p/v1/dsr/<org>/<project>/<slug>` on the public listener, next to the preference center (05 §11.8; a new `KetWeb.Public` controller family that #118 reuses, routed by `KetWeb.PathDispatch` before the SPA fallback): server-rendered HTML, **no JavaScript required**, a strict CSP (`default-src 'none'; style-src 'self'; img-src 'self' data:; form-action 'self'; frame-ancestors` = the form's allowed origins or `'none'`), `POST` to the same URL with a CSRF token bound to a short-lived cookie-less form token (HMAC of form id, version, issued time). Progressive enhancement: with JS on, the page loads the Cap widget when the form asks for it (§19) and validates fields inline. Answers `410` with the admin's contact text when the form is closed and `404` for an unknown slug. `?lang=` and `Accept-Language` pick the locale; `?type=erase` preselects a type; `?email=` is never accepted from the URL (no prefilled identity). Pages are cached per (form, version, locale) for 60 s on each node.

### 16.2 Embeddable widget

`@ket/ui/dsr` (framework-free Shadow DOM like the feedback widget, 06 §3.1; React wrapper `@ket/ui/dsr/react` with `<DataRequestForm/>`): loads the published form definition from `GET /p/v1/dsr/<org>/<project>/<slug>.json` (ETag) and posts JSON to `POST /p/v1/dsr/<org>/<project>/<slug>/submit` (CORS from `allowed_origins` only). The app can pass a Ket user token (`userToken`, 02 identity verification) so the request is verified as that logged-in user (§17.2). "Get code" in the builder shows the npm snippet, a `<script>` snippet from the instance (`/p/v1/dsr/widget.js`, versioned, SRI hash shown) and an `<iframe>` snippet of the hosted page for sites that want no script.

### 16.3 API

- `dsr_submissions.create` (Op, `POST /api/v1/environments/:env_id/dsr_submissions`): for the app's own UI or backend with a `sk` key; input = form slug or id, request type, identity, answers, optional `user_token`; same validation, verification and flow as the page. A `sk` caller may pass `verified: "app"` to state that the app already authenticated the requester (recorded as `verified_via: ["app:<key id>"]`, needs `dsr:write`), which skips the email step.
- The public JSON endpoint of §16.2 is the `pk`-level path (no key needed, rate limited, captcha rules apply).
- Every member-side action is an Op (§21), so scripts, MCP and the agent can work the inbox (R-3).

**As built (Milestone H, #274).** The JSON half: `KetWeb.DataRequests` under `/p/v1/dsr` serves `GET <org>/<project>/<slug>.json` (ETag; the form token and the preselected jurisdiction are the headers `ket-form-token` and `ket-form-jurisdiction`, since they change per request), `POST …/submit` (JSON, urlencoded, multipart), `…/verify` and `…/resend` for the code, `POST verify/<token>`, `GET status/<token>.json`, `POST status/<token>/reply`, `POST download/<token>`; all in the OpenAPI document. The emailed link is confirmed by a POST, because mail scanners open links: its GET answers 405 until #275 puts a page with a button there. The hosted pages, `dsr_forms.embed_code`, the widget and the HTML of `dsr_forms.preview` are #275's; `KetWeb.DataRequests.page/2` is where they plug in. `dsr_submissions.create` is §16.3 as written.

**As built (Milestone H, #275).** `Ket.DataRequests.Page` renders the form and every page behind an emailed link (`verify`, `status`, `download`) as one document; `Theme` ports the OKLCH rules of `@ket/ui` (both are tested against the same vectors) and `Markdown` is a small safe subset. The CSP uses nonces (`default-src 'none'; style-src 'nonce-…'; script-src 'nonce-…'; form-action 'self'; frame-ancestors` the allowed origins or `'none'`, and the Cap server when the captcha shows), because the theme is part of the document. Which fields belong to a type and which types to a place is decided by CSS (`:has()`), and errors by a summary with links, so nothing needs JavaScript; `page.js` (3 KB) only checks fields early and guards against a double send. Posts redirect (303), so a reload sends nothing twice, and a wrong entry comes back with what was typed. Pages are not cached: each carries a fresh form token and is cheap to render. The widget fetches the server's form as HTML and CSS (`.json?html=1`) instead of drawing it a second time, so page, preview and widget are one renderer; it runs under Trusted Types. Assets are built into `server/priv/static/dsr` (`pnpm --filter @ket/ui dsr`) and served at `/p/v1/dsr/{widget,page}.js`, with `?v=<hash>` immutable. `dsr_forms.embed_code` returns seven snippets, one with the integrity hash. Tests: ExUnit records the pages into `apps/web/e2e/dsr/pages.json`, which a Playwright suite (`pnpm --filter web e2e:dsr`) serves to a real browser without JavaScript, and to a test app with the widget. With the captcha on `always`, a visitor without JavaScript cannot send the form; the page says so. A form token is `<unix seconds>.<version>.<HMAC>`; the refusal of a stale one carries its replacement (`details.form_token`), which keeps the time the form was open up to `min_fill_s`, so a person who sends again at once is not "filled too fast".

## 17. Verification of the requester

### 17.1 Email

Default for every type except `opt_out_sale`: Ket sends the contact email a one-time **link** (default) or a 6-digit **code** (for the widget, which stays on the page). Link and code are single use, valid 24 h (link) or 15 min (code, 5 attempts), stored as hashes; the submission stays `unverified` until then and `expired` after 7 days (the requester can submit again). Sending uses `Ket.Messaging` email (the env's transactional email channel, G #116) when the env has one, else `Ket.Alerts.SMTP` with `KET_SMTP_URL`; with neither, publishing a form whose verification needs email is refused with `invalid_input:no_email_channel`.

### 17.2 Logged-in app user

With `user_token: optional | required`, the widget and the API accept the app's signed Ket user token (02 identity verification, the same token that marks events `identity_verified`). A valid token binds the submission to that `app_user_id` and counts as verification of the user id; the email step still runs when the form also asks for email verification (an attacker with a session must not be able to send the export link to another address: the export goes to the email on the profile or to the verified one, §18.2).

### 17.3 Matching and manual review

After verification Ket resolves the subject (`Ket.Users.resolve_subject`, 06 §5.6.3) from the verified identifiers. Outcomes: one subject found → `verified` and, when `routing.auto_create` (default on for `access`, `opt_out_sale`, `object`, `restrict`; off for `erase` and `rectify`), the DSR is created at once (`accepted`); no subject found → `verified` with "no data found" (the admin may still accept: GDPR still needs an answer; the requester is told nothing about whether data exists until a member accepts, so the form cannot be used to probe who is a user); identifiers that resolve to different subjects, a `file` field, or `verification.manual: true` → `needs_review`. A member accepts (creating the DSR with `requested_by = submission`), rejects with a reason shown to the requester, or asks for more information (an email with a reply link back to the status page, §18.3).

**As built (Milestone H, #274).** As written, with these rules added: a proven identifier decides who a submission is about, one the requester only typed never picks a person alone (`needs_review`), and one that names nobody next to one that names somebody is `needs_review` too, unless the app's backend vouched; `opt_out_sale`, `appeal` and `manual` may go on unproven, `limit_sensitive` may not; a signed-in person who types no address is written to at the profile's. Publishing is refused with a list of `problems` (`no_email_channel`, captcha, notification integration, nothing that identifies a person). Status links are HMACs of the submission id, so later emails repeat them; verification and download tokens are random, made when the mail is sent, and stored as hashes; codes are HMACs under the environment's pepper.

## 18. Processing and messages to the requester

### 18.1 Pipeline

Accepting a submission calls `dsr.create` with the type, the resolved subject, `reference = dss_…`, the jurisdiction's deadline and `contact: email`. From there the existing pipeline runs unchanged (tasks per store, webhook events `dsr.*`, the `users.deleted` hook on erasure). Deadlines show in the DSR list with "days left"; the `dsr.overdue` alert event (new, kind `event` in the 12 §4.2 catalog next to `dsr.partial`) fires 7 days before and at the deadline.

### 18.2 Status emails and the access download

Templates (per locale, editable, Liquid like messaging templates, 05) for: `received` (with the status link), `verify`, `accepted`, `needs_info`, `rejected` (with the reason), `completed` (per type: "your data was deleted", "your opt-out is recorded") and `export_ready`. The export link points at `/p/v1/dsr/download/<token>`: a page that asks for the 6-digit code emailed separately in the same message thread (two factors: the link and the code) and then streams the export zip through a presigned URL (15 min). The link lives 7 days (the export's lifetime, 06 §5.6.4), allows 5 downloads, and every download is audited. Emails go only to the verified contact address.

### 18.3 Status page

`/p/v1/dsr/status/<token>` (token from the `received` email, stored hashed on the submission) shows the request type, the date, the current state in plain words, the deadline and, for `needs_info`, a reply box (text and the allowed files). No other personal data is shown on it.

**As built (Milestone H, #274).** Accepting files the request and marks the submission in one transaction; `Jobs.Progress` follows its end. The export's link and its code go out as two messages (`export_ready`, `export_code`). `dsr.overdue` is a webhook event and an alert event, and also fires for submissions nobody decided on. `POST download/<token>` answers `{url, expires_at}` (15 min) instead of streaming.

## 19. Abuse protection

- **Rate limits** (edge rate limiter, defaults, per form setting): per client IP 5 submissions per hour and 20 per day; per subject hash 3 open submissions and 10 per 30 days; per form 500 per hour (above it the form answers 429 and raises an alert event `dsr.form_flood`). Verification emails: 3 per submission, 10 per address per day.
- **Captcha**: when the form names a `cap` integration (12 §8, R-30), the page and widget show the Cap widget (`always`) or only after the first rate-limit warning or for clients flagged by the bot signals of 02 §3.5 (`suspicious`, default when a Cap integration exists); the token is checked with `cap.verify` before the submission is stored. Cap needs JavaScript (proof of work in the browser): with `always`, the no-JS page explains that JavaScript is needed for this form; with `suspicious` or `off`, the no-JS path works and the email verification is the gate.
- **Honeypot** field and a minimum fill time (3 s) on the page; failures are stored as `spam` (kept 7 days for review, then deleted) without telling the client.
- **No enumeration**: the public answers are the same whether or not a subject exists or a submission is a duplicate ("check your email").
- **Size limits**: 64 KiB of answers, 10 MiB per file, 3 files.
- Errors and pages never echo the submitted identity in URLs or logs; logs carry `dss_` ids only.

**As built (Milestone H, #274).** The limits count stored submissions, so they hold across nodes and restarts (two requests at the same moment can pass one by one), behind a node-local burst limit per address (rate `data_requests` of the edge limiter). Addresses count per IPv6 /64. The subject limits count only submissions whose requester proved who they are, so nobody can use up another person's requests. `protection.form_ttl_s` and `download_link_ttl_s` set how long a loaded form and the zip's link last. A subject over its limit, the honeypot and a too fast fill are all stored as `spam` and answered like everybody else; the API answers `status_url` only when nothing is left to confirm. The Cap check calls the install's `siteverify` through `Ket.Egress` and refuses when the server does not answer; it reads `config.url`, `config.site_key` and the credential `secret` of an integration of kind `cap`, which #242 registers.

## 20. Audit, retention and privacy of the requests themselves

- Every member action on a submission and every public state change (verified, expired, downloaded) writes an audit entry; decrypting a submission needs `pii:read` and is audited as a sensitive read.
- Submissions are personal data: encrypted fields (Ket.Vault), the `ch`-free app-DB table is registered as DSR store `app:dsr_submissions` (an erasure of the same subject redacts older submissions except the one being processed) and in the backup table registry (13 §3.3).
- Retention (compliance setting, defaults): `spam` 7 days, `expired`/`rejected` 90 days, accepted submissions follow the DSR record retention (`dsr_records` 3 years, 06 §5.5.1), after which identity and answers are deleted and only the type, jurisdiction, dates and outcome stay as the request log that compliance audits ask for. Uploaded files are deleted when the DSR completes or the submission is rejected, whichever is first.

## 21. Ops and permissions

| Op | Permission | Notes |
|---|---|---|
| `dsr_forms.list`, `dsr_forms.get` | `compliance:read` | |
| `dsr_forms.create`, `dsr_forms.update`, `dsr_forms.delete`, `dsr_forms.publish`, `dsr_forms.close`, `dsr_forms.preview`, `dsr_forms.duplicate` | `compliance:write` | publish validates content per locale, email channel availability and the captcha integration |
| `dsr_forms.embed_code` | `compliance:read` | the snippets of §16.2 |
| `dsr_submissions.list`, `dsr_submissions.get` | `dsr:read` (+ `pii:read` to decrypt) | |
| `dsr_submissions.create` | `dsr:write` or a `sk` key | §16.3 |
| `dsr_submissions.accept`, `dsr_submissions.reject`, `dsr_submissions.request_info`, `dsr_submissions.mark_spam`, `dsr_submissions.resend_verification` | `dsr:write` | `accept` of `erase` from agent/MCP actors needs `confirm: :always` like `dsr.create` |
| `dsr.update_status` | `dsr:write` | `manual` and `appeal` requests |

Webhook events: `dsr_submission.received`, `dsr_submission.verified`, `dsr_submission.needs_review`. Notification routes in `routing.notify` use 12 §4 integrations (`notification_channel`), e.g. a Slack message for every submission that needs review.

**As built (Milestone H, #274).** Every Op of the table but `dsr_forms.embed_code` (#275). `dsr_submissions.create`, `accept`, `reject`, `request_info` and `dsr.update_status` always ask an agent for confirmation. The retention kinds are `dsr_submissions` (90 days) and `dsr_submissions_spam` (7 days). `routing.assignee_member_id` is stored for the inbox (#276). A `dsr.form_flood` event joins the three of the table.

## 22. Storage summary

| Change | Store | Section |
|---|---|---|
| `releases`: `source`, `integration_id`, `external_url`, `commit_sha`, `notes`, `released_at`, `prerelease`; new `release_commits`; `issues.suspect_commits` | app DB (Postgres and SQLite/libSQL) | §5 |
| `debug_artifact_uploads.source` (`cli` \| `api` \| `forge`), `source_ref` (forge asset/artifact id), `sha256` index per project | app DB | §6 |
| `git_repos.forge_url`; `git_sources` (`gsr_`), `git_source_refs`, `git_forge_writes` (`gfw_`) (as built, #268); `forge_pull_requests` (`fpr_`); `deploy_requests.source` value `forge_pr`; `members.forge_identities` | app DB | §7 |
| `surveys.external` (integration, form id, mapping, cursor); feedback `metadata.import` | app DB; CH `feedback` unchanged (`source = survey`) | §10 |
| `dsr_forms` (`dsf_`), `dsr_submissions` (`dss_`); `data_subject_requests`: `submission_id`, `jurisdiction`, `contact`, types `opt_out_sale`, `limit_sensitive`, `appeal`, `manual`; `subject_suppressions.kind` values `marketing_opt_out`, `limit_sensitive` | app DB | §14 |
| objects: DSR submission files (`<org>/<prj>/<env>/dsr-files/…`, encrypted) | `Ket.Storage` | §14.2 |

No new analytics tables. Every new app-DB table is classified in the backup table registry (13 §3.3) and, where it holds personal data, in the DSR store registry (`app:dsr_submissions`).

## 23. Docs (markdown, R-4)

- `docs/guides/integrations/github.md`, `gitlab.md`, `bitbucket.md`, `gitea-forgejo.md`: creating the GitHub App (manifest flow and manual), tokens and scopes per forge, webhooks, self-hosted URLs, what each forge cannot do (Bitbucket releases and pipeline artifacts, Forgejo v15 artifacts).
- `docs/guides/git-forge-primary.md`: modes, branch map, write-back, stale bases and protected branches, PR approvals and checks, migration both ways, what stays later (SSH, LFS).
- `docs/guides/releases-and-symbols-from-ci.md`: version templates, environment map, artifact rules per CI, suspect commits.
- `docs/guides/integrations/forms/<platform>.md`: one page per form platform with the hidden-field setup and limits; the Power Automate recipe for Microsoft Forms.
- `docs/guides/data-request-form.md`: building, publishing and embedding the form, verification choices, jurisdictions and the defaults (with the "not legal advice" note), the requester's emails, abuse settings.
- `docs/compliance/` (06 §5.13): the data request form added to the self-hoster compliance kit.

## 24. Risks and open questions (defaults chosen)

Risks
- Forge APIs and plans change (Bitbucket's app-password removal, GitLab's 2027 rate-limit restructuring, Gitea's version scheme change). Mitigation: recorded fixtures per forge and version, `integrations.test` capability probes, version detection for Gitea/Forgejo.
- Forge-primary mode makes the forge's availability part of every Ket-side write. Running envs are unaffected (the follower has everything), but saving and deploying from Ket waits for the forge; the editor says so and offers "retry". Mitigation: switching back to `ket` mode is one migration.
- Undocumented protected-branch errors on the commit APIs (§7.3) may be misclassified. Mitigation: cached protection data first, error text second, a retry once.
- The data request form is a public endpoint that sends email: abuse can burn the SMTP reputation. Mitigation: §19 limits per IP, subject and form, Cap, verification email caps, and the `dsr.form_flood` alert.
- Google Forms watches expire after 7 days and need a Pub/Sub topic in the customer's Google Cloud project (§11). Mitigation: renewal job, polling fallback, health `degraded` when a watch lapses.

Open questions (owner), with the defaults this plan implements
1. Write-back transport default: `auto` (push, API commits only when signed commits are required). Alternative: always API commits on GitHub so every Ket commit is Verified.
2. Deploy approval in forge mode: `forge_or_ket`. Alternatives: `ket` or `forge` per project (both available).
3. Suspect commits pulled from later to v1 with the forge releases: yes. Assigning issues to the suspect's author: off by default.
4. Bitbucket Data Center: supported as `bitbucket_dc` (write-back through push only, since its file API commits one file at a time). Default: yes.
5. Microsoft Forms: no direct kind (no public API), Power Automate recipe into `form_webhook`. Default: yes.
6. New DSR types `limit_sensitive`, `appeal` and `manual` beyond the owner's list: yes (US state laws require appeals; CPRA has the sensitive-data limit).
7. `opt_out_sale` without email verification by default: yes (opt-outs need no verification under CCPA); admins can turn it on.
8. Export download: link plus a separate 6-digit code. Alternative: link only.
