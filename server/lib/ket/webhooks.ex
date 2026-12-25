defmodule Ket.Webhooks do
  @moduledoc """
  Outbound webhooks (08 §3.3, OD-84): endpoints, Standard Webhooks signing, durable delivery through Oban (queue
  `webhooks`), the delivery log and auto-disable.

  An endpoint belongs to an org and, when `env_id` is set, to one environment. An environment event (such as
  `computed.updated`) goes to the endpoints of that environment and to the org-level endpoints of its org, when
  they list the event type in `events` (02 §11.3: computed changes reach org-level endpoints).

  Flow: `enqueue/5` inserts one `Ket.Webhooks.Dispatch` job in the caller's transaction, so a committed change
  always has its job (PubSub is not involved). Dispatch writes one `webhook_deliveries` row and one
  `Ket.Webhooks.Deliver` job per subscribed endpoint. Deliver POSTs the stored body through `Ket.Egress`; success is
  a 2xx within 10 s, retries follow `Ket.Webhooks.Deliver.schedule/0` (about 27 h), then the delivery is `failed`. An
  endpoint failing for 5 consecutive days is disabled (`disabled_reason`); updating it with `enabled: true` re-arms it.

  Request headers: `webhook-id` (the `wdl_` delivery id, the same on every retry), `webhook-timestamp` (unix
  seconds of the attempt), `webhook-signature: v1,<base64 HMAC-SHA256(key, "<id>.<timestamp>.<body>")>` where
  `key` is the base64-decoded part of the `whsec_` secret, `user-agent: Ket-Webhooks/1`.

  Egress: loopback, link-local and metadata targets are always refused, private ranges unless
  `KET_WEBHOOKS_ALLOW_PRIVATE_NETWORK=true`; `config :ket, Ket.Webhooks, allow_hosts: [...]` exempts exact hosts.

  Operations: `redeliver/3` sends a stored delivery again (a new attempt series, same `webhook-id`); `health/1`
  summarizes an endpoint's last 24 h; `event_type_catalog/0` describes every subscribable type with an example;
  `preview/3` renders the body and headers a delivery would carry, without sending it.
  `Ket.Webhooks.Maintenance` (hourly cron) re-queues or fails deliveries left `pending` by a node that died during
  an attempt, and prunes both delivery logs after 30 days.

  Org events (OD-84): `enqueue_org/5` queues `member.*`, `project.*`, `environment.*` and `sso.connection_changed`
  for the org-level endpoints of an org (environment endpoints cannot subscribe to them). `rotate_secret/3` replaces
  an endpoint's secret; for 24 h every request carries signatures of the new and the old secret.

  Not yet (08 §3.3): the auto-disable email (needs the mailer).

  Incoming webhooks (03 §6.2, §10.1): per-environment `Ket.Webhooks.Incoming` endpoints. The edge
  (`POST /i/v1/hooks/<whk_id>`) finds the endpoint with `incoming_endpoint/1` before it reads the body, then
  `receive_incoming/4` checks the client address against the endpoint's `allowed_cidrs`, verifies the raw body
  (`Ket.Webhooks.Verify`) and returns the job args the edge persists before its 202. A failed check emits
  `[:ket, :webhooks, :incoming, :rejected]` (meta `endpoint_id`, `reason`; never the body), is logged in the
  endpoint's delivery log (`Ket.Webhooks.IncomingDelivery`) and is the same 401 as an unknown or disabled endpoint.
  `log_incoming/3` records accepted requests; `list_incoming_deliveries/3` reads the log and `replay_source/3` the
  stored job args of a received delivery for `incoming_webhooks.replay`. Rotating a secret keeps the old one valid
  for 24 h.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Egress,
      Ket.Docs,
      Ket.Error,
      Ket.ID,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Trace,
      Ket.Types.JSON,
      Ket.Config
    ],
    exports: [Delivery, Endpoint, Incoming, IncomingDelivery, Maintenance, Verify]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Actor, Error, Repo}

  alias Ket.Webhooks.{
    Deliver,
    Delivery,
    Dispatch,
    Endpoint,
    Incoming,
    IncomingDelivery,
    Maintenance,
    Verify
  }

  # a rotated secret stays valid this long (outbound: still signed with; incoming: still accepted)
  @rotation_s 86_400

  # the subscribable event catalog; later steps add their types here
  @event_types ~w(computed.updated export.succeeded export.failed connector.failing connector.recovered
                  git_remote.failing git_remote.recovered script.canary_rolled_back script.canary_stepped
                  script.canary_promoted script.quarantined experiment.guardrail_breached
                  experiment.srm_mismatch experiment.started experiment.stopped experiment.concluded
                  flag.rollout_halted flag.scheduled_change_failed approval.requested approval.decided flag.stale
                  flag.code_refs_removed flag.archive_ended flag.stale_digest flags.rules_changed policy.halted
                  ai.budget.threshold feedback.created dsr.logically_complete dsr.completed dsr.failed
                  dsr.export_ready dsr.overdue dsr.form_flood dsr_submission.received
                  dsr_submission.verified dsr_submission.needs_review message.sent crm_sync.failing crm_sync.recovered broadcast.run_planned
                  broadcast.run_started broadcast.winner_selected broadcast.run_completed broadcast.run_failed
                  ad_spend.sync_failed ad_spend.source_degraded ad_spend.api_version_sunsetting
                  release.deployed flag.changed script.deployed incident.firing incident.resolved
                  ai.routing_changed railway.deploy_changed railway.deploy_failed railway.deploy_succeeded)

  # org events (OD-84): sent only to org-level endpoints (`env_id` nil), `project_id`/`env_id` null in the body
  @broadcast_run_example %{
    id: "bcr_01h455vb4pex5vsknk084sn02q",
    run: 1,
    version: 3,
    status: "scheduled",
    paused_from: nil,
    at: "2026-12-10T09:00:00.000000Z",
    mode: "test_then_winner",
    counts: %{
      "recipients" => 12_000,
      "phases" => %{"holdout" => 600, "test" => 2280, "remainder" => 9120},
      "variants" => %{"a" => 1140, "b" => 1140}
    },
    phase: nil,
    winner: nil,
    winner_reason: nil,
    decision: nil,
    error: nil,
    planned_at: "2026-12-10T08:55:00.000000Z",
    test_sent_at: nil,
    decide_at: nil,
    completed_at: nil,
    cancelled_at: nil,
    created_at: "2026-12-10T08:55:00.000000Z"
  }

  @org_event_types ~w(member.added member.removed member.role_changed project.created project.deleted
                      environment.created environment.deleted sso.connection_changed integration.failing
                      integration.recovered backup.succeeded backup.failed backup.verify_failed
                      restore.started restore.finished restore.failed ad_spend.token_refresh_failed
                      release.created annotation.created annotation.updated annotation.deleted
                      release.imported legal_document.expiring legal_document.published
                      legal_document.facts_changed legal_document.signed legal_document.declined
                      legal_document.signature_expired legal_request.received
                      legal_request.needs_review subprocessors.changed
                      forge_pr.opened forge_pr.merged
                      forge_pr.closed git_source.failing git_source.recovered git_source.write_failed
                      git_source.migrated git_source.migration_failed)

  @legal_document_example %{
    id: "lgd_01h455vb4pex5vsknk084sn02q",
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    number: "DPA-2026-0001",
    type: "dpa",
    title: "Data Processing Agreement",
    status: "ready",
    party_id: "lgp_01h455vb4pex5vsknk084sn02q",
    effective_at: "2026-12-10",
    expires_at: nil,
    renewal_days: nil,
    slug: nil,
    envelope_id: "lge_01h455vb4pex5vsknk084sn02q",
    completed_at: nil,
    sha256: nil
  }
  @git_source_example %{
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    integration_id: "int_01h455vb4pex5vsknk084sn02q",
    repository: "acme/app"
  }

  @git_migration_example %{
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    migration_id: "gmg_01h455vb4pex5vsknk084sn02q",
    direction: "to_forge",
    repository: "acme/app",
    error: nil
  }

  @forge_pr_example %{
    pull_request_id: "fpr_01h455vb4pex5vsknk084sn02q",
    number: 42,
    url: "https://github.com/acme/app/pull/42",
    title: "add welcome-mail",
    source_branch: "ket/ada/3b18e512db",
    target_branch: "main",
    author: nil,
    merged_by: nil,
    deploy_request_id: nil
  }

  @member_example %{
    member_id: "mem_01h455vb4pex5vsknk084sn02q",
    email: "ada@example.com",
    name: "Ada",
    role: "developer",
    project_id: nil
  }

  @project_example %{
    id: "prj_01h455vb4pex5vsknk084sn02q",
    org_id: "org_01h455vb4pex5vsknk084sn02q",
    slug: "app",
    name: "App",
    timezone: "UTC"
  }

  @environment_example %{
    id: "env_01h455vb4pex5vsknk084sn02q",
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    slug: "staging",
    name: "Staging",
    kind: "staging"
  }

  # org events no Op emits yet (only `environment.created` has a caller); drop a type when its Op enqueues it
  @unsent_org_events ~w(member.added member.removed member.role_changed project.created project.deleted
                        environment.deleted sso.connection_changed)

  @integration_example %{
    integration_id: "int_01h455vb4pex5vsknk084sn02q",
    name: "ops-slack",
    kind: "slack",
    project_id: nil,
    env_id: nil,
    status: "failing",
    failures: 3,
    error: "HTTP 404"
  }

  @backup_example %{
    backup_id: "bkp_01jf3s8m4kq2t9x7n4k5m3w2ab",
    plan_id: "bpl_01jf3s8m4kq2t9x7n4k5m3w2ab",
    name: "Nightly instance backup",
    scope: "instance",
    project_id: nil,
    env_id: nil,
    status: "ok",
    location: "ket/instance/2026/12/bkp_01jf3s8m4kq2t9x7n4k5m3w2ab.ketbak",
    processed_bytes: 18_204_113,
    raw_bytes: 96_112_933,
    verify_level: "header",
    verify_status: "ok",
    error: nil
  }

  @restore_example %{
    restore_id: "rst_01jf3s8m4kq2t9x7n4k5m3w2ab",
    backup_id: "bkp_01jf3s8m4kq2t9x7n4k5m3w2ab",
    mode: "replace",
    scope: "env",
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    env_id: "env_01h455vb4pex5vsknk084sn02q",
    status: "running",
    pre_restore_backup_id: "bkp_01jf3s9q0rr4c7t3w1b5n8x6yd",
    error: nil
  }

  @legal_example %{
    id: "lgd_01h455vb4pex5vsknk084sn02q",
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    number: "SUB-2026-0001",
    type: "subprocessors",
    title: "Sub-processors",
    status: "published",
    party_id: nil,
    effective_at: nil,
    expires_at: nil,
    renewal_days: nil,
    slug: "subprocessors",
    version: 2,
    url: "https://ket.example.com/p/v1/legal/acme/app/subprocessors"
  }

  @annotation_example %{
    id: "ann_01h455vb4pex5vsknk084sn02q",
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    env_id: "env_01h455vb4pex5vsknk084sn02q",
    scope: "project",
    scope_id: nil,
    starts_at: "2026-12-10T09:00:00.000000Z",
    ends_at: nil,
    open: false,
    text: "Launched the new checkout",
    kind: "api",
    source: "cli",
    source_ref: nil,
    tags: ["launch"],
    color: "chart-1",
    url: nil,
    created_by: "key_01h455vb4pex5vsknk084sn02q",
    hidden: false,
    visible: true,
    created_at: "2026-12-10T09:00:01.000000Z",
    updated_at: "2026-12-10T09:00:01.000000Z"
  }

  @org_catalog %{
    "release.imported" => %{
      description:
        "A project's release source (14 §5) created a Ket release from a forge release or tag: the version after " <>
          "the version template, its commit, forge URL and date. Enriching an existing release sends nothing.",
      example: %{
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        release_id: "rel_01h455vb4pex5vsknk084sn02q",
        version: "web@1.4.3",
        commit_sha: "4f2c1d0e9b8a7f6e5d4c3b2a1908f7e6d5c4b3a2",
        external_url: "https://github.com/acme/shop/releases/tag/v1.4.3",
        released_at: "2026-12-01T10:00:00Z",
        integration_id: "int_01h455vb4pex5vsknk084sn02q",
        repository: "acme/shop"
      }
    },
    "ad_spend.token_refresh_failed" => %{
      description:
        "The daily token job could not renew an ad spend install's token (Meta's long-lived token in its last 7 " <>
          "days, a LinkedIn refresh token near its expiry): the install turned degraded; reconnect it " <>
          "before `token_expires_at`. `project_id`/`env_id` are the install's scope.",
      example: %{
        integration_id: "int_01h455vb4pex5vsknk084sn02q",
        name: "meta-ads",
        kind: "meta_ads",
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        env_id: nil,
        token_expires_at: "2026-12-10T08:00:00Z",
        error: "the token has expired: reconnect"
      }
    },
    "release.created" => %{
      description:
        "A new release was created with releases.create; `project_id` is its project. Releases " <>
          "created implicitly by crashes or sessions send no event.",
      example: %{
        id: "rel_01h455vb4pex5vsknk084sn02q",
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        version: "web@1.4.3",
        semver: true,
        first_seen_at: "2026-11-20T10:00:00.000000Z",
        deploys: []
      }
    },
    "annotation.created" => %{
      description:
        "A member, an API key, an SDK, the CLI or a script added a chart annotation (22 §20). Automatic " <>
          "annotations send no events. `project_id` is its project, `env_id` its env (null: every env).",
      example: @annotation_example
    },
    "annotation.updated" => %{
      description: "A manual or API annotation changed (text, time, tags, scope or env).",
      example: @annotation_example
    },
    "annotation.deleted" => %{
      description:
        "A manual or API annotation was deleted; the object is the row before deletion.",
      example: @annotation_example
    },
    "legal_document.expiring" => %{
      description:
        "A legal document's renewal reminder is due (22 §12): `expires_at` is at most `renewal_days` away. Sent " <>
          "once per document (again after `expires_at` or `renewal_days` changed).",
      example: %{
        id: "lgd_01h455vb4pex5vsknk084sn02q",
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        number: "DPA-2026-0001",
        type: "dpa",
        title: "Data Processing Agreement",
        status: "ready",
        party_id: "lgp_01h455vb4pex5vsknk084sn02q",
        effective_at: "2026-01-01",
        expires_at: "2027-01-01",
        renewal_days: 60,
        slug: nil
      }
    },
    "legal_document.published" => %{
      description:
        "A version of a policy or record went public at `url` (22 §13.4). An earlier version stays readable there " <>
          "under `/v/<n>`.",
      example: @legal_example
    },
    "legal_document.facts_changed" => %{
      description:
        "The install does something else than the published document says (22 §13.4), found by the daily check: " <>
          "`changes` lists the entries, `draft_version` the version rendered for a sub-processor document (null: none). " <>
          "Sent once per change.",
      example:
        @legal_example
        |> Map.drop([:version, :url])
        |> Map.merge(%{
          published_version: 2,
          draft_version: 3,
          changes: [
            %{
              section: "subprocessors",
              item: "ai_provider: OpenAI (api.openai.com)",
              change: "added"
            }
          ]
        })
    },
    "legal_request.received" => %{
      description:
        "Somebody objected to an announced sub-processor change (22 §13.2, type `objection`), or asked for a document " <>
          "on a request page and confirmed the email address (22 §16, type `document`, with `page_id` and `template`). " <>
          "Who it is and what they wrote is read with `legal_requests.get`.",
      example: %{
        id: "lrq_01h455vb4pex5vsknk084sn02q",
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        type: "objection",
        status: "needs_review",
        document_id: "lgd_01h455vb4pex5vsknk084sn02q",
        document_version: 3,
        party_id: "lgp_01h455vb4pex5vsknk084sn02q",
        reason: nil,
        page_id: nil,
        template: nil
      }
    },
    "legal_request.needs_review" => %{
      description:
        "A document asked for on a request page waits for `legal_requests.approve` or `.reject` (22 §16.3). `reason`: " <>
          "`approval` (the page wants it), `domain`, `party`, `failed` (`legal_requests.get` has the error) or `voided`.",
      example: %{
        id: "lrq_01h455vb4pex5vsknk084sn02q",
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        type: "document",
        status: "needs_review",
        reason: "approval",
        document_id: nil,
        document_version: nil,
        party_id: nil,
        page_id: "lrp_01h455vb4pex5vsknk084sn02q",
        template: "ket-dpa"
      }
    },
    "subprocessors.changed" => %{
      description:
        "A change of the sub-processors was published and announced (22 §13.2, Op `subprocessors.publish_notice`); it " <>
          "takes effect on `effective_at`.",
      example: %{
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        document_id: "lgd_01h455vb4pex5vsknk084sn02q",
        number: "SUB-2026-0001",
        version: 3,
        url: "https://ket.example.com/p/v1/legal/acme/app/subprocessors",
        effective_at: "2027-01-22",
        changes: [%{change: "added", name: "OpenAI"}]
      }
    },
    "legal_document.signed" => %{
      description:
        "Everybody has signed a legal document (22 §14.1): the signed PDF is stored (legal_envelopes.download) and " <>
          "`sha256` is its hash. Names of signers are not in the event.",
      example:
        Map.merge(@legal_document_example, %{
          status: "signed",
          completed_at: "2026-12-11T10:00:00.000000Z",
          sha256: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
        })
    },
    "legal_document.declined" => %{
      description:
        "A signer declined, which ends the envelope (22 §14.1). The reason is in legal_envelopes.get.",
      example: Map.put(@legal_document_example, :status, "declined")
    },
    "legal_document.signature_expired" => %{
      description:
        "Not everybody signed in time (22 §14.1): the envelope is closed and the document `ready` again.",
      example: @legal_document_example
    },
    "restore.started" => %{
      description:
        "A restore began writing (13 §8): validation and the pre_restore backup are done and its scope is " <>
          "in maintenance mode. Dry runs send no events.",
      example: @restore_example
    },
    "restore.finished" => %{
      description:
        "A restore finished: its rows were loaded and verified against the backup's manifest, caches " <>
          "invalidated and maintenance mode left.",
      example: %{@restore_example | status: "ok"}
    },
    "restore.failed" => %{
      description:
        "A restore failed or its verification found a mismatch (`error` says why); nothing is rolled back " <>
          "automatically: the `pre_restore_backup_id` backup is the undo, and a resumable run continues with " <>
          "restores.create `resume`.",
      example: %{
        @restore_example
        | status: "failed",
          error: "app_db/flags: 120 rows in the backup, 118 restored"
      }
    },
    "backup.succeeded" => %{
      description:
        "A backup finished and, at a remote destination, passed its after-upload verification (13 §7.5); " <>
          "`name` is its plan's name (the backup id without a plan).",
      example: @backup_example
    },
    "backup.failed" => %{
      description:
        "A backup run or its upload failed; `error` says why. Retention never runs after one.",
      example: %{
        @backup_example
        | status: "failed",
          location: nil,
          error: "object store: HTTP 403"
      }
    },
    "backup.verify_failed" => %{
      description:
        "A backup failed its verification (after upload, the weekly deep check or backups.verify): the " <>
          "stored file does not match what was written or does not decode.",
      example: %{
        @backup_example
        | verify_level: "deep",
          verify_status: "failed",
          error: "verification (deep): rawHash does not match the payload"
      }
    },
    "forge_pr.opened" => %{
      description:
        "A pull or merge request into a branch Ket follows on the project's forge repository (14 §7.5): somebody opened " <>
          "it there, or a change made in Ket became one because `target_branch` is protected or moved. `url`, " <>
          "`number`, `title`, both branches, `author` (null when Ket opened it) and, once it was read, the " <>
          "`deploy_request_id` it has when `target_branch` is an environment's.",
      example: Map.merge(@git_source_example, @forge_pr_example)
    },
    "forge_pr.merged" => %{
      description:
        "A pull or merge request Ket knew as open was merged, on the forge or from Ket: `merged_by`, else as " <>
          "`forge_pr.opened`. Into an environment's branch it deploys, or its deploy waits for an approval.",
      example:
        Map.merge(
          @git_source_example,
          Map.merge(@forge_pr_example, %{author: "ada", merged_by: "grace"})
        )
    },
    "forge_pr.closed" => %{
      description:
        "A pull or merge request Ket knew as open was closed without merging; its deploy request, if any, is " <>
          "rejected. Data as `forge_pr.opened`.",
      example: Map.merge(@git_source_example, Map.merge(@forge_pr_example, %{author: "ada"}))
    },
    "git_source.failing" => %{
      description:
        "Following a project's primary forge repository failed `alert_after` times in a row (14 §7.2); `error` is the last " <>
          "failure. What is deployed stays as it is.",
      example:
        Map.merge(@git_source_example, %{failures: 3, error: "acme/app: refused the credentials"})
    },
    "git_source.recovered" => %{
      description: "A failing forge git source synced cleanly again.",
      example: Map.merge(@git_source_example, %{failures: 0, error: nil})
    },
    "git_source.migrated" => %{
      description:
        "A project's repository moved with its history: `direction` `to_forge` (it is `repository` now) or `to_ket` " <>
          "(it is Ket's own again) (14 §7.6).",
      example: @git_migration_example
    },
    "git_source.migration_failed" => %{
      description:
        "A move of a project's repository ended with `error`. The project works as before; starting it again goes on " <>
          "where it stopped.",
      example: %{@git_migration_example | error: "acme/app refused the push: GH013"}
    },
    "git_source.write_failed" => %{
      description:
        "A change that is live in Ket already (a rollback, a canary's end, a deleted script) could not be committed " <>
          "to the primary forge repository and is given up: commit it there by hand, or the next push to `branch` " <>
          "undoes it.",
      example:
        Map.merge(@git_source_example, %{
          write_id: "gfw_01h455vb4pex5vsknk084sn02q",
          branch: "env/production",
          message: "rollback scripts/welcome-mail (stable)",
          error: "env/production is protected on acme/app: GH006"
        })
    },
    "integration.failing" => %{
      description:
        "An integration failed 3 health checks in a row; `error` is the last failure, " <>
          "`project_id`/`env_id` its scope (null for an org integration).",
      example: @integration_example
    },
    "integration.recovered" => %{
      description: "A failing integration passed its health check again.",
      example: %{@integration_example | status: "ok", failures: 0, error: nil}
    },
    "member.added" => %{
      description:
        "A member joined the org or one of its projects (invite accepted, SCIM or SSO provisioning); `role` is " <>
          "the granted role, `project_id` null for an org-level membership.",
      example: @member_example
    },
    "member.removed" => %{
      description:
        "A member left the org or a project (removed, deprovisioned by SCIM); `role` is the role it held.",
      example: @member_example
    },
    "member.role_changed" => %{
      description:
        "A member's role changed; `data.changes.role` is `[old, new]`, `role` in the object is the new one.",
      example: @member_example
    },
    "project.created" => %{
      description: "A project was created in the org.",
      example: @project_example
    },
    "project.deleted" => %{
      description: "A project was deleted, with its environments and their data (shredded).",
      example: @project_example
    },
    "environment.created" => %{
      description: "An environment was created in one of the org's projects.",
      example: @environment_example
    },
    "environment.deleted" => %{
      description: "An environment was deleted with its data (shredded).",
      example: @environment_example
    },
    "sso.connection_changed" => %{
      description:
        "An SSO (OIDC or SAML) connection of the org was created, updated, enabled, disabled or deleted; " <>
          "`change` names which. Secrets and certificates are never included.",
      example: %{
        id: "sso_01h455vb4pex5vsknk084sn02q",
        kind: "oidc",
        change: "updated",
        enabled: true
      }
    }
  }

  @catalog %{
    "release.deployed" => %{
      description:
        "A deploy of a release to this environment was recorded (releases.deploy, `ket releases deploy`); " <>
          "the same marker crash and release-health charts show.",
      example: %{
        id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
        release_id: "rel_01h455vb4pex5vsknk084sn02q",
        version: "web@1.4.3",
        env_id: "env_01h455vb4pex5vsknk084sn02q",
        deployed_at: "2026-11-21T08:00:00.000000Z",
        url: "https://app.example.com"
      }
    },
    "flag.changed" => %{
      description:
        "A flag's state in this environment changed: `change` says what (enabled, disabled, rules, " <>
          "default, targets, …), `changes` lists the fields, `version` is the new state version.",
      example: %{
        flag_id: "flg_01h455vb4pex5vsknk084sn02q",
        flag_key: "new-checkout",
        version: 7,
        enabled: true,
        change: "rules",
        changes: ["rules"]
      }
    },
    "script.deployed" => %{
      description:
        "A script version went live in this environment (scripts.deploy, an approved deploy request, a git " <>
          "deploy or scripts.rollback with `rollback` true).",
      example: %{
        deployment_id: "dpl_01h455vb4pex5vsknk084sn02q",
        script_id: "scr_01h455vb4pex5vsknk084sn02q",
        script_version_id: "scv_01h455vb4pex5vsknk084sn02q",
        slug: "welcome",
        version: 4,
        track: "stable",
        rollout_bp: 10_000,
        rollback: false,
        reason: nil
      }
    },
    "incident.firing" => %{
      description:
        "An alert rule's incident in this environment started firing, or fired again (12 §4.2). Event alert " <>
          "rules cannot listen to incident events.",
      example: %{
        id: "inc_01h455vb4pex5vsknk084sn02q",
        rule_id: "alr_01h455vb4pex5vsknk084sn02q",
        title: "Checkout errors",
        severity: "critical",
        state: "firing",
        started_at: "2026-12-10T09:00:00.000000Z",
        firing_at: "2026-12-10T09:02:00.000000Z",
        resolved_at: nil
      }
    },
    "incident.resolved" => %{
      description: "An alert rule's incident in this environment resolved.",
      example: %{
        id: "inc_01h455vb4pex5vsknk084sn02q",
        rule_id: "alr_01h455vb4pex5vsknk084sn02q",
        title: "Checkout errors",
        severity: "critical",
        state: "resolved",
        started_at: "2026-12-10T09:00:00.000000Z",
        firing_at: "2026-12-10T09:02:00.000000Z",
        resolved_at: "2026-12-10T09:40:00.000000Z"
      }
    },
    "ai.routing_changed" => %{
      description:
        "The AI routing of this environment changed: a routing rule was created, updated, deleted or " <>
          "reordered, or a model alias's targets were set. `summary` says what in one line.",
      example: %{
        change: "rule_updated",
        id: "rtr_01h455vb4pex5vsknk084sn02q",
        name: "cheap-for-free-users",
        summary: "rule cheap-for-free-users updated"
      }
    },
    "ad_spend.sync_failed" => %{
      description:
        "A spend source's sync or backfill failed (22 §9.2): nothing of the failed window was written; " <>
          "`failures` counts failures in a row (3: status failing). At most once per source and day.",
      example: %{
        source_id: "ads_01h455vb4pex5vsknk084sn02q",
        name: "google-main",
        platform: "google_ads",
        run_id: "isr_01h455vb4pex5vsknk084sn02q",
        kind: "sync",
        failures: 1,
        status: "ok",
        error: "account 1234567890: HTTP 401: Request had invalid authentication credentials."
      }
    },
    "ad_spend.source_degraded" => %{
      description:
        "A spend source turned degraded: its pinned API version ends within 30 days (22 §9.9); `reason` says why.",
      example: %{
        source_id: "ads_01h455vb4pex5vsknk084sn02q",
        name: "google-main",
        platform: "google_ads",
        status: "degraded",
        reason: "API version v23 ends on 2027-02-01"
      }
    },
    "ad_spend.api_version_sunsetting" => %{
      description:
        "A spend source's pinned API version ends within 30 days (22 §9.9): repin it with " <>
          "ad_spend_sources.repin (to `default` unless another is chosen). Once per source and version.",
      example: %{
        source_id: "ads_01h455vb4pex5vsknk084sn02q",
        name: "google-main",
        platform: "google_ads",
        api_version: "v23",
        sunset: "2027-02-01",
        default: "v25"
      }
    },
    "ai.budget.threshold" => %{
      description:
        "An AI budget crossed one of its alert thresholds (percent of its cost or token limit) in the " <>
          "current window; once per budget, measured id (the env, a key, a user or an alias), window and threshold.",
      example: %{
        budget_id: "bdg_01h455vb4pex5vsknk084sn02q",
        name: "monthly cap",
        scope: "env",
        scope_id: nil,
        measured: %{scope: "env", id: nil},
        period: "month",
        window_start: "2026-03-01T00:00:00Z",
        window_end: "2026-04-01T00:00:00Z",
        threshold: 80,
        spent_cost_micros: 80_500_000,
        spent_tokens: 1_200_000,
        limit_cost_micros: 100_000_000,
        limit_tokens: nil,
        action: "block"
      }
    },
    "computed.updated" => %{
      description:
        "A computed value of a webhook-enabled key was set, deleted or expired early; at most one per " <>
          "(environment, key, subject) and second, carrying the latest version. `value` is left out above 16 KiB.",
      example: %{
        key: "pricing",
        user_id: nil,
        scope: "global",
        version: 7,
        etag: ~s("7"),
        deleted: false,
        value: %{"plan" => "pro"},
        updated_at: "2026-11-21T10:00:00.000000Z",
        expires_at: nil
      }
    },
    "dsr.logically_complete" => %{
      description:
        "A data subject erasure is logically complete: every store verified that none of the person's " <>
          "data is visible any more. Physical removal follows within the weekly purge (dsr.completed).",
      example: %{
        id: "dsr_01h455vb4pex5vsknk084sn02q",
        type: "erase",
        status: "logically_complete",
        subject_kind: "app_user_id",
        reference: "ZD-4411",
        region: "gdpr",
        requested_by: "key_01h455vb4pex5vsknk084sn02q",
        requested_at: "2026-11-21T10:00:00.000000Z",
        deadline_at: "2026-12-21T10:00:00.000000Z",
        logically_done_at: "2026-11-21T10:20:00.000000Z",
        completed_at: nil,
        error: nil
      }
    },
    "dsr.completed" => %{
      description:
        "A data subject request finished: erasure physically applied, export built, objection or " <>
          "restriction in force, or rectification applied. Propagate it to your own copies of the person's data.",
      example: %{
        id: "dsr_01h455vb4pex5vsknk084sn02q",
        type: "erase",
        status: "logically_complete",
        subject_kind: "app_user_id",
        reference: "ZD-4411",
        region: "gdpr",
        requested_by: "key_01h455vb4pex5vsknk084sn02q",
        requested_at: "2026-11-21T10:00:00.000000Z",
        deadline_at: "2026-12-21T10:00:00.000000Z",
        logically_done_at: "2026-11-21T10:20:00.000000Z",
        completed_at: nil,
        error: nil
      }
    },
    "dsr.failed" => %{
      description:
        "A data subject request failed: `error` says which stores could not be erased or why the subject " <>
          "could not be resolved. dsr.get shows the per-store tasks.",
      example: %{
        id: "dsr_01h455vb4pex5vsknk084sn02q",
        type: "erase",
        status: "logically_complete",
        subject_kind: "app_user_id",
        reference: "ZD-4411",
        region: "gdpr",
        requested_by: "key_01h455vb4pex5vsknk084sn02q",
        requested_at: "2026-11-21T10:00:00.000000Z",
        deadline_at: "2026-12-21T10:00:00.000000Z",
        logically_done_at: "2026-11-21T10:20:00.000000Z",
        completed_at: nil,
        error: nil
      }
    },
    "dsr.overdue" => %{
      description:
        "A data subject request (or a form submission nobody accepted yet) is still open 7 days before its " <>
          "deadline (`stage` due_soon) or at it (`stage` overdue). `id` is the `dsr_` or `dss_` id.",
      example: %{
        id: "dsr_01h455vb4pex5vsknk084sn02q",
        stage: "due_soon",
        type: "erase",
        status: "processing",
        submission_id: "dss_01h455vb4pex5vsknk084sn02q",
        jurisdiction: "gdpr",
        requested_at: "2026-11-21T10:00:00.000000Z",
        deadline_at: "2026-12-21T10:00:00.000000Z"
      }
    },
    "dsr.form_flood" => %{
      description:
        "A data request form got more submissions in an hour than its `protection.rate.form_per_hour`: it answers " <>
          "429 until the hour's count falls. At most one event per form and hour.",
      example: %{
        form_id: "dsf_01h455vb4pex5vsknk084sn02q",
        slug: "privacy",
        limit: 500,
        window: "2026-11-21T10"
      }
    },
    "dsr_submission.received" => %{
      description:
        "Someone submitted a data request form. The identity they gave is not in the event: read it with " <>
          "dsr_submissions.get (pii:read).",
      example: %{
        id: "dss_01h455vb4pex5vsknk084sn02q",
        form_id: "dsf_01h455vb4pex5vsknk084sn02q",
        status: "unverified",
        request_type: "access",
        jurisdiction: "gdpr",
        verified_via: [],
        dsr_id: nil,
        source: "page",
        reason: nil,
        deadline_at: "2026-12-21T10:00:00.000000Z",
        inserted_at: "2026-11-21T10:00:00.000000Z",
        verified_at: nil
      }
    },
    "dsr_submission.verified" => %{
      description:
        "The requester of a submission proved who they are (email link or code, user token, or your app said so).",
      example: %{
        id: "dss_01h455vb4pex5vsknk084sn02q",
        form_id: "dsf_01h455vb4pex5vsknk084sn02q",
        status: "verified",
        request_type: "access",
        jurisdiction: "gdpr",
        verified_via: ["email"],
        dsr_id: nil,
        source: "page",
        reason: nil,
        deadline_at: "2026-12-21T10:00:00.000000Z",
        inserted_at: "2026-11-21T10:00:00.000000Z",
        verified_at: "2026-11-21T10:05:00.000000Z"
      }
    },
    "dsr_submission.needs_review" => %{
      description:
        "A submission waits for a member: `reason` says why (identifiers of different people, an uploaded file, manual " <>
          "review asked by the form, nothing verified). Accept or reject it with dsr_submissions.accept / reject.",
      example: %{
        id: "dss_01h455vb4pex5vsknk084sn02q",
        form_id: "dsf_01h455vb4pex5vsknk084sn02q",
        status: "needs_review",
        request_type: "access",
        jurisdiction: "gdpr",
        verified_via: ["email"],
        dsr_id: nil,
        source: "page",
        reason: "the form asks for manual review",
        deadline_at: "2026-12-21T10:00:00.000000Z",
        inserted_at: "2026-11-21T10:00:00.000000Z",
        verified_at: "2026-11-21T10:05:00.000000Z"
      }
    },
    "crm_sync.failing" => %{
      description:
        "A CRM sync (audiences.create_sync) had 3 runs in a row whose writes all failed, or that failed as a " <>
          "whole (credentials, schema setup, cohort); `error` is the last failure. It keeps running on its schedule.",
      example: %{
        sync_id: "asy_01h455vb4pex5vsknk084sn02q",
        destination_id: "sdn_01h455vb4pex5vsknk084sn02q",
        destination: "HubSpot",
        kind: "hubspot",
        cohort_id: "coh_01h455vb4pex5vsknk084sn02q",
        status: "failing",
        failures: 3,
        error: "http 401: Authentication credentials not found"
      }
    },
    "crm_sync.recovered" => %{
      description:
        "A failing CRM sync wrote records again (or was resumed and ran without failures).",
      example: %{
        sync_id: "asy_01h455vb4pex5vsknk084sn02q",
        destination_id: "sdn_01h455vb4pex5vsknk084sn02q",
        destination: "HubSpot",
        kind: "hubspot",
        cohort_id: "coh_01h455vb4pex5vsknk084sn02q",
        status: "active",
        failures: 0,
        error: nil
      }
    },
    "dsr.export_ready" => %{
      description:
        "An access request's export is ready: `download_url` is a link to the zip valid until " <>
          "`download_expires_at` (7 days, then the export is deleted), for your backend to hand to the person.",
      example:
        Map.merge(
          %{
            id: "dsr_01h455vb4pex5vsknk084sn02q",
            type: "erase",
            status: "logically_complete",
            subject_kind: "app_user_id",
            reference: "ZD-4411",
            region: "gdpr",
            requested_by: "key_01h455vb4pex5vsknk084sn02q",
            requested_at: "2026-11-21T10:00:00.000000Z",
            deadline_at: "2026-12-21T10:00:00.000000Z",
            logically_done_at: "2026-11-21T10:20:00.000000Z",
            completed_at: nil,
            error: nil
          },
          %{
            type: "access",
            status: "complete",
            download_url: "https://ket.example.com/api/v1/objects/eyJr.c2ln",
            download_expires_at: "2026-11-28T10:00:00.000000Z"
          }
        )
    },
    "broadcast.run_planned" => %{
      description:
        "A broadcast run's recipient snapshot is written (22 §7.1): `run.counts` has the recipients per phase " <>
          "(holdout, test, remainder, all) and per variant; `run.status` is scheduled (or empty with no recipients).",
      example: %{
        broadcast_id: "jrn_01h455vb4pex5vsknk084sn02q",
        key: "december-newsletter",
        name: "December newsletter",
        run: @broadcast_run_example
      }
    },
    "broadcast.run_started" => %{
      description:
        "A broadcast run sends its first page of recipients (22 §7.2); `run.status` is sending.",
      example: %{
        broadcast_id: "jrn_01h455vb4pex5vsknk084sn02q",
        key: "december-newsletter",
        name: "December newsletter",
        run: %{@broadcast_run_example | status: "sending"}
      }
    },
    "broadcast.winner_selected" => %{
      description:
        "A test_then_winner run has its winner (22 §5.2): `run.winner`, `run.winner_reason` (auto, fallback or " <>
          "manual) and `run.decision` (metric, per-variant rates and probability to be best, exclusions). The " <>
          "remainder is sent next.",
      example: %{
        broadcast_id: "jrn_01h455vb4pex5vsknk084sn02q",
        key: "december-newsletter",
        name: "December newsletter",
        run: %{
          @broadcast_run_example
          | status: "sending",
            winner: "b",
            winner_reason: "auto",
            decision: %{
              "metric" => "click_rate",
              "reason" => "b is best with probability 0.98",
              "variants" => %{
                "a" => %{"rate" => 0.031, "prob_best" => 0.02},
                "b" => %{"rate" => 0.044, "prob_best" => 0.98}
              }
            }
        }
      }
    },
    "broadcast.run_completed" => %{
      description:
        "A broadcast run has every recipient's send queued (22 §7.2), or planned no recipients (`run.status` " <>
          "empty). Opens, clicks and goals keep arriving: broadcasts.stats reads them.",
      example: %{
        broadcast_id: "jrn_01h455vb4pex5vsknk084sn02q",
        key: "december-newsletter",
        name: "December newsletter",
        run: %{
          @broadcast_run_example
          | status: "completed",
            winner: "b",
            winner_reason: "auto",
            completed_at: "2026-12-10T13:10:00.000000Z"
        }
      }
    },
    "broadcast.run_failed" => %{
      description:
        "A broadcast run stopped: its plan or send job failed on every attempt; `run.error` says why. Recipients " <>
          "already sent keep their deliveries; queued pages not yet sent are dropped.",
      example: %{
        broadcast_id: "jrn_01h455vb4pex5vsknk084sn02q",
        key: "december-newsletter",
        name: "December newsletter",
        run: %{
          @broadcast_run_example
          | status: "failed",
            error: "recipients could not be written (timeout)"
        }
      }
    },
    "message.sent" => %{
      description:
        "A message to a user through a `webhook` channel connection (channels.connect): the rendered " <>
          "content (subject, text, html, url, data), the delivery's ids and category, and `to` for email-like " <>
          "payloads. Only the endpoint the connection names receives it, subscribed or not.",
      example: %{
        delivery_id: "dlv_01h455vb4pex5vsknk084sn02q",
        user_id: "usr_01h455vb4pex5vsknk084sn02q",
        channel: "webhook",
        category: "marketing",
        topic: "product_updates",
        subject: "New in March",
        text: "Three things shipped this month.",
        vars: %{"plan" => "pro"}
      }
    },
    "feedback.created" => %{
      description:
        "Feedback was submitted: the stored row after the feedback.submitted hook's effects, without " <>
          "the contact email and the app's user ids (feedback.get with pii:read has them). Estimates are not sent.",
      example: %{
        id: "fbk_01h455vb4pex5vsknk084sn02q",
        source: "widget",
        kind: "bug",
        status: "new",
        message: "Coupon field does nothing",
        rating: nil,
        sentiment: %{value: "negative", label: "Negative", score: 0.0},
        category: "checkout",
        tags: ["coupon"],
        url: "https://app.example.com/checkout",
        user_id: "usr_01h455vb4pex5vsknk084sn02q",
        crash_id: nil,
        has_screenshot: true,
        inserted_at: "2026-11-21T10:00:00.000000Z"
      }
    },
    "export.succeeded" => %{
      description:
        "A batch export run (`kind: batch`) or an ad-hoc export (`kind: adhoc`, with a 24 h `download_url`) " <>
          "succeeded.",
      example: %{
        kind: "batch",
        id: "exr_01h455vb4pex5vsknk084sn02q",
        destination_id: "whk_01h455vb4pex5vsknk084sn02q",
        destination_kind: "s3",
        window_start: "2026-03-01T09:00:00.000000Z",
        window_end: "2026-03-01T10:00:00.000000Z",
        status: "succeeded",
        tables: %{"events" => %{rows: 1200, files: ["exr_01h455vb4pex5vsknk084sn02q-0.parquet"]}},
        error: nil
      }
    },
    "export.failed" => %{
      description:
        "A batch export run failed after its last attempt, or an ad-hoc export failed; `error` says why.",
      example: %{
        kind: "adhoc",
        id: "exr_01h455vb4pex5vsknk084sn02r",
        format: "csv",
        status: "failed",
        rows: nil,
        bytes: nil,
        download_url: nil,
        error: "the result exceeds the export row limit"
      }
    },
    "connector.failing" => %{
      description:
        "An app-DB connector failed 5 times in a row on a node and its circuit opened; `error` is the " <>
          "last connection error. Scripts and connectors.query get `unavailable` for 30 s, then one call retries.",
      example: %{
        connector_id: "cnn_01h455vb4pex5vsknk084sn02q",
        name: "main",
        kind: "postgres",
        status: "failing",
        error: "connection refused"
      }
    },
    "git_remote.failing" => %{
      description:
        "A linked git remote failed 3 syncs in a row; `error` is the last failure (unreachable remote, " <>
          "refused credentials, a failed build). Deploys are unaffected; polling and webhooks keep retrying.",
      example: %{
        remote_id: "rmt_01h455vb4pex5vsknk084sn02q",
        url: "https://github.com/acme/app.git",
        status: "failing",
        failures: 3,
        error: "the remote refused the credentials (HTTP 401)"
      }
    },
    "git_remote.recovered" => %{
      description: "A failing linked git remote synced again.",
      example: %{
        remote_id: "rmt_01h455vb4pex5vsknk084sn02q",
        url: "https://github.com/acme/app.git",
        status: "ok",
        failures: 0,
        error: nil
      }
    },
    "connector.recovered" => %{
      description: "A failing app-DB connector answered again and its circuit closed.",
      example: %{
        connector_id: "cnn_01h455vb4pex5vsknk084sn02q",
        name: "main",
        kind: "postgres",
        status: "ok",
        error: nil
      }
    },
    "script.canary_rolled_back" => %{
      description:
        "The canary monitor rolled a script's canary back: its error rate or p99 crossed the policy " <>
          "limit against stable. `reason` says which. Stable, when one is active, serves every invocation; a canary " <>
          "without an active stable leaves the script unserved.",
      example: %{
        deployment_id: "dpl_01h455vb4pex5vsknk084sn02q",
        script_id: "scr_01h455vb4pex5vsknk084sn02q",
        script_version_id: "scv_01h455vb4pex5vsknk084sn02q",
        rollout_bp: 1_000,
        outcome: "rolled_back",
        reason: "error rate 20.0 % over 1.5 % (stable 0.5 %)"
      }
    },
    "script.canary_stepped" => %{
      description:
        "The canary monitor moved a healthy canary to its next rollout step; `rollout_bp` is the new " <>
          "share in basis points.",
      example: %{
        deployment_id: "dpl_01h455vb4pex5vsknk084sn02q",
        script_id: "scr_01h455vb4pex5vsknk084sn02q",
        script_version_id: "scv_01h455vb4pex5vsknk084sn02q",
        rollout_bp: 2_500,
        outcome: "stepped",
        reason: "healthy at 5.0 %"
      }
    },
    "script.canary_promoted" => %{
      description:
        "The canary monitor promoted a healthy canary at its last step: it is now the stable deployment.",
      example: %{
        deployment_id: "dpl_01h455vb4pex5vsknk084sn02q",
        script_id: "scr_01h455vb4pex5vsknk084sn02q",
        script_version_id: "scv_01h455vb4pex5vsknk084sn02q",
        rollout_bp: 10_000,
        outcome: "promoted",
        reason: "healthy at 25.0 %"
      }
    },
    "script.quarantined" => %{
      description:
        "A script version was quarantined after repeated watchdog kills: its active deployments in the " <>
          "environment are `quarantined` until `scripts.resume`; a canary or stable fallback serves meanwhile.",
      example: %{
        deployment_id: "dpl_01h455vb4pex5vsknk084sn02q",
        script_id: "scr_01h455vb4pex5vsknk084sn02q",
        script_version_id: "scv_01h455vb4pex5vsknk084sn02q",
        track: "stable",
        outcome: "quarantined",
        reason: "quarantined after repeated watchdog kills"
      }
    },
    "experiment.guardrail_breached" => %{
      description:
        "An experiment analysis found a guardrail metric harmed (one-sided test at guardrail_alpha, " <>
          "sequential when the experiment is). Sent when a metric x variant pair is newly breached in the " <>
          "current window (`new`; `breached` lists all); `stopped` is true when stop_on_guardrail stopped it.",
      example: %{
        experiment_id: "exp_01h455vb4pex5vsknk084sn02q",
        key: "checkout-v2",
        flag_key: "new-checkout",
        srm: %{p: 0.41, ok: true},
        breached: [%{metric: "met_01h455vb4pex5vsknk084sn02q", key: "errors", variant: "on"}],
        new: [%{metric: "met_01h455vb4pex5vsknk084sn02q", key: "errors", variant: "on"}],
        stopped: true
      }
    },
    "experiment.started" => %{
      description:
        "An experiment started (or restarted, `restart` true: its analysis window starts over).",
      example: %{
        experiment_id: "exp_01h455vb4pex5vsknk084sn02q",
        key: "checkout-v2",
        flag_key: "new-checkout",
        status: "running",
        started_at: "2026-03-01T10:00:00.000Z",
        restart: false
      }
    },
    "experiment.stopped" => %{
      description:
        "An experiment stopped: `reason` `manual` (experiments.stop) or `guardrail` (a breach " <>
          "with stop_on_guardrail; `breached` lists the harmed metrics and variants).",
      example: %{
        experiment_id: "exp_01h455vb4pex5vsknk084sn02q",
        key: "checkout-v2",
        flag_key: "new-checkout",
        status: "stopped",
        reason: "manual",
        stopped_at: "2026-03-15T10:00:00.000Z"
      }
    },
    "experiment.concluded" => %{
      description:
        "An experiment was concluded: `decision` holds the shipped variant, who, when and the comment.",
      example: %{
        experiment_id: "exp_01h455vb4pex5vsknk084sn02q",
        key: "checkout-v2",
        flag_key: "new-checkout",
        status: "concluded",
        decision: %{
          ship: "on",
          by: "mem_01h455vb4pex5vsknk084sn02q",
          at: "2026-03-15T10:00:00Z",
          comment: nil
        }
      }
    },
    "experiment.srm_mismatch" => %{
      description:
        "An experiment analysis found a sample ratio mismatch (chi-squared of exposed units against " <>
          "the split weights below srm_alpha): its results are untrustworthy until the cause is fixed.",
      example: %{
        experiment_id: "exp_01h455vb4pex5vsknk084sn02q",
        key: "checkout-v2",
        flag_key: "new-checkout",
        srm: %{p: 0.0002, ok: false}
      }
    },
    "policy.halted" => %{
      description:
        "A behavior policy halted: its guardrails found harm in the policy arm of its experiment " <>
          "(`reason` srm, guardrail or primary_metric, with the breached metrics) or a member halted it " <>
          "(`manual`). Every user of its flags' policy rules gets the fallback until policies.resume.",
      example: %{
        policy_id: "pol_01h455vb4pex5vsknk084sn02q",
        key: "checkout",
        previous_status: "active",
        reason: "primary_metric",
        halt_reason: %{
          reason: "primary_metric",
          breached: [%{metric: "met_01h455vb4pex5vsknk084sn02q", key: "purchase"}],
          experiment_id: "exp_01h455vb4pex5vsknk084sn02q",
          at: "2026-03-09T10:17:00Z"
        },
        experiment_id: "exp_01h455vb4pex5vsknk084sn02q"
      }
    },
    "flag.rollout_halted" => %{
      description:
        "A guarded rollout plan found a regression (the sequential test on treatment vs fall-through " <>
          "control, or an absolute cap) and halted: `pause` stops advancing, `rollback` also set the rule's " <>
          "rollout to 0. `guards` carries the evidence of each breached guard. Resume is manual.",
      example: %{
        plan_id: "frp_01h455vb4pex5vsknk084sn02q",
        flag_key: "new-checkout",
        rule_id: "r2",
        action: "rollback",
        rollout: 0,
        guards: [
          %{
            metric: "$crash_rate",
            breached: true,
            reason: "relative_increase",
            treatment: %{n: 1200, mean: 0.031},
            control: %{n: 10_800, mean: 0.012},
            lift: 1.58,
            bound: 0.92
          }
        ]
      }
    },
    "flag.scheduled_change_failed" => %{
      description:
        "A scheduled flag change could not apply at its time (re-validated against the current state, " <>
          "e.g. a rule or variant it names is gone, or the flag was archived); it is `failed` and nothing changed.",
      example: %{
        scheduled_change_id: "fsc_01h455vb4pex5vsknk084sn02q",
        flag_key: "new-checkout",
        run_at: "2026-12-01T09:00:00.000000Z",
        patch: %{"enabled" => true},
        error: "flag new-checkout is archived"
      }
    },
    "approval.requested" => %{
      description:
        "A change in a protected environment waits for a second member (`require_approval`): `op` and " <>
          "`subject` say what, `url` where to decide it (approval_requests.approve / reject).",
      example: %{
        approval_request_id: "apr_01h455vb4pex5vsknk084sn02q",
        op: "flags.update",
        subject: "new-checkout",
        requested_by: "mem_01h455vb4pex5vsknk084sn02q",
        comment: "ramp the new checkout",
        expires_at: "2026-12-15T09:00:00.000000Z"
      }
    },
    "approval.decided" => %{
      description:
        "An approval request was decided: `applied` (approved and run), `failed` (approved but the change no " <>
          "longer applies), `rejected` (or withdrawn by its requester) or `expired`.",
      example: %{
        approval_request_id: "apr_01h455vb4pex5vsknk084sn02q",
        op: "flags.update",
        subject: "new-checkout",
        status: "applied",
        decided_by: "mem_01h455vb4pex5vsknk084sn02r",
        reason: nil
      }
    },
    "flag.stale" => %{
      description:
        "The daily flag lifecycle check found a temporary flag newly stale: launched (one variant served " <>
          "for 14 days, no change), inactive (no evaluation or exposure for 30 days), expired or its code " <>
          "references gone. Sent once per flag until it stops being stale. Goes to the project's production env.",
      example: %{
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        flag_id: "flg_01h455vb4pex5vsknk084sn02q",
        key: "old-banner",
        status: "stale",
        owner_member_id: "mem_01h455vb4pex5vsknk084sn02q",
        launched: true,
        inactive: false,
        expired: false,
        refs_removed: false,
        dominant_variant: "on",
        code_refs: 0,
        safe_to_archive: true
      }
    },
    "flag.code_refs_removed" => %{
      description:
        "The last code reference of a live flag disappeared from the uploads of `ket flags scan` " <>
          "(flags.upload_code_refs); sent by the next lifecycle check, once per removal.",
      example: %{
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        flag_id: "flg_01h455vb4pex5vsknk084sn02q",
        key: "old-banner",
        owner_member_id: nil,
        refs_removed_at: "2026-11-21T10:00:00.000000Z"
      }
    },
    "flag.archive_ended" => %{
      description:
        "An archived flag's 30 days of serving its frozen state ended: it left every SDK payload, so " <>
          "callers now get their own default (FLAG_NOT_FOUND). flags.restore still brings it back.",
      example: %{
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        flag_id: "flg_01h455vb4pex5vsknk084sn02q",
        key: "old-banner",
        archived_at: "2026-10-21T10:00:00.000000Z"
      }
    },
    "flag.stale_digest" => %{
      description:
        "Weekly digest (Mondays) of a project's stale flags grouped by owner; `owners` lists each " <>
          "owner (null = no owner) with their stale flags. Not sent when the project has none.",
      example: %{
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        count: 1,
        owners: [
          %{
            owner_member_id: "mem_01h455vb4pex5vsknk084sn02q",
            flags: [
              %{
                key: "old-banner",
                status: "stale",
                stale_since: "2026-11-01T03:15:00.000000Z",
                code_refs: 0
              }
            ]
          }
        ]
      }
    },
    "flags.rules_changed" => %{
      description:
        "The flag rules of an environment changed (at most one per environment and second, carrying the " <>
          "newest rules): `payload` is the SDK rule payload `GET /f/v1/rules` serves, `etag` its ETag, so an edge " <>
          "deployment can store it in its KV (`@ket/js/edge` handleRulesWebhook). Above 256 KiB `payload` is null " <>
          "and `payload_omitted` true: fetch /f/v1/rules.",
      example: %{
        env_id: "env_01h455vb4pex5vsknk084sn02q",
        version: 42,
        etag: ~s("3q2-7w"),
        payload: %{
          "v" => 1,
          "env" => "env_01h455vb4pex5vsknk084sn02q",
          "version" => 42,
          "generatedAt" => 1_795_132_800_000,
          "flags" => [],
          "sets" => %{},
          "regex" => %{},
          "segments" => %{}
        },
        payload_omitted: false
      }
    },
    "railway.deploy_changed" => %{
      description:
        "A deployment of a tracked Railway service changed status (27 §16 idea 1, #573), from the project's " <>
          "Railway webhook or the poller's fallback: once per deployment and status. `env_id` is the Ket env the " <>
          "service maps to; `id` is the service id (the subject of alert incidents); `previous_status` is null when " <>
          "Ket had not seen the deployment before.",
      example: %{
        id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
        integration_id: "int_01h455vb4pex5vsknk084sn02q",
        service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
        service: "api",
        deployment_id: "3f2a1c9e-0b1d-4e7f-a8c9-0d1e2f3a4b5c",
        status: "SUCCESS",
        previous_status: "DEPLOYING",
        commit_sha: "3f2a1c94d0e1b2a3c4d5e6f708192a3b4c5d6e7f",
        commit_message: "Fix checkout totals",
        branch: "main",
        url: "https://api-production.up.railway.app",
        at: "2026-12-10T09:00:00Z",
        source: "webhook"
      }
    },
    "railway.deploy_failed" => %{
      description:
        "A deployment of a tracked Railway service failed or crashed (status FAILED or CRASHED): the " <>
          "railway.deploy_failed alert metric fires on it; railway.deploy_succeeded resolves the incident. The " <>
          "object is railway.deploy_changed's.",
      example: %{
        id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
        integration_id: "int_01h455vb4pex5vsknk084sn02q",
        service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
        service: "api",
        deployment_id: "3f2a1c9e-0b1d-4e7f-a8c9-0d1e2f3a4b5c",
        status: "FAILED",
        previous_status: "BUILDING",
        commit_sha: nil,
        commit_message: nil,
        branch: nil,
        url: nil,
        at: "2026-12-10T09:00:00Z",
        source: "poll"
      }
    },
    "railway.deploy_succeeded" => %{
      description:
        "A deployment of a tracked Railway service reached SUCCESS; it resolves railway.deploy_failed incidents. " <>
          "The object is railway.deploy_changed's.",
      example: %{
        id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
        integration_id: "int_01h455vb4pex5vsknk084sn02q",
        service_id: "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6",
        service: "api",
        deployment_id: "3f2a1c9e-0b1d-4e7f-a8c9-0d1e2f3a4b5c",
        status: "SUCCESS",
        previous_status: "DEPLOYING",
        commit_sha: nil,
        commit_message: nil,
        branch: nil,
        url: nil,
        at: "2026-12-10T09:00:00Z",
        source: "webhook"
      }
    },
    "webhook.test" => %{
      description:
        "Sent by webhooks.test only; every endpoint receives it regardless of its events.",
      example: %{endpoint_id: "whk_01h455vb4pex5vsknk084sn02q"}
    }
  }

  @doc "Event types an endpoint can subscribe to: environment types, plus the org types for an org-level endpoint."
  @spec event_types() :: [String.t()]
  def event_types, do: @event_types ++ @org_event_types

  @spec event_types(String.t() | nil) :: [String.t()]
  def event_types(nil), do: event_types()
  def event_types(_env_id), do: @event_types

  @doc """
  Every event type with its scope (`environment` or `org`), description and an example `data.object`
  (`webhook.test` included). `subscribable` is for an endpoint of `env_id` (nil: an org-level endpoint).
  """
  @spec event_type_catalog(String.t() | nil) :: [map()]
  def event_type_catalog(env_id \\ nil) do
    allowed = event_types(env_id)

    for {type, c} <- Enum.sort(Map.merge(@catalog, @org_catalog)),
        do: %{
          type: type,
          scope: if(type in @org_event_types, do: "org", else: "environment"),
          subscribable: type in allowed,
          description:
            Ket.Docs.strip_plan_refs(
              if(type in @unsent_org_events,
                do: "Not sent yet (no Op emits it in this version). " <> c.description,
                else: c.description
              )
            ),
          example: c.example
        }
  end

  @doc "`docs/reference/webhook-events.md`, written by `mix ket.gen.webhooks` from `event_type_catalog/1`."
  @spec reference_md() :: String.t()
  def reference_md do
    catalog = event_type_catalog()
    {org, env} = Enum.split_with(catalog, &(&1.scope == "org"))
    retries = Enum.map_join(Deliver.schedule(), ", ", &"+#{duration(&1)}")

    """
    # Webhook event reference

    Generated by `mix ket.gen.webhooks` from `Ket.Webhooks`. Do not edit by hand; the same
    catalog is returned by the `webhooks.event_types` Op.

    Every delivery is `POST <url>` with `content-type: application/json`, `user-agent: Ket-Webhooks/1` and the
    [Standard Webhooks](https://github.com/standard-webhooks/standard-webhooks) headers:

    - `webhook-id`: the `wdl_` delivery id, the same on every retry (dedupe on it)
    - `webhook-timestamp`: unix seconds of the attempt
    - `webhook-signature`: `v1,<base64 HMAC-SHA256(key, "<webhook-id>.<webhook-timestamp>.<body>")>`, where `key`
      is the base64-decoded part of the endpoint's `whsec_` secret. For 24 h after `webhooks.rotate_secret` the
      header lists two space-separated signatures (new secret, old secret); accept the request when one matches.

    Off-the-shelf Standard Webhooks verifiers (and every Ket server SDK's `webhooks.verify`) check these headers.
    Reject timestamps more than 5 minutes from your clock.

    A delivery succeeds on a 2xx within 10 s. Retries: #{retries}, then the delivery is `failed`. An endpoint failing
    for 5 consecutive days is disabled; `webhooks.update {enabled: true}` re-arms it. `webhooks.redeliver` sends a
    stored delivery again (same body and `webhook-id`).

    Body envelope:

    ```json
    #{md_json(envelope_example())}
    ```

    On org events `project_id` and `env_id` are `null`. Ordering is not guaranteed: use `created_at`.

    ## Environment events

    Received by the endpoints of the environment (`webhooks.create {env_id, ...}`) and by the org's org-level
    endpoints.

    #{md_table(env)}

    ## Org events

    Received by org-level endpoints only (`webhooks.create {org_id, ...}` without `env_id`, managed in
    `/:org/settings/webhooks`).

    #{md_table(org)}

    ## Examples (`data.object`)

    #{Enum.map_join(catalog, "\n\n", &md_example/1)}
    """
  end

  @doc """
  `docs/reference/data/webhook-events.json` (30 §5.2, written by `mix ket.gen.webhooks`): `event_type_catalog/1`
  with a payload schema per event inferred from its example (types, nesting, `date-time` strings, nulls), the
  envelope, the signature headers and the retry schedule in seconds.
  """
  @spec reference_json() :: String.t()
  def reference_json do
    events =
      for e <- event_type_catalog(),
          do:
            e
            |> Map.take([:type, :scope, :subscribable, :description, :example])
            |> Map.put(:schema, schema_of(e.example))

    md_json(%{
      envelope: %{example: envelope_example(), schema: schema_of(envelope_example())},
      headers: ~w(webhook-id webhook-timestamp webhook-signature),
      retries_s: Deliver.schedule(),
      events: events
    }) <> "\n"
  end

  defp schema_of(%{} = m) when not is_struct(m),
    do: %{type: "object", properties: Map.new(m, fn {k, v} -> {to_string(k), schema_of(v)} end)}

  defp schema_of([v | _]), do: %{type: "array", items: schema_of(v)}
  defp schema_of([]), do: %{type: "array"}
  defp schema_of(nil), do: %{type: "null"}
  defp schema_of(b) when is_boolean(b), do: %{type: "boolean"}
  defp schema_of(i) when is_integer(i), do: %{type: "integer"}
  defp schema_of(f) when is_float(f), do: %{type: "number"}

  defp schema_of(s) when is_binary(s) do
    if s =~ ~r/^\d{4}-\d\d-\d\dT\d\d:\d\d/,
      do: %{type: "string", format: "date-time"},
      else: %{type: "string"}
  end

  defp schema_of(_other), do: %{type: "string"}

  defp envelope_example,
    do: %{
      id: "wdl_01h455vb4pex5vsknk084sn02q",
      type: "environment.created",
      api_version: "v1",
      created_at: "2026-11-20T10:00:00.000Z",
      org_id: "org_01h455vb4pex5vsknk084sn02q",
      project_id: nil,
      env_id: nil,
      actor: %{kind: "member", id: "mem_01h455vb4pex5vsknk084sn02q"},
      data: %{object: @environment_example}
    }

  defp md_table(rows) do
    lines =
      Enum.map_join(rows, "\n", fn r ->
        sub = if r.subscribable, do: "yes", else: "no"
        "| `#{r.type}` | #{sub} | #{String.replace(r.description, "|", "\\|")} |"
      end)

    "| Type | Subscribable | Description |\n|---|---|---|\n" <> lines
  end

  defp md_example(r) do
    json = md_json(r.example)
    "### `#{r.type}`\n\n```json\n#{json}\n```"
  end

  # keys sorted: map order is not stable across VM runs, the generated file must be
  defp md_json(term), do: term |> sorted() |> Jason.encode!(pretty: true)

  defp sorted(%{} = m) when not is_struct(m),
    do:
      m
      |> Enum.sort_by(&to_string(elem(&1, 0)))
      |> Enum.map(fn {k, v} -> {k, sorted(v)} end)
      |> Jason.OrderedObject.new()

  defp sorted(l) when is_list(l), do: Enum.map(l, &sorted/1)
  defp sorted(v), do: v

  defp duration(s) when s < 60, do: "#{s} s"
  defp duration(s) when s < 3600, do: "#{div(s, 60)} m"
  defp duration(s), do: "#{div(s, 3600)} h"

  @doc "Oban queues and crontab run by `Ket.Jobs` on `jobs` nodes."
  def jobs, do: [queues: [webhooks: 20], crontab: [Maintenance.cron()]]

  @type target :: %{org_id: String.t(), env_id: String.t() | nil}

  # --- endpoints -------------------------------------------------------------------------------------------------

  @doc "Creates an endpoint of `target`. `attrs.secret` (optional) must be `whsec_<base64 of 24..64 bytes>`."
  @spec create_endpoint(target(), map()) :: {:ok, Endpoint.t()} | {:error, Error.t()}
  def create_endpoint(target, attrs) do
    with {:ok, secret} <- secret(attrs[:secret]) do
      %Endpoint{org_id: target.org_id, env_id: target.env_id, secret: secret}
      |> Endpoint.changeset(attrs)
      |> Repo.insert()
      |> changeset_result()
    end
  end

  @spec list_endpoints(target()) :: [Endpoint.t()]
  def list_endpoints(target),
    do: Repo.all(from e in owned(target), order_by: [e.inserted_at, e.id])

  @doc "One page of `list_endpoints/1` (`Ket.Repo.Page`): `opts` `limit`, `after`."
  @spec page_endpoints(target(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page_endpoints(target, opts),
    do: Repo.Page.query(owned(target), [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])

  @doc """
  An endpoint's delivery health over the last 24 h: counts per status, the success rate of finished deliveries
  (nil without any), the last success and failure times, and the failure streak start (`failing_since`, the
  auto-disable clock).
  """
  @spec health(Endpoint.t()) :: map()
  def health(%Endpoint{} = e) do
    since = DateTime.add(DateTime.utc_now(), -86_400)

    counts =
      Repo.all(
        from d in Delivery,
          where: d.endpoint_id == ^e.id and d.inserted_at >= ^since,
          group_by: d.status,
          select: {d.status, count(d.id)}
      )
      |> Map.new()

    ok = Map.get(counts, :succeeded, 0)
    failed = Map.get(counts, :failed, 0)

    %{
      last_24h: %{succeeded: ok, failed: failed, pending: Map.get(counts, :pending, 0)},
      success_rate: if(ok + failed > 0, do: Float.round(ok / (ok + failed), 4)),
      last_success_at: last_attempt(e, :succeeded),
      last_failure_at: last_attempt(e, :failed),
      failing_since: e.failing_since
    }
  end

  defp last_attempt(e, status),
    do:
      Repo.one(
        from d in Delivery,
          where: d.endpoint_id == ^e.id and d.status == ^status,
          order_by: [desc: d.last_attempt_at],
          limit: 1,
          select: d.last_attempt_at
      )

  @doc """
  Sends delivery `delivery_id` of endpoint `id` again: back to `pending` with its attempts reset and a new Deliver
  job (the body and `webhook-id` are the stored ones, the timestamp and signature new); a still queued or retrying
  job of the delivery is cancelled first, so only one attempt series runs. A disabled or deleted endpoint is
  `conflict`.
  """
  @spec redeliver(target(), String.t(), String.t()) :: {:ok, Delivery.t()} | {:error, Error.t()}
  def redeliver(target, id, delivery_id) do
    with {:ok, e} <- get_endpoint(target, id),
         :ok <-
           if(e.enabled,
             do: :ok,
             else: {:error, Error.new(:conflict, "the endpoint is disabled")}
           ),
         %Delivery{} = d <- delivery(e, delivery_id) do
      {:ok, _} = Oban.cancel_all_jobs(live_jobs(d.id))

      d =
        d
        |> Ecto.Changeset.change(
          status: :pending,
          attempts: 0,
          error: nil,
          response_status: nil,
          response_body: nil
        )
        |> Repo.update!()

      {:ok, _} = Oban.insert(Deliver.new(%{delivery_id: d.id}))
      {:ok, d}
    else
      nil -> {:error, Error.new(:not_found, "webhook delivery not found")}
      error -> error
    end
  end

  defp delivery(e, delivery_id) do
    case Ecto.Type.cast(Delivery.__schema__(:type, :id), delivery_id) do
      {:ok, did} when is_binary(did) ->
        Repo.one(from d in Delivery, where: d.id == ^did and d.endpoint_id == ^e.id)

      _ ->
        nil
    end
  end

  @doc """
  What a delivery of `type` to endpoint `id` would look like, without sending: the body (the 08 §3.3 envelope with
  the type's example object, or `object` when given) and the request headers. Only the type's example is signed
  with the endpoint's secret, and only with `endpoint_key: true`; anything else (a caller's `object`) is signed with
  a throwaway secret returned as `secret`, so preview is never a signing oracle for arbitrary bodies.
  """
  @spec preview(target(), String.t(), String.t(), map() | nil, keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def preview(target, id, type, object \\ nil, opts \\ []) do
    with {:ok, e} <- get_endpoint(target, id),
         {:ok, c} <- catalog_entry(type) do
      endpoint_key? = opts[:endpoint_key] == true and is_nil(object)
      key = if endpoint_key?, do: e.secret, else: generate_secret()
      did = Ket.ID.generate("wdl")
      ts = System.os_time(:second)

      envelope =
        envelope(type, DateTime.utc_now(), ids(e), %{kind: "system", id: "preview"}, %{
          object: object || c.example
        })

      body = Jason.encode!(Map.put(envelope, :id, did))

      {:ok,
       %{
         url: e.url,
         method: "POST",
         headers: %{
           "content-type" => "application/json",
           "user-agent" => "Ket-Webhooks/1",
           "webhook-id" => did,
           "webhook-timestamp" => Integer.to_string(ts),
           "webhook-signature" => sign(key, did, ts, body)
         },
         body: body,
         subscribed: type in e.events or type == "webhook.test",
         signed_with: if(endpoint_key?, do: "endpoint", else: "throwaway")
       }
       |> then(&if(endpoint_key?, do: &1, else: Map.put(&1, :secret, key)))}
    end
  end

  defp catalog_entry(type) do
    case Map.fetch(Map.merge(@catalog, @org_catalog), type) do
      {:ok, c} ->
        {:ok, c}

      :error ->
        {:error,
         Error.new(:invalid_input, "unknown event type #{type}", %{reason: "unknown_type"})}
    end
  end

  @spec get_endpoint(target(), String.t()) :: {:ok, Endpoint.t()} | {:error, Error.t()}
  def get_endpoint(target, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Endpoint.__schema__(:type, :id), id),
         %Endpoint{} = e <- Repo.one(from e in owned(target), where: e.id == ^id) do
      {:ok, e}
    else
      _ -> {:error, Error.new(:not_found, "webhook endpoint not found")}
    end
  end

  @spec update_endpoint(target(), String.t(), map()) :: {:ok, Endpoint.t()} | {:error, Error.t()}
  def update_endpoint(target, id, attrs) do
    with {:ok, e} <- get_endpoint(target, id),
         do: e |> Endpoint.changeset(attrs) |> Repo.update() |> changeset_result()
  end

  @doc "Soft-deletes the endpoint; its pending deliveries stop."
  @spec delete_endpoint(target(), String.t()) :: {:ok, Endpoint.t()} | {:error, Error.t()}
  def delete_endpoint(target, id) do
    with {:ok, e} <- get_endpoint(target, id) do
      e
      |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
      |> Repo.update()
      |> changeset_result()
    end
  end

  defp owned(%{org_id: org_id, env_id: nil}),
    do:
      from(e in Endpoint,
        where: e.org_id == ^org_id and is_nil(e.env_id) and is_nil(e.deleted_at)
      )

  defp owned(%{org_id: org_id, env_id: env_id}),
    do:
      from(e in Endpoint,
        where: e.org_id == ^org_id and e.env_id == ^env_id and is_nil(e.deleted_at)
      )

  defp changeset_result({:ok, _} = ok), do: ok
  defp changeset_result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  @doc "A new `whsec_` secret (32 random bytes)."
  @spec generate_secret() :: String.t()
  def generate_secret, do: "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

  defp secret(nil), do: {:ok, generate_secret()}

  defp secret("whsec_" <> b64 = secret) do
    case Base.decode64(b64) do
      {:ok, key} when byte_size(key) in 24..64 -> {:ok, secret}
      _ -> bad_secret()
    end
  end

  defp secret(_), do: bad_secret()

  defp bad_secret,
    do:
      {:error,
       Error.new(:invalid_input, "secret must be whsec_<base64 of 24..64 bytes>", %{
         reason: "invalid_secret"
       })}

  @doc """
  The `webhook-signature` header of a request from endpoint `e`: signed with its secret and, for 24 h after a
  rotation, also with the previous one (space-separated, 08 §3.3), so receivers can switch secrets without a gap.
  """
  @spec signatures(Endpoint.t(), String.t(), integer(), binary(), DateTime.t()) :: String.t()
  def signatures(%Endpoint{} = e, id, timestamp, body, now \\ DateTime.utc_now()) do
    current = sign(e.secret, id, timestamp, body)

    if e.previous_secret && e.previous_expires_at &&
         DateTime.compare(e.previous_expires_at, now) == :gt,
       do: current <> " " <> sign(e.previous_secret, id, timestamp, body),
       else: current
  end

  @doc """
  Rotates endpoint `id`'s signing secret to `secret` (a new `whsec_` one when nil). Deliveries carry signatures
  of the new and the previous secret for 24 h, then of the new one only. Only one previous secret is kept: a
  second rotation within 24 h stops the oldest secret signing at once.
  """
  @spec rotate_secret(target(), String.t(), String.t() | nil) ::
          {:ok, Endpoint.t()} | {:error, Error.t()}
  def rotate_secret(target, id, secret \\ nil) do
    with {:ok, e} <- get_endpoint(target, id),
         {:ok, new} <- secret(secret),
         do: swap_secret(e, new)
  end

  @doc false
  # compare-and-swap on the secret `e` was read with: of two concurrent rotations one wins, the other gets a conflict
  @spec swap_secret(Endpoint.t(), String.t()) :: {:ok, Endpoint.t()} | {:error, Error.t()}
  def swap_secret(%Endpoint{} = e, new) do
    now = DateTime.utc_now()

    changes = [
      secret: new,
      previous_secret: e.secret,
      previous_expires_at: DateTime.add(now, @rotation_s),
      updated_at: now
    ]

    case Repo.update_all(from(x in Endpoint, where: x.id == ^e.id and x.secret == ^e.secret),
           set: changes
         ) do
      {1, _} -> {:ok, struct(e, changes)}
      {0, _} -> {:error, Error.new(:conflict, "the secret was rotated concurrently; retry")}
    end
  end

  @doc "The `webhook-signature` value for a delivery (Standard Webhooks `v1`)."
  @spec sign(String.t(), String.t(), integer(), binary()) :: String.t()
  def sign("whsec_" <> b64, id, timestamp, body) do
    mac = :crypto.mac(:hmac, :sha256, Base.decode64!(b64), "#{id}.#{timestamp}.#{body}")
    "v1," <> Base.encode64(mac)
  end

  # --- events and deliveries -------------------------------------------------------------------------------------

  @doc """
  Queues event `type` of environment `env_id` with `data.object` = `object`. Call it inside the transaction of the
  change, so the job commits or rolls back with it. `coalesce: key` sends at most one event per key and second,
  carrying the latest `object` (02 §11.3). `dedupe: key` sends at most one event per key while its job is kept
  (alerts several nodes may raise, 04 §10.2).
  """
  @spec enqueue(String.t(), String.t(), Actor.t(), map(), keyword()) :: :ok
  def enqueue(type, env_id, %Actor{} = actor, object, opts \\ []) when type in @event_types do
    args = %{
      type: type,
      env_id: env_id,
      actor: actor_map(actor),
      object: object,
      event_id: Ecto.UUID.generate(),
      created_at: DateTime.utc_now(),
      coalesce: opts[:coalesce],
      # the request whose change this is: its deliveries point back at its trace (13 §15.5)
      request_id: Ket.Trace.request_id()
    }

    args = if opts[:dedupe], do: Map.put(args, :dedupe, opts[:dedupe]), else: args

    job =
      cond do
        opts[:dedupe] ->
          Dispatch.new(args, unique: [period: :infinity, keys: [:dedupe]])

        opts[:coalesce] ->
          Dispatch.new(args,
            schedule_in: 1,
            unique: [period: :infinity, keys: [:coalesce], states: :scheduled],
            replace: [scheduled: [:args]]
          )

        true ->
          Dispatch.new(args)
      end

    # like `enqueue_org/5`: only a bare test or boot without an Oban instance has nobody to dispatch to
    if Oban.whereis(Oban) do
      {:ok, job} = Oban.insert(job)

      # 13 §15.5 `job`: the dispatch job this request enqueued (a coalesced or deduped insert names the kept one)
      if is_integer(job.id), do: Ket.Trace.link("job", Integer.to_string(job.id))
    end

    :ok
  end

  @doc """
  Queues org event `type` (OD-84: `member.*`, `project.*`, `environment.*`, `sso.connection_changed`) of `org_id`
  with `data.object` = `object` (and `data.changes` = `opts[:changes]` when given); only org-level endpoints
  receive it. Call it inside the transaction of the change, like `enqueue/5`.
  """
  @spec enqueue_org(String.t(), String.t(), Actor.t(), map(), keyword()) :: :ok
  def enqueue_org(type, org_id, %Actor{} = actor, object, opts \\ [])
      when type in @org_event_types do
    args = %{
      type: type,
      org_id: org_id,
      actor: actor_map(actor),
      object: object,
      changes: opts[:changes],
      event_id: Ecto.UUID.generate(),
      created_at: DateTime.utc_now()
    }

    # every node runs an Oban instance; only a bare test or boot without one has nobody to dispatch to
    if Oban.whereis(Oban), do: {:ok, _} = Oban.insert(Dispatch.new(args))
    :ok
  end

  @doc false
  # the live, enabled endpoints that receive `type` from environment `env_id` of `org_id`; org events
  # (`env_id` nil) reach org-level endpoints only
  def subscribed(org_id, nil, type) do
    from(e in Endpoint,
      where: e.org_id == ^org_id and e.enabled and is_nil(e.deleted_at) and is_nil(e.env_id)
    )
    |> Repo.all()
    |> Enum.filter(&(type in &1.events))
  end

  def subscribed(org_id, env_id, type) do
    from(e in Endpoint,
      where:
        e.org_id == ^org_id and e.enabled and is_nil(e.deleted_at) and
          (e.env_id == ^env_id or is_nil(e.env_id))
    )
    |> Repo.all()
    |> Enum.filter(&(type in &1.events))
  end

  @doc false
  # one delivery row and its Deliver job; nothing when this event already has a delivery to the endpoint
  def create_delivery(%Endpoint{} = e, event_id, type, envelope, request_id \\ nil) do
    id = Ket.ID.generate("wdl")
    now = DateTime.utc_now()
    request_id = request_id || Ket.Trace.request_id()

    row = %{
      id: id,
      endpoint_id: e.id,
      event_id: event_id,
      type: type,
      body: Jason.encode!(Map.put(envelope, :id, id)),
      status: :pending,
      attempts: 0,
      request_id: request_id,
      inserted_at: now,
      updated_at: now
    }

    case Repo.insert_all(Delivery, [row],
           on_conflict: :nothing,
           conflict_target: [:endpoint_id, :event_id]
         ) do
      {1, _} ->
        {:ok, _} = Oban.insert(Deliver.new(%{delivery_id: id}))

        # 13 §15.5 `webhook_delivery`: a delivery made while a request runs (a test send, a redelivery)
        Ket.Trace.link("webhook_delivery", id, parent: e.id)
        {:ok, id}

      {0, _} ->
        {:ok, nil}
    end
  end

  @doc false
  # the incomplete Deliver jobs of delivery `id` (args JSON per dialect: jsonb on Postgres, text on SQLite)
  def live_jobs(id) do
    q =
      from j in Oban.Job,
        where:
          j.worker == "Ket.Webhooks.Deliver" and
            j.state in ["available", "scheduled", "executing", "retryable"]

    if Repo.dialect() == :postgres,
      do: from(j in q, where: fragment("?->>'delivery_id'", j.args) == ^id),
      else: from(j in q, where: fragment("json_extract(?, '$.delivery_id')", j.args) == ^id)
  end

  @doc false
  # the delivery row, and its job unless one is already queued for it (any age: a job's inserted_at is its first)
  def requeue(%Delivery{} = d) do
    {:ok, _} =
      Oban.insert(
        Deliver.new(%{delivery_id: d.id},
          unique: [
            keys: [:delivery_id],
            period: :infinity,
            states: [:available, :scheduled, :executing, :retryable]
          ]
        )
      )

    :ok
  end

  @doc "Queues a `webhook.test` delivery to the endpoint, sent like any other delivery."
  @spec send_test(target(), String.t(), Actor.t()) :: {:ok, Delivery.t()} | {:error, Error.t()}
  def send_test(target, id, %Actor{} = actor) do
    with {:ok, e} <- get_endpoint(target, id) do
      data = %{object: %{endpoint_id: e.id}}
      envelope = envelope("webhook.test", DateTime.utc_now(), ids(e), actor_map(actor), data)
      {:ok, did} = create_delivery(e, Ecto.UUID.generate(), "webhook.test", envelope)
      {:ok, Repo.get!(Delivery, did)}
    end
  end

  defp ids(%Endpoint{org_id: org_id, env_id: nil}),
    do: %{org_id: org_id, project_id: nil, env_id: nil}

  defp ids(%Endpoint{org_id: org_id, env_id: env_id}) do
    env = Ket.Tenancy.get_environment(env_id)
    %{org_id: org_id, project_id: env && env.project_id, env_id: env_id}
  end

  defp actor_map(actor), do: %{kind: to_string(actor.kind), id: actor.id}

  @doc false
  # the 08 §3.3 body envelope without `id` (that is per delivery)
  def envelope(type, created_at, ids, actor, data),
    do:
      Map.merge(ids, %{
        type: type,
        api_version: "v1",
        created_at: created_at,
        actor: actor,
        data: data
      })

  @doc "A page of an endpoint's deliveries, newest first (`Ket.Repo.Page`): `opts` `limit`, `after`."
  @spec list_deliveries(target(), String.t(), keyword()) ::
          {:ok, Repo.Page.page()} | {:error, Error.t()}
  def list_deliveries(target, endpoint_id, opts \\ []) do
    with {:ok, e} <- get_endpoint(target, endpoint_id) do
      Repo.Page.query(
        from(d in Delivery, where: d.endpoint_id == ^e.id),
        [desc: :inserted_at, desc: :id],
        opts[:limit],
        opts[:after]
      )
    end
  end

  # --- incoming endpoints ----------------------------------------------------------------------------------------

  # shortcut: bodies above this are refused (413) until Ket.Storage exists; then they go there by reference (03 §10.1)
  @inline_body 49_152

  @doc """
  Creates an incoming endpoint of environment `target.env_id`: `name` (the `webhooks.receive:<name>` key), `scheme`
  and `secret` (`standard_webhooks`: `whsec_<base64 of 24..64 bytes>`, generated when absent; `stripe`, `slack`,
  `shopify`, `twilio`: required, the provider's signing secret / auth token; `basic`: `user:password`, generated
  when absent; `github`, `gitlab`, `gitea`, `jwt`, `hmac`: 16..512 chars, generated when absent; `none`: no
  secret), optional `allowed_cidrs` and `handlers` (`Ket.Webhooks.Incoming`).
  """
  @spec create_incoming(target(), map()) :: {:ok, Incoming.t()} | {:error, Error.t()}
  def create_incoming(target, attrs) do
    cs =
      Incoming.changeset(%Incoming{org_id: target.org_id, env_id: target.env_id}, attrs, :create)

    with {:ok, secret} <- incoming_secret(Ecto.Changeset.get_field(cs, :scheme), attrs[:secret]) do
      cs |> Ecto.Changeset.put_change(:secret, secret) |> Repo.insert() |> changeset_result()
    end
  end

  @spec list_incoming(target()) :: [Incoming.t()]
  def list_incoming(target),
    do: Repo.all(from e in live_incoming(target), order_by: [e.inserted_at, e.id])

  @doc "One page of `list_incoming/1` (`Ket.Repo.Page`): `opts` `limit`, `after`."
  @spec page_incoming(target(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page_incoming(target, opts),
    do:
      Repo.Page.query(
        live_incoming(target),
        [asc: :inserted_at, asc: :id],
        opts[:limit],
        opts[:after]
      )

  @spec get_incoming(target(), String.t()) :: {:ok, Incoming.t()} | {:error, Error.t()}
  def get_incoming(target, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Incoming.__schema__(:type, :id), id),
         %Incoming{} = e <- Repo.one(from e in live_incoming(target), where: e.id == ^id) do
      {:ok, e}
    else
      _ -> {:error, Error.new(:not_found, "incoming webhook not found")}
    end
  end

  @doc "Updates name, description, enabled or signature_header; a new `secret` rotates (the old one stays valid 24 h)."
  @spec update_incoming(target(), String.t(), map()) :: {:ok, Incoming.t()} | {:error, Error.t()}
  def update_incoming(target, id, attrs) do
    with {:ok, e} <- get_incoming(target, id),
         {:ok, cs} <- rotate(Incoming.changeset(e, attrs, :update), e, attrs[:secret]),
         do: cs |> Repo.update() |> changeset_result()
  end

  @doc "Soft-deletes the endpoint: its URL answers 401 from then on."
  @spec delete_incoming(target(), String.t()) :: {:ok, Incoming.t()} | {:error, Error.t()}
  def delete_incoming(target, id) do
    with {:ok, e} <- get_incoming(target, id) do
      e
      |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
      |> Repo.update()
      |> changeset_result()
    end
  end

  @doc "The URL third parties POST to: `KET_PUBLIC_URL` + `/i/v1/hooks/<id>` (the path alone without it)."
  @spec incoming_url(Incoming.t()) :: String.t()
  def incoming_url(%Incoming{id: id}) do
    base = Keyword.get(Application.get_env(:ket, :boot, []), :public_url) || ""
    String.trim_trailing(base, "/") <> "/i/v1/hooks/" <> id
  end

  @doc "The live, enabled endpoint `id` for the edge; unknown, disabled or deleted is the 401 of a bad signature."
  @spec incoming_endpoint(term()) :: {:ok, Incoming.t()} | {:error, Error.t()}
  def incoming_endpoint(id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Incoming.__schema__(:type, :id), id),
         %Incoming{} = e <-
           Repo.one(from e in Incoming, where: e.id == ^id and e.enabled and is_nil(e.deleted_at)) do
      {:ok, e}
    else
      _ -> rejected(nil, :unknown_endpoint)
    end
  end

  @doc """
  Whether client address `ip` may call `e` (its `allowed_cidrs`); a refused address is logged and answered like a
  bad signature. The edge checks it before reading the body.
  """
  @spec source_allowed(Incoming.t(), String.t()) :: :ok | {:error, Error.t()}
  def source_allowed(%Incoming{} = e, ip) do
    if Verify.source_allowed?(e.allowed_cidrs, ip),
      do: :ok,
      else: rejected(e, :source_ip, ip: ip)
  end

  @doc """
  Verifies one request to `e` over the raw `body` (`req_headers` as Plug gives them) and returns the args of its
  `webhooks.receive` job: `%{whk, env, name, verified, received_at, headers, body_b64, dedupe, handlers}`, with the
  seconds during which deliveries with the same `dedupe` key collapse into one job (`nil`: no dedupe). Nothing but
  the log row is kept on failure. `opts`: `:url` (the URL the sender signed, Twilio), `:ip` (logged), `:oversize`
  (`:trigger`: a body over 48 KiB is accepted with an empty body, for kinds whose payload only triggers a sync).
  """
  @spec receive_incoming(Incoming.t(), [{String.t(), String.t()}], binary(), keyword()) ::
          {:ok, map(), pos_integer() | nil} | {:error, Error.t()}
  def receive_incoming(%Incoming{} = e, req_headers, body, opts \\ []) do
    headers = merge_headers(req_headers)

    case Verify.check(e, headers, body, System.os_time(:second), url: opts[:url]) do
      {:ok, replay} -> accept(e, headers, body, replay, opts)
      {:error, reason} -> rejected(e, reason, Keyword.put(opts, :bytes, byte_size(body)))
    end
  end

  @doc """
  Verifies one request to `e` like `receive_incoming/4` but keeps nothing and limits nothing beyond the edge's
  1 MiB: `:ok`, or the logged rejection. For endpoints whose payload only triggers work (a linked git remote's
  sync, 03 §21.6), so a large push payload is never refused.
  """
  @spec verify_incoming(Incoming.t(), [{String.t(), String.t()}], binary(), keyword()) ::
          :ok | {:error, Error.t()}
  def verify_incoming(%Incoming{} = e, req_headers, body, opts \\ []) do
    now = System.os_time(:second)

    case Verify.check(e, merge_headers(req_headers), body, now, url: opts[:url]) do
      {:ok, _replay} -> :ok
      {:error, reason} -> rejected(e, reason, Keyword.put(opts, :bytes, byte_size(body)))
    end
  end

  defp merge_headers(req_headers),
    do:
      Enum.reduce(req_headers, %{}, fn {k, v}, acc ->
        Map.update(acc, k, v, &(&1 <> ", " <> v))
      end)

  defp accept(e, headers, body, replay, opts) do
    log = Keyword.put(opts, :bytes, byte_size(body))

    cond do
      # a payload that only triggers work (a forge push or release) is kept as headers alone
      byte_size(body) > @inline_body and opts[:oversize] == :trigger ->
        accept(e, headers, "", replay, Keyword.delete(opts, :oversize))

      byte_size(body) > @inline_body ->
        log_incoming(e, :rejected, Keyword.put(log, :reason, "payload_too_large"))

        {:error,
         Error.new(:payload_too_large, "incoming webhook bodies are limited to 48 KiB", %{
           max_bytes: @inline_body
         })}

      not String.valid?(body) ->
        log_incoming(e, :rejected, Keyword.put(log, :reason, "invalid_body"))
        {:error, Error.new(:invalid_input, "the body must be UTF-8 text")}

      true ->
        dedupe = replay && Base.encode16(:crypto.hash(:sha256, [e.id, 0, replay]), case: :lower)

        args = %{
          whk: e.id,
          env: e.env_id,
          name: e.name,
          verified: Verify.label(e.scheme),
          received_at: System.os_time(:millisecond),
          headers: headers,
          body_b64: Base.encode64(body),
          dedupe: dedupe,
          handlers: e.handlers
        }

        {:ok, args, dedupe && Verify.replay_period(e.scheme)}
    end
  end

  defp rejected(e, reason, log \\ []) do
    :telemetry.execute([:ket, :webhooks, :incoming, :rejected], %{count: 1}, %{
      endpoint_id: e && e.id,
      env_id: e && e.env_id,
      reason: reason
    })

    if e, do: log_incoming(e, :rejected, Keyword.put(log, :reason, Atom.to_string(reason)))
    {:error, Error.new(:unauthenticated, "webhook verification failed")}
  end

  @doc """
  Records one request to `e` in its delivery log: `status` `:received` / `:duplicate` / `:rejected`, `opts`
  `:reason`, `:ip`, `:bytes`, `:job_id`, `:replay_of`. Best effort: a failed insert is logged, never raised.
  """
  @spec log_incoming(Incoming.t(), atom(), keyword()) :: {:ok, IncomingDelivery.t()} | :error
  def log_incoming(%Incoming{} = e, status, opts \\ []) do
    %IncomingDelivery{
      endpoint_id: e.id,
      env_id: e.env_id,
      status: status,
      reason: opts[:reason],
      ip: opts[:ip],
      body_bytes: opts[:bytes],
      job_id: opts[:job_id],
      replay_of: opts[:replay_of]
    }
    |> Repo.insert()
    |> case do
      {:ok, d} ->
        {:ok, d}

      {:error, _} ->
        Logger.warning("incoming webhook delivery log insert failed for #{e.id}")
        :error
    end
  end

  @doc "The newest delivery log rows of incoming endpoint `id` (at most `limit`, capped at 100), optionally of one `status`."
  @spec list_incoming_deliveries(target(), String.t(), keyword()) ::
          {:ok, [IncomingDelivery.t()]} | {:error, Error.t()}
  def list_incoming_deliveries(target, id, opts \\ []) do
    with {:ok, e} <- get_incoming(target, id) do
      q =
        from d in IncomingDelivery,
          where: d.endpoint_id == ^e.id,
          order_by: [desc: d.inserted_at, desc: d.id],
          limit: ^min(opts[:limit] || 50, 100)

      q = if s = opts[:status], do: from(d in q, where: d.status == ^s), else: q
      {:ok, Repo.all(q)}
    end
  end

  @doc """
  The endpoint and stored job args of received delivery `delivery_id` of incoming endpoint `id`, for a replay:
  `not_found` when the delivery is unknown or was not received, `gone` when its job (and with it the body) has
  been pruned (7 days after it finished).
  """
  @spec replay_source(target(), String.t(), String.t()) ::
          {:ok, Incoming.t(), IncomingDelivery.t(), map()} | {:error, Error.t()}
  def replay_source(target, id, delivery_id) do
    with {:ok, e} <- get_incoming(target, id),
         {:ok, did} when is_binary(did) <-
           Ecto.Type.cast(IncomingDelivery.__schema__(:type, :id), delivery_id),
         %IncomingDelivery{status: :received, job_id: job_id} = d when is_integer(job_id) <-
           Repo.one(from x in IncomingDelivery, where: x.id == ^did and x.endpoint_id == ^e.id) do
      case Repo.one(from j in Oban.Job, where: j.id == ^job_id, select: j.args) do
        nil ->
          {:error,
           Error.new(:gone, "the request body is no longer stored (jobs are kept 7 days)")}

        args ->
          {:ok, e, d, args}
      end
    else
      {:error, %Error{}} = e ->
        e

      _ ->
        {:error, Error.new(:not_found, "no received delivery #{delivery_id} for this endpoint")}
    end
  end

  # an org or project integration's endpoint has no environment (`Ket.Integrations`): found by its org
  defp live_incoming(%{org_id: org_id, env_id: nil}),
    do:
      from(e in Incoming,
        where: e.org_id == ^org_id and is_nil(e.env_id) and is_nil(e.deleted_at)
      )

  defp live_incoming(%{env_id: env_id}),
    do: from(e in Incoming, where: e.env_id == ^env_id and is_nil(e.deleted_at))

  defp rotate(cs, _e, nil), do: {:ok, cs}

  defp rotate(cs, e, new) do
    with {:ok, secret} <- incoming_secret(e.scheme, new) do
      until = DateTime.add(DateTime.utc_now(), @rotation_s)

      {:ok,
       Ecto.Changeset.change(cs,
         secret: secret,
         previous_secret: e.secret,
         previous_expires_at: until
       )}
    end
  end

  defp incoming_secret(:none, nil), do: {:ok, nil}
  defp incoming_secret(:none, _), do: bad_incoming_secret("scheme none takes no secret")
  defp incoming_secret(:standard_webhooks, s), do: secret(s)

  defp incoming_secret(:stripe, nil),
    do: bad_incoming_secret("stripe needs the endpoint's signing secret (whsec_...) from Stripe")

  defp incoming_secret(scheme, nil) when scheme in [:slack, :shopify, :twilio],
    do: bad_incoming_secret("#{scheme} needs the signing secret (auth token) the provider shows")

  defp incoming_secret(:basic, nil),
    do: {:ok, "ket:" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)}

  defp incoming_secret(:basic, s) when is_binary(s) and byte_size(s) in 3..512 do
    if String.contains?(s, ":"),
      do: {:ok, s},
      else: bad_incoming_secret("basic needs user:password")
  end

  defp incoming_secret(_scheme, nil), do: {:ok, generate_secret()}
  defp incoming_secret(_scheme, s) when is_binary(s) and byte_size(s) in 16..512, do: {:ok, s}
  defp incoming_secret(_scheme, _), do: bad_incoming_secret("secret must be 16..512 characters")

  defp bad_incoming_secret(message),
    do: {:error, Error.new(:invalid_input, message, %{reason: "invalid_secret"})}
end
